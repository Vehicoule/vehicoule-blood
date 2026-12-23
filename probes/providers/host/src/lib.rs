//! Offline LRCLIB experiment. host.sh builds only from archived sibling pins.
use serde::Deserialize;
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;
use vehicoule_contract::{LyricsInput, LyricsOutput};
use vehicoule_egress::{EgressError, EgressRequest, EgressResponse};
use vehicoule_plugins_host::{HttpTransport, Limits, PluginRuntime};

/// # Safety
/// Caller owns a writable buffer of at least capacity bytes for this call.
/// No allocation crosses the ABI and a failed call leaves the buffer intact.
#[no_mangle]
pub unsafe extern "C" fn fixture_lyrics(out: *mut u8, capacity: u64) -> i64 {
    if out.is_null() || capacity > 1_048_576 {
        return -1;
    }
    match std::panic::catch_unwind(run) {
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

fn run() -> Result<Vec<u8>, String> {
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

    // 3. Activate LRCLIB from the verified index.
    let entry = payload
        .plugins
        .iter()
        .find(|p| p.id == "org.vehicoule.lrclib")
        .ok_or("org.vehicoule.lrclib not in catalogue")?;
    let wasm_bytes = read(&catalog_dir.join(&entry.url))?;
    let manifest = runtime
        .activate(index, &entry.id, &wasm_bytes)
        .map_err(|e| format!("activate failed: {e}"))?;
    eprintln!("activated: {} {}", manifest.id, manifest.version);

    // 4. Invoke `lyrics` with the recorded fixture transport only.
    let fixture_path = plugins_dir.join("conformance/fixtures/lrclib/recorded.json");
    let transport = Arc::new(FixtureTransport::from_recorded(&fixture_path)?);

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
    fn from_recorded(path: &Path) -> Result<Self, String> {
        let data: Self = serde_json::from_slice(&read(path)?).map_err(|e| e.to_string())?;
        if data.plugin != "org.vehicoule.lrclib" {
            return Err("wrong plugin fixture".into());
        }
        Ok(data)
    }
}

impl HttpTransport for FixtureTransport {
    fn execute(&self, req: EgressRequest) -> Result<EgressResponse, EgressError> {
        for ex in &self.exchanges {
            if req.method.as_str() == "GET"
                && ex.method == "GET"
                && req.body.is_empty()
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
        Err(EgressError::PolicyDenied("unmatched LRCLIB request".into()))
    }
}
