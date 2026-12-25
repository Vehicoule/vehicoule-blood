//! Production Provider Host C ABI (`vcp_*`) for unified Dart/Flutter SDK consumers.
//!
//! All entry points are panic-safe (`catch_unwind`), thread-safe via a global
//! handle table (`Mutex<BTreeMap<u64, Arc<SdkSession>>>`), and follow a strict
//! caller-owned-buffer contract with no cross-ABI heap allocation.

use super::*;
use std::collections::VecDeque;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;
use vehicoule_contract::{
    CatalogAlbumInput, CatalogAlbumOutput, CatalogArtistInput, CatalogArtistOutput,
    CatalogHomeInput, CatalogHomeOutput, CatalogItemRef, CatalogPlaylistInput,
    CatalogPlaylistOutput, CatalogShelf, CatalogTrack, LyricsSearchInput, LyricsSearchOutput,
    TrackCandidate,
};
use vehicoule_plugins_host::host_error_to_contract;

/// Successful status code for integer-returning `vcp_*` functions.
pub const VCP_OK: i32 = 0;
/// Invalid arguments, null pointer with non-zero length, invalid UTF-8/JSON, or unknown handle.
pub const VCP_ERR_INVALID_ARGS: i32 = -1;
/// Output exceeds maximum ABI payload size (`SDK_MAX_OUTPUT_BYTES` or `SDK_MAX_ARTWORK_BYTES`).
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
const SDK_MAX_PROVIDER_ID_BYTES: usize = 512;
const SDK_MAX_ARTWORK_TOKEN_BYTES: usize = 128;
const SDK_MAX_INPUT_BYTES: usize = 65_536;
const SDK_MAX_OUTPUT_BYTES: usize = MAX_OUTPUT_BYTES as usize;
const SDK_MAX_ARTWORK_BYTES: usize = 4 * 1024 * 1024;
const SDK_MAX_ARTWORK_URLS: usize = 1024;
const SDK_MAX_ARTWORK_CACHE: usize = 128;
const SDK_DEFAULT_SEARCH_LIMIT: usize = 20;
const SDK_MAX_SEARCH_LIMIT: usize = 50;
#[cfg(any(feature = "live", test))]
const ARTWORK_HEADER_LEN: usize = 4;
#[cfg(any(feature = "live", test))]
const ARTWORK_FALLBACK_HEADER: [u8; ARTWORK_HEADER_LEN] = [120, 120, 120, 1];

struct BoundedLru<V> {
    entries: BTreeMap<String, V>,
    order: VecDeque<String>,
    capacity: usize,
}

impl<V: Clone> BoundedLru<V> {
    fn new(capacity: usize) -> Self {
        Self {
            entries: BTreeMap::new(),
            order: VecDeque::new(),
            capacity: capacity.max(1),
        }
    }

    fn touch(&mut self, key: &str) {
        if let Some(pos) = self.order.iter().position(|k| k == key) {
            self.order.remove(pos);
        }
        self.order.push_back(key.to_string());
    }

    fn get(&mut self, key: &str) -> Option<V> {
        let value = self.entries.get(key).cloned()?;
        self.touch(key);
        Some(value)
    }

    fn insert(&mut self, key: String, value: V) {
        if self.entries.contains_key(&key) {
            self.entries.insert(key.clone(), value);
            self.touch(&key);
            return;
        }
        while self.entries.len() >= self.capacity {
            if let Some(oldest) = self.order.pop_front() {
                self.entries.remove(&oldest);
            } else {
                break;
            }
        }
        self.order.push_back(key.clone());
        self.entries.insert(key, value);
    }

    #[cfg(test)]
    fn len(&self) -> usize {
        self.entries.len()
    }
}

struct SdkSession {
    runtime: PluginRuntime,
    cooldown: PluginCooldown,
    trust_dir: Option<PathBuf>,
    live_mode: bool,
    verified: Mutex<Option<VerifiedIndex>>,
    artwork_urls: Mutex<BoundedLru<(String, String)>>,
    artwork_cache: Mutex<BoundedLru<Vec<u8>>>,
    last_error: Mutex<Option<SdkErrorDetail>>,
    #[cfg(feature = "live")]
    tokio_rt: Option<tokio::runtime::Runtime>,
}

/// Deterministic 128-bit FNV-1a hash formatted as 32 lowercase hex chars.
fn deterministic_artwork_hex(plugin_id: &str, url: &str) -> String {
    const FNV_OFFSET_BASIS_128: u128 = 0x6c62_272e_07bb_0142_62b8_2175_6295_c58d;
    const FNV_PRIME_128: u128 = 0x0000_0000_0100_0000_0000_0000_0000_013b;
    let mut hash = FNV_OFFSET_BASIS_128;
    for &b in plugin_id.as_bytes() {
        hash ^= u128::from(b);
        hash = hash.wrapping_mul(FNV_PRIME_128);
    }
    hash ^= 0u128;
    hash = hash.wrapping_mul(FNV_PRIME_128);
    for &b in url.as_bytes() {
        hash ^= u128::from(b);
        hash = hash.wrapping_mul(FNV_PRIME_128);
    }
    format!("{hash:032x}")
}

fn normalize_artwork_key(token: &str) -> Option<String> {
    let stripped = token.strip_prefix("media:").unwrap_or(token);
    let hex = stripped.strip_prefix("remote:")?;
    if hex.len() != 32 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    Some(format!("remote:{}", hex.to_ascii_lowercase()))
}

impl SdkSession {
    /// Validates an HTTPS artwork URL, stores `(plugin_id, url)` under an opaque
    /// `remote:<32-hex>` key in the session LRU registry, and returns `"media:remote:<32-hex>"`.
    fn register_artwork(&self, plugin_id: &str, url: Option<&str>) -> Option<String> {
        let raw = url?.trim();
        if raw.is_empty() || !is_valid_https_url(raw, false, None) {
            return None;
        }
        let hex = deterministic_artwork_hex(plugin_id, raw);
        let key = format!("remote:{hex}");
        let mut urls = self
            .artwork_urls
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        urls.insert(key, (plugin_id.to_string(), raw.to_string()));
        Some(format!("media:remote:{hex}"))
    }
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

/// Writes `bytes` into the caller-owned buffer following the size-probing contract with a
/// caller-specified maximum payload size (`max_bytes`):
/// - Returns required byte length (`>= 0`).
/// - If `out_ptr` is non-null and `out_len >= bytes.len()`, copies `bytes` into `out_ptr`.
/// - If undersized or `out_ptr` is null (with `out_len == 0`), leaves buffer untouched and
///   still returns required byte length.
///
/// # Safety
/// If `out_len > 0`, `out_ptr` must be valid for writes of `out_len` bytes.
unsafe fn write_out_buffer_with_limit(
    bytes: &[u8],
    out_ptr: *mut u8,
    out_len: usize,
    max_bytes: usize,
) -> i64 {
    if out_ptr.is_null() && out_len > 0 {
        return i64::from(VCP_ERR_INVALID_ARGS);
    }
    if bytes.len() > max_bytes {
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

/// Writes `bytes` into the caller-owned buffer using the standard JSON ABI limit (`SDK_MAX_OUTPUT_BYTES`).
///
/// # Safety
/// If `out_len > 0`, `out_ptr` must be valid for writes of `out_len` bytes.
unsafe fn write_out_buffer(bytes: &[u8], out_ptr: *mut u8, out_len: usize) -> i64 {
    // SAFETY: Caller upholds the `out_ptr`/`out_len` contract.
    unsafe { write_out_buffer_with_limit(bytes, out_ptr, out_len, SDK_MAX_OUTPUT_BYTES) }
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
                .worker_threads(2)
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
        artwork_urls: Mutex::new(BoundedLru::new(SDK_MAX_ARTWORK_URLS)),
        artwork_cache: Mutex::new(BoundedLru::new(SDK_MAX_ARTWORK_CACHE)),
        last_error: Mutex::new(None),
        #[cfg(feature = "live")]
        tokio_rt,
    })
}

fn map_host_error(err: &HostError) -> i32 {
    match err {
        HostError::NotInstalled(_) => VCP_ERR_NOT_ACTIVE,
        HostError::Revoked => VCP_ERR_REVOKED,
        HostError::Domain(e) if e.code == ErrorCode::RateLimited => VCP_ERR_RATE_LIMITED,
        HostError::Domain(e) if e.code == ErrorCode::UnsupportedFormat => VCP_ERR_UNSUPPORTED,
        HostError::Offline(_) => VCP_ERR_OFFLINE,
        HostError::Timeout | HostError::UpstreamTimeout(_) => VCP_ERR_TIMEOUT,
        HostError::PolicyDenied(_) => VCP_ERR_POLICY_DENIED,
        HostError::BadSignature(_) | HostError::Trust { .. } => VCP_ERR_TAMPERED,
        _ => VCP_ERR_HOST,
    }
}

/// snake_case wire text for a contract [`ErrorCode`] (CONTRACT.md §4).
fn error_code_str(code: ErrorCode) -> &'static str {
    match code {
        ErrorCode::NoMatch => "no_match",
        ErrorCode::Unavailable => "unavailable",
        ErrorCode::Offline => "offline",
        ErrorCode::RateLimited => "rate_limited",
        ErrorCode::Transient => "transient",
        ErrorCode::UnsupportedFormat => "unsupported_format",
        ErrorCode::PluginFailure => "plugin_failure",
    }
}

/// Structured detail for the most recent failed plugin invocation on a session,
/// preserved across the C ABI via `vcp_last_error`. Optional fields are omitted
/// from the JSON payload when the host has no typed value for them.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct SdkErrorDetail {
    /// `VCP_ERR_*` code returned by the failed call.
    code: i32,
    /// Contract error code (e.g. `"rate_limited"`, `"no_match"`) when the failure
    /// carried a typed domain or host error.
    #[serde(skip_serializing_if = "Option::is_none")]
    error_code: Option<String>,
    /// Vetted upstream provider code (e.g. `"HTTP_429"`, `"TrackNotFound"`).
    #[serde(skip_serializing_if = "Option::is_none")]
    provider_code: Option<String>,
    /// Upstream `Retry-After` hint in milliseconds when present.
    #[serde(skip_serializing_if = "Option::is_none")]
    retry_after_ms: Option<u64>,
}

impl SdkErrorDetail {
    /// Minimal detail carrying only the mapped `VCP_ERR_*` code; gate rejections
    /// (not-active, cooling-down) never reach a typed domain error.
    fn for_code(code: i32) -> Self {
        Self {
            code,
            error_code: None,
            provider_code: None,
            retry_after_ms: None,
        }
    }
}

/// Builds the preserved error detail for a failed invocation from the canonical
/// CONTRACT.md §2 mapping, keeping typed `providerCode` / `retryAfterMs` intact.
fn error_detail_for(err: &HostError, code: i32) -> SdkErrorDetail {
    let contract = host_error_to_contract(err);
    SdkErrorDetail {
        code,
        error_code: Some(error_code_str(contract.code).to_string()),
        provider_code: contract.provider_code,
        retry_after_ms: contract.retry_after_ms,
    }
}

fn record_last_error(session: &SdkSession, detail: SdkErrorDetail) {
    let mut guard = session
        .last_error
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    *guard = Some(detail);
}

