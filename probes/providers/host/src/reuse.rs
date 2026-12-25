//! Warm-reuse probes for one activated signed LRCLIB runtime. Every invocation receives a
//! freshly constructed, counted offline transport. Successful payloads are checked in full by
//! comparing their serialized bytes, while failures are checked by their typed host errors.
//! The ignored release probe prints timings only, never request or response payloads.

use super::*;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};
use vehicoule_contract::ErrorCode;
use vehicoule_plugins_host::HostError;

use super::test_support::{lrclib_runtime, lyrics_input, LRCLIB_ID};
const WARM_TIMING_CALLS: usize = 5;
const CALL_BUDGET: Duration = Duration::from_secs(5);
const TOTAL_BUDGET: Duration = Duration::from_secs(20);

fn assert_single_activation(runtime: &PluginRuntime) {
    assert!(runtime.is_active(LRCLIB_ID));
    let entries = runtime.active_entries();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].id, LRCLIB_ID);
}

fn no_match_input() -> LyricsInput {
    LyricsInput {
        title: "Time".into(),
        artists: vec!["Hans Zimmer".into()],
        album: None,
        duration_ms: Some(100_000),
        isrc: None,
    }
}

enum TransportReply {
    Recorded(FixtureTransport),
    PolicyDenied,
}

impl TransportReply {
    fn recorded() -> Self {
        Self::Recorded(
            FixtureTransport::from_embedded(LRCLIB_FIXTURE, LRCLIB_ID)
                .expect("embedded LRCLIB fixture parses"),
        )
    }
}

struct CountedTransport {
    reply: TransportReply,
    calls: AtomicUsize,
}

impl CountedTransport {
    fn new(reply: TransportReply) -> Self {
        Self {
            reply,
            calls: AtomicUsize::new(0),
        }
    }

    fn calls(&self) -> usize {
        self.calls.load(Ordering::Relaxed)
    }
}

impl HttpTransport for CountedTransport {
    fn execute(&self, req: EgressRequest) -> Result<EgressResponse, EgressError> {
        self.calls.fetch_add(1, Ordering::Relaxed);
        match &self.reply {
            TransportReply::Recorded(fixture) => fixture.execute(req),
            TransportReply::PolicyDenied => Err(EgressError::PolicyDenied(
                "scripted reuse-probe denial".into(),
            )),
        }
    }
}

struct CallOutcome {
    result: Result<LyricsOutput, HostError>,
    elapsed: Duration,
    transport_calls: usize,
}

fn invoke_with_fresh_transport(
    runtime: &PluginRuntime,
    input: &LyricsInput,
    reply: TransportReply,
) -> CallOutcome {
    let transport = Arc::new(CountedTransport::new(reply));
    let started = Instant::now();
    let result =
        runtime.invoke_with_custom_transport(LRCLIB_ID, "lyrics", input, transport.clone());
    let elapsed = started.elapsed();
    let transport_calls = transport.calls();
    CallOutcome {
        result,
        elapsed,
        transport_calls,
    }
}

fn assert_one_transport_call(call: &CallOutcome) {
    assert_eq!(
        call.transport_calls, 1,
        "the pinned exchange must execute once on its own transport"
    );
}

fn expect_success(call: &CallOutcome) -> Vec<u8> {
    assert_one_transport_call(call);
    let output = call
        .result
        .as_ref()
        .expect("recorded LRCLIB invocation succeeds");
    assert_eq!(output.provider_id, "19080");
    assert_eq!(output.track_name, "Bohemian Rhapsody");
    assert_eq!(output.artist_name, "Queen");
    assert_eq!(output.album_name.as_deref(), Some("A Night at the Opera"));
    assert_eq!(output.duration_ms, Some(355_000));
    assert!(!output.instrumental);
    assert!(output
        .plain_lyrics
        .as_deref()
        .is_some_and(|text| !text.trim().is_empty()));
    assert!(output
        .synced_lyrics
        .as_deref()
        .is_some_and(|text| !text.trim().is_empty()));
    assert_eq!(output.has_word_sync, Some(false));
    serde_json::to_vec(output).expect("successful LRCLIB payload serializes")
}

fn expect_same_success(call: &CallOutcome, expected: &[u8], message: &str) {
    let payload = expect_success(call);
    assert!(payload.as_slice() == expected, "{message}");
}

