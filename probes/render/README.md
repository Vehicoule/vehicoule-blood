# Rendering and input probe

The [same Blood scene](scene.blood) exercises cover art, a favorite icon, subtitles over a short sequence and a short chapter. This is a host diagnostic. It does not implement the product UI.

Run `./dev setup` from the repository root, then `./dev test render`. Headless tests cover touch cancellation, keyboard focus, snapshot restoration, UTF-8 wrapping and a 10,000-row virtual list.

## macOS

The focused command `./dev test render` opens an offscreen Metal surface on macOS. It uploads an RGBA cover and replaces a BGRA frame eight times in the same external slot. [Pixel checks](pixels.blood) look for the moving sun, subtitle, heading, artwork and heart. The passage must grow when the text size increases. Captures go to `probes/render/.blood/{graphite,zinc}-{en,fr}.png`.

## Android

On Apple Silicon, install Android SDK platform 36, Build Tools 36.0.0, NDK 30.0.16248370 and JDK 21. The build looks under `$ANDROID_HOME` or `~/Library/Android/sdk` and uses `$JAVA_HOME` or Android Studio’s bundled JDK.

Run `./dev build android` for the ARM64 debug APK at `probes/render/.blood/android/rendercheck.apk`. The build verifies the Blood exports against the pinned host header, signs with a local debug key and checks APK alignment. It does not install or launch the app.

On the Android 14 emulator, switch languages, enlarge the text and change themes. Check that the paragraph reflows and that a cancelled touch never activates a control. Rotate the device and check the same three settings after recreation.

