//! Production Provider Host C ABI (`vcp_*`) for unified Dart/Flutter SDK consumers.
//!
//! All entry points are panic-safe (`catch_unwind`), thread-safe via a global
//! handle table (`Mutex<BTreeMap<u64, Arc<SdkSession>>>`), and follow a strict
//! caller-owned-buffer contract with no cross-ABI heap allocation.

use super::*;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;

/// Successful status code for integer-returning `vcp_*` functions.
pub const VCP_OK: i32 = 0;
/// Invalid arguments, null pointer with non-zero length, invalid UTF-8/JSON, or unknown handle.
pub const VCP_ERR_INVALID_ARGS: i32 = -1;
/// Output exceeds maximum ABI payload size (`SDK_MAX_OUTPUT_BYTES`).
pub const VCP_ERR_BUFFER_TOO_SMALL: i32 = -2;
/// Generic host, runtime, serialization, or I/O failure.
pub const VCP_ERR_HOST: i32 = -3;
/// Caught unwind panic across the FFI boundary.
pub const VCP_ERR_PANIC: i32 = -4;
/// Unsupported mode (e.g. `live_mode` in non-live build) or unknown plugin/operation.
pub const VCP_ERR_UNSUPPORTED: i32 = -5;
/// Plugin is not installed or not currently active.
pub const VCP_ERR_NOT_ACTIVE: i32 = -7;
/// Plugin grant was revoked during invocation.
pub const VCP_ERR_REVOKED: i32 = -8;
/// Persisted trust state is missing, corrupt, or evicted during offline reactivation.
pub const VCP_ERR_EVICTED: i32 = -9;
/// Signature or digest verification failed (tampered artifact or metadata).
pub const VCP_ERR_TAMPERED: i32 = -10;
/// Plugin is currently in host-enforced rate-limit cooldown.
pub const VCP_ERR_COOLING_DOWN: i32 = -11;
/// Upstream returned a typed rate-limit error (which also armed cooldown).
pub const VCP_ERR_RATE_LIMITED: i32 = -12;
/// Host or upstream transport is offline.
pub const VCP_ERR_OFFLINE: i32 = -13;
/// Invocation or upstream transport timed out.
pub const VCP_ERR_TIMEOUT: i32 = -14;
/// Egress or security policy denied the request.
pub const VCP_ERR_POLICY_DENIED: i32 = -15;

const SDK_MAX_PATH_BYTES: usize = 4096;
const SDK_MAX_PLUGIN_ID_BYTES: usize = 128;
const SDK_MAX_INPUT_BYTES: usize = 65_536;
const SDK_MAX_OUTPUT_BYTES: usize = MAX_OUTPUT_BYTES as usize;
const SDK_DEFAULT_SEARCH_LIMIT: usize = 20;
const SDK_MAX_SEARCH_LIMIT: usize = 50;

struct SdkSession {
    runtime: PluginRuntime,
    cooldown: PluginCooldown,
    trust_dir: Option<PathBuf>,
    live_mode: bool,
    verified: Mutex<Option<VerifiedIndex>>,
    #[cfg(feature = "live")]
    tokio_rt: Option<tokio::runtime::Runtime>,
}

static NEXT_HANDLE: AtomicU64 = AtomicU64::new(1);
static SESSIONS: OnceLock<Mutex<BTreeMap<u64, Arc<SdkSession>>>> = OnceLock::new();

fn sessions_table() -> &'static Mutex<BTreeMap<u64, Arc<SdkSession>>> {
    SESSIONS.get_or_init(|| Mutex::new(BTreeMap::new()))
}

fn insert_session(session: SdkSession) -> u64 {
    let session = Arc::new(session);
    let mut table = sessions_table()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    loop {
        let handle = NEXT_HANDLE.fetch_add(1, Ordering::Relaxed);
        if handle != 0 && !table.contains_key(&handle) {
            table.insert(handle, session);
            return handle;
        }
    }
}

fn lookup_session(handle: u64) -> Option<Arc<SdkSession>> {
    if handle == 0 {
        return None;
    }
    let table = sessions_table()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    table.get(&handle).cloned()
}

fn remove_session(handle: u64) -> Option<Arc<SdkSession>> {
    if handle == 0 {
        return None;
    }
    let mut table = sessions_table()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    table.remove(&handle)
}

/// Reads a caller-provided UTF-8 string slice with strict bounds and no NUL bytes.
///
/// # Safety
/// If `len > 0`, `ptr` must be valid for reads of `len` bytes for the duration of this call.
unsafe fn read_utf8_arg<'a>(ptr: *const u8, len: usize, max_len: usize) -> Option<&'a str> {
    if ptr.is_null() || len == 0 || len > max_len {
        return None;
    }
    // SAFETY: Caller verified `ptr` is non-null and readable for `len` bytes, and we checked
    // `1 <= len <= max_len`.
    let bytes = unsafe { std::slice::from_raw_parts(ptr, len) };
    let text = std::str::from_utf8(bytes).ok()?;
    if text.is_empty() || text.contains('\0') {
        return None;
    }
    Some(text)
}

/// Writes `bytes` into the caller-owned buffer following the size-probing contract:
/// - Returns required byte length (`>= 0`).
/// - If `out_ptr` is non-null and `out_len >= bytes.len()`, copies `bytes` into `out_ptr`.
/// - If undersized or `out_ptr` is null (with `out_len == 0`), leaves buffer untouched and
///   still returns required byte length.
///
/// # Safety
/// If `out_len > 0`, `out_ptr` must be valid for writes of `out_len` bytes.
unsafe fn write_out_buffer(bytes: &[u8], out_ptr: *mut u8, out_len: usize) -> i64 {
    if out_ptr.is_null() && out_len > 0 {
        return i64::from(VCP_ERR_INVALID_ARGS);
    }
    if bytes.len() > SDK_MAX_OUTPUT_BYTES {
        return i64::from(VCP_ERR_BUFFER_TOO_SMALL);
    }
    let Ok(required) = i64::try_from(bytes.len()) else {
        return i64::from(VCP_ERR_BUFFER_TOO_SMALL);
    };
    if !out_ptr.is_null() && out_len >= bytes.len() && !bytes.is_empty() {
        // SAFETY: Caller guarantees `out_ptr` is non-null and writable for `out_len` bytes,
        // `out_len >= bytes.len()`, and `bytes` is a distinct Rust-owned buffer so the memory
        // regions cannot overlap.
        unsafe {
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), out_ptr, bytes.len());
        }
    }
    required
}

fn dir_has_persisted_state(dir: &Path) -> bool {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return false;
    };
    for entry in entries.flatten() {
        if let Some(name) = entry.file_name().to_str() {
            if name.ends_with(".trust.json") || name.ends_with(".installed.json") {
                return true;
            }
        }
    }
    false
}

