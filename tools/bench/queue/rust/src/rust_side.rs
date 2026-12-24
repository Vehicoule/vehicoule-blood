//! Rust side: the public `vehicoule_core::PlaybackCoordinator` command path.
//!
//! The crate-private `PlaybackQueue` is only reachable through the coordinator
//! actor, so each operation is one mpsc command and its latency is measured
//! from send until the actor publishes the resulting queue snapshot (watch
//! channel). A stub `PlaybackBackend`/`ProviderGateway` and an in-memory
//! `LibraryStore` keep the run offline and deterministic; the actor's async
//! SQLite session-checkpoint writes still happen (coalesced) and are part of
//! process wall time and RSS, but not of the send-to-publish latency.

use std::sync::Arc;
use std::time::{Duration, Instant};

use tokio::sync::{broadcast, watch};
use vehicoule_core::contract::{
    CandidatesInput, CandidatesOutput, CatalogAlbumInput, CatalogAlbumOutput, CatalogArtistInput,
    CatalogArtistOutput, CatalogHomeInput, CatalogHomeOutput, CatalogPlaylistInput,
    CatalogPlaylistOutput, LyricsInput, LyricsOutput, LyricsSearchInput, LyricsSearchOutput,
    ResolveInput, ResolveOutput, SearchInput, SearchOutput,
};
use vehicoule_core::model::{MediaId, MediaItem, MediaKind, RepeatMode, Universe};
use vehicoule_core::{
    BackendEvent, BoxFuture, CallCancel, CoordinatorConfig, CoreError, LibraryStore,
    PlaybackBackend, PlaybackCoordinator, PlaybackSource, PlayheadSnapshot, ProviderDescriptor,
    ProviderGateway, QueueSnapshot,
};
use vehicoule_egress::{EgressClient, GrantToken};

use crate::sequence::{report_json, run_sequence, QueueBackend};

const PUBLISH_TIMEOUT: Duration = Duration::from_secs(30);

struct StubGateway;

macro_rules! stub_method {
    ($name:ident, $input:ty, $output:ty) => {
        fn $name<'a>(
            &'a self,
            _: &'a str,
            _: $input,
            _: CallCancel,
        ) -> BoxFuture<'a, Result<$output, CoreError>> {
            Box::pin(async { Err(CoreError::NotFound("offline bench stub".into())) })
        }
    };
}

impl ProviderGateway for StubGateway {
    fn active_providers(&self) -> Vec<ProviderDescriptor> {
        Vec::new()
    }
    stub_method!(search, SearchInput, SearchOutput);
    stub_method!(catalog_home, CatalogHomeInput, CatalogHomeOutput);
    stub_method!(catalog_album, CatalogAlbumInput, CatalogAlbumOutput);
    stub_method!(catalog_artist, CatalogArtistInput, CatalogArtistOutput);
    stub_method!(catalog_playlist, CatalogPlaylistInput, CatalogPlaylistOutput);
    stub_method!(candidates, CandidatesInput, CandidatesOutput);
    stub_method!(resolve, ResolveInput, ResolveOutput);
    stub_method!(lyrics, LyricsInput, LyricsOutput);
    stub_method!(lyrics_search, LyricsSearchInput, LyricsSearchOutput);
    fn egress_for(&self, _: &str) -> Option<(EgressClient, GrantToken)> {
        None
    }
}

struct StubBackend {
    events: broadcast::Sender<BackendEvent>,
    playhead: watch::Sender<PlayheadSnapshot>,
}

impl StubBackend {
    fn new() -> Self {
        let (events, _) = broadcast::channel(16);
        let (playhead, _) = watch::channel(PlayheadSnapshot::default());
        Self { events, playhead }
    }
}

impl PlaybackBackend for StubBackend {
    fn load(&self, _: u64, _: PlaybackSource, _: bool, _: u64) -> Result<(), CoreError> {
        Ok(())
    }
    fn play(&self) -> Result<(), CoreError> {
        Ok(())
    }
    fn pause(&self) -> Result<(), CoreError> {
        Ok(())
    }
    fn stop(&self) -> Result<(), CoreError> {
        Ok(())
    }
    fn seek(&self, _: u64, _: u64, _: u64) -> Result<(), CoreError> {
        Ok(())
    }
    fn set_volume(&self, _: f32) -> Result<(), CoreError> {
        Ok(())
    }
    fn subscribe_events(&self) -> broadcast::Receiver<BackendEvent> {
        self.events.subscribe()
    }
    fn playhead_watch(&self) -> watch::Receiver<PlayheadSnapshot> {
        self.playhead.subscribe()
    }
}

fn item(track_id: u64) -> MediaItem {
    MediaItem {
        id: MediaId(track_id.to_string()),
        universe: Universe::Music,
        kind: MediaKind::Track,
        title: String::new(),
        subtitle: None,
        artists: Vec::new(),
        album: None,
        album_id: None,
        track_number: None,
        disc_number: None,
        duration_ms: None,
        isrc: None,
        artwork_url: None,
        artwork_plugin_id: None,
        explicit: false,
        liked: false,
        liked_at_ms: None,
        created_at_ms: 0,
        updated_at_ms: 0,
    }
}

struct RustBackend {
    coordinator: PlaybackCoordinator,
    qrx: watch::Receiver<QueueSnapshot>,
    shuffled: bool,
}

