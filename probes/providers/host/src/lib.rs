//! Signed guest experiment. host.sh builds only from archived sibling pins.
//! Trust materials, verified guests and recorded fixtures are embedded at compile time
//! via `include_bytes!` from the isolated git archive. Network access requires both the live feature and the explicit live command.
use serde::Deserialize;
use std::collections::BTreeMap;
use std::sync::Arc;
use vehicoule_contract::{
    LyricsInput, LyricsOutput, ResolveInput, ResolveOutput, SearchInput, SearchOutput,
};
use vehicoule_egress::{EgressError, EgressRequest, EgressResponse};
use vehicoule_plugins_host::{HttpTransport, Limits, PluginRuntime};

// Public trust materials only: Ed25519 public keys, never private key material.
static TRUST_ANCHOR: &[u8] =
    include_bytes!("../../../../../vehicoule-plugins/catalog/trust-anchor.json");
static KEYS: &[u8] = include_bytes!("../../../../../vehicoule-plugins/catalog/keys.json");
static INDEX: &[u8] = include_bytes!("../../../../../vehicoule-plugins/catalog/index.json");

// Only the guests listed in the signed index at the pinned revision.
static LRCLIB_WASM: &[u8] =
    include_bytes!("../../../../../vehicoule-plugins/catalog/dist/org.vehicoule.lrclib-0.3.0.wasm");
static YTM_WASM: &[u8] =
    include_bytes!("../../../../../vehicoule-plugins/catalog/dist/org.vehicoule.ytm-0.4.1.wasm");

// Recorded HTTP fixtures for offline replay.
static LRCLIB_FIXTURE: &[u8] =
    include_bytes!("../../../../../vehicoule-plugins/conformance/fixtures/lrclib/recorded.json");
static YTM_FIXTURE: &[u8] =
    include_bytes!("../../../../../vehicoule-plugins/conformance/fixtures/ytm/recorded.json");

/// # Safety
/// Caller supplies a readable command of len bytes and owns a writable buffer of at least capacity bytes for this call.
/// No allocation crosses the ABI and a failed call leaves the buffer intact.
#[no_mangle]
pub unsafe extern "C" fn fixture_invoke(
    input: *const u8,
    len: u64,
    out: *mut u8,
    capacity: u64,
) -> i64 {
    if input.is_null() || len == 0 || len > 64 || out.is_null() || capacity > 1_048_576 {
        return -1;
    }
    let command = unsafe { std::slice::from_raw_parts(input, len as usize) };
    match std::panic::catch_unwind(|| run(command)) {
        Ok(Ok(bytes)) if bytes.len() <= capacity as usize => {
            unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), out, bytes.len()) };
            bytes.len() as i64
        }
        Ok(Ok(_)) => -2,
        Ok(Err(err)) => {
            eprintln!("Fixture failed: {err}");
            -3
        }
        Err(_) => -4,
    }
}

fn run(command: &[u8]) -> Result<Vec<u8>, String> {
    // A missing mode flag must never turn a live check into a recorded success.
    #[cfg(feature = "live")]
    if command != b"live-lyrics" {
        return Err("live build refuses fixture commands".into());
    }
    let runtime = PluginRuntime::new(Limits::default());
    let now = time::OffsetDateTime::now_utc();
    let verification = runtime
        .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, now)
        .map_err(|e| format!("catalog verification failed: {e}"))?;

    let index = &verification.index;
    let payload = index.payload();
    eprintln!(
        "catalogue OK: revision={} expires={} plugins={}",
        payload.revision,
        payload.expires,
        payload.plugins.len()
    );

    let (plugin, fixture) = match command {
        #[cfg(feature = "live")]
        b"live-lyrics" => ("org.vehicoule.lrclib", "lrclib"),
        b"lyrics" => ("org.vehicoule.lrclib", "lrclib"),
        b"search" | b"BSTsnWoslP4" => ("org.vehicoule.ytm", "ytm"),
        _ => return Err("unrecorded operation".into()),
    };
    let entry = payload
        .plugins
        .iter()
        .find(|p| p.id == plugin)
        .ok_or("fixture guest absent from catalogue")?;
    let wasm_bytes = match entry.id.as_str() {
        "org.vehicoule.lrclib" => LRCLIB_WASM,
        "org.vehicoule.ytm" => YTM_WASM,
        _ => return Err("no embedded guest for catalogue entry".into()),
    };
    let manifest = runtime
        .activate(index, &entry.id, wasm_bytes)
        .map_err(|e| format!("activate failed: {e}"))?;
    eprintln!("activated: {} {}", manifest.id, manifest.version);

    #[cfg(feature = "live")]
    if command == b"live-lyrics" {
        return live_lyrics(&runtime, plugin);
    }

    let fixture_bytes = match fixture {
        "lrclib" => LRCLIB_FIXTURE,
        "ytm" => YTM_FIXTURE,
        _ => return Err("no embedded fixture".into()),
    };
    let transport = Arc::new(FixtureTransport::from_embedded(fixture_bytes, plugin)?);
    if command == b"search" {
        let input = SearchInput {
            query: "Queen Bohemian Rhapsody".into(),
            universe: Some("music".into()),
            kind: Some("track".into()),
            limit: 5,
            locale: None,
        };
        let result: SearchOutput = runtime
            .invoke_with_custom_transport(plugin, "search", &input, transport)
            .map_err(|e| format!("search failed: {e}"))?;
        if result.query != input.query
            || result.items.is_empty()
            || result.items.len() > input.limit
            || result.items.iter().any(|i| i.kind != "track")
        {
            return Err("unexpected YTM results".into());
        }
        return serde_json::to_vec(&result).map_err(|e| e.to_string());
    }
    if fixture == "ytm" {
        let input = ResolveInput {
            provider_id: String::from_utf8(command.to_vec()).unwrap(),
            preferred_client: None,
        };
        let result: ResolveOutput = runtime
            .invoke_with_custom_transport(plugin, "resolve", &input, transport)
            .map_err(|e| format!("resolve failed: {e}"))?;
        if result.provider_id != input.provider_id
            || result.streams.is_empty()
            || result
                .streams
                .iter()
                .any(|s| !s.url.starts_with("https://"))
        {
            return Err("unexpected recorded stream response".into());
        }
        // Recorded URLs are transient. Return only the identity to Blood.
        return Ok(result.provider_id.into_bytes());
    }
    let input = LyricsInput {
        title: "Bohemian Rhapsody".into(),
        artists: vec!["Queen".into()],
        album: Some("A Night At The Opera".into()),
        duration_ms: Some(354_000),
        isrc: None,
    };

    let output: LyricsOutput = runtime
        .invoke_with_custom_transport("org.vehicoule.lrclib", "lyrics", &input, transport)
        .map_err(|e| format!("lyrics invoke failed: {e}"))?;

    if output.provider_id != "19080"
        || output.instrumental
        || output.synced_lyrics.is_none()
        || output.track_name != input.title
        || output.artist_name != input.artists[0]
    {
        return Err("unexpected LRCLIB fixture result".into());
    }
    serde_json::to_vec(&output).map_err(|e| e.to_string())
}

