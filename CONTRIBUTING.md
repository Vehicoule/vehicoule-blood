# Contributing to Vehicoule

Vehicoule is a local-first music player, video player and reader. The repository currently has a development CLI and two small, runnable experiments. You can work on all three without an Android device or a media library.

## Run your first test

Follow the [toolchain instructions](README.md#development), then run these commands from the repository root.

```sh
./dev setup
./dev test web --verbose
```

The test clicks a play button and checks that both “Play” and “Lire” become “Pause”. Expect two passes, `web.native` and `web.wasm`. Both run without a window. If setup fails, include `./dev doctor` output with your report.

## Find the code

| If you want to change… | Start here | Run while editing |
| --- | --- | --- |
| Commands, diagnostics or exit codes | [CLI and argument tests](tools/dev/main.blood) | `./dev test dev` |
| A control, its label or its response to input | [Blood view and click test](probes/web/frame.blood) | `./dev test web` |
| How a plugin calls the host | [Guest](probes/wasm/lib.blood) and [host assertions](probes/wasm/check.mjs) | `./dev test wasm` |

For a small first change, extend the click test to press the button twice. Verify that the second click restores the original label in each language. Use the control's current bounds so the test survives a layout change.

For larger work, check the [current milestone](docs/PLAN.md#milestones) and [engineering decisions](docs/DECISIONS.md). If you want to change a shared interface, describe a user action that the current design cannot handle and the result you expect.

## Report a bug

Give the smallest sequence that reproduces the problem, the expected result and what happened instead. Include the commit, platform and failing command. Use a synthetic fixture if a file is needed. Remove private paths, signed URLs and credentials from logs.

## Submit a change

Keep the patch focused on one observable behavior. For a bug fix, add a test that fails before the fix. For timing bugs, control the order of events so the failure reproduces without sleeps. Write code, documentation and commit messages in English.

Run `./dev check` and `./dev test` before submitting. In the pull request, explain what changed for the user or developer, how you verified it and what remains untested.

- **UI changes** should include English and French labels. For visible app changes, follow the [Zinc and Graphite review guide](docs/UI.md#first-visual-review).
- **Performance changes** should include before and after measurements on the same device, build mode and workload.
- **Architecture changes** should update the decision record when they affect how other contributors work.

## Model policy

Do not use Claude models for any project work, including delegated tasks, reviews and automatic fallbacks. This applies across all clients and providers. Claude Code with DeepSeek is allowed if no project work reaches a Claude model.
