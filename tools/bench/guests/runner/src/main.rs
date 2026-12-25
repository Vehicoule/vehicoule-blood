//! Matched offline recorded-fixture benchmark for Vehicoule Wasm guests.
//!
//! Runs the same recorded-fixture metadata workload against Blood-built and
//! Rust-built guest modules on the same wasmi engine, host ABI and host
//! limits, and reports module size, latency, fuel and memory resource use,
//! plus output validation and cross-guest comparison.
//!
//! The host ABI, exchange matching (first-match-wins, reusable exchanges,
//! 404 on no match) and host limits mirror the reference conformance runner
//! (`vehicoule-plugins/conformance/runner`) and the error-path runner
//! (`vehicoule-plugins-blood/conformance/runner`): 8 MiB module cap, 256
//! memory pages, 16,384 funcref table elements, 250,000,000 fuel per
//! invocation, 12 host HTTP calls per invocation, 8 MiB live host blocks and
//! 2 MiB per HTTP response body. No real network I/O ever happens: every
//! `http_request` is answered from the recorded fixture exchanges.
//!
//! Usage:
//!   vehicule-guest-bench run --spec SPEC.json --guest LABEL --out REPORT.json [--iterations N]
//!   vehicule-guest-bench merge --out FINAL.json [--rss LABEL=BYTES]... REPORT.json...
//!
//! Exit codes: 0 = ok, 1 = validation failures (merge), 2 = usage / IO /
//! preflight error.

use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Instant;

use serde::{Deserialize, Serialize};
use serde_json::Value;
use wasmi::{Caller, Config, Engine, Linker, Module, Store};
use wasmparser::{
    AbstractHeapType, ExternalKind, HeapType, Parser, Payload, TypeRef, ValType, Validator,
    WasmFeatures,
};

// ---------------------------------------------------------------------------
// Host limits (pinned by the Vehicoule host contract; same as both runners)
// ---------------------------------------------------------------------------

const MAX_MODULE_BYTES: usize = 8 * 1024 * 1024; // 8 MiB
const MAX_MEMORY_PAGES: u64 = 256; // 256 * 64 KiB = 16 MiB linear memory
const MAX_FUNCREF_TABLE_ELEMENTS: u64 = 16_384;
const MAX_HTTP_CALLS_PER_INVOCATION: usize = 12;
const MAX_HOST_ALLOC_BYTES: usize = 8 * 1024 * 1024; // 8 MiB live host blocks
const MAX_HTTP_RESPONSE_BYTES: usize = 2 * 1024 * 1024; // 2 MiB per response body
const MAX_CAPTURED_LOGS: usize = 64;

const HOST_MODULE: &str = "extism:host/env";

/// The full `extism:host/env` function surface a plugin may import.
const ALLOWED_HOST_FUNCTIONS: &[&str] = &[
    "alloc",
    "free",
    "length",
    "length_unsafe",
    "load_u8",
    "load_u64",
    "store_u8",
    "store_u64",
    "input_length",
    "input_load_u8",
    "input_load_u64",
    "output_set",
    "error_set",
    "http_request",
    "http_status_code",
    "http_headers",
    "log_warn",
    "log_info",
    "log_debug",
    "log_error",
    "log_trace",
];