fn expect_no_match(call: &CallOutcome) {
    assert_one_transport_call(call);
    match &call.result {
        Err(HostError::Domain(error)) => {
            assert_eq!(error.code, ErrorCode::NoMatch);
            assert_eq!(error.message, "LRCLIB returned HTTP 404");
            assert_eq!(error.provider_code.as_deref(), Some("TrackNotFound"));
            assert_eq!(error.retry_after_ms, None);
            assert_eq!(error.subcode, None);
            assert_eq!(error.retryable, Some(false));
        }
        Err(other) => panic!("expected LRCLIB no_match, got {other:?}"),
        Ok(_) => panic!("expected LRCLIB no_match, got a successful payload"),
    }
}

fn expect_policy_denied(call: &CallOutcome) {
    assert_one_transport_call(call);
    match &call.result {
        Err(HostError::PolicyDenied(_)) => {}
        Err(other) => panic!("expected transport policy denial, got {other:?}"),
        Ok(_) => panic!("expected transport policy denial, got a successful payload"),
    }
}

#[test]
fn repeated_lrclib_calls_share_one_activation_and_recover() {
    let runtime = lrclib_runtime();
    let activation_grant = runtime
        .grant_for(LRCLIB_ID)
        .expect("activated LRCLIB has a grant");
    let input = lyrics_input();

    let first = invoke_with_fresh_transport(&runtime, &input, TransportReply::recorded());
    let expected = expect_success(&first);

    let repeated = invoke_with_fresh_transport(&runtime, &input, TransportReply::recorded());
    expect_same_success(&repeated, &expected, "repeated warm payload differs");
    assert_single_activation(&runtime);

    let no_match =
        invoke_with_fresh_transport(&runtime, &no_match_input(), TransportReply::recorded());
    expect_no_match(&no_match);
    assert_single_activation(&runtime);

    let after_no_match = invoke_with_fresh_transport(&runtime, &input, TransportReply::recorded());
    expect_same_success(
        &after_no_match,
        &expected,
        "successful payload after no_match differs",
    );

    let failed = invoke_with_fresh_transport(&runtime, &input, TransportReply::PolicyDenied);
    expect_policy_denied(&failed);
    assert_single_activation(&runtime);
    assert!(!activation_grant.is_revoked());

    let recovery = invoke_with_fresh_transport(&runtime, &input, TransportReply::recorded());
    expect_same_success(&recovery, &expected, "recovery payload differs");
    let warm_after_recovery =
        invoke_with_fresh_transport(&runtime, &input, TransportReply::recorded());
    expect_same_success(
        &warm_after_recovery,
        &expected,
        "warm payload after recovery differs",
    );

    assert_single_activation(&runtime);
    assert!(!activation_grant.is_revoked());
}

#[test]
#[ignore = "release-only timing probe; run with cargo test --release -- --ignored --nocapture"]
fn release_timing_reports_first_and_repeated_warm_calls() {
    assert!(
        !cfg!(debug_assertions),
        "run this timing probe with cargo test --release"
    );
    let runtime = lrclib_runtime();
    let input = lyrics_input();
    let total_started = Instant::now();

    let first = invoke_with_fresh_transport(&runtime, &input, TransportReply::recorded());
    let first_elapsed = first.elapsed;
    let expected = expect_success(&first);
    assert!(
        first_elapsed <= CALL_BUDGET,
        "first call exceeded its budget: {first_elapsed:?}"
    );

    let mut warm_calls = Vec::with_capacity(WARM_TIMING_CALLS);
    for index in 0..WARM_TIMING_CALLS {
        let call = invoke_with_fresh_transport(&runtime, &input, TransportReply::recorded());
        let elapsed = call.elapsed;
        expect_same_success(&call, &expected, "timed warm payload differs");
        assert!(
            elapsed <= CALL_BUDGET,
            "warm call {} exceeded its budget: {elapsed:?}",
            index + 1
        );
        warm_calls.push(elapsed);
    }

    let total_elapsed = total_started.elapsed();
    assert!(
        total_elapsed <= TOTAL_BUDGET,
        "bounded timing probe exceeded its total budget: {total_elapsed:?}"
    );
    assert_single_activation(&runtime);

    warm_calls.sort_unstable();
    let warm_median = warm_calls[warm_calls.len() / 2];
    let warm_maximum = warm_calls[warm_calls.len() - 1];
    println!(
        "LRCLIB reuse release timings (activation excluded): first={:.3} ms warm_median={:.3} ms warm_max={:.3} ms warm_calls={} total={:.3} ms",
        first_elapsed.as_secs_f64() * 1_000.0,
        warm_median.as_secs_f64() * 1_000.0,
        warm_maximum.as_secs_f64() * 1_000.0,
        WARM_TIMING_CALLS,
        total_elapsed.as_secs_f64() * 1_000.0,
    );
}

