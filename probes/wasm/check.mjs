import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const dir = mkdtempSync(join(tmpdir(), 'vehicoule-wasm-'))
try {
  const wasm = join(dir, 'probe.wasm')
  const { WASM_CC, WASM_LD } = process.env
  assert.ok(WASM_CC && WASM_LD, 'Run in the Nix development shell')
  execFileSync('blood', [
    'build', 'probe', '--target', 'wasm32-unknown-unknown', '--emit', 'cdylib', '-o', wasm,
  ], {
    cwd: import.meta.dirname,
    stdio: 'inherit',
    env: { ...process.env, BLOOD_CC: WASM_CC, BLOOD_WASM_LD: WASM_LD, BLOOD_CPU: '-mno-simd128' },
  })
  const guest = new WebAssembly.Module(readFileSync(wasm))
  assert.deepEqual(WebAssembly.Module.imports(guest), [
    { module: 'extism:host/env', name: 'input_length', kind: 'function' },
  ])
  let length = 0n
  const { exports } = new WebAssembly.Instance(guest, {
    'extism:host/env': { input_length: () => length },
  })
  assert.equal(exports.vehicoule_invoke(), 1)
  length = 5n
  assert.equal(exports.vehicoule_invoke(), 0)
  length = 0n
  assert.equal(exports.vehicoule_invoke(), 1)
  console.log('Blood guest called the expected host import on three successive invocations.')
} finally {
  rmSync(dir, { recursive: true, force: true })
}
