import assert from 'node:assert/strict'
import { buildWasm } from '../build-wasm.mjs'

const guest = buildWasm(import.meta.dirname, 'probe', { BLOOD_CPU: '-mno-simd128' })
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
