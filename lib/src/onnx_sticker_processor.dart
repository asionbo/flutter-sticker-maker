import 'dart:math' as math;
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:flutter_sticker_maker/src/constants.dart';
import 'package:flutter_sticker_maker/src/mask_ops.dart';
import 'package:flutter_sticker_maker/src/native_mask_processor.dart';
import 'dart:ui' as ui;
import 'dart:developer' as dev;

import 'package:flutter_sticker_maker/src/pixel_image.dart';

/// Memory pool for reusing byte arrays
class _MemoryPool {
  static final Map<int, List<Uint8List>> _pools = {};
  static const int _maxPoolSize = 5;

  static Uint8List getBuffer(int size) {
    final pool = _pools[size];
    if (pool != null && pool.isNotEmpty) {
      return pool.removeLast();
    }
    return Uint8List(size);
  }

  static void returnBuffer(Uint8List buffer) {
    final size = buffer.length;
    final pool = _pools.putIfAbsent(size, () => <Uint8List>[]);
    if (pool.length < _maxPoolSize) {
      // The compositing pass overwrites every channel of every pixel, so a
      // pooled buffer does not need to be cleared before it is reused.
      pool.add(buffer);
    }
  }

  static void clear() {
    _pools.clear();
  }
}

/// Cache for processed masks and resized images
class _ProcessingCache {
  static final Map<String, Float32List> _maskCache = {};
  static final Map<String, ui.Image> _imageCache = {};
  static const int _maxCacheSize = 10;
  static const int _maxMaskCacheBytes = 64 * 1024 * 1024;
  static int _maskCacheBytes = 0;

  static String _generateKey(Uint8List data, int width, int height) {
    const int fnvOffset = 0x811C9DC5;
    const int fnvPrime = 0x01000193;
    const int mask32 = 0xFFFFFFFF;

    int hash = fnvOffset;
    hash = ((hash ^ width) * fnvPrime) & mask32;
    hash = ((hash ^ height) * fnvPrime) & mask32;
    hash = ((hash ^ data.length) * fnvPrime) & mask32;

    final step = math.max(1, data.length ~/ 4096);
    for (int i = 0; i < data.length; i += step) {
      hash = ((hash ^ data[i]) * fnvPrime) & mask32;
    }

    if (data.isNotEmpty) {
      hash = ((hash ^ data[data.length - 1]) * fnvPrime) & mask32;
    }

    return '${width}x${height}_${hash.toRadixString(16)}';
  }

  static Float32List? getMask(String key) => _maskCache[key];

  static void putMask(String key, Float32List mask) {
    final maskBytes = mask.lengthInBytes;
    if (maskBytes > _maxMaskCacheBytes) {
      // Too large to cache - avoid pinning a full-resolution mask in memory.
      return;
    }
    final existing = _maskCache.remove(key);
    if (existing != null) {
      _maskCacheBytes -= existing.lengthInBytes;
    }
    while (_maskCache.isNotEmpty &&
        (_maskCache.length >= _maxCacheSize ||
            _maskCacheBytes + maskBytes > _maxMaskCacheBytes)) {
      final oldKey = _maskCache.keys.first;
      final oldMask = _maskCache.remove(oldKey);
      if (oldMask != null) {
        _maskCacheBytes -= oldMask.lengthInBytes;
      }
    }
    _maskCache[key] = mask;
    _maskCacheBytes += maskBytes;
  }

  static ui.Image? getImage(String key) => _imageCache[key];

  static void putImage(String key, ui.Image image) {
    if (_imageCache.length >= _maxCacheSize) {
      final oldKey = _imageCache.keys.first;
      _imageCache[oldKey]?.dispose();
      _imageCache.remove(oldKey);
    }
    _imageCache[key] = image;
  }

  static void clear() {
    _imageCache.values.forEach((image) => image.dispose());
    _maskCache.clear();
    _imageCache.clear();
    _maskCacheBytes = 0;
  }
}

/// ONNX-based implementation for background removal and sticker creation
class OnnxStickerProcessor {
  static OrtSession? _session;
  static bool _isInitialized = false;
  static bool _isInitializing = false;

