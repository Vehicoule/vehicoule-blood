//! Overlapping guest calls on one pinned runtime with independent gated
//! transports. Each probe blocks one call inside its transport while a
//! concurrent call on the other signed guest runs, then releases the gate to a
//! scripted failure, a cancellation or a grant revocation. Failures must stay
//! isolated per call and per plugin, surface as distinct typed `HostError`
//! variants, and leave the intact grant retryable. Every transport is offline
//! and deterministic; all channel waits are bounded by `WAIT`.
use super::test_support::*;
use super::*;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{channel, Sender};
use std::time::Duration;
use vehicoule_contract::ErrorCode;
use vehicoule_egress::CallCancel;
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

/// Call A blocks in its gated transport and then fails with HTTP 503 while
/// call B on the other plugin completes cleanly. The failure surfaces as its
/// typed domain error, never touches either grant, and a retry of call A
/// succeeds on the intact grant.
#[test]
fn overlapping_calls_isolate_gated_http_failure() {
    let runtime = dual_runtime();
    let rt = &runtime;
    let lrclib_grant = runtime.grant_for(LRCLIB_ID).expect("live LRCLIB grant");
    let ytm_grant = runtime.grant_for(YTM_ID).expect("live YTM grant");
    std::thread::scope(|scope| {
        let (entered, gate) = channel();
        let transport = Arc::new(GatedTransport::new(
            entered,
            Reply::Status(
                503,
                headers(&[("retry-after", "7")]),
                br#"{"name":"ServerOverloaded"}"#,
            ),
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
        // Call B completes cleanly on YTM while call A is still in flight.
        assert_search_recovers(rt);
        release.send(()).expect("release call A");
        let err = call_a.join().unwrap().err().expect("call A must fail");
        match &err {
            HostError::Domain(e) => {
                assert_eq!(e.code, ErrorCode::Transient);
                assert_eq!(e.retry_after_ms, Some(7_000));
                assert_eq!(e.provider_code.as_deref(), Some("ServerOverloaded"));
            }
            other => panic!("expected domain transient, got {other:?}"),
        }
    });
    assert!(!lrclib_grant.is_revoked());
    assert!(!ytm_grant.is_revoked());
    assert!(runtime.is_active(LRCLIB_ID) && runtime.is_active(YTM_ID));
    // The retry of call A succeeds on the intact grant; the peer stays warm.
    assert_recovers(&runtime);
    assert_search_recovers(&runtime);
}

/// A call cancelled via `CallCancel` before admission fails with
/// `HostError::Cancelled` while a concurrent call on the other plugin is
/// blocked in its transport and then completes cleanly. Neither grant is
/// affected and both plugins stay callable without reactivation.
#[test]
fn cancelled_before_admission_isolates_inflight_peer() {
    let runtime = dual_runtime();
    let rt = &runtime;
    let lrclib_grant = runtime.grant_for(LRCLIB_ID).expect("live LRCLIB grant");
    let ytm_grant = runtime.grant_for(YTM_ID).expect("live YTM grant");
    let executor = tokio::runtime::Builder::new_current_thread()
        .build()
        .unwrap();
    std::thread::scope(|scope| {
        let (entered, gate) = channel();
        let transport = Arc::new(GatedTransport::new(
            entered,
            Reply::recorded(YTM_FIXTURE, YTM_ID),
        ));
        let call_b = scope.spawn(move || {
            rt.invoke_with_custom_transport::<_, SearchOutput>(
                YTM_ID,
                "search",
                &search_input(),
                transport,
            )
        });
        let release = gate.recv_timeout(WAIT).expect("call B entered its transport");
        // Call A is cancelled before admission while call B is in flight.
        // Manifest is local even if a regression accidentally admits this call.
        let cancel = CallCancel::new();
        cancel.cancel();
        let result = rt.invoke::<_, serde_json::Value>(
            LRCLIB_ID,
            "manifest",
            &serde_json::json!({}),
            cancel,
            executor.handle().clone(),
        );
        assert!(matches!(result, Err(HostError::Cancelled)));
        release.send(()).expect("release call B");
        let output = call_b.join().unwrap().expect("call B must complete cleanly");
        assert_eq!(output.query, search_input().query);
        assert!(!output.items.is_empty());
        assert!(output.items.iter().all(|item| item.kind == "track"));
    });
    assert!(!lrclib_grant.is_revoked());
    assert!(!ytm_grant.is_revoked());
    assert!(runtime.is_active(LRCLIB_ID) && runtime.is_active(YTM_ID));
    assert_recovers(&runtime);
    assert_search_recovers(&runtime);
}

/// Deactivating one plugin during its gated call revokes only that call with
/// `HostError::Revoked` while the concurrent call on the other plugin completes
/// cleanly. The unrelated plugin stays warm and callable without reactivation,
/// and the deactivated plugin refuses with `HostError::NotInstalled` until it
/// is activated again.
#[test]
fn deactivate_during_gated_call_isolates_peer() {
    let runtime = dual_runtime();
    let rt = &runtime;
    let ytm_grant = runtime.grant_for(YTM_ID).expect("live YTM grant");
    std::thread::scope(|scope| {
        let (entered, gate) = channel();
        let transport = Arc::new(GatedTransport::new(
            entered,
            Reply::recorded(LRCLIB_FIXTURE, LRCLIB_ID),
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
        // Call B completes cleanly on YTM while call A is blocked mid-flight.
        assert_search_recovers(rt);
        rt.deactivate(LRCLIB_ID);
        assert!(!rt.is_active(LRCLIB_ID));
        release.send(()).expect("release call A");
        assert!(matches!(call_a.join().unwrap(), Err(HostError::Revoked)));
    });
    // The unrelated plugin stays warm and callable without reactivation.
    assert!(runtime.is_active(YTM_ID));
    assert!(!ytm_grant.is_revoked());
    assert_search_recovers(&runtime);
    // The deactivated plugin refuses with its own typed error.
    let transport = Arc::new(
        FixtureTransport::from_embedded(LRCLIB_FIXTURE, LRCLIB_ID).expect("embedded fixture"),
    );
    let refused = runtime
        .invoke_with_custom_transport::<_, LyricsOutput>(
            LRCLIB_ID,
            "lyrics",
            &lyrics_input(),
            transport,
        )
        .err()
        .expect("deactivated plugin must refuse invocation");
    assert!(matches!(refused, HostError::NotInstalled(id) if id == LRCLIB_ID));
    activate_lrclib(&runtime);
    assert_recovers(&runtime);
    assert_search_recovers(&runtime);
}

/// A rate-limited call fails with its typed domain error while the concurrent
/// call on the other plugin completes cleanly; the retry then succeeds on the
/// intact grant.
#[test]
fn overlapping_rate_limit_isolated_to_one_call() {
    let runtime = dual_runtime();
    let rt = &runtime;
    let lrclib_grant = runtime.grant_for(LRCLIB_ID).expect("live LRCLIB grant");
    let ytm_grant = runtime.grant_for(YTM_ID).expect("live YTM grant");
    std::thread::scope(|scope| {
        let (entered, gate) = channel();
        let transport = Arc::new(GatedTransport::new(
            entered,
            Reply::Status(429, headers(&[("retry-after", "12")]), b"Too Many Requests"),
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
        assert_search_recovers(rt);
        release.send(()).expect("release call A");
        let err = call_a.join().unwrap().err().expect("call A must fail");
        match &err {
            HostError::Domain(e) => {
                assert_eq!(e.code, ErrorCode::RateLimited);
                assert_eq!(e.retry_after_ms, Some(12_000));
                assert_eq!(e.provider_code.as_deref(), Some("HTTP_429"));
                assert_eq!(e.retryable, Some(true));
            }
            other => panic!("expected domain rate limit, got {other:?}"),
        }
    });
    assert!(!lrclib_grant.is_revoked());
    assert!(!ytm_grant.is_revoked());
    assert!(runtime.is_active(LRCLIB_ID) && runtime.is_active(YTM_ID));
    assert_recovers(&runtime);
    assert_search_recovers(&runtime);
}