Blood 0.0.19 draws rounded rectangles and single-line text via Vulkan. Its [renderer](https://github.com/anomalyco/blood/blob/v0.0.19/pkg/ui/android/host/vulkan_android.c#L1248-L1255) skips image and icon batches. Expect empty media areas on the stock path. The probe draws the heart as text and measures individual lines for the chapter. The [accessibility callback](https://github.com/anomalyco/blood/blob/v0.0.19/pkg/ui/android/host/native_activity.c#L1171-L1191) discards the semantic tree. Production system insets remain open.

### Optional Vulkan textures

Run `./dev build android-textures` for `probes/render/.blood/android/texture/rendercheck.apk`. All variants use the same application ID and debug key. Installing one replaces the previous build.

The [build step](android/texture/prepare.sh) compiles two shaders and patches a generated copy of the pinned host. It fails if the expected insertion points change. The package cache and stock APK stay untouched.

The pass stages a cover and nine synthetic RGBA frames during renderer creation. Changing themes drives a 10 fps sequence over 800 ms. The host overwrites a single video image after prior fragment reads and switches subtitle at 400 ms. The frame clock skips late samples and stops at the endpoint. Check the rounded corners, subtitle and sun position (left in Graphite, right in Zinc). Switch languages, enlarge the text and return from the background. The same settings and image should remain visible. This exercises composition only. Filter logcat by `VehicouleProbe` to check submitted samples in either direction and verify that transfers stop at rest. The log records queue submission, not display timing.

### H.264 fixture

Both commands require FFmpeg with libx264. The [fixture](fixture.sh) produces nine 320×180 frames at 10 fps with a moving disc. The second subtitle starts at sample five.

- `./dev test video` decodes to BGRA with FFmpeg on macOS. Blood reads exactly nine frames, uploads them to one Metal slot and checks the rendered pixels after each update. Inspect `probes/render/.blood/decoded-metal.png`.
- `./dev build android-video` packages the MP4 in `probes/render/.blood/android/video/rendercheck.apk`. MediaCodec decodes to an image reader. Check logcat for `VehicouleProbe: verified nine decoded frames`, then change themes in both directions. Missing video or a `VehicouleDecode` error means the check failed. There is no synthetic fallback.

The Android probe predecodes this fixed clip during renderer creation and checks timestamps, plane bounds and disc positions before drawing. Its polling deadline cannot interrupt blocking codec calls. Production playback still needs off-thread decoding, bounded frame ownership, cancellation, audio synchronization and device measurements.

### Android accessibility

Run `./dev build android-access` for `probes/render/.blood/android/access/rendercheck.apk`. This variant combines the synthetic Vulkan sequence with a [NativeActivity subclass](android/access/ProbeActivity.java). Blood owns layout, drawing and actions. The [JNI bridge](android/access/bridge.h) copies the visible semantic records and their UTF-8 text into transparent Android views. A press returns through a generation-checked activity token and Blood node ID.

On Android 14, inspect the three buttons, title, chapter and subtitle in the accessibility tree. Activate the language, size and theme controls. Check that the labels and bounds follow the scene after backgrounding. The probe covers labels and buttons only. TalkBack traversal, focus announcements, scroll actions, system font scaling and allocation costs still need device tests.

## Upstream trial

Tested Vehicoule `8313f64` against [Blood f3deca8c](https://github.com/anomalyco/blood/tree/f3deca8c604d8f4a3f60a7b20d682126fbcb5818) on Apple Silicon. Keep the 0.0.19 release pin. The candidate improves wrapping but still needs both Android bridges.

- **Text.** In the candidate only, removing `wrap_chapter` and its call let the existing `text_box` draw the entire passage. The Android 14 emulator showed three lines in French at normal size and four at the larger setting. The accessibility tree exposed one paragraph. Enlarged English text also fit. Retest system font scaling on hardware.
- **Rendering.** The stock [Vulkan host](https://github.com/anomalyco/blood/blob/f3deca8c604d8f4a3f60a7b20d682126fbcb5818/pkg/ui/android/host/vulkan_android.c#L1253) still skips images and icons. Both media areas were empty. With the optional pass, MediaCodec verified all nine frames and the subtitle changed. The [accessibility callback](https://github.com/anomalyco/blood/blob/f3deca8c604d8f4a3f60a7b20d682126fbcb5818/pkg/ui/android/host/native_activity.c#L1344) still discards updates. The optional bridge exposed all three controls.
- **Build.** Checks, native tests, both Wasm probes, offscreen Metal and decoded video passed. All four Android builds initially rejected an NDK header outside the UI package. Blood [discovers compiler headers](https://github.com/anomalyco/blood/blob/f3deca8c604d8f4a3f60a7b20d682126fbcb5818/compiler/emit/native/probe/paths.blood) relative to a compiler in a `bin` directory. All four built with `android/cc` copied to a temporary `bin/cc`, sibling `lib/clang` and `include` linked to the NDK LLVM distribution's `lib/clang` and `sysroot/usr/include`, and `BLOOD_CC` set to that copy.

For a repeat trial, build `blood.drive.main` from the candidate and use it to seal a fresh standard store with `build --std-store`. Select it with `BLOOD_STD_STORE`. Both compilers report 0.0.19, so verify their build IDs (release `54f5e63e`, trial `a8c66256`). In a disposable checkout, replace direct `.Blood` dependencies with `.Git` sources at the same revision and package paths. Run `blood pkg lock` in both UI probes and verify every locked commit before running `./dev setup`.

## Compact Library review

On macOS, run `./dev library` for an interactive Graphite window in French. Pass `graphite-fr`, `graphite-en`, `zinc-fr` or `zinc-en` to choose another combination. Try the favorite in either Solstice row, pause and resume, then resize the window and scroll. Closing the window discards the fixture state.

Run `./dev test library` to open a visible window, send pointer events to Pause through the host event queue, quit and verify the paused session. The default tests remain offscreen.

Run `./dev test render` on macOS to also produce `.blood/library-{graphite,zinc}-{en,fr}.png` at 412 × 800 points. The [scene](library.blood) reads a seeded in-memory application and device catalog. The two Solstice rows and mini-player share one favorite. The second cover uses a square crop of the sea fixture. Sillage has no available source.

The [input test](library_tests.blood) drives the same scene with a fake shell. It removes the first occurrence through the application while the second has focus, then replaces the scene. The transport changes model state only. Navigation and the media label are visual references. The Android probe starts in diagnostics. Choose the theme and language, then tap **Bibliothèque** or **Library**. Tap **Retour** or **Back** in the header to return. Each visit creates a fresh library. Android recreation restores the diagnostic settings only. The Library uses music notes for artwork and text hearts for favorites because the stock Vulkan host skips images and system symbols. The host route tests simulate taps. Verify glyphs, wrapping, insets and accessibility on a device before approving the layout.
