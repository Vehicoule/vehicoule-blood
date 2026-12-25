//! Host-side rate-limit cooldown enforcement, high-concurrency chaos stress,
//! and provider substitution / rollback safety tests on a shared `PluginRuntime`.
//!
//! All transports are deterministic and offline; all channel waits and barriers
//! are strictly bounded. No live network calls, no private keys.

use super::test_support::*;
use super::*;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::{channel, Sender};
use std::sync::{Arc, Barrier};
use std::time::{Duration, Instant};
use vehicoule_contract::ErrorCode;
use vehicoule_egress::CallCancel;
use vehicoule_plugins_host::{HostError, ReactivationOutcome};

const WAIT: Duration = Duration::from_secs(10);

fn headers(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs
        .iter()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect()
}

fn resolve_input() -> ResolveInput {
    ResolveInput {
        provider_id: "BSTsnWoslP4".into(),
        preferred_client: None,
    }
}

fn activate_ytm(runtime: &PluginRuntime) {
    let verification = runtime
        .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, index_time())
        .expect("verify signed catalog");
    let entry = verification
        .index
        .payload()
        .plugins
        .iter()
        .find(|p| p.id == YTM_ID)
        .expect("YTM catalog entry");
    runtime
        .activate(&verification.index, &entry.id, YTM_WASM)
        .expect("activate signed YTM");
}

fn assert_resolve_recovers(runtime: &PluginRuntime) {
    let transport = Arc::new(
        FixtureTransport::from_embedded(YTM_FIXTURE, YTM_ID).expect("embedded YTM fixture"),
    );
    let input = resolve_input();
    let output: ResolveOutput = runtime
        .invoke_with_custom_transport(YTM_ID, "resolve", &input, transport)
        .expect("recorded YTM resolve must recover");
    assert_eq!(output.provider_id, input.provider_id);
    assert!(!output.streams.is_empty());
    assert!(output.streams.iter().all(|s| s.url.starts_with("https://")));
    assert!(runtime.is_active(YTM_ID));
}

/// Scripted or recorded transport that counts every `execute` invocation.
enum ScriptedReply {
    Recorded(FixtureTransport),
    Status(u16, BTreeMap<String, String>, &'static [u8]),
    Deny,
}

impl ScriptedReply {
    fn recorded(fixture: &'static [u8], plugin: &str) -> Self {
        Self::Recorded(FixtureTransport::from_embedded(fixture, plugin).expect("embedded fixture"))
    }

    fn execute(&self, req: EgressRequest) -> Result<EgressResponse, EgressError> {
        match self {
            Self::Recorded(fixture) => fixture.execute(req),
            Self::Status(status, headers, body) => Ok(EgressResponse {
                status: *status,
                headers: headers.clone(),
                body: body.to_vec(),
                final_url: req.url,
            }),
            Self::Deny => Err(EgressError::PolicyDenied("scripted policy denial".into())),
        }
    }
}

struct CountingTransport {
    calls: Arc<AtomicUsize>,
    reply: ScriptedReply,
}

impl CountingTransport {
    fn new(reply: ScriptedReply) -> (Arc<Self>, Arc<AtomicUsize>) {
        let calls = Arc::new(AtomicUsize::new(0));
        let transport = Arc::new(Self {
            calls: Arc::clone(&calls),
            reply,
        });
        (transport, calls)
    }
}

impl HttpTransport for CountingTransport {
    fn execute(&self, req: EgressRequest) -> Result<EgressResponse, EgressError> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        self.reply.execute(req)
    }
}

/// Blocks the first transport call until the test releases it, then replays.
struct GatedTransport {
    entered: Sender<Sender<()>>,
    first: AtomicBool,
    reply: ScriptedReply,
}

impl GatedTransport {
    fn new(entered: Sender<Sender<()>>, reply: ScriptedReply) -> Self {
        Self {
            entered,
            first: AtomicBool::new(true),
            reply,
        }
    }
}

impl HttpTransport for GatedTransport {
    fn execute(&self, req: EgressRequest) -> Result<EgressResponse, EgressError> {
        if self.first.swap(false, Ordering::SeqCst) {
            let (release, wait) = channel();
            self.entered.send(release).expect("signal transport entry");
            wait.recv_timeout(WAIT).expect("release transport");
        }
        self.reply.execute(req)
    }
}

/// Disposable trust directory unique per test, removed on drop.
struct TempTrustDir(PathBuf);

