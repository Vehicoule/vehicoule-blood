//! Signed guest experiment. host.sh builds only from archived sibling pins.
//! Trust materials, verified guests and recorded fixtures are embedded at compile time
//! via `include_bytes!` from the isolated git archive. Network access requires both the live feature and the explicit live command.
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use vehicoule_contract::{
    ErrorCode, LyricsInput, LyricsOutput, ResolveInput, ResolveOutput, SearchInput, SearchOutput,
};
use vehicoule_egress::{EgressError, EgressRequest, EgressResponse};
use vehicoule_plugins_host::{
    HostError, HttpTransport, Limits, PluginRuntime, ReactivationOutcome, VerifiedIndex,
};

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

const MAX_COMMAND_BYTES: u64 = 64;
#[cfg(not(feature = "live"))]
const MAX_PATH_BYTES: u64 = 4096;
const MAX_OUTPUT_BYTES: u64 = 1_048_576;
const MAX_COOLDOWN_MS: u64 = 86_400_000;

/// Host-side per-plugin rate-limit cooldown gate.
///
/// Tracks per-plugin cooldown deadlines armed by `HostError::Domain` responses
/// carrying `ErrorCode::RateLimited` and `retry_after_ms`. Premature retries
/// during an active cooldown fail fast before entering the guest or transport,
/// while other plugins remain completely unaffected.
pub struct PluginCooldown {
    deadlines: Mutex<BTreeMap<String, Instant>>,
}

#[allow(dead_code)]
#[derive(Debug)]
pub enum CooldownError {
    /// Call rejected by the host cooldown gate before entering guest/transport.
    CoolingDown {
        plugin_id: String,
        remaining_ms: u64,
    },
    /// Underlying host or guest error from an admitted invocation.
    Host(HostError),
}

impl Default for PluginCooldown {
    fn default() -> Self {
        Self::new()
    }
}

impl PluginCooldown {
    pub fn new() -> Self {
        Self {
            deadlines: Mutex::new(BTreeMap::new()),
        }
    }

    /// Checks whether `plugin_id` may be invoked at `now`. Returns `Err(remaining)`
    /// while a cooldown deadline is still active; expired deadlines are evicted.
    pub fn check_at(&self, plugin_id: &str, now: Instant) -> Result<(), Duration> {
        let mut guard = self.deadlines.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(&until) = guard.get(plugin_id) {
            if until > now {
                return Err(until.saturating_duration_since(now));
            }
            guard.remove(plugin_id);
        }
        Ok(())
    }

    pub fn check(&self, plugin_id: &str) -> Result<(), Duration> {
        self.check_at(plugin_id, Instant::now())
    }

    #[allow(dead_code)]
    pub fn remaining_at(&self, plugin_id: &str, now: Instant) -> Option<Duration> {
        self.check_at(plugin_id, now).err()
    }

    #[allow(dead_code)]
    pub fn remaining(&self, plugin_id: &str) -> Option<Duration> {
        self.remaining_at(plugin_id, Instant::now())
    }

    /// Arms or extends the cooldown for `plugin_id` at `now`. Never shortens an
    /// already longer active cooldown.
    pub fn record_cooldown_at(&self, plugin_id: &str, retry_after_ms: u64, now: Instant) {
        if retry_after_ms == 0 {
            return;
        }
        let clamped_ms = retry_after_ms.min(MAX_COOLDOWN_MS);
        let Some(until) = now.checked_add(Duration::from_millis(clamped_ms)) else {
            return;
        };
        let mut guard = self.deadlines.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .entry(plugin_id.to_string())
            .and_modify(|existing| {
                if *existing < until {
                    *existing = until;
                }
            })
            .or_insert(until);
    }

    /// Records a cooldown when `err` is a typed domain `RateLimited` error with a
    /// positive `retry_after_ms`. Non-rate-limit errors never arm the gate.
    pub fn observe_host_error_at(
        &self,
        plugin_id: &str,
        err: &HostError,
        now: Instant,
    ) -> Option<Duration> {
        match err {
            HostError::Domain(e) if e.code == ErrorCode::RateLimited => {
                let ms = e.retry_after_ms.filter(|&ms| ms > 0)?;
                self.record_cooldown_at(plugin_id, ms, now);
                Some(Duration::from_millis(ms.min(MAX_COOLDOWN_MS)))
            }
            _ => None,
        }
    }