fn open_session_impl(trust_dir: Option<PathBuf>, live_mode: bool) -> Result<SdkSession, String> {
    #[cfg(not(feature = "live"))]
    if live_mode {
        return Err("live mode requires the live crate feature".into());
    }

    #[cfg(feature = "live")]
    let tokio_rt = if live_mode {
        Some(
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(1)
                .enable_all()
                .build()
                .map_err(|e| format!("failed to initialize HTTP executor: {e}"))?,
        )
    } else {
        None
    };

    let has_persisted = trust_dir
        .as_deref()
        .is_some_and(dir_has_persisted_state);

    if let Some(ref dir) = trust_dir {
        if !has_persisted {
            std::fs::create_dir_all(dir)
                .map_err(|e| format!("create trust dir failed: {e}"))?;
        }
    }

    let runtime = match &trust_dir {
        Some(dir) => PluginRuntime::with_trust_dir(Limits::default(), Some(dir.clone())),
        None => PluginRuntime::new(Limits::default()),
    };

    // If a trust directory already contains persisted trust or installed-slot state,
    // keep it untouched so offline `vcp_reactivate` enforces fail-closed verification
    // against the on-disk state rather than overwriting it.
    let verified = if has_persisted {
        None
    } else {
        let now = time::OffsetDateTime::now_utc();
        let verification = runtime
            .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, now)
            .map_err(|e| format!("catalog verification failed: {e}"))?;
        Some(verification.index)
    };

    Ok(SdkSession {
        runtime,
        cooldown: PluginCooldown::new(),
        trust_dir,
        live_mode,
        verified: Mutex::new(verified),
        #[cfg(feature = "live")]
        tokio_rt,
    })
}

fn map_host_error(err: &HostError) -> i32 {
    match err {
        HostError::NotInstalled(_) => VCP_ERR_NOT_ACTIVE,
        HostError::Revoked => VCP_ERR_REVOKED,
        HostError::Domain(e) if e.code == ErrorCode::RateLimited => VCP_ERR_RATE_LIMITED,
        HostError::Offline(_) => VCP_ERR_OFFLINE,
        HostError::Timeout | HostError::UpstreamTimeout(_) => VCP_ERR_TIMEOUT,
        HostError::PolicyDenied(_) => VCP_ERR_POLICY_DENIED,
        HostError::BadSignature(_) | HostError::Trust { .. } => VCP_ERR_TAMPERED,
        _ => VCP_ERR_HOST,
    }
}

fn is_valid_https_url(raw: &str, live_mode: bool, expires_at: Option<u64>) -> bool {
    if !raw.starts_with("https://") {
        return false;
    }
    let after_scheme = &raw["https://".len()..];
    let authority = after_scheme
        .split(['/', '?', '#'])
        .next()
        .unwrap_or("");
    if authority.is_empty()
        || authority.contains('@')
        || authority.contains('\\')
        || authority
            .bytes()
            .any(|b| b.is_ascii_control() || b.is_ascii_whitespace())
    {
        return false;
    }
    let host = authority.split(':').next().unwrap_or("");
    if host.is_empty() {
        return false;
    }

    #[cfg(feature = "live")]
    {
        let Ok(parsed) = url::Url::parse(raw) else {
            return false;
        };
        if parsed.scheme() != "https"
            || !parsed.username().is_empty()
            || parsed.password().is_some()
            || parsed.host_str().is_none_or(|h| h.is_empty())
        {
            return false;
        }
        if live_mode {
            let now_ms = time::OffsetDateTime::now_utc().unix_timestamp_nanos() / 1_000_000;
            if parsed.port_or_known_default() != Some(443)
                || !expires_at.is_some_and(|exp| i128::from(exp) > now_ms)
            {
                return false;
            }
        }
    }
    #[cfg(not(feature = "live"))]
    let _ = (live_mode, expires_at);

    true
}

fn invoke_plugin<I, O>(
    session: &SdkSession,
    plugin_id: &str,
    operation: &str,
    input: &I,
) -> Result<O, i32>
where
    I: Serialize,
    O: DeserializeOwned,
{
    if !session.runtime.is_active(plugin_id) {
        return Err(VCP_ERR_NOT_ACTIVE);
    }
    if session.cooldown.check(plugin_id).is_err() {
        return Err(VCP_ERR_COOLING_DOWN);
    }
    let result = if session.live_mode {
        #[cfg(feature = "live")]
        {
            let rt = session.tokio_rt.as_ref().ok_or(VCP_ERR_UNSUPPORTED)?;
            let cancel = vehicoule_egress::CallCancel::new();
            session
                .runtime
                .invoke(plugin_id, operation, input, cancel, rt.handle().clone())
        }
        #[cfg(not(feature = "live"))]
        {
            return Err(VCP_ERR_UNSUPPORTED);
        }
    } else {
        let fixture_bytes = match plugin_id {
            "org.vehicoule.lrclib" => LRCLIB_FIXTURE,
            "org.vehicoule.ytm" => YTM_FIXTURE,
            _ => return Err(VCP_ERR_UNSUPPORTED),
        };
        let transport = Arc::new(
            FixtureTransport::from_embedded(fixture_bytes, plugin_id)
                .map_err(|_| VCP_ERR_HOST)?,
        );
        session
            .runtime
            .invoke_with_custom_transport(plugin_id, operation, input, transport)
    };
    match result {
        Ok(output) => Ok(output),
        Err(err) => {
            session.cooldown.observe_host_error(plugin_id, &err);
            Err(map_host_error(&err))
        }
    }
}

#[derive(Debug, Serialize, Deserialize)]
struct SdkPluginStatus {
    id: String,
    name: String,
    version: String,
    installed: bool,
    active: bool,
    capabilities: Vec<String>,
    cooldown_ms: u64,
}

#[derive(Debug, Serialize, Deserialize)]
struct SdkStatusResponse {
    live_mode: bool,
    plugins: Vec<SdkPluginStatus>,
}

