# Working on Vehicoule

Speak French with the user. Write code, documentation and commits in English. Read the [milestones](docs/PLAN.md#milestones) and [decisions](docs/DECISIONS.md) before changing scope. Update the relevant record when the decision or milestone changes. Keep experiments isolated from the installed app and its data.

## Model selection

Follow the [contribution policy](CONTRIBUTING.md#model-policy). Do not use any Claude model for project work, including through delegated tasks, reviews, aliases or automatic fallbacks. A client such as Claude Code may run DeepSeek if it keeps project work off Claude models.

## Verify the API before using it

Use the [repository Blood skill](.agents/skills/blood/SKILL.md) for Blood work. Use the [target-specific commands](README.md#development). The Nix shell provides the reference Wasm tools on Apple Silicon. Use Xcode for native Mac UI tests. Keep Blood, the standard store and upstream host sources on the same release. Treat the installed compiler as the authority for available APIs. From a package directory, use `blood guide list`, `blood guide ffi`, `blood map --sig 'std.json.*'` and `blood show --docs std.json.decode`. For package APIs, resolve the dependency first. If a symbol is missing, inspect the pinned sources or compile a tiny example before designing around it. Record useful discoveries as tests.

Start with `./dev setup` in a fresh checkout. Use `./dev test web`, `./dev test wasm` or `./dev test dev` while iterating. Finish with `./dev check`, `./dev test` and a build of the actual target. Run both Wasm probes when changing their shared build helper. Never ship probes in the app.

## Keep the path short

Read [UI components](docs/UI.md) for UI work. Trace a feature from the view to the state owner and back. Keep rules in Blood, localize visible text in English and French, and reserve platform adapters for OS or native library calls. Exercise stale results and lifecycle changes using controlled synchronization, a timeout and cleanup. Capture Zinc and Graphite on a real device for approval before moving to the next UI slice.

Keep the provider contract, kernel and trust code in the pinned sibling project. Do not copy them into this repository. Do not weaken host policy to accommodate a compiler default. Report untested behavior and distinguish a successful build from a device run.

## Shared instructions

Keep one set of instructions in `AGENTS.md` and shared skills in `.agents/skills/`. If a client lacks automatic discovery, read the linked skill directly. The [upstream skill](https://github.com/anomalyco/blood/tree/v0.0.19/skills/blood) is MIT licensed. Keep its examples, references and license together. The local copy replaces the generic installation section with the pinned project setup and omits upstream compiler maintenance scripts. Check these paths when upgrading Blood.
