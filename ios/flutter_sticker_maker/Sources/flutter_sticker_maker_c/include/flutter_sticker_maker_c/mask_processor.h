#ifndef MASK_PROCESSOR_H
#define MASK_PROCESSOR_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Return codes for native functions
typedef enum {
    MASK_PROCESSOR_SUCCESS = 0,
    MASK_PROCESSOR_ERROR_INVALID_PARAMS = -1,
    MASK_PROCESSOR_ERROR_MEMORY = -2,
    MASK_PROCESSOR_ERROR_PROCESSING = -3
} MaskProcessorResult;

// Structure for RGB color
typedef struct {
    uint8_t r;
    uint8_t g;
    uint8_t b;
} RGBColor;

/**
 * Smooth a full-resolution mask with a separable box blur.
 *
 * @param mask Input mask values (0.0-1.0), width * height floats
 * @param output Output smoothed mask, width * height floats
 * @param width Mask width
 * @param height Mask height
 * @param kernel_size Blur kernel size (must be odd); <= 1 copies the input
 * @return Result code
 */
MaskProcessorResult smooth_mask_native(
    const float* mask,
    float* output,
    int width,
    int height,
    int kernel_size
);

/**
 * Expand a smoothed mask into an anti-aliased border coverage mask.
 *
 * coverage[i] = clamp(border_width + 0.5 - euclidean_distance_to_nearest_pixel
 * with mask > 0.5, 0, 1). For border_width == 0, the output is the binary
 * thresholded input. The border is circular regardless of border_width.
 *
 * @param mask Input mask values (0.0-1.0)
 * @param output Output border coverage values (0.0-1.0), width * height floats
 * @param width Mask width
 * @param height Mask height
 * @param border_width Border expansion width in pixels
 * @return Result code
 */
MaskProcessorResult expand_mask_native(
    const float* mask,
    float* output,
    int width,
    int height,
    int border_width
);

/**
 * Composite a smoothed mask (and optional expanded border coverage) onto
 * premultiplied RGBA pixels, in place.
 *
 * The original image is composited over an opaque border silhouette using
 * source-over alpha compositing:
 *   outA = inner + borderA * (1 - inner)
 *   outRGB = srcRGB * inner + borderRGB * borderA * (1 - inner)
 *
 * When expanded_mask is NULL the border silhouette follows the subject's own
 * alpha (inner).
 *
 * @param pixels Premultiplied RGBA pixel data (input/output)
 * @param mask Smoothed mask values (0.0-1.0)
 * @param width Image width
 * @param height Image height
 * @param add_border Whether to add border
 * @param border_color Border color RGB
 * @param border_width Border width in pixels
 * @param expanded_mask Optional border coverage (0.0-1.0), can be NULL
 * @return Result code
 */
MaskProcessorResult apply_sticker_mask_native(
    uint8_t* pixels,
    const float* mask,
    int width,
    int height,
    int add_border,
    RGBColor border_color,
    int border_width,
    const float* expanded_mask
);

/**
 * Fused sticker pipeline: box-blur the raw mask, compute the border distance
 * field when needed, and composite onto premultiplied RGBA pixels in place.
 *
 * Avoids full-resolution round trips between the caller and native code.
 *
 * @param pixels Premultiplied RGBA pixel data (input/output)
 * @param mask Raw mask values (0.0-1.0)
 * @param width Image width
 * @param height Image height
 * @param add_border Whether to add a border
 * @param border_color Border color RGB
 * @param border_width Border width in pixels
 * @param smooth_kernel_size Blur kernel size; <= 1 disables smoothing
 * @return Result code
 */
MaskProcessorResult process_sticker_native(
    uint8_t* pixels,
    const float* mask,
    int width,
    int height,
    int add_border,
    RGBColor border_color,
    int border_width,
    int smooth_kernel_size
);

// Entry points bound from Dart via dart:ffi.
MaskProcessorResult process_sticker_optimized(
    uint8_t* pixels,
    const float* mask,
    int width,
    int height,
    int add_border,
    RGBColor border_color,
    int border_width,
    int smooth_kernel_size
);

MaskProcessorResult smooth_mask_optimized(
    const float* mask,
    float* output,
    int width,
    int height,
    int kernel_size
);

MaskProcessorResult expand_mask_optimized(
    const float* mask,
    float* output,
    int width,
    int height,
    int border_width
);

#ifdef __cplusplus
}
#endif

#endif // MASK_PROCESSOR_H
