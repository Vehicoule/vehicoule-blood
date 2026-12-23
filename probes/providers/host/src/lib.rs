//! Offline signed guest experiment. host.sh builds only from archived sibling pins.
use serde::Deserialize;
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;
use vehicoule_contract::{
    LyricsInput, LyricsOutput, ResolveInput, ResolveOutput, SearchInput, SearchOutput,
};
use vehicoule_egress::{EgressError, EgressRequest, EgressResponse};
use vehicoule_plugins_host::{HttpTransport, Limits, PluginRuntime};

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
    let plugins_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../../vehicoule-plugins");
    let catalog_dir = plugins_dir.join("catalog");
    let anchor_bytes = read(&catalog_dir.join("trust-anchor.json"))?;
    let keys_bytes = read(&catalog_dir.join("keys.json"))?;
    let index_bytes = read(&catalog_dir.join("index.json"))?;

    let runtime = PluginRuntime::new(Limits::default());
    let now = time::OffsetDateTime::now_utc();
    let verification = runtime
        .verify_catalog(&anchor_bytes, &[&keys_bytes], &index_bytes, now)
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
        b"lyrics" => ("org.vehicoule.lrclib", "lrclib"),
        b"search" | b"BSTsnWoslP4" => ("org.vehicoule.ytm", "ytm"),
        _ => return Err("unrecorded operation".into()),
    };
    let entry = payload
        .plugins
        .iter()
        .find(|p| p.id == plugin)
        .ok_or("fixture guest absent from catalogue")?;
    let wasm_bytes = read(&catalog_dir.join(&entry.url))?;
    let manifest = runtime
        .activate(index, &entry.id, &wasm_bytes)
        .map_err(|e| format!("activate failed: {e}"))?;
    eprintln!("activated: {} {}", manifest.id, manifest.version);

    let path = plugins_dir.join(format!("conformance/fixtures/{fixture}/recorded.json"));
    let transport = Arc::new(FixtureTransport::from_recorded(&path, plugin)?);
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

fn read(path: &Path) -> Result<Vec<u8>, String> {
    std::fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))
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
    fn from_recorded(path: &Path, plugin: &str) -> Result<Self, String> {
        let data: Self = serde_json::from_slice(&read(path)?).map_err(|e| e.to_string())?;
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