#[derive(Debug, Deserialize)]
struct SdkSearchInput {
    query: String,
    #[serde(default)]
    universe: Option<String>,
    #[serde(default)]
    kind: Option<String>,
    #[serde(default)]
    limit: Option<usize>,
    #[serde(default)]
    locale: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
struct SdkSearchItem {
    provider_id: String,
    plugin_id: String,
    kind: String,
    title: String,
    artists: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    album: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    duration_ms: Option<u64>,
}

#[derive(Debug, Serialize, Deserialize)]
struct SdkSearchOutput {
    query: String,
    plugin_id: String,
    items: Vec<SdkSearchItem>,
}

#[derive(Debug, Deserialize)]
struct SdkResolveInput {
    #[serde(alias = "providerId", alias = "provider_id")]
    id: String,
    #[serde(default, alias = "preferredClient")]
    preferred_client: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
struct SdkResolveOutput {
    id: String,
    plugin_id: String,
    stream_count: usize,
    mime_type: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    bitrate_kbps: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    expires_at: Option<u64>,
}

#[derive(Debug, Deserialize)]
struct SdkLyricsInput {
    title: String,
    #[serde(default)]
    artist: Option<String>,
    #[serde(default)]
    artists: Option<Vec<String>>,
    #[serde(default)]
    album: Option<String>,
    #[serde(default, alias = "durationMs")]
    duration_ms: Option<u64>,
    #[serde(default)]
    isrc: Option<String>,
}

fn normalize_search_kind(kind: Option<String>) -> Option<String> {
    kind.map(|k| match k.as_str() {
        "tracks" => "track".to_string(),
        "albums" => "album".to_string(),
        "artists" => "artist".to_string(),
        "playlists" => "playlist".to_string(),
        _ => k,
    })
}

fn build_status_json(session: &SdkSession) -> Result<Vec<u8>, i32> {
    let entries: Vec<vehicoule_trust::PluginEntry> = {
        let guard = session
            .verified
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if let Some(ref index) = *guard {
            index.payload().plugins.clone()
        } else {
            vehicoule_trust::parse_index_document(INDEX)
                .map_err(|_| VCP_ERR_HOST)?
                .signed
                .plugins
        }
    };

    let mut plugins = Vec::with_capacity(entries.len());
    for entry in entries {
        let active = session.runtime.is_active(&entry.id);
        let slot_persisted = session
            .trust_dir
            .as_deref()
            .and_then(|dir| installed_slot_path(dir, &entry.id).ok())
            .is_some_and(|path| path.is_file());
        let cooldown_ms = session
            .cooldown
            .remaining(&entry.id)
            .map(|d| d.as_millis().max(1) as u64)
            .unwrap_or(0);
        plugins.push(SdkPluginStatus {
            id: entry.id,
            name: entry.name,
            version: entry.version,
            installed: active || slot_persisted,
            active,
            capabilities: entry.capabilities,
            cooldown_ms,
        });
    }

    serde_json::to_vec(&SdkStatusResponse {
        live_mode: session.live_mode,
        plugins,
    })
    .map_err(|_| VCP_ERR_HOST)
}

fn activate_impl(session: &SdkSession, plugin_id: &str) -> Result<(), i32> {
    let wasm = embedded_wasm(plugin_id).map_err(|_| VCP_ERR_UNSUPPORTED)?;

    // Ensure a verified catalogue index is available (verifying lazily if the session
    // opened against an existing persisted trust directory).
    let mut guard = session
        .verified
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    if guard.is_none() {
        let now = time::OffsetDateTime::now_utc();
        let verification = session
            .runtime
            .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, now)
            .map_err(|err| map_host_error(&err))?;
        *guard = Some(verification.index);
    }
    let index = guard.as_ref().ok_or(VCP_ERR_HOST)?;

    session
        .runtime
        .activate(index, plugin_id, wasm)
        .map_err(|err| map_host_error(&err))?;

    if !session.runtime.is_active(plugin_id)
        || !session
            .runtime
            .grant_for(plugin_id)
            .is_some_and(|grant| !grant.is_revoked())
    {
        return Err(VCP_ERR_HOST);
    }

    if let Some(ref dir) = session.trust_dir {
        let entry = index
            .payload()
            .plugins
            .iter()
            .find(|p| p.id == plugin_id)
            .ok_or(VCP_ERR_HOST)?;
        write_installed_slot(dir, plugin_id, &entry.version, &entry.sha256)
            .map_err(|_| VCP_ERR_HOST)?;
    }

