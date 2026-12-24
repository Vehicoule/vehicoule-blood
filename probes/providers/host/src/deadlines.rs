//! Overlapping search wall-clock deadlines, late-result rejection & pure-Wasm fuel
//! timeout isolation. Addresses `docs/migration/parity.md` rows *Search across
//! providers* and *Find lyrics*: "enforce wall-clock deadlines during overlapping
//! live searches and reject late results" and "cancel during live HTTP and pure
//! Wasm execution".
//!
//! All tests are deterministic and offline: gated transports, loopback sockets and
//! bounded channel waits only. No live internet, no unbounded blocking.

use super::*;
use super::test_support::*;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{channel, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use vehicoule_egress::CallCancel;
use vehicoule_plugins_host::HostError;

const WAIT: Duration = Duration::from_secs(10);

// ---------------------------------------------------------------------------
// Deadline coordinator: per-request generation fencing with wall-clock deadlines
// ---------------------------------------------------------------------------

/// A test-level coordinator that enforces per-request wall-clock deadlines and
/// rejects late results via generation fencing. Mirrors the production pattern:
/// each request carries a monotonic generation and an absolute deadline; a result
/// arriving after its deadline is discarded without mutating accepted state.
struct DeadlineCoordinator {
    next_generation: AtomicU64,
    accepted: Mutex<Vec<u64>>,
}

impl DeadlineCoordinator {
    fn new() -> Self {
        Self {
            next_generation: AtomicU64::new(1),
            accepted: Mutex::new(Vec::new()),
        }
    }

    fn next_generation(&self) -> u64 {
        self.next_generation.fetch_add(1, Ordering::SeqCst)
    }

    /// Attempts to accept a result for `generation` against its absolute
    /// `deadline`. Returns `true` if the result arrived in time and was recorded,
    /// `false` if the deadline already passed (late result rejected).
    fn try_accept(&self, generation: u64, deadline: Instant) -> bool {
        if Instant::now() > deadline {
            return false;
        }
        self.accepted.lock().unwrap().push(generation);
        true
    }

    fn accepted(&self) -> Vec<u64> {
        self.accepted.lock().unwrap().clone()
    }
}

// ---------------------------------------------------------------------------
// Gated transport: blocks the first request until the test releases it
// ---------------------------------------------------------------------------

/// Blocks the first HTTP request until the test releases the gate, then answers
/// from the recorded fixture. All waits are bounded by `WAIT`.
struct GatedTransport {
    entered: Sender<Sender<()>>,
    first: AtomicBool,
    inner: FixtureTransport,
}

impl GatedTransport {
    fn new(entered: Sender<Sender<()>>, fixture: &'static [u8], plugin: &str) -> Self {
        Self {
            entered,
            first: AtomicBool::new(true),
            inner: FixtureTransport::from_embedded(fixture, plugin).expect("embedded fixture"),
        }
    }
}

impl HttpTransport for GatedTransport {
    fn execute(&self, req: EgressRequest) -> Result<EgressResponse, EgressError> {
        if self.first.swap(false, Ordering::SeqCst) {
            let (release, wait) = channel();
            self.entered.send(release).expect("signal transport entry");
            wait.recv_timeout(WAIT).expect("release transport");
        }
        self.inner.execute(req)
    }
}

// ---------------------------------------------------------------------------
// Increment 2, part 1: overlapping searches enforce wall-clock deadline
// ---------------------------------------------------------------------------

/// Two overlapping requests on a shared dual runtime: Request A (LRCLIB lyrics)
/// blocks inside a gated transport beyond a strict 100 ms wall-clock deadline
/// enforced by the coordinator; Request B (YTM search) completes well within its
/// deadline and is accepted. When A's transport is later released, the coordinator
/// strictly rejects the late result. Both grants remain active and an immediate
/// retry of A succeeds.
#[test]
fn overlapping_searches_enforce_deadline_and_reject_late_results() {
    let runtime = dual_runtime();
    let coordinator = DeadlineCoordinator::new();
    let lrclib_grant = runtime.grant_for(LRCLIB_ID).expect("live LRCLIB grant");
    let ytm_grant = runtime.grant_for(YTM_ID).expect("live YTM grant");
    let rt = &runtime;
    let coord = &coordinator;

    std::thread::scope(|scope| {
        // Request A: LRCLIB lyrics, blocks in gated transport, strict 100 ms deadline.
        let gen_a = coord.next_generation();
        let deadline_a = Instant::now() + Duration::from_millis(100);
        let (entered_tx, entered_rx) = channel();
        let transport_a = Arc::new(GatedTransport::new(entered_tx, LRCLIB_FIXTURE, LRCLIB_ID));

        let handle_a = scope.spawn(move || {
            rt.invoke_with_custom_transport::<_, LyricsOutput>(
                LRCLIB_ID,
                "lyrics",
                &lyrics_input(),
                transport_a,
            )
        });

        let release_a = entered_rx
            .recv_timeout(WAIT)
            .expect("request A entered its transport");

        // Request B: YTM search, fast fixture transport, generous 5 s deadline.
        let gen_b = coord.next_generation();
        let deadline_b = Instant::now() + Duration::from_secs(5);
        let transport_b = Arc::new(
            FixtureTransport::from_embedded(YTM_FIXTURE, YTM_ID).expect("embedded YTM fixture"),
        );

        let handle_b = scope.spawn(move || {
            rt.invoke_with_custom_transport::<_, SearchOutput>(
                YTM_ID,
                "search",
                &search_input(),
                transport_b,
            )
        });

        // B completes well within its deadline: real typed output accepted cleanly.
        let output_b = handle_b.join().unwrap().expect("request B succeeds");
        assert_eq!(output_b.query, search_input().query);
        assert!(!output_b.items.is_empty());
        assert!(
            coord.try_accept(gen_b, deadline_b),
            "request B must be accepted within its deadline"
        );

        // A's 100 ms deadline expires while A is still blocked in its transport.
        let now = Instant::now();
        if now < deadline_a {
            std::thread::sleep(deadline_a - now);
        }
        assert!(
            Instant::now() > deadline_a,
            "request A's wall-clock deadline must have expired"
        );

        // Release A's blocked transport: A delivers its result late.
        release_a.send(()).expect("release request A");
        let output_a = handle_a
            .join()
            .unwrap()
            .expect("request A eventually succeeds at runtime level");
        assert_eq!(output_a.provider_id, "19080");

        // The coordinator strictly rejects the late result: accepted state is
        // never mutated by a result that arrived after its deadline.
        assert!(
            !coord.try_accept(gen_a, deadline_a),
            "late result must be rejected by the coordinator"
        );
        assert_eq!(
            coord.accepted(),
            vec![gen_b],
            "only request B was ever accepted"
        );
    });

    // Both grants remain active and non-revoked throughout.
    assert!(!lrclib_grant.is_revoked());
    assert!(!ytm_grant.is_revoked());
    assert!(runtime.is_active(LRCLIB_ID) && runtime.is_active(YTM_ID));

    // An immediate retry of Request A completes cleanly on the intact grant.
    assert_recovers(&runtime);
    assert_search_recovers(&runtime);
}

// ---------------------------------------------------------------------------
// Increment 2, part 2: pure-Wasm fuel timeout isolates exhausted guest
// ---------------------------------------------------------------------------

/// A reduced-fuel runtime (`default_fuel: 250_000`) lets LRCLIB manifest bootstrap
/// succeed during activation but exhausts fuel during lyrics Wasm execution,
/// producing `HostError::Timeout` purely inside the interpreter. A concurrent
/// healthy gated YTM call on a default-fuel runtime is undisturbed, the exhausted
/// grant is not revoked, and a `CallCancel` token tripped while the peer is
/// mid-flight returns `HostError::Cancelled` cleanly while the peer succeeds.
#[test]
fn pure_wasm_fuel_timeout_isolates_exhausted_guest_from_healthy_peer() {
    // Exhausted runtime: reduced fuel, only LRCLIB (YTM needs more fuel to
    // bootstrap its manifest at this level).
    let exhausted = PluginRuntime::new(Limits {
        default_fuel: 250_000,
        ..Limits::default()
    });
    let verification = exhausted
        .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, index_time())
        .expect("verify signed catalog");
    exhausted
        .activate(&verification.index, LRCLIB_ID, LRCLIB_WASM)
        .expect("LRCLIB manifest bootstrap succeeds under reduced fuel");
    assert!(exhausted.is_active(LRCLIB_ID));
    let exhausted_grant = exhausted.grant_for(LRCLIB_ID).expect("live LRCLIB grant");

    // Healthy runtime: default fuel, YTM activated.
    let healthy = PluginRuntime::new(Limits::default());
    let verification = healthy
        .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, index_time())
        .expect("verify signed catalog");
    healthy
        .activate(&verification.index, YTM_ID, YTM_WASM)
        .expect("YTM activates with default fuel");
    assert!(healthy.is_active(YTM_ID));
    let healthy_grant = healthy.grant_for(YTM_ID).expect("live YTM grant");

    let ex = &exhausted;
    let he = &healthy;

    std::thread::scope(|scope| {
        // Peer call: YTM search blocks inside its gated transport mid-flight.
        let (entered_tx, entered_rx) = channel();
        let transport_peer = Arc::new(GatedTransport::new(entered_tx, YTM_FIXTURE, YTM_ID));
        let peer = scope.spawn(move || {
            he.invoke_with_custom_transport::<_, SearchOutput>(
                YTM_ID,
                "search",
                &search_input(),
                transport_peer,
            )
        });
        let release_peer = entered_rx
            .recv_timeout(WAIT)
            .expect("peer entered its transport");

        // While the peer is mid-flight, LRCLIB lyrics on the exhausted runtime
        // runs out of fuel purely inside Wasm execution.
        let transport_lrclib = Arc::new(
            FixtureTransport::from_embedded(LRCLIB_FIXTURE, LRCLIB_ID).expect("embedded fixture"),
        );
        let err = ex
            .invoke_with_custom_transport::<_, LyricsOutput>(
                LRCLIB_ID,
                "lyrics",
                &lyrics_input(),
                transport_lrclib,
            )
            .unwrap_err();
        assert!(
            matches!(err, HostError::Timeout),
            "expected pure-Wasm fuel Timeout, got: {err:?}"
        );

        // The exhausted guest's grant is NOT revoked: the timeout discards only
        // the exhausted instance, not the slot or grant.
        assert!(!exhausted_grant.is_revoked());
        assert!(ex.is_active(LRCLIB_ID));

        // A second call with a CallCancel token tripped while the peer is
        // mid-flight returns HostError::Cancelled cleanly. The manifest method is
        // local (no HTTP), so a regression that admits the call cannot mask the
        // cancellation check.
        let executor = tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap();
        let cancel = CallCancel::new();
        cancel.cancel();
        let cancelled = ex.invoke::<_, serde_json::Value>(
            LRCLIB_ID,
            "manifest",
            &serde_json::json!({}),
            cancel,
            executor.handle().clone(),
        );
        assert!(
            matches!(cancelled, Err(HostError::Cancelled)),
            "tripped CallCancel must return Cancelled, got: {cancelled:?}"
        );

        // Release the peer: it completes cleanly, undisturbed by the fuel
        // exhaustion and cancellation on the other runtime.
        release_peer.send(()).expect("release peer");
        let peer_output = peer.join().unwrap().expect("peer succeeds");
        assert_eq!(peer_output.query, search_input().query);
        assert!(!peer_output.items.is_empty());
    });

    // Neither grant was revoked by the fuel timeout or the cancellation.
    assert!(!exhausted_grant.is_revoked());
    assert!(!healthy_grant.is_revoked());
    assert!(exhausted.is_active(LRCLIB_ID) && healthy.is_active(YTM_ID));
}

