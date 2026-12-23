use super::*;

pub(super) const LRCLIB_ID: &str = "org.vehicoule.lrclib";

/// Deterministic verification time: one hour after the signed index generation.
pub(super) fn index_time() -> time::OffsetDateTime {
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
pub(super) fn lrclib_runtime() -> PluginRuntime {
    let runtime = PluginRuntime::new(Limits::default());
    activate_lrclib(&runtime);
    runtime
}

pub(super) fn activate_lrclib(runtime: &PluginRuntime) {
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
}

/// The recorded query shared by every scripted failure and the recovery replay.
pub(super) fn lyrics_input() -> LyricsInput {
    LyricsInput {
        title: "Bohemian Rhapsody".into(),
        artists: vec!["Queen".into()],
        album: Some("A Night At The Opera".into()),
        duration_ms: Some(354_000),
        isrc: None,
    }
}

/// Replays the recorded fixture on the same runtime and checks the mapped output.
pub(super) fn assert_recovers(runtime: &PluginRuntime) {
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

pub(super) const YTM_ID: &str = "org.vehicoule.ytm";

/// Fresh runtime with both signed guests activated from one catalog verification.
pub(super) fn dual_runtime() -> PluginRuntime {
    let runtime = PluginRuntime::new(Limits::default());
    let verification = runtime
        .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, index_time())
        .expect("verify signed catalog");
    for (plugin_id, wasm) in [(LRCLIB_ID, LRCLIB_WASM), (YTM_ID, YTM_WASM)] {
        let entry = verification
            .index
            .payload()
            .plugins
            .iter()
            .find(|p| p.id == plugin_id)
            .expect("signed catalog entry");
        runtime
            .activate(&verification.index, &entry.id, wasm)
            .expect("activate signed guest");
    }
    runtime
}

/// The recorded YTM search query shared by the overlapping-call probes.
pub(super) fn search_input() -> SearchInput {
    SearchInput {
        query: "Queen Bohemian Rhapsody".into(),
        universe: Some("music".into()),
        kind: Some("track".into()),
        limit: 5,
        locale: None,
    }
}

/// Replays the recorded YTM search fixture on `runtime` and checks the output.
pub(super) fn assert_search_recovers(runtime: &PluginRuntime) {
    let transport = Arc::new(
        FixtureTransport::from_embedded(YTM_FIXTURE, YTM_ID).expect("embedded YTM fixture"),
    );
    let input = search_input();
    let output: SearchOutput = runtime
        .invoke_with_custom_transport(YTM_ID, "search", &input, transport)
        .expect("recorded YTM search must recover the call");
    assert_eq!(output.query, input.query);
    assert!(!output.items.is_empty());
    assert!(output.items.len() <= input.limit);
    assert!(output.items.iter().all(|item| item.kind == "track"));
    assert!(runtime.is_active(YTM_ID));
}