fn clear_last_error(session: &SdkSession) {
    let mut guard = session
        .last_error
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    *guard = None;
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
        record_last_error(session, SdkErrorDetail::for_code(VCP_ERR_NOT_ACTIVE));
        return Err(VCP_ERR_NOT_ACTIVE);
    }
    if session.cooldown.check(plugin_id).is_err() {
        record_last_error(session, SdkErrorDetail::for_code(VCP_ERR_COOLING_DOWN));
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
        Ok(output) => {
            clear_last_error(session);
            Ok(output)
        }
        Err(err) => {
            session.cooldown.observe_host_error(plugin_id, &err);
            let code = map_host_error(&err);
            record_last_error(session, error_detail_for(&err, code));
            Err(code)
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
    #[serde(skip_serializing_if = "Option::is_none")]
    artwork_asset: Option<String>,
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

#[derive(Debug, Serialize, Deserialize)]
struct SdkPlaybackUrlOutput {
    url: String,
    mime: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    bitrate_kbps: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    expires_at: Option<u64>,
    headers: BTreeMap<String, String>,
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

#[derive(Debug, Deserialize)]
struct SdkLyricsSearchInput {
    #[serde(alias = "lyricQuery")]
    lyric_query: String,
    #[serde(default)]
    limit: Option<usize>,
}

/// Sanitized lyrics-search candidate: raw `artworkUrl` is replaced with an opaque
/// `artwork_asset` token so zero raw URLs cross the ABI.
#[derive(Debug, Serialize, Deserialize)]
struct SdkLyricsSearchCandidate {
    provider_id: String,
    plugin_id: String,
    title: String,
    artists: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    album: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    duration_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    isrc: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    explicit: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    artwork_asset: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
struct SdkLyricsSearchOutput {
    query: String,
    plugin_id: String,
    candidates: Vec<SdkLyricsSearchCandidate>,
}

#[derive(Debug, Default, Deserialize)]
struct SdkCatalogHomeInput {
    #[serde(default)]
    universe: Option<String>,
    #[serde(default)]
    locale: Option<String>,
    #[serde(default)]
    continuation: Option<String>,
}

#[derive(Debug, Deserialize)]
struct SdkCatalogAlbumInput {
    #[serde(alias = "providerId", alias = "id")]
    provider_id: String,
    #[serde(default)]
    locale: Option<String>,
}

#[derive(Debug, Deserialize)]
struct SdkCatalogArtistInput {
    #[serde(alias = "providerId", alias = "id")]
    provider_id: String,
    #[serde(default)]
    locale: Option<String>,
}

#[derive(Debug, Deserialize)]
struct SdkCatalogPlaylistInput {
    #[serde(alias = "providerId", alias = "id")]
    provider_id: String,
    #[serde(default)]
    locale: Option<String>,
    #[serde(default)]
    continuation: Option<String>,
}

// --- Wire 1.2 Explore endpoints (EXPLORE-1.2.md) ---
//
// The pinned `vehicoule-contract` crate declares `CONTRACT_MINOR = 1` and has no
// Explore types, so the wire 1.2 structs are mirrored locally here. They are
// plain JSON pass-through shapes: the host runtime negotiates the contract
// version with the plugin guest (`1.<min(host_minor, plugin_minor)>`,
// runtime.rs `build_verified_slot`), and this FFI layer only forwards the
// operation name plus JSON. Against wire 1.0/1.1 plugins the guest rejects
// these methods with `unsupported_format` (mapped to `VCP_ERR_UNSUPPORTED`
// with the typed detail preserved via `vcp_last_error`); once the contract
// crate bumps `CONTRACT_MINOR` to 2, negotiation reaches `"1.2"` with no
// change required here.

/// Wire input for `catalogExplore` / `catalogMoodsGenres` (EXPLORE-1.2.md §3.1, §4.1).
#[derive(Debug, Default, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CatalogExploreWireInput {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    hl: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    gl: Option<String>,
}

/// Wire input for `catalogCategory` (EXPLORE-1.2.md §5.1). `params` is required.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CatalogCategoryWireInput {
    params: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    hl: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    gl: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    continuation: Option<String>,
}

/// Wire `CatalogNavButton` (EXPLORE-1.2.md §3.2).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CatalogNavButtonWire {
    label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    color_argb: Option<u64>,
    #[serde(alias = "browse_id")]
    browse_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    params: Option<String>,
}

/// Wire `CatalogItemRef` as emitted by the explore endpoints (EXPLORE-1.2.md
/// §3.2): `id` (aliased to the wire 1.1 `providerId` spelling), `kind`,
/// `title`, and null-omitted optionals. Item-level `browseId`/`params` are not
/// part of the SDK shelf-item shape (`SdkCatalogItemRef` stays aligned with
/// `vcp_catalog_home`) and are ignored on decode.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CatalogItemRefWire {
    #[serde(alias = "providerId", alias = "provider_id")]
    id: String,
    kind: String,
    title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    subtitle: Option<String>,
    #[serde(default, alias = "artwork_url", skip_serializing_if = "Option::is_none")]
    artwork_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    explicit: Option<bool>,
}

/// Wire `CatalogShelf` with the wire 1.2 `buttons` field (EXPLORE-1.2.md §3.2).
/// `shelfId` is aliased to the wire 1.1 `id` spelling.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CatalogShelfWire {
    #[serde(default, alias = "id", skip_serializing_if = "Option::is_none")]
    shelf_id: Option<String>,
    title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    subtitle: Option<String>,
    #[serde(default)]
    items: Vec<CatalogItemRefWire>,
    #[serde(default)]
    buttons: Vec<CatalogNavButtonWire>,
}

/// Plugin wire output for `catalogExplore` and `catalogMoodsGenres`: both return
/// `{shelves: CatalogShelf[]}` (EXPLORE-1.2.md §3.2, §4.2).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CatalogShelvesWireOutput {
    #[serde(default)]
    shelves: Vec<CatalogShelfWire>,
}

/// Plugin wire output for `catalogCategory` (EXPLORE-1.2.md §5.2).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CatalogCategoryWireOutput {
    title: String,
    #[serde(default)]
    shelves: Vec<CatalogShelfWire>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    continuation: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
struct SdkCatalogItemRef {
    provider_id: String,
    plugin_id: String,
    kind: String,
    title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    subtitle: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    artwork_asset: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    explicit: Option<bool>,
}