impl TempTrustDir {
    fn new(tag: &str) -> Self {
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let unique = COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "vehicoule-host-stress-{}-{tag}-{unique}",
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

// ---------------------------------------------------------------------------
// (a) Rate-limit (429 RateLimited, retry_after_ms) cooldown & recovery contract
// ---------------------------------------------------------------------------

/// When either LRCLIB or YTM returns HTTP 429 with `Retry-After`, `PluginCooldown`
/// rejects premature retries immediately with zero transport/guest invocations,
/// isolates the cooldown strictly to the rate-limited plugin (leaving the peer
/// completely unaffected), and admits calls cleanly once the window expires.
#[test]
fn rate_limit_cooldown_rejects_premature_retries_isolates_peer_and_recovers() {
    let runtime = dual_runtime();
    let cooldown = PluginCooldown::new();
    let t0 = Instant::now();

    // --- Direction 1: LRCLIB rate-limited (Retry-After: 5 -> 5_000 ms) ---
    let (lrclib_429, lrclib_429_calls) = CountingTransport::new(ScriptedReply::Status(
        429,
        headers(&[("retry-after", "5")]),
        b"Too Many Requests",
    ));
    let err = cooldown
        .invoke_with_custom_transport_at::<_, LyricsOutput>(
            &runtime,
            LRCLIB_ID,
            "lyrics",
            &lyrics_input(),
            lrclib_429,
            t0,
        )
        .err()
        .expect("429 must fail LRCLIB invocation");
    match err {
        CooldownError::Host(HostError::Domain(e)) => {
            assert_eq!(e.code, ErrorCode::RateLimited);
            assert_eq!(e.retry_after_ms, Some(5_000));
            assert_eq!(e.provider_code.as_deref(), Some("HTTP_429"));
        }
        other => panic!("expected Host(Domain(RateLimited)), got {other:?}"),
    }
    assert_eq!(lrclib_429_calls.load(Ordering::SeqCst), 1);

    // Premature retries on LRCLIB fail fast with ZERO transport invocations.
    let (premature_tx, premature_calls) =
        CountingTransport::new(ScriptedReply::recorded(LRCLIB_FIXTURE, LRCLIB_ID));
    for (offset_ms, expected_remaining_ms) in [(1, 4_999), (2_500, 2_500), (4_999, 1)] {
        let rejected = cooldown
            .invoke_with_custom_transport_at::<_, LyricsOutput>(
                &runtime,
                LRCLIB_ID,
                "lyrics",
                &lyrics_input(),
                Arc::clone(&premature_tx) as Arc<dyn HttpTransport>,
                t0 + Duration::from_millis(offset_ms),
            )
            .err()
            .expect("premature retry during cooldown must be rejected");
        match rejected {
            CooldownError::CoolingDown {
                plugin_id,
                remaining_ms,
            } => {
                assert_eq!(plugin_id, LRCLIB_ID);
                assert_eq!(remaining_ms, expected_remaining_ms);
            }
            other => panic!("expected CoolingDown rejection, got {other:?}"),
        }
    }
    assert_eq!(
        premature_calls.load(Ordering::SeqCst),
        0,
        "cooldown gate must reject premature retries before guest/transport entry"
    );

    // Peer plugin (YTM) is completely unaffected mid-cooldown: search + resolve succeed.
    let mid = t0 + Duration::from_millis(2_500);
    assert!(cooldown.remaining_at(YTM_ID, mid).is_none());
    let (ytm_search_tx, ytm_search_calls) =
        CountingTransport::new(ScriptedReply::recorded(YTM_FIXTURE, YTM_ID));
    let search_out: SearchOutput = cooldown
        .invoke_with_custom_transport_at(
            &runtime,
            YTM_ID,
            "search",
            &search_input(),
            ytm_search_tx,
            mid,
        )
        .expect("YTM search must remain unaffected during LRCLIB cooldown");
    assert_eq!(search_out.query, search_input().query);
    assert!(!search_out.items.is_empty());
    assert!(ytm_search_calls.load(Ordering::SeqCst) >= 1);

    let (ytm_resolve_tx, ytm_resolve_calls) =
        CountingTransport::new(ScriptedReply::recorded(YTM_FIXTURE, YTM_ID));
    let resolve_out: ResolveOutput = cooldown
        .invoke_with_custom_transport_at(
            &runtime,
            YTM_ID,
            "resolve",
            &resolve_input(),
            ytm_resolve_tx,
            mid,
        )
        .expect("YTM resolve must remain unaffected during LRCLIB cooldown");
    assert_eq!(resolve_out.provider_id, "BSTsnWoslP4");
    assert!(!resolve_out.streams.is_empty());
    assert!(ytm_resolve_calls.load(Ordering::SeqCst) >= 1);

    // Once LRCLIB's cooldown expires at t0 + 5_000 ms, LRCLIB recovers cleanly.
    let after_lrclib = t0 + Duration::from_millis(5_000);
    let (lrclib_ok_tx, lrclib_ok_calls) =
        CountingTransport::new(ScriptedReply::recorded(LRCLIB_FIXTURE, LRCLIB_ID));
    let lyrics_out: LyricsOutput = cooldown
        .invoke_with_custom_transport_at(
            &runtime,
            LRCLIB_ID,
            "lyrics",
            &lyrics_input(),
            lrclib_ok_tx,
            after_lrclib,
        )
        .expect("LRCLIB must recover immediately once cooldown expires");
    assert_eq!(lyrics_out.provider_id, "19080");
    assert!(lyrics_out.synced_lyrics.is_some());
    assert_eq!(lrclib_ok_calls.load(Ordering::SeqCst), 1);
    assert!(cooldown.remaining_at(LRCLIB_ID, after_lrclib).is_none());

    // --- Direction 2: YTM rate-limited (Retry-After: 8 -> 8_000 ms) ---
    let t1 = after_lrclib + Duration::from_secs(1);
    let (ytm_429, ytm_429_calls) = CountingTransport::new(ScriptedReply::Status(
        429,
        headers(&[("retry-after", "8")]),
        b"Too Many Requests",
    ));
    let err = cooldown
        .invoke_with_custom_transport_at::<_, SearchOutput>(
            &runtime,
            YTM_ID,
            "search",
            &search_input(),
            ytm_429,
            t1,
        )
        .err()
        .expect("429 must fail YTM invocation");
    match err {
        CooldownError::Host(HostError::Domain(e)) => {
            assert_eq!(e.code, ErrorCode::RateLimited);
            assert_eq!(e.retry_after_ms, Some(8_000));
        }
        other => panic!("expected Host(Domain(RateLimited)) for YTM, got {other:?}"),
    }
    assert_eq!(ytm_429_calls.load(Ordering::SeqCst), 1);

    // Both YTM search and YTM resolve are gated during YTM's cooldown with 0 transport calls.
    let (ytm_premature_tx, ytm_premature_calls) =
        CountingTransport::new(ScriptedReply::recorded(YTM_FIXTURE, YTM_ID));
    let rej_search = cooldown
        .invoke_with_custom_transport_at::<_, SearchOutput>(
            &runtime,
            YTM_ID,
            "search",
            &search_input(),
            Arc::clone(&ytm_premature_tx) as Arc<dyn HttpTransport>,
            t1 + Duration::from_millis(100),
        )
        .err()
        .expect("YTM search must be rejected during cooldown");
    assert!(matches!(
        rej_search,
        CooldownError::CoolingDown {
            ref plugin_id,
            remaining_ms: 7_900
        } if plugin_id == YTM_ID
    ));
    let rej_resolve = cooldown
        .invoke_with_custom_transport_at::<_, ResolveOutput>(
            &runtime,
            YTM_ID,
            "resolve",
            &resolve_input(),
            ytm_premature_tx,
            t1 + Duration::from_millis(7_999),
        )
        .err()
        .expect("YTM resolve must be rejected during cooldown");
    assert!(matches!(
        rej_resolve,
        CooldownError::CoolingDown {
            ref plugin_id,
            remaining_ms: 1
        } if plugin_id == YTM_ID
    ));
    assert_eq!(ytm_premature_calls.load(Ordering::SeqCst), 0);

    // LRCLIB remains completely unaffected while YTM is cooling down.
    let (lrclib_peer_tx, lrclib_peer_calls) =
        CountingTransport::new(ScriptedReply::recorded(LRCLIB_FIXTURE, LRCLIB_ID));
    let peer_lyrics: LyricsOutput = cooldown
        .invoke_with_custom_transport_at(
            &runtime,
            LRCLIB_ID,
            "lyrics",
            &lyrics_input(),
            lrclib_peer_tx,
            t1 + Duration::from_millis(4_000),
        )
        .expect("LRCLIB must remain unaffected during YTM cooldown");
    assert_eq!(peer_lyrics.provider_id, "19080");
    assert_eq!(lrclib_peer_calls.load(Ordering::SeqCst), 1);

    // Once YTM's cooldown expires at t1 + 8_000 ms, YTM search & resolve recover cleanly.
    let after_ytm = t1 + Duration::from_millis(8_000);
    let (ytm_ok_tx, ytm_ok_calls) =
        CountingTransport::new(ScriptedReply::recorded(YTM_FIXTURE, YTM_ID));
    let recovered: ResolveOutput = cooldown
        .invoke_with_custom_transport_at(
            &runtime,
            YTM_ID,
            "resolve",
            &resolve_input(),
            ytm_ok_tx,
            after_ytm,
        )
        .expect("YTM must recover once cooldown expires");
    assert_eq!(recovered.provider_id, "BSTsnWoslP4");
    assert!(ytm_ok_calls.load(Ordering::SeqCst) >= 1);
    assert!(cooldown.remaining_at(YTM_ID, after_ytm).is_none());
}

/// Non-rate-limit errors (503 Transient, PolicyDenied) never arm the rate-limit
/// cooldown gate, a shorter deadline never truncates a longer active cooldown,
/// and the real-clock `invoke_with_custom_transport` enforces wall-clock expiry.
#[test]
fn rate_limit_cooldown_ignores_non_rate_limit_errors_and_honors_wall_clock_expiry() {
    let runtime = dual_runtime();
    let cooldown = PluginCooldown::new();
    let t0 = Instant::now();

    // HTTP 503 with Retry-After is Transient, not RateLimited: does not arm gate.
    let (tx_503, calls_503) = CountingTransport::new(ScriptedReply::Status(
        503,
        headers(&[("retry-after", "7")]),
        br#"{"name":"ServerOverloaded"}"#,
    ));
    let err = cooldown
        .invoke_with_custom_transport_at::<_, LyricsOutput>(
            &runtime,
            LRCLIB_ID,
            "lyrics",
            &lyrics_input(),
            tx_503,
            t0,
        )
        .err()
        .expect("503 must fail");
    assert!(matches!(
        err,
        CooldownError::Host(HostError::Domain(ref e)) if e.code == ErrorCode::Transient
    ));
    assert_eq!(calls_503.load(Ordering::SeqCst), 1);
    assert!(cooldown.remaining_at(LRCLIB_ID, t0).is_none());

    // PolicyDenied does not arm the cooldown gate.
    let (tx_deny, calls_deny) = CountingTransport::new(ScriptedReply::Deny);
    let err = cooldown
        .invoke_with_custom_transport_at::<_, LyricsOutput>(
            &runtime,
            LRCLIB_ID,
            "lyrics",
            &lyrics_input(),
            tx_deny,
            t0,
        )
        .err()
        .expect("PolicyDenied must fail");
    assert!(matches!(
        err,
        CooldownError::Host(HostError::PolicyDenied(_))
    ));
    assert_eq!(calls_deny.load(Ordering::SeqCst), 1);
    assert!(cooldown.remaining_at(LRCLIB_ID, t0).is_none());

    // Monotonic deadline: a shorter cooldown never shortens an already longer one.
    cooldown.record_cooldown_at(LRCLIB_ID, 5_000, t0);
    cooldown.record_cooldown_at(LRCLIB_ID, 1_000, t0);
    assert_eq!(
        cooldown.remaining_at(LRCLIB_ID, t0),
        Some(Duration::from_millis(5_000))
    );
    cooldown.clear(LRCLIB_ID);
    assert!(cooldown.remaining_at(LRCLIB_ID, t0).is_none());

    // Real-clock gate: Retry-After: 1 arms a 1s cooldown, rejects premature call
    // with 0 transport calls, keeps YTM healthy, and recovers after expiry.
    let (tx_429_real, calls_429_real) = CountingTransport::new(ScriptedReply::Status(
        429,
        headers(&[("retry-after", "1")]),
        b"Too Many Requests",
    ));
    let err = cooldown
        .invoke_with_custom_transport::<_, LyricsOutput>(
            &runtime,
            LRCLIB_ID,
            "lyrics",
            &lyrics_input(),
            tx_429_real,
        )
        .err()
        .expect("real-clock 429 must fail");
    assert!(matches!(
        err,
        CooldownError::Host(HostError::Domain(ref e))
            if e.code == ErrorCode::RateLimited && e.retry_after_ms == Some(1_000)
    ));
    assert_eq!(calls_429_real.load(Ordering::SeqCst), 1);
    assert!(cooldown.remaining(LRCLIB_ID).is_some());

    let (tx_blocked, calls_blocked) =
        CountingTransport::new(ScriptedReply::recorded(LRCLIB_FIXTURE, LRCLIB_ID));
    let rej = cooldown
        .invoke_with_custom_transport::<_, LyricsOutput>(
            &runtime,
            LRCLIB_ID,
            "lyrics",
            &lyrics_input(),
            tx_blocked,
        )
        .err()
        .expect("immediate real-clock retry must be blocked");
    assert!(matches!(
        rej,
        CooldownError::CoolingDown { ref plugin_id, remaining_ms }
            if plugin_id == LRCLIB_ID && remaining_ms > 0
    ));
    assert_eq!(calls_blocked.load(Ordering::SeqCst), 0);

    // Wait just past the 1s cooldown and confirm recovery on the real clock.
    if let Some(rem) = cooldown.remaining(LRCLIB_ID) {
        std::thread::sleep(rem + Duration::from_millis(20));
    }
    let (tx_recovered, calls_recovered) =
        CountingTransport::new(ScriptedReply::recorded(LRCLIB_FIXTURE, LRCLIB_ID));
    let out: LyricsOutput = cooldown
        .invoke_with_custom_transport(
            &runtime,
            LRCLIB_ID,
            "lyrics",
            &lyrics_input(),
            tx_recovered,
        )
        .expect("real-clock LRCLIB call must succeed after cooldown expires");
    assert_eq!(out.provider_id, "19080");
    assert_eq!(calls_recovered.load(Ordering::SeqCst), 1);
}

// ---------------------------------------------------------------------------
// (b) High-concurrency chaos stress test (8 workers, >= 40 invocations)
// ---------------------------------------------------------------------------

/// Spawns 8 concurrent worker threads on one shared `PluginRuntime` running
/// mixed YTM search, YTM resolve, LRCLIB lyrics, transient 503, 429 rate-limit,
/// pre-admission `CallCancel`, and mid-flight YTM deactivation/reactivation
/// across >= 40 total invocations. Asserts zero panics, zero deadlocks, strict
/// per-call/per-plugin error isolation, and clean restoration after reactivation.
#[test]
fn high_concurrency_chaos_stress_eight_workers() {
    let runtime = dual_runtime();
    let rt = &runtime;
    let lrclib_grant = runtime.grant_for(LRCLIB_ID).expect("live LRCLIB grant");
    let start = Barrier::new(8);
    let total_invocations = AtomicUsize::new(0);
    let lrclib_ok_count = AtomicUsize::new(0);
    let ytm_ok_count = AtomicUsize::new(0);
    let ytm_revoked_or_uninstalled = AtomicUsize::new(0);
    let transient_503_count = AtomicUsize::new(0);
    let rate_limit_429_count = AtomicUsize::new(0);
    let cancelled_count = AtomicUsize::new(0);

    std::thread::scope(|scope| {
        // Worker 0: 8 YTM search calls under concurrent YTM churn.
        scope.spawn(|| {
            start.wait();
            for _ in 0..8 {
                let tx = Arc::new(
                    FixtureTransport::from_embedded(YTM_FIXTURE, YTM_ID).expect("YTM fixture"),
                );
                total_invocations.fetch_add(1, Ordering::SeqCst);
                match rt.invoke_with_custom_transport::<_, SearchOutput>(
                    YTM_ID,
                    "search",
                    &search_input(),
                    tx,
                ) {
                    Ok(out) => {
                        assert_eq!(out.query, search_input().query);
                        assert!(!out.items.is_empty());
                        assert!(out.items.iter().all(|i| i.kind == "track"));
                        ytm_ok_count.fetch_add(1, Ordering::SeqCst);
                    }
                    Err(HostError::NotInstalled(id)) => {
                        assert_eq!(id, YTM_ID);
                        ytm_revoked_or_uninstalled.fetch_add(1, Ordering::SeqCst);
                    }
                    Err(HostError::Revoked) => {
                        ytm_revoked_or_uninstalled.fetch_add(1, Ordering::SeqCst);
                    }
                    Err(other) => panic!("worker 0 unexpected YTM search error: {other:?}"),
                }
            }
        });

        // Worker 1: 8 YTM resolve calls under concurrent YTM churn.
        scope.spawn(|| {
            start.wait();
            for _ in 0..8 {
                let tx = Arc::new(
                    FixtureTransport::from_embedded(YTM_FIXTURE, YTM_ID).expect("YTM fixture"),
                );
                total_invocations.fetch_add(1, Ordering::SeqCst);
                match rt.invoke_with_custom_transport::<_, ResolveOutput>(
                    YTM_ID,
                    "resolve",
                    &resolve_input(),
                    tx,
                ) {
                    Ok(out) => {
                        assert_eq!(out.provider_id, "BSTsnWoslP4");
                        assert!(!out.streams.is_empty());
                        assert!(out.streams.iter().all(|s| s.url.starts_with("https://")));
                        ytm_ok_count.fetch_add(1, Ordering::SeqCst);
                    }
                    Err(HostError::NotInstalled(id)) => {
                        assert_eq!(id, YTM_ID);
                        ytm_revoked_or_uninstalled.fetch_add(1, Ordering::SeqCst);
                    }
                    Err(HostError::Revoked) => {
                        ytm_revoked_or_uninstalled.fetch_add(1, Ordering::SeqCst);
                    }
                    Err(other) => panic!("worker 1 unexpected YTM resolve error: {other:?}"),
                }
            }
        });

        // Worker 2: 8 healthy LRCLIB lyrics calls — LRCLIB is never deactivated so ALL must succeed.
        scope.spawn(|| {
            start.wait();
            for _ in 0..8 {
                let tx = Arc::new(
                    FixtureTransport::from_embedded(LRCLIB_FIXTURE, LRCLIB_ID)
                        .expect("LRCLIB fixture"),
                );
                total_invocations.fetch_add(1, Ordering::SeqCst);
                let out: LyricsOutput = rt
                    .invoke_with_custom_transport(LRCLIB_ID, "lyrics", &lyrics_input(), tx)
                    .expect("worker 2 LRCLIB call must stay isolated from YTM churn and peer errors");
                assert_eq!(out.provider_id, "19080");
                assert_eq!(out.track_name, "Bohemian Rhapsody");
                assert!(out.synced_lyrics.is_some());
                lrclib_ok_count.fetch_add(1, Ordering::SeqCst);
            }
        });

        // Worker 3: 8 more concurrent healthy LRCLIB lyrics calls — ALL must succeed.
        scope.spawn(|| {
            start.wait();
            for _ in 0..8 {
                let tx = Arc::new(
                    FixtureTransport::from_embedded(LRCLIB_FIXTURE, LRCLIB_ID)
                        .expect("LRCLIB fixture"),
                );
                total_invocations.fetch_add(1, Ordering::SeqCst);
                let out: LyricsOutput = rt
                    .invoke_with_custom_transport(LRCLIB_ID, "lyrics", &lyrics_input(), tx)
                    .expect("worker 3 LRCLIB call must stay isolated from chaos");
                assert_eq!(out.provider_id, "19080");
                assert_eq!(out.artist_name, "Queen");
                assert!(!out.instrumental);
                lrclib_ok_count.fetch_add(1, Ordering::SeqCst);
            }
        });

        // Worker 4: 8 scripted HTTP 503 transient failures across LRCLIB and YTM.
        scope.spawn(|| {
            start.wait();
            for i in 0..8 {
                let (tx, _) = CountingTransport::new(ScriptedReply::Status(
                    503,
                    headers(&[("retry-after", "3")]),
                    br#"{"name":"ServerOverloaded"}"#,
                ));
                total_invocations.fetch_add(1, Ordering::SeqCst);
                if i % 2 == 0 {
                    let err = rt
                        .invoke_with_custom_transport::<_, LyricsOutput>(
                            LRCLIB_ID,
                            "lyrics",
                            &lyrics_input(),
                            tx,
                        )
                        .err()
                        .expect("503 on LRCLIB must fail");
                    match err {
                        HostError::Domain(e) => {
                            assert_eq!(e.code, ErrorCode::Transient);
                            assert_eq!(e.retry_after_ms, Some(3_000));
                            transient_503_count.fetch_add(1, Ordering::SeqCst);
                        }
                        other => panic!("worker 4 unexpected LRCLIB 503 error: {other:?}"),
                    }
                } else {
                    let err = rt
                        .invoke_with_custom_transport::<_, SearchOutput>(
                            YTM_ID,
                            "search",
                            &search_input(),
                            tx,
                        )
                        .err()
                        .expect("503 on YTM must fail");
                    match err {
                        HostError::Domain(e) => {
                            assert_eq!(
                                e.code, ErrorCode::Transient,
                                "expected Transient for YTM 503, got {:?}",
                                e.code
                            );
                            transient_503_count.fetch_add(1, Ordering::SeqCst);
                        }
                        HostError::NotInstalled(id) => {
                            assert_eq!(id, YTM_ID);
                            ytm_revoked_or_uninstalled.fetch_add(1, Ordering::SeqCst);
                        }
                        HostError::Revoked => {
                            ytm_revoked_or_uninstalled.fetch_add(1, Ordering::SeqCst);
                        }
                        other => panic!("worker 4 unexpected YTM 503 error: {other:?}"),
                    }
                }
            }
        });

        // Worker 5: 8 scripted HTTP 429 rate-limit failures on LRCLIB.
        scope.spawn(|| {
            start.wait();
            for _ in 0..8 {
                let (tx, _) = CountingTransport::new(ScriptedReply::Status(
                    429,
                    headers(&[("retry-after", "4")]),
                    b"Too Many Requests",
                ));
                total_invocations.fetch_add(1, Ordering::SeqCst);
                let err = rt
                    .invoke_with_custom_transport::<_, LyricsOutput>(
                        LRCLIB_ID,
                        "lyrics",
                        &lyrics_input(),
                        tx,
                    )
                    .err()
                    .expect("429 on LRCLIB must fail");
                match err {
                    HostError::Domain(e) => {
                        assert_eq!(e.code, ErrorCode::RateLimited);
                        assert_eq!(e.retry_after_ms, Some(4_000));
                        rate_limit_429_count.fetch_add(1, Ordering::SeqCst);
                    }
                    other => panic!("worker 5 unexpected LRCLIB 429 error: {other:?}"),
                }
            }
        });

        // Worker 6: 8 pre-admission CallCancel invocations across LRCLIB and YTM.
        scope.spawn(|| {
            let executor = tokio::runtime::Builder::new_current_thread()
                .build()
                .expect("local tokio runtime");
            start.wait();
            for i in 0..8 {
                let cancel = CallCancel::new();
                cancel.cancel();
                let plugin_id = if i % 2 == 0 { LRCLIB_ID } else { YTM_ID };
                total_invocations.fetch_add(1, Ordering::SeqCst);
                let res = rt.invoke::<_, serde_json::Value>(
                    plugin_id,
                    "manifest",
                    &serde_json::json!({}),
                    cancel,
                    executor.handle().clone(),
                );
                match res {
                    Err(HostError::Cancelled) => {
                        cancelled_count.fetch_add(1, Ordering::SeqCst);
                    }
                    Err(HostError::NotInstalled(id)) if plugin_id == YTM_ID && id == YTM_ID => {
                        ytm_revoked_or_uninstalled.fetch_add(1, Ordering::SeqCst);
                    }
                    other => panic!("worker 6 unexpected cancel result for {plugin_id}: {other:?}"),
                }
            }
        });

        // Worker 7: 3 cycles of mid-flight YTM deactivation & reactivation churn.
        scope.spawn(|| {
            start.wait();
            for _ in 0..3 {
                // Trigger a real mid-flight revocation of a gated YTM call.
                let (entered_tx, entered_rx) = channel();
                let gated = Arc::new(GatedTransport::new(
                    entered_tx,
                    ScriptedReply::recorded(YTM_FIXTURE, YTM_ID),
                ));
                total_invocations.fetch_add(1, Ordering::SeqCst);
                std::thread::scope(|inner| {
                    let inflight = inner.spawn(move || {
                        rt.invoke_with_custom_transport::<_, SearchOutput>(
                            YTM_ID,
                            "search",
                            &search_input(),
                            gated,
                        )
                    });
                    let release = entered_rx
                        .recv_timeout(WAIT)
                        .expect("gated YTM call entered transport");
                    rt.deactivate(YTM_ID);
                    assert!(!rt.is_active(YTM_ID));
                    release.send(()).expect("release gated YTM call");
                    let res = inflight.join().expect("gated call did not panic");
                    assert!(
                        matches!(res, Err(HostError::Revoked)),
                        "mid-flight deactivated YTM call must fail with Revoked, got {res:?}"
                    );
                    ytm_revoked_or_uninstalled.fetch_add(1, Ordering::SeqCst);
                });

                // While deactivated, a direct YTM call must refuse with NotInstalled.
                total_invocations.fetch_add(1, Ordering::SeqCst);
                let tx = Arc::new(
                    FixtureTransport::from_embedded(YTM_FIXTURE, YTM_ID).expect("YTM fixture"),
                );
                let refused = rt
                    .invoke_with_custom_transport::<_, ResolveOutput>(
                        YTM_ID,
                        "resolve",
                        &resolve_input(),
                        tx,
                    )
                    .err()
                    .expect("deactivated YTM must refuse");
                assert!(matches!(refused, HostError::NotInstalled(id) if id == YTM_ID));
                ytm_revoked_or_uninstalled.fetch_add(1, Ordering::SeqCst);

                // Reactivate YTM and confirm service returns cleanly.
                activate_ytm(rt);
                assert!(rt.is_active(YTM_ID));
            }
        });
    });

    assert!(
        total_invocations.load(Ordering::SeqCst) >= 40,
        "expected >= 40 total invocations, got {}",
        total_invocations.load(Ordering::SeqCst)
    );
    assert_eq!(
        lrclib_ok_count.load(Ordering::SeqCst),
        16,
        "all 16 healthy LRCLIB worker calls must succeed without error"
    );
    assert!(transient_503_count.load(Ordering::SeqCst) >= 4);
    assert_eq!(rate_limit_429_count.load(Ordering::SeqCst), 8);
    assert!(cancelled_count.load(Ordering::SeqCst) >= 4);
    assert!(ytm_revoked_or_uninstalled.load(Ordering::SeqCst) >= 6);

    // LRCLIB's original grant was never revoked across the entire storm.
    assert!(!lrclib_grant.is_revoked());
    assert!(runtime.is_active(LRCLIB_ID));
    assert!(runtime.is_active(YTM_ID));

    // Clean full service restoration after reactivation.
    assert_recovers(&runtime);
    assert_search_recovers(&runtime);
    assert_resolve_recovers(&runtime);
}

// ---------------------------------------------------------------------------
// (c) Provider substitution / rollback safety under load
// ---------------------------------------------------------------------------

/// Deactivating and reactivating one plugin repeatedly under active peer load
/// — in both directions — and rejecting a tampered persisted substitution never
/// corrupts the peer plugin's grant or response parsing, and cleanly restores
/// the substituted/rolled-back plugin.
#[test]
fn provider_substitution_and_rollback_safety_under_load() {
    let runtime = dual_runtime();
    let rt = &runtime;

    // --- Phase 1: Repeated YTM deactivate/reactivate under 4-thread LRCLIB load ---
    let lrclib_grant = runtime.grant_for(LRCLIB_ID).expect("live LRCLIB grant");
    let ytm_grant_initial = runtime.grant_for(YTM_ID).expect("live YTM grant");
    let stop_phase1 = AtomicBool::new(false);
    let lrclib_parsed_ok = AtomicUsize::new(0);
    let phase1_ready = Barrier::new(5);

    std::thread::scope(|scope| {
        for _ in 0..4 {
            scope.spawn(|| {
                phase1_ready.wait();
                while !stop_phase1.load(Ordering::SeqCst) {
                    let tx = Arc::new(
                        FixtureTransport::from_embedded(LRCLIB_FIXTURE, LRCLIB_ID)
                            .expect("LRCLIB fixture"),
                    );
                    let out: LyricsOutput = rt
                        .invoke_with_custom_transport(LRCLIB_ID, "lyrics", &lyrics_input(), tx)
                        .expect("LRCLIB must never fail during YTM substitution");
                    assert_eq!(out.provider_id, "19080");
                    assert_eq!(out.track_name, "Bohemian Rhapsody");
                    assert_eq!(out.artist_name, "Queen");
                    assert!(!out.instrumental);
                    assert!(out.synced_lyrics.is_some());
                    lrclib_parsed_ok.fetch_add(1, Ordering::SeqCst);
                }
            });
        }

        phase1_ready.wait();
        for _ in 0..6 {
            let prev = rt.grant_for(YTM_ID).expect("live YTM grant before deactivate");
            rt.deactivate(YTM_ID);
            assert!(prev.is_revoked());
            assert!(!rt.is_active(YTM_ID));
            assert!(!lrclib_grant.is_revoked());
            activate_ytm(rt);
            assert!(rt.is_active(YTM_ID));
            assert_search_recovers(rt);
            assert_resolve_recovers(rt);
        }
        stop_phase1.store(true, Ordering::SeqCst);
    });

    assert!(lrclib_parsed_ok.load(Ordering::SeqCst) >= 8);
    assert!(!lrclib_grant.is_revoked());
    assert!(ytm_grant_initial.is_revoked());
    assert!(runtime.is_active(LRCLIB_ID) && runtime.is_active(YTM_ID));

    // --- Phase 2: Repeated LRCLIB deactivate/reactivate under 4-thread YTM load ---
    let ytm_grant = runtime.grant_for(YTM_ID).expect("live YTM grant");
    let lrclib_grant_initial = runtime.grant_for(LRCLIB_ID).expect("live LRCLIB grant");
    let stop_phase2 = AtomicBool::new(false);
    let ytm_parsed_ok = AtomicUsize::new(0);
    let phase2_ready = Barrier::new(5);
    let p2_stop = &stop_phase2;
    let p2_ok = &ytm_parsed_ok;
    let p2_ready = &phase2_ready;

    std::thread::scope(|scope| {
        for worker_idx in 0..4 {
            scope.spawn(move || {
                p2_ready.wait();
                let mut iter = 0usize;
                while !p2_stop.load(Ordering::SeqCst) {
                    let tx = Arc::new(
                        FixtureTransport::from_embedded(YTM_FIXTURE, YTM_ID).expect("YTM fixture"),
                    );
                    if (worker_idx + iter) % 2 == 0 {
                        let out: SearchOutput = rt
                            .invoke_with_custom_transport(YTM_ID, "search", &search_input(), tx)
                            .expect("YTM search must never fail during LRCLIB substitution");
                        assert_eq!(out.query, search_input().query);
                        assert!(!out.items.is_empty());
                        assert!(out.items.iter().all(|i| i.kind == "track"));
                    } else {
                        let out: ResolveOutput = rt
                            .invoke_with_custom_transport(YTM_ID, "resolve", &resolve_input(), tx)
                            .expect("YTM resolve must never fail during LRCLIB substitution");
                        assert_eq!(out.provider_id, "BSTsnWoslP4");
                        assert!(!out.streams.is_empty());
                        assert!(out.streams.iter().all(|s| s.url.starts_with("https://")));
                    }
                    p2_ok.fetch_add(1, Ordering::SeqCst);
                    iter += 1;
                }
            });
        }

        phase2_ready.wait();
        for _ in 0..6 {
            let prev = rt
                .grant_for(LRCLIB_ID)
                .expect("live LRCLIB grant before deactivate");
            rt.deactivate(LRCLIB_ID);
            assert!(prev.is_revoked());
            assert!(!rt.is_active(LRCLIB_ID));
            assert!(!ytm_grant.is_revoked());
            activate_lrclib(rt);
            assert!(rt.is_active(LRCLIB_ID));
            assert_recovers(rt);
        }
        stop_phase2.store(true, Ordering::SeqCst);
    });

    assert!(ytm_parsed_ok.load(Ordering::SeqCst) >= 8);
    assert!(!ytm_grant.is_revoked());
    assert!(lrclib_grant_initial.is_revoked());
    assert!(runtime.is_active(LRCLIB_ID) && runtime.is_active(YTM_ID));

    // --- Phase 3: Failed persisted substitution rollback under live peer load ---
    let trust = TempTrustDir::new("rollback");
    let persisted_rt = PluginRuntime::with_trust_dir(Limits::default(), Some(trust.path()));
    let verification = persisted_rt
        .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, index_time())
        .expect("verify signed catalog for trust dir");
    let lrclib_entry = verification
        .index
        .payload()
        .plugins
        .iter()
        .find(|p| p.id == LRCLIB_ID)
        .expect("LRCLIB entry")
        .clone();
    persisted_rt
        .activate(&verification.index, YTM_ID, YTM_WASM)
        .expect("activate YTM");
    persisted_rt
        .activate(&verification.index, LRCLIB_ID, LRCLIB_WASM)
        .expect("activate LRCLIB");

    let prt = &persisted_rt;
    let peer_ytm_grant = persisted_rt.grant_for(YTM_ID).expect("live YTM grant");
    let stop_phase3 = AtomicBool::new(false);
    let peer_calls_phase3 = AtomicUsize::new(0);
    let phase3_ready = Barrier::new(2);

    std::thread::scope(|scope| {
        scope.spawn(|| {
            phase3_ready.wait();
            while !stop_phase3.load(Ordering::SeqCst) {
                assert_search_recovers(prt);
                assert_resolve_recovers(prt);
                peer_calls_phase3.fetch_add(1, Ordering::SeqCst);
            }
        });

        phase3_ready.wait();
        // Deactivate LRCLIB and attempt substitution with a bogus SHA-256 digest:
        // must fail closed without touching YTM's grant or responses.
        prt.deactivate(LRCLIB_ID);
        assert!(!prt.is_active(LRCLIB_ID));
        let mut evicted = Vec::new();
        let bad_sha = "0".repeat(64);
        let rejected = prt.reactivate_persisted(
            TRUST_ANCHOR,
            &[KEYS],
            INDEX,
            LRCLIB_ID,
            &lrclib_entry.version,
            &bad_sha,
            LRCLIB_WASM,
            &mut evicted,
        );
        assert!(
            matches!(
                rejected,
                Err(HostError::BadSignature(_) | HostError::Trust { .. })
                    | Ok(ReactivationOutcome::Evicted { .. })
            ),
            "tampered substitution must fail closed, got {rejected:?}"
        );
        assert!(!prt.is_active(LRCLIB_ID));
        assert!(!peer_ytm_grant.is_revoked());

        // Roll back to the verified pinned LRCLIB release offline.
        evicted.clear();
        let rolled_back = prt
            .reactivate_persisted(
                TRUST_ANCHOR,
                &[KEYS],
                INDEX,
                LRCLIB_ID,
                &lrclib_entry.version,
                &lrclib_entry.sha256,
                LRCLIB_WASM,
                &mut evicted,
            )
            .expect("rollback to verified LRCLIB must succeed");
        assert!(matches!(
            rolled_back,
            ReactivationOutcome::Active { .. } | ReactivationOutcome::ActiveWithUpdate { .. }
        ));
        assert!(prt.is_active(LRCLIB_ID));
        assert_recovers(prt);
        stop_phase3.store(true, Ordering::SeqCst);
    });

    assert!(peer_calls_phase3.load(Ordering::SeqCst) >= 1);
    assert!(!peer_ytm_grant.is_revoked());
    assert!(persisted_rt.is_active(YTM_ID) && persisted_rt.is_active(LRCLIB_ID));
    assert_recovers(&persisted_rt);
    assert_search_recovers(&persisted_rt);
    assert_resolve_recovers(&persisted_rt);
}
