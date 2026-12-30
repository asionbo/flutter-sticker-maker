import 'dart:math' as math;
import 'dart:typed_data';

/// Pure-Dart sticker mask operations.
///
/// These mirror the C implementation in `android/src/cpp/mask_processor.c` and
/// `ios/flutter_sticker_maker/Sources/flutter_sticker_maker_c/mask_processor.c`
/// so the Dart fallback and the native path produce the same border shape and
/// alpha compositing.
class MaskOps {
  MaskOps._();

  /// Mask threshold that separates foreground from background.
  static const double threshold = 0.5;

  /// Lower edge of the soft alpha transition band around [threshold].
  static const double thresholdLow = 0.45;

  /// Width of the soft alpha transition band.
  static const double thresholdRange = 0.1;

  /// Finite sentinel standing in for "no foreground pixel" in the distance
  /// transform. Must exceed any possible squared distance while leaving enough
  /// mantissa precision for the envelope intersections.
  static const double _edtInf = 1e12;

  static double _clampUnit(double value) {
    if (value <= 0.0) return 0.0;
    if (value >= 1.0) return 1.0;
    return value;
  }

  /// Separable box blur with edge-clamped windows.
  ///
  /// `kernelSize <= 1` copies the input. Returns a new buffer.
  static Float32List smooth(
    Float32List mask,
    int width,
    int height,
    int kernelSize,
  ) {
    final totalPixels = width * height;
    if (kernelSize <= 1) {
      return Float32List.fromList(mask);
    }

    final half = kernelSize ~/ 2;
    final horizontal = Float32List(totalPixels);

    // Horizontal pass: sliding window.
    for (int y = 0; y < height; y++) {
      final rowStart = y * width;
      double sum = 0.0;
      int count = 0;
      final lastInitial = math.min(half, width - 1);
      for (int x = 0; x <= lastInitial; x++) {
        sum += mask[rowStart + x];
        count++;
      }
      for (int x = 0; x < width; x++) {
        horizontal[rowStart + x] = sum / count;

        final removeX = x - half;
        final addX = x + half + 1;
        if (removeX >= 0) {
          sum -= mask[rowStart + removeX];
          count--;
        }
        if (addX < width) {
          sum += mask[rowStart + addX];
          count++;
        }
      }
    }

    // Vertical pass: running column sums.
    final output = Float32List(totalPixels);
    final columnSums = Float64List(width);
    final lastInitialY = math.min(half, height - 1);
    for (int y = 0; y <= lastInitialY; y++) {
      final rowStart = y * width;
      for (int x = 0; x < width; x++) {
        columnSums[x] += horizontal[rowStart + x];
      }
    }
    for (int y = 0; y < height; y++) {
      final rowStart = y * width;
      final startY = math.max(0, y - half);
      final endY = math.min(height - 1, y + half);
      final invCount = 1.0 / (endY - startY + 1);
      for (int x = 0; x < width; x++) {
        output[rowStart + x] = columnSums[x] * invCount;
      }

      final removeY = y - half;
      if (removeY >= 0) {
        final row = removeY * width;
        for (int x = 0; x < width; x++) {
          columnSums[x] -= horizontal[row + x];
        }
      }
      final addY = y + half + 1;
      if (addY < height) {
        final row = addY * width;
        for (int x = 0; x < width; x++) {
          columnSums[x] += horizontal[row + x];
        }
      }
    }
    return output;
  }

  /// 1D squared distance transform: `d[q] = min_p ((q - p)^2 + f[p])`.
  static void _edt1D(
    Float64List f,
    int fOffset,
    int fStride,
    int n,
    Float64List d,
    int dOffset,
    int dStride,
    Int32List v,
    Float64List z,
  ) {
    int k = 0;
    v[0] = 0;
    z[0] = -1e300;
    z[1] = 1e300;

    for (int q = 1; q < n; q++) {
      double s;
      while (true) {
        final int p = v[k];
        final double numerator =
            (f[fOffset + q * fStride] + q * q) -
            (f[fOffset + p * fStride] + p * p);
        final double denominator = 2.0 * (q - p);
        s = numerator / denominator;
        if (k > 0 && s <= z[k]) {
          k--;
        } else {
          break;
        }
      }
      k++;
      v[k] = q;
      z[k] = s;
      z[k + 1] = 1e300;
    }

    k = 0;
    for (int q = 0; q < n; q++) {
      while (z[k + 1] < q) {
        k++;
      }
      final int p = v[k];
      final int diff = q - p;
      d[dOffset + q * dStride] = (diff * diff) + f[fOffset + p * fStride];
    }
  }