    pub fn observe_host_error(&self, plugin_id: &str, err: &HostError) -> Option<Duration> {
        self.observe_host_error_at(plugin_id, err, Instant::now())
    }

    #[allow(dead_code)]
    pub fn clear(&self, plugin_id: &str) {
        let mut guard = self.deadlines.lock().unwrap_or_else(|e| e.into_inner());
        guard.remove(plugin_id);
    }

    /// Admits or rejects an invocation at deterministic instant `now`.
    /// Rejected calls never enter the guest or transport.
    #[allow(dead_code)]
    pub fn invoke_with_custom_transport_at<I, O>(
        &self,
        runtime: &PluginRuntime,
        plugin_id: &str,
        operation: &str,
        input: &I,
        transport: Arc<dyn HttpTransport>,
        now: Instant,
    ) -> Result<O, CooldownError>
    where
        I: Serialize,
        O: DeserializeOwned,
    {
        if let Err(remaining) = self.check_at(plugin_id, now) {
            let remaining_ms = remaining.as_millis().max(1) as u64;
            return Err(CooldownError::CoolingDown {
                plugin_id: plugin_id.to_string(),
                remaining_ms,
            });
        }
        match runtime.invoke_with_custom_transport(plugin_id, operation, input, transport) {
            Ok(output) => Ok(output),
            Err(err) => {
                self.observe_host_error_at(plugin_id, &err, now);
                Err(CooldownError::Host(err))
            }
        }
    }

    /// Real-clock invocation gated by this cooldown tracker.
    #[allow(dead_code)]
    pub fn invoke_with_custom_transport<I, O>(
        &self,
        runtime: &PluginRuntime,
        plugin_id: &str,
        operation: &str,
        input: &I,
        transport: Arc<dyn HttpTransport>,
    ) -> Result<O, CooldownError>
    where
        I: Serialize,
        O: DeserializeOwned,
    {
        if let Err(remaining) = self.check(plugin_id) {
            let remaining_ms = remaining.as_millis().max(1) as u64;
            return Err(CooldownError::CoolingDown {
                plugin_id: plugin_id.to_string(),
                remaining_ms,
            });
        }
        match runtime.invoke_with_custom_transport(plugin_id, operation, input, transport) {
            Ok(output) => Ok(output),
            Err(err) => {
                self.observe_host_error(plugin_id, &err);
                Err(CooldownError::Host(err))
            }
        }
    }
}

struct FixtureSession {
    runtime: PluginRuntime,
    index: Option<VerifiedIndex>,
    trust_dir: Option<PathBuf>,
    cooldown: PluginCooldown,
}

#[derive(Deserialize, Serialize)]
struct InstalledSlot {
    version: String,
    sha256: String,
}

enum SessionError {
    NotInstalled,
    Revoked,
    Other(String),
}

impl From<HostError> for SessionError {
    fn from(err: HostError) -> Self {
        match err {
            HostError::NotInstalled(_) => Self::NotInstalled,
            HostError::Revoked => Self::Revoked,
            other => Self::Other(other.to_string()),
        }
    }
}

fn embedded_wasm(plugin_id: &str) -> Result<&'static [u8], String> {
    match plugin_id {
        "org.vehicoule.lrclib" => Ok(LRCLIB_WASM),
        "org.vehicoule.ytm" => Ok(YTM_WASM),
        _ => Err("no embedded guest for catalogue entry".into()),
    }
}

fn installed_slot_path(dir: &Path, plugin_id: &str) -> Result<PathBuf, String> {
    let _ = embedded_wasm(plugin_id)?;
    Ok(dir.join(format!("{plugin_id}.installed.json")))
}

fn write_installed_slot(
    dir: &Path,
    plugin_id: &str,
    version: &str,
    sha256: &str,
) -> Result<(), String> {
    let target = installed_slot_path(dir, plugin_id)?;
    let tmp = dir.join(format!("{plugin_id}.installed.tmp"));
    let payload = serde_json::to_vec(&InstalledSlot {
        version: version.to_string(),
        sha256: sha256.to_string(),
    })
    .map_err(|e| format!("encode installed slot failed: {e}"))?;
    std::fs::write(&tmp, &payload).map_err(|e| format!("write installed slot failed: {e}"))?;
    std::fs::rename(&tmp, &target).map_err(|e| format!("rename installed slot failed: {e}"))?;
    Ok(())
}