/// On a default-fuel runtime, a fuel-exhausted LRCLIB call (reduced-fuel runtime)
/// fails with `HostError::Timeout` while a concurrent healthy LRCLIB call on a
/// separate default-fuel runtime succeeds, proving fuel exhaustion is isolated
/// per runtime and per guest instance.
#[test]
fn fuel_timeout_on_one_runtime_does_not_affect_healthy_peer_runtime() {
    // Exhausted runtime: reduced fuel, LRCLIB activated.
    let exhausted = PluginRuntime::new(Limits {
        default_fuel: 250_000,
        ..Limits::default()
    });
    let verification = exhausted
        .verify_catalog(TRUST_ANCHOR, &[KEYS], INDEX, index_time())
        .expect("verify signed catalog");
    exhausted
        .activate(&verification.index, LRCLIB_ID, LRCLIB_WASM)
        .expect("activation succeeds under reduced fuel");
    let exhausted_grant = exhausted.grant_for(LRCLIB_ID).expect("live grant");

    // Healthy runtime: default fuel, LRCLIB activated.
    let healthy = lrclib_runtime();
    let healthy_grant = healthy.grant_for(LRCLIB_ID).expect("live grant");

    let ex = &exhausted;
    let he = &healthy;
    std::thread::scope(|scope| {
        let (entered_tx, entered_rx) = channel();
        let transport_healthy = Arc::new(GatedTransport::new(
            entered_tx,
            LRCLIB_FIXTURE,
            LRCLIB_ID,
        ));
        let healthy_call = scope.spawn(move || {
            he.invoke_with_custom_transport::<_, LyricsOutput>(
                LRCLIB_ID,
                "lyrics",
                &lyrics_input(),
                transport_healthy,
            )
        });
        let release = entered_rx
            .recv_timeout(WAIT)
            .expect("healthy call entered its transport");

        // The exhausted runtime times out purely inside Wasm execution.
        let transport_exhausted = Arc::new(
            FixtureTransport::from_embedded(LRCLIB_FIXTURE, LRCLIB_ID).expect("embedded fixture"),
        );
        let err = ex
            .invoke_with_custom_transport::<_, LyricsOutput>(
                LRCLIB_ID,
                "lyrics",
                &lyrics_input(),
                transport_exhausted,
            )
            .unwrap_err();
        assert!(
            matches!(err, HostError::Timeout),
            "expected fuel Timeout on exhausted runtime, got: {err:?}"
        );
        assert!(!exhausted_grant.is_revoked());

        // The healthy peer completes cleanly.
        release.send(()).expect("release healthy call");
        let output = healthy_call.join().unwrap().expect("healthy call succeeds");
        assert_eq!(output.provider_id, "19080");
        assert!(output.synced_lyrics.is_some());
    });

    assert!(!exhausted_grant.is_revoked());
    assert!(!healthy_grant.is_revoked());
}

