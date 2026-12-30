## 0.2.5

This release includes all beta changes since 0.2.2.

- Added iOS SwiftPM support.
- Updated Android Gradle/Kotlin tooling and removed obsolete native libraries.
- Updated `flutter_onnxruntime` to 1.10.0 for reliable iOS/macOS SwiftPM builds.
- Optimized native mask processing with exact Euclidean borders, fused processing, reusable buffers and premultiplied alpha compositing.
- Added matching pure-Dart mask operations and fixed native allocation, cache and resource-management issues.

## 0.2.4-beta.2

- Reworked border generation around an exact Euclidean distance transform: border expansion is now O(pixels) regardless of `borderWidth` and produces a circular, anti-aliased border on every platform.
- Fused mask smoothing, border expansion and compositing into a single native call (`process_sticker_optimized`) with float masks and reused FFI buffers; removed the unimplemented SIMD stub layer.
- Compositing now uses premultiplied source-over alpha, matching the PNG pixel format and the iOS output.
- Added the `MaskOps` pure-Dart fallback with matching math and unit tests.
- Bounded mask cache by total bytes and enforced `StickerDefaults.maxImageSize` when decoding input images.
- Disposed ONNX output tensors and intermediate `ui.Image` instances.
- iOS 17+ native path now shares a single `CIContext` and no longer marks Vision mask generation as background processing.
- Fixed a native mask buffer allocation size that could crash with SIGSEGV on device.
- Updated `flutter_onnxruntime` to 1.10.0, fixing clean iOS/macOS SwiftPM builds that failed to resolve the removed `onnxruntime_extensions` binary artifact.
- Documented that the local checkout folder must be named `flutter_sticker_maker` for the example's SwiftPM path dependency to resolve under current Xcode.

## 0.2.4-beta.1

- Updated Android Gradle and Kotlin build tooling(KGP).
- Updated `flutter_onnxruntime` to 1.9.0.
- Improved package publishing configuration and removed obsolete Android native libraries.

## 0.2.3-beta.1

- Support SwiftPM

## 0.2.2

- Added corner flight overlay style for stickers
- Enhanced native mask processing with improved performance and reliability

## 0.2.1

- Enhanced native sticker processing with fallback for visual effect failures.

## 0.2.0

- Refactored visual effect animation.
- Added `VisualEffectBuilder` for custom overlay implementations.

## 0.1.9

- Enhanced ONNX processing by utilizing pixel image handling and mask generation.
- Improved the overlay effect animation.

## 0.1.8

- Added visual effect feature with `showVisualEffect` parameter. Flutter overlay on ONNX platforms (Android & older iOS). Native SwiftUI overlay on iOS 17+.
- Shows animated overlay with blur effect and mask highlighting during processing.
- Uses SwiftUI and iOS Vision API for smooth animations.

## 0.1.7

- Minimal iOS version raised to 16.0. Minimal Android SDK raised to 24.
- Support 16 KB page sizes for Android X64 devices.
- Fixed image orientation issues on iOS after background removal.

## 0.1.6

- Improved performance for mask processing on iOS and Android.

## 0.1.5

- Fix caching mechanism for processed masks and images.

## 0.1.4

- Updated Android target SDK version to 35.

## 0.1.3

- Enhanced background removal for Android and iOS using ONNX models.
- Added resource management method.

## 0.1.2

- Background removal for Android and the iOS below iOS 17.0 using ONNX models.
- Add compatibility for iOS 15.5+.

## 0.1.1

- Fixed issues with background removal on iOS.
- Improved performance for background removal on Android.

## 0.1.0

- Initial release of flutter_sticker_maker.
- Background removal for iOS using Vision/CoreImage.
- Background removal for Android using MLKit Selfie Segmentation.
- Border support with customizable color and width.
