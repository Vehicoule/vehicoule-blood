use super::*;
use vehicoule_plugins_host::HostError;

thread_local! {
    static HIT: std::cell::Cell<Option<String>> = const { std::cell::Cell::new(None) };
}

// The synchronous Blood caller may resolve the first hit once, on the same thread.
pub(super) fn admit(command: &[u8]) -> Result<Option<String>, String> {
    let hit = HIT.take();
    let Some(id) = command.strip_prefix(b"live-resolve:") else {
        return Ok(None);
    };
    hit.filter(|s| s.as_bytes() == id)
        .map(Some)
        .ok_or_else(|| "unexpected resolution".into())
}

fn eligible(raw: &str, expires: Option<u64>, now: i128) -> bool {
    let Ok(url) = url::Url::parse(raw) else {
        return false;
    };
    url.scheme() == "https"
        && url.username().is_empty()
        && url.password().is_none()
        && url.port_or_known_default() == Some(443)
        && url
            .host_str()
            .is_some_and(|host| host.ends_with(".googlevideo.com"))
        && expires.is_some_and(|expiry| i128::from(expiry) > now)
}

fn redact(error: HostError) -> String {
    // Never print transport errors, request data, or response text.
    match error {
        HostError::Domain(e) => {
            format!("guest {:?}, retry after {:?} ms", e.code, e.retry_after_ms)
        }
        HostError::Offline(_) => "offline".into(),
        HostError::Timeout | HostError::UpstreamTimeout(_) => "timeout".into(),
        HostError::PolicyDenied(_) => "policy denied".into(),
        HostError::Revoked => "revoked".into(),
        HostError::Cancelled => "cancelled".into(),
        _ => "host failure".into(),
    }
}
pub(super) fn invoke(
    runtime: &PluginRuntime,
    plugin: &str,
    command: &[u8],
    selected: Option<String>,
) -> Result<Vec<u8>, String> {
    // The blocking FFI caller stays outside Tokio. Only the HTTP driver runs there.
    let executor = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .enable_all()
        .build()
        .map_err(|_| "HTTP executor unavailable")?;
    let grant = runtime.grant_for(plugin).ok_or("missing native grant")?;
    let result = dispatch(runtime, plugin, command, selected, executor.handle());
    runtime.deactivate(plugin);
    if !grant.is_revoked() {
        return Err("grant remained active".into());
    }
    result
}

fn dispatch(
    runtime: &PluginRuntime,
    plugin: &str,
    command: &[u8],
    selected: Option<String>,
    handle: &tokio::runtime::Handle,
) -> Result<Vec<u8>, String> {
    let cancel = vehicoule_egress::CallCancel::new();
    if let Some(id) = selected {
        let input = ResolveInput {
            provider_id: id,
            preferred_client: None,
        };
        let result: ResolveOutput = runtime
            .invoke(plugin, "resolve", &input, cancel, handle.clone())
            .map_err(redact)?;
        let now = time::OffsetDateTime::now_utc().unix_timestamp_nanos() / 1_000_000;
        if result.provider_id != input.provider_id
            || !result.streams.iter().any(|stream| {
                stream.mime.starts_with("audio/") && eligible(&stream.url, stream.expires_at, now)
            })
        {
            return Err("no eligible unexpired audio stream".into());
        }
        return Ok(result.provider_id.into_bytes());
    }
    if command == b"live-search" {
        let input = SearchInput {
            query: "Queen Bohemian Rhapsody".into(),
            universe: Some("music".into()),
            kind: Some("track".into()),
            limit: 5,
            locale: None,
        };
        let mut result: SearchOutput = runtime
            .invoke(plugin, "search", &input, cancel, handle.clone())
            .map_err(redact)?;
        if result.query != input.query
            || result.items.is_empty()
            || result.items.len() > input.limit
            || result.items.iter().any(|item| item.kind != "track")
        {
            return Err("unexpected live search result".into());
        }
        for item in &mut result.items {
            item.artwork_url = None;
        }
        let id = &result.items[0].provider_id;
        if id.len() != 11
            || !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        {
            return Err("invalid track identity".into());
        }
        let bytes = serde_json::to_vec(&result).map_err(|_| "serialization failed")?;
        HIT.set(Some(id.clone()));
        eprintln!("Live track search passed");
        return Ok(bytes);
    }
    let input = LyricsInput {
        title: "Bohemian Rhapsody".into(),
        artists: vec!["Queen".into()],
        album: None,
        duration_ms: Some(354_000),
        isrc: None,
    };
    let output: LyricsOutput = runtime
        .invoke(plugin, "lyrics", &input, cancel, handle.clone())
        .map_err(redact)?;
    if output.provider_id.is_empty()
        || output.instrumental
        || output.synced_lyrics.is_none()
        || !output.track_name.eq_ignore_ascii_case(&input.title)
        || !output.artist_name.eq_ignore_ascii_case(&input.artists[0])
    {
        return Err("unexpected live track or missing timed lyrics".into());
    }
    serde_json::to_vec(&output).map_err(|_| "serialization failed".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_next_matching_resolution_is_admitted() {
        let resolve = b"live-resolve:example";
        assert!(admit(resolve).is_err());
        HIT.set(Some("example".into()));
        assert!(admit(b"live-resolve:other").is_err());
        assert!(admit(resolve).is_err());
        HIT.set(Some("example".into()));
        assert!(admit(b"live-search").unwrap().is_none());
        assert!(admit(resolve).is_err());
        HIT.set(Some("example".into()));
        assert_eq!(admit(resolve).unwrap().as_deref(), Some("example"));
        assert!(admit(resolve).is_err());
    }

    #[test]
    fn live_streams_require_https_authority_and_future_expiry() {
        let good = "https://media.googlevideo.com/path";
        assert!(eligible(good, Some(101), 100));
        for expiry in [None, Some(99), Some(100)] {
            assert!(!eligible(good, expiry, 100));
        }
        for bad in [
            "invalid",
            "http://media.googlevideo.com",
            "https://googlevideo.com",
            "https://fakegooglevideo.com",
            "https://media.googlevideo.com.example.org",
            "https://media.googlevideo.com:8443",
            "https://user@media.googlevideo.com",
            "https://media.googlevideo.com@example.org",
        ] {
            assert!(!eligible(bad, Some(101), 100));
        }
    }
}
