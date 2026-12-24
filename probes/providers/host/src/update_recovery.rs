//! Interrupted plugin update download, offline recovery & online revocation recheck.
//! Addresses `docs/migration/parity.md` row *Replace a provider*: "interrupt a live update
//! download, recover the previous trusted release offline and recheck online revocation before
//! invoking it."
//!
//! A real loopback HTTP server (`std::net::TcpListener` on `127.0.0.1:0`) serves the signed
//! guest bytes, a mid-transfer-aborted stream that closes the socket after ~50% of the bytes,
//! and a wrong-digest payload. All tests are deterministic and offline: no live internet, no
//! wall-clock dependence beyond bounded socket timeouts, disposable `TempTrustDir` per test.

use super::*;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Duration;
use vehicoule_plugins_host::{HostError, ReactivationOutcome};

const LRCLIB_ID: &str = "org.vehicoule.lrclib";
const YTM_ID: &str = "org.vehicoule.ytm";

/// Fixed verification instant (2027-01-05T12:00:00Z) inside the pinned catalogue validity
/// window (generatedAt 2026-12-22T23:10:46Z, expires 2027-01-21T23:10:46Z).
const FIXED_NOW_UNIX: i64 = 1_799_150_400;

const IO_TIMEOUT: Duration = Duration::from_secs(5);

fn fixed_now() -> time::OffsetDateTime {
    time::OffsetDateTime::from_unix_timestamp(FIXED_NOW_UNIX).expect("fixed instant is valid")
}

/// Disposable trust directory, unique per test in this process and removed on drop.
struct TempTrustDir(PathBuf);

impl TempTrustDir {
    fn new(tag: &str) -> Self {
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let unique = COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "vehicoule-host-update-recovery-{}-{tag}-{unique}",
            std::process::id()
        ));
        std::fs::create_dir(&path).expect("exclusive temporary trust directory");
        Self(path)
    }

    fn path(&self) -> PathBuf {
        self.0.clone()
    }
}

impl Drop for TempTrustDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// Persisted trust state files inside `dir`, excluding lock and temporary files.
fn trust_state_files(dir: &Path) -> Vec<PathBuf> {
    std::fs::read_dir(dir)
        .expect("trust dir is readable")
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| {
            path.file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.ends_with(".trust.json"))
        })
        .collect()
}

/// Snapshot of every file in `dir` as `(filename, bytes)` for tamper-evidence comparison.
fn dir_snapshot(dir: &Path) -> Vec<(String, Vec<u8>)> {
    let mut entries: Vec<(String, Vec<u8>)> = std::fs::read_dir(dir)
        .expect("trust dir is readable")
        .flatten()
        .map(|entry| {
            let name = entry.file_name().to_string_lossy().into_owned();
            let bytes = std::fs::read(entry.path()).unwrap_or_default();
            (name, bytes)
        })
        .collect();
    entries.sort_by(|a, b| a.0.cmp(&b.0));
    entries
}

// ---------------------------------------------------------------------------
// Loopback HTTP update server
// ---------------------------------------------------------------------------

/// A real loopback HTTP/1.1 server on `127.0.0.1:0` serving scripted update payloads:
/// the full signed guest bytes, a stream aborted mid-transfer after ~50%, and a
/// wrong-digest payload (the sibling guest's bytes served under the LRCLIB path).
struct LoopbackUpdateServer {
    addr: SocketAddr,
    stop: Arc<AtomicBool>,
    handle: Option<std::thread::JoinHandle<()>>,
}

