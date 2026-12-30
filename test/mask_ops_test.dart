import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_sticker_maker/src/mask_ops.dart';
import 'package:flutter_test/flutter_test.dart';

Float32List _randomMask(int width, int height, int seed) {
  final random = math.Random(seed);
  final mask = Float32List(width * height);
  for (int i = 0; i < mask.length; i++) {
    mask[i] = random.nextDouble();
  }
  return mask;
}

double _maxDiff(Float32List a, Float32List b) {
  double maxDiff = 0;
  for (int i = 0; i < a.length; i++) {
    final diff = (a[i] - b[i]).abs();
    if (diff > maxDiff) maxDiff = diff;
  }
  return maxDiff;
}

Float32List _naiveSmooth(
  Float32List mask,
  int width,
  int height,
  int kernelSize,
) {
  final half = kernelSize ~/ 2;
  final horizontal = Float32List(width * height);
  for (int y = 0; y < height; y++) {
    for (int x = 0; x < width; x++) {
      double sum = 0;
      int count = 0;
      for (int d = -half; d <= half; d++) {
        final nx = x + d;
        if (nx >= 0 && nx < width) {
          sum += mask[y * width + nx];
          count++;
        }
      }
      horizontal[y * width + x] = sum / count;
    }
  }
  final output = Float32List(width * height);
  for (int y = 0; y < height; y++) {
    for (int x = 0; x < width; x++) {
      double sum = 0;
      int count = 0;
      for (int d = -half; d <= half; d++) {
        final ny = y + d;
        if (ny >= 0 && ny < height) {
          sum += horizontal[ny * width + x];
          count++;
        }
      }
      output[y * width + x] = sum / count;
    }
  }
  return output;
}

double _bruteForceCoverage(
  Float32List mask,
  int width,
  int height,
  int x,
  int y,
  int borderWidth,
) {
  if (borderWidth == 0) {
    return mask[y * width + x] > 0.5 ? 1.0 : 0.0;
  }
  double bestSq = double.infinity;
  for (int yy = 0; yy < height; yy++) {
    for (int xx = 0; xx < width; xx++) {
      if (mask[yy * width + xx] > 0.5) {
        final dx = xx - x;
        final dy = yy - y;
        final sq = (dx * dx + dy * dy).toDouble();
        if (sq < bestSq) bestSq = sq;
      }
    }
  }
  final outer = borderWidth + 0.5;
  final coverage = outer - math.sqrt(bestSq);
  return coverage.clamp(0.0, 1.0).toDouble();
}

