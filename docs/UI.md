# User interface

Make playback or reading the primary action. Show the source and make saving and downloading separate choices. If a stream becomes unavailable, keep the item visible and offer another verified source when available.

## Art direction under review

Use the Flutter compact layout as the starting point for the mobile Home study. Keep the media selector, grouped tracks, asymmetric discovery covers and separate circular playback control. Test extending the featured artwork behind the title and fading it into the page. Preserve contrast for the labeled playback action over light, dark and missing artwork.

Keep Zinc and Graphite controls neutral. Test continuous-curvature (G2) corners against the host renderer. The combined design is still under review.

Keep Home, Explore and Library available in Music, Video and Books. Test switching media without losing the current destination or interrupting music when opening a book. The selector placement and palette remain open.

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
