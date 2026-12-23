# Building components in Blood

Start with the [playback button](../probes/web/frame.blood). Run `./dev test web --verbose` to exercise it in native and Wasm builds. This is a behavior test, not a visual specification.

1. **Choose a primitive.** Use `ui.View` and inspect `ui.kit` first. A button already handles activation and exposes semantics. Reserve custom drawing for content that needs it.
2. **Pass state down.** Give the function a stable key, the current state, localized labels and a typed message. Use the queue occurrence as a row key when a track can appear twice. Keep the same key when the label changes.
3. **Send intent up.** The component emits the supplied message. The probe toggles state locally. In the app, the session owns confirmed playback state and coordinates the mini-player, full player and system controls.
4. **Separate styling from behavior.** Resolve Zinc and Graphite roles in the current view. Keep style IDs frame-local. Use a shared spacing and type scale. Respect reduced motion and avoid running clocks while idle.
5. **Share after testing real uses.** Build the first component beside its feature. Compare compact and expanded layouts before moving it into a shared package. Keep album, episode and chapter semantics distinct.

## First visual review

Build a development-only gallery as real components emerge. Begin with the playback button, artwork and a media row. Include slow, missing and stale artwork, long translated titles, large text, focus, disabled controls and repeated items. Test touch and keyboard input, then verify TalkBack on Android. Check scrolling and transitions on a real device in both themes. Submit Zinc and Graphite screenshots for approval before the next UI slice. Headless labels do not establish platform accessibility.
