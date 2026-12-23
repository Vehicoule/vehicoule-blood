import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

export function buildWasm(cwd, entry, options = {}) {
  const { WASM_CC, WASM_LD } = process.env
  assert.ok(WASM_CC && WASM_LD, 'Set WASM_CC and WASM_LD to matching Clang and wasm-ld binaries')
  const dir = mkdtempSync(join(tmpdir(), 'vehicoule-wasm-'))
  try {
    const wasm = join(dir, 'probe.wasm')
    execFileSync('blood', [
      'build', entry, '--target', 'wasm32-unknown-unknown', '--emit', 'cdylib', '-o', wasm,
    ], {
      cwd,
      stdio: 'inherit',
      env: { ...process.env, BLOOD_CC: WASM_CC, BLOOD_WASM_LD: WASM_LD, ...options },
    })
    return new WebAssembly.Module(readFileSync(wasm))
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
}