// ---------------------------------------------------------------------------
// Benchmark spec model (workload.json, specVersion 1)
// ---------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct SpecFile {
    spec_version: u32,
    fuel_per_invocation: u64,
    iterations: u64,
    guests: Vec<GuestSpec>,
    operations: Vec<OperationSpec>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct GuestSpec {
    label: String,
    plugin_id: String,
    /// Wasm path, relative to the spec file's directory.
    wasm: String,
    /// Recorded-fixture path, relative to the spec file's directory.
    fixtures: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct OperationSpec {
    id: String,
    plugin_id: String,
    /// The exact InvokeRequest envelope sent to the guest.
    request: Value,
    allow_network: bool,
    expect: ExpectSpec,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct ExpectSpec {
    ok: bool,
    #[serde(default)]
    error_code: Option<String>,
    #[serde(default)]
    result_fields: Vec<String>,
    #[serde(default)]
    result_subset: Option<Value>,
    #[serde(default)]
    min_items: BTreeMap<String, u64>,
}

// ---------------------------------------------------------------------------
// Recorded fixture model (conformance/fixtures/*/recorded.json)
// ---------------------------------------------------------------------------

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct RecordedFile {
    #[allow(dead_code)]
    plugin_id: String,
    #[allow(dead_code)]
    recorded_at: String,
    exchanges: Vec<RecordedExchange>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct RecordedExchange {
    #[serde(default = "default_method")]
    method: String,
    url: String,
    #[serde(default)]
    body_contains: Vec<String>,
    #[serde(default = "default_status")]
    status_code: i64,
    #[serde(default)]
    headers: BTreeMap<String, String>,
    #[serde(default)]
    body: String,
}

fn default_method() -> String {
    "GET".to_string()
}

fn default_status() -> i64 {
    200
}

// ---------------------------------------------------------------------------
// Host state: block allocator + input/output + reusable exchange matching
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct HttpLogEntry {
    method: String,
    url: String,
    outcome: String,
    status: i64,
}

struct RunnerState {
    input: Vec<u8>,
    output_offset: u64,
    output_len: u64,
    next_offset: u64,
    blocks: Vec<(u64, Vec<u8>)>,
    last_idx: usize,
    alive_bytes: usize,
    alive_high_water: usize,
    last_http_status: i32,
    last_http_headers: Vec<u8>,
    allow_network: bool,
    exchanges: Vec<RecordedExchange>,
    http_count: usize,
    http_log: Vec<HttpLogEntry>,
    logs: Vec<String>,
}

impl RunnerState {
    fn new(exchanges: Vec<RecordedExchange>) -> Self {
        Self {
            input: Vec::new(),
            output_offset: 0,
            output_len: 0,
            next_offset: 1,
            blocks: Vec::with_capacity(32),
            last_idx: 0,
            alive_bytes: 0,
            alive_high_water: 0,
            last_http_status: 0,
            last_http_headers: b"{}".to_vec(),
            allow_network: false,
            exchanges,
            http_count: 0,
            http_log: Vec::new(),
            logs: Vec::new(),
        }
    }

    /// Reset per-invocation host state. Recorded exchanges persist across
    /// invocations (reference-runner semantics: reusable, first match wins).
    fn reset_invocation(&mut self, input: Vec<u8>, allow_network: bool) {
        self.input = input;
        self.output_offset = 0;
        self.output_len = 0;
        self.next_offset = 1;
        self.blocks.clear();
        self.last_idx = 0;
        self.alive_bytes = 0;
        self.alive_high_water = 0;
        self.last_http_status = 0;
        self.last_http_headers = b"{}".to_vec();
        self.allow_network = allow_network;
        self.http_count = 0;
        self.http_log.clear();
        self.logs.clear();
    }

    fn check_alloc_limit(&mut self, len: usize) -> Result<(), wasmi::Error> {
        let exceeds = match self.alive_bytes.checked_add(len) {
            Some(total) => total > MAX_HOST_ALLOC_BYTES,
            None => true,
        };
        if len > MAX_HOST_ALLOC_BYTES || exceeds {
            return Err(wasmi::Error::new(format!(
                "host alloc limit exceeded: {}+{} bytes > {} byte limit",
                self.alive_bytes, len, MAX_HOST_ALLOC_BYTES
            )));
        }
        Ok(())
    }

    fn alloc(&mut self, len: usize) -> Result<u64, wasmi::Error> {
        self.check_alloc_limit(len)?;
        let base = self.next_offset;
        self.next_offset = base + (len as u64).max(1);
        self.last_idx = self.blocks.len();
        self.alive_bytes += len;
        self.alive_high_water = self.alive_high_water.max(self.alive_bytes);
        self.blocks.push((base, vec![0u8; len]));
        Ok(base)
    }

    fn alloc_bytes(&mut self, bytes: Vec<u8>) -> Result<u64, wasmi::Error> {
        self.check_alloc_limit(bytes.len())?;
        let base = self.next_offset;
        self.next_offset = base + (bytes.len() as u64).max(1);
        self.last_idx = self.blocks.len();
        self.alive_bytes += bytes.len();
        self.alive_high_water = self.alive_high_water.max(self.alive_bytes);
        self.blocks.push((base, bytes));
        Ok(base)
    }

    fn find_block(&mut self, addr: u64) -> Option<usize> {
        if let Some((base, buf)) = self.blocks.get(self.last_idx) {
            if addr >= *base && addr < *base + buf.len() as u64 {
                return Some(self.last_idx);
            }
        }
        let pos = self.blocks.partition_point(|(b, _)| *b <= addr);
        if pos == 0 {
            return None;
        }
        let idx = pos - 1;
        let (base, buf) = &self.blocks[idx];
        if addr >= *base && addr < *base + buf.len() as u64 {
            self.last_idx = idx;
            Some(idx)
        } else {
            None
        }
    }

    fn get_block(&mut self, off: u64) -> Option<&[u8]> {
        let idx = self.find_block(off)?;
        let (base, buf) = &self.blocks[idx];
        (*base == off).then_some(buf.as_slice())
    }

    fn free(&mut self, off: u64) {
        if let Ok(idx) = self.blocks.binary_search_by_key(&off, |(b, _)| *b) {
            self.alive_bytes = self.alive_bytes.saturating_sub(self.blocks[idx].1.len());
            self.blocks.remove(idx);
            self.last_idx = 0;
        }
    }

    /// Reference-runner exchange semantics: the first matching exchange
    /// answers the request and stays reusable; a request matching no exchange
    /// gets a 404 with an empty body. No real network I/O ever happens.
    fn handle_http(&mut self, req_off: u64, body_off: u64) -> Result<u64, wasmi::Error> {
        if !self.allow_network {
            return Err(wasmi::Error::new("network denied during benchmark operation"));
        }
        self.http_count += 1;
        if self.http_count > MAX_HTTP_CALLS_PER_INVOCATION {
            return Err(wasmi::Error::new(format!(
                "http call limit exceeded: more than {MAX_HTTP_CALLS_PER_INVOCATION} host http_request calls in one invocation"
            )));
        }
        let req_bytes = self.get_block(req_off).unwrap_or(&[]).to_vec();
        let req_body = if body_off == 0 {
            String::new()
        } else {
            String::from_utf8_lossy(self.get_block(body_off).unwrap_or(&[])).into_owned()
        };
        let req: Value = serde_json::from_slice(&req_bytes).unwrap_or(Value::Null);
        let url = req["url"].as_str().unwrap_or("").to_string();
        let method = req["method"].as_str().unwrap_or("GET").to_ascii_uppercase();

        let match_idx = self.exchanges.iter().position(|ex| {
            ex.method.to_ascii_uppercase() == method
                && ex.url == url
                && ex.body_contains.iter().all(|n| req_body.contains(n.as_str()))
        });

        match match_idx {
            Some(idx) => {
                let (status, headers_json, body) = {
                    let ex = &self.exchanges[idx];
                    (
                        ex.status_code as i32,
                        serde_json::to_vec(&ex.headers).unwrap_or_else(|_| b"{}".to_vec()),
                        ex.body.clone().into_bytes(),
                    )
                };
                self.last_http_status = status;
                self.last_http_headers = headers_json;
                self.http_log.push(HttpLogEntry {
                    method,
                    url,
                    outcome: format!("exchange#{idx}"),
                    status: status as i64,
                });
                self.alloc_bytes(body)
            }
            None => {
                self.last_http_status = 404;
                self.last_http_headers = b"{}".to_vec();
                self.http_log.push(HttpLogEntry {
                    method,
                    url,
                    outcome: "miss-404".to_string(),
                    status: 404,
                });
                self.alloc_bytes(Vec::new())
            }
        }
    }

    fn capture_log(&mut self, off: u64) {
        if self.logs.len() >= MAX_CAPTURED_LOGS {
            return;
        }
        let msg = self
            .get_block(off)
            .map(|b| String::from_utf8_lossy(b).into_owned())
            .unwrap_or_else(|| format!("<unresolvable log offset {off}>"));
        self.logs.push(msg);
    }
}

// ---------------------------------------------------------------------------
// Linker: the full extism:host/env ABI
// ---------------------------------------------------------------------------

fn build_linker(engine: &Engine) -> Linker<RunnerState> {
    let mut linker = Linker::new(engine);
    let m = HOST_MODULE;
    linker
        .func_wrap(m, "alloc", |mut c: Caller<'_, RunnerState>, len: u64| {
            c.data_mut().alloc(len as usize)
        })
        .unwrap();
    linker
        .func_wrap(m, "free", |mut c: Caller<'_, RunnerState>, off: u64| {
            c.data_mut().free(off)
        })
        .unwrap();
    linker
        .func_wrap(m, "length", |mut c: Caller<'_, RunnerState>, off: u64| {
            c.data_mut()
                .get_block(off)
                .map(|b| b.len() as u64)
                .unwrap_or(0)
        })
        .unwrap();
    linker
        .func_wrap(
            m,
            "length_unsafe",
            |mut c: Caller<'_, RunnerState>, off: u64| {
                c.data_mut()
                    .get_block(off)
                    .map(|b| b.len() as u64)
                    .unwrap_or(0)
            },
        )
        .unwrap();
    linker
        .func_wrap(
            m,
            "load_u8",
            |mut c: Caller<'_, RunnerState>, off: u64| -> u32 {
                let st = c.data_mut();
                st.find_block(off)
                    .map(|i| st.blocks[i].1[(off - st.blocks[i].0) as usize] as u32)
                    .unwrap_or(0)
            },
        )
        .unwrap();
    linker
        .func_wrap(
            m,
            "load_u64",
            |mut c: Caller<'_, RunnerState>, off: u64| -> u64 {
                let st = c.data_mut();
                st.find_block(off)
                    .and_then(|i| {
                        let rel = (off - st.blocks[i].0) as usize;
                        st.blocks[i]
                            .1
                            .get(rel..rel + 8)
                            .and_then(|s| s.try_into().ok())
                            .map(u64::from_le_bytes)
                    })
                    .unwrap_or(0)
            },
        )
        .unwrap();
    linker
        .func_wrap(
            m,
            "store_u8",
            |mut c: Caller<'_, RunnerState>, off: u64, val: u32| {
                let st = c.data_mut();
                if let Some(i) = st.find_block(off) {
                    let base = st.blocks[i].0;
                    st.blocks[i].1[(off - base) as usize] = val as u8;
                }
            },
        )
        .unwrap();
    linker
        .func_wrap(
            m,
            "store_u64",
            |mut c: Caller<'_, RunnerState>, off: u64, val: u64| {
                let st = c.data_mut();
                if let Some(i) = st.find_block(off) {
                    let rel = (off - st.blocks[i].0) as usize;
                    if let Some(sl) = st.blocks[i].1.get_mut(rel..rel + 8) {
                        sl.copy_from_slice(&val.to_le_bytes());
                    }
                }
            },
        )
        .unwrap();
    linker
        .func_wrap(m, "input_length", |c: Caller<'_, RunnerState>| {
            c.data().input.len() as u64
        })
        .unwrap();
    linker
        .func_wrap(
            m,
            "input_load_u8",
            |c: Caller<'_, RunnerState>, off: u64| {
                c.data().input.get(off as usize).copied().unwrap_or(0) as u32
            },
        )
        .unwrap();
    linker
        .func_wrap(
            m,
            "input_load_u64",
            |c: Caller<'_, RunnerState>, off: u64| {
                let i = off as usize;
                c.data()
                    .input
                    .get(i..i + 8)
                    .and_then(|s| s.try_into().ok())
                    .map(u64::from_le_bytes)
                    .unwrap_or(0)
            },
        )
        .unwrap();
    linker
        .func_wrap(
            m,
            "output_set",
            |mut c: Caller<'_, RunnerState>, off: u64, len: u64| {
                c.data_mut().output_offset = off;
                c.data_mut().output_len = len;
            },
        )
        .unwrap();
    linker
        .func_wrap(m, "error_set", |_: Caller<'_, RunnerState>, _off: u64| {})
        .unwrap();
    linker
        .func_wrap(
            m,
            "http_request",
            |mut c: Caller<'_, RunnerState>, r: u64, b: u64| c.data_mut().handle_http(r, b),
        )
        .unwrap();
    linker
        .func_wrap(m, "http_status_code", |c: Caller<'_, RunnerState>| {
            c.data().last_http_status
        })
        .unwrap();
    linker
        .func_wrap(m, "http_headers", |mut c: Caller<'_, RunnerState>| {
            let h = c.data().last_http_headers.clone();
            c.data_mut().alloc_bytes(h)
        })
        .unwrap();
    for log_fn in [
        "log_warn",
        "log_info",
        "log_debug",
        "log_error",
        "log_trace",
    ] {
        linker
            .func_wrap(m, log_fn, |mut c: Caller<'_, RunnerState>, off: u64| {
                c.data_mut().capture_log(off);
            })
            .unwrap();
    }
    linker
}