fn invoke_recorded(
    runtime: &PluginRuntime,
    cooldown: Option<&PluginCooldown>,
    command: &[u8],
) -> Result<Vec<u8>, SessionError> {
    let (plugin, fixture) = match command {
        b"lyrics" => ("org.vehicoule.lrclib", "lrclib"),
        b"search" | b"BSTsnWoslP4" => ("org.vehicoule.ytm", "ytm"),
        _ => return Err(SessionError::Other("unrecorded operation".into())),
    };
    if let Some(gate) = cooldown {
        if let Err(remaining) = gate.check(plugin) {
            return Err(SessionError::Other(format!(
                "plugin {plugin} cooling down for {}ms",
                remaining.as_millis().max(1)
            )));
        }
    }
    let fixture_bytes = match fixture {
        "lrclib" => LRCLIB_FIXTURE,
        "ytm" => YTM_FIXTURE,
        _ => return Err(SessionError::Other("no embedded fixture".into())),
    };
    let transport = Arc::new(
        FixtureTransport::from_embedded(fixture_bytes, plugin).map_err(SessionError::Other)?,
    );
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
            .map_err(|err| {
                if let Some(gate) = cooldown {
                    gate.observe_host_error(plugin, &err);
                }
                SessionError::from(err)
            })?;
        if result.query != input.query
            || result.items.is_empty()
            || result.items.len() > input.limit
            || result.items.iter().any(|i| i.kind != "track")
        {
            return Err(SessionError::Other("unexpected YTM results".into()));
        }
        return serde_json::to_vec(&result).map_err(|e| SessionError::Other(e.to_string()));
    }
    if fixture == "ytm" {
        let input = ResolveInput {
            provider_id: String::from_utf8(command.to_vec()).unwrap(),
            preferred_client: None,
        };
        let result: ResolveOutput = runtime
            .invoke_with_custom_transport(plugin, "resolve", &input, transport)
            .map_err(|err| {
                if let Some(gate) = cooldown {
                    gate.observe_host_error(plugin, &err);
                }
                SessionError::from(err)
            })?;
        if result.provider_id != input.provider_id
            || result.streams.is_empty()
            || result
                .streams
                .iter()
                .any(|s| !s.url.starts_with("https://"))
        {
            return Err(SessionError::Other(
                "unexpected recorded stream response".into(),
            ));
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
        .map_err(|err| {
            if let Some(gate) = cooldown {
                gate.observe_host_error(plugin, &err);
            }
            SessionError::from(err)
        })?;

    if output.provider_id != "19080"
        || output.instrumental
        || output.synced_lyrics.is_none()
        || output.track_name != input.title
        || output.artist_name != input.artists[0]
    {
        return Err(SessionError::Other(
            "unexpected LRCLIB fixture result".into(),
        ));
    }
    serde_json::to_vec(&output).map_err(|e| SessionError::Other(e.to_string()))
}

impl FixtureSession {
    #[cfg(any(test, not(feature = "live")))]
    fn open_verified() -> Result<Self, String> {
        Self::open_with_trust(None, false)
    }

    #[cfg(any(test, not(feature = "live")))]
    fn open_with_trust(trust_dir: Option<PathBuf>, offline: bool) -> Result<Self, String> {
        if !offline {
            if let Some(ref dir) = trust_dir {
                std::fs::create_dir_all(dir)
                    .map_err(|e| format!("create trust dir failed: {e}"))?;
            }
        }
        let runtime = match &trust_dir {
            Some(dir) => PluginRuntime::with_trust_dir(Limits::default(), Some(dir.clone())),
            None => PluginRuntime::new(Limits::default()),
        };
        if offline {
            return Ok(Self {
                runtime,
                index: None,
                trust_dir,
                cooldown: PluginCooldown::new(),
            });
        }
        let now = time::OffsetDateTime::now_utc();
        let verification = runtime
            .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, now)
            .map_err(|e| format!("catalog verification failed: {e}"))?;
        let payload = verification.index.payload();
        eprintln!(
            "session catalogue OK: revision={} expires={} plugins={}",
            payload.revision,
            payload.expires,
            payload.plugins.len()
        );
        Ok(Self {
            runtime,
            index: Some(verification.index),
            trust_dir,
            cooldown: PluginCooldown::new(),
        })
    }
}