    Ok(())
}

fn reactivate_impl(session: &SdkSession, plugin_id: &str) -> Result<(), i32> {
    let wasm = embedded_wasm(plugin_id).map_err(|_| VCP_ERR_UNSUPPORTED)?;
    let dir = session.trust_dir.as_deref().ok_or(VCP_ERR_EVICTED)?;
    let slot_path = installed_slot_path(dir, plugin_id).map_err(|_| VCP_ERR_UNSUPPORTED)?;
    let Ok(slot_bytes) = std::fs::read(&slot_path) else {
        return Err(VCP_ERR_EVICTED);
    };
    let Ok(slot) = serde_json::from_slice::<InstalledSlot>(&slot_bytes) else {
        return Err(VCP_ERR_EVICTED);
    };

    let mut evicted = Vec::new();
    match session.runtime.reactivate_persisted(
        TRUST_ANCHOR,
        &[KEYS],
        INDEX,
        plugin_id,
        &slot.version,
        &slot.sha256,
        wasm,
        &mut evicted,
    ) {
        Ok(
            ReactivationOutcome::Active { .. }
            | ReactivationOutcome::ActiveWithUpdate { .. },
        ) => {
            if !session.runtime.is_active(plugin_id)
                || !session
                    .runtime
                    .grant_for(plugin_id)
                    .is_some_and(|grant| !grant.is_revoked())
            {
                return Err(VCP_ERR_HOST);
            }
            Ok(())
        }
        Ok(ReactivationOutcome::Evicted { .. }) => {
            if session.runtime.is_active(plugin_id) {
                return Err(VCP_ERR_HOST);
            }
            Err(VCP_ERR_EVICTED)
        }
        Err(HostError::BadSignature(_) | HostError::Trust { .. }) => {
            if session.runtime.is_active(plugin_id) {
                return Err(VCP_ERR_HOST);
            }
            Err(VCP_ERR_TAMPERED)
        }
        Err(err) => Err(map_host_error(&err)),
    }
}

fn deactivate_impl(session: &SdkSession, plugin_id: &str) -> Result<(), i32> {
    let grant = session.runtime.grant_for(plugin_id);
    session.runtime.deactivate(plugin_id);
    if session.runtime.is_active(plugin_id) {
        return Err(VCP_ERR_HOST);
    }
    if grant.is_some_and(|g| !g.is_revoked()) {
        return Err(VCP_ERR_HOST);
    }
    Ok(())
}

fn search_impl(session: &SdkSession, plugin_id: &str, input_json: &str) -> Result<Vec<u8>, i32> {
    let parsed: SdkSearchInput =
        serde_json::from_str(input_json).map_err(|_| VCP_ERR_INVALID_ARGS)?;
    let query = parsed.query.trim();
    if query.is_empty() {
        return Err(VCP_ERR_INVALID_ARGS);
    }
    let limit = parsed.limit.unwrap_or(SDK_DEFAULT_SEARCH_LIMIT);
    if limit == 0 || limit > SDK_MAX_SEARCH_LIMIT {
        return Err(VCP_ERR_INVALID_ARGS);
    }

    let contract_input = SearchInput {
        query: parsed.query,
        universe: parsed.universe.or_else(|| Some("music".into())),
        kind: normalize_search_kind(parsed.kind),
        limit,
        locale: parsed.locale,
    };

    let output: SearchOutput = invoke_plugin(session, plugin_id, "search", &contract_input)?;

    let sanitized = SdkSearchOutput {
        query: output.query,
        plugin_id: plugin_id.to_string(),
        items: output
            .items
            .into_iter()
            .take(limit)
            .map(|item| SdkSearchItem {
                provider_id: item.provider_id,
                plugin_id: plugin_id.to_string(),
                kind: item.kind,
                title: item.title,
                artists: item.artists,
                album: item.album,
                duration_ms: item.duration_ms,
            })
            .collect(),
    };

    serde_json::to_vec(&sanitized).map_err(|_| VCP_ERR_HOST)
}

fn resolve_impl(session: &SdkSession, plugin_id: &str, input_json: &str) -> Result<Vec<u8>, i32> {
    let parsed: SdkResolveInput =
        serde_json::from_str(input_json).map_err(|_| VCP_ERR_INVALID_ARGS)?;
    if parsed.id.trim().is_empty() {
        return Err(VCP_ERR_INVALID_ARGS);
    }

    let contract_input = ResolveInput {
        provider_id: parsed.id,
        preferred_client: parsed.preferred_client,
    };

    let output: ResolveOutput = invoke_plugin(session, plugin_id, "resolve", &contract_input)?;
    if output.provider_id != contract_input.provider_id {
        return Err(VCP_ERR_HOST);
    }

    let valid_streams: Vec<_> = output
        .streams
        .into_iter()
        .filter(|stream| is_valid_https_url(&stream.url, session.live_mode, stream.expires_at))
        .collect();
    if valid_streams.is_empty() {
        return Err(VCP_ERR_HOST);
    }

    // Prefer audio streams with the highest bitrate; fall back to the first validated stream.
    let primary = valid_streams
        .iter()
        .filter(|s| s.mime.starts_with("audio/"))
        .max_by_key(|s| s.bitrate.unwrap_or(0))
        .or_else(|| valid_streams.first())
        .ok_or(VCP_ERR_HOST)?;

    let sanitized = SdkResolveOutput {
        id: output.provider_id,
        plugin_id: plugin_id.to_string(),
        stream_count: valid_streams.len(),
        mime_type: primary.mime.clone(),
        bitrate_kbps: primary.bitrate.map(|bps| bps / 1000),
        expires_at: primary.expires_at,
    };

    serde_json::to_vec(&sanitized).map_err(|_| VCP_ERR_HOST)
}

fn lyrics_impl(session: &SdkSession, plugin_id: &str, input_json: &str) -> Result<Vec<u8>, i32> {
    let parsed: SdkLyricsInput =
        serde_json::from_str(input_json).map_err(|_| VCP_ERR_INVALID_ARGS)?;
    if parsed.title.trim().is_empty() {
        return Err(VCP_ERR_INVALID_ARGS);
    }
    let mut artists = parsed.artists.unwrap_or_default();
    if let Some(single) = parsed.artist {
        if !single.trim().is_empty() && artists.is_empty() {
            artists.push(single);
        }
    }
    artists.retain(|a| !a.trim().is_empty());
    if artists.is_empty() {
        return Err(VCP_ERR_INVALID_ARGS);
    }

    let contract_input = LyricsInput {
        title: parsed.title,
        artists,
        album: parsed.album,
        duration_ms: parsed.duration_ms,
        isrc: parsed.isrc,
    };

    let output: LyricsOutput = invoke_plugin(session, plugin_id, "lyrics", &contract_input)?;
    serde_json::to_vec(&output).map_err(|_| VCP_ERR_HOST)
}

/// Opens a provider host session handle (`> 0` on success, `0` on failure).
///
/// # Safety
/// If `trust_dir_len > 0`, `trust_dir_ptr` must be non-null and valid for reads of
/// `trust_dir_len` UTF-8 bytes for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn vcp_open(
    trust_dir_ptr: *const u8,
    trust_dir_len: usize,
    live_mode: bool,
) -> u64 {
    let res = std::panic::catch_unwind(|| {
        let trust_dir = if trust_dir_len == 0 {
            None
        } else {
            // SAFETY: Caller guarantees `trust_dir_ptr` is readable for `trust_dir_len` bytes
            // when `trust_dir_len > 0`.
            let path_str = unsafe { read_utf8_arg(trust_dir_ptr, trust_dir_len, SDK_MAX_PATH_BYTES) }?;
            Some(PathBuf::from(path_str))
        };
        match open_session_impl(trust_dir, live_mode) {
            Ok(session) => Some(insert_session(session)),
            Err(_) => None,
        }
    });
    match res {
        Ok(Some(handle)) => handle,
        Ok(None) | Err(_) => 0,
    }
}

/// Writes session and plugin status JSON into the caller-owned buffer.
///
/// Follows the size-probing contract: returns required byte length (`>= 0`); copies bytes only
/// when `out_ptr` is non-null and `out_len >= required_len`. Returns a negative error code on
/// invalid handle or failure.
///
/// # Safety
/// If `out_len > 0`, `out_ptr` must be non-null and writable for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_status(handle: u64, out_ptr: *mut u8, out_len: usize) -> i64 {
    if out_ptr.is_null() && out_len > 0 {
        return i64::from(VCP_ERR_INVALID_ARGS);
    }
    let res = std::panic::catch_unwind(|| {
        let Some(session) = lookup_session(handle) else {
            return i64::from(VCP_ERR_INVALID_ARGS);
        };
        match build_status_json(&session) {
            Ok(bytes) => {
                // SAFETY: Caller guarantees `out_ptr` is writable for `out_len` bytes when
                // `out_len > 0`, and we rejected `(null, >0)` above.
                unsafe { write_out_buffer(&bytes, out_ptr, out_len) }
            }
            Err(code) => i64::from(code),
        }
    });
    res.unwrap_or_else(|_| i64::from(VCP_ERR_PANIC))
}

/// Activates a signed catalogue plugin on `handle` (verifying digest and persisting trust/slot
/// when a trust directory is configured). Returns `0` on success, negative error code on failure.
///
/// # Safety
/// `plugin_id_ptr` must be non-null and valid for reads of `plugin_id_len` UTF-8 bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_activate(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
) -> i32 {
    let res = std::panic::catch_unwind(|| {
        let Some(session) = lookup_session(handle) else {
            return VCP_ERR_INVALID_ARGS;
        };
        // SAFETY: Caller guarantees `plugin_id_ptr` is readable for `plugin_id_len` bytes.
        let Some(plugin_id) =
            (unsafe { read_utf8_arg(plugin_id_ptr, plugin_id_len, SDK_MAX_PLUGIN_ID_BYTES) })
        else {
            return VCP_ERR_INVALID_ARGS;
        };
        match activate_impl(&session, plugin_id) {
            Ok(()) => VCP_OK,
            Err(code) => code,
        }
    });
    res.unwrap_or(VCP_ERR_PANIC)
}