// ---------------------------------------------------------------------------
// Preflight: static Wasm policy checks + module metrics
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct ModuleMetrics {
    bytes: usize,
    memory_count: u64,
    memory_initial_pages: Option<u64>,
    memory_max_pages: Option<u64>,
    table_count: u64,
    table_initial: Option<u64>,
    table_max: Option<u64>,
    function_count: u64,
    imports: Vec<String>,
    exports: Vec<String>,
}

fn is_funcref(rt: wasmparser::RefType) -> bool {
    matches!(
        rt.heap_type(),
        HeapType::Abstract {
            ty: AbstractHeapType::Func,
            ..
        }
    )
}

fn preflight_wasm(bytes: &[u8]) -> Result<ModuleMetrics, String> {
    if bytes.len() > MAX_MODULE_BYTES {
        return Err(format!(
            "module size {} bytes exceeds {} byte limit",
            bytes.len(),
            MAX_MODULE_BYTES
        ));
    }
    // SIMD is intentionally absent from the feature set: any SIMD128
    // instruction fails validation below (same policy as both runners).
    let features = WasmFeatures::FLOATS
        | WasmFeatures::MUTABLE_GLOBAL
        | WasmFeatures::SATURATING_FLOAT_TO_INT
        | WasmFeatures::SIGN_EXTENSION
        | WasmFeatures::MULTI_VALUE
        | WasmFeatures::BULK_MEMORY
        | WasmFeatures::REFERENCE_TYPES;
    let mut validator = Validator::new_with_features(features);
    let allowed: BTreeSet<&str> = ALLOWED_HOST_FUNCTIONS.iter().copied().collect();
    let mut types: Vec<Option<(Vec<ValType>, Vec<ValType>)>> = Vec::new();
    let mut imp_funcs: Vec<u32> = Vec::new();
    let mut def_funcs: Vec<u32> = Vec::new();
    let mut has_invoke = false;
    let mut metrics = ModuleMetrics {
        bytes: bytes.len(),
        memory_count: 0,
        memory_initial_pages: None,
        memory_max_pages: None,
        table_count: 0,
        table_initial: None,
        table_max: None,
        function_count: 0,
        imports: Vec::new(),
        exports: Vec::new(),
    };

    for payload in Parser::new(0).parse_all(bytes) {
        let payload = payload.map_err(|e| format!("wasm parse: {e}"))?;
        validator
            .payload(&payload)
            .map_err(|e| format!("wasm validate: {e}"))?;
        match payload {
            Payload::StartSection { .. } => return Err("start section forbidden".into()),
            Payload::TypeSection(r) => {
                for g in r {
                    for st in g.map_err(|e| e.to_string())?.into_types() {
                        match st.composite_type.inner {
                            wasmparser::CompositeInnerType::Func(f) => {
                                types.push(Some((f.params().to_vec(), f.results().to_vec())))
                            }
                            _ => types.push(None),
                        }
                    }
                }
            }
            Payload::ImportSection(r) => {
                for imp in r {
                    let imp = imp.map_err(|e| e.to_string())?;
                    if imp.module != HOST_MODULE || !allowed.contains(imp.name) {
                        return Err(format!(
                            "disallowed import: {}/{}",
                            imp.module, imp.name
                        ));
                    }
                    match imp.ty {
                        TypeRef::Func(idx) => {
                            imp_funcs.push(idx);
                            metrics.imports.push(format!("{}/{}", imp.module, imp.name));
                        }
                        _ => {
                            return Err(format!(
                                "non-function import: {}/{}",
                                imp.module, imp.name
                            ))
                        }
                    }
                }
            }
            Payload::FunctionSection(r) => {
                for idx in r {
                    def_funcs.push(idx.map_err(|e| e.to_string())?);
                }
            }
            Payload::MemorySection(r) => {
                for mem in r {
                    let mem = mem.map_err(|e| e.to_string())?;
                    metrics.memory_count += 1;
                    if metrics.memory_initial_pages.is_none() {
                        metrics.memory_initial_pages = Some(mem.initial);
                        metrics.memory_max_pages = mem.maximum;
                    }
                    if mem.initial > MAX_MEMORY_PAGES {
                        return Err(format!(
                            "memory initial {} pages exceeds {} page limit",
                            mem.initial, MAX_MEMORY_PAGES
                        ));
                    }
                    if let Some(max) = mem.maximum {
                        if max > MAX_MEMORY_PAGES {
                            return Err(format!(
                                "memory maximum {max} pages exceeds {MAX_MEMORY_PAGES} page limit"
                            ));
                        }
                    }
                }
            }
            Payload::TableSection(r) => {
                for tbl in r {
                    let tbl = tbl.map_err(|e| e.to_string())?;
                    if is_funcref(tbl.ty.element_type) {
                        metrics.table_count += 1;
                        if metrics.table_initial.is_none() {
                            metrics.table_initial = Some(tbl.ty.initial);
                            metrics.table_max = tbl.ty.maximum;
                        }
                        if tbl.ty.initial > MAX_FUNCREF_TABLE_ELEMENTS {
                            return Err(format!(
                                "funcref table initial {} elements exceeds {} element limit",
                                tbl.ty.initial, MAX_FUNCREF_TABLE_ELEMENTS
                            ));
                        }
                        if let Some(max) = tbl.ty.maximum {
                            if max > MAX_FUNCREF_TABLE_ELEMENTS {
                                return Err(format!(
                                    "funcref table maximum {max} elements exceeds {MAX_FUNCREF_TABLE_ELEMENTS} element limit"
                                ));
                            }
                        }
                    }
                }
            }
            Payload::ExportSection(r) => {
                for ex in r {
                    let ex = ex.map_err(|e| e.to_string())?;
                    metrics.exports.push(format!("{:?}:{}", ex.kind, ex.name));
                    if ex.name == "vehicoule_invoke" && ex.kind == ExternalKind::Func {
                        let i = ex.index as usize;
                        let ty_idx = if i < imp_funcs.len() {
                            imp_funcs[i]
                        } else {
                            def_funcs[i - imp_funcs.len()]
                        };
                        if let Some(Some((params, results))) = types.get(ty_idx as usize) {
                            if params.is_empty() && results.as_slice() == [ValType::I32] {
                                has_invoke = true;
                            }
                        }
                    }
                }
            }
            _ => {}
        }
    }
    if !has_invoke {
        return Err("missing vehicule_invoke: () -> i32 export".into());
    }
    metrics.function_count = (imp_funcs.len() + def_funcs.len()) as u64;
    Ok(metrics)
}

