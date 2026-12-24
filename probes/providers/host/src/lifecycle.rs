//! Lifecycle tests for the reference host adapter, wired into the crate root by
//! `#[cfg(test)] mod lifecycle;` in `lib.rs`. They cover signed LRCLIB activation with a
//! persistent `trust_dir` in a disposable directory, offline `reactivate_persisted` after a
//! simulated restart, fail-closed refusal on missing or corrupt persisted trust state, and
//! recorded fixture invocation. Public trust materials only: no private keys, no network and
//! no wall-clock dependence.

use super::*;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use vehicoule_plugins_host::{HostError, ReactivationOutcome};

const LRCLIB_ID: &str = "org.vehicoule.lrclib";

/// Fixed verification instant (2027-01-05T12:00:00Z) inside the pinned catalogue validity
/// window (generatedAt 2026-12-22T23:10:46Z, expires 2027-01-21T23:10:46Z). Move it inside
/// the new window when the pin is refreshed.
const FIXED_NOW_UNIX: i64 = 1_799_150_400;

/// Disposable trust directory, unique per test in this process and removed on drop.
struct TempTrustDir(PathBuf);

impl TempTrustDir {
    fn new(tag: &str) -> Self {
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let unique = COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "vehicoule-host-lifecycle-{}-{tag}-{unique}",
            std::process::id()
        ));
        std::fs::create_dir(&path).expect("exclusive temporary trust directory");
        Self(path)
    }

    fn path(&self) -> PathBuf {
        self.0.clone()
    }
}

impl Drop for TempTrustDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn fixed_now() -> time::OffsetDateTime {
    time::OffsetDateTime::from_unix_timestamp(FIXED_NOW_UNIX).expect("fixed instant is valid")
}

/// Persisted trust state files inside `dir`, excluding lock and temporary files.
fn trust_state_files(dir: &Path) -> Vec<PathBuf> {
    std::fs::read_dir(dir)
        .expect("trust dir is readable")
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| {
            path.file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.ends_with(".trust.json"))
        })
        .collect()
}

/// LRCLIB version and SHA-256 from the pinned catalogue, verified in memory only.
fn lrclib_metadata() -> (String, String) {
    let scratch = PluginRuntime::new(Limits::default());
    let verification = scratch
        .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, fixed_now())
        .expect("pinned catalogue verifies");
    let entry = verification
        .index
        .payload()
        .plugins
        .iter()
        .find(|p| p.id == LRCLIB_ID)
        .expect("LRCLIB is listed in the pinned catalogue");
    (entry.version.clone(), entry.sha256.clone())
}

/// Verifies the pinned catalogue on `runtime` and activates signed LRCLIB, returning the
/// catalogue version and SHA-256 needed for later offline reactivation.
fn activate_lrclib(runtime: &PluginRuntime) -> (String, String) {
    let verification = runtime
        .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, fixed_now())
        .expect("pinned catalogue verifies");
    let entry = verification
        .index
        .payload()
        .plugins
        .iter()
        .find(|p| p.id == LRCLIB_ID)
        .expect("LRCLIB is listed in the pinned catalogue");
    let manifest = runtime
        .activate(&verification.index, LRCLIB_ID, LRCLIB_WASM)
        .expect("signed LRCLIB activates");
    assert_eq!(manifest.id, LRCLIB_ID);
    assert_eq!(manifest.version, entry.version);
    assert!(runtime.is_active(LRCLIB_ID));
    (entry.version.clone(), entry.sha256.clone())
}

/// Offline reactivation of the persisted LRCLIB slot on a fresh runtime.
fn reactivate(
    runtime: &PluginRuntime,
    version: &str,
    sha256: &str,
) -> (ReactivationOutcome, Vec<String>) {
    let mut evicted = Vec::new();
    let outcome = runtime
        .reactivate_persisted(
            TRUST_ANCHOR,
            &[KEYS],
            INDEX,
            LRCLIB_ID,
            version,
            sha256,
            LRCLIB_WASM,
            &mut evicted,
        )
        .expect("reactivate_persisted returns an outcome");
    (outcome, evicted)
}

fn lyrics_input() -> LyricsInput {
    LyricsInput {
        title: "Bohemian Rhapsody".into(),
        artists: vec!["Queen".into()],
        album: Some("A Night At The Opera".into()),
        duration_ms: Some(354_000),
        isrc: None,
    }
}

