# User interface

Make playback or reading the primary action. Show the source and make saving and downloading separate choices. If a stream becomes unavailable, keep the item visible and offer another verified source when available.

## Art direction under review

Compare two mobile home screens with the same content. The expressive design emphasizes shaped controls and selection. The immersive design extends artwork behind the interface. Start from black and white, vary tint and contrast, and test continuous-curvature (G2) corners against the device silhouette.

Keep Home, Explore and Library available in Music, Video and Books. Test switching media without losing the current destination or interrupting music when opening a book. The selector placement and palette remain open.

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