/// Reactivates a previously installed plugin offline from the persisted trust directory.
/// Fails closed (`-9` evicted / `-10` tampered) when persisted trust or slot metadata is
/// missing, corrupt, or tampered. Returns `0` on success, negative error code on failure.
///
/// # Safety
/// `plugin_id_ptr` must be non-null and valid for reads of `plugin_id_len` UTF-8 bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_reactivate(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
) -> i32 {
    let res = std::panic::catch_unwind(|| {
        let Some(session) = lookup_session(handle) else {
            return VCP_ERR_INVALID_ARGS;
        };
        // SAFETY: Caller guarantees `plugin_id_ptr` is readable for `plugin_id_len` bytes.
        let Some(plugin_id) =
            (unsafe { read_utf8_arg(plugin_id_ptr, plugin_id_len, SDK_MAX_PLUGIN_ID_BYTES) })
        else {
            return VCP_ERR_INVALID_ARGS;
        };
        match reactivate_impl(&session, plugin_id) {
            Ok(()) => VCP_OK,
            Err(code) => code,
        }
    });
    res.unwrap_or(VCP_ERR_PANIC)
}

/// Deactivates a plugin and retires its native egress grant cleanly.
/// Returns `0` on success, negative error code on failure.
///
/// # Safety
/// `plugin_id_ptr` must be non-null and valid for reads of `plugin_id_len` UTF-8 bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_deactivate(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
) -> i32 {
    let res = std::panic::catch_unwind(|| {
        let Some(session) = lookup_session(handle) else {
            return VCP_ERR_INVALID_ARGS;
        };
        // SAFETY: Caller guarantees `plugin_id_ptr` is readable for `plugin_id_len` bytes.
        let Some(plugin_id) =
            (unsafe { read_utf8_arg(plugin_id_ptr, plugin_id_len, SDK_MAX_PLUGIN_ID_BYTES) })
        else {
            return VCP_ERR_INVALID_ARGS;
        };
        match deactivate_impl(&session, plugin_id) {
            Ok(()) => VCP_OK,
            Err(code) => code,
        }
    });
    res.unwrap_or(VCP_ERR_PANIC)
}

/// Invokes a provider plugin's `search` operation and writes sanitized JSON (with raw URLs
/// stripped) into the caller-owned buffer.
///
/// Returns required byte length (`>= 0`), or negative error code (`-7` not active,
/// `-11` cooling down, `-1` invalid args/handle, etc.).
///
/// # Safety
/// `plugin_id_ptr` must be readable for `plugin_id_len` bytes, `input_json_ptr` must be readable
/// for `input_json_len` bytes, and if `out_len > 0`, `out_ptr` must be writable for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_search(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
    input_json_ptr: *const u8,
    input_json_len: usize,
    out_ptr: *mut u8,
    out_len: usize,
) -> i64 {
    if out_ptr.is_null() && out_len > 0 {
        return i64::from(VCP_ERR_INVALID_ARGS);
    }
    let res = std::panic::catch_unwind(|| {
        let Some(session) = lookup_session(handle) else {
            return i64::from(VCP_ERR_INVALID_ARGS);
        };
        // SAFETY: Caller guarantees `plugin_id_ptr` is readable for `plugin_id_len` bytes.
        let Some(plugin_id) =
            (unsafe { read_utf8_arg(plugin_id_ptr, plugin_id_len, SDK_MAX_PLUGIN_ID_BYTES) })
        else {
            return i64::from(VCP_ERR_INVALID_ARGS);
        };
        // SAFETY: Caller guarantees `input_json_ptr` is readable for `input_json_len` bytes.
        let Some(input_json) =
            (unsafe { read_utf8_arg(input_json_ptr, input_json_len, SDK_MAX_INPUT_BYTES) })
        else {
            return i64::from(VCP_ERR_INVALID_ARGS);
        };
        match search_impl(&session, plugin_id, input_json) {
            Ok(bytes) => {
                // SAFETY: Caller guarantees `out_ptr` is writable for `out_len` bytes when
                // `out_len > 0`, and we rejected `(null, >0)` above.
                unsafe { write_out_buffer(&bytes, out_ptr, out_len) }
            }
            Err(code) => i64::from(code),
        }
    });
    res.unwrap_or_else(|_| i64::from(VCP_ERR_PANIC))
}

/// Invokes a provider plugin's `resolve` operation, validates HTTPS stream URLs, and writes
/// sanitized resolution metadata JSON (never exposing raw stream URLs) into the caller-owned buffer.
///
/// Returns required byte length (`>= 0`), or negative error code.
///
/// # Safety
/// `plugin_id_ptr` must be readable for `plugin_id_len` bytes, `input_json_ptr` must be readable
/// for `input_json_len` bytes, and if `out_len > 0`, `out_ptr` must be writable for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_resolve(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
    input_json_ptr: *const u8,
    input_json_len: usize,
    out_ptr: *mut u8,
    out_len: usize,
) -> i64 {
    if out_ptr.is_null() && out_len > 0 {
        return i64::from(VCP_ERR_INVALID_ARGS);
    }
    let res = std::panic::catch_unwind(|| {
        let Some(session) = lookup_session(handle) else {
            return i64::from(VCP_ERR_INVALID_ARGS);
        };
        // SAFETY: Caller guarantees `plugin_id_ptr` is readable for `plugin_id_len` bytes.
        let Some(plugin_id) =
            (unsafe { read_utf8_arg(plugin_id_ptr, plugin_id_len, SDK_MAX_PLUGIN_ID_BYTES) })
        else {
            return i64::from(VCP_ERR_INVALID_ARGS);
        };
        // SAFETY: Caller guarantees `input_json_ptr` is readable for `input_json_len` bytes.
        let Some(input_json) =
            (unsafe { read_utf8_arg(input_json_ptr, input_json_len, SDK_MAX_INPUT_BYTES) })
        else {
            return i64::from(VCP_ERR_INVALID_ARGS);
        };
        match resolve_impl(&session, plugin_id, input_json) {
            Ok(bytes) => {
                // SAFETY: Caller guarantees `out_ptr` is writable for `out_len` bytes when
                // `out_len > 0`, and we rejected `(null, >0)` above.
                unsafe { write_out_buffer(&bytes, out_ptr, out_len) }
            }
            Err(code) => i64::from(code),
        }
    });
    res.unwrap_or_else(|_| i64::from(VCP_ERR_PANIC))
}