/// Replays the recorded LRCLIB lyrics exchange through `runtime`.
fn recorded_lyrics_call(
    runtime: &PluginRuntime,
    input: &LyricsInput,
) -> Result<LyricsOutput, HostError> {
    let transport = Arc::new(
        FixtureTransport::from_embedded(LRCLIB_FIXTURE, LRCLIB_ID).expect("LRCLIB fixture"),
    );
    runtime.invoke_with_custom_transport(LRCLIB_ID, "lyrics", input, transport)
}

/// Asserts the recorded lyrics invocation succeeds with the pinned fixture output.
fn invoke_recorded_lyrics(runtime: &PluginRuntime) {
    let input = lyrics_input();
    let output =
        recorded_lyrics_call(runtime, &input).expect("recorded lyrics invocation succeeds");
    assert_eq!(output.provider_id, "19080");
    assert!(!output.instrumental);
    assert!(output.synced_lyrics.is_some());
    assert_eq!(output.track_name, input.title);
    assert_eq!(output.artist_name, input.artists[0]);
}

#[test]
fn signed_lrclib_activation_survives_restart_via_reactivate_persisted() {
    let trust_dir = TempTrustDir::new("restart");
    let (version, sha256) = {
        let runtime = PluginRuntime::with_trust_dir(Limits::default(), Some(trust_dir.path()));
        let metadata = activate_lrclib(&runtime);
        invoke_recorded_lyrics(&runtime);
        metadata
    };
    // The runtime is dropped: only the persisted trust state survives the restart.
    assert!(
        !trust_state_files(&trust_dir.path()).is_empty(),
        "verification persisted trust state into trust_dir"
    );

    let restarted = PluginRuntime::with_trust_dir(Limits::default(), Some(trust_dir.path()));
    assert!(!restarted.is_active(LRCLIB_ID));
    let (outcome, evicted) = reactivate(&restarted, &version, &sha256);
    match outcome {
        ReactivationOutcome::Active { manifest } => {
            assert_eq!(manifest.id, LRCLIB_ID);
            assert_eq!(manifest.version, version);
        }
        other => panic!("expected Active reactivation, got {other:?}"),
    }
    assert!(evicted.is_empty());
    assert!(restarted.is_active(LRCLIB_ID));
    invoke_recorded_lyrics(&restarted);
}

#[test]
fn reactivate_persisted_refuses_missing_trust_state() {
    let (version, sha256) = lrclib_metadata();
    let trust_dir = TempTrustDir::new("missing");
    let runtime = PluginRuntime::with_trust_dir(Limits::default(), Some(trust_dir.path()));
    let (outcome, _) = reactivate(&runtime, &version, &sha256);
    assert!(matches!(outcome, ReactivationOutcome::Evicted { .. }));
    assert!(!runtime.is_active(LRCLIB_ID));
    assert!(matches!(
        recorded_lyrics_call(&runtime, &lyrics_input()),
        Err(HostError::NotInstalled(id)) if id == LRCLIB_ID
    ));
}

#[test]
fn reactivate_persisted_refuses_corrupt_trust_state() {
    let trust_dir = TempTrustDir::new("corrupt");
    let (version, sha256) = {
        let runtime = PluginRuntime::with_trust_dir(Limits::default(), Some(trust_dir.path()));
        activate_lrclib(&runtime)
    };
    let state_files = trust_state_files(&trust_dir.path());
    assert!(!state_files.is_empty(), "activation persisted trust state");
    for path in state_files {
        std::fs::write(&path, b"{ invalid trust state").expect("corrupt persisted state");
    }

    let restarted = PluginRuntime::with_trust_dir(Limits::default(), Some(trust_dir.path()));
    let (outcome, _) = reactivate(&restarted, &version, &sha256);
    assert!(matches!(outcome, ReactivationOutcome::Evicted { .. }));
    assert!(!restarted.is_active(LRCLIB_ID));
    assert!(matches!(
        recorded_lyrics_call(&restarted, &lyrics_input()),
        Err(HostError::NotInstalled(id)) if id == LRCLIB_ID
    ));
}