/// # Safety
/// Returns an opaque heap handle owned by the caller until `fixture_session_close`.
/// Returns 0 on verification failure or in live builds (which refuse offline fixture sessions).
#[no_mangle]
pub unsafe extern "C" fn fixture_session_open() -> u64 {
    #[cfg(feature = "live")]
    {
        eprintln!("Fixture failed: live build refuses fixture commands");
        return 0;
    }
    #[cfg(not(feature = "live"))]
    match std::panic::catch_unwind(FixtureSession::open_verified) {
        Ok(Ok(session)) => Box::into_raw(Box::new(session)) as u64,
        Ok(Err(err)) => {
            eprintln!("Session open failed: {err}");
            0
        }
        Err(_) => 0,
    }
}

/// # Safety
/// Opens a trust-dir backed session. `offline == 0` verifies the pinned catalogue and persists
/// trust state into `dir`; `offline == 1` skips online verification for `fixture_session_reactivate`.
/// `dir` must be readable for `len` UTF-8 bytes. Returns 0 on invalid arguments, failure or live builds.
#[no_mangle]
pub unsafe extern "C" fn fixture_session_open_trust(
    dir: *const u8,
    len: u64,
    offline: i64,
) -> u64 {
    #[cfg(feature = "live")]
    {
        let _ = (dir, len, offline);
        eprintln!("Fixture failed: live build refuses fixture commands");
        return 0;
    }
    #[cfg(not(feature = "live"))]
    {
        if dir.is_null() || len == 0 || len > MAX_PATH_BYTES || (offline != 0 && offline != 1) {
            return 0;
        }
        let raw = unsafe { std::slice::from_raw_parts(dir, len as usize) };
        let Ok(path_str) = std::str::from_utf8(raw) else {
            return 0;
        };
        if path_str.is_empty() || path_str.contains('\0') {
            return 0;
        }
        let trust_dir = PathBuf::from(path_str);
        match std::panic::catch_unwind(move || {
            FixtureSession::open_with_trust(Some(trust_dir), offline == 1)
        }) {
            Ok(Ok(session)) => Box::into_raw(Box::new(session)) as u64,
            Ok(Err(err)) => {
                eprintln!("Session open_trust failed: {err}");
                0
            }
            Err(_) => 0,
        }
    }
}

/// # Safety
/// `handle` must be a live handle returned by `fixture_session_open` or `fixture_session_open_trust`,
/// used on one thread at a time. `plugin` must be readable for `len` UTF-8 bytes.
#[no_mangle]
pub unsafe extern "C" fn fixture_session_activate(
    handle: u64,
    plugin: *const u8,
    len: u64,
) -> i64 {
    if handle == 0 || plugin.is_null() || len == 0 || len > MAX_COMMAND_BYTES {
        return -1;
    }
    let session = unsafe { &*(handle as *const FixtureSession) };
    let raw = unsafe { std::slice::from_raw_parts(plugin, len as usize) };
    let Ok(plugin_id) = std::str::from_utf8(raw) else {
        return -1;
    };
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| -> Result<(), String> {
        let index = session
            .index
            .as_ref()
            .ok_or_else(|| "offline session has no verified catalogue".to_string())?;
        let wasm = embedded_wasm(plugin_id)?;
        let manifest = session
            .runtime
            .activate(index, plugin_id, wasm)
            .map_err(|e| format!("activate failed: {e}"))?;
        if !session.runtime.is_active(plugin_id)
            || !session
                .runtime
                .grant_for(plugin_id)
                .is_some_and(|grant| !grant.is_revoked())
        {
            return Err("activation left plugin inactive or revoked".into());
        }
        if let Some(ref dir) = session.trust_dir {
            let entry = index
                .payload()
                .plugins
                .iter()
                .find(|p| p.id == plugin_id)
                .ok_or_else(|| "activated guest absent from verified catalogue".to_string())?;
            write_installed_slot(dir, plugin_id, &entry.version, &entry.sha256)?;
        }
        eprintln!("session activated: {} {}", manifest.id, manifest.version);
        Ok(())
    })) {
        Ok(Ok(())) => 0,
        Ok(Err(err)) => {
            eprintln!("Session activate failed: {err}");
            -3
        }
        Err(_) => -4,
    }
}