  /// Squared euclidean distance from every pixel to the nearest pixel with
  /// `mask > [threshold]`.
  static Float64List _squaredDistanceField(
    Float32List mask,
    int width,
    int height,
  ) {
    final field = Float64List(width * height);
    final maxDim = math.max(width, height);
    final v = Int32List(maxDim + 1);
    final z = Float64List(maxDim + 2);
    final f = Float64List(maxDim);
    final d = Float64List(maxDim);

    // Rows.
    for (int y = 0; y < height; y++) {
      final rowStart = y * width;
      for (int x = 0; x < width; x++) {
        f[x] = mask[rowStart + x] > threshold ? 0.0 : _edtInf;
      }
      _edt1D(f, 0, 1, width, d, 0, 1, v, z);
      for (int x = 0; x < width; x++) {
        field[rowStart + x] = d[x];
      }
    }

    // Columns.
    for (int x = 0; x < width; x++) {
      for (int y = 0; y < height; y++) {
        f[y] = field[y * width + x];
      }
      _edt1D(f, 0, 1, height, d, 0, 1, v, z);
      for (int y = 0; y < height; y++) {
        field[y * width + x] = d[y];
      }
    }
    return field;
  }

  /// Anti-aliased border coverage for a smoothed mask.
  ///
  /// `coverage[i] = clamp(borderWidth + 0.5 - distance, 0, 1)` where
  /// `distance` is the euclidean distance to the nearest pixel above
  /// [threshold]. With `borderWidth == 0` the output is the binary thresholded
  /// mask. The border is circular for every width.
  static Float32List expandCoverage(
    Float32List mask,
    int width,
    int height,
    int borderWidth,
  ) {
    final totalPixels = width * height;
    final coverage = Float32List(totalPixels);
    if (borderWidth <= 0) {
      for (int i = 0; i < totalPixels; i++) {
        coverage[i] = mask[i] > threshold ? 1.0 : 0.0;
      }
      return coverage;
    }

    final field = _squaredDistanceField(mask, width, height);
    final inner = borderWidth - 0.5;
    final outer = borderWidth + 0.5;
    final innerSq = inner >= 0 ? inner * inner : -1.0;
    final outerSq = outer * outer;

    for (int i = 0; i < totalPixels; i++) {
      final sq = field[i];
      if (inner >= 0 && sq <= innerSq) {
        coverage[i] = 1.0;
      } else if (sq >= outerSq) {
        coverage[i] = 0.0;
      } else {
        coverage[i] = _clampUnit(outer - math.sqrt(sq));
      }
    }
    return coverage;
  }

  /// Composite pixels in `[start, end)` in place onto premultiplied RGBA
  /// `pixels` (which must already contain the decoded source image).
  ///
  /// The source image is composited over an opaque border silhouette using
  /// source-over alpha compositing. When [coverage] is null the border
  /// silhouette follows the subject's own alpha.
  static void compositeRange(
    Uint8List pixels,
    Float32List smoothedMask,
    Float32List? coverage,
    int start,
    int end, {
    required bool addBorder,
    required List<int> borderColorRgb,
  }) {
    final borderR = borderColorRgb[0].toDouble();
    final borderG = borderColorRgb[1].toDouble();
    final borderB = borderColorRgb[2].toDouble();

    for (int i = start; i < end; i++) {
      final maskValue = smoothedMask[i];
      final inner = _clampUnit((maskValue - thresholdLow) / thresholdRange);

      double borderA = 0.0;
      if (addBorder) {
        borderA = coverage != null ? _clampUnit(coverage[i]) : inner;
      }

      final borderWeight = borderA * (1.0 - inner);
      final pixelIndex = i * 4;

      final srcR = pixels[pixelIndex].toDouble();
      final srcG = pixels[pixelIndex + 1].toDouble();
      final srcB = pixels[pixelIndex + 2].toDouble();

      pixels[pixelIndex] = _clampByte(srcR * inner + borderR * borderWeight);
      pixels[pixelIndex + 1] = _clampByte(
        srcG * inner + borderG * borderWeight,
      );
      pixels[pixelIndex + 2] = _clampByte(
        srcB * inner + borderB * borderWeight,
      );
      pixels[pixelIndex + 3] = _clampByte((inner + borderWeight) * 255.0);
    }
  }

  static int _clampByte(double value) {
    if (value <= 0.0) return 0;
    if (value >= 255.0) return 255;
    return (value + 0.5).toInt();
  }
}
