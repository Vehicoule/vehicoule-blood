//! Blood side: the API v1 wire command path over the bridge cdylib C ABI.
//!
//! Drives `vc_wire_open`/`vc_wire_send`/`vc_wire_read`/`vc_wire_close` from
//! probes/bridge (payload.blood), which dispatch each JSON command through
//! app.WireSession into the real vehicoule.Sessions queue. Handles are
//! thread-pinned, so every call happens on this thread after
//! `blood_thread_enter`.

use std::time::{Duration, Instant};

use libloading::Library;
use serde_json::{json, Value};

use crate::sequence::{report_json, run_sequence, QueueBackend};

const WIRE_RESPONSE_CAP: usize = 65536;
const PAGE_LIMIT: u64 = 128; // app.MAX_BROWSE_PAGE

type EnterFn = unsafe extern "C" fn() -> i32;
type LeaveFn = unsafe extern "C" fn();
type TrapFn = unsafe extern "C" fn() -> i32;
type OpenFn = unsafe extern "C" fn(u64) -> u64;
type SendFn = unsafe extern "C" fn(u64, *const u8, usize) -> i32;
type ReadFn = unsafe extern "C" fn(u64, *mut u8, usize) -> u64;
type CloseFn = unsafe extern "C" fn(u64) -> bool;

struct Api {
    _lib: Library,
    enter: EnterFn,
    leave: LeaveFn,
    trap: TrapFn,
    open: OpenFn,
    send: SendFn,
    read: ReadFn,
    close: CloseFn,
}

impl Api {
    unsafe fn load(path: &str) -> Result<Self, String> {
        let lib = Library::new(path).map_err(|e| format!("dlopen {path}: {e}"))?;
        macro_rules! sym {
            ($name:literal, $ty:ty) => {{
                let s: libloading::Symbol<$ty> = lib.get($name).map_err(|e| {
                    format!("missing symbol {}: {e}", String::from_utf8_lossy($name))
                })?;
                *s
            }};
        }
        Ok(Api {
            enter: sym!(b"blood_thread_enter", EnterFn),
            leave: sym!(b"blood_thread_leave", LeaveFn),
            trap: sym!(b"blood_last_trap_code", TrapFn),
            open: sym!(b"vc_wire_open", OpenFn),
            send: sym!(b"vc_wire_send", SendFn),
            read: sym!(b"vc_wire_read", ReadFn),
            close: sym!(b"vc_wire_close", CloseFn),
            _lib: lib,
        })
    }
}

struct WireClient {
    api: *const Api,
    handle: u64,
    session: u64,
    next_id: u64,
    client: Option<Value>,
    buf: Vec<u8>,
}

impl WireClient {
    /// Open a fresh wire session and complete the hello/attach handshake.
    unsafe fn open(api: &Api, session: u64) -> Result<Self, String> {
        if (api.enter)() != 0 {
            return Err("blood_thread_enter failed".into());
        }
        let handle = (api.open)(session);
        if handle == 0 {
            (api.leave)();
            return Err("vc_wire_open returned 0".into());
        }
        let mut client = WireClient {
            api: api,
            handle,
            session,
            next_id: 0,
            client: None,
            buf: vec![0u8; WIRE_RESPONSE_CAP],
        };
        client.command("hello", json!({}), false)?;
        let (replies, _) = client.command("attach", json!({}), false)?;
        let attached = replies
            .first()
            .and_then(|r| r.get("value"))
            .and_then(|v| v.get("client"))
            .cloned()
            .ok_or_else(|| format!("attach reply missing client: {replies:?}"))?;
        client.client = Some(attached);
        Ok(client)
    }

    fn trap_check(&self) -> Result<(), String> {
        let code = unsafe { ((*(self.api)).trap)() };
        if code != 0 {
            return Err(format!("blood trap code {code}"));
        }
        Ok(())
    }

    /// Send one command envelope and read its reply array. Returns the replies
    /// and the full round-trip latency (send + read).
    fn command(&mut self, op: &str, args: Value, with_client: bool) -> Result<(Vec<Value>, Duration), String> {
        self.next_id += 1;
        let mut envelope = json!({
            "v": 1,
            "kind": "command",
            "id": self.next_id.to_string(),
            "session": self.session.to_string(),
            "op": op,
            "args": args,
        });
        if with_client {
            envelope["client"] = self.client.clone().unwrap_or(Value::Null);
        }
        let bytes = serde_json::to_vec(&envelope).map_err(|e| e.to_string())?;
        if bytes.len() > 4096 {
            return Err(format!("command too large: {} bytes", bytes.len()));
        }
        let api = unsafe { &*self.api };
        let start = Instant::now();
        let rc = unsafe { (api.send)(self.handle, bytes.as_ptr(), bytes.len()) };
        if rc != 1 {
            return Err(format!("vc_wire_send {op} returned {rc}"));
        }
        self.trap_check()?;
        let n = unsafe { (api.read)(self.handle, self.buf.as_mut_ptr(), self.buf.len()) } as usize;
        self.trap_check()?;
        let elapsed = start.elapsed();
        if n == 0 || n > WIRE_RESPONSE_CAP {
            return Err(format!("vc_wire_read {op} returned {n}"));
        }
        let replies: Vec<Value> = serde_json::from_slice(&self.buf[..n])
            .map_err(|e| format!("bad reply JSON for {op}: {e}"))?;
        Ok((replies, elapsed))
    }