/// # Safety
/// `handle` must be a live handle returned by `fixture_session_open_trust`, used on one thread at
/// a time. `plugin` must be readable for `len` UTF-8 bytes.
/// Returns 0 on active reactivation, -9 on fail-closed eviction/missing state, -1 invalid args,
/// -3 host error, -4 panic.
#[no_mangle]
pub unsafe extern "C" fn fixture_session_reactivate(
    handle: u64,
    plugin: *const u8,
    len: u64,
) -> i64 {
    if handle == 0 || plugin.is_null() || len == 0 || len > MAX_COMMAND_BYTES {
        return -1;
    }
    let session = unsafe { &*(handle as *const FixtureSession) };
    let raw = unsafe { std::slice::from_raw_parts(plugin, len as usize) };
    let Ok(plugin_id) = std::str::from_utf8(raw) else {
        return -1;
    };
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| -> Result<i64, String> {
        let dir = session
            .trust_dir
            .as_ref()
            .ok_or_else(|| "session has no persisted trust directory".to_string())?;
        let wasm = embedded_wasm(plugin_id)?;
        let slot_path = installed_slot_path(dir, plugin_id)?;
        let Ok(slot_bytes) = std::fs::read(&slot_path) else {
            return Ok(-9);
        };
        let Ok(slot) = serde_json::from_slice::<InstalledSlot>(&slot_bytes) else {
            return Ok(-9);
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
                ReactivationOutcome::Active { manifest }
                | ReactivationOutcome::ActiveWithUpdate { manifest, .. },
            ) => {
                if !session.runtime.is_active(plugin_id)
                    || !session
                        .runtime
                        .grant_for(plugin_id)
                        .is_some_and(|grant| !grant.is_revoked())
                {
                    return Err("reactivation left plugin inactive or revoked".into());
                }
                eprintln!("session reactivated: {} {}", manifest.id, manifest.version);
                Ok(0)
            }
            Ok(ReactivationOutcome::Evicted { .. }) => {
                if session.runtime.is_active(plugin_id) {
                    return Err("evicted plugin remained active".into());
                }
                Ok(-9)
            }
            Err(HostError::BadSignature(_) | HostError::Trust { .. }) => {
                if session.runtime.is_active(plugin_id) {
                    return Err("tampered plugin remained active".into());
                }
                Ok(-10)
            }
            Err(e) => Err(format!("reactivate_persisted failed: {e}")),
        }
    })) {
        Ok(Ok(code)) => code,
        Ok(Err(err)) => {
            eprintln!("Session reactivate failed: {err}");
            -3
        }
        Err(_) => -4,
    }
}

/// # Safety
/// `handle` must be a live handle returned by `fixture_session_open` or `fixture_session_open_trust`,
/// used on one thread at a time. `plugin` must be readable for `len` UTF-8 bytes.
#[no_mangle]
pub unsafe extern "C" fn fixture_session_deactivate(
    handle: u64,
    plugin: *const u8,
    len: u64,
) -> i64 {
    if handle == 0 || plugin.is_null() || len == 0 || len > MAX_COMMAND_BYTES {
        return -1;
    }
    let session = unsafe { &*(handle as *const FixtureSession) };
    let raw = unsafe { std::slice::from_raw_parts(plugin, len as usize) };
    let Ok(plugin_id) = std::str::from_utf8(raw) else {
        return -1;
    };
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| -> Result<(), String> {
        let grant = session.runtime.grant_for(plugin_id);
        session.runtime.deactivate(plugin_id);
        if session.runtime.is_active(plugin_id) {
            return Err("deactivation left plugin active".into());
        }
        if grant.is_some_and(|g| !g.is_revoked()) {
            return Err("deactivation left grant unrevoked".into());
        }
        Ok(())
    })) {
        Ok(Ok(())) => 0,
        Ok(Err(err)) => {
            eprintln!("Session deactivate failed: {err}");
            -3
        }
        Err(_) => -4,
    }
}

