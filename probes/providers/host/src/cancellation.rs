//! Custom fixture calls support grant withdrawal. Only the normal invoke
//! path accepts a per-call cancellation token, tested before guest execution.
use super::test_support::*;
use super::*;
use std::sync::mpsc::{channel, Sender};
use std::time::Duration;
use vehicoule_egress::CallCancel;
use vehicoule_plugins_host::HostError;

const WAIT: Duration = Duration::from_secs(10);

struct GatedTransport {
    entered: Sender<Sender<()>>,
    inner: FixtureTransport,
}

impl HttpTransport for GatedTransport {
    fn execute(&self, req: EgressRequest) -> Result<EgressResponse, EgressError> {
        let (release, wait) = channel();
        self.entered.send(release).expect("signal transport entry");
        wait.recv_timeout(WAIT).expect("release transport");
        self.inner.execute(req)
    }
}

fn withdraw_during_call(runtime: &PluginRuntime, withdraw: impl FnOnce()) {
    std::thread::scope(|scope| {
        let (entered, gate) = channel();
        let transport = Arc::new(GatedTransport {
            entered,
            inner: FixtureTransport::from_embedded(LRCLIB_FIXTURE, LRCLIB_ID).unwrap(),
        });
        let call = scope.spawn(move || {
            runtime.invoke_with_custom_transport::<_, LyricsOutput>(
                LRCLIB_ID,
                "lyrics",
                &lyrics_input(),
                transport,
            )
        });
        let release = gate.recv_timeout(WAIT).expect("transport entry");
        withdraw();
        release.send(()).expect("release transport");
        assert!(matches!(call.join().unwrap(), Err(HostError::Revoked)));
    });
}

fn refused_call(runtime: &PluginRuntime) -> HostError {
    let transport = Arc::new(FixtureTransport::from_embedded(LRCLIB_FIXTURE, LRCLIB_ID).unwrap());
    runtime
        .invoke_with_custom_transport::<_, LyricsOutput>(
            LRCLIB_ID,
            "lyrics",
            &lyrics_input(),
            transport,
        )
        .err()
        .expect("inactive grant must refuse invocation")
}

#[test]
fn deactivate_during_blocked_invocation() {
    let runtime = lrclib_runtime();
    withdraw_during_call(&runtime, || {
        runtime.deactivate(LRCLIB_ID);
        assert!(!runtime.is_active(LRCLIB_ID));
    });
    activate_lrclib(&runtime);
    assert_recovers(&runtime);
}

#[test]
fn retire_grant_during_blocked_invocation() {
    let runtime = lrclib_runtime();
    let grant = runtime.grant_for(LRCLIB_ID).expect("live grant");
    assert!(!grant.is_revoked());
    withdraw_during_call(&runtime, || grant.retire());
    assert!(grant.is_revoked());
    assert!(matches!(refused_call(&runtime), HostError::Revoked));
    activate_lrclib(&runtime);
    assert_recovers(&runtime);
}

#[test]
fn deactivate_before_invocation() {
    let runtime = lrclib_runtime();
    runtime.deactivate(LRCLIB_ID);
    assert!(matches!(refused_call(&runtime), HostError::NotInstalled(id) if id == LRCLIB_ID));
    activate_lrclib(&runtime);
    assert_recovers(&runtime);
}

#[test]
fn cancelled_before_admission_preserves_grant() {
    let runtime = lrclib_runtime();
    let executor = tokio::runtime::Builder::new_current_thread()
        .build()
        .unwrap();
    let cancel = CallCancel::new();
    cancel.cancel();
    // Manifest is local even if a regression accidentally admits this call.
    let result = runtime.invoke::<_, serde_json::Value>(
        LRCLIB_ID,
        "manifest",
        &serde_json::json!({}),
        cancel,
        executor.handle().clone(),
    );
    assert!(matches!(result, Err(HostError::Cancelled)));
    assert_recovers(&runtime);
}