// ---------------------------------------------------------------------------
// Report model (written by `run`, read back by `merge`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct GuestInfo {
    label: String,
    plugin_id: String,
    wasm: String,
    bytes: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct OpReport {
    id: String,
    cold_ms: f64,
    warm_ms: Vec<f64>,
    fuel_cold: Option<u64>,
    fuel_warm: Vec<Option<u64>>,
    http_requests: Vec<HttpLogEntry>,
    http_count_cold: usize,
    host_alloc_high_water_bytes: usize,
    output_bytes: usize,
    memory_pages_after: Option<u64>,
    determinism_ok: bool,
    envelope: Value,
    envelope_raw: Option<String>,
    call_error: Option<String>,
    validation_ok: bool,
    validation_failures: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct GuestReport {
    spec_version: u32,
    guest: GuestInfo,
    module: ModuleMetrics,
    compile_ms: f64,
    instantiate_ms: f64,
    fuel_budget: u64,
    iterations: u64,
    operations: Vec<OpReport>,
    memory_pages_final: Option<u64>,
}

// ---------------------------------------------------------------------------
// Validation helpers
// ---------------------------------------------------------------------------

fn subset_match(expected: &Value, actual: &Value) -> bool {
    match (expected, actual) {
        (Value::Object(e), Value::Object(a)) => e
            .iter()
            .all(|(k, v)| a.get(k).is_some_and(|av| subset_match(v, av))),
        (Value::Array(e), Value::Array(a)) => {
            e.len() <= a.len() && e.iter().zip(a.iter()).all(|(x, y)| subset_match(x, y))
        }
        _ => expected == actual,
    }
}

fn validate_call(
    expect: &ExpectSpec,
    call_error: Option<&str>,
    rc: Option<i32>,
    envelope: Option<&Value>,
) -> Vec<String> {
    let mut failures = Vec::new();
    if let Some(err) = call_error {
        failures.push(format!("call trapped: {err}"));
        return failures;
    }
    match rc {
        Some(0) => {}
        Some(code) => failures.push(format!("guest returned non-zero exit code {code}")),
        None => failures.push("call did not return".to_string()),
    }
    let Some(env) = envelope else {
        failures.push("output is not a valid JSON envelope".to_string());
        return failures;
    };
    let ok = env["ok"].as_bool().unwrap_or(false);
    if ok != expect.ok {
        failures.push(format!("envelope ok={ok}, expected ok={}", expect.ok));
        return failures;
    }
    if expect.ok {
        let result = &env["result"];
        if result.is_null() {
            failures.push("ok envelope has no result".to_string());
            return failures;
        }
        for field in &expect.result_fields {
            match result.get(field) {
                None => failures.push(format!("result field {field:?} is missing")),
                Some(Value::Null) => failures.push(format!("result field {field:?} is null")),
                _ => {}
            }
        }
        if let Some(subset) = &expect.result_subset {
            if !subset_match(subset, result) {
                failures.push("result does not match the expected subset".to_string());
            }
        }
        for (field, min) in &expect.min_items {
            let len = result
                .get(field)
                .and_then(|v| v.as_array())
                .map(|a| a.len() as u64)
                .unwrap_or(0);
            if len < *min {
                failures.push(format!("result field {field:?} has {len} items, expected at least {min}"));
            }
        }
    } else {
        let error = &env["error"];
        if error.is_null() {
            failures.push("error envelope has no error object".to_string());
            return failures;
        }
        if let Some(code) = &expect.error_code {
            let actual = error["code"].as_str().unwrap_or("");
            if actual != code {
                failures.push(format!("error code {actual:?}, expected {code:?}"));
            }
        }
    }
    failures
}

// ---------------------------------------------------------------------------
// `run` mode
// ---------------------------------------------------------------------------

struct RunArgs {
    spec: PathBuf,
    guest: String,
    out: PathBuf,
    iterations: Option<u64>,
}

fn parse_run_args(args: &[String]) -> Result<RunArgs, String> {
    let mut spec = None;
    let mut guest = None;
    let mut out = None;
    let mut iterations = None;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--spec" => {
                i += 1;
                spec = Some(PathBuf::from(args.get(i).ok_or("missing value for --spec")?));
            }
            "--guest" => {
                i += 1;
                guest = Some(args.get(i).ok_or("missing value for --guest")?.clone());
            }
            "--out" => {
                i += 1;
                out = Some(PathBuf::from(args.get(i).ok_or("missing value for --out")?));
            }
            "--iterations" => {
                i += 1;
                let raw = args.get(i).ok_or("missing value for --iterations")?;
                let n: u64 = raw
                    .parse()
                    .map_err(|_| format!("invalid --iterations value {raw:?}"))?;
                if n == 0 || n > 256 {
                    return Err("--iterations must be from 1 to 256".to_string());
                }
                iterations = Some(n);
            }
            other => return Err(format!("unknown argument: {other}")),
        }
        i += 1;
    }
    Ok(RunArgs {
        spec: spec.ok_or("missing --spec")?,
        guest: guest.ok_or("missing --guest")?,
        out: out.ok_or("missing --out")?,
        iterations,
    })
}