/// Invokes a provider plugin's `lyrics` operation and writes `LyricsOutput` JSON into the
/// caller-owned buffer.
///
/// Returns required byte length (`>= 0`), or negative error code.
///
/// # Safety
/// `plugin_id_ptr` must be readable for `plugin_id_len` bytes, `input_json_ptr` must be readable
/// for `input_json_len` bytes, and if `out_len > 0`, `out_ptr` must be writable for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_lyrics(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
    input_json_ptr: *const u8,
    input_json_len: usize,
    out_ptr: *mut u8,
    out_len: usize,
) -> i64 {
    if out_ptr.is_null() && out_len > 0 {
        return i64::from(VCP_ERR_INVALID_ARGS);
    }
    let res = std::panic::catch_unwind(|| {
        let Some(session) = lookup_session(handle) else {
            return i64::from(VCP_ERR_INVALID_ARGS);
        };
        // SAFETY: Caller guarantees `plugin_id_ptr` is readable for `plugin_id_len` bytes.
        let Some(plugin_id) =
            (unsafe { read_utf8_arg(plugin_id_ptr, plugin_id_len, SDK_MAX_PLUGIN_ID_BYTES) })
        else {
            return i64::from(VCP_ERR_INVALID_ARGS);
        };
        // SAFETY: Caller guarantees `input_json_ptr` is readable for `input_json_len` bytes.
        let Some(input_json) =
            (unsafe { read_utf8_arg(input_json_ptr, input_json_len, SDK_MAX_INPUT_BYTES) })
        else {
            return i64::from(VCP_ERR_INVALID_ARGS);
        };
        match lyrics_impl(&session, plugin_id, input_json) {
            Ok(bytes) => {
                // SAFETY: Caller guarantees `out_ptr` is writable for `out_len` bytes when
                // `out_len > 0`, and we rejected `(null, >0)` above.
                unsafe { write_out_buffer(&bytes, out_ptr, out_len) }
            }
            Err(code) => i64::from(code),
        }
    });
    res.unwrap_or_else(|_| i64::from(VCP_ERR_PANIC))
}