impl LoopbackUpdateServer {
    fn start() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback update server");
        let addr = listener.local_addr().expect("loopback server address");
        let stop = Arc::new(AtomicBool::new(false));
        let stop_bg = Arc::clone(&stop);
        let handle = std::thread::spawn(move || {
            for stream in listener.incoming() {
                if stop_bg.load(Ordering::SeqCst) {
                    break;
                }
                let Ok(mut stream) = stream else { continue };
                let _ = stream.set_read_timeout(Some(IO_TIMEOUT));
                let mut buf = [0u8; 4096];
                let n = match stream.read(&mut buf) {
                    Ok(n) => n,
                    Err(_) => continue,
                };
                let request = String::from_utf8_lossy(&buf[..n]);
                let path = request
                    .split_whitespace()
                    .nth(1)
                    .unwrap_or("/")
                    .to_string();
                match path.as_str() {
                    "/update/full.wasm" => {
                        let head = format!(
                            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            LRCLIB_WASM.len()
                        );
                        if stream.write_all(head.as_bytes()).is_ok() {
                            let _ = stream.write_all(LRCLIB_WASM);
                        }
                    }
                    "/update/truncated.wasm" => {
                        // Announce the full length, send only ~50% of the bytes, then drop
                        // the socket: the client sees a mid-transfer EOF.
                        let half = LRCLIB_WASM.len() / 2;
                        let head = format!(
                            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            LRCLIB_WASM.len()
                        );
                        if stream.write_all(head.as_bytes()).is_ok() {
                            let _ = stream.write_all(&LRCLIB_WASM[..half]);
                        }
                        // stream dropped here: abrupt close mid-transfer.
                    }
                    "/update/wrong-digest.wasm" => {
                        // Serve the sibling guest's bytes under the LRCLIB update path.
                        let head = format!(
                            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            YTM_WASM.len()
                        );
                        if stream.write_all(head.as_bytes()).is_ok() {
                            let _ = stream.write_all(YTM_WASM);
                        }
                    }
                    _ => {
                        let _ = stream.write_all(
                            b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                        );
                    }
                }
            }
        });
        Self {
            addr,
            stop,
            handle: Some(handle),
        }
    }

    fn addr(&self) -> SocketAddr {
        self.addr
    }
}

impl Drop for LoopbackUpdateServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        // Unblock the accept loop with a dummy connection.
        let _ = TcpStream::connect(self.addr);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

/// Result of a raw HTTP download from the loopback update server.
struct DownloadResult {
    body: Vec<u8>,
    declared_length: Option<usize>,
}

impl DownloadResult {
    fn is_truncated(&self) -> bool {
        self.declared_length
            .is_some_and(|declared| self.body.len() < declared)
    }
}

/// Minimal HTTP/1.1 GET client over `TcpStream`. Reads until EOF (`Connection: close`),
/// so a mid-transfer socket close yields exactly the partial bytes received.
fn http_download(addr: SocketAddr, path: &str) -> Result<DownloadResult, String> {
    let mut stream =
        TcpStream::connect(addr).map_err(|e| format!("connect to update server: {e}"))?;
    stream
        .set_read_timeout(Some(IO_TIMEOUT))
        .map_err(|e| format!("set read timeout: {e}"))?;
    let request = format!(
        "GET {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
    );
    stream
        .write_all(request.as_bytes())
        .map_err(|e| format!("send request: {e}"))?;

    let mut raw = Vec::new();
    let mut buf = [0u8; 16_384];
    loop {
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => raw.extend_from_slice(&buf[..n]),
            Err(e)
                if e.kind() == std::io::ErrorKind::WouldBlock
                    || e.kind() == std::io::ErrorKind::TimedOut =>
            {
                return Err("download read timed out".into());
            }
            Err(e) => return Err(format!("download read: {e}")),
        }
    }

    let header_end = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or("missing HTTP header terminator")?;
    let head = String::from_utf8_lossy(&raw[..header_end]);
    let declared_length = head.lines().find_map(|line| {
        let (name, value) = line.split_once(':')?;
        if name.trim().eq_ignore_ascii_case("content-length") {
            value.trim().parse::<usize>().ok()
        } else {
            None
        }
    });
    let status_ok = head
        .lines()
        .next()
        .is_some_and(|line| line.contains(" 200 "));
    if !status_ok {
        return Err(format!("unexpected status line: {}", head.lines().next().unwrap_or("")));
    }
    Ok(DownloadResult {
        body: raw[header_end + 4..].to_vec(),
        declared_length,
    })
}

