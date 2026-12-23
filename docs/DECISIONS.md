# Engineering decisions

Record decisions when they change how another contributor should work. Use **Accepted** for the current direction and **Trial** for a choice awaiting evidence. When a decision changes, mark the old entry superseded and link its replacement. Track progress in the [milestones](PLAN.md#milestones).

## 2026-12-23

| ID | State | Decision and reason | When to revisit |
| --- | --- | --- | --- |
| D01 | Accepted | Give music, video and books independent completion criteria on Android and desktop. Share identity and storage while keeping transport, reading and navigation lifetimes separate. | Prove the cross-media journey before fixing the schema. |
| D02 | Accepted | Pin the Blood 0.0.19 release, standard store, packages, host sources and skill together. The pre-alpha can change between commits. | Test new releases separately. Use a specific development commit when it fixes a reproduced blocker and the probes pass. |
| D03 | Accepted | Use a Blood CLI behind a POSIX launcher. Keep Nix optional on Apple Silicon and use native platform SDKs. The Xcode SDK works around the Nix SDK header issue. | Recheck clean setup and both probe targets after toolchain changes. |
| D04 | Accepted | Own the core and UI in Blood. Compose typed, stateless controls on top of Blood primitives. Reserve native code for platform and library integration. | Promote a control to the shared kit when two real consumers agree on its behavior. |
| D05 | Trial | Start Android with NativeActivity and Vulkan for direct surface access. Keep the media service independent of the activity. | Evaluate SurfaceView if subtitles, compositing, TalkBack, input or lifecycle tests fail. Compare equivalent workloads before claiming a speed advantage. |
| D06 | Trial | Keep Wasm as the first candidate for independently updated providers. Preserve host-enforced limits, revocation and network policy. | Compare a complete provider, runtime size, conformance and cold start. Guest language and runtime are separate choices. |
| D07 | Trial | Keep the browser as a portability test while qualifying the native targets. | Validate real artwork, keyboard input, storage, audio and browser network policy before promising a web release. |
| D08 | Accepted | Maintain one `AGENTS.md` and one `.agents/skills/` directory for all clients. | Point clients without automatic discovery at the shared files. |
| D09 | Accepted | Exclude every Claude model from project work, regardless of client or provider. DeepSeek through Claude Code is allowed when no task reaches Claude. | Verify routing when changing providers, subagents or fallbacks. |

## Pending licensing decision

The intended project license should exclude the use of Vehicoule materials with Claude models across clients. The [contribution policy](../CONTRIBUTING.md#model-policy) already applies to project work. It does not impose downstream license terms. Before distribution, choose terms for project-owned material and review their scope, enforceability, dependency compatibility and impact on [F-Droid inclusion](https://f-droid.org/en/docs/Inclusion_Policy/). Preserve upstream license notices.

## Other open choices

SQLite, playback engines and book renderers still need comparative tests. Agent providers, API credentials and personal usage budgets are outside the product configuration.