#[derive(Deserialize)]
struct FixtureExchange {
    method: String,
    #[serde(default, rename = "bodyContains")]
    needles: Vec<String>,
    url: String,
    #[serde(rename = "statusCode")]
    status: u16,
    headers: BTreeMap<String, String>,
    body: String,
}

#[derive(Deserialize)]
struct FixtureTransport {
    #[serde(rename = "pluginId")]
    plugin: String,
    exchanges: Vec<FixtureExchange>,
}

impl FixtureTransport {
    fn from_embedded(bytes: &[u8], plugin: &str) -> Result<Self, String> {
        let data: Self = serde_json::from_slice(bytes).map_err(|e| e.to_string())?;
        if data.plugin != plugin {
            return Err("wrong plugin fixture".into());
        }
        Ok(data)
    }
}

impl HttpTransport for FixtureTransport {
    fn execute(&self, req: EgressRequest) -> Result<EgressResponse, EgressError> {
        let body = std::str::from_utf8(&req.body)
            .map_err(|_| EgressError::PolicyDenied("invalid fixture body".into()))?;
        for ex in &self.exchanges {
            if req.method.as_str() == ex.method
                && match ex.method.as_str() {
                    "GET" => body.is_empty(),
                    "POST" => !ex.needles.is_empty() && ex.needles.iter().all(|n| body.contains(n)),
                    _ => false,
                }
                && ex.url == req.url
            {
                return Ok(EgressResponse {
                    status: ex.status,
                    headers: ex.headers.clone(),
                    body: ex.body.as_bytes().to_vec(),
                    final_url: req.url,
                });
            }
        }
        Err(EgressError::PolicyDenied(
            "unmatched fixture request".into(),
        ))
    }
}

#[cfg(test)]
mod cancellation;
#[cfg(test)]
mod lifecycle;
#[cfg(test)]
mod limits;
#[cfg(test)]
mod negative;
#[cfg(test)]
mod reuse;
#[cfg(test)]
mod test_support;

#[cfg(feature = "live")]
fn live_lyrics(runtime: &PluginRuntime, plugin: &str) -> Result<Vec<u8>, String> {
    use vehicoule_plugins_host::HostError;
    // The blocking FFI caller stays outside Tokio. Only the HTTP driver runs there.
    let executor = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .enable_all()
        .build()
        .map_err(|_| "HTTP executor unavailable")?;
    let input = LyricsInput {
        title: "Bohemian Rhapsody".into(),
        artists: vec!["Queen".into()],
        album: None,
        duration_ms: Some(354_000),
        isrc: None,
    };
    let grant = runtime.grant_for(plugin).ok_or("missing native grant")?;
    let result: Result<LyricsOutput, _> = runtime.invoke(
        plugin,
        "lyrics",
        &input,
        vehicoule_egress::CallCancel::new(),
        executor.handle().clone(),
    );
    runtime.deactivate(plugin);
    if !grant.is_revoked() {
        return Err("grant remained active".into());
    }
    // Never print transport errors, request data, or response text.
    let output = result.map_err(|error| match error {
        HostError::Domain(e) => {
            format!("LRCLIB {:?}, retry after {:?} ms", e.code, e.retry_after_ms)
        }
        HostError::Offline(_) => "offline".into(),
        HostError::Timeout | HostError::UpstreamTimeout(_) => "timeout".into(),
        HostError::PolicyDenied(_) => "policy denied".into(),
        HostError::Revoked => "revoked".into(),
        HostError::Cancelled => "cancelled".into(),
        _ => "host failure".into(),
    })?;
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
