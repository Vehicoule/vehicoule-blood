# Vehicoule in Blood

A local-first music player experiment. Product code, from session rules to screen layout, belongs in Blood. Start on Android and keep the domain runnable on a laptop. This checkout contains a [design proposal](docs/PLAN.md) and a small toolchain test. There is no app yet.

## Run the Wasm import test

On Apple Silicon with Nix, from the repository root, run

```sh
nix develop -c node probes/wasm/check.mjs
nix develop -c bash -ec 'cd probes/wasm && blood check && blood lint'
```

The shell pins the macOS ARM64 Blood 0.0.19 archive by digest and provides matching Clang and LLD 21 for Wasm. Mixing the system Clang 23 and LLD 21 failed during ThinLTO. Keep the two Wasm overrides scoped to this build.

The test builds a release guest with SIMD disabled, checks its complete import list, then invokes it three times in Node with different input lengths. A three-line C shim supplies the Extism module name. A nonzero status on empty input makes the callback observable. This test exercises linking and instance reuse only. It does not implement a provider, transport JSON or verify a catalog. See [the decision criteria](docs/PLAN.md#providers).

The Android build and device workflow will be added with the first rendering experiment. The development shell here only targets the Wasm probe and host-side Blood development.