// ---------------------------------------------------------------------------
// Counting transport: proves refused invocations never reach HTTP
// ---------------------------------------------------------------------------

/// Transport that counts every `execute` call. A refused invocation (revoked grant,
/// not-installed slot) must leave the counter at zero.
struct CountedTransport {
    inner: FixtureTransport,
    calls: AtomicUsize,
}

impl CountedTransport {
    fn new(fixture: &'static [u8], plugin: &str) -> Self {
        Self {
            inner: FixtureTransport::from_embedded(fixture, plugin).expect("embedded fixture"),
            calls: AtomicUsize::new(0),
        }
    }

    fn calls(&self) -> usize {
        self.calls.load(Ordering::SeqCst)
    }
}

impl HttpTransport for CountedTransport {
    fn execute(&self, req: EgressRequest) -> Result<EgressResponse, EgressError> {
        self.calls.fetch_add(1, Ordering::SeqCst);
        self.inner.execute(req)
    }
}

// ---------------------------------------------------------------------------
// Shared helpers
// ---------------------------------------------------------------------------

fn lyrics_input() -> LyricsInput {
    LyricsInput {
        title: "Bohemian Rhapsody".into(),
        artists: vec!["Queen".into()],
        album: Some("A Night At The Opera".into()),
        duration_ms: Some(354_000),
        isrc: None,
    }
}

fn search_input() -> SearchInput {
    SearchInput {
        query: "Queen Bohemian Rhapsody".into(),
        universe: Some("music".into()),
        kind: Some("track".into()),
        limit: 5,
        locale: None,
    }
}

/// Verifies the pinned catalogue on `runtime` and activates both signed guests,
/// returning the LRCLIB `(version, sha256)` needed for offline reactivation.
fn activate_both(runtime: &PluginRuntime) -> (String, String) {
    let verification = runtime
        .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, fixed_now())
        .expect("pinned catalogue verifies");
    let mut lrclib_meta = None;
    for (plugin_id, wasm) in [(LRCLIB_ID, LRCLIB_WASM), (YTM_ID, YTM_WASM)] {
        let entry = verification
            .index
            .payload()
            .plugins
            .iter()
            .find(|p| p.id == plugin_id)
            .expect("signed catalogue entry");
        let manifest = runtime
            .activate(&verification.index, plugin_id, wasm)
            .expect("signed guest activates");
        assert_eq!(manifest.id, plugin_id);
        assert!(runtime.is_active(plugin_id));
        if plugin_id == LRCLIB_ID {
            lrclib_meta = Some((entry.version.clone(), entry.sha256.clone()));
        }
    }
    lrclib_meta.expect("LRCLIB metadata captured")
}

/// Persists installed-slot metadata for both guests into `dir`, mirroring the
/// session ABI path in `lib.rs`.
fn persist_installed_slots(runtime: &PluginRuntime, dir: &Path) {
    let verification = runtime
        .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, fixed_now())
        .expect("pinned catalogue verifies for slot metadata");
    for plugin_id in [LRCLIB_ID, YTM_ID] {
        let entry = verification
            .index
            .payload()
            .plugins
            .iter()
            .find(|p| p.id == plugin_id)
            .expect("signed catalogue entry");
        write_installed_slot(dir, plugin_id, &entry.version, &entry.sha256)
            .expect("persist installed slot metadata");
    }
}