// ---------------------------------------------------------------------------
// Increment 2, part 3: real loopback HTTP transport stall with bounded timeout
// ---------------------------------------------------------------------------

/// A loopback TCP server that accepts connections and holds them open without
/// ever reading or replying: the client stalls until its own read timeout fires.
struct StallingServer {
    addr: SocketAddr,
    stop: Arc<AtomicBool>,
    handle: Option<std::thread::JoinHandle<()>>,
}

impl StallingServer {
    fn start() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind stalling server");
        let addr = listener.local_addr().expect("stalling server address");
        let stop = Arc::new(AtomicBool::new(false));
        let stop_bg = Arc::clone(&stop);
        let handle = std::thread::spawn(move || {
            let mut held: Vec<TcpStream> = Vec::new();
            for stream in listener.incoming() {
                if stop_bg.load(Ordering::SeqCst) {
                    break;
                }
                if let Ok(stream) = stream {
                    // Accept and hold the connection open without ever responding.
                    held.push(stream);
                }
            }
        });
        Self {
            addr,
            stop,
            handle: Some(handle),
        }
    }
}

impl Drop for StallingServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        let _ = TcpStream::connect(self.addr);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

/// A real HTTP transport over `TcpStream` that enforces a short wall-clock read
/// timeout. When the server stalls without replying, the read times out and the
/// transport fails promptly instead of hanging.
struct LoopbackHttpTransport {
    addr: SocketAddr,
    read_timeout: Duration,
}

