import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

/// Bindings for native mask processing library
final class RGBColor extends ffi.Struct {
  @ffi.Uint8()
  external int r;
  @ffi.Uint8()
  external int g;
  @ffi.Uint8()
  external int b;
}

/// Result codes for native functions
class MaskProcessorResult {
  static const int success = 0;
  static const int errorInvalidParams = -1;
  static const int errorMemory = -2;
  static const int errorProcessing = -3;
}

/// Native function typedefs
typedef ProcessStickerNativeC =
    ffi.Int32 Function(
      ffi.Pointer<ffi.Uint8> pixels,
      ffi.Pointer<ffi.Float> mask,
      ffi.Int32 width,
      ffi.Int32 height,
      ffi.Int32 addBorder,
      RGBColor borderColor,
      ffi.Int32 borderWidth,
      ffi.Int32 smoothKernelSize,
    );

typedef ProcessStickerNativeDart =
    int Function(
      ffi.Pointer<ffi.Uint8> pixels,
      ffi.Pointer<ffi.Float> mask,
      int width,
      int height,
      int addBorder,
      RGBColor borderColor,
      int borderWidth,
      int smoothKernelSize,
    );

/// Native library loader and FFI bridge.
///
/// A single fused call ([processSticker]) performs mask smoothing, border
/// distance transform and alpha compositing in native code. Native buffers are
/// reused across calls so a sticker only copies its pixels and mask across the
/// FFI boundary once in each direction.
class NativeMaskProcessor {
  static const int _maxNativeAllocationBytes = 256 * 1024 * 1024;

  static ffi.DynamicLibrary? _lib;
  static ProcessStickerNativeDart? _processStickerOptimized;

  static bool _initialized = false;
  static bool _available = false;

  // Reusable native buffers. Callers copy data in before the call and the
  // result back after it; the buffers survive between stickers of the same
  // (or smaller) size.
  static ffi.Pointer<ffi.Uint8> _pixelsBuffer = ffi.nullptr;
  static int _pixelsCapacity = 0;
  static ffi.Pointer<ffi.Float> _maskBuffer = ffi.nullptr;
  static int _maskCapacity = 0;
  static ffi.Pointer<RGBColor> _borderColorBuffer = ffi.nullptr;

  /// Initialize the native library
  static bool initialize() {
    if (_initialized) return _available;

    try {
      if (Platform.isAndroid) {
        _lib = ffi.DynamicLibrary.open('libflutter_sticker_maker_native.so');
      } else if (Platform.isIOS) {
        _lib = ffi.DynamicLibrary.process();
      } else {
        _initialized = true;
        _available = false;
        return false;
      }

      // Load function pointers
      _processStickerOptimized =
          _lib!
              .lookup<ffi.NativeFunction<ProcessStickerNativeC>>(
                'process_sticker_optimized',
              )
              .asFunction<ProcessStickerNativeDart>();

      _available = true;
    } catch (e) {
      _available = false;
    }

    _initialized = true;
    return _available;
  }

  /// Check if native processing is available
  static bool get isAvailable => _available;

  /// Free the reusable native buffers. The library stays loaded.
  static void dispose() {
    if (_pixelsBuffer != ffi.nullptr) {
      malloc.free(_pixelsBuffer);
      _pixelsBuffer = ffi.nullptr;
      _pixelsCapacity = 0;
    }
    if (_maskBuffer != ffi.nullptr) {
      malloc.free(_maskBuffer);
      _maskBuffer = ffi.nullptr;
      _maskCapacity = 0;
    }
    if (_borderColorBuffer != ffi.nullptr) {
      malloc.free(_borderColorBuffer);
      _borderColorBuffer = ffi.nullptr;
    }
  }

  static int? _checkedElementCount(int width, int height, [int channels = 1]) {
    if (width <= 0 || height <= 0 || channels <= 0) {
      return null;
    }

    final pixelCount = width * height;
    final elementCount = pixelCount * channels;
    if (pixelCount <= 0 || elementCount <= 0) {
      return null;
    }

    return elementCount;
  }

  static bool _canAllocate(int elementCount, int elementSize) {
    if (elementCount <= 0 || elementSize <= 0) {
      return false;
    }

    final maxElements = _maxNativeAllocationBytes ~/ elementSize;
    return elementCount <= maxElements;
  }