#[test]
fn session_abi_reuses_runtime_enforces_grants_and_isolates_slots() {
    #[cfg(feature = "live")]
    unsafe {
        assert_eq!(fixture_session_open(), 0);
    }

    let handle = Box::into_raw(Box::new(
        FixtureSession::open_verified().expect("verified fixture session opens"),
    )) as u64;
    let mut buf = vec![0u8; 1_048_576];
    let mut short = [0xCDu8; 8];

    unsafe {
        assert_eq!(fixture_session_close(0), -1);
        assert_eq!(
            fixture_session_invoke(0, b"lyrics".as_ptr(), 6, buf.as_mut_ptr(), buf.len() as u64),
            -1
        );

        // Unactivated slots must refuse invocation with -7 (NotInstalled).
        assert_eq!(
            fixture_session_invoke(handle, b"lyrics".as_ptr(), 6, buf.as_mut_ptr(), buf.len() as u64),
            -7
        );
        assert_eq!(
            fixture_session_invoke(handle, b"search".as_ptr(), 6, buf.as_mut_ptr(), buf.len() as u64),
            -7
        );

        let lrclib = b"org.vehicoule.lrclib";
        let ytm = b"org.vehicoule.ytm";
        assert_eq!(fixture_session_activate(handle, lrclib.as_ptr(), lrclib.len() as u64), 0);

        // Short buffer returns -2 without touching the destination bytes.
        assert_eq!(
            fixture_session_invoke(handle, b"lyrics".as_ptr(), 6, short.as_mut_ptr(), short.len() as u64),
            -2
        );
        assert!(short.iter().all(|&b| b == 0xCD));

        let n1 = fixture_session_invoke(handle, b"lyrics".as_ptr(), 6, buf.as_mut_ptr(), buf.len() as u64);
        assert!(n1 > 0);
        let first_lyrics = buf[..n1 as usize].to_vec();

        let n2 = fixture_session_invoke(handle, b"lyrics".as_ptr(), 6, buf.as_mut_ptr(), buf.len() as u64);
        assert_eq!(n2, n1);
        assert_eq!(&buf[..n2 as usize], first_lyrics.as_slice());

        // Activate YTM in the same runtime alongside LRCLIB.
        assert_eq!(fixture_session_activate(handle, ytm.as_ptr(), ytm.len() as u64), 0);
        let search_len =
            fixture_session_invoke(handle, b"search".as_ptr(), 6, buf.as_mut_ptr(), buf.len() as u64);
        assert!(search_len > 0);
        let resolve_len = fixture_session_invoke(
            handle,
            b"BSTsnWoslP4".as_ptr(),
            11,
            buf.as_mut_ptr(),
            buf.len() as u64,
        );
        assert_eq!(resolve_len, 11);
        assert_eq!(&buf[..11], b"BSTsnWoslP4");

        // Deactivating YTM retires its grant and refuses YTM while leaving LRCLIB active.
        assert_eq!(fixture_session_deactivate(handle, ytm.as_ptr(), ytm.len() as u64), 0);
        assert_eq!(
            fixture_session_invoke(
                handle,
                b"BSTsnWoslP4".as_ptr(),
                11,
                buf.as_mut_ptr(),
                buf.len() as u64
            ),
            -7
        );
        let warm_lrclib =
            fixture_session_invoke(handle, b"lyrics".as_ptr(), 6, buf.as_mut_ptr(), buf.len() as u64);
        assert_eq!(warm_lrclib, n1);

        // Reactivating YTM on the same runtime restores resolution.
        assert_eq!(fixture_session_activate(handle, ytm.as_ptr(), ytm.len() as u64), 0);
        let recovered = fixture_session_invoke(
            handle,
            b"BSTsnWoslP4".as_ptr(),
            11,
            buf.as_mut_ptr(),
            buf.len() as u64,
        );
        assert_eq!(recovered, 11);
        assert_eq!(&buf[..11], b"BSTsnWoslP4");

        assert_eq!(fixture_session_close(handle), 0);
    }
}