    fn applied(&self, op: &str, replies: &[Value]) -> Result<(), String> {
        let status = replies
            .first()
            .and_then(|r| r.get("status"))
            .and_then(|s| s.as_str())
            .unwrap_or("");
        if status == "applied" {
            Ok(())
        } else {
            Err(format!("{op} not applied: {replies:?}"))
        }
    }

    fn close(&mut self) {
        unsafe {
            let api = &*self.api;
            (api.close)(self.handle);
            (api.leave)();
        }
        self.handle = 0;
    }
}

impl Drop for WireClient {
    fn drop(&mut self) {
        if self.handle != 0 {
            self.close();
        }
    }
}

struct BloodBackend {
    client: WireClient,
}

#[allow(async_fn_in_trait)]
impl QueueBackend for BloodBackend {
    async fn enqueue(&mut self, track_id: u64) -> Result<(u64, Duration), String> {
        let (replies, elapsed) = self
            .client
            .command("queue.enqueue", json!({"track_id": track_id.to_string()}), true)?;
        self.client.applied("queue.enqueue", &replies)?;
        let serial = replies
            .first()
            .and_then(|r| r.get("change"))
            .and_then(|c| c.get("entry"))
            .and_then(|e| e.get("serial"))
            .and_then(|s| s.as_str())
            .and_then(|s| s.parse::<u64>().ok())
            .ok_or_else(|| format!("enqueue reply missing entry serial: {replies:?}"))?;
        Ok((serial, elapsed))
    }

    async fn remove(&mut self, entry: u64) -> Result<Duration, String> {
        let (replies, elapsed) = self.client.command(
            "queue.remove",
            json!({"entry": {"session": self.client.session.to_string(), "serial": entry.to_string()}}),
            true,
        )?;
        self.client.applied("queue.remove", &replies)?;
        Ok(elapsed)
    }

    async fn move_to_end(&mut self, entry: u64) -> Result<Duration, String> {
        let (replies, elapsed) = self.client.command(
            "queue.move",
            json!({"entry": {"session": self.client.session.to_string(), "serial": entry.to_string()}, "before": Value::Null}),
            true,
        )?;
        self.client.applied("queue.move", &replies)?;
        Ok(elapsed)
    }

    async fn set_shuffle(&mut self, on: bool) -> Result<Duration, String> {
        let (replies, elapsed) = self
            .client
            .command("queue.mode", json!({"shuffle": on}), true)?;
        self.client.applied("queue.mode", &replies)?;
        Ok(elapsed)
    }

    async fn set_repeat_all(&mut self) -> Result<Duration, String> {
        let (replies, elapsed) = self
            .client
            .command("queue.mode", json!({"repeat": "all"}), true)?;
        self.client.applied("queue.mode", &replies)?;
        Ok(elapsed)
    }

    async fn set_repeat_off(&mut self) -> Result<Duration, String> {
        let (replies, elapsed) = self
            .client
            .command("queue.mode", json!({"repeat": "off"}), true)?;
        self.client.applied("queue.mode", &replies)?;
        Ok(elapsed)
    }

    async fn read_order(&mut self) -> Result<(Vec<u64>, Vec<Duration>, Duration), String> {
        let mut ids = Vec::new();
        let mut samples = Vec::new();
        let wall_start = Instant::now();
        let mut start = 0u64;
        loop {
            let (replies, elapsed) = self.client.command(
                "queue.page",
                json!({"start": start.to_string(), "limit": PAGE_LIMIT.to_string()}),
                true,
            )?;
            samples.push(elapsed);
            self.client.applied("queue.page", &replies)?;
            let value = replies
                .first()
                .and_then(|r| r.get("value"))
                .ok_or_else(|| format!("queue.page reply missing value: {replies:?}"))?;
            let rows = value
                .get("rows")
                .and_then(|r| r.as_array())
                .ok_or_else(|| format!("queue.page reply missing rows: {value:?}"))?;
            for row in rows {
                let track = row
                    .get("track_id")
                    .and_then(|t| t.as_str())
                    .and_then(|t| t.parse::<u64>().ok())
                    .ok_or_else(|| format!("queue.page row missing track_id: {row:?}"))?;
                ids.push(track);
            }
            let has_more = value
                .get("has_more")
                .and_then(|h| h.as_bool())
                .unwrap_or(false);
            if !has_more || rows.is_empty() {
                break;
            }
            start += rows.len() as u64;
        }
        Ok((ids, samples, wall_start.elapsed()))
    }
}

/// In-process warmup on a separate wire session so the measured session
/// starts empty with fresh serials.
async fn warmup(api: &Api) -> Result<(), String> {
    let client = unsafe { WireClient::open(api, 9001) }?;
    let mut backend = BloodBackend { client };
    for track_id in 1..=32u64 {
        backend.enqueue(track_id).await?;
    }
    for entry in 1..=8u64 {
        backend.remove(entry).await?;
    }
    backend.set_shuffle(true).await?;
    backend.set_shuffle(false).await?;
    backend.set_repeat_all().await?;
    backend.set_repeat_off().await?;
    backend.read_order().await?;
    backend.client.close();
    Ok(())
}

pub async fn run(dylib: &str, size: u64, moves: u64, cycles: u64) -> Result<String, String> {
    let api = unsafe { Api::load(dylib)? };
    warmup(&api).await?;
    let client = unsafe { WireClient::open(&api, 9002)? };
    let mut backend = BloodBackend { client };
    let result = run_sequence(&mut backend, size, moves, cycles).await?;
    backend.client.close();
    if result.verify != "ok" {
        return Err(format!("verification failed: {}", result.verify));
    }
    Ok(report_json("blood", size, &result))
}