/// Closes and drops a session handle, retiring any active plugin grants.
/// Returns `true` if `handle` was active and removed, `false` otherwise.
///
/// # Safety
/// Safe to call with any `handle` value; double-close returns `false`.
#[no_mangle]
pub unsafe extern "C" fn vcp_close(handle: u64) -> bool {
    let res = std::panic::catch_unwind(|| {
        let Some(session) = remove_session(handle) else {
            return false;
        };
        for plugin_id in ["org.vehicoule.lrclib", "org.vehicoule.ytm"] {
            session.runtime.deactivate(plugin_id);
        }
        drop(session);
        true
    });
    res.unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    const YTM_ID: &str = "org.vehicoule.ytm";
    const LRCLIB_ID: &str = "org.vehicoule.lrclib";

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(tag: &str) -> Self {
            static SEQ: AtomicU64 = AtomicU64::new(0);
            let n = SEQ.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!(
                "vehicoule-sdk-ffi-{}-{tag}-{n}",
                std::process::id()
            ));
            std::fs::create_dir_all(&path).expect("create temp trust dir");
            Self(path)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn call_status(handle: u64) -> SdkStatusResponse {
        // Probe required size with null/0 first.
        // SAFETY: `(null, 0)` is explicitly allowed by the size-probing contract.
        let required = unsafe { vcp_status(handle, std::ptr::null_mut(), 0) };
        assert!(required > 0, "expected positive status size, got {required}");
        let mut buf = vec![0u8; required as usize];
        // SAFETY: `buf` is writable for `buf.len()` bytes.
        let written = unsafe { vcp_status(handle, buf.as_mut_ptr(), buf.len()) };
        assert_eq!(written, required);
        serde_json::from_slice(&buf).expect("valid status json")
    }

    #[test]
    fn ephemeral_session_full_lifecycle_and_buffer_probing() {
        // SAFETY: `trust_dir_len == 0` opens an ephemeral in-memory session.
        let handle = unsafe { vcp_open(std::ptr::null(), 0, false) };
        assert!(handle > 0, "vcp_open must return a non-zero handle");

        // Undersized buffer probe must leave buffer untouched and report required length.
        let mut sentinel = [0xAAu8; 8];
        // SAFETY: `sentinel` is writable for 8 bytes.
        let needed = unsafe { vcp_status(handle, sentinel.as_mut_ptr(), sentinel.len()) };
        assert!(needed > sentinel.len() as i64);
        assert_eq!(sentinel, [0xAAu8; 8], "undersized buffer must not be modified");

        let status = call_status(handle);
        assert!(!status.live_mode);
        assert_eq!(status.plugins.len(), 2);
        assert!(status.plugins.iter().all(|p| !p.active && !p.installed && p.cooldown_ms == 0));

        // Calls before activation must fail with VCP_ERR_NOT_ACTIVE (-7).
        let search_req = br#"{"query":"Queen Bohemian Rhapsody","kind":"tracks","limit":5}"#;
        let mut out = vec![0u8; 65_536];
        // SAFETY: All pointers are valid for their respective slice lengths.
        let rc = unsafe {
            vcp_search(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                search_req.as_ptr(),
                search_req.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert_eq!(rc, i64::from(VCP_ERR_NOT_ACTIVE));

        // Activate both YTM and LRCLIB.
        // SAFETY: Plugin ID strings are valid UTF-8 byte slices.
        assert_eq!(
            unsafe { vcp_activate(handle, YTM_ID.as_ptr(), YTM_ID.len()) },
            VCP_OK
        );
        // SAFETY: Plugin ID strings are valid UTF-8 byte slices.
        assert_eq!(
            unsafe { vcp_activate(handle, LRCLIB_ID.as_ptr(), LRCLIB_ID.len()) },
            VCP_OK
        );

        let status = call_status(handle);
        assert!(status.plugins.iter().all(|p| p.active && p.installed));

        // Search via YTM Wasm guest and check URL stripping.
        // SAFETY: All pointers are valid for their respective slice lengths.
        let search_len = unsafe {
            vcp_search(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                search_req.as_ptr(),
                search_req.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert!(search_len > 0, "vcp_search failed with {search_len}");
        let search_raw = std::str::from_utf8(&out[..search_len as usize]).unwrap();
        assert!(!search_raw.contains("https://"), "raw URLs must be stripped from search JSON");
        assert!(!search_raw.contains("artwork"), "artwork URLs must be stripped from search JSON");
        let search_out: SdkSearchOutput = serde_json::from_str(search_raw).unwrap();
        assert_eq!(search_out.plugin_id, YTM_ID);
        assert_eq!(search_out.query, "Queen Bohemian Rhapsody");
        assert!(!search_out.items.is_empty());
        assert_eq!(search_out.items[0].provider_id, "BSTsnWoslP4");
        assert_eq!(search_out.items[0].plugin_id, YTM_ID);
        assert_eq!(search_out.items[0].kind, "track");

        // Resolve via YTM Wasm guest and check HTTPS validation + metadata sanitization.
        let resolve_req = br#"{"id":"BSTsnWoslP4"}"#;
        // SAFETY: All pointers are valid for their respective slice lengths.
        let resolve_len = unsafe {
            vcp_resolve(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                resolve_req.as_ptr(),
                resolve_req.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert!(resolve_len > 0, "vcp_resolve failed with {resolve_len}");
        let resolve_raw = std::str::from_utf8(&out[..resolve_len as usize]).unwrap();
        assert!(!resolve_raw.contains("https://"), "raw stream URLs must not leak");
        let resolve_out: SdkResolveOutput = serde_json::from_str(resolve_raw).unwrap();
        assert_eq!(resolve_out.id, "BSTsnWoslP4");
        assert_eq!(resolve_out.plugin_id, YTM_ID);
        assert!(resolve_out.stream_count > 0);
        assert!(!resolve_out.mime_type.is_empty());

        // Lyrics via LRCLIB Wasm guest (accepting singular `artist` + snake_case `duration_ms`).
        let lyrics_req = br#"{"title":"Bohemian Rhapsody","artist":"Queen","album":"A Night At The Opera","duration_ms":354000}"#;
        // SAFETY: All pointers are valid for their respective slice lengths.
        let lyrics_len = unsafe {
            vcp_lyrics(
                handle,
                LRCLIB_ID.as_ptr(),
                LRCLIB_ID.len(),
                lyrics_req.as_ptr(),
                lyrics_req.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert!(lyrics_len > 0, "vcp_lyrics failed with {lyrics_len}");
        let lyrics_out: LyricsOutput =
            serde_json::from_slice(&out[..lyrics_len as usize]).unwrap();
        assert_eq!(lyrics_out.provider_id, "19080");
        assert_eq!(lyrics_out.track_name, "Bohemian Rhapsody");
        assert_eq!(lyrics_out.artist_name, "Queen");
        assert!(!lyrics_out.instrumental);
        assert!(lyrics_out.synced_lyrics.is_some());

        // Deactivate YTM and verify calls fail with -7 while LRCLIB stays active.
        // SAFETY: Plugin ID is a valid UTF-8 byte slice.
        assert_eq!(
            unsafe { vcp_deactivate(handle, YTM_ID.as_ptr(), YTM_ID.len()) },
            VCP_OK
        );
        // SAFETY: All pointers are valid for their respective slice lengths.
        let after_deact = unsafe {
            vcp_resolve(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                resolve_req.as_ptr(),
                resolve_req.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert_eq!(after_deact, i64::from(VCP_ERR_NOT_ACTIVE));

        // LRCLIB still works after YTM deactivation.
        // SAFETY: All pointers are valid for their respective slice lengths.
        assert!(
            unsafe {
                vcp_lyrics(
                    handle,
                    LRCLIB_ID.as_ptr(),
                    LRCLIB_ID.len(),
                    lyrics_req.as_ptr(),
                    lyrics_req.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            } > 0
        );

        // Close and verify double-close returns false and closed handle is rejected.
        // SAFETY: `vcp_close` accepts any handle.
        assert!(unsafe { vcp_close(handle) });
        // SAFETY: Double-close returns false cleanly.
        assert!(!unsafe { vcp_close(handle) });
        // SAFETY: Closed handle must be rejected with VCP_ERR_INVALID_ARGS (-1).
        assert_eq!(
            unsafe { vcp_status(handle, std::ptr::null_mut(), 0) },
            i64::from(VCP_ERR_INVALID_ARGS)
        );
    }

    #[test]
    fn cooldown_gates_affected_plugin_without_impacting_peer() {
        // SAFETY: Ephemeral session open.
        let handle = unsafe { vcp_open(std::ptr::null(), 0, false) };
        assert!(handle > 0);
        // SAFETY: Valid plugin ID byte slices.
        assert_eq!(unsafe { vcp_activate(handle, YTM_ID.as_ptr(), YTM_ID.len()) }, VCP_OK);
        // SAFETY: Valid plugin ID byte slices.
        assert_eq!(unsafe { vcp_activate(handle, LRCLIB_ID.as_ptr(), LRCLIB_ID.len()) }, VCP_OK);

        // Arm a cooldown on YTM via the session's PluginCooldown gate.
        let session = lookup_session(handle).expect("session present");
        session
            .cooldown
            .record_cooldown_at(YTM_ID, 30_000, Instant::now());
        drop(session);

        let status = call_status(handle);
        let ytm_status = status.plugins.iter().find(|p| p.id == YTM_ID).unwrap();
        let lrclib_status = status.plugins.iter().find(|p| p.id == LRCLIB_ID).unwrap();
        assert!(ytm_status.cooldown_ms > 0);
        assert_eq!(lrclib_status.cooldown_ms, 0);

        let search_req = br#"{"query":"Queen Bohemian Rhapsody","kind":"tracks","limit":5}"#;
        let lyrics_req = br#"{"title":"Bohemian Rhapsody","artist":"Queen","duration_ms":354000}"#;
        let mut out = vec![0u8; 65_536];

        // YTM must fail fast with VCP_ERR_COOLING_DOWN (-11).
        // SAFETY: All pointers are valid for their respective slice lengths.
        let rc = unsafe {
            vcp_search(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                search_req.as_ptr(),
                search_req.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert_eq!(rc, i64::from(VCP_ERR_COOLING_DOWN));

        // LRCLIB remains completely unaffected.
        // SAFETY: All pointers are valid for their respective slice lengths.
        let lyrics_len = unsafe {
            vcp_lyrics(
                handle,
                LRCLIB_ID.as_ptr(),
                LRCLIB_ID.len(),
                lyrics_req.as_ptr(),
                lyrics_req.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert!(lyrics_len > 0);

        // SAFETY: Clean session teardown.
        assert!(unsafe { vcp_close(handle) });
    }

    #[test]
    fn offline_persisted_reactivation_across_sessions_and_tamper_refusal() {
        let dir = TempDir::new("persist");
        let dir_str = dir.0.to_string_lossy().into_owned();

        // Session 1: verify catalogue, persist trust, activate both plugins, then close.
        // SAFETY: `dir_str` is a valid UTF-8 byte slice.
        let h1 = unsafe { vcp_open(dir_str.as_ptr(), dir_str.len(), false) };
        assert!(h1 > 0);
        // SAFETY: Valid plugin ID byte slices.
        assert_eq!(unsafe { vcp_activate(h1, YTM_ID.as_ptr(), YTM_ID.len()) }, VCP_OK);
        // SAFETY: Valid plugin ID byte slices.
        assert_eq!(unsafe { vcp_activate(h1, LRCLIB_ID.as_ptr(), LRCLIB_ID.len()) }, VCP_OK);
        // SAFETY: Valid close call.
        assert!(unsafe { vcp_close(h1) });

        // Session 2: reopen against same trust dir and reactivate offline.
        // SAFETY: `dir_str` is a valid UTF-8 byte slice.
        let h2 = unsafe { vcp_open(dir_str.as_ptr(), dir_str.len(), false) };
        assert!(h2 > 0);
        let status_before = call_status(h2);
        assert!(status_before.plugins.iter().all(|p| p.installed && !p.active));

        // SAFETY: Valid plugin ID byte slices.
        assert_eq!(unsafe { vcp_reactivate(h2, YTM_ID.as_ptr(), YTM_ID.len()) }, VCP_OK);
        // SAFETY: Valid plugin ID byte slices.
        assert_eq!(unsafe { vcp_reactivate(h2, LRCLIB_ID.as_ptr(), LRCLIB_ID.len()) }, VCP_OK);

        let resolve_req = br#"{"id":"BSTsnWoslP4"}"#;
        let lyrics_req = br#"{"title":"Bohemian Rhapsody","artist":"Queen","duration_ms":354000}"#;
        let mut out = vec![0u8; 65_536];
        // SAFETY: All pointers are valid for their respective slice lengths.
        assert!(
            unsafe {
                vcp_resolve(
                    h2,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    resolve_req.as_ptr(),
                    resolve_req.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            } > 0
        );
        // SAFETY: All pointers are valid for their respective slice lengths.
        assert!(
            unsafe {
                vcp_lyrics(
                    h2,
                    LRCLIB_ID.as_ptr(),
                    LRCLIB_ID.len(),
                    lyrics_req.as_ptr(),
                    lyrics_req.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            } > 0
        );
        // SAFETY: Valid close call.
        assert!(unsafe { vcp_close(h2) });

        // Tamper test 1: corrupt persisted .trust.json must fail closed with VCP_ERR_EVICTED (-9).
        let corrupt = TempDir::new("corrupt");
        for entry in std::fs::read_dir(&dir.0).unwrap().flatten() {
            let dest = corrupt.0.join(entry.file_name());
            if entry.path().is_file() {
                std::fs::copy(entry.path(), &dest).unwrap();
            }
        }
        for entry in std::fs::read_dir(&corrupt.0).unwrap().flatten() {
            if entry.file_name().to_str().is_some_and(|n| n.ends_with(".trust.json")) {
                std::fs::write(entry.path(), b"{ corrupt trust json").unwrap();
            }
        }
        let corrupt_str = corrupt.0.to_string_lossy().into_owned();
        // SAFETY: `corrupt_str` is a valid UTF-8 byte slice.
        let h3 = unsafe { vcp_open(corrupt_str.as_ptr(), corrupt_str.len(), false) };
        assert!(h3 > 0);
        // SAFETY: Valid plugin ID byte slice.
        assert_eq!(
            unsafe { vcp_reactivate(h3, YTM_ID.as_ptr(), YTM_ID.len()) },
            VCP_ERR_EVICTED
        );
        // SAFETY: Valid close call.
        assert!(unsafe { vcp_close(h3) });

        // Tamper test 2: tampered installed sha256 must fail closed with VCP_ERR_TAMPERED (-10).
        let tampered = TempDir::new("tampered");
        for entry in std::fs::read_dir(&dir.0).unwrap().flatten() {
            let dest = tampered.0.join(entry.file_name());
            if entry.path().is_file() {
                std::fs::copy(entry.path(), &dest).unwrap();
            }
        }
        std::fs::write(
            tampered.0.join("org.vehicoule.ytm.installed.json"),
            format!(r#"{{"version":"0.4.1","sha256":"{:064}"}}"#, 0),
        )
        .unwrap();
        let tampered_str = tampered.0.to_string_lossy().into_owned();
        // SAFETY: `tampered_str` is a valid UTF-8 byte slice.
        let h4 = unsafe { vcp_open(tampered_str.as_ptr(), tampered_str.len(), false) };
        assert!(h4 > 0);
        // SAFETY: Valid plugin ID byte slice.
        assert_eq!(
            unsafe { vcp_reactivate(h4, YTM_ID.as_ptr(), YTM_ID.len()) },
            VCP_ERR_TAMPERED
        );
        // SAFETY: Valid close call.
        assert!(unsafe { vcp_close(h4) });
    }

    #[test]
    fn invalid_handles_utf8_and_arguments_fail_closed() {
        // Invalid UTF-8 path -> 0.
        let bad_utf8: [u8; 3] = [0xFF, 0xFE, 0xFD];
        // SAFETY: `bad_utf8` is readable for 3 bytes.
        assert_eq!(unsafe { vcp_open(bad_utf8.as_ptr(), bad_utf8.len(), false) }, 0);

        // NUL byte in path -> 0.
        let nul_path = b"/tmp/foo\0bar";
        // SAFETY: `nul_path` is readable for its length.
        assert_eq!(unsafe { vcp_open(nul_path.as_ptr(), nul_path.len(), false) }, 0);

        // Null pointer with non-zero length -> 0.
        // SAFETY: `vcp_open` checks for null before dereferencing.
        assert_eq!(unsafe { vcp_open(std::ptr::null(), 16, false) }, 0);

        // Oversized path (> 4096 bytes) -> 0.
        let long_path = vec![b'a'; SDK_MAX_PATH_BYTES + 1];
        // SAFETY: `long_path` is readable for its length.
        assert_eq!(unsafe { vcp_open(long_path.as_ptr(), long_path.len(), false) }, 0);

        #[cfg(not(feature = "live"))]
        {
            // Live mode in non-live build must fail closed (return 0).
            // SAFETY: No pointer dereferenced when len == 0.
            assert_eq!(unsafe { vcp_open(std::ptr::null(), 0, true) }, 0);
        }

        // Invalid handle 0 or unknown handle 999999 -> -1 / false.
        // SAFETY: Invalid handles are safely rejected before lookup.
        assert_eq!(unsafe { vcp_status(0, std::ptr::null_mut(), 0) }, i64::from(VCP_ERR_INVALID_ARGS));
        // SAFETY: Invalid handles are safely rejected before lookup.
        assert_eq!(unsafe { vcp_status(999_999, std::ptr::null_mut(), 0) }, i64::from(VCP_ERR_INVALID_ARGS));
        // SAFETY: Invalid handles are safely rejected.
        assert!(!unsafe { vcp_close(0) });
        // SAFETY: Invalid handles are safely rejected.
        assert!(!unsafe { vcp_close(999_999) });

        // Open valid handle and test invalid UTF-8 / JSON / null-with-nonzero-len.
        // SAFETY: Ephemeral session open.
        let handle = unsafe { vcp_open(std::ptr::null(), 0, false) };
        assert!(handle > 0);
        // SAFETY: `vcp_status` rejects null buffer with non-zero len.
        assert_eq!(unsafe { vcp_status(handle, std::ptr::null_mut(), 64) }, i64::from(VCP_ERR_INVALID_ARGS));
        // SAFETY: `bad_utf8` is readable for 3 bytes.
        assert_eq!(
            unsafe { vcp_activate(handle, bad_utf8.as_ptr(), bad_utf8.len()) },
            VCP_ERR_INVALID_ARGS
        );
        let unknown = b"org.vehicoule.unknown";
        // SAFETY: `unknown` is readable for its length.
        assert_eq!(
            unsafe { vcp_activate(handle, unknown.as_ptr(), unknown.len()) },
            VCP_ERR_UNSUPPORTED
        );
        let bad_json = b"{not valid json";
        // SAFETY: Valid slice pointers.
        assert_eq!(
            unsafe {
                vcp_search(
                    handle,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    bad_json.as_ptr(),
                    bad_json.len(),
                    std::ptr::null_mut(),
                    0,
                )
            },
            i64::from(VCP_ERR_INVALID_ARGS)
        );
        // SAFETY: Valid close call.
        assert!(unsafe { vcp_close(handle) });
    }
}
