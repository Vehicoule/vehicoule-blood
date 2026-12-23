import assert from 'node:assert/strict'
import { buildWasm } from '../build-wasm.mjs'

const module = buildWasm(import.meta.dirname, 'webcheck')
assert.deepEqual(WebAssembly.Module.imports(module), [])
const { exports } = new WebAssembly.Instance(module)
exports.__wasm_call_ctors?.()
assert.equal(exports.toggle_playback(0), 1)
assert.equal(exports.toggle_playback(1), 1)
console.log('Headless ui.web switched Play and Lire to Pause.')