#[test]
fn session_abi_persists_trust_reactivates_offline_and_refuses_tamper() {
    let trust_dir = TempTrustDir::new("session-abi");
    #[cfg(feature = "live")]
    {
        let dir_bytes = trust_dir.path().to_string_lossy().into_owned();
        unsafe {
            assert_eq!(
                fixture_session_open_trust(dir_bytes.as_ptr(), dir_bytes.len() as u64, 0),
                0
            );
            assert_eq!(
                fixture_session_open_trust(dir_bytes.as_ptr(), dir_bytes.len() as u64, 1),
                0
            );
        }
    }

    let lrclib = b"org.vehicoule.lrclib";
    let ytm = b"org.vehicoule.ytm";
    let mut buf = vec![0u8; 1_048_576];

    // Phase 1: verified session persists trust state and installed slot metadata.
    let h1 = Box::into_raw(Box::new(
        FixtureSession::open_with_trust(Some(trust_dir.path()), false)
            .expect("verified trust session opens"),
    )) as u64;
    unsafe {
        assert_eq!(
            fixture_session_activate(h1, lrclib.as_ptr(), lrclib.len() as u64),
            0
        );
        assert_eq!(
            fixture_session_activate(h1, ytm.as_ptr(), ytm.len() as u64),
            0
        );
        assert!(
            fixture_session_invoke(h1, b"lyrics".as_ptr(), 6, buf.as_mut_ptr(), buf.len() as u64)
                > 0
        );
        assert_eq!(fixture_session_close(h1), 0);
    }
    assert!(!trust_state_files(&trust_dir.path()).is_empty());

    // Phase 2: fresh offline session reactivates both guests without online catalogue verification.
    let h2 = Box::into_raw(Box::new(
        FixtureSession::open_with_trust(Some(trust_dir.path()), true)
            .expect("offline trust session opens"),
    )) as u64;
    unsafe {
        // Online-only activate must fail on an offline session.
        assert_eq!(
            fixture_session_activate(h2, lrclib.as_ptr(), lrclib.len() as u64),
            -3
        );
        assert_eq!(
            fixture_session_invoke(h2, b"lyrics".as_ptr(), 6, buf.as_mut_ptr(), buf.len() as u64),
            -7
        );
        assert_eq!(
            fixture_session_reactivate(h2, lrclib.as_ptr(), lrclib.len() as u64),
            0
        );
        assert_eq!(
            fixture_session_reactivate(h2, ytm.as_ptr(), ytm.len() as u64),
            0
        );
        assert!(
            fixture_session_invoke(h2, b"lyrics".as_ptr(), 6, buf.as_mut_ptr(), buf.len() as u64)
                > 0
        );
        assert_eq!(
            fixture_session_invoke(
                h2,
                b"BSTsnWoslP4".as_ptr(),
                11,
                buf.as_mut_ptr(),
                buf.len() as u64
            ),
            11
        );
        assert_eq!(fixture_session_close(h2), 0);
    }

    // Phase 3: tampered installed SHA-256 fails closed (-9) and leaves slot inactive (-7).
    let lrclib_slot = installed_slot_path(&trust_dir.path(), LRCLIB_ID).unwrap();
    let original_slot = std::fs::read(&lrclib_slot).unwrap();
    std::fs::write(
        &lrclib_slot,
        br#"{"version":"0.3.0","sha256":"0000000000000000000000000000000000000000000000000000000000000000"}"#,
    )
    .unwrap();
    let h3 = Box::into_raw(Box::new(
        FixtureSession::open_with_trust(Some(trust_dir.path()), true)
            .expect("offline trust session opens"),
    )) as u64;
    unsafe {
        assert_eq!(
            fixture_session_reactivate(h3, lrclib.as_ptr(), lrclib.len() as u64),
            -10
        );
        assert_eq!(
            fixture_session_invoke(h3, b"lyrics".as_ptr(), 6, buf.as_mut_ptr(), buf.len() as u64),
            -7
        );
        assert_eq!(fixture_session_close(h3), 0);
    }
    std::fs::write(&lrclib_slot, &original_slot).unwrap();

    // Phase 4: corrupt persisted trust state fails closed (-9) for both guests.
    for path in trust_state_files(&trust_dir.path()) {
        std::fs::write(&path, b"{ invalid trust state").unwrap();
    }
    let h4 = Box::into_raw(Box::new(
        FixtureSession::open_with_trust(Some(trust_dir.path()), true)
            .expect("offline trust session opens"),
    )) as u64;
    unsafe {
        assert_eq!(
            fixture_session_reactivate(h4, lrclib.as_ptr(), lrclib.len() as u64),
            -9
        );
        assert_eq!(
            fixture_session_reactivate(h4, ytm.as_ptr(), ytm.len() as u64),
            -9
        );
        assert_eq!(
            fixture_session_invoke(h4, b"lyrics".as_ptr(), 6, buf.as_mut_ptr(), buf.len() as u64),
            -7
        );
        assert_eq!(fixture_session_close(h4), 0);
    }
}