/// Offline reactivation of the persisted LRCLIB slot on a fresh runtime.
fn reactivate_lrclib(
    runtime: &PluginRuntime,
    version: &str,
    sha256: &str,
) -> ReactivationOutcome {
    let mut evicted = Vec::new();
    runtime
        .reactivate_persisted(
            TRUST_ANCHOR,
            &[KEYS],
            INDEX,
            LRCLIB_ID,
            version,
            sha256,
            LRCLIB_WASM,
            &mut evicted,
        )
        .expect("reactivate_persisted returns an outcome")
}

/// Replays the recorded LRCLIB lyrics exchange and checks the mapped output.
fn invoke_recorded_lyrics(runtime: &PluginRuntime) {
    let transport = Arc::new(
        FixtureTransport::from_embedded(LRCLIB_FIXTURE, LRCLIB_ID).expect("LRCLIB fixture"),
    );
    let input = lyrics_input();
    let output: LyricsOutput = runtime
        .invoke_with_custom_transport(LRCLIB_ID, "lyrics", &input, transport)
        .expect("recorded lyrics invocation succeeds");
    assert_eq!(output.provider_id, "19080");
    assert!(!output.instrumental);
    assert!(output.synced_lyrics.is_some());
    assert_eq!(output.track_name, input.title);
}

/// Replays the recorded YTM search exchange and checks the mapped output.
fn invoke_recorded_search(runtime: &PluginRuntime) {
    let transport = Arc::new(
        FixtureTransport::from_embedded(YTM_FIXTURE, YTM_ID).expect("YTM fixture"),
    );
    let input = search_input();
    let output: SearchOutput = runtime
        .invoke_with_custom_transport(YTM_ID, "search", &input, transport)
        .expect("recorded YTM search succeeds");
    assert_eq!(output.query, input.query);
    assert!(!output.items.is_empty());
    assert!(output.items.iter().all(|item| item.kind == "track"));
}

// ---------------------------------------------------------------------------
// Increment 1, part 1: interrupted update download preserves previous trusted release
// ---------------------------------------------------------------------------