void main() {
  group('MaskOps.smooth', () {
    test('matches naive box blur', () {
      for (final kernel in [3, 5]) {
        const width = 17;
        const height = 11;
        final mask = _randomMask(width, height, 42 + kernel);
        final actual = MaskOps.smooth(mask, width, height, kernel);
        final expected = _naiveSmooth(mask, width, height, kernel);

        expect(_maxDiff(actual, expected), lessThan(1e-5));

        // Edge rows/columns must be well defined too.
        expect(actual[0].isFinite, isTrue);
        expect(actual[width * height - 1].isFinite, isTrue);
      }
    });

    test('kernel size <= 1 copies the input', () {
      final mask = _randomMask(5, 4, 7);
      final result = MaskOps.smooth(mask, 5, 4, 1);
      expect(result, isNot(same(mask)));
      expect(_maxDiff(result, mask), 0.0);
    });

    test('handles single row and single column masks', () {
      final row = _randomMask(9, 1, 3);
      final rowOut = MaskOps.smooth(row, 9, 1, 3);
      expect(_maxDiff(rowOut, _naiveSmooth(row, 9, 1, 3)), lessThan(1e-5));

      final col = _randomMask(1, 9, 4);
      final colOut = MaskOps.smooth(col, 1, 9, 3);
      expect(_maxDiff(colOut, _naiveSmooth(col, 1, 9, 3)), lessThan(1e-5));
    });
  });

  group('MaskOps.expandCoverage', () {
    test('matches brute-force euclidean distance for every border width', () {
      const width = 12;
      const height = 9;
      final mask = Float32List(width * height);
      final random = math.Random(11);
      for (int i = 0; i < mask.length; i++) {
        mask[i] = random.nextDouble() > 0.75 ? 0.9 : 0.1;
      }
      // Guarantee at least one foreground pixel away from the edges.
      mask[4 * width + 5] = 0.95;

      for (int border = 0; border <= 7; border++) {
        final coverage = MaskOps.expandCoverage(mask, width, height, border);
        for (int y = 0; y < height; y++) {
          for (int x = 0; x < width; x++) {
            final expected = _bruteForceCoverage(
              mask,
              width,
              height,
              x,
              y,
              border,
            );
            expect(
              coverage[y * width + x],
              closeTo(expected, 1e-4),
              reason: 'border=$border at ($x,$y)',
            );
          }
        }
      }
    });

    test('border is circular for all widths', () {
      // 21x21 with a single foreground pixel in the center.
      const width = 21;
      const height = 21;
      final mask = Float32List(width * height);
      mask[10 * width + 10] = 1.0;

      for (final border in [2, 4, 8]) {
        final coverage = MaskOps.expandCoverage(mask, width, height, border);
        // A point on the horizontal and vertical axes at distance border-1 is
        // fully covered; the diagonal point at the same distance is not.
        expect(coverage[10 * width + 10 + (border - 1)], 1.0);
        expect(coverage[(10 + border - 1) * width + 10], 1.0);
        // The diagonal corner at (border-1, border-1) is farther than border.
        final diagonal = (border - 1) * math.sqrt2;
        if (diagonal > border + 0.5) {
          expect(coverage[(10 + border - 1) * width + 10 + border - 1], 0.0);
        }
      }
    });

    test('empty mask produces zero coverage', () {
      final mask = Float32List(16);
      for (int border = 1; border <= 5; border++) {
        final coverage = MaskOps.expandCoverage(mask, 4, 4, border);
        expect(coverage.every((v) => v == 0.0), isTrue);
      }
    });

    test('full mask is fully covered', () {
      final mask = Float32List(16)..fillRange(0, 16, 1.0);
      final coverage = MaskOps.expandCoverage(mask, 4, 4, 3);
      expect(coverage.every((v) => v == 1.0), isTrue);
    });
  });

  group('MaskOps.compositeRange', () {
    Uint8List _rgba(List<int> pixels) => Uint8List.fromList(pixels);

    test('foreground pixels are preserved', () {
      final pixels = _rgba([10, 20, 30, 255, 40, 50, 60, 255]);
      final mask = Float32List.fromList([1.0, 1.0]);
      MaskOps.compositeRange(
        pixels,
        mask,
        null,
        0,
        2,
        addBorder: false,
        borderColorRgb: [255, 255, 255],
      );
      expect(pixels, [10, 20, 30, 255, 40, 50, 60, 255]);
    });

    test('background pixels become fully transparent', () {
      final pixels = _rgba([10, 20, 30, 255, 40, 50, 60, 255]);
      final mask = Float32List.fromList([0.0, 0.0]);
      MaskOps.compositeRange(
        pixels,
        mask,
        null,
        0,
        1,
        addBorder: false,
        borderColorRgb: [255, 255, 255],
      );
      expect(pixels.sublist(0, 4), [0, 0, 0, 0]);
      // Second pixel is outside the range and must be untouched.
      expect(pixels.sublist(4, 8), [40, 50, 60, 255]);
    });

    test('border pixels use border color with premultiplied alpha', () {
      final pixels = _rgba([10, 20, 30, 255]);
      final mask = Float32List.fromList([0.0]);
      final coverage = Float32List.fromList([1.0]);
      MaskOps.compositeRange(
        pixels,
        mask,
        coverage,
        0,
        1,
        addBorder: true,
        borderColorRgb: [200, 100, 50],
      );
      expect(pixels, [200, 100, 50, 255]);

      // Half coverage on the anti-aliased outer edge.
      final fringe = Uint8List.fromList([10, 20, 30, 255]);
      final fringeCoverage = Float32List.fromList([0.5]);
      MaskOps.compositeRange(
        fringe,
        mask,
        fringeCoverage,
        0,
        1,
        addBorder: true,
        borderColorRgb: [200, 100, 50],
      );
      // premultiplied: borderColor * 0.5, alpha = 0.5 * 255
      expect(fringe[0], closeTo(100, 1));
      expect(fringe[1], closeTo(50, 1));
      expect(fringe[2], closeTo(25, 1));
      expect(fringe[3], closeTo(128, 1));
    });

    test('soft band composites source over border (source-over)', () {
      // mask at the middle of the transition band -> inner = 0.5
      final pixels = Uint8List.fromList([100, 100, 100, 255]);
      final mask = Float32List.fromList([0.5]);
      final coverage = Float32List.fromList([1.0]);
      MaskOps.compositeRange(
        pixels,
        mask,
        coverage,
        0,
        1,
        addBorder: true,
        borderColorRgb: [200, 0, 0],
      );
      // inner = 0.5, borderWeight = 1.0 * (1 - 0.5) = 0.5
      // r = 100 * 0.5 + 200 * 0.5 = 150
      // alpha = (0.5 + 0.5) * 255 = 255
      expect(pixels[0], closeTo(150, 1));
      expect(pixels[1], closeTo(50, 1));
      expect(pixels[2], closeTo(50, 1));
      expect(pixels[3], 255);
    });

    test('without coverage the border follows the subject alpha', () {
      final pixels = Uint8List.fromList([100, 100, 100, 255]);
      final mask = Float32List.fromList([0.5]);
      MaskOps.compositeRange(
        pixels,
        mask,
        null,
        0,
        1,
        addBorder: true,
        borderColorRgb: [200, 0, 0],
      );
      // borderA == inner == 0.5, borderWeight = 0.25 -> same as coverage 1 case
      expect(pixels[0], closeTo(100, 1));
      expect(pixels[3], closeTo(191, 1));
    });
  });
}