  /// Box-blur kernel used to soften the raw mask before thresholding.
  static const int _smoothKernelSize = 3;

  // Pre-computed constants for better performance
  static const mean = [0.485, 0.456, 0.406];
  static const invStd = [1.0 / 0.229, 1.0 / 0.224, 1.0 / 0.225];

  /// Initialize the ONNX session with the segmentation model
  static Future<void> initialize() async {
    if (_isInitialized || _isInitializing) return;

    _isInitializing = true;
    try {
      /// Initialize the ONNX runtime environment.
      await initializeOrt();

      /// Initialize native mask processor
      final nativeAvailable = NativeMaskProcessor.initialize();
      if (kDebugMode) {
        dev.log(
          'Native mask processor available: $nativeAvailable',
          name: "FlutterStickerMaker",
        );
      }

      _isInitialized = true;
    } catch (e) {
      _isInitialized = false;
      throw Exception('Failed to initialize ONNX model: $e');
    } finally {
      _isInitializing = false;
    }
  }

  static Future<void> initializeOrt() async {
    try {
      /// Create the ONNX session.
      await _createSession();
    } catch (e) {
      dev.log(e.toString(), name: "FlutterStickerMaker");
    }
  }

  /// Creates an ONNX session using the model from assets.
  static Future<void> _createSession() async {
    try {
      /// Session configuration options.
      final ort = OnnxRuntime();

      /// Load the model as a raw asset.
      _session = await ort.createSessionFromAsset(
        StickerDefaults.onnxModelPath,
      );

      final modelMetadata = await _session!.getMetadata();
      final List<Map<String, dynamic>> inputInfo =
          await _session!.getInputInfo();
      final List<Map<String, dynamic>> outputInfo =
          await _session!.getOutputInfo();

      // print model details for debugging
      if (kDebugMode) {
        dev.log(
          'ONNX model metadata: ${modelMetadata.toMap()}',
          name: "FlutterStickerMaker",
        );
        dev.log(
          'ONNX model input info: $inputInfo',
          name: "FlutterStickerMaker",
        );
        dev.log(
          'ONNX model output info: $outputInfo',
          name: "FlutterStickerMaker",
        );
      }

      if (kDebugMode) {
        dev.log(
          'ONNX session created successfully.',
          name: "FlutterStickerMaker",
        );
      }
    } catch (e) {
      if (kDebugMode) {
        dev.log('Error creating ONNX session: $e', name: "FlutterStickerMaker");
      }
    }
  }