fn run_mode(args: &[String]) -> Result<(), String> {
    let run_args = parse_run_args(args)?;
    let spec_dir = run_args
        .spec
        .parent()
        .map(|p| p.to_path_buf())
        .unwrap_or_else(|| PathBuf::from("."));
    let raw = std::fs::read_to_string(&run_args.spec)
        .map_err(|e| format!("read spec {}: {e}", run_args.spec.display()))?;
    let spec: SpecFile =
        serde_json::from_str(&raw).map_err(|e| format!("parse spec: {e}"))?;
    if spec.spec_version != 1 {
        return Err(format!("unsupported specVersion {}", spec.spec_version));
    }
    let iterations = run_args.iterations.unwrap_or(spec.iterations);
    if iterations == 0 || iterations > 256 {
        return Err("iterations must be from 1 to 256".to_string());
    }

    let guest_spec = spec
        .guests
        .iter()
        .find(|g| g.label == run_args.guest)
        .ok_or_else(|| format!("no guest labeled {:?} in spec", run_args.guest))?;
    let wasm_path = spec_dir.join(&guest_spec.wasm);
    let fixtures_path = spec_dir.join(&guest_spec.fixtures);
    let bytes = std::fs::read(&wasm_path)
        .map_err(|e| format!("read wasm {}: {e}", wasm_path.display()))?;
    let metrics = preflight_wasm(&bytes)?;

    let fixtures_raw = std::fs::read_to_string(&fixtures_path)
        .map_err(|e| format!("read fixtures {}: {e}", fixtures_path.display()))?;
    let recorded: RecordedFile = serde_json::from_str(&fixtures_raw)
        .map_err(|e| format!("parse fixtures: {e}"))?;
    for (i, ex) in recorded.exchanges.iter().enumerate() {
        if ex.body.len() > MAX_HTTP_RESPONSE_BYTES {
            return Err(format!(
                "exchange #{i} body {} bytes exceeds {} byte HTTP response limit",
                ex.body.len(),
                MAX_HTTP_RESPONSE_BYTES
            ));
        }
    }

    let mut cfg = Config::default();
    cfg.consume_fuel(true);
    let engine = Engine::new(&cfg);
    let linker = build_linker(&engine);

    let compile_start = Instant::now();
    let module = Module::new(&engine, &bytes).map_err(|e| format!("module compile: {e}"))?;
    let compile_ms = compile_start.elapsed().as_secs_f64() * 1000.0;

    let instantiate_start = Instant::now();
    let mut store = Store::new(&engine, RunnerState::new(recorded.exchanges));
    let instance = linker
        .instantiate_and_start(&mut store, &module)
        .map_err(|e| format!("instantiate: {e}"))?;
    let instantiate_ms = instantiate_start.elapsed().as_secs_f64() * 1000.0;
    let invoke = instance
        .get_typed_func::<(), i32>(&store, "vehicoule_invoke")
        .map_err(|e| format!("vehicoule_invoke export: {e}"))?;
    let memory = instance.get_memory(&store, "memory");

    let budget = spec.fuel_per_invocation;
    let mut operations = Vec::new();
    for op in spec
        .operations
        .iter()
        .filter(|op| op.plugin_id == guest_spec.plugin_id)
    {
        let input = serde_json::to_vec(&op.request)
            .map_err(|e| format!("serialize request for {}: {e}", op.id))?;
        let mut cold_ms = 0.0;
        let mut warm_ms: Vec<f64> = Vec::new();
        let mut fuel_cold: Option<u64> = None;
        let mut fuel_warm: Vec<Option<u64>> = Vec::new();
        let mut http_requests: Vec<HttpLogEntry> = Vec::new();
        let mut http_count_cold = 0usize;
        let mut alloc_high_water = 0usize;
        let mut output_bytes = 0usize;
        let mut memory_pages_after: Option<u64> = None;
        let mut determinism_ok = true;
        let mut envelope = Value::Null;
        let mut envelope_raw: Option<String> = None;
        let mut call_error: Option<String> = None;
        let mut validation_failures: Vec<String> = Vec::new();
        let mut first_output: Option<Vec<u8>> = None;

        for iteration in 0..iterations {
            store
                .set_fuel(budget)
                .map_err(|e| format!("set_fuel: {e}"))?;
            store
                .data_mut()
                .reset_invocation(input.clone(), op.allow_network);
            let start = Instant::now();
            let call_result = invoke.call(&mut store, ());
            let ms = start.elapsed().as_secs_f64() * 1000.0;
            let fuel_used = store.get_fuel().ok().map(|remaining| budget.saturating_sub(remaining));

            let (rc, err, out, http_log, http_count, hw, logs) = {
                let st = store.data_mut();
                let rc = call_result.as_ref().ok().copied();
                let err = call_result.as_ref().err().map(|e| e.to_string());
                let out = if st.output_len > 0 {
                    let off = st.output_offset;
                    let len = st.output_len as usize;
                    st.get_block(off)
                        .map(|b| b[..len.min(b.len())].to_vec())
                        .unwrap_or_default()
                } else {
                    Vec::new()
                };
                (
                    rc,
                    err,
                    out,
                    st.http_log.clone(),
                    st.http_count,
                    st.alive_high_water,
                    st.logs.clone(),
                )
            };
            let pages = memory.map(|m| m.size(&store));
            if let Some(p) = pages {
                memory_pages_after = Some(memory_pages_after.map_or(p, |old| old.max(p)));
            }
            alloc_high_water = alloc_high_water.max(hw);

            let parsed: Option<Value> = serde_json::from_slice(&out).ok();
            let mut failures = validate_call(&op.expect, err.as_deref(), rc, parsed.as_ref());
            if parsed.is_none() && err.is_none() {
                // keep the raw output for diagnosis (truncated)
                let raw = String::from_utf8_lossy(&out).into_owned();
                if envelope_raw.is_none() {
                    envelope_raw = Some(raw.chars().take(500).collect());
                }
            }
            if !logs.is_empty() && iteration == 0 {
                failures.push(format!("guest logged {} line(s) on the cold call", logs.len()));
            }
            if iteration == 0 {
                cold_ms = ms;
                fuel_cold = fuel_used;
                http_requests = http_log;
                http_count_cold = http_count;
                output_bytes = out.len();
                call_error = err.clone();
                match &parsed {
                    Some(v) => envelope = v.clone(),
                    None => envelope = Value::Null,
                }
                first_output = Some(out.clone());
            } else {
                warm_ms.push(ms);
                fuel_warm.push(fuel_used);
                if let Some(first) = &first_output {
                    if *first != out {
                        determinism_ok = false;
                        failures.push(format!("warm call {iteration} changed the output bytes"));
                    }
                }
            }
            if !failures.is_empty() {
                for f in failures {
                    let entry = format!("call {iteration}: {f}");
                    if !validation_failures.contains(&entry) {
                        validation_failures.push(entry);
                    }
                }
            }
        }

        operations.push(OpReport {
            id: op.id.clone(),
            cold_ms,
            warm_ms,
            fuel_cold,
            fuel_warm,
            http_requests,
            http_count_cold,
            host_alloc_high_water_bytes: alloc_high_water,
            output_bytes,
            memory_pages_after,
            determinism_ok,
            envelope,
            envelope_raw,
            call_error,
            validation_ok: validation_failures.is_empty(),
            validation_failures,
        });
    }

    let memory_pages_final = memory.map(|m| m.size(&store));
    let report = GuestReport {
        spec_version: spec.spec_version,
        guest: GuestInfo {
            label: guest_spec.label.clone(),
            plugin_id: guest_spec.plugin_id.clone(),
            wasm: guest_spec.wasm.clone(),
            bytes: bytes.len(),
        },
        module: metrics,
        compile_ms,
        instantiate_ms,
        fuel_budget: budget,
        iterations,
        operations,
        memory_pages_final,
    };
    let out_raw = serde_json::to_string_pretty(&report).map_err(|e| format!("serialize report: {e}"))?;
    std::fs::write(&run_args.out, out_raw)
        .map_err(|e| format!("write report {}: {e}", run_args.out.display()))?;
    Ok(())
}