impl RustBackend {
    async fn new() -> Result<Self, String> {
        let store = LibraryStore::open_in_memory().map_err(|e| format!("store: {e}"))?;
        let gateway: Arc<dyn ProviderGateway> = Arc::new(StubGateway);
        let backend: Arc<dyn PlaybackBackend> = Arc::new(StubBackend::new());
        let mut config = CoordinatorConfig::default();
        config.progress_persist_interval = Duration::ZERO;
        let coordinator = PlaybackCoordinator::start(store, gateway, backend, config)
            .await
            .map_err(|e| format!("coordinator start: {e}"))?;
        let qrx = coordinator.snapshots().subscribe_queue();
        Ok(RustBackend {
            coordinator,
            qrx,
            shuffled: false,
        })
    }

    /// Current published snapshot version, marked as seen.
    fn version(&mut self) -> u64 {
        self.qrx.borrow_and_update().version
    }

    /// Wait until the actor publishes a snapshot newer than `prev`.
    async fn wait_publish(&mut self, prev: u64) -> Result<Duration, String> {
        let start = Instant::now();
        loop {
            let changed = tokio::time::timeout(PUBLISH_TIMEOUT, self.qrx.changed()).await;
            match changed {
                Err(_) => {
                    return Err(format!(
                        "no queue snapshot publish within {PUBLISH_TIMEOUT:?} (version still {prev})"
                    ))
                }
                Ok(Err(e)) => return Err(format!("queue watch closed: {e}")),
                Ok(Ok(())) => {
                    if self.qrx.borrow().version > prev {
                        return Ok(start.elapsed());
                    }
                }
            }
        }
    }

    fn snapshot(&self) -> QueueSnapshot {
        self.qrx.borrow().clone()
    }
}

#[allow(async_fn_in_trait)]
impl QueueBackend for RustBackend {
    async fn enqueue(&mut self, track_id: u64) -> Result<(u64, Duration), String> {
        let prev = self.version();
        let start = Instant::now();
        self.coordinator
            .enqueue_end(item(track_id))
            .await
            .map_err(|e| format!("enqueue_end: {e}"))?;
        self.wait_publish(prev).await?;
        let elapsed = start.elapsed();
        let entry = self
            .snapshot()
            .entries
            .last()
            .map(|e| e.entry_id)
            .ok_or_else(|| "enqueue published an empty queue".to_string())?;
        Ok((entry, elapsed))
    }

    async fn remove(&mut self, entry: u64) -> Result<Duration, String> {
        let prev = self.version();
        let start = Instant::now();
        self.coordinator
            .remove_entry(entry)
            .await
            .map_err(|e| format!("remove_entry: {e}"))?;
        self.wait_publish(prev).await?;
        Ok(start.elapsed())
    }

    async fn move_to_end(&mut self, entry: u64) -> Result<Duration, String> {
        let len = self.snapshot().entries.len();
        if len < 2 {
            return Err("move_to_end with fewer than 2 entries".into());
        }
        let prev = self.version();
        let start = Instant::now();
        self.coordinator
            .move_entry(entry, len - 1)
            .await
            .map_err(|e| format!("move_entry: {e}"))?;
        self.wait_publish(prev).await?;
        Ok(start.elapsed())
    }

    async fn set_shuffle(&mut self, on: bool) -> Result<Duration, String> {
        if on == self.shuffled {
            // No state change: the coordinator has no set-shuffle command, only
            // toggle, and a no-op would not publish. Report a zero-cost no-op.
            return Ok(Duration::ZERO);
        }
        let prev = self.version();
        let start = Instant::now();
        self.coordinator
            .toggle_shuffle()
            .await
            .map_err(|e| format!("toggle_shuffle: {e}"))?;
        self.wait_publish(prev).await?;
        self.shuffled = on;
        Ok(start.elapsed())
    }

    async fn set_repeat_all(&mut self) -> Result<Duration, String> {
        let prev = self.version();
        let start = Instant::now();
        self.coordinator
            .set_repeat_mode(RepeatMode::All)
            .await
            .map_err(|e| format!("set_repeat_mode: {e}"))?;
        self.wait_publish(prev).await?;
        Ok(start.elapsed())
    }

    async fn set_repeat_off(&mut self) -> Result<Duration, String> {
        let prev = self.version();
        let start = Instant::now();
        self.coordinator
            .set_repeat_mode(RepeatMode::Off)
            .await
            .map_err(|e| format!("set_repeat_mode: {e}"))?;
        self.wait_publish(prev).await?;
        Ok(start.elapsed())
    }

    async fn read_order(&mut self) -> Result<(Vec<u64>, Vec<Duration>, Duration), String> {
        let start = Instant::now();
        let snap = self.snapshot();
        let elapsed = start.elapsed();
        let mut ids = Vec::with_capacity(snap.entries.len());
        for entry in &snap.entries {
            let id = entry
                .media_id
                .0
                .parse::<u64>()
                .map_err(|e| format!("bad media id {:?}: {e}", entry.media_id.0))?;
            ids.push(id);
        }
        Ok((ids, vec![elapsed], elapsed))
    }
}

/// In-process warmup on a separate coordinator instance so the measured one
/// starts empty and cold-start costs stay out of the samples.
async fn warmup() -> Result<(), String> {
    let mut backend = RustBackend::new().await?;
    for track_id in 1..=32u64 {
        backend.enqueue(track_id).await?;
    }
    for entry in 1..=8u64 {
        backend.remove(entry).await?;
    }
    backend.set_shuffle(true).await?;
    backend.set_shuffle(false).await?;
    backend.set_repeat_all().await?;
    backend.set_repeat_off().await?;
    backend.read_order().await?;
    Ok(())
}

pub async fn run(size: u64, moves: u64, cycles: u64) -> Result<String, String> {
    warmup().await?;
    let mut backend = RustBackend::new().await?;
    let result = run_sequence(&mut backend, size, moves, cycles).await?;
    if result.verify != "ok" {
        return Err(format!("verification failed: {}", result.verify));
    }
    Ok(report_json("rust", size, &result))
}