  static Future<PixelImage?> getPixelsFromImage(Uint8List imageBytes) async {
    // Decode the input image, downscaling when it exceeds the recommended
    // maximum size so the full-resolution mask stages stay bounded.
    final buffer = await ui.ImmutableBuffer.fromUint8List(imageBytes);
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    try {
      final maxDimension = math.max(descriptor.width, descriptor.height);
      int targetWidth = descriptor.width;
      int targetHeight = descriptor.height;
      if (maxDimension > StickerDefaults.maxImageSize) {
        final scale = StickerDefaults.maxImageSize / maxDimension;
        targetWidth = math.max(1, (descriptor.width * scale).round());
        targetHeight = math.max(1, (descriptor.height * scale).round());
      }

      final codec = await descriptor.instantiateCodec(
        targetWidth: targetWidth,
        targetHeight: targetHeight,
      );
      try {
        final frame = await codec.getNextFrame();
        final image = frame.image;
        try {
          final byteData = await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          );
          if (byteData == null) return null;

          final width = image.width;
          final height = image.height;
          final pixels = byteData.buffer.asUint8List(
            byteData.offsetInBytes,
            byteData.lengthInBytes,
          );
          return PixelImage(width: width, height: height, pixels: pixels);
        } finally {
          image.dispose();
        }
      } finally {
        codec.dispose();
      }
    } finally {
      descriptor.dispose();
      buffer.dispose();
    }
  }

  /// Create a sticker using ONNX-based background removal
  static Future<Uint8List?> makeSticker(
    Uint8List imageBytes, {
    bool addBorder = true,
    String borderColor = '#FFFFFF',
    double borderWidth = 12.0,
  }) async {
    // Only initialize if not already done
    if (!_isInitialized) {
      await initialize();
    }

    try {
      // Decode the input image
      final pixelImage = await getPixelsFromImage(imageBytes);
      if (pixelImage == null) {
        throw Exception('Failed to decode image for processing');
      }

      final mask = await _getMaskFromPixels(
        pixelImage.pixels,
        pixelImage.width,
        pixelImage.height,
      );

      // Apply the mask and create the sticker with async processing
      final stickerBytes = await _applyStickerEffectsAsync(
        pixelImage.pixels,
        mask,
        pixelImage.width,
        pixelImage.height,
        addBorder: addBorder,
        borderColor: borderColor,
        borderWidth: borderWidth,
      );

      return stickerBytes;
    } catch (e) {
      throw Exception('ONNX sticker processing failed: $e');
    }
  }

  /// Generate mask from image bytes
  static Future<Float32List> generateMask(PixelImage pixelImage) async {
    // Only initialize if not already done
    if (!_isInitialized) {
      await initialize();
    }

    try {
      return await _getMaskFromPixels(
        pixelImage.pixels,
        pixelImage.width,
        pixelImage.height,
      );
    } catch (e) {
      throw Exception('Failed to generate mask: $e');
    }
  }

  /// Apply sticker effect using existing mask
  static Future<Uint8List?> applyStickerEffect(
    PixelImage pixelImage,
    Float32List mask, {
    bool addBorder = true,
    String borderColor = '#FFFFFF',
    double borderWidth = 12.0,
  }) async {
    // Only initialize if not already done
    if (!_isInitialized) {
      await initialize();
    }

    try {
      // Apply the mask and create the sticker with async processing
      final stickerBytes = await _applyStickerEffectsAsync(
        pixelImage.pixels,
        mask,
        pixelImage.width,
        pixelImage.height,
        addBorder: addBorder,
        borderColor: borderColor,
        borderWidth: borderWidth,
      );

      return stickerBytes;
    } catch (e) {
      throw Exception('Failed to apply sticker effect: $e');
    }
  }

  static Future<Float32List> _getMaskFromPixels(
    Uint8List pixels,
    int width,
    int height,
  ) async {
    // Generate unique cache key for this specific image
    final cacheKey = _ProcessingCache._generateKey(pixels, width, height);
    final cachedMask = _ProcessingCache.getMask(cacheKey);

    if (cachedMask != null) {
      if (kDebugMode) {
        dev.log(
          'Using cached mask for key: $cacheKey',
          name: "FlutterStickerMaker",
        );
      }
      return cachedMask;
    } else {
      final mask = await _runOnnxInference(pixels, width, height);
      _ProcessingCache.putMask(cacheKey, mask);
      return mask;
    }
  }

  /// Run ONNX model inference for background segmentation
  static Future<Float32List> _runOnnxInference(
    Uint8List pixels,
    int width,
    int height,
  ) async {
    final session = _session;
    if (session == null) {
      throw Exception('ONNX session not initialized');
    }

    try {
      // Preprocess image for ONNX model input with memory pooling
      final inputTensor = await _preprocessImageForOnnxOptimized(
        pixels,
        width,
        height,
      );

      // Run inference with correct input name
      final inputs = {'input.1': inputTensor};
      final mapOutputs = await session.run(inputs);

      try {
        final outputs = mapOutputs.values.toList();

        // Extract mask from output
        return await _postprocessOnnxOutputOptimized(outputs, width, height);
      } finally {
        inputTensor.dispose();
        for (final output in mapOutputs.values) {
          await output.dispose();
        }
      }
    } catch (e) {
      if (kDebugMode) {
        dev.log('ONNX inference failed: $e', name: "FlutterStickerMaker");
      }
      throw Exception('ONNX inference failed: $e');
    }
  }

  /// Optimized preprocessing with memory pooling and efficient operations
  static Future<OrtValue> _preprocessImageForOnnxOptimized(
    Uint8List pixels,
    int originalWidth,
    int originalHeight,
  ) async {
    const modelInputSize = 320;
    final cacheKey = _ProcessingCache._generateKey(
      pixels,
      originalWidth,
      originalHeight,
    );

    // Try to get cached resized image
    ui.Image? resizedImage = _ProcessingCache.getImage(cacheKey);

    if (resizedImage == null) {
      // Convert to ui.Image first
      final completer = Completer<ui.Image>();
      ui.decodeImageFromPixels(
        pixels,
        originalWidth,
        originalHeight,
        ui.PixelFormat.rgba8888,
        completer.complete,
      );
      final originalImage = await completer.future;

      // Resize image
      resizedImage = await _resizeImageToModelOptimized(
        originalImage,
        modelInputSize,
      );

      _ProcessingCache.putImage(cacheKey, resizedImage);
      originalImage.dispose();
    }

    // Convert to normalized tensor data with pooled buffer
    final normalizedData = await _imageToFloatTensorOptimized(
      resizedImage,
      modelInputSize,
    );

    // Create tensor with shape [1, 3, 320, 320] (NCHW format)
    final inputShape = [1, 3, modelInputSize, modelInputSize];
    OrtValue inputTensor = await OrtValue.fromList(normalizedData, inputShape);

    return inputTensor;
  }

  /// Optimized image resizing using direct pixel manipulation
  static Future<ui.Image> _resizeImageToModelOptimized(
    ui.Image image,
    int targetSize,
  ) async {
    // Use a more efficient resizing approach for better performance
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final paint =
        ui.Paint()
          ..filterQuality =
              ui
                  .FilterQuality
                  .medium // Balanced quality/performance
          ..isAntiAlias = false; // Faster rendering

    final srcRect = ui.Rect.fromLTWH(
      0,
      0,
      image.width.toDouble(),
      image.height.toDouble(),
    );
    final dstRect = ui.Rect.fromLTWH(
      0,
      0,
      targetSize.toDouble(),
      targetSize.toDouble(),
    );
    canvas.drawImageRect(image, srcRect, dstRect, paint);

    final picture = recorder.endRecording();
    return picture.toImage(targetSize, targetSize);
  }

  /// Optimized tensor conversion with memory pooling
  static Future<Float32List> _imageToFloatTensorOptimized(
    ui.Image image,
    int modelInputSize,
  ) async {
    final byteData = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (byteData == null) throw Exception("Failed to get image ByteData");

    final rgbaBytes = byteData.buffer.asUint8List();
    final pixelCount = modelInputSize * modelInputSize;

    // Always create new buffer to prevent data contamination
    final bufferSize = pixelCount * 3;
    final floats = Float32List(bufferSize);

    // Pre-compute division

    // Optimized loop with direct array access
    for (int i = 0; i < pixelCount; i++) {
      final baseIndex = i * 4;
      floats[i] =
          (rgbaBytes[baseIndex] * 0.00392156862745098 - mean[0]) *
          invStd[0]; // R (1/255 = 0.00392...)
      floats[pixelCount + i] =
          (rgbaBytes[baseIndex + 1] * 0.00392156862745098 - mean[1]) *
          invStd[1]; // G
      floats[2 * pixelCount + i] =
          (rgbaBytes[baseIndex + 2] * 0.00392156862745098 - mean[2]) *
          invStd[2]; // B
    }

    return floats;
  }

  static Future<Float32List> _postprocessOnnxOutputOptimized(
    List<OrtValue> outputs,
    int targetWidth,
    int targetHeight,
  ) async {
    if (outputs.isEmpty) {
      throw Exception('No output from ONNX model');
    }

    final outputTensor = await outputs.last.asList();

    final flatMask = _extractMaskDataOptimized(outputTensor);
    final modelOutputHeight = _extractMaskRows(
      outputTensor,
      fallbackLength: flatMask.length,
    );
    final modelOutputWidth = flatMask.length ~/ modelOutputHeight;

    // Use optimized resize with pre-computed lookup tables
    return _resizeMaskBilinearOptimized(
      flatMask,
      modelOutputWidth,
      modelOutputHeight,
      targetWidth,
      targetHeight,
    );
  }

  static dynamic _extractMaskTensor(dynamic outputTensor) {
    if (outputTensor is List && outputTensor.isNotEmpty) {
      if (outputTensor[0] is List && outputTensor[0][0] is List) {
        return outputTensor[0][0];
      } else if (outputTensor[0] is List) {
        return outputTensor[0];
      }
      throw Exception('Unexpected output tensor format');
    }
    throw Exception('Invalid output tensor structure');
  }

  static int _extractMaskRows(
    dynamic outputTensor, {
    required int fallbackLength,
  }) {
    final maskData = _extractMaskTensor(outputTensor);
    if (maskData is List && maskData.isNotEmpty && maskData[0] is List) {
      return maskData.length;
    }
    final side = math.sqrt(fallbackLength).round();
    return side > 0 ? side : 1;
  }

  /// Optimized mask data extraction into a compact float buffer
  static Float32List _extractMaskDataOptimized(dynamic outputTensor) {
    final maskData = _extractMaskTensor(outputTensor);
    if (maskData is! List || maskData.isEmpty) {
      throw Exception('Invalid output tensor structure');
    }

    final first = maskData[0];
    if (first is List) {
      final rows = maskData.length;
      final cols = first.length;
      final flatMask = Float32List(rows * cols);
      int index = 0;
      for (final row in maskData) {
        final rowList = row as List;
        for (int x = 0; x < cols; x++) {
          flatMask[index++] = (rowList[x] as num).toDouble();
        }
      }
      return flatMask;
    }

    final flatMask = Float32List(maskData.length);
    for (int i = 0; i < maskData.length; i++) {
      flatMask[i] = (maskData[i] as num).toDouble();
    }
    return flatMask;
  }

  /// Optimized bilinear resize with pre-computed x lookup tables
  static Float32List _resizeMaskBilinearOptimized(
    Float32List mask,
    int sourceWidth,
    int sourceHeight,
    int targetWidth,
    int targetHeight,
  ) {
    final resized = Float32List(targetWidth * targetHeight);

    // Pre-compute scaling factors
    final scaleX = sourceWidth / targetWidth;
    final scaleY = sourceHeight / targetHeight;

    final x1s = Int32List(targetWidth);
    final x2s = Int32List(targetWidth);
    final wxs = Float64List(targetWidth);
    for (int x = 0; x < targetWidth; x++) {
      final srcX = x * scaleX;
      final x1 = srcX.floor();
      final x2 = (x1 + 1).clamp(0, sourceWidth - 1);
      x1s[x] = x1;
      x2s[x] = x2;
      wxs[x] = srcX - x1;
    }

    for (int y = 0; y < targetHeight; y++) {
      final srcY = y * scaleY;
      final y1 = srcY.floor();
      final y2 = (y1 + 1).clamp(0, sourceHeight - 1);
      final wy = srcY - y1;
      final wy1 = 1.0 - wy;

      final row1 = y1 * sourceWidth;
      final row2 = y2 * sourceWidth;
      final outRow = y * targetWidth;

      for (int x = 0; x < targetWidth; x++) {
        final x1 = x1s[x];
        final x2 = x2s[x];
        final wx = wxs[x];
        final wx1 = 1.0 - wx;

        final q11 = mask[row1 + x1];
        final q21 = mask[row1 + x2];
        final q12 = mask[row2 + x1];
        final q22 = mask[row2 + x2];

        resized[outRow + x] =
            q11 * wx1 * wy1 + q21 * wx * wy1 + q12 * wx1 * wy + q22 * wx * wy;
      }
    }

    return resized;
  }

  /// Applies the sticker mask and border to the decoded pixels.
  static Future<Uint8List> _applyStickerEffectsAsync(
    Uint8List pixels,
    Float32List mask,
    int width,
    int height, {
    required bool addBorder,
    required String borderColor,
    required double borderWidth,
  }) async {
    // Use memory pool for result buffer
    final result = _MemoryPool.getBuffer(width * height * 4);
    final borderColorRgb = _parseBorderColorOptimized(borderColor);
    final borderWidthInt = borderWidth.round();

    try {
      // Copy pixels to result buffer first
      result.setAll(0, pixels);

      // Try the fused native pipeline first: smoothing, border distance
      // transform and compositing in a single FFI call.
      var usedNative = false;
      if (NativeMaskProcessor.isAvailable) {
        final nativeResult = NativeMaskProcessor.processSticker(
          result,
          mask,
          width,
          height,
          addBorder,
          borderColorRgb,
          borderWidthInt,
          _smoothKernelSize,
        );

        if (nativeResult == MaskProcessorResult.success) {
          usedNative = true;
          if (kDebugMode) {
            dev.log(
              'Used native sticker processing',
              name: "FlutterStickerMaker",
            );
          }
        } else if (kDebugMode) {
          dev.log(
            'Native sticker processing failed, using Dart fallback',
            name: "FlutterStickerMaker",
          );
        }
      }

      if (!usedNative) {
        await _applyStickerEffectsDart(
          result,
          mask,
          width,
          height,
          addBorder,
          borderColorRgb,
          borderWidthInt,
        );
      }

      // Convert RGBA bytes back to PNG format
      final pngBytes = await _encodeToPng(result, width, height);
      return pngBytes;
    } finally {
      // Return buffer to pool
      _MemoryPool.returnBuffer(result);
    }
  }

  /// Dart fallback implementation for sticker effects. Mirrors the native
  /// pipeline: smooth mask, compute border coverage via a distance transform,
  /// then composite.
  static Future<void> _applyStickerEffectsDart(
    Uint8List pixels,
    Float32List mask,
    int width,
    int height,
    bool addBorder,
    List<int> borderColorRgb,
    int borderWidthInt,
  ) async {
    final smoothedMask = MaskOps.smooth(mask, width, height, _smoothKernelSize);
    await Future.delayed(Duration.zero);

    final drawBorder = addBorder && borderWidthInt > 0;
    Float32List? coverage;
    if (drawBorder) {
      coverage = MaskOps.expandCoverage(
        smoothedMask,
        width,
        height,
        borderWidthInt,
      );
      await Future.delayed(Duration.zero);
    }

    // Process in chunks to avoid blocking the main thread
    const chunkSize = 10000; // Process 10k pixels at a time
    final totalPixels = width * height;

    for (int chunk = 0; chunk < totalPixels; chunk += chunkSize) {
      final endChunk = math.min(chunk + chunkSize, totalPixels);
      MaskOps.compositeRange(
        pixels,
        smoothedMask,
        coverage,
        chunk,
        endChunk,
        addBorder: drawBorder,
        borderColorRgb: borderColorRgb,
      );

      // Yield control back to the event loop periodically
      if (chunk % (chunkSize * 5) == 0) {
        await Future.delayed(Duration.zero);
      }
    }
  }

  /// Optimized border color parsing with caching
  static final Map<String, List<int>> _colorCache = {};

  static List<int> _parseBorderColorOptimized(String colorString) {
    if (_colorCache.containsKey(colorString)) {
      return _colorCache[colorString]!;
    }

    String hex =
        colorString.startsWith('#') ? colorString.substring(1) : colorString;
    if (hex.length != 6) hex = 'FFFFFF';

    List<int> rgb;
    try {
      final value = int.parse(hex, radix: 16);
      rgb = [(value >> 16) & 0xFF, (value >> 8) & 0xFF, value & 0xFF];
    } catch (e) {
      rgb = [255, 255, 255];
    }

    _colorCache[colorString] = rgb;
    return rgb;
  }

  static Future<Uint8List> _encodeToPng(
    Uint8List rgbaBytes,
    int width,
    int height,
  ) async {
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      rgbaBytes,
      width,
      height,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );

    final image = await completer.future;
    try {
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) {
        throw Exception('Failed to encode sticker PNG');
      }
      return byteData.buffer.asUint8List(
        byteData.offsetInBytes,
        byteData.lengthInBytes,
      );
    } finally {
      image.dispose();
    }
  }

  /// Clean up resources
  static void dispose() {
    try {
      _session?.close();
      _session = null;
      _isInitialized = false;
      _isInitializing = false;

      // Clear caches and memory pools
      _ProcessingCache.clear();
      _MemoryPool.clear();
      _colorCache.clear();
      NativeMaskProcessor.dispose();
    } catch (e) {
      // Log error but don't throw to prevent app crashes during disposal
      if (kDebugMode) {
        dev.log(
          'Error disposing ONNX resources: $e',
          name: "FlutterStickerMaker",
        );
      }
    }
  }
}