// ---------------------------------------------------------------------------
// `merge` mode: aggregate repeats, compare guests, print markdown
// ---------------------------------------------------------------------------

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct MergedOp {
    id: String,
    runs: u64,
    cold_ms_median: f64,
    warm_ms_median: Option<f64>,
    warm_ms_min: Option<f64>,
    warm_ms_max: Option<f64>,
    fuel_cold_median: Option<u64>,
    fuel_warm_median: Option<u64>,
    http_count_cold: usize,
    http_requests: Vec<HttpLogEntry>,
    host_alloc_high_water_bytes: usize,
    output_bytes: usize,
    memory_pages_after: Option<u64>,
    determinism_ok: bool,
    validation_ok: bool,
    validation_failures: Vec<String>,
    envelope: Value,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct MergedGuest {
    label: String,
    plugin_id: String,
    wasm: String,
    bytes: usize,
    module: ModuleMetrics,
    compile_ms_median: f64,
    instantiate_ms_median: f64,
    peak_rss_bytes: Option<u64>,
    runs: u64,
    operations: Vec<MergedOp>,
    memory_pages_final: Option<u64>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct Comparison {
    plugin_id: String,
    op_id: String,
    guests: Vec<String>,
    exact_equal: bool,
    diffs: Vec<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct MergedReport {
    spec_version: u32,
    fuel_budget: u64,
    iterations: u64,
    guests: Vec<MergedGuest>,
    comparisons: Vec<Comparison>,
    validation_ok: bool,
}

fn median_f64(values: &mut [f64]) -> Option<f64> {
    if values.is_empty() {
        return None;
    }
    values.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let n = values.len();
    if n % 2 == 1 {
        Some(values[n / 2])
    } else {
        Some((values[n / 2 - 1] + values[n / 2]) / 2.0)
    }
}

fn median_u64(values: &mut [u64]) -> Option<u64> {
    if values.is_empty() {
        return None;
    }
    values.sort_unstable();
    let n = values.len();
    if n % 2 == 1 {
        Some(values[n / 2])
    } else {
        Some((values[n / 2 - 1] + values[n / 2]) / 2)
    }
}

fn brief(value: &Value) -> String {
    let s = match value {
        Value::String(s) => format!("{s:?}"),
        other => other.to_string(),
    };
    let mut chars = s.chars();
    let prefix: String = chars.by_ref().take(80).collect();
    if chars.next().is_some() {
        format!("{prefix}… ({} chars)", s.chars().count())
    } else {
        prefix
    }
}

fn diff_values(a: &Value, b: &Value, path: &str, out: &mut Vec<String>, depth: usize) {
    if out.len() >= 40 || depth > 6 {
        return;
    }
    match (a, b) {
        (Value::Object(x), Value::Object(y)) => {
            let keys: BTreeSet<&String> = x.keys().chain(y.keys()).collect();
            for k in keys {
                match (x.get(k), y.get(k)) {
                    (Some(xv), Some(yv)) => {
                        diff_values(xv, yv, &format!("{path}.{k}"), out, depth + 1)
                    }
                    (Some(xv), None) => out.push(format!("{path}.{k}: only in first ({})", brief(xv))),
                    (None, Some(yv)) => out.push(format!("{path}.{k}: only in second ({})", brief(yv))),
                    (None, None) => {}
                }
            }
        }
        (Value::Array(x), Value::Array(y)) => {
            if x.len() != y.len() {
                out.push(format!("{path}: array length {} vs {}", x.len(), y.len()));
            }
            for (i, (xi, yi)) in x.iter().zip(y.iter()).enumerate() {
                diff_values(xi, yi, &format!("{path}[{i}]"), out, depth + 1);
            }
        }
        _ => {
            if a != b {
                out.push(format!("{path}: {} vs {}", brief(a), brief(b)));
            }
        }
    }
}

fn merge_mode(args: &[String]) -> Result<bool, String> {
    let mut out = None;
    let mut rss: BTreeMap<String, u64> = BTreeMap::new();
    let mut report_paths: Vec<PathBuf> = Vec::new();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--out" => {
                i += 1;
                out = Some(PathBuf::from(args.get(i).ok_or("missing value for --out")?));
            }
            "--rss" => {
                i += 1;
                let raw = args.get(i).ok_or("missing value for --rss")?;
                let (label, bytes) = raw
                    .split_once('=')
                    .ok_or_else(|| format!("--rss expects LABEL=BYTES, got {raw:?}"))?;
                let bytes: u64 = bytes
                    .parse()
                    .map_err(|_| format!("invalid --rss byte count in {raw:?}"))?;
                rss.insert(label.to_string(), bytes);
            }
            other => report_paths.push(PathBuf::from(other)),
        }
        i += 1;
    }
    let out = out.ok_or("missing --out")?;
    if report_paths.is_empty() {
        return Err("no report files given".to_string());
    }

    let mut reports: Vec<GuestReport> = Vec::new();
    for path in &report_paths {
        let raw = std::fs::read_to_string(path)
            .map_err(|e| format!("read report {}: {e}", path.display()))?;
        let report: GuestReport =
            serde_json::from_str(&raw).map_err(|e| format!("parse report {}: {e}", path.display()))?;
        reports.push(report);
    }

    // Group repeats by guest label, preserving first-seen order.
    let mut order: Vec<String> = Vec::new();
    let mut by_label: BTreeMap<String, Vec<&GuestReport>> = BTreeMap::new();
    for r in &reports {
        if !by_label.contains_key(&r.guest.label) {
            order.push(r.guest.label.clone());
        }
        by_label.entry(r.guest.label.clone()).or_default().push(r);
    }

    let mut guests: Vec<MergedGuest> = Vec::new();
    let mut all_validation_ok = true;
    for label in &order {
        let group = &by_label[label];
        let first = group[0];
        for r in group {
            if r.module.bytes != first.module.bytes
                || r.module.memory_initial_pages != first.module.memory_initial_pages
                || r.guest.plugin_id != first.guest.plugin_id
            {
                return Err(format!("guest {label}: module metrics differ across repeats"));
            }
        }
        let mut compile_samples: Vec<f64> = group.iter().map(|r| r.compile_ms).collect();
        let mut instantiate_samples: Vec<f64> = group.iter().map(|r| r.instantiate_ms).collect();

        let mut op_ids: Vec<String> = Vec::new();
        for op in &first.operations {
            op_ids.push(op.id.clone());
        }
        let mut operations: Vec<MergedOp> = Vec::new();
        for op_id in &op_ids {
            let samples: Vec<&OpReport> = group
                .iter()
                .filter_map(|r| r.operations.iter().find(|op| &op.id == op_id))
                .collect();
            if samples.is_empty() {
                continue;
            }
            let mut cold_samples: Vec<f64> = samples.iter().map(|op| op.cold_ms).collect();
            let mut warm_samples: Vec<f64> = samples
                .iter()
                .flat_map(|op| op.warm_ms.iter().copied())
                .collect();
            let mut fuel_cold_samples: Vec<u64> =
                samples.iter().filter_map(|op| op.fuel_cold).collect();
            let mut fuel_warm_samples: Vec<u64> = samples
                .iter()
                .flat_map(|op| op.fuel_warm.iter().filter_map(|f| *f))
                .collect();
            let mut failures: Vec<String> = Vec::new();
            let mut validation_ok = true;
            let mut determinism_ok = true;
            for op in &samples {
                if !op.validation_ok {
                    validation_ok = false;
                }
                if !op.determinism_ok {
                    determinism_ok = false;
                }
                for f in &op.validation_failures {
                    if !failures.contains(f) {
                        failures.push(f.clone());
                    }
                }
            }
            if !validation_ok {
                all_validation_ok = false;
            }
            let warm_median = median_f64(&mut warm_samples);
            operations.push(MergedOp {
                id: op_id.clone(),
                runs: samples.len() as u64,
                cold_ms_median: median_f64(&mut cold_samples).unwrap_or(0.0),
                warm_ms_median: warm_median,
                warm_ms_min: warm_samples.iter().copied().reduce(f64::min),
                warm_ms_max: warm_samples.iter().copied().reduce(f64::max),
                fuel_cold_median: median_u64(&mut fuel_cold_samples),
                fuel_warm_median: median_u64(&mut fuel_warm_samples),
                http_count_cold: samples[0].http_count_cold,
                http_requests: samples[0].http_requests.clone(),
                host_alloc_high_water_bytes: samples
                    .iter()
                    .map(|op| op.host_alloc_high_water_bytes)
                    .max()
                    .unwrap_or(0),
                output_bytes: samples[0].output_bytes,
                memory_pages_after: samples
                    .iter()
                    .filter_map(|op| op.memory_pages_after)
                    .max(),
                determinism_ok,
                validation_ok,
                validation_failures: failures,
                envelope: samples[0].envelope.clone(),
            });
        }
        guests.push(MergedGuest {
            label: label.clone(),
            plugin_id: first.guest.plugin_id.clone(),
            wasm: first.guest.wasm.clone(),
            bytes: first.guest.bytes,
            module: first.module.clone(),
            compile_ms_median: median_f64(&mut compile_samples).unwrap_or(0.0),
            instantiate_ms_median: median_f64(&mut instantiate_samples).unwrap_or(0.0),
            peak_rss_bytes: rss.get(label).copied(),
            runs: group.len() as u64,
            operations,
            memory_pages_final: group.iter().filter_map(|r| r.memory_pages_final).max(),
        });
    }

    // Cross-guest comparison per (pluginId, opId).
    let mut comparisons: Vec<Comparison> = Vec::new();
    let mut op_keys: Vec<(String, String)> = Vec::new();
    for g in &guests {
        for op in &g.operations {
            let key = (g.plugin_id.clone(), op.id.clone());
            if !op_keys.contains(&key) {
                op_keys.push(key);
            }
        }
    }
    for (plugin_id, op_id) in &op_keys {
        let participants: Vec<&MergedGuest> = guests
            .iter()
            .filter(|g| &g.plugin_id == plugin_id && g.operations.iter().any(|op| &op.id == op_id))
            .collect();
        if participants.len() < 2 {
            continue;
        }
        let labels: Vec<String> = participants.iter().map(|g| g.label.clone()).collect();
        let envelopes: Vec<&Value> = participants
            .iter()
            .map(|g| {
                &g.operations
                    .iter()
                    .find(|op| &op.id == op_id)
                    .expect("operation present")
                    .envelope
            })
            .collect();
        let base = envelopes[0];
        let mut exact_equal = true;
        let mut diffs: Vec<String> = Vec::new();
        for (idx, other) in envelopes.iter().enumerate().skip(1) {
            if *other != base {
                exact_equal = false;
                let mut d = Vec::new();
                diff_values(base, other, "$", &mut d, 0);
                for line in d {
                    diffs.push(format!("{} vs {}: {line}", labels[0], labels[idx]));
                }
            }
        }
        comparisons.push(Comparison {
            plugin_id: plugin_id.clone(),
            op_id: op_id.clone(),
            guests: labels,
            exact_equal,
            diffs,
        });
    }

    let merged = MergedReport {
        spec_version: reports[0].spec_version,
        fuel_budget: reports[0].fuel_budget,
        iterations: reports[0].iterations,
        guests,
        comparisons,
        validation_ok: all_validation_ok,
    };
    let raw = serde_json::to_string_pretty(&merged).map_err(|e| format!("serialize merged: {e}"))?;
    std::fs::write(&out, &raw).map_err(|e| format!("write {}: {e}", out.display()))?;

    print_markdown(&merged);
    Ok(all_validation_ok)
}

