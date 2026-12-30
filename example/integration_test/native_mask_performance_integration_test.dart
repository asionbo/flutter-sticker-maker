import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_sticker_maker/src/native_mask_processor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// Integration-flavored copy of the performance benchmarks so we can run them
/// on physical devices/emulators and measure the real native code paths.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const testSizes = <List<int>>[
    [64, 64],
    [256, 256],
    [512, 512],
    [1024, 1024],
  ];

  setUpAll(() {
    NativeMaskProcessor.initialize();
  });

  group('Native mask processor benchmarks (integration)', () {
    for (final size in testSizes) {
      final width = size[0];
      final height = size[1];
      final pixelCount = width * height;

      group('${width}x$height image', () {
        late Float32List testMask;
        late Uint8List testPixels;

        setUp(() {
          testMask = Float32List(pixelCount);
          for (var index = 0; index < pixelCount; index++) {
            final x = index % width;
            final y = index ~/ width;
            final centerX = width / 2;
            final centerY = height / 2;
            final distance = math.sqrt(
              math.pow(x - centerX, 2) + math.pow(y - centerY, 2),
            );
            final radius = math.min(width, height) / 3;
            testMask[index] = math.max(0.0, 1.0 - distance / radius);
          }

          testPixels = Uint8List(pixelCount * 4);
          for (var i = 0; i < pixelCount * 4; i++) {
            testPixels[i] = (i % 256);
          }
        });

        testWidgets('Fused sticker processing performance', (tester) async {
          if (!NativeMaskProcessor.isAvailable) {
            debugPrint(
              'Native processor not available, skipping performance test',
            );
            return;
          }

          const smoothKernelSize = 5;
          const borderWidth = 8;

          // Warm up buffers once so the measurement excludes the first
          // allocation of the reusable native buffers.
          expect(
            NativeMaskProcessor.processSticker(
              testPixels,
              testMask,
              width,
              height,
              true,
              const [255, 255, 255],
              borderWidth,
              smoothKernelSize,
            ),
            equals(MaskProcessorResult.success),
          );

          final nativeStopwatch = Stopwatch()..start();
          final nativeResult = NativeMaskProcessor.processSticker(
            testPixels,
            testMask,
            width,
            height,
            true,
            const [255, 255, 255],
            borderWidth,
            smoothKernelSize,
          );
          nativeStopwatch.stop();

          expect(nativeResult, equals(MaskProcessorResult.success));
          debugPrint(
            'Native process sticker (${width}x$height): '
            '${nativeStopwatch.elapsedMicroseconds}μs',
          );
        });
      });
    }

    testWidgets('Memory usage sanity check', (tester) async {
      if (!NativeMaskProcessor.isAvailable) {
        debugPrint('Native processor not available, skipping memory test');
        return;
      }

      const width = 512;
      const height = 512;
      const pixelCount = width * height;

      final mask = Float32List(pixelCount)..fillRange(0, pixelCount, 0.5);
      final pixels = Uint8List(pixelCount * 4);

      const iterations = 100;
      for (var i = 0; i < iterations; i++) {
        final result = NativeMaskProcessor.processSticker(
          pixels,
          mask,
          width,
          height,
          true,
          const [255, 255, 255],
          4,
          3,
        );
        expect(result, equals(MaskProcessorResult.success));
      }

      debugPrint(
        'Memory test completed: $iterations iterations without issues',
      );
    });
  });
}