  static ffi.Pointer<ffi.Uint8> _ensurePixelsBuffer(int length) {
    if (_pixelsBuffer != ffi.nullptr && _pixelsCapacity >= length) {
      return _pixelsBuffer;
    }
    if (_pixelsBuffer != ffi.nullptr) {
      malloc.free(_pixelsBuffer);
      _pixelsBuffer = ffi.nullptr;
      _pixelsCapacity = 0;
    }
    _pixelsBuffer = malloc.allocate<ffi.Uint8>(length);
    _pixelsCapacity = length;
    return _pixelsBuffer;
  }

  static ffi.Pointer<ffi.Float> _ensureMaskBuffer(int length) {
    if (_maskBuffer != ffi.nullptr && _maskCapacity >= length) {
      return _maskBuffer;
    }
    if (_maskBuffer != ffi.nullptr) {
      malloc.free(_maskBuffer);
      _maskBuffer = ffi.nullptr;
      _maskCapacity = 0;
    }
    // malloc.allocate takes a byte count, not an element count.
    _maskBuffer = malloc.allocate<ffi.Float>(length * ffi.sizeOf<ffi.Float>());
    _maskCapacity = length;
    return _maskBuffer;
  }

  /// Smooth [mask], expand the border and composite onto [pixels] (premultiplied
  /// RGBA) in place. Returns a [MaskProcessorResult] code; [pixels] is only
  /// modified when the call succeeds.
  static int processSticker(
    Uint8List pixels,
    Float32List mask,
    int width,
    int height,
    bool addBorder,
    List<int> borderColorRgb,
    int borderWidth,
    int smoothKernelSize,
  ) {
    if (!_available || _processStickerOptimized == null) {
      return MaskProcessorResult.errorProcessing;
    }

    // Validate input parameters
    if (pixels.isEmpty ||
        mask.isEmpty ||
        width <= 0 ||
        height <= 0 ||
        borderWidth < 0 ||
        smoothKernelSize <= 0 ||
        borderColorRgb.length < 3) {
      return MaskProcessorResult.errorInvalidParams;
    }

    // Validate array sizes
    final expectedPixelCount = _checkedElementCount(width, height, 4);
    final expectedMaskCount = _checkedElementCount(width, height);

    if (expectedPixelCount == null ||
        expectedMaskCount == null ||
        !_canAllocate(expectedPixelCount, ffi.sizeOf<ffi.Uint8>()) ||
        !_canAllocate(expectedMaskCount, ffi.sizeOf<ffi.Float>()) ||
        pixels.length != expectedPixelCount ||
        mask.length != expectedMaskCount) {
      return MaskProcessorResult.errorInvalidParams;
    }

    try {
      final pixelsPtr = _ensurePixelsBuffer(pixels.length);
      final maskPtr = _ensureMaskBuffer(mask.length);
      if (pixelsPtr == ffi.nullptr || maskPtr == ffi.nullptr) {
        return MaskProcessorResult.errorMemory;
      }
      if (_borderColorBuffer == ffi.nullptr) {
        _borderColorBuffer = malloc.allocate<RGBColor>(ffi.sizeOf<RGBColor>());
        if (_borderColorBuffer == ffi.nullptr) {
          return MaskProcessorResult.errorMemory;
        }
      }

      pixelsPtr.asTypedList(pixels.length).setAll(0, pixels);
      maskPtr.asTypedList(mask.length).setAll(0, mask);

      _borderColorBuffer.ref
        ..r = borderColorRgb[0]
        ..g = borderColorRgb[1]
        ..b = borderColorRgb[2];

      final result = _processStickerOptimized!(
        pixelsPtr,
        maskPtr,
        width,
        height,
        addBorder ? 1 : 0,
        _borderColorBuffer.ref,
        borderWidth,
        smoothKernelSize,
      );

      // Copy result back safely
      if (result == MaskProcessorResult.success) {
        pixels.setAll(0, pixelsPtr.asTypedList(pixels.length));
      }

      return result;
    } catch (e) {
      if (kDebugMode) {
        debugPrint('Error in processSticker: $e');
      }
      return MaskProcessorResult.errorProcessing;
    }
  }
}