fn fmt_ms(v: Option<f64>) -> String {
    v.map(|x| format!("{x:.3}")).unwrap_or_else(|| "na".to_string())
}

fn fmt_u64(v: Option<u64>) -> String {
    v.map(|x| x.to_string()).unwrap_or_else(|| "na".to_string())
}

fn print_markdown(report: &MergedReport) {
    println!("# Matched offline recorded-fixture guest benchmark");
    println!();
    println!(
        "fuel budget per invocation: {} · iterations per process: {} · engine: wasmi 2.0.4 (default LazyTranslation compilation, fuel metering on)",
        report.fuel_budget, report.iterations
    );
    println!();
    println!("## Module metrics (per guest, medians across process repeats)");
    println!();
    println!(
        "| guest | plugin | bytes | mem pages init/max | table init/max | funcs | imports | exports | compile ms | instantiate ms | peak RSS bytes |",
    );
    println!("| --- | --- | ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |");
    for g in &report.guests {
        let mem = match (g.module.memory_initial_pages, g.module.memory_max_pages) {
            (Some(i), Some(m)) => format!("{i}/{m}"),
            (Some(i), None) => format!("{i}/none"),
            _ => "none".to_string(),
        };
        let tbl = match (g.module.table_initial, g.module.table_max) {
            (Some(i), Some(m)) => format!("{i}/{m}"),
            (Some(i), None) => format!("{i}/none"),
            _ => "none".to_string(),
        };
        println!(
            "| {} | {} | {} | {} | {} | {} | {} | {} | {:.3} | {:.3} | {} |",
            g.label,
            g.plugin_id,
            g.bytes,
            mem,
            tbl,
            g.module.function_count,
            g.module.imports.len(),
            g.module.exports.len(),
            g.compile_ms_median,
            g.instantiate_ms_median,
            fmt_u64(g.peak_rss_bytes),
        );
    }
    println!();
    println!("## Operation latency, fuel and resource use (medians across repeats)");
    println!();
    println!("| guest | operation | cold ms | warm ms median | warm min–max | fuel cold | fuel warm median | http calls | host alloc high-water bytes | output bytes | mem pages after | validation |");
    println!("| --- | --- | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: | --- | --- |");
    for g in &report.guests {
        for op in &g.operations {
            let warm_range = match (op.warm_ms_min, op.warm_ms_max) {
                (Some(lo), Some(hi)) => format!("{lo:.3}–{hi:.3}"),
                _ => "na".to_string(),
            };
            println!(
                "| {} | {} | {:.3} | {} | {} | {} | {} | {} | {} | {} | {} | {} |",
                g.label,
                op.id,
                op.cold_ms_median,
                fmt_ms(op.warm_ms_median),
                warm_range,
                fmt_u64(op.fuel_cold_median),
                fmt_u64(op.fuel_warm_median),
                op.http_count_cold,
                op.host_alloc_high_water_bytes,
                op.output_bytes,
                fmt_u64(op.memory_pages_after),
                if op.validation_ok { "ok" } else { "FAIL" },
            );
        }
    }
    println!();
    println!("## Recorded HTTP exchanges per operation (cold call)");
    println!();
    for g in &report.guests {
        for op in &g.operations {
            println!("- **{} / {}** ({} host http_request calls):", g.label, op.id, op.http_count_cold);
            for req in &op.http_requests {
                println!(
                    "  - {} {} → {} (status {})",
                    req.method, req.url, req.outcome, req.status
                );
            }
            if op.http_requests.is_empty() {
                println!("  - (no host HTTP requests)");
            }
        }
    }
    println!();
    println!("## Cross-guest output comparison (cold-call envelopes)");
    println!();
    println!("| plugin | operation | guests | exact equal | differing paths |");
    println!("| --- | --- | --- | --- | ---: |");
    for c in &report.comparisons {
        println!(
            "| {} | {} | {} | {} | {} |",
            c.plugin_id,
            c.op_id,
            c.guests.join(" vs "),
            if c.exact_equal { "yes" } else { "no" },
            c.diffs.len(),
        );
    }
    for c in &report.comparisons {
        if !c.diffs.is_empty() {
            println!();
            println!("### Diffs: {} / {}", c.plugin_id, c.op_id);
            for d in c.diffs.iter().take(40) {
                println!("- `{d}`");
            }
        }
    }
    println!();
    println!("## Validation failures");
    println!();
    let mut any = false;
    for g in &report.guests {
        for op in &g.operations {
            if !op.validation_ok {
                any = true;
                println!("- **{} / {}**:", g.label, op.id);
                for f in &op.validation_failures {
                    println!("  - {f}");
                }
            }
            if !op.determinism_ok {
                any = true;
                println!("- **{} / {}**: warm calls changed the output bytes", g.label, op.id);
            }
        }
    }
    if !any {
        println!("none");
    }
    println!();
    if report.validation_ok {
        println!("PASS: all operations validated on every guest");
    } else {
        println!("FAIL: validation failures present (see above)");
    }
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = match args.first().map(|s| s.as_str()) {
        Some("run") => run_mode(&args[1..]).map(|_| true),
        Some("merge") => merge_mode(&args[1..]),
        _ => Err(
            "usage: vehicule-guest-bench run --spec SPEC --guest LABEL --out REPORT [--iterations N] | merge --out FINAL [--rss LABEL=BYTES]... REPORT..."
                .to_string(),
        ),
    };
    match result {
        Ok(true) => ExitCode::SUCCESS,
        Ok(false) => ExitCode::from(1),
        Err(e) => {
            eprintln!("vehicule-guest-bench: {e}");
            ExitCode::from(2)
        }
    }
}
