> Blood UI research is on hold indefinitely ([D63](DECISIONS.md#d63)). Flutter remains the product UI. Keep as design research. The Library prototype was rejected. See the [roadmap](ROADMAP.md).

# User interface

Make playback or reading the primary action. Show the source and make saving and downloading separate choices. If a stream becomes unavailable, keep the item visible and offer another verified source when available.

## Art direction under review

The compact Library at `ba3b7be` was rejected in visual review. Keep it as a rendering and input probe. Its layout, spacing and styling are not a design baseline for other screens.

Use Material 3 Expressive for controls and implement them in Blood. Start with one compact Music layout in Zinc and Graphite. Use the [control references](CONTROLS.md) and Material 3 Design Kit pages **App bars**, **Buttons**, **Lists** and **Navigation** to check geometry, typography and states. FigCraft can read the supplied file. Some vector strokes, variable bindings and prototype actions were lost on import. Check those details against the original before implementing them.

Keep the Flutter media selector, grouped tracks, artwork and mini-player above the bottom navigation. Keep Home, Explore and Library available in Music, Video and Books. Switching to Books should preserve the current destination and keep music playing. Use artwork for color and keep the controls legible with missing or bright covers.

Review the first Library screen with two occurrences of one recording. Mark either as a favorite and check both rows and the mini-player. Remove one occurrence and check that focus can follow the remaining entry and playback continues. The layout still needs visual approval.

Study Home, Library and Player in a single visual direction. Implement Library first. Review compact screens in both themes before adapting navigation to a desktop rail or sidebar. Keep the artwork, track row, mini-player and media selector specific to the app. Add shared buttons, lists, menus and sliders as the screens require them.

## Shared UI

Implement reusable Blood components once for mobile, desktop and any future web client. Share tokens, labels, semantics, actions and interaction states. Compose them by available space and input method. A compact bottom bar and a desktop sidebar can use the same destinations and selection state. Keep window integration, system controls and rendering in the host.

Android and macOS currently share a probe scene. The web probe is separate. Before claiming web parity, run the same component on native hosts and in a browser with keyboard, pointer and accessibility checks.

## Blood components

The [playback button](../probes/web/frame.blood) shows the interaction pattern. The parent supplies a stable key, localized labels, current state and a typed message. The button emits the message. In the app, the session confirms the resulting state.

Build controls for the current screen. Use Flutter widgets and Material 3 Expressive as references for behavior and adapt them to Vehicoule. Choose layout and input patterns for each device. A desktop sidebar and a mobile navigation bar can share destinations.

- Start with `ui.View` and `ui.kit`. Share components once their consumers agree on behavior.
- Key repeated rows by occurrence. Preserve focus when labels or artwork change.
- Keep styles local to the frame. Respect font scaling and reduced motion. Stop animation clocks at rest.

## Motion

Make navigation and player controls work with instant state changes. Provide immediate feedback for press, focus and selection. Leave animated page transitions and mini-player expansion until the main flows are complete.

## Visual review

Verify Zinc (light) and Graphite (dark) in English and French. Include long titles, missing artwork and unavailable sources. Check touch, keyboard focus and TalkBack where applicable.

Run `./dev test web` for headless input and label checks. Inspect scrolling on a real device. Check transitions when implemented. Submit screenshots of both themes for approval before moving to the next UI slice.