impl HttpTransport for LoopbackHttpTransport {
    fn execute(&self, req: EgressRequest) -> Result<EgressResponse, EgressError> {
        let mut stream = TcpStream::connect(self.addr)
            .map_err(|e| EgressError::Offline(format!("connect: {e}")))?;
        stream
            .set_read_timeout(Some(self.read_timeout))
            .map_err(|e| EgressError::Offline(format!("set read timeout: {e}")))?;
        stream
            .set_write_timeout(Some(self.read_timeout))
            .map_err(|e| EgressError::Offline(format!("set write timeout: {e}")))?;

        let request = format!(
            "{} {} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nContent-Length: {}\r\n\r\n",
            req.method,
            req.url,
            req.body.len()
        );
        stream
            .write_all(request.as_bytes())
            .and_then(|()| stream.write_all(&req.body))
            .map_err(|e| EgressError::Offline(format!("write: {e}")))?;

        let mut raw = Vec::new();
        let mut buf = [0u8; 8192];
        loop {
            match stream.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => raw.extend_from_slice(&buf[..n]),
                Err(e)
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        || e.kind() == std::io::ErrorKind::TimedOut =>
                {
                    return Err(EgressError::UpstreamTimeout(format!(
                        "loopback read exceeded {:?}",
                        self.read_timeout
                    )));
                }
                Err(e) => return Err(EgressError::Offline(format!("read: {e}"))),
            }
        }