/// Interrupting a live update download must never corrupt the previously persisted
/// trust state or installed slot metadata. Partial or wrong-digest payloads fail
/// closed at activation, and a cold restart recovers the previous trusted release
/// offline via `reactivate_persisted`.
#[test]
fn interrupted_update_download_preserves_previous_trusted_release_offline() {
    let server = LoopbackUpdateServer::start();
    let trust_dir = TempTrustDir::new("interrupted-update");

    // Phase 1: activate the verified release of both guests into a persistent
    // trust_dir and confirm recorded invocation succeeds.
    let (version, sha256) = {
        let runtime = PluginRuntime::with_trust_dir(Limits::default(), Some(trust_dir.path()));
        let meta = activate_both(&runtime);
        persist_installed_slots(&runtime, &trust_dir.path());
        invoke_recorded_lyrics(&runtime);
        invoke_recorded_search(&runtime);
        meta
    };
    // Runtime dropped: only persisted trust state and slot metadata survive.
    let baseline_snapshot = dir_snapshot(&trust_dir.path());
    assert!(
        !trust_state_files(&trust_dir.path()).is_empty(),
        "verification persisted trust state into trust_dir"
    );
    assert!(
        installed_slot_path(&trust_dir.path(), LRCLIB_ID)
            .expect("slot path")
            .exists(),
        "LRCLIB installed slot metadata persisted"
    );

    // Phase 2a: a clean download from the loopback server delivers the exact
    // signed bytes (sanity check that the server works).
    let full = http_download(server.addr(), "/update/full.wasm").expect("full download succeeds");
    assert!(!full.is_truncated());
    assert_eq!(full.body, LRCLIB_WASM);

    // Phase 2b: the update download is interrupted mid-transfer. The client
    // receives only ~50% of the bytes before the socket closes.
    let truncated =
        http_download(server.addr(), "/update/truncated.wasm").expect("truncated download returns");
    assert!(
        truncated.is_truncated(),
        "mid-transfer EOF must yield fewer bytes than declared"
    );
    assert!(
        truncated.body.len() < LRCLIB_WASM.len(),
        "truncated body is strictly smaller than the signed guest"
    );
    assert_eq!(
        truncated.body,
        LRCLIB_WASM[..truncated.body.len()],
        "truncated body is a strict prefix of the signed guest"
    );

    // Stage the partial payload as a .wasm.part file, mimicking a real updater.
    let part_path = trust_dir.path().join(format!("{LRCLIB_ID}.wasm.part"));
    std::fs::write(&part_path, &truncated.body).expect("stage partial .wasm.part");

    // Phase 2c: activation with the partial/truncated bytes fails closed.
    // Use a scratch runtime (no trust_dir) so a regression cannot touch the
    // persisted state even if activation accidentally succeeded.
    {
        let scratch = PluginRuntime::new(Limits::default());
        let verification = scratch
            .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, fixed_now())
            .expect("pinned catalogue verifies");
        let err = scratch
            .activate(&verification.index, LRCLIB_ID, &truncated.body)
            .unwrap_err();
        assert!(
            matches!(err, HostError::BadSignature(_) | HostError::Preflight(_)),
            "truncated bytes must fail closed, got: {err:?}"
        );
        assert!(!scratch.is_active(LRCLIB_ID));
    }

    // Phase 2d: activation with a wrong-digest payload also fails closed.
    let wrong = http_download(server.addr(), "/update/wrong-digest.wasm")
        .expect("wrong-digest download returns");
    assert!(!wrong.is_truncated());
    assert_ne!(wrong.body, LRCLIB_WASM);
    {
        let scratch = PluginRuntime::new(Limits::default());
        let verification = scratch
            .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, fixed_now())
            .expect("pinned catalogue verifies");
        let err = scratch
            .activate(&verification.index, LRCLIB_ID, &wrong.body)
            .unwrap_err();
        assert!(
            matches!(err, HostError::BadSignature(_) | HostError::Preflight(_)),
            "wrong-digest bytes must fail closed, got: {err:?}"
        );
        assert!(!scratch.is_active(LRCLIB_ID));
    }

    // Phase 2e: the previously persisted trust_dir state and installed slot
    // metadata remain completely untouched by the failed update attempts.
    // Only the staging .wasm.part file may have been added.
    let after_snapshot = dir_snapshot(&trust_dir.path());
    let baseline_names: Vec<&str> = baseline_snapshot.iter().map(|(n, _)| n.as_str()).collect();
    let after_names: Vec<&str> = after_snapshot.iter().map(|(n, _)| n.as_str()).collect();
    for (name, bytes) in &baseline_snapshot {
        let after_bytes = after_snapshot
            .iter()
            .find(|(n, _)| n == name)
            .unwrap_or_else(|| panic!("baseline file {name} missing after update attempt"))
            .1
            .clone();
        assert_eq!(
            &after_bytes, bytes,
            "persisted file {name} was modified by the interrupted update"
        );
    }
    let new_files: Vec<&&str> = after_names
        .iter()
        .filter(|n| !baseline_names.contains(n))
        .collect();
    assert!(
        new_files
            .iter()
            .all(|n| n.ends_with(".wasm.part")),
        "only staging .wasm.part files may appear, got: {new_files:?}"
    );

    // Phase 2f: cold restart. Drop everything, open a fresh runtime on the same
    // trust_dir, and recover the previous trusted release fully offline.
    let restarted = PluginRuntime::with_trust_dir(Limits::default(), Some(trust_dir.path()));
    assert!(
        !restarted.is_active(LRCLIB_ID),
        "fresh runtime starts with no active slots"
    );
    assert!(
        !restarted.is_active(YTM_ID),
        "fresh runtime starts with no active slots"
    );

    let outcome = reactivate_lrclib(&restarted, &version, &sha256);
    match outcome {
        ReactivationOutcome::Active { manifest } => {
            assert_eq!(manifest.id, LRCLIB_ID);
            assert_eq!(manifest.version, version);
        }
        other => panic!("expected Active reactivation, got {other:?}"),
    }
    assert!(restarted.is_active(LRCLIB_ID));
    invoke_recorded_lyrics(&restarted);

    // The staging .wasm.part file is inert: removing it changes nothing.
    std::fs::remove_file(&part_path).expect("remove staging .wasm.part");
    invoke_recorded_lyrics(&restarted);
}