/// # Safety
/// `handle` must be a live handle returned by `fixture_session_open`, used on one thread at a time.
/// Caller supplies a readable command of `len` bytes and owns a writable buffer of at least `capacity` bytes.
/// No allocation crosses the ABI and a failed call leaves the buffer intact.
/// Error codes: -1 invalid args, -2 buffer too small, -3 host error, -4 panic, -7 plugin inactive, -8 grant revoked.
#[no_mangle]
pub unsafe extern "C" fn fixture_session_invoke(
    handle: u64,
    input: *const u8,
    len: u64,
    out: *mut u8,
    capacity: u64,
) -> i64 {
    if handle == 0
        || input.is_null()
        || len == 0
        || len > MAX_COMMAND_BYTES
        || out.is_null()
        || capacity > MAX_OUTPUT_BYTES
    {
        return -1;
    }
    let session = unsafe { &*(handle as *const FixtureSession) };
    let command = unsafe { std::slice::from_raw_parts(input, len as usize) };
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        invoke_recorded(&session.runtime, Some(&session.cooldown), command)
    })) {
        Ok(Ok(bytes)) if bytes.len() <= capacity as usize => {
            unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), out, bytes.len()) };
            bytes.len() as i64
        }
        Ok(Ok(_)) => -2,
        Ok(Err(SessionError::NotInstalled)) => -7,
        Ok(Err(SessionError::Revoked)) => -8,
        Ok(Err(SessionError::Other(err))) => {
            eprintln!("Session invoke failed: {err}");
            -3
        }
        Err(_) => -4,
    }
}

/// # Safety
/// `handle` must be a live handle returned by `fixture_session_open` and must not be used after close.
#[no_mangle]
pub unsafe extern "C" fn fixture_session_close(handle: u64) -> i64 {
    if handle == 0 {
        return -1;
    }
    match std::panic::catch_unwind(|| {
        let session = unsafe { Box::from_raw(handle as *mut FixtureSession) };
        drop(session);
    }) {
        Ok(()) => 0,
        Err(_) => -4,
    }
}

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
    if input.is_null()
        || len == 0
        || len > MAX_COMMAND_BYTES
        || out.is_null()
        || capacity > MAX_OUTPUT_BYTES
    {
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
    let selected = live::admit(command)?;
    #[cfg(feature = "live")]
    if !matches!(command, b"live-lyrics" | b"live-search") && selected.is_none() {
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

    let plugin = match command {
        #[cfg(feature = "live")]
        b"live-search" => "org.vehicoule.ytm",
        #[cfg(feature = "live")]
        _ if selected.is_some() => "org.vehicoule.ytm",
        #[cfg(feature = "live")]
        b"live-lyrics" => "org.vehicoule.lrclib",
        b"lyrics" => "org.vehicoule.lrclib",
        b"search" | b"BSTsnWoslP4" => "org.vehicoule.ytm",
        _ => return Err("unrecorded operation".into()),
    };
    let entry = payload
        .plugins
        .iter()
        .find(|p| p.id == plugin)
        .ok_or("fixture guest absent from catalogue")?;
    let wasm_bytes = embedded_wasm(&entry.id)?;
    let manifest = runtime
        .activate(index, &entry.id, wasm_bytes)
        .map_err(|e| format!("activate failed: {e}"))?;
    eprintln!("activated: {} {}", manifest.id, manifest.version);

    #[cfg(feature = "live")]
    if command.starts_with(b"live-") {
        return live::invoke(&runtime, plugin, command, selected);
    }

    invoke_recorded(&runtime, None, command).map_err(|e| match e {
        SessionError::NotInstalled => "plugin not installed".into(),
        SessionError::Revoked => "plugin grant revoked".into(),
        SessionError::Other(msg) => msg,
    })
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
mod deadlines;
#[cfg(test)]
mod journey;
#[cfg(test)]
mod lifecycle;
#[cfg(test)]
mod limits;
#[cfg(test)]
mod negative;
#[cfg(test)]
mod overlap;
#[cfg(test)]
mod reuse;
#[cfg(test)]
mod stress;
#[cfg(test)]
mod test_support;
#[cfg(test)]
mod update_recovery;

#[cfg(feature = "live")]
mod live;

mod sdk_ffi;
pub use sdk_ffi::*;

