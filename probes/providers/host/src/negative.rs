//! Negative-path tests for the signed LRCLIB guest driven through `PluginRuntime`.
//! A scripted offline `HttpTransport` maps policy denial, 429, 5xx and malformed
//! bodies to their typed failures; the recorded fixture then proves recovery on
//! the same runtime. No lyrics or URLs are logged.
use super::*;
use vehicoule_contract::{ErrorCode, PluginFailureSubcode};
use vehicoule_plugins_host::{host_error_to_contract, HostError};

const LRCLIB_ID: &str = "org.vehicoule.lrclib";

/// Deterministic verification time: one hour after the signed index generation.
fn index_time() -> time::OffsetDateTime {
    let doc: serde_json::Value = serde_json::from_slice(INDEX).expect("parse signed index");
    let ts = doc["signed"]["generatedAt"]
        .as_str()
        .expect("generatedAt timestamp");
    let y: i32 = ts[0..4].parse().expect("year");
    let mo = time::Month::try_from(ts[5..7].parse::<u8>().expect("month")).expect("month");
    let d: u8 = ts[8..10].parse().expect("day");
    let h: u8 = ts[11..13].parse().expect("hour");
    let mi: u8 = ts[14..16].parse().expect("minute");
    let s: u8 = ts[17..19].parse().expect("second");
    time::OffsetDateTime::new_utc(
        time::Date::from_calendar_date(y, mo, d).expect("calendar date"),
        time::Time::from_hms(h, mi, s).expect("clock time"),
    ) + time::Duration::hours(1)
}

/// Fresh runtime with the signed LRCLIB guest activated from the embedded catalog.
fn lrclib_runtime() -> PluginRuntime {
    let runtime = PluginRuntime::new(Limits::default());
    let verification = runtime
        .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, index_time())
        .expect("verify signed catalog");
    let entry = verification
        .index
        .payload()
        .plugins
        .iter()
        .find(|p| p.id == LRCLIB_ID)
        .expect("LRCLIB catalog entry");
    runtime
        .activate(&verification.index, &entry.id, LRCLIB_WASM)
        .expect("activate signed LRCLIB");
    runtime
}

/// The recorded query shared by every scripted failure and the recovery replay.
fn lyrics_input() -> LyricsInput {
    LyricsInput {
        title: "Bohemian Rhapsody".into(),
        artists: vec!["Queen".into()],
        album: Some("A Night At The Opera".into()),
        duration_ms: Some(354_000),
        isrc: None,
    }
}

/// One scripted offline reply returned for every request.
enum Reply {
    Deny,
    Respond(u16, BTreeMap<String, String>, &'static [u8]),
}

struct ScriptedTransport {
    reply: Reply,
}

impl HttpTransport for ScriptedTransport {
    fn execute(&self, req: EgressRequest) -> Result<EgressResponse, EgressError> {
        match &self.reply {
            Reply::Deny => Err(EgressError::PolicyDenied("scripted denial".into())),
            Reply::Respond(status, headers, body) => Ok(EgressResponse {
                status: *status,
                headers: headers.clone(),
                body: body.to_vec(),
                final_url: req.url,
            }),
        }
    }
}

fn headers(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
    pairs
        .iter()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect()
}

/// Invokes `lyrics` against the scripted transport and returns the typed failure.
fn fail_with(runtime: &PluginRuntime, reply: Reply) -> HostError {
    let result: Result<LyricsOutput, HostError> = runtime.invoke_with_custom_transport(
        LRCLIB_ID,
        "lyrics",
        &lyrics_input(),
        Arc::new(ScriptedTransport { reply }),
    );
    result.err().expect("scripted reply must fail the call")
}

/// Replays the recorded fixture on the same runtime and checks the mapped output.
fn assert_recovers(runtime: &PluginRuntime) {
    let transport = Arc::new(
        FixtureTransport::from_embedded(LRCLIB_FIXTURE, LRCLIB_ID).expect("embedded fixture"),
    );
    let output: LyricsOutput = runtime
        .invoke_with_custom_transport(LRCLIB_ID, "lyrics", &lyrics_input(), transport)
        .expect("recorded fixture must recover the call");
    assert_eq!(output.provider_id, "19080");
    assert_eq!(output.track_name, "Bohemian Rhapsody");
    assert_eq!(output.artist_name, "Queen");
    assert!(!output.instrumental);
    assert!(output.synced_lyrics.is_some());
    assert!(runtime.is_active(LRCLIB_ID));
}

#[test]
fn policy_denial_maps_to_host_policy_denied_then_recovers() {
    let runtime = lrclib_runtime();
    let err = fail_with(&runtime, Reply::Deny);
    assert!(
        matches!(&err, HostError::PolicyDenied(_)),
        "expected host policy denial"
    );
    let mapped = host_error_to_contract(&err);
    assert_eq!(mapped.code, ErrorCode::PluginFailure);
    assert_eq!(mapped.subcode, Some(PluginFailureSubcode::PolicyDenied));
    assert_recovers(&runtime);
}

#[test]
fn rate_limit_maps_to_domain_rate_limited_then_recovers() {
    let runtime = lrclib_runtime();
    let err = fail_with(
        &runtime,
        Reply::Respond(429, headers(&[("retry-after", "12")]), b"Too Many Requests"),
    );
    match &err {
        HostError::Domain(e) => {
            assert_eq!(e.code, ErrorCode::RateLimited);
            assert_eq!(e.retry_after_ms, Some(12_000));
            assert_eq!(e.provider_code.as_deref(), Some("HTTP_429"));
            assert_eq!(e.retryable, Some(true));
        }
        _ => panic!("expected domain rate limit"),
    }
    assert_eq!(host_error_to_contract(&err).code, ErrorCode::RateLimited);
    assert_recovers(&runtime);
}

#[test]
fn server_error_maps_to_domain_transient_then_recovers() {
    let runtime = lrclib_runtime();
    let err = fail_with(
        &runtime,
        Reply::Respond(
            503,
            headers(&[("retry-after", "7")]),
            br#"{"name":"ServerOverloaded"}"#,
        ),
    );
    match &err {
        HostError::Domain(e) => {
            assert_eq!(e.code, ErrorCode::Transient);
            assert_eq!(e.retry_after_ms, Some(7_000));
            assert_eq!(e.provider_code.as_deref(), Some("ServerOverloaded"));
        }
        _ => panic!("expected domain transient"),
    }
    assert_recovers(&runtime);
}

#[test]
fn malformed_body_maps_to_domain_decode_failure_then_recovers() {
    let runtime = lrclib_runtime();
    let err = fail_with(
        &runtime,
        Reply::Respond(
            200,
            headers(&[("content-type", "application/json")]),
            b"not json",
        ),
    );
    match &err {
        HostError::Domain(e) => {
            assert_eq!(e.code, ErrorCode::Transient);
            assert_eq!(e.provider_code.as_deref(), Some("LRCLIB_DECODE"));
            assert_eq!(e.retry_after_ms, None);
        }
        _ => panic!("expected domain decode failure"),
    }
    assert_recovers(&runtime);
}