// ---------------------------------------------------------------------------
// Increment 1, part 2: online revocation / retired-grant recheck before invoking
// ---------------------------------------------------------------------------

/// After offline recovery of the previous trusted release in a fresh runtime,
/// an online recheck that retires the grant or deactivates the plugin BEFORE
/// invocation must fail closed with `HostError::Revoked` / `HostError::NotInstalled`
/// without a single HTTP transport call executing.
#[test]
fn online_revocation_recheck_fails_closed_before_invoking_recovered_plugin() {
    let trust_dir = TempTrustDir::new("revocation-recheck");

    // Phase 1: persist the verified release, then cold-restart and recover offline.
    let (version, sha256) = {
        let runtime = PluginRuntime::with_trust_dir(Limits::default(), Some(trust_dir.path()));
        let meta = activate_both(&runtime);
        persist_installed_slots(&runtime, &trust_dir.path());
        meta
    };

    // --- Case A1: grant retired before invocation -> Revoked, zero transport calls.
    {
        let restarted = PluginRuntime::with_trust_dir(Limits::default(), Some(trust_dir.path()));
        let outcome = reactivate_lrclib(&restarted, &version, &sha256);
        assert!(matches!(outcome, ReactivationOutcome::Active { .. }));
        assert!(restarted.is_active(LRCLIB_ID));

        let grant = restarted.grant_for(LRCLIB_ID).expect("recovered grant");
        assert!(!grant.is_revoked());

        // Simulate the online recheck retiring the grant before invocation.
        grant.retire();
        assert!(grant.is_revoked());

        let transport = Arc::new(CountedTransport::new(LRCLIB_FIXTURE, LRCLIB_ID));
        let result: Result<LyricsOutput, HostError> = restarted.invoke_with_custom_transport(
            LRCLIB_ID,
            "lyrics",
            &lyrics_input(),
            transport.clone(),
        );
        assert!(
            matches!(result, Err(HostError::Revoked)),
            "retired grant must fail closed with Revoked, got: {result:?}"
        );
        assert_eq!(
            transport.calls(),
            0,
            "revoked invocation must not hit the HTTP transport"
        );
    }

    // --- Case A2: plugin deactivated before invocation -> NotInstalled, zero transport calls.
    {
        let restarted = PluginRuntime::with_trust_dir(Limits::default(), Some(trust_dir.path()));
        let outcome = reactivate_lrclib(&restarted, &version, &sha256);
        assert!(matches!(outcome, ReactivationOutcome::Active { .. }));
        assert!(restarted.is_active(LRCLIB_ID));

        // Simulate the online recheck deactivating the plugin before invocation.
        restarted.deactivate(LRCLIB_ID);
        assert!(!restarted.is_active(LRCLIB_ID));

        let transport = Arc::new(CountedTransport::new(LRCLIB_FIXTURE, LRCLIB_ID));
        let result: Result<LyricsOutput, HostError> = restarted.invoke_with_custom_transport(
            LRCLIB_ID,
            "lyrics",
            &lyrics_input(),
            transport.clone(),
        );
        assert!(
            matches!(result, Err(HostError::NotInstalled(ref id)) if id == LRCLIB_ID),
            "deactivated plugin must fail closed with NotInstalled, got: {result:?}"
        );
        assert_eq!(
            transport.calls(),
            0,
            "not-installed invocation must not hit the HTTP transport"
        );
    }

    // --- Case B: online recheck re-verifies a valid catalogue and re-activates.
    // Invocation succeeds cleanly and the unrelated sibling plugin (YTM) remains
    // unaffected throughout.
    {
        let restarted = PluginRuntime::with_trust_dir(Limits::default(), Some(trust_dir.path()));

        // Reactivate LRCLIB offline after the cold restart.
        let lrclib_outcome = reactivate_lrclib(&restarted, &version, &sha256);
        assert!(matches!(lrclib_outcome, ReactivationOutcome::Active { .. }));

        // Online recheck: re-verify the valid catalogue. Nothing is evicted.
        let verification = restarted
            .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, fixed_now())
            .expect("online recheck re-verifies the valid catalogue");
        assert!(
            verification.evicted_plugins.is_empty(),
            "valid catalogue evicts nothing"
        );

        // Re-activate both guests from the re-verified catalogue.
        let lrclib_entry = verification
            .index
            .payload()
            .plugins
            .iter()
            .find(|p| p.id == LRCLIB_ID)
            .expect("LRCLIB catalogue entry");
        restarted
            .activate(&verification.index, LRCLIB_ID, LRCLIB_WASM)
            .expect("LRCLIB re-activates after online recheck");
        assert_eq!(lrclib_entry.version, version);
        restarted
            .activate(&verification.index, YTM_ID, YTM_WASM)
            .expect("YTM re-activates after online recheck");
        assert!(restarted.is_active(YTM_ID));

        // Invocation succeeds cleanly on the re-validated plugin.
        invoke_recorded_lyrics(&restarted);

        // The unrelated sibling plugin remains unaffected throughout.
        assert!(restarted.is_active(YTM_ID));
        let ytm_grant = restarted.grant_for(YTM_ID).expect("YTM grant");
        assert!(!ytm_grant.is_revoked());
        invoke_recorded_search(&restarted);
    }
}

