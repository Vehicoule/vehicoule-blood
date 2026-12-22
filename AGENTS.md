# Working on Vehicoule

Speak French with the user. Write code, documentation and commits in English. Read [the current proposal](docs/PLAN.md) before changing scope. Keep experiments isolated from the installed app and its data.

## Verify the API before using it

Use `nix develop` on Apple Silicon. Keep Blood, the standard store and upstream host sources on the same release. Treat the installed compiler as the authority for available APIs. From a package directory, use `blood guide list`, `blood guide ffi`, `blood map --sig 'std.json.*'` and `blood show --docs std.json.decode`. For package APIs, resolve the dependency first. If a symbol is missing, inspect the pinned sources or compile a tiny example before designing around it. Record useful discoveries as tests.

Run focused `blood test` cases during development. Finish with `blood check`, `blood lint` and a build of the actual target. The current Wasm probe is a cross-target import test. Run the [two README commands](README.md#run-the-wasm-import-test) for it. Never ship probes in the app.

## Keep the path short

Trace a feature from the view to the state owner and back. Keep rules in Blood, localize visible text in English and French, and reserve platform adapters for OS or native library calls. Exercise stale results and lifecycle changes using controlled synchronization, a timeout and cleanup. Capture Zinc and Graphite on a real device for approval before moving to the next UI slice.

Keep the provider contract, kernel and trust code in the pinned sibling project. Do not copy them into this repository. Do not weaken host policy to accommodate a compiler default. Report untested behavior and distinguish a successful build from a device run.