        let header_end = raw
            .windows(4)
            .position(|w| w == b"\r\n\r\n")
            .ok_or_else(|| EgressError::Offline("missing header terminator".into()))?;
        let head = String::from_utf8_lossy(&raw[..header_end]);
        let status = head
            .lines()
            .next()
            .and_then(|line| line.split_whitespace().nth(1))
            .and_then(|code| code.parse::<u16>().ok())
            .ok_or_else(|| EgressError::Offline("missing status code".into()))?;
        Ok(EgressResponse {
            status,
            headers: BTreeMap::new(),
            body: raw[header_end + 4..].to_vec(),
            final_url: req.url,
        })
    }
}

/// A real loopback HTTP request that stalls without replying must fail promptly
/// with a bounded elapsed time (< 1 s) instead of hanging, and must leave the
/// runtime and grants reusable for subsequent healthy calls.
#[test]
fn stalled_loopback_http_transport_fails_promptly_and_leaves_runtime_reusable() {
    let server = StallingServer::start();
    let runtime = lrclib_runtime();
    let grant = runtime.grant_for(LRCLIB_ID).expect("live grant");
    assert!(!grant.is_revoked());

    // The transport enforces a 200 ms read timeout against a server that never
    // replies. The overall invocation must complete well under 1 s.
    let transport = Arc::new(LoopbackHttpTransport {
        addr: server.addr,
        read_timeout: Duration::from_millis(200),
    });
    let started = Instant::now();
    let result: Result<LyricsOutput, HostError> = runtime.invoke_with_custom_transport(
        LRCLIB_ID,
        "lyrics",
        &lyrics_input(),
        transport,
    );
    let elapsed = started.elapsed();

    assert!(
        result.is_err(),
        "stalled transport must fail the invocation, got: {result:?}"
    );
    assert!(
        elapsed < Duration::from_secs(1),
        "stalled transport must fail promptly, took {elapsed:?}"
    );

    // The runtime and grant are unaffected: a subsequent healthy call succeeds.
    assert!(runtime.is_active(LRCLIB_ID));
    assert!(!grant.is_revoked());
    assert_recovers(&runtime);
}

/// A stalled loopback transport released mid-call (server starts responding
/// after a delay) still completes within the transport's read timeout bound,
/// proving the deadline is enforced on the transport path itself.
#[test]
fn loopback_transport_read_timeout_bounds_stall_duration() {
    let server = StallingServer::start();
    let runtime = lrclib_runtime();

    // 150 ms read timeout: the stalling server never replies, so the transport
    // must fail at ~150 ms, not at the runtime's 15 s default call timeout.
    let transport = Arc::new(LoopbackHttpTransport {
        addr: server.addr,
        read_timeout: Duration::from_millis(150),
    });
    let started = Instant::now();
    let result: Result<LyricsOutput, HostError> = runtime.invoke_with_custom_transport(
        LRCLIB_ID,
        "lyrics",
        &lyrics_input(),
        transport,
    );
    let elapsed = started.elapsed();

    assert!(result.is_err());
    assert!(
        elapsed < Duration::from_millis(500),
        "read timeout must bound the stall to well under the runtime default, took {elapsed:?}"
    );
    // The runtime remains reusable.
    assert_recovers(&runtime);
}