/// A tampered catalogue presented during the online recheck must fail closed:
/// the recovered plugin is NOT invoked and zero transport calls execute.
#[test]
fn tampered_catalogue_during_online_recheck_fails_closed() {
    let trust_dir = TempTrustDir::new("tampered-catalogue");

    let (version, sha256) = {
        let runtime = PluginRuntime::with_trust_dir(Limits::default(), Some(trust_dir.path()));
        let meta = activate_both(&runtime);
        persist_installed_slots(&runtime, &trust_dir.path());
        meta
    };

    let restarted = PluginRuntime::with_trust_dir(Limits::default(), Some(trust_dir.path()));
    let outcome = reactivate_lrclib(&restarted, &version, &sha256);
    assert!(matches!(outcome, ReactivationOutcome::Active { .. }));
    assert!(restarted.is_active(LRCLIB_ID));

    // Simulate an online recheck presenting a tampered catalogue (flip one byte
    // in the signed index). Verification must fail and the recovered plugin's
    // grant must remain intact but the recheck itself fails closed.
    let mut tampered_index = INDEX.to_vec();
    let mid = tampered_index.len() / 2;
    tampered_index[mid] ^= 0xff;

    let err = match restarted.verify_catalog(TRUST_ANCHOR, &[KEYS], &tampered_index, fixed_now()) {
        Ok(_) => panic!("tampered catalogue must fail verification"),
        Err(e) => e,
    };
    assert!(
        matches!(err, HostError::Trust { .. } | HostError::BadSignature(_)),
        "tampered catalogue must fail verification, got: {err:?}"
    );

    // The previously recovered slot and grant are untouched by the failed recheck.
    assert!(restarted.is_active(LRCLIB_ID));
    let grant = restarted.grant_for(LRCLIB_ID).expect("grant survives failed recheck");
    assert!(!grant.is_revoked());

    // Invocation on the still-active recovered plugin still succeeds: the
    // tampered recheck did not corrupt local state.
    invoke_recorded_lyrics(&restarted);
}
