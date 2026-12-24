//! End-to-end multi-provider journey probes on one shared `PluginRuntime` with
//! both signed guests (YTM 0.4.1 + LRCLIB 0.3.0) activated. Each test runs
//! concurrent cross-provider calls where one provider fails partially (HTTP 429)
//! or is deactivated mid-flight, and verifies that failures stay isolated per
//! call and per plugin: the peer provider completes cleanly, both grants remain
//! intact (or fail closed for the deactivated plugin), and recovery works
//! without reactivation of the unaffected peer. All transports are offline and
//! deterministic; all channel waits are bounded by `WAIT`.
use super::test_support::*;
use super::*;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{channel, Sender};
use std::time::Duration;
use vehicoule_contract::ErrorCode;
use vehicoule_plugins_host::HostError;

const WAIT: Duration = Duration::from_secs(10);

/// One scripted offline reply returned once the gate opens.
enum Reply {
    Recorded(FixtureTransport),
    Status(u16, BTreeMap<String, String>, &'static [u8]),
}

impl Reply {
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
        }
    }
}

/// Blocks the first request until the test releases it, then answers scripted.
struct GatedTransport {
    entered: Sender<Sender<()>>,
    first: AtomicBool,
    reply: Reply,
}

impl GatedTransport {
    fn new(entered: Sender<Sender<()>>, reply: Reply) -> Self {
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

fn headers(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs
        .iter()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect()
}

/// Reactivate the signed YTM guest after a deactivation, mirroring
/// `activate_lrclib` in `test_support`.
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

/// Concurrent YTM search + LRCLIB lyrics on one shared runtime where LRCLIB
/// receives HTTP 429 (`Retry-After: 5`) while YTM search succeeds cleanly.
/// YTM returns valid hits, LRCLIB surfaces the typed `RateLimited` domain error
/// with `retry_after_ms: Some(5_000)`, both grants remain intact, and a
/// subsequent LRCLIB call with 200 OK succeeds without reactivation.
#[test]
fn concurrent_search_and_lyrics_with_partial_rate_limit() {
    let runtime = dual_runtime();
    let rt = &runtime;
    let lrclib_grant = runtime.grant_for(LRCLIB_ID).expect("live LRCLIB grant");
    let ytm_grant = runtime.grant_for(YTM_ID).expect("live YTM grant");
    std::thread::scope(|scope| {
        let (entered, gate) = channel();
        let transport = Arc::new(GatedTransport::new(
            entered,
            Reply::Status(429, headers(&[("retry-after", "5")]), b"Too Many Requests"),
        ));
        let call_a = scope.spawn(move || {
            rt.invoke_with_custom_transport::<_, LyricsOutput>(
                LRCLIB_ID,
                "lyrics",
                &lyrics_input(),
                transport,
            )
        });
        let release = gate.recv_timeout(WAIT).expect("call A entered its transport");
        // Call B (YTM search) completes cleanly while call A is blocked.
        assert_search_recovers(rt);
        release.send(()).expect("release call A");
        let err = call_a.join().unwrap().err().expect("call A must fail");
        match &err {
            HostError::Domain(e) => {
                assert_eq!(e.code, ErrorCode::RateLimited);
                assert_eq!(e.retry_after_ms, Some(5_000));
                assert_eq!(e.provider_code.as_deref(), Some("HTTP_429"));
                assert_eq!(e.retryable, Some(true));
            }
            other => panic!("expected domain rate limit, got {other:?}"),
        }
    });
    // Both grants remain intact and both plugins stay active.
    assert!(!lrclib_grant.is_revoked());
    assert!(!ytm_grant.is_revoked());
    assert!(runtime.is_active(LRCLIB_ID) && runtime.is_active(YTM_ID));
    // A subsequent LRCLIB call with 200 OK succeeds without reactivation.
    assert_recovers(&runtime);
    assert_search_recovers(&runtime);
}

/// Cross-provider deactivation isolation under concurrent load: YTM is
/// deactivated mid-flight while LRCLIB completes its lyrics fetch on the same
/// runtime. The in-flight YTM call fails closed (`Revoked`), subsequent YTM
/// calls refuse with `NotInstalled`, LRCLIB delivers its timed lyrics cleanly
/// throughout, and reactivating YTM restores search + resolution cleanly.
#[test]
fn cross_provider_deactivation_isolation_under_concurrent_load() {
    let runtime = dual_runtime();
    let rt = &runtime;
    let lrclib_grant = runtime.grant_for(LRCLIB_ID).expect("live LRCLIB grant");
    let ytm_grant = runtime.grant_for(YTM_ID).expect("live YTM grant");
    std::thread::scope(|scope| {
        let (entered, gate) = channel();
        let transport = Arc::new(GatedTransport::new(
            entered,
            Reply::recorded(YTM_FIXTURE, YTM_ID),
        ));
        let call_a = scope.spawn(move || {
            rt.invoke_with_custom_transport::<_, SearchOutput>(
                YTM_ID,
                "search",
                &search_input(),
                transport,
            )
        });
        let release = gate.recv_timeout(WAIT).expect("call A entered its transport");
        // Call B (LRCLIB lyrics) completes cleanly while call A is blocked.
        assert_recovers(rt);
        // Deactivate YTM mid-flight; the blocked call must fail closed.
        rt.deactivate(YTM_ID);
        assert!(!rt.is_active(YTM_ID));
        release.send(()).expect("release call A");
        assert!(matches!(call_a.join().unwrap(), Err(HostError::Revoked)));
    });
    // LRCLIB was never touched: grant intact, plugin warm, lyrics deliver.
    assert!(!lrclib_grant.is_revoked());
    assert!(runtime.is_active(LRCLIB_ID));
    assert_recovers(&runtime);
    // YTM fails closed until reactivated.
    assert!(ytm_grant.is_revoked());
    let transport = Arc::new(
        FixtureTransport::from_embedded(YTM_FIXTURE, YTM_ID).expect("embedded YTM fixture"),
    );
    let refused = runtime
        .invoke_with_custom_transport::<_, SearchOutput>(
            YTM_ID,
            "search",
            &search_input(),
            transport,
        )
        .err()
        .expect("deactivated YTM must refuse invocation");
    assert!(matches!(refused, HostError::NotInstalled(id) if id == YTM_ID));
    // Reactivating YTM restores search + resolution cleanly.
    activate_ytm(&runtime);
    assert_search_recovers(&runtime);
    let resolve_transport = Arc::new(
        FixtureTransport::from_embedded(YTM_FIXTURE, YTM_ID).expect("embedded YTM fixture"),
    );
    let resolve_input = ResolveInput {
        provider_id: "BSTsnWoslP4".into(),
        preferred_client: None,
    };
    let resolved: ResolveOutput = runtime
        .invoke_with_custom_transport(YTM_ID, "resolve", &resolve_input, resolve_transport)
        .expect("YTM resolve must recover after reactivation");
    assert_eq!(resolved.provider_id, resolve_input.provider_id);
    assert!(!resolved.streams.is_empty());
    assert!(resolved.streams.iter().all(|s| s.url.starts_with("https://")));
    assert_recovers(&runtime);
}