/// Sanitized catalog navigation button (wire 1.2 `CatalogNavButton`): no URLs,
/// only the label, optional ARGB color, target browse ID, and browse params.
#[derive(Debug, Serialize, Deserialize)]
struct SdkCatalogNavButton {
    label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    color_argb: Option<u64>,
    browse_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    params: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
struct SdkCatalogShelf {
    #[serde(skip_serializing_if = "Option::is_none")]
    id: Option<String>,
    title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    subtitle: Option<String>,
    items: Vec<SdkCatalogItemRef>,
    /// Wire 1.2 navigation buttons; empty (and omitted from the JSON) on wire
    /// 1.0/1.1 shelves such as `catalogHome`, keeping those payloads unchanged.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    buttons: Vec<SdkCatalogNavButton>,
}

#[derive(Debug, Serialize, Deserialize)]
struct SdkCatalogTrack {
    provider_id: String,
    plugin_id: String,
    title: String,
    artists: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    album: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    album_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    track_number: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    disc_number: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    duration_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    isrc: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    explicit: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    artwork_asset: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
struct SdkCatalogHomeOutput {
    plugin_id: String,
    shelves: Vec<SdkCatalogShelf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    continuation: Option<String>,
}

/// Sanitized output shared by `vcp_catalog_explore` and
/// `vcp_catalog_moods_genres` (both return `{shelves}` per EXPLORE-1.2.md
/// §3.2/§4.2).
#[derive(Debug, Serialize, Deserialize)]
struct SdkCatalogShelvesOutput {
    plugin_id: String,
    shelves: Vec<SdkCatalogShelf>,
}

/// Sanitized output of `vcp_catalog_category` (EXPLORE-1.2.md §5.2).
#[derive(Debug, Serialize, Deserialize)]
struct SdkCatalogCategoryOutput {
    plugin_id: String,
    title: String,
    shelves: Vec<SdkCatalogShelf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    continuation: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
struct SdkCatalogAlbumOutput {
    provider_id: String,
    plugin_id: String,
    title: String,
    artists: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    artist_ids: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    year: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    artwork_asset: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    description: Option<String>,
    tracks: Vec<SdkCatalogTrack>,
}

#[derive(Debug, Serialize, Deserialize)]
struct SdkCatalogArtistOutput {
    provider_id: String,
    plugin_id: String,
    name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    artwork_asset: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    description: Option<String>,
    top_tracks: Vec<SdkCatalogTrack>,
    shelves: Vec<SdkCatalogShelf>,
}

#[derive(Debug, Serialize, Deserialize)]
struct SdkCatalogPlaylistOutput {
    provider_id: String,
    plugin_id: String,
    title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    author: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    artwork_asset: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    description: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    track_count: Option<u32>,
    tracks: Vec<SdkCatalogTrack>,
    #[serde(skip_serializing_if = "Option::is_none")]
    continuation: Option<String>,
}

fn sanitize_catalog_item(
    session: &SdkSession,
    plugin_id: &str,
    item: CatalogItemRef,
) -> SdkCatalogItemRef {
    let artwork_asset = session.register_artwork(plugin_id, item.artwork_url.as_deref());
    SdkCatalogItemRef {
        provider_id: item.provider_id,
        plugin_id: plugin_id.to_string(),
        kind: item.kind,
        title: item.title,
        subtitle: item.subtitle,
        artwork_asset,
        explicit: item.explicit,
    }
}

fn sanitize_catalog_shelf(
    session: &SdkSession,
    plugin_id: &str,
    shelf: CatalogShelf,
) -> SdkCatalogShelf {
    SdkCatalogShelf {
        id: shelf.id,
        title: shelf.title,
        subtitle: shelf.subtitle,
        items: shelf
            .items
            .into_iter()
            .map(|item| sanitize_catalog_item(session, plugin_id, item))
            .collect(),
        // Wire 1.0/1.1 contract shelves carry no buttons.
        buttons: Vec::new(),
    }
}

fn sanitize_catalog_nav_button(button: CatalogNavButtonWire) -> SdkCatalogNavButton {
    SdkCatalogNavButton {
        label: button.label,
        color_argb: button.color_argb,
        browse_id: button.browse_id,
        params: button.params,
    }
}

/// Sanitizes a wire 1.2 explore shelf item: `artworkUrl` is registered through
/// the session artwork registry and replaced with an opaque
/// `media:remote:<hex>` token exactly like `vcp_catalog_home` items.
fn sanitize_explore_item(
    session: &SdkSession,
    plugin_id: &str,
    item: CatalogItemRefWire,
) -> SdkCatalogItemRef {
    let artwork_asset = session.register_artwork(plugin_id, item.artwork_url.as_deref());
    SdkCatalogItemRef {
        provider_id: item.id,
        plugin_id: plugin_id.to_string(),
        kind: item.kind,
        title: item.title,
        subtitle: item.subtitle,
        artwork_asset,
        explicit: item.explicit,
    }
}

fn sanitize_explore_shelf(
    session: &SdkSession,
    plugin_id: &str,
    shelf: CatalogShelfWire,
) -> SdkCatalogShelf {
    SdkCatalogShelf {
        id: shelf.shelf_id,
        title: shelf.title,
        subtitle: shelf.subtitle,
        items: shelf
            .items
            .into_iter()
            .map(|item| sanitize_explore_item(session, plugin_id, item))
            .collect(),
        buttons: shelf
            .buttons
            .into_iter()
            .map(sanitize_catalog_nav_button)
            .collect(),
    }
}

fn sanitize_catalog_shelves(
    session: &SdkSession,
    plugin_id: &str,
    output: CatalogShelvesWireOutput,
) -> SdkCatalogShelvesOutput {
    SdkCatalogShelvesOutput {
        plugin_id: plugin_id.to_string(),
        shelves: output
            .shelves
            .into_iter()
            .map(|shelf| sanitize_explore_shelf(session, plugin_id, shelf))
            .collect(),
    }
}

fn sanitize_catalog_track(
    session: &SdkSession,
    plugin_id: &str,
    track: CatalogTrack,
) -> SdkCatalogTrack {
    let artwork_asset = session.register_artwork(plugin_id, track.artwork_url.as_deref());
    let explicit = track.edition_hints.as_ref().and_then(|h| h.explicit);
    SdkCatalogTrack {
        provider_id: track.provider_id,
        plugin_id: plugin_id.to_string(),
        title: track.title,
        artists: track.artists,
        album: track.album,
        album_id: track.album_id,
        track_number: track.track_number,
        disc_number: track.disc_number,
        duration_ms: track.duration_ms,
        isrc: track.isrc,
        explicit,
        artwork_asset,
    }
}

fn sanitize_catalog_home(
    session: &SdkSession,
    plugin_id: &str,
    output: CatalogHomeOutput,
) -> SdkCatalogHomeOutput {
    SdkCatalogHomeOutput {
        plugin_id: plugin_id.to_string(),
        shelves: output
            .shelves
            .into_iter()
            .map(|shelf| sanitize_catalog_shelf(session, plugin_id, shelf))
            .collect(),
        continuation: output.continuation,
    }
}

fn sanitize_catalog_album(
    session: &SdkSession,
    plugin_id: &str,
    output: CatalogAlbumOutput,
) -> SdkCatalogAlbumOutput {
    let artwork_asset = session.register_artwork(plugin_id, output.artwork_url.as_deref());
    SdkCatalogAlbumOutput {
        provider_id: output.provider_id,
        plugin_id: plugin_id.to_string(),
        title: output.title,
        artists: output.artists,
        artist_ids: output.artist_ids,
        year: output.year,
        artwork_asset,
        description: output.description,
        tracks: output
            .tracks
            .into_iter()
            .map(|track| sanitize_catalog_track(session, plugin_id, track))
            .collect(),
    }
}

fn sanitize_catalog_artist(
    session: &SdkSession,
    plugin_id: &str,
    output: CatalogArtistOutput,
) -> SdkCatalogArtistOutput {
    let artwork_asset = session.register_artwork(plugin_id, output.artwork_url.as_deref());
    SdkCatalogArtistOutput {
        provider_id: output.provider_id,
        plugin_id: plugin_id.to_string(),
        name: output.name,
        artwork_asset,
        description: output.description,
        top_tracks: output
            .top_tracks
            .into_iter()
            .map(|track| sanitize_catalog_track(session, plugin_id, track))
            .collect(),
        shelves: output
            .shelves
            .into_iter()
            .map(|shelf| sanitize_catalog_shelf(session, plugin_id, shelf))
            .collect(),
    }
}

fn sanitize_catalog_playlist(
    session: &SdkSession,
    plugin_id: &str,
    output: CatalogPlaylistOutput,
) -> SdkCatalogPlaylistOutput {
    let artwork_asset = session.register_artwork(plugin_id, output.artwork_url.as_deref());
    SdkCatalogPlaylistOutput {
        provider_id: output.provider_id,
        plugin_id: plugin_id.to_string(),
        title: output.title,
        author: output.author,
        artwork_asset,
        description: output.description,
        track_count: output.track_count,
        tracks: output
            .tracks
            .into_iter()
            .map(|track| sanitize_catalog_track(session, plugin_id, track))
            .collect(),
        continuation: output.continuation,
    }
}

fn normalize_search_kind(kind: Option<String>) -> Option<String> {
    kind.map(|k| match k.as_str() {
        "tracks" => "track".to_string(),
        "videos" => "video".to_string(),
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

    #[derive(Serialize)]
    struct WireSearchInput<'a> {
        query: &'a str,
        #[serde(skip_serializing_if = "Option::is_none")]
        universe: Option<&'a str>,
        #[serde(skip_serializing_if = "Option::is_none")]
        kind: Option<&'a str>,
        limit: usize,
        #[serde(skip_serializing_if = "Option::is_none")]
        locale: Option<&'a str>,
    }

    let universe = parsed.universe.or_else(|| Some("music".into()));
    let kind = normalize_search_kind(parsed.kind);
    let wire_input = WireSearchInput {
        query: &parsed.query,
        universe: universe.as_deref(),
        kind: kind.as_deref(),
        limit,
        locale: parsed.locale.as_deref(),
    };

    let output: SearchOutput = invoke_plugin(session, plugin_id, "search", &wire_input)?;

    let sanitized = SdkSearchOutput {
        query: output.query,
        plugin_id: plugin_id.to_string(),
        items: output
            .items
            .into_iter()
            .take(limit)
            .map(|item| {
                let artwork_asset =
                    session.register_artwork(plugin_id, item.artwork_url.as_deref());
                SdkSearchItem {
                    provider_id: item.provider_id,
                    plugin_id: plugin_id.to_string(),
                    kind: item.kind,
                    title: item.title,
                    artists: item.artists,
                    album: item.album,
                    duration_ms: item.duration_ms,
                    artwork_asset,
                }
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

fn is_valid_playback_url(raw: &str, live_mode: bool, expires_at: Option<u64>) -> bool {
    if !is_valid_https_url(raw, false, None) {
        return false;
    }
    #[cfg(feature = "live")]
    if live_mode {
        let Ok(parsed) = url::Url::parse(raw) else {
            return false;
        };
        if parsed.port_or_known_default() != Some(443) {
            return false;
        }
        if let Some(exp) = expires_at {
            let now_ms = time::OffsetDateTime::now_utc().unix_timestamp_nanos() / 1_000_000;
            if i128::from(exp) <= now_ms {
                return false;
            }
        }
    }
    #[cfg(not(feature = "live"))]
    let _ = (live_mode, expires_at);
    true
}

fn playback_mime_priority(mime: &str) -> u8 {
    let lower = mime.to_ascii_lowercase();
    if lower.starts_with("audio/mp4") {
        2
    } else if lower.starts_with("audio/webm") {
        1
    } else {
        0
    }
}

fn resolve_playback_url_impl(
    session: &SdkSession,
    plugin_id: &str,
    provider_id: &str,
) -> Result<Vec<u8>, i32> {
    let trimmed = provider_id.trim();
    if trimmed.is_empty() {
        return Err(VCP_ERR_INVALID_ARGS);
    }

    let contract_input = ResolveInput {
        provider_id: trimmed.to_string(),
        preferred_client: None,
    };

    let output: ResolveOutput = invoke_plugin(session, plugin_id, "resolve", &contract_input)?;
    if output.provider_id != contract_input.provider_id {
        return Err(VCP_ERR_HOST);
    }

    let best = output
        .streams
        .into_iter()
        .filter(|stream| {
            stream.mime.starts_with("audio/")
                && is_valid_playback_url(&stream.url, session.live_mode, stream.expires_at)
        })
        .max_by_key(|stream| (playback_mime_priority(&stream.mime), stream.bitrate.unwrap_or(0)))
        .ok_or(VCP_ERR_HOST)?;

    let payload = SdkPlaybackUrlOutput {
        url: best.url,
        mime: best.mime,
        bitrate_kbps: best.bitrate.map(|bps| bps / 1000),
        expires_at: best.expires_at,
        headers: BTreeMap::new(),
    };

    serde_json::to_vec(&payload).map_err(|_| VCP_ERR_HOST)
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

fn sanitize_lyrics_search_candidate(
    session: &SdkSession,
    plugin_id: &str,
    candidate: TrackCandidate,
) -> SdkLyricsSearchCandidate {
    let artwork_asset = session.register_artwork(plugin_id, candidate.artwork_url.as_deref());
    SdkLyricsSearchCandidate {
        provider_id: candidate.provider_id,
        plugin_id: plugin_id.to_string(),
        title: candidate.title,
        artists: candidate.artists,
        album: candidate.album,
        duration_ms: candidate.duration_ms,
        isrc: candidate.isrc,
        explicit: candidate.edition_hints.explicit,
        artwork_asset,
    }
}

fn lyrics_search_impl(
    session: &SdkSession,
    plugin_id: &str,
    input_json: &str,
) -> Result<Vec<u8>, i32> {
    let parsed: SdkLyricsSearchInput =
        serde_json::from_str(input_json).map_err(|_| VCP_ERR_INVALID_ARGS)?;
    let query = parsed.lyric_query.trim();
    if query.is_empty() {
        return Err(VCP_ERR_INVALID_ARGS);
    }
    let limit = parsed.limit.unwrap_or(SDK_DEFAULT_SEARCH_LIMIT);
    if limit == 0 || limit > SDK_MAX_SEARCH_LIMIT {
        return Err(VCP_ERR_INVALID_ARGS);
    }

    let contract_input = LyricsSearchInput {
        lyric_query: query.to_string(),
        limit,
    };

    let output: LyricsSearchOutput =
        invoke_plugin(session, plugin_id, "lyricsSearch", &contract_input)?;

    let sanitized = SdkLyricsSearchOutput {
        query: output.query,
        plugin_id: plugin_id.to_string(),
        candidates: output
            .candidates
            .into_iter()
            .take(limit)
            .map(|candidate| sanitize_lyrics_search_candidate(session, plugin_id, candidate))
            .collect(),
    };

    serde_json::to_vec(&sanitized).map_err(|_| VCP_ERR_HOST)
}

fn catalog_home_impl(
    session: &SdkSession,
    plugin_id: &str,
    input_json: &str,
) -> Result<Vec<u8>, i32> {
    let parsed: SdkCatalogHomeInput = if input_json.trim().is_empty() {
        SdkCatalogHomeInput::default()
    } else {
        serde_json::from_str(input_json).map_err(|_| VCP_ERR_INVALID_ARGS)?
    };
    let contract_input = CatalogHomeInput {
        universe: parsed.universe.or_else(|| Some("music".into())),
        locale: parsed.locale,
        continuation: parsed.continuation,
    };
    let output: CatalogHomeOutput =
        invoke_plugin(session, plugin_id, "catalogHome", &contract_input)?;
    let sanitized = sanitize_catalog_home(session, plugin_id, output);
    serde_json::to_vec(&sanitized).map_err(|_| VCP_ERR_HOST)
}

fn catalog_album_impl(
    session: &SdkSession,
    plugin_id: &str,
    input_json: &str,
) -> Result<Vec<u8>, i32> {
    let parsed: SdkCatalogAlbumInput =
        serde_json::from_str(input_json).map_err(|_| VCP_ERR_INVALID_ARGS)?;
    if parsed.provider_id.trim().is_empty() {
        return Err(VCP_ERR_INVALID_ARGS);
    }
    let contract_input = CatalogAlbumInput {
        provider_id: parsed.provider_id,
        locale: parsed.locale,
    };
    let output: CatalogAlbumOutput =
        invoke_plugin(session, plugin_id, "catalogAlbum", &contract_input)?;
    let sanitized = sanitize_catalog_album(session, plugin_id, output);
    serde_json::to_vec(&sanitized).map_err(|_| VCP_ERR_HOST)
}

fn catalog_artist_impl(
    session: &SdkSession,
    plugin_id: &str,
    input_json: &str,
) -> Result<Vec<u8>, i32> {
    let parsed: SdkCatalogArtistInput =
        serde_json::from_str(input_json).map_err(|_| VCP_ERR_INVALID_ARGS)?;
    if parsed.provider_id.trim().is_empty() {
        return Err(VCP_ERR_INVALID_ARGS);
    }
    let contract_input = CatalogArtistInput {
        provider_id: parsed.provider_id,
        locale: parsed.locale,
    };
    let output: CatalogArtistOutput =
        invoke_plugin(session, plugin_id, "catalogArtist", &contract_input)?;
    let sanitized = sanitize_catalog_artist(session, plugin_id, output);
    serde_json::to_vec(&sanitized).map_err(|_| VCP_ERR_HOST)
}

fn catalog_playlist_impl(
    session: &SdkSession,
    plugin_id: &str,
    input_json: &str,
) -> Result<Vec<u8>, i32> {
    let parsed: SdkCatalogPlaylistInput =
        serde_json::from_str(input_json).map_err(|_| VCP_ERR_INVALID_ARGS)?;
    if parsed.provider_id.trim().is_empty() {
        return Err(VCP_ERR_INVALID_ARGS);
    }
    let contract_input = CatalogPlaylistInput {
        provider_id: parsed.provider_id,
        locale: parsed.locale,
        continuation: parsed.continuation,
    };
    let output: CatalogPlaylistOutput =
        invoke_plugin(session, plugin_id, "catalogPlaylist", &contract_input)?;
    let sanitized = sanitize_catalog_playlist(session, plugin_id, output);
    serde_json::to_vec(&sanitized).map_err(|_| VCP_ERR_HOST)
}

fn catalog_explore_impl(
    session: &SdkSession,
    plugin_id: &str,
    input_json: &str,
) -> Result<Vec<u8>, i32> {
    let parsed: CatalogExploreWireInput = if input_json.trim().is_empty() {
        CatalogExploreWireInput::default()
    } else {
        serde_json::from_str(input_json).map_err(|_| VCP_ERR_INVALID_ARGS)?
    };
    let output: CatalogShelvesWireOutput =
        invoke_plugin(session, plugin_id, "catalogExplore", &parsed)?;
    let sanitized = sanitize_catalog_shelves(session, plugin_id, output);
    serde_json::to_vec(&sanitized).map_err(|_| VCP_ERR_HOST)
}

fn catalog_moods_genres_impl(
    session: &SdkSession,
    plugin_id: &str,
    input_json: &str,
) -> Result<Vec<u8>, i32> {
    let parsed: CatalogExploreWireInput = if input_json.trim().is_empty() {
        CatalogExploreWireInput::default()
    } else {
        serde_json::from_str(input_json).map_err(|_| VCP_ERR_INVALID_ARGS)?
    };
    let output: CatalogShelvesWireOutput =
        invoke_plugin(session, plugin_id, "catalogMoodsGenres", &parsed)?;
    let sanitized = sanitize_catalog_shelves(session, plugin_id, output);
    serde_json::to_vec(&sanitized).map_err(|_| VCP_ERR_HOST)
}

fn catalog_category_impl(
    session: &SdkSession,
    plugin_id: &str,
    input_json: &str,
) -> Result<Vec<u8>, i32> {
    let parsed: CatalogCategoryWireInput =
        serde_json::from_str(input_json).map_err(|_| VCP_ERR_INVALID_ARGS)?;
    // `params` is the only identifier of the category page; reject missing or
    // empty values before any plugin invocation (EXPLORE-1.2.md §5.3).
    if parsed.params.trim().is_empty() {
        return Err(VCP_ERR_INVALID_ARGS);
    }
    let output: CatalogCategoryWireOutput =
        invoke_plugin(session, plugin_id, "catalogCategory", &parsed)?;
    let sanitized = SdkCatalogCategoryOutput {
        plugin_id: plugin_id.to_string(),
        title: output.title,
        shelves: output
            .shelves
            .into_iter()
            .map(|shelf| sanitize_explore_shelf(session, plugin_id, shelf))
            .collect(),
        continuation: output.continuation,
    };
    serde_json::to_vec(&sanitized).map_err(|_| VCP_ERR_HOST)
}

#[cfg(feature = "live")]
fn map_egress_error(err: &EgressError) -> i32 {
    match err {
        EgressError::Revoked => VCP_ERR_REVOKED,
        EgressError::PolicyDenied(_) => VCP_ERR_POLICY_DENIED,
        EgressError::Offline(_) => VCP_ERR_OFFLINE,
        EgressError::UpstreamTimeout(_) | EgressError::DeadlineExceeded => VCP_ERR_TIMEOUT,
        EgressError::ResponseTooLarge { .. } => VCP_ERR_BUFFER_TOO_SMALL,
        _ => VCP_ERR_HOST,
    }
}

#[cfg(any(feature = "live", test))]
fn pack_artwork_payload(image_bytes: &[u8]) -> Result<Vec<u8>, i32> {
    if image_bytes.is_empty()
        || image_bytes.len().saturating_add(ARTWORK_HEADER_LEN) > SDK_MAX_ARTWORK_BYTES
    {
        return Err(VCP_ERR_BUFFER_TOO_SMALL);
    }
    let mut packed = Vec::with_capacity(ARTWORK_HEADER_LEN + image_bytes.len());
    packed.extend_from_slice(&ARTWORK_FALLBACK_HEADER);
    packed.extend_from_slice(image_bytes);
    Ok(packed)
}

fn artwork_impl(session: &SdkSession, token: &str) -> Result<Vec<u8>, i32> {
    let key = normalize_artwork_key(token).ok_or(VCP_ERR_INVALID_ARGS)?;

    let (plugin_id, url) = {
        let mut urls = session
            .artwork_urls
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        urls.get(&key).ok_or(VCP_ERR_HOST)?
    };

    if !session.runtime.is_active(&plugin_id) {
        return Err(VCP_ERR_NOT_ACTIVE);
    }

    {
        let mut cache = session
            .artwork_cache
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if let Some(cached) = cache.get(&key) {
            return Ok(cached);
        }
    }

    if !session.live_mode {
        let _ = url;
        return Err(VCP_ERR_UNSUPPORTED);
    }

    #[cfg(feature = "live")]
    {
        let rt = session.tokio_rt.as_ref().ok_or(VCP_ERR_UNSUPPORTED)?;
        let (egress, grant) = session
            .runtime
            .egress_and_grant_for(&plugin_id)
            .ok_or(VCP_ERR_NOT_ACTIVE)?;
        let req = EgressRequest {
            method: vehicoule_egress::Method::GET,
            url,
            headers: BTreeMap::new(),
            body: Vec::new(),
            max_response_bytes: SDK_MAX_ARTWORK_BYTES - ARTWORK_HEADER_LEN,
            timeout: Duration::from_secs(10),
        };
        let cancel = vehicoule_egress::CallCancel::new();
        let resp = rt
            .block_on(egress.execute(req, &grant, &cancel))
            .map_err(|err| map_egress_error(&err))?;
        if !(200..=299).contains(&resp.status) || resp.body.is_empty() {
            return Err(VCP_ERR_HOST);
        }
        let packed = pack_artwork_payload(&resp.body)?;
        {
            let mut cache = session
                .artwork_cache
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            cache.insert(key, packed.clone());
        }
        Ok(packed)
    }
    #[cfg(not(feature = "live"))]
    {
        let _ = url;
        Err(VCP_ERR_UNSUPPORTED)
    }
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

/// Writes structured detail JSON (`SdkErrorDetail`) for the most recent failed plugin
/// invocation on `handle` into the caller-owned buffer, preserving typed `provider_code`
/// and `retry_after_ms` across the ABI. Optional fields are omitted when absent.
///
/// Follows the size-probing contract: returns required byte length (`>= 0`); returns `0`
/// (empty payload) when no plugin invocation has failed since the session opened or the
/// most recent one succeeded. Returns a negative error code on invalid handle.
///
/// # Safety
/// If `out_len > 0`, `out_ptr` must be non-null and writable for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_last_error(handle: u64, out_ptr: *mut u8, out_len: usize) -> i64 {
    if out_ptr.is_null() && out_len > 0 {
        return i64::from(VCP_ERR_INVALID_ARGS);
    }
    let res = std::panic::catch_unwind(|| {
        let Some(session) = lookup_session(handle) else {
            return i64::from(VCP_ERR_INVALID_ARGS);
        };
        let detail = {
            let guard = session
                .last_error
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            guard.clone()
        };
        match detail {
            Some(detail) => match serde_json::to_vec(&detail) {
                Ok(bytes) => {
                    // SAFETY: Caller guarantees `out_ptr` is writable for `out_len` bytes when
                    // `out_len > 0`, and we rejected `(null, >0)` above.
                    unsafe { write_out_buffer(&bytes, out_ptr, out_len) }
                }
                Err(_) => i64::from(VCP_ERR_HOST),
            },
            None => 0,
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

/// Shared panic-safe FFI dispatcher for plugin JSON operations (`catalog_*`, etc.).
///
/// # Safety
/// Caller upholds pointer/length validity for `plugin_id_ptr`, `input_json_ptr`, and `out_ptr`.
unsafe fn dispatch_plugin_json_ffi(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
    input_json_ptr: *const u8,
    input_json_len: usize,
    out_ptr: *mut u8,
    out_len: usize,
    allow_empty_input: bool,
    handler: fn(&SdkSession, &str, &str) -> Result<Vec<u8>, i32>,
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
        let input_json = if allow_empty_input && input_json_len == 0 {
            "{}"
        } else {
            // SAFETY: Caller guarantees `input_json_ptr` is readable for `input_json_len` bytes.
            let Some(json) =
                (unsafe { read_utf8_arg(input_json_ptr, input_json_len, SDK_MAX_INPUT_BYTES) })
            else {
                return i64::from(VCP_ERR_INVALID_ARGS);
            };
            json
        };
        match handler(&session, plugin_id, input_json) {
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

/// Invokes a provider plugin's `catalogHome` operation and writes sanitized JSON
/// (replacing all raw `artwork_url` values with opaque `artwork_asset` tokens) into `out_ptr`.
///
/// # Safety
/// `plugin_id_ptr` must be readable for `plugin_id_len` bytes, `input_json_ptr` must be readable
/// for `input_json_len` bytes (when non-zero), and if `out_len > 0`, `out_ptr` must be writable
/// for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_catalog_home(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
    input_json_ptr: *const u8,
    input_json_len: usize,
    out_ptr: *mut u8,
    out_len: usize,
) -> i64 {
    // SAFETY: Caller upholds all pointer/length contracts.
    unsafe {
        dispatch_plugin_json_ffi(
            handle,
            plugin_id_ptr,
            plugin_id_len,
            input_json_ptr,
            input_json_len,
            out_ptr,
            out_len,
            true,
            catalog_home_impl,
        )
    }
}

/// Invokes a provider plugin's `catalogAlbum` operation and writes sanitized JSON
/// (with opaque `artwork_asset` tokens and zero raw URLs) into `out_ptr`.
///
/// # Safety
/// `plugin_id_ptr` must be readable for `plugin_id_len` bytes, `input_json_ptr` must be readable
/// for `input_json_len` bytes, and if `out_len > 0`, `out_ptr` must be writable for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_catalog_album(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
    input_json_ptr: *const u8,
    input_json_len: usize,
    out_ptr: *mut u8,
    out_len: usize,
) -> i64 {
    // SAFETY: Caller upholds all pointer/length contracts.
    unsafe {
        dispatch_plugin_json_ffi(
            handle,
            plugin_id_ptr,
            plugin_id_len,
            input_json_ptr,
            input_json_len,
            out_ptr,
            out_len,
            false,
            catalog_album_impl,
        )
    }
}

/// Invokes a provider plugin's `catalogArtist` operation and writes sanitized JSON
/// (with opaque `artwork_asset` tokens and zero raw URLs) into `out_ptr`.
///
/// # Safety
/// `plugin_id_ptr` must be readable for `plugin_id_len` bytes, `input_json_ptr` must be readable
/// for `input_json_len` bytes, and if `out_len > 0`, `out_ptr` must be writable for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_catalog_artist(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
    input_json_ptr: *const u8,
    input_json_len: usize,
    out_ptr: *mut u8,
    out_len: usize,
) -> i64 {
    // SAFETY: Caller upholds all pointer/length contracts.
    unsafe {
        dispatch_plugin_json_ffi(
            handle,
            plugin_id_ptr,
            plugin_id_len,
            input_json_ptr,
            input_json_len,
            out_ptr,
            out_len,
            false,
            catalog_artist_impl,
        )
    }
}

/// Invokes a provider plugin's `catalogPlaylist` operation and writes sanitized JSON
/// (with opaque `artwork_asset` tokens and zero raw URLs) into `out_ptr`.
///
/// # Safety
/// `plugin_id_ptr` must be readable for `plugin_id_len` bytes, `input_json_ptr` must be readable
/// for `input_json_len` bytes, and if `out_len > 0`, `out_ptr` must be writable for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_catalog_playlist(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
    input_json_ptr: *const u8,
    input_json_len: usize,
    out_ptr: *mut u8,
    out_len: usize,
) -> i64 {
    // SAFETY: Caller upholds all pointer/length contracts.
    unsafe {
        dispatch_plugin_json_ffi(
            handle,
            plugin_id_ptr,
            plugin_id_len,
            input_json_ptr,
            input_json_len,
            out_ptr,
            out_len,
            false,
            catalog_playlist_impl,
        )
    }
}

/// Invokes a provider plugin's `catalogExplore` operation (wire 1.2+, EXPLORE-1.2.md
/// §3) and writes sanitized JSON (opaque `artwork_asset` tokens, preserved shelf
/// `buttons` with `color_argb`/`browse_id`/`params`) into `out_ptr`. Wire 1.0/1.1
/// plugins reject the method with `unsupported_format` (`VCP_ERR_UNSUPPORTED`,
/// typed detail preserved via `vcp_last_error`).
///
/// # Safety
/// `plugin_id_ptr` must be readable for `plugin_id_len` bytes, `input_json_ptr` must be
/// readable for `input_json_len` bytes (when non-zero), and if `out_len > 0`, `out_ptr`
/// must be writable for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_catalog_explore(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
    input_json_ptr: *const u8,
    input_json_len: usize,
    out_ptr: *mut u8,
    out_len: usize,
) -> i64 {
    // SAFETY: Caller upholds all pointer/length contracts.
    unsafe {
        dispatch_plugin_json_ffi(
            handle,
            plugin_id_ptr,
            plugin_id_len,
            input_json_ptr,
            input_json_len,
            out_ptr,
            out_len,
            true,
            catalog_explore_impl,
        )
    }
}

/// Invokes a provider plugin's `catalogMoodsGenres` operation (wire 1.2+,
/// EXPLORE-1.2.md §4) and writes sanitized JSON into `out_ptr`. Moods and genres
/// arrive as shelves whose `buttons` carry the per-category `browse_id`/`params`
/// consumed by `vcp_catalog_category`.
///
/// # Safety
/// `plugin_id_ptr` must be readable for `plugin_id_len` bytes, `input_json_ptr` must be
/// readable for `input_json_len` bytes (when non-zero), and if `out_len > 0`, `out_ptr`
/// must be writable for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_catalog_moods_genres(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
    input_json_ptr: *const u8,
    input_json_len: usize,
    out_ptr: *mut u8,
    out_len: usize,
) -> i64 {
    // SAFETY: Caller upholds all pointer/length contracts.
    unsafe {
        dispatch_plugin_json_ffi(
            handle,
            plugin_id_ptr,
            plugin_id_len,
            input_json_ptr,
            input_json_len,
            out_ptr,
            out_len,
            true,
            catalog_moods_genres_impl,
        )
    }
}

/// Invokes a provider plugin's `catalogCategory` operation (wire 1.2+,
/// EXPLORE-1.2.md §5) and writes sanitized JSON into `out_ptr`. The input JSON
/// must carry a non-empty `params` (the Innertube browse params from the
/// originating `CatalogNavButton`); missing or empty `params` is rejected with
/// `VCP_ERR_INVALID_ARGS` before any plugin invocation.
///
/// # Safety
/// `plugin_id_ptr` must be readable for `plugin_id_len` bytes, `input_json_ptr` must be
/// readable for `input_json_len` bytes, and if `out_len > 0`, `out_ptr` must be
/// writable for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_catalog_category(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
    input_json_ptr: *const u8,
    input_json_len: usize,
    out_ptr: *mut u8,
    out_len: usize,
) -> i64 {
    // SAFETY: Caller upholds all pointer/length contracts.
    unsafe {
        dispatch_plugin_json_ffi(
            handle,
            plugin_id_ptr,
            plugin_id_len,
            input_json_ptr,
            input_json_len,
            out_ptr,
            out_len,
            false,
            catalog_category_impl,
        )
    }
}

/// Invokes a provider plugin's `lyricsSearch` operation (candidate tracks matching a lyric
/// line) and writes sanitized JSON (raw `artworkUrl` values replaced with opaque
/// `artwork_asset` tokens) into `out_ptr`.
///
/// Returns required byte length (`>= 0`), or negative error code.
///
/// # Safety
/// `plugin_id_ptr` must be readable for `plugin_id_len` bytes, `input_json_ptr` must be readable
/// for `input_json_len` bytes, and if `out_len > 0`, `out_ptr` must be writable for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_lyrics_search(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
    input_json_ptr: *const u8,
    input_json_len: usize,
    out_ptr: *mut u8,
    out_len: usize,
) -> i64 {
    // SAFETY: Caller upholds all pointer/length contracts.
    unsafe {
        dispatch_plugin_json_ffi(
            handle,
            plugin_id_ptr,
            plugin_id_len,
            input_json_ptr,
            input_json_len,
            out_ptr,
            out_len,
            false,
            lyrics_search_impl,
        )
    }
}

/// Fetches HD artwork bytes for an opaque artwork token (`"media:remote:<32-hex>"` or
/// `"remote:<32-hex>"`) through the owning plugin's allowlisted `EgressClient` and revocable
/// grant. Writes a 4-byte header `[accent_r, accent_g, accent_b, is_fallback]` followed by raw
/// image bytes into `out_ptr` (up to 4 MiB).
///
/// # Safety
/// `token_ptr` must be readable for `token_len` bytes, and if `out_len > 0`, `out_ptr` must be
/// writable for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_artwork(
    handle: u64,
    token_ptr: *const u8,
    token_len: usize,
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
        // SAFETY: Caller guarantees `token_ptr` is readable for `token_len` bytes.
        let Some(token) =
            (unsafe { read_utf8_arg(token_ptr, token_len, SDK_MAX_ARTWORK_TOKEN_BYTES) })
        else {
            return i64::from(VCP_ERR_INVALID_ARGS);
        };
        match artwork_impl(&session, token) {
            Ok(bytes) => {
                // SAFETY: Caller guarantees `out_ptr` is writable for `out_len` bytes when
                // `out_len > 0`, and we rejected `(null, >0)` above.
                unsafe {
                    write_out_buffer_with_limit(&bytes, out_ptr, out_len, SDK_MAX_ARTWORK_BYTES)
                }
            }
            Err(code) => i64::from(code),
        }
    });
    res.unwrap_or_else(|_| i64::from(VCP_ERR_PANIC))
}

/// Native audio host-only playback stream resolver (for Kotlin/Swift audio bridges, NEVER bound
/// in Dart). Invokes `"resolve"` on `plugin_id`, selects the best valid HTTPS `audio/*` stream
/// (preferring `audio/mp4` / `audio/webm` with highest bitrate), and writes JSON
/// `{"url": ..., "mime": ..., "bitrate_kbps": ..., "expires_at": ..., "headers": {...}}`.
///
/// # Safety
/// `plugin_id_ptr` must be readable for `plugin_id_len` bytes, `provider_id_ptr` must be readable
/// for `provider_id_len` bytes, and if `out_len > 0`, `out_ptr` must be writable for `out_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vcp_resolve_playback_url(
    handle: u64,
    plugin_id_ptr: *const u8,
    plugin_id_len: usize,
    provider_id_ptr: *const u8,
    provider_id_len: usize,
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
        // SAFETY: Caller guarantees `provider_id_ptr` is readable for `provider_id_len` bytes.
        let Some(provider_id) =
            (unsafe { read_utf8_arg(provider_id_ptr, provider_id_len, SDK_MAX_PROVIDER_ID_BYTES) })
        else {
            return i64::from(VCP_ERR_INVALID_ARGS);
        };
        match resolve_playback_url_impl(&session, plugin_id, provider_id) {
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

    fn call_last_error(handle: u64) -> Option<SdkErrorDetail> {
        // SAFETY: `(null, 0)` is explicitly allowed by the size-probing contract.
        let required = unsafe { vcp_last_error(handle, std::ptr::null_mut(), 0) };
        assert!(required >= 0, "vcp_last_error failed with {required}");
        if required == 0 {
            return None;
        }
        let mut buf = vec![0u8; required as usize];
        // SAFETY: `buf` is writable for `buf.len()` bytes.
        let written = unsafe { vcp_last_error(handle, buf.as_mut_ptr(), buf.len()) };
        assert_eq!(written, required);
        Some(serde_json::from_slice(&buf).expect("valid error detail json"))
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
        assert!(
            !search_raw.contains("artwork_url") && !search_raw.contains("artworkUrl"),
            "raw artwork_url fields must never appear in search JSON"
        );
        let search_out: SdkSearchOutput = serde_json::from_str(search_raw).unwrap();
        assert_eq!(search_out.plugin_id, YTM_ID);
        assert_eq!(search_out.query, "Queen Bohemian Rhapsody");
        assert!(!search_out.items.is_empty());
        assert_eq!(search_out.items[0].provider_id, "BSTsnWoslP4");
        assert_eq!(search_out.items[0].plugin_id, YTM_ID);
        assert_eq!(search_out.items[0].kind, "track");
        let art_token = search_out.items[0]
            .artwork_asset
            .as_deref()
            .expect("recorded YTM search item should register opaque artwork_asset");
        assert!(art_token.starts_with("media:remote:"));
        assert_eq!(art_token.len(), "media:remote:".len() + 32);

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

    #[test]
    fn opaque_artwork_registration_lru_and_vcp_artwork_ffi() {
        // SAFETY: Ephemeral session open.
        let handle = unsafe { vcp_open(std::ptr::null(), 0, false) };
        assert!(handle > 0);
        // SAFETY: Valid plugin ID byte slice.
        assert_eq!(
            unsafe { vcp_activate(handle, YTM_ID.as_ptr(), YTM_ID.len()) },
            VCP_OK
        );

        let session = lookup_session(handle).expect("session exists");
        let https_url = "https://lh3.googleusercontent.com/test-cover=w544-h544";
        let token1 = session
            .register_artwork(YTM_ID, Some(https_url))
            .expect("https URL must register");
        let token2 = session
            .register_artwork(YTM_ID, Some(https_url))
            .expect("registration must be deterministic");
        assert_eq!(token1, token2);
        assert!(token1.starts_with("media:remote:"));
        assert_eq!(token1.len(), "media:remote:".len() + 32);

        // Rejects non-HTTPS, empty, or malformed URLs.
        assert!(session.register_artwork(YTM_ID, None).is_none());
        assert!(session.register_artwork(YTM_ID, Some("")).is_none());
        assert!(session
            .register_artwork(YTM_ID, Some("http://lh3.googleusercontent.com/a.jpg"))
            .is_none());
        assert!(session
            .register_artwork(YTM_ID, Some("https://user@lh3.googleusercontent.com/a.jpg"))
            .is_none());

        // Offline miss on registered token returns VCP_ERR_UNSUPPORTED (-5).
        let mut out = vec![0u8; 256];
        // SAFETY: All pointers are valid for their respective lengths.
        assert_eq!(
            unsafe { vcp_artwork(handle, token1.as_ptr(), token1.len(), out.as_mut_ptr(), out.len()) },
            i64::from(VCP_ERR_UNSUPPORTED)
        );

        // Malformed token returns VCP_ERR_INVALID_ARGS (-1); unknown token returns VCP_ERR_HOST (-3).
        let bad_token = b"https://lh3.googleusercontent.com/raw";
        // SAFETY: Valid pointers.
        assert_eq!(
            unsafe { vcp_artwork(handle, bad_token.as_ptr(), bad_token.len(), out.as_mut_ptr(), out.len()) },
            i64::from(VCP_ERR_INVALID_ARGS)
        );
        let missing_token = b"media:remote:00000000000000000000000000000000";
        // SAFETY: Valid pointers.
        assert_eq!(
            unsafe {
                vcp_artwork(
                    handle,
                    missing_token.as_ptr(),
                    missing_token.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
            i64::from(VCP_ERR_HOST)
        );

        // Seed artwork_cache to verify packed 4-byte header + raw image bytes + both token formats + probing.
        let fake_png = b"\x89PNG\r\n\x1a\nFAKE_ARTWORK_PAYLOAD";
        let packed = pack_artwork_payload(fake_png).expect("pack artwork");
        let bare_key = token1.strip_prefix("media:").unwrap();
        {
            let mut cache = session.artwork_cache.lock().unwrap();
            cache.insert(bare_key.to_string(), packed.clone());
        }

        // Size probe with null/0 returns packed length (4 + image_len).
        // SAFETY: `(null, 0)` is allowed for size probing.
        let needed = unsafe { vcp_artwork(handle, token1.as_ptr(), token1.len(), std::ptr::null_mut(), 0) };
        assert_eq!(needed, packed.len() as i64);

        // Fetch using both `"media:remote:<hex>"` and `"remote:<hex>"`.
        for candidate in [token1.as_str(), bare_key] {
            let mut buf = vec![0u8; packed.len()];
            // SAFETY: Valid pointers.
            let written = unsafe {
                vcp_artwork(
                    handle,
                    candidate.as_ptr(),
                    candidate.len(),
                    buf.as_mut_ptr(),
                    buf.len(),
                )
            };
            assert_eq!(written, packed.len() as i64);
            assert_eq!(&buf[..4], &ARTWORK_FALLBACK_HEADER);
            assert_eq!(&buf[4..], fake_png);
        }

        // LRU cap enforcement: inserting > 1024 URLs keeps registry bounded at 1024.
        for i in 0..(SDK_MAX_ARTWORK_URLS + 32) {
            let u = format!("https://lh3.googleusercontent.com/img-{i}.jpg");
            assert!(session.register_artwork(YTM_ID, Some(&u)).is_some());
        }
        assert_eq!(session.artwork_urls.lock().unwrap().len(), SDK_MAX_ARTWORK_URLS);

        // Re-register token1, deactivate YTM, and confirm vcp_artwork fails with VCP_ERR_NOT_ACTIVE (-7).
        let token_again = session.register_artwork(YTM_ID, Some(https_url)).unwrap();
        drop(session);
        // SAFETY: Valid plugin ID byte slice.
        assert_eq!(
            unsafe { vcp_deactivate(handle, YTM_ID.as_ptr(), YTM_ID.len()) },
            VCP_OK
        );
        // SAFETY: Valid pointers.
        assert_eq!(
            unsafe {
                vcp_artwork(
                    handle,
                    token_again.as_ptr(),
                    token_again.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
            i64::from(VCP_ERR_NOT_ACTIVE)
        );

        // SAFETY: Clean session teardown.
        assert!(unsafe { vcp_close(handle) });
    }

    #[test]
    fn resolve_playback_url_returns_valid_audio_stream_and_enforces_lifecycle() {
        // SAFETY: Ephemeral session open.
        let handle = unsafe { vcp_open(std::ptr::null(), 0, false) };
        assert!(handle > 0);
        let provider_id = b"BSTsnWoslP4";
        let mut out = vec![0u8; 65_536];

        // Before activation -> VCP_ERR_NOT_ACTIVE (-7).
        // SAFETY: Valid pointers.
        assert_eq!(
            unsafe {
                vcp_resolve_playback_url(
                    handle,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    provider_id.as_ptr(),
                    provider_id.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
            i64::from(VCP_ERR_NOT_ACTIVE)
        );

        // Activate YTM and resolve playback URL from recorded fixture.
        // SAFETY: Valid plugin ID byte slice.
        assert_eq!(
            unsafe { vcp_activate(handle, YTM_ID.as_ptr(), YTM_ID.len()) },
            VCP_OK
        );
        // SAFETY: Valid pointers.
        let written = unsafe {
            vcp_resolve_playback_url(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                provider_id.as_ptr(),
                provider_id.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert!(written > 0, "vcp_resolve_playback_url failed with {written}");
        let parsed: SdkPlaybackUrlOutput =
            serde_json::from_slice(&out[..written as usize]).expect("valid playback url json");
        assert!(parsed.url.starts_with("https://"), "playback url must be HTTPS");
        assert!(parsed.mime.starts_with("audio/"), "playback stream must be audio/*");
        assert!(parsed.bitrate_kbps.is_some_and(|b| b > 0));

        // Cooldown must gate vcp_resolve_playback_url with VCP_ERR_COOLING_DOWN (-11).
        let session = lookup_session(handle).expect("session present");
        session
            .cooldown
            .record_cooldown_at(YTM_ID, 30_000, Instant::now());
        drop(session);
        // SAFETY: Valid pointers.
        assert_eq!(
            unsafe {
                vcp_resolve_playback_url(
                    handle,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    provider_id.as_ptr(),
                    provider_id.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
            i64::from(VCP_ERR_COOLING_DOWN)
        );

        // SAFETY: Clean session teardown.
        assert!(unsafe { vcp_close(handle) });
    }

    #[test]
    fn catalog_sanitization_replaces_all_artwork_urls_with_opaque_tokens() {
        use vehicoule_contract::EditionHints;

        // SAFETY: Ephemeral session open.
        let handle = unsafe { vcp_open(std::ptr::null(), 0, false) };
        assert!(handle > 0);

        // Calling vcp_catalog_* before activate must fail with VCP_ERR_NOT_ACTIVE (-7).
        let empty_obj = b"{}";
        let album_req = br#"{"provider_id":"MPREb_test"}"#;
        let mut out = vec![0u8; 4096];
        // SAFETY: Valid pointers.
        assert_eq!(
            unsafe {
                vcp_catalog_home(
                    handle,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    empty_obj.as_ptr(),
                    empty_obj.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
            i64::from(VCP_ERR_NOT_ACTIVE)
        );
        // SAFETY: Valid pointers.
        assert_eq!(
            unsafe {
                vcp_catalog_album(
                    handle,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    album_req.as_ptr(),
                    album_req.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
            i64::from(VCP_ERR_NOT_ACTIVE)
        );
        // SAFETY: Valid pointers.
        assert_eq!(
            unsafe {
                vcp_catalog_artist(
                    handle,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    album_req.as_ptr(),
                    album_req.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
            i64::from(VCP_ERR_NOT_ACTIVE)
        );
        // SAFETY: Valid pointers.
        assert_eq!(
            unsafe {
                vcp_catalog_playlist(
                    handle,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    album_req.as_ptr(),
                    album_req.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
            i64::from(VCP_ERR_NOT_ACTIVE)
        );

        let session = lookup_session(handle).expect("session exists");
        let make_track = |id: &str, art: &str| CatalogTrack {
            provider_id: id.into(),
            title: format!("Track {id}"),
            artists: vec!["Queen".into()],
            album: Some("A Night At The Opera".into()),
            album_id: Some("MPREb_album".into()),
            track_number: Some(1),
            disc_number: Some(1),
            duration_ms: Some(354_000),
            isrc: None,
            artwork_url: Some(art.into()),
            edition_hints: Some(EditionHints {
                live: None,
                remix: None,
                remaster: None,
                acoustic: None,
                instrumental: None,
                radio_edit: None,
                explicit: Some(true),
                clean: None,
                music_video: None,
                labels: Vec::new(),
            }),
        };
        let make_shelf = |art: &str| CatalogShelf {
            id: Some("shelf-1".into()),
            title: "Quick Picks".into(),
            subtitle: Some("Listen again".into()),
            items: vec![
                CatalogItemRef {
                    provider_id: "BSTsnWoslP4".into(),
                    kind: "track".into(),
                    title: "Bohemian Rhapsody".into(),
                    subtitle: Some("Queen".into()),
                    artwork_url: Some(art.into()),
                    explicit: Some(false),
                },
                CatalogItemRef {
                    provider_id: "bad-art".into(),
                    kind: "album".into(),
                    title: "Bad Art Album".into(),
                    subtitle: None,
                    artwork_url: Some("http://insecure.example/cover.jpg".into()),
                    explicit: None,
                },
            ],
        };

        // Home sanitization
        let home_sanitized = sanitize_catalog_home(
            &session,
            YTM_ID,
            CatalogHomeOutput {
                shelves: vec![make_shelf("https://lh3.googleusercontent.com/home-item")],
                continuation: Some("cont-home".into()),
            },
        );
        let home_json = serde_json::to_string(&home_sanitized).unwrap();
        assert!(!home_json.contains("https://"));
        assert!(!home_json.contains("http://"));
        assert!(!home_json.contains("artwork_url"));
        assert!(home_sanitized.shelves[0].items[0]
            .artwork_asset
            .as_deref()
            .is_some_and(|t| t.starts_with("media:remote:")));
        assert!(home_sanitized.shelves[0].items[1].artwork_asset.is_none());

        // Album sanitization
        let album_sanitized = sanitize_catalog_album(
            &session,
            YTM_ID,
            CatalogAlbumOutput {
                provider_id: "MPREb_album".into(),
                title: "A Night At The Opera".into(),
                artists: vec!["Queen".into()],
                artist_ids: vec!["UCqueen".into()],
                year: Some(1975),
                artwork_url: Some("https://lh3.googleusercontent.com/album-art".into()),
                description: Some("Classic album".into()),
                tracks: vec![make_track(
                    "BSTsnWoslP4",
                    "https://lh3.googleusercontent.com/track-art",
                )],
            },
        );
        let album_json = serde_json::to_string(&album_sanitized).unwrap();
        assert!(!album_json.contains("https://"));
        assert!(!album_json.contains("artwork_url"));
        assert!(album_sanitized
            .artwork_asset
            .as_deref()
            .is_some_and(|t| t.starts_with("media:remote:")));
        assert_eq!(album_sanitized.tracks[0].explicit, Some(true));
        assert!(album_sanitized.tracks[0]
            .artwork_asset
            .as_deref()
            .is_some_and(|t| t.starts_with("media:remote:")));

        // Artist sanitization
        let artist_sanitized = sanitize_catalog_artist(
            &session,
            YTM_ID,
            CatalogArtistOutput {
                provider_id: "UCqueen".into(),
                name: "Queen".into(),
                artwork_url: Some("https://yt3.googleusercontent.com/artist-art".into()),
                description: Some("British rock band".into()),
                top_tracks: vec![make_track(
                    "BSTsnWoslP4",
                    "https://lh3.googleusercontent.com/top-track-art",
                )],
                shelves: vec![make_shelf("https://lh3.googleusercontent.com/artist-shelf")],
            },
        );
        let artist_json = serde_json::to_string(&artist_sanitized).unwrap();
        assert!(!artist_json.contains("https://"));
        assert!(!artist_json.contains("artwork_url"));
        assert!(artist_sanitized
            .artwork_asset
            .as_deref()
            .is_some_and(|t| t.starts_with("media:remote:")));

        // Playlist sanitization
        let playlist_sanitized = sanitize_catalog_playlist(
            &session,
            YTM_ID,
            CatalogPlaylistOutput {
                provider_id: "VLPL_test".into(),
                title: "Queen Essentials".into(),
                author: Some("YouTube Music".into()),
                artwork_url: Some("https://yt3.ggpht.com/playlist-art".into()),
                description: Some("Best of Queen".into()),
                track_count: Some(1),
                tracks: vec![make_track(
                    "BSTsnWoslP4",
                    "https://lh3.googleusercontent.com/pl-track-art",
                )],
                continuation: Some("cont-pl".into()),
            },
        );
        let playlist_json = serde_json::to_string(&playlist_sanitized).unwrap();
        assert!(!playlist_json.contains("https://"));
        assert!(!playlist_json.contains("artwork_url"));
        assert!(playlist_sanitized
            .artwork_asset
            .as_deref()
            .is_some_and(|t| t.starts_with("media:remote:")));

        drop(session);
        // SAFETY: Clean session teardown.
        assert!(unsafe { vcp_close(handle) });
    }

    #[test]
    fn lyrics_search_input_parsing_and_output_serialization() {
        // Snake_case input with explicit limit.
        let parsed: SdkLyricsSearchInput =
            serde_json::from_str(r#"{"lyric_query":"caught in a landslide","limit":5}"#).unwrap();
        assert_eq!(parsed.lyric_query, "caught in a landslide");
        assert_eq!(parsed.limit, Some(5));

        // CamelCase alias + omitted limit.
        let parsed: SdkLyricsSearchInput =
            serde_json::from_str(r#"{"lyricQuery":"dites moi d'ou il vient"}"#).unwrap();
        assert_eq!(parsed.lyric_query, "dites moi d'ou il vient");
        assert_eq!(parsed.limit, None);

        // Optional fields are omitted from the serialized output when absent.
        let output = SdkLyricsSearchOutput {
            query: "q".into(),
            plugin_id: YTM_ID.into(),
            candidates: vec![SdkLyricsSearchCandidate {
                provider_id: "abc".into(),
                plugin_id: YTM_ID.into(),
                title: "Bohemian Rhapsody".into(),
                artists: vec!["Queen".into()],
                album: None,
                duration_ms: None,
                isrc: None,
                explicit: None,
                artwork_asset: None,
            }],
        };
        let json = serde_json::to_string(&output).unwrap();
        assert!(!json.contains("album"));
        assert!(!json.contains("duration_ms"));
        assert!(!json.contains("isrc"));
        assert!(!json.contains("explicit"));
        assert!(!json.contains("artwork_asset"));
        let roundtrip: SdkLyricsSearchOutput = serde_json::from_str(&json).unwrap();
        assert_eq!(roundtrip.query, "q");
        assert_eq!(roundtrip.candidates.len(), 1);
        assert_eq!(roundtrip.candidates[0].provider_id, "abc");
        assert_eq!(roundtrip.candidates[0].artwork_asset, None);
    }

    #[test]
    fn lyrics_search_sanitization_strips_raw_artwork_urls() {
        use vehicoule_contract::EditionHints;

        // SAFETY: Ephemeral session open.
        let handle = unsafe { vcp_open(std::ptr::null(), 0, false) };
        assert!(handle > 0);
        let session = lookup_session(handle).expect("session exists");

        let candidate = |art: Option<&str>| TrackCandidate {
            provider_id: "BSTsnWoslP4".into(),
            title: "Bohemian Rhapsody".into(),
            artists: vec!["Queen".into()],
            album: Some("A Night At The Opera".into()),
            duration_ms: Some(354_000),
            isrc: None,
            artwork_url: art.map(|u| u.to_string()),
            edition_hints: EditionHints {
                live: None,
                remix: None,
                remaster: None,
                acoustic: None,
                instrumental: None,
                radio_edit: None,
                explicit: Some(false),
                clean: None,
                music_video: None,
                labels: Vec::new(),
            },
        };

        let sanitized = sanitize_lyrics_search_candidate(
            &session,
            YTM_ID,
            candidate(Some("https://lh3.googleusercontent.com/cover=w544")),
        );
        assert!(sanitized
            .artwork_asset
            .as_deref()
            .is_some_and(|t| t.starts_with("media:remote:")));
        assert_eq!(sanitized.explicit, Some(false));
        assert_eq!(sanitized.album.as_deref(), Some("A Night At The Opera"));

        // Insecure or absent artwork URLs never produce a token.
        let insecure = sanitize_lyrics_search_candidate(
            &session,
            YTM_ID,
            candidate(Some("http://insecure.example/cover.jpg")),
        );
        assert!(insecure.artwork_asset.is_none());
        let absent = sanitize_lyrics_search_candidate(&session, YTM_ID, candidate(None));
        assert!(absent.artwork_asset.is_none());

        let json = serde_json::to_string(&SdkLyricsSearchOutput {
            query: "caught in a landslide".into(),
            plugin_id: YTM_ID.into(),
            candidates: vec![sanitized, insecure, absent],
        })
        .unwrap();
        assert!(!json.contains("https://"));
        assert!(!json.contains("http://"));
        assert!(!json.contains("artwork_url") && !json.contains("artworkUrl"));

        drop(session);
        // SAFETY: Clean session teardown.
        assert!(unsafe { vcp_close(handle) });
    }

    #[test]
    fn vcp_lyrics_search_ffi_happy_path_validation_and_error_detail() {
        // SAFETY: Ephemeral session open.
        let handle = unsafe { vcp_open(std::ptr::null(), 0, false) };
        assert!(handle > 0);
        let mut out = vec![0u8; 65_536];
        let req = br#"{"lyric_query":"caught in a landslide no escape from reality","limit":5}"#;

        // Unknown handle is rejected for both new entry points.
        // SAFETY: Invalid handles are safely rejected before lookup.
        assert_eq!(
            unsafe {
                vcp_lyrics_search(
                    999_999,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    req.as_ptr(),
                    req.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
            i64::from(VCP_ERR_INVALID_ARGS)
        );
        // SAFETY: Invalid handles are safely rejected before lookup.
        assert_eq!(
            unsafe { vcp_last_error(999_999, std::ptr::null_mut(), 0) },
            i64::from(VCP_ERR_INVALID_ARGS)
        );

        // Before activation -> VCP_ERR_NOT_ACTIVE (-7) with a minimal recorded detail.
        // SAFETY: All pointers are valid for their respective slice lengths.
        let rc = unsafe {
            vcp_lyrics_search(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                req.as_ptr(),
                req.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert_eq!(rc, i64::from(VCP_ERR_NOT_ACTIVE));
        let detail = call_last_error(handle).expect("gate failure records a detail");
        assert_eq!(detail.code, VCP_ERR_NOT_ACTIVE);
        assert_eq!(detail.error_code, None);
        assert_eq!(detail.provider_code, None);
        assert_eq!(detail.retry_after_ms, None);

        // Activate both plugins.
        // SAFETY: Valid plugin ID byte slices.
        assert_eq!(
            unsafe { vcp_activate(handle, YTM_ID.as_ptr(), YTM_ID.len()) },
            VCP_OK
        );
        // SAFETY: Valid plugin ID byte slices.
        assert_eq!(
            unsafe { vcp_activate(handle, LRCLIB_ID.as_ptr(), LRCLIB_ID.len()) },
            VCP_OK
        );

        // Invalid JSON / empty query / out-of-range limit all fail with -1.
        for bad in [
            &br#"{not json"#[..],
            &br#"{"lyric_query":"   "}"#[..],
            &br#"{"lyric_query":"x","limit":0}"#[..],
            &br#"{"lyric_query":"x","limit":51}"#[..],
        ] {
            // SAFETY: All pointers are valid for their respective slice lengths.
            let rc = unsafe {
                vcp_lyrics_search(
                    handle,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    bad.as_ptr(),
                    bad.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            };
            assert_eq!(rc, i64::from(VCP_ERR_INVALID_ARGS), "input {bad:?}");
        }

        // Size-probing contract: null/0 returns the required length.
        // SAFETY: `(null, 0)` is explicitly allowed by the size-probing contract.
        let required = unsafe {
            vcp_lyrics_search(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                req.as_ptr(),
                req.len(),
                std::ptr::null_mut(),
                0,
            )
        };
        assert!(required > 0, "expected positive size, got {required}");

        // Undersized buffer must stay untouched.
        let mut sentinel = [0xAAu8; 8];
        // SAFETY: `sentinel` is writable for 8 bytes.
        let needed = unsafe {
            vcp_lyrics_search(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                req.as_ptr(),
                req.len(),
                sentinel.as_mut_ptr(),
                sentinel.len(),
            )
        };
        assert!(needed > sentinel.len() as i64);
        assert_eq!(sentinel, [0xAAu8; 8]);

        // Happy path via the recorded YTM fixture (lyric-line search exchange).
        // SAFETY: All pointers are valid for their respective slice lengths.
        let written = unsafe {
            vcp_lyrics_search(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                req.as_ptr(),
                req.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert!(written > 0, "vcp_lyrics_search failed with {written}");
        let raw = std::str::from_utf8(&out[..written as usize]).unwrap();
        assert!(!raw.contains("https://"), "raw URLs must be stripped");
        assert!(!raw.contains("artwork_url") && !raw.contains("artworkUrl"));
        let parsed: SdkLyricsSearchOutput = serde_json::from_str(raw).unwrap();
        assert_eq!(parsed.plugin_id, YTM_ID);
        assert_eq!(parsed.query, "caught in a landslide no escape from reality");
        assert!(!parsed.candidates.is_empty());
        assert!(parsed.candidates.len() <= 5);
        assert!(parsed.candidates.iter().all(|c| c.plugin_id == YTM_ID));
        assert!(parsed
            .candidates
            .iter()
            .any(|c| c.title.contains("Bohemian Rhapsody")));

        // A successful invocation clears any previously recorded error detail.
        assert!(call_last_error(handle).is_none());

        // LRCLIB does not implement `lyricsSearch`: the guest rejects the method with
        // `unsupported_format` before any network call -> VCP_ERR_UNSUPPORTED (-5), and the
        // typed contract error code is preserved across the ABI via vcp_last_error.
        // SAFETY: All pointers are valid for their respective slice lengths.
        let rc = unsafe {
            vcp_lyrics_search(
                handle,
                LRCLIB_ID.as_ptr(),
                LRCLIB_ID.len(),
                req.as_ptr(),
                req.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert_eq!(rc, i64::from(VCP_ERR_UNSUPPORTED));
        let detail = call_last_error(handle).expect("domain failure records a detail");
        assert_eq!(detail.code, VCP_ERR_UNSUPPORTED);
        assert_eq!(detail.error_code.as_deref(), Some("unsupported_format"));
        assert_eq!(detail.provider_code, None);
        assert_eq!(detail.retry_after_ms, None);

        // Cooldown gate failures also record a minimal detail.
        let session = lookup_session(handle).expect("session present");
        session
            .cooldown
            .record_cooldown_at(YTM_ID, 30_000, Instant::now());
        drop(session);
        // SAFETY: All pointers are valid for their respective slice lengths.
        let rc = unsafe {
            vcp_lyrics_search(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                req.as_ptr(),
                req.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert_eq!(rc, i64::from(VCP_ERR_COOLING_DOWN));
        let detail = call_last_error(handle).expect("cooldown gate records a detail");
        assert_eq!(detail.code, VCP_ERR_COOLING_DOWN);
        assert_eq!(detail.provider_code, None);
        assert_eq!(detail.retry_after_ms, None);

        // SAFETY: Clean session teardown.
        assert!(unsafe { vcp_close(handle) });
        // SAFETY: Closed handle is rejected.
        assert_eq!(
            unsafe { vcp_last_error(handle, std::ptr::null_mut(), 0) },
            i64::from(VCP_ERR_INVALID_ARGS)
        );
    }

    #[test]
    fn vcp_lyrics_no_match_preserves_provider_code_across_abi() {
        // SAFETY: Ephemeral session open.
        let handle = unsafe { vcp_open(std::ptr::null(), 0, false) };
        assert!(handle > 0);
        // SAFETY: Valid plugin ID byte slice.
        assert_eq!(
            unsafe { vcp_activate(handle, LRCLIB_ID.as_ptr(), LRCLIB_ID.len()) },
            VCP_OK
        );

        // Recorded fixture exchange: LRCLIB 404 TrackNotFound (no album, so the guest
        // does not retry with a relaxed URL and the no_match error propagates).
        let req = br#"{"title":"Time","artist":"Hans Zimmer","duration_ms":100000}"#;
        let mut out = vec![0u8; 65_536];
        // SAFETY: All pointers are valid for their respective slice lengths.
        let rc = unsafe {
            vcp_lyrics(
                handle,
                LRCLIB_ID.as_ptr(),
                LRCLIB_ID.len(),
                req.as_ptr(),
                req.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        // no_match has no dedicated VCP_ERR_* code; it maps to the generic host error.
        assert_eq!(rc, i64::from(VCP_ERR_HOST));
        // The typed domain detail survives the C ABI: contract code + provider code.
        let detail = call_last_error(handle).expect("domain failure records a detail");
        assert_eq!(detail.code, VCP_ERR_HOST);
        assert_eq!(detail.error_code.as_deref(), Some("no_match"));
        assert_eq!(detail.provider_code.as_deref(), Some("TrackNotFound"));
        assert_eq!(detail.retry_after_ms, None);

        // SAFETY: Clean session teardown.
        assert!(unsafe { vcp_close(handle) });
    }

    #[test]
    fn error_detail_preserves_provider_code_and_retry_after_ms() {
        use vehicoule_contract::ContractError;

        // Typed domain error with provider code + retry hint survives mapping.
        let err = HostError::Domain(
            ContractError::rate_limited("Upstream rate limit exceeded", Some(30_000))
                .with_provider_code("HTTP_429"),
        );
        let detail = error_detail_for(&err, VCP_ERR_RATE_LIMITED);
        assert_eq!(detail.code, VCP_ERR_RATE_LIMITED);
        assert_eq!(detail.error_code.as_deref(), Some("rate_limited"));
        assert_eq!(detail.provider_code.as_deref(), Some("HTTP_429"));
        assert_eq!(detail.retry_after_ms, Some(30_000));
        let json = serde_json::to_string(&detail).unwrap();
        assert!(json.contains("\"error_code\":\"rate_limited\""));
        assert!(json.contains("\"provider_code\":\"HTTP_429\""));
        assert!(json.contains("\"retry_after_ms\":30000"));

        // rate_limited without a retry hint omits retry_after_ms from the payload.
        let err = HostError::Domain(ContractError::rate_limited("slow down", None));
        let detail = error_detail_for(&err, VCP_ERR_RATE_LIMITED);
        assert_eq!(detail.error_code.as_deref(), Some("rate_limited"));
        assert_eq!(detail.retry_after_ms, None);
        assert_eq!(detail.provider_code, None);
        let json = serde_json::to_string(&detail).unwrap();
        assert!(!json.contains("retry_after_ms"));
        assert!(!json.contains("provider_code"));

        // no_match carries its contract code but no provider code.
        let err = HostError::Domain(ContractError::no_match("No matching track"));
        let detail = error_detail_for(&err, VCP_ERR_HOST);
        assert_eq!(detail.error_code.as_deref(), Some("no_match"));
        assert_eq!(detail.provider_code, None);
        assert_eq!(detail.retry_after_ms, None);

        // unsupported_format maps to VCP_ERR_UNSUPPORTED and keeps its contract code.
        let err = HostError::Domain(ContractError::unsupported("bad method"));
        let code = map_host_error(&err);
        assert_eq!(code, VCP_ERR_UNSUPPORTED);
        let detail = error_detail_for(&err, code);
        assert_eq!(detail.error_code.as_deref(), Some("unsupported_format"));

        // Host-side upstream timeout synthesizes the canonical provider code.
        let err = HostError::UpstreamTimeout("deadline".into());
        let detail = error_detail_for(&err, VCP_ERR_TIMEOUT);
        assert_eq!(detail.error_code.as_deref(), Some("transient"));
        assert_eq!(detail.provider_code.as_deref(), Some("UPSTREAM_TIMEOUT"));
        assert_eq!(detail.retry_after_ms, None);

        // Session-level round trip through the vcp_last_error FFI entry point.
        // SAFETY: Ephemeral session open.
        let handle = unsafe { vcp_open(std::ptr::null(), 0, false) };
        assert!(handle > 0);
        // No failed invocation yet -> empty payload.
        assert!(call_last_error(handle).is_none());

        let session = lookup_session(handle).expect("session exists");
        record_last_error(
            &session,
            SdkErrorDetail {
                code: VCP_ERR_RATE_LIMITED,
                error_code: Some("rate_limited".into()),
                provider_code: Some("HTTP_429".into()),
                retry_after_ms: Some(30_000),
            },
        );
        drop(session);
        let detail = call_last_error(handle).expect("recorded detail must be readable");
        assert_eq!(detail.code, VCP_ERR_RATE_LIMITED);
        assert_eq!(detail.error_code.as_deref(), Some("rate_limited"));
        assert_eq!(detail.provider_code.as_deref(), Some("HTTP_429"));
        assert_eq!(detail.retry_after_ms, Some(30_000));

        // Clearing restores the empty payload.
        let session = lookup_session(handle).expect("session exists");
        clear_last_error(&session);
        drop(session);
        assert!(call_last_error(handle).is_none());

        // SAFETY: Clean session teardown.
        assert!(unsafe { vcp_close(handle) });
    }

    #[test]
    fn catalog_explore_wire_serialization_buttons_and_null_omission() {
        // Wire 1.2 plugin-shaped output (EXPLORE-1.2.md §3.2/§4.2) with buttons,
        // colorArgb, params, and item artworkUrl values.
        let wire_json = r#"{
            "shelves": [
                {
                    "title": "Moods & genres",
                    "shelfId": "FEmusic_explore",
                    "items": [],
                    "buttons": [
                        {
                            "label": "Moods & genres",
                            "colorArgb": 4278190286,
                            "browseId": "FEmusic_moods_and_genres_category",
                            "params": "agIQBA"
                        },
                        {
                            "label": "Pop",
                            "browseId": "FEmusic_moods_and_genres_category"
                        }
                    ]
                },
                {
                    "title": "New releases",
                    "items": [
                        {
                            "kind": "album",
                            "id": "MPREb_abc",
                            "title": "Album",
                            "subtitle": "Album",
                            "artworkUrl": "https://lh3.googleusercontent.com/cover=w544"
                        }
                    ],
                    "buttons": []
                }
            ]
        }"#;
        let wire: CatalogShelvesWireOutput = serde_json::from_str(wire_json).unwrap();
        assert_eq!(wire.shelves.len(), 2);
        assert_eq!(wire.shelves[0].shelf_id.as_deref(), Some("FEmusic_explore"));
        assert_eq!(wire.shelves[0].buttons.len(), 2);
        assert_eq!(wire.shelves[0].buttons[0].color_argb, Some(4_278_190_286));
        assert_eq!(
            wire.shelves[0].buttons[0].browse_id,
            "FEmusic_moods_and_genres_category"
        );
        assert_eq!(wire.shelves[0].buttons[0].params.as_deref(), Some("agIQBA"));
        assert_eq!(wire.shelves[0].buttons[1].color_argb, None);
        assert_eq!(wire.shelves[0].buttons[1].params, None);

        // Wire round-trip keeps the camelCase wire names and omits null
        // optionals entirely (never emitted as explicit null).
        let wire_roundtrip = serde_json::to_string(&wire).unwrap();
        assert!(wire_roundtrip.contains("\"colorArgb\":4278190286"));
        assert!(wire_roundtrip.contains("\"browseId\":\"FEmusic_moods_and_genres_category\""));
        assert!(wire_roundtrip.contains("\"shelfId\":\"FEmusic_explore\""));
        assert!(wire_roundtrip.contains("\"params\":\"agIQBA\""));
        assert!(!wire_roundtrip.contains("null"));

        // Input serialization: defaults omit hl/gl entirely; category input
        // requires params at parse time and omits absent optionals.
        let default_input = CatalogExploreWireInput::default();
        assert_eq!(serde_json::to_string(&default_input).unwrap(), "{}");
        let localized = CatalogExploreWireInput {
            hl: Some("en".into()),
            gl: None,
        };
        assert_eq!(serde_json::to_string(&localized).unwrap(), r#"{"hl":"en"}"#);
        assert!(serde_json::from_str::<CatalogCategoryWireInput>(r#"{"hl":"en"}"#).is_err());
        let category_input: CatalogCategoryWireInput = serde_json::from_str(
            r#"{"params":"agIQBA","hl":"en","gl":"US","continuation":"c1"}"#,
        )
        .unwrap();
        assert_eq!(category_input.params, "agIQBA");
        let category_json = serde_json::to_string(&category_input).unwrap();
        assert!(category_json.contains("\"params\":\"agIQBA\""));
        assert!(category_json.contains("\"continuation\":\"c1\""));
        let minimal_category: CatalogCategoryWireInput =
            serde_json::from_str(r#"{"params":"agIQBA"}"#).unwrap();
        assert_eq!(
            serde_json::to_string(&minimal_category).unwrap(),
            r#"{"params":"agIQBA"}"#
        );

        // Sanitization: artwork URLs become opaque tokens, buttons are
        // preserved, and null optionals are omitted from the SDK emission.
        // SAFETY: Ephemeral session open.
        let handle = unsafe { vcp_open(std::ptr::null(), 0, false) };
        assert!(handle > 0);
        let session = lookup_session(handle).expect("session exists");
        let sanitized = sanitize_catalog_shelves(&session, YTM_ID, wire);
        let sdk_json = serde_json::to_string(&sanitized).unwrap();
        assert!(!sdk_json.contains("https://"));
        assert!(!sdk_json.contains("artworkUrl") && !sdk_json.contains("artwork_url"));
        assert!(sdk_json.contains("\"color_argb\":4278190286"));
        assert!(sdk_json.contains("\"browse_id\":\"FEmusic_moods_and_genres_category\""));
        assert!(sdk_json.contains("\"params\":\"agIQBA\""));
        assert!(!sdk_json.contains("null"));
        assert_eq!(sanitized.plugin_id, YTM_ID);
        assert_eq!(sanitized.shelves[0].id.as_deref(), Some("FEmusic_explore"));
        assert_eq!(sanitized.shelves[0].buttons.len(), 2);
        assert_eq!(sanitized.shelves[0].buttons[0].label, "Moods & genres");
        assert_eq!(sanitized.shelves[0].buttons[1].color_argb, None);
        assert_eq!(sanitized.shelves[0].buttons[1].params, None);
        // Item artwork registered as an opaque token; wire `id` mapped to
        // `provider_id` in the SDK shape.
        let item = &sanitized.shelves[1].items[0];
        assert_eq!(item.provider_id, "MPREb_abc");
        assert_eq!(item.plugin_id, YTM_ID);
        assert!(item
            .artwork_asset
            .as_deref()
            .is_some_and(|t| t.starts_with("media:remote:")));
        // Empty buttons are omitted from the JSON (wire 1.1 shelf shape kept).
        assert_eq!(sanitized.shelves[1].buttons.len(), 0);
        assert!(!sdk_json.contains("\"buttons\":[]"));

        // SDK output round-trips through Deserialize (the Dart-side contract).
        let roundtrip: SdkCatalogShelvesOutput = serde_json::from_str(&sdk_json).unwrap();
        assert_eq!(roundtrip.plugin_id, YTM_ID);
        assert_eq!(roundtrip.shelves[0].buttons[0].label, "Moods & genres");
        assert_eq!(
            roundtrip.shelves[0].buttons[0].color_argb,
            Some(4_278_190_286)
        );

        // Category output sanitization keeps title + continuation and maps
        // shelves through the same path.
        let category_wire: CatalogCategoryWireOutput = serde_json::from_str(r#"{
            "title": "Chill",
            "shelves": [{"title": "Chill playlists", "items": [], "buttons": []}],
            "continuation": "cont-1"
        }"#)
        .unwrap();
        let category_sdk = SdkCatalogCategoryOutput {
            plugin_id: YTM_ID.into(),
            title: category_wire.title.clone(),
            shelves: category_wire
                .shelves
                .into_iter()
                .map(|s| sanitize_explore_shelf(&session, YTM_ID, s))
                .collect(),
            continuation: category_wire.continuation.clone(),
        };
        let category_json = serde_json::to_string(&category_sdk).unwrap();
        assert!(category_json.contains("\"title\":\"Chill\""));
        assert!(category_json.contains("\"continuation\":\"cont-1\""));
        let category_roundtrip: SdkCatalogCategoryOutput =
            serde_json::from_str(&category_json).unwrap();
        assert_eq!(category_roundtrip.title, "Chill");
        assert_eq!(category_roundtrip.continuation.as_deref(), Some("cont-1"));

        drop(session);
        // SAFETY: Clean session teardown.
        assert!(unsafe { vcp_close(handle) });
    }

    #[test]
    fn vcp_catalog_explore_entry_points_gate_and_reject_wire_1_1_plugins() {
        // SAFETY: Ephemeral session open.
        let handle = unsafe { vcp_open(std::ptr::null(), 0, false) };
        assert!(handle > 0);
        let mut out = vec![0u8; 65_536];
        let empty = b"{}";
        let category_req = br#"{"params":"agIQBA"}"#;

        // Unknown handle is rejected for all three entry points.
        // SAFETY: Invalid handles are safely rejected before lookup.
        for rc in [
            unsafe {
                vcp_catalog_explore(
                    999_999,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    empty.as_ptr(),
                    empty.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
            unsafe {
                vcp_catalog_moods_genres(
                    999_999,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    empty.as_ptr(),
                    empty.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
            unsafe {
                vcp_catalog_category(
                    999_999,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    category_req.as_ptr(),
                    category_req.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
        ] {
            assert_eq!(rc, i64::from(VCP_ERR_INVALID_ARGS));
        }

        // Before activation -> VCP_ERR_NOT_ACTIVE (-7) with a minimal recorded
        // detail, for all three entry points.
        // SAFETY: All pointers are valid for their respective slice lengths.
        for rc in [
            unsafe {
                vcp_catalog_explore(
                    handle,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    empty.as_ptr(),
                    empty.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
            unsafe {
                vcp_catalog_moods_genres(
                    handle,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    empty.as_ptr(),
                    empty.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
            unsafe {
                vcp_catalog_category(
                    handle,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    category_req.as_ptr(),
                    category_req.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            },
        ] {
            assert_eq!(rc, i64::from(VCP_ERR_NOT_ACTIVE));
        }
        let detail = call_last_error(handle).expect("gate failure records a detail");
        assert_eq!(detail.code, VCP_ERR_NOT_ACTIVE);
        assert_eq!(detail.error_code, None);
        assert_eq!(detail.provider_code, None);

        // SAFETY: Valid plugin ID byte slices.
        assert_eq!(
            unsafe { vcp_activate(handle, YTM_ID.as_ptr(), YTM_ID.len()) },
            VCP_OK
        );
        // SAFETY: Valid plugin ID byte slices.
        assert_eq!(
            unsafe { vcp_activate(handle, LRCLIB_ID.as_ptr(), LRCLIB_ID.len()) },
            VCP_OK
        );

        // catalogCategory rejects missing/empty params host-side with -1
        // before any plugin invocation (EXPLORE-1.2.md §5.3).
        for bad in [
            &b"{}"[..],
            &br#"{"params":""}"#[..],
            &br#"{"params":"   "}"#[..],
            &br#"{"hl":"en"}"#[..],
        ] {
            // SAFETY: All pointers are valid for their respective slice lengths.
            let rc = unsafe {
                vcp_catalog_category(
                    handle,
                    YTM_ID.as_ptr(),
                    YTM_ID.len(),
                    bad.as_ptr(),
                    bad.len(),
                    out.as_mut_ptr(),
                    out.len(),
                )
            };
            assert_eq!(rc, i64::from(VCP_ERR_INVALID_ARGS), "input {bad:?}");
        }

        // The recorded YTM/LRCLIB guests implement wire 1.1/1.0 (pinned
        // `CONTRACT_MINOR = 1`), so the host negotiates <= "1.1" and the guests
        // reject the unknown explore methods with `unsupported_format` ->
        // VCP_ERR_UNSUPPORTED (-5), with the typed contract error code
        // preserved across the ABI via vcp_last_error.
        for plugin_id in [YTM_ID, LRCLIB_ID] {
            for entry in 0..3 {
                // SAFETY: All pointers are valid for their respective slice lengths.
                let rc = unsafe {
                    match entry {
                        0 => vcp_catalog_explore(
                            handle,
                            plugin_id.as_ptr(),
                            plugin_id.len(),
                            empty.as_ptr(),
                            empty.len(),
                            out.as_mut_ptr(),
                            out.len(),
                        ),
                        1 => vcp_catalog_moods_genres(
                            handle,
                            plugin_id.as_ptr(),
                            plugin_id.len(),
                            empty.as_ptr(),
                            empty.len(),
                            out.as_mut_ptr(),
                            out.len(),
                        ),
                        _ => vcp_catalog_category(
                            handle,
                            plugin_id.as_ptr(),
                            plugin_id.len(),
                            category_req.as_ptr(),
                            category_req.len(),
                            out.as_mut_ptr(),
                            out.len(),
                        ),
                    }
                };
                assert_eq!(
                    rc,
                    i64::from(VCP_ERR_UNSUPPORTED),
                    "plugin {plugin_id} entry {entry}"
                );
                let detail = call_last_error(handle).expect("domain failure records a detail");
                assert_eq!(detail.code, VCP_ERR_UNSUPPORTED);
                assert_eq!(detail.error_code.as_deref(), Some("unsupported_format"));
                assert_eq!(detail.provider_code, None);
                assert_eq!(detail.retry_after_ms, None);
            }
        }

        // Empty input (null/0) is accepted for explore/moods_genres
        // (allow_empty_input, like vcp_catalog_home) and still reaches the
        // plugin gate -> -5, not -1.
        // SAFETY: `(null, 0)` input is explicitly allowed for these entry points.
        let rc = unsafe {
            vcp_catalog_explore(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                std::ptr::null(),
                0,
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert_eq!(rc, i64::from(VCP_ERR_UNSUPPORTED));
        // SAFETY: `(null, 0)` input is allowed by the size-probing contract.
        let rc = unsafe {
            vcp_catalog_moods_genres(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                std::ptr::null(),
                0,
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert_eq!(rc, i64::from(VCP_ERR_UNSUPPORTED));
        // ...while category with empty input is rejected as invalid args
        // (params is required).
        // SAFETY: `(null, 0)` input is rejected cleanly for this entry point.
        let rc = unsafe {
            vcp_catalog_category(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                std::ptr::null(),
                0,
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert_eq!(rc, i64::from(VCP_ERR_INVALID_ARGS));

        // Invalid JSON is rejected with -1.
        let bad_json = b"{not json";
        // SAFETY: All pointers are valid for their respective slice lengths.
        let rc = unsafe {
            vcp_catalog_explore(
                handle,
                YTM_ID.as_ptr(),
                YTM_ID.len(),
                bad_json.as_ptr(),
                bad_json.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        };
        assert_eq!(rc, i64::from(VCP_ERR_INVALID_ARGS));

        // SAFETY: Clean session teardown.
        assert!(unsafe { vcp_close(handle) });
        // SAFETY: Closed handle is rejected.
        assert_eq!(
            unsafe { vcp_catalog_explore(handle, YTM_ID.as_ptr(), YTM_ID.len(), empty.as_ptr(), empty.len(), std::ptr::null_mut(), 0) },
            i64::from(VCP_ERR_INVALID_ARGS)
        );
    }

    #[test]
    fn search_extensions_preserve_the_required_provider_id() {
        let response = r#"{"query":"x","items":[{"kind":"album","providerId":"MPREb_x","title":"X","browseId":"MPREb_x","year":"2026"}]}"#;
        let output: SearchOutput = serde_json::from_str(response).unwrap();
        assert_eq!(output.items[0].provider_id, "MPREb_x");
        assert!(serde_json::from_str::<SearchOutput>(&response.replace("providerId", "id")).is_err());
        assert_eq!(normalize_search_kind(Some("videos".into())).as_deref(), Some("video"));
    }
}
