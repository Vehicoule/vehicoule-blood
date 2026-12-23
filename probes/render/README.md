# Rendering and input probe

The [same Blood scene](scene.blood) exercises cover art, a favorite icon, a subtitle over synthetic frames and a short chapter. This is a host diagnostic. It does not decode media or implement the product UI.

Run `./dev setup` from the repository root, then `./dev test render`. Headless tests cover touch cancellation, keyboard focus, snapshot restoration, UTF-8 wrapping and a 10,000-row virtual list.

## macOS

Only the focused command `./dev test render` opens an offscreen Metal surface on macOS. It uploads an RGBA cover and replaces a BGRA frame in the same external slot. [Pixel checks](pixels.blood) look for the moving sun, subtitle, heading, artwork and heart. The passage must grow when the text size increases. Captures go to `probes/render/.blood/{graphite,zinc}-{en,fr}.png`.

## Android

On Apple Silicon, install Android SDK platform 36, Build Tools 36.0.0, NDK 30.0.16248370 and JDK 21. The build looks under `$ANDROID_HOME` or `~/Library/Android/sdk` and uses `$JAVA_HOME` or Android Studio’s bundled JDK.

Run `./dev build android` for the ARM64 debug APK at `probes/render/.blood/android/rendercheck.apk`. The build verifies the Blood exports against the pinned host header, signs with a local debug key and checks APK alignment. It does not install or launch the app.

On the Android 14 emulator, switch languages, enlarge the text and change themes. Check that the paragraph reflows and that a cancelled touch never activates a control. Rotate the device and check the same three settings after recreation.

Blood 0.0.19 draws rounded rectangles and single-line text via Vulkan. Its [renderer](https://github.com/anomalyco/blood/blob/v0.0.19/pkg/ui/android/host/vulkan_android.c#L1248-L1255) skips image and icon batches. Expect empty media areas on the stock path. The probe draws the heart as text and measures individual lines for the chapter. The [accessibility callback](https://github.com/anomalyco/blood/blob/v0.0.19/pkg/ui/android/host/native_activity.c#L1171-L1191) discards the semantic tree. TalkBack support and production system insets remain open.
