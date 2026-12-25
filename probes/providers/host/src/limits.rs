//! Limit enforcement probes: reduced fuel and memory budgets against the pinned
//! signed guests, then normal invocation with default limits after each rejection.
use super::*;
use vehicoule_plugins_host::HostError;

fn verify(limits: Limits) -> (PluginRuntime, vehicoule_plugins_host::CatalogVerification) {
    let runtime = PluginRuntime::new(limits);
    let verification = runtime
        .verify_catalog(
            TRUST_ANCHOR,
            &[KEYS],
            INDEX,
            time::OffsetDateTime::now_utc(),
        )
        .expect("catalog verification is independent of resource limits");
    (runtime, verification)
}

fn invoke_lrclib_lyrics(
    runtime: &PluginRuntime,
    index: &vehicoule_plugins_host::VerifiedIndex,
) -> LyricsOutput {
    runtime
        .activate(index, "org.vehicoule.lrclib", LRCLIB_WASM)
        .expect("activation succeeds with default limits");
    let transport = Arc::new(
        FixtureTransport::from_embedded(LRCLIB_FIXTURE, "org.vehicoule.lrclib")
            .expect("embedded fixture parses"),
    );
    let input = LyricsInput {
        title: "Bohemian Rhapsody".into(),
        artists: vec!["Queen".into()],
        album: Some("A Night At The Opera".into()),
        duration_ms: Some(354_000),
        isrc: None,
    };
    runtime
        .invoke_with_custom_transport("org.vehicoule.lrclib", "lyrics", &input, transport)
        .expect("lyrics invocation succeeds with default limits")
}

#[test]
fn reduced_memory_pages_rejects_signed_guests_then_default_succeeds() {
    // Both pinned guests declare 17 initial pages (1088 KiB); cap at 16.
    let limits = Limits {
        max_memory_pages: 16,
        ..Limits::default()
    };
    let (runtime, verification) = verify(limits);
    for (plugin_id, wasm) in [
        ("org.vehicoule.lrclib", LRCLIB_WASM),
        ("org.vehicoule.ytm", YTM_WASM),
    ] {
        let err = runtime
            .activate(&verification.index, plugin_id, wasm)
            .unwrap_err();
        assert!(
            matches!(err, HostError::Preflight(_)),
            "expected Preflight for {plugin_id}, got: {err:?}"
        );
        assert!(!runtime.is_active(plugin_id));
    }

    let (runtime, verification) = verify(Limits::default());
    let output = invoke_lrclib_lyrics(&runtime, &verification.index);
    assert_eq!(output.provider_id, "19080");
    assert!(!output.instrumental);
    assert!(output.synced_lyrics.is_some());
}

#[test]
fn reduced_fuel_rejects_signed_guests_then_default_succeeds() {
    let limits = Limits {
        default_fuel: 0,
        ..Limits::default()
    };
    let (runtime, verification) = verify(limits);
    for (plugin_id, wasm) in [
        ("org.vehicoule.lrclib", LRCLIB_WASM),
        ("org.vehicoule.ytm", YTM_WASM),
    ] {
        let err = runtime
            .activate(&verification.index, plugin_id, wasm)
            .unwrap_err();
        assert!(
            matches!(err, HostError::Timeout),
            "expected Timeout for {plugin_id}, got: {err:?}"
        );
        assert!(!runtime.is_active(plugin_id));
    }

    let (runtime, verification) = verify(Limits::default());
    let output = invoke_lrclib_lyrics(&runtime, &verification.index);
    assert_eq!(output.provider_id, "19080");
    assert!(!output.instrumental);
    assert!(output.synced_lyrics.is_some());
}

#[test]
fn mid_call_fuel_exhaustion_times_out_without_revoking_grant() {
    // 250,000 fuel covers manifest bootstrap during activation, but exhausts
    // during lyrics Wasm execution even with an offline transport.
    let limits = Limits {
        default_fuel: 250_000,
        ..Limits::default()
    };
    let (runtime, verification) = verify(limits);
    runtime
        .activate(&verification.index, "org.vehicoule.lrclib", LRCLIB_WASM)
        .expect("manifest bootstrap succeeds under reduced fuel");
    let grant = runtime
        .grant_for("org.vehicoule.lrclib")
        .expect("active slot owns a grant");
    let transport = Arc::new(
        FixtureTransport::from_embedded(LRCLIB_FIXTURE, "org.vehicoule.lrclib")
            .expect("embedded fixture parses"),
    );
    let input = LyricsInput {
        title: "Bohemian Rhapsody".into(),
        artists: vec!["Queen".into()],
        album: Some("A Night At The Opera".into()),
        duration_ms: Some(354_000),
        isrc: None,
    };
    let err = runtime
        .invoke_with_custom_transport::<_, LyricsOutput>(
            "org.vehicoule.lrclib",
            "lyrics",
            &input,
            transport,
        )
        .unwrap_err();
    assert!(
        matches!(err, HostError::Timeout),
        "expected Timeout on mid-call fuel exhaustion, got: {err:?}"
    );
    // Timeout discards only the exhausted instance; the slot and grant remain intact.
    assert!(runtime.is_active("org.vehicoule.lrclib"));
    assert!(!grant.is_revoked());
}

