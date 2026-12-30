#include "mask_processor.h"
#include <math.h>
#include <string.h>
#include <stdlib.h>
#include <stdbool.h>

// Threshold constants matching the Dart fallback (MaskOps).
#define MASK_THRESHOLD 0.5f
#define MASK_THRESHOLD_LOW 0.45f
#define MASK_THRESHOLD_RANGE 0.1f

// Finite sentinel for "no foreground pixel". Must be much larger than the
// largest possible squared distance (width^2 + height^2) while still leaving
// enough mantissa precision to run the parabola-envelope intersections.
#define EDT_INF 1e12
#define EDT_TILE_WIDTH 32

static inline bool checked_total_pixels(int width, int height, size_t* total_pixels) {
    if (!total_pixels || width <= 0 || height <= 0) {
        return false;
    }

    const size_t safe_width = (size_t)width;
    const size_t safe_height = (size_t)height;
    if (safe_width > SIZE_MAX / safe_height) {
        return false;
    }

    *total_pixels = safe_width * safe_height;
    return true;
}

static inline bool checked_total_bytes(size_t element_count, size_t element_size, size_t* total_bytes) {
    if (!total_bytes) {
        return false;
    }

    if (element_count > SIZE_MAX / element_size) {
        return false;
    }

    *total_bytes = element_count * element_size;
    return true;
}

static inline float clamp_unit(float value) {
    if (value <= 0.0f) return 0.0f;
    if (value >= 1.0f) return 1.0f;
    return value;
}

static inline uint8_t clamp_byte(float value) {
    if (value <= 0.0f) return 0;
    if (value >= 255.0f) return 255;
    return (uint8_t)(value + 0.5f);
}

// ---------------------------------------------------------------------------
// Mask smoothing
// ---------------------------------------------------------------------------

MaskProcessorResult smooth_mask_native(
    const float* mask,
    float* output,
    int width,
    int height,
    int kernel_size
) {
    size_t total_pixels = 0;
    size_t total_bytes = 0;
    if (!mask || !output || kernel_size <= 0 ||
        !checked_total_pixels(width, height, &total_pixels) ||
        !checked_total_bytes(total_pixels, sizeof(float), &total_bytes)) {
        return MASK_PROCESSOR_ERROR_INVALID_PARAMS;
    }

    if (kernel_size <= 1) {
        memcpy(output, mask, total_bytes);
        return MASK_PROCESSOR_SUCCESS;
    }

    float* horizontal = (float*)malloc(total_bytes);
    if (!horizontal) {
        return MASK_PROCESSOR_ERROR_MEMORY;
    }

    const int half_kernel = kernel_size / 2;

    // Horizontal pass: sliding window clipped at the row edges.
    for (int y = 0; y < height; y++) {
        const float* row = mask + (size_t)y * (size_t)width;
        float* out_row = horizontal + (size_t)y * (size_t)width;

        double sum = 0.0;
        int count = 0;
        const int last_initial = half_kernel < width - 1 ? half_kernel : width - 1;
        for (int x = 0; x <= last_initial; x++) {
            sum += row[x];
            count++;
        }

        for (int x = 0; x < width; x++) {
            out_row[x] = (float)(sum / (double)count);

            const int remove_x = x - half_kernel;
            const int add_x = x + half_kernel + 1;
            if (remove_x >= 0) {
                sum -= row[remove_x];
                count--;
            }
            if (add_x < width) {
                sum += row[add_x];
                count++;
            }
        }
    }

    // Vertical pass: maintain a running column sum so the source rows are
    // read sequentially.
    double* column_sums = (double*)calloc((size_t)width, sizeof(double));
    if (!column_sums) {
        free(horizontal);
        return MASK_PROCESSOR_ERROR_MEMORY;
    }

    const int last_initial_y = half_kernel < height - 1 ? half_kernel : height - 1;
    for (int y = 0; y <= last_initial_y; y++) {
        const float* row = horizontal + (size_t)y * (size_t)width;
        for (int x = 0; x < width; x++) {
            column_sums[x] += (double)row[x];
        }
    }

    for (int y = 0; y < height; y++) {
        float* out_row = output + (size_t)y * (size_t)width;

        int start_y = y - half_kernel;
        if (start_y < 0) start_y = 0;
        int end_y = y + half_kernel;
        if (end_y >= height) end_y = height - 1;
        const double inv_count = 1.0 / (double)(end_y - start_y + 1);

        for (int x = 0; x < width; x++) {
            out_row[x] = (float)(column_sums[x] * inv_count);
        }

        const int remove_y = y - half_kernel;
        if (remove_y >= 0) {
            const float* row = horizontal + (size_t)remove_y * (size_t)width;
            for (int x = 0; x < width; x++) {
                column_sums[x] -= (double)row[x];
            }
        }
        const int add_y = y + half_kernel + 1;
        if (add_y < height) {
            const float* row = horizontal + (size_t)add_y * (size_t)width;
            for (int x = 0; x < width; x++) {
                column_sums[x] += (double)row[x];
            }
        }
    }

    free(column_sums);
    free(horizontal);
    return MASK_PROCESSOR_SUCCESS;
}

// ---------------------------------------------------------------------------
// Exact euclidean distance transform (Felzenszwalb & Huttenlocher, O(n))
// ---------------------------------------------------------------------------

// 1D squared distance transform: d[q] = min_p ((q - p)^2 + f[p]).
static void edt_1d(const double* f, int n, double* d, int* v, double* z) {
    int k = 0;
    v[0] = 0;
    z[0] = -1e300;
    z[1] = 1e300;

    for (int q = 1; q < n; q++) {
        double s;
        for (;;) {
            const int p = v[k];
            const double numerator =
                (f[q] + (double)q * (double)q) - (f[p] + (double)p * (double)p);
            const double denominator = 2.0 * (double)(q - p);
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
        while (z[k + 1] < (double)q) {
            k++;
        }
        const int p = v[k];
        const double diff = (double)(q - p);
        d[q] = diff * diff + f[p];
    }
}

// Computes, for every pixel, the squared euclidean distance to the nearest
// pixel whose mask value is above the 0.5 threshold.
static MaskProcessorResult compute_squared_distance_field(
    const float* mask,
    int width,
    int height,
    float* field
) {
    const size_t max_dim = (size_t)(width > height ? width : height);

    int* v = (int*)malloc((max_dim + 1) * sizeof(int));
    double* z = (double*)malloc((max_dim + 2) * sizeof(double));
    double* f = (double*)malloc(max_dim * sizeof(double));
    double* d = (double*)malloc(max_dim * sizeof(double));
    if (!v || !z || !f || !d) {
        free(v);
        free(z);
        free(f);
        free(d);
        return MASK_PROCESSOR_ERROR_MEMORY;
    }

    // Pass 1: horizontal distance transform per row (row-major access).
    for (int y = 0; y < height; y++) {
        const float* row = mask + (size_t)y * (size_t)width;
        for (int x = 0; x < width; x++) {
            f[x] = row[x] > MASK_THRESHOLD ? 0.0 : EDT_INF;
        }
        edt_1d(f, width, d, v, z);
        float* out_row = field + (size_t)y * (size_t)width;
        for (int x = 0; x < width; x++) {
            out_row[x] = (float)d[x];
        }
    }

    // Pass 2: vertical distance transform. Columns are processed in tiles so
    // both the gather and the scatter touch each input row in one cache line.
    float* tile_in = (float*)malloc((size_t)EDT_TILE_WIDTH * (size_t)height * sizeof(float));
    float* tile_out = (float*)malloc((size_t)EDT_TILE_WIDTH * (size_t)height * sizeof(float));
    if (!tile_in || !tile_out) {
        free(tile_in);
        free(tile_out);
        free(v);
        free(z);
        free(f);
        free(d);
        return MASK_PROCESSOR_ERROR_MEMORY;
    }

    for (int x0 = 0; x0 < width; x0 += EDT_TILE_WIDTH) {
        const int tile_width = (width - x0) < EDT_TILE_WIDTH ? (width - x0) : EDT_TILE_WIDTH;

        for (int y = 0; y < height; y++) {
            const float* row = field + (size_t)y * (size_t)width + x0;
            for (int t = 0; t < tile_width; t++) {
                tile_in[(size_t)t * (size_t)height + (size_t)y] = row[t];
            }
        }

        for (int t = 0; t < tile_width; t++) {
            const float* column = tile_in + (size_t)t * (size_t)height;
            for (int y = 0; y < height; y++) {
                f[y] = (double)column[y];
            }
            edt_1d(f, height, d, v, z);
            float* out_column = tile_out + (size_t)t * (size_t)height;
            for (int y = 0; y < height; y++) {
                out_column[y] = (float)d[y];
            }
        }

        for (int y = 0; y < height; y++) {
            float* row = field + (size_t)y * (size_t)width + x0;
            for (int t = 0; t < tile_width; t++) {
                row[t] = tile_out[(size_t)t * (size_t)height + (size_t)y];
            }
        }
    }

    free(tile_in);
    free(tile_out);
    free(v);
    free(z);
    free(f);
    free(d);
    return MASK_PROCESSOR_SUCCESS;
}

// Anti-aliased border coverage from a squared distance to the foreground.
static inline float border_coverage_from_sqdist(float sq, int border_width) {
    if (border_width <= 0) {
        return 0.0f;
    }
    const float inner = (float)border_width - 0.5f;
    const float outer = (float)border_width + 0.5f;
    if (inner >= 0.0f && sq <= inner * inner) {
        return 1.0f;
    }
    if (sq >= outer * outer) {
        return 0.0f;
    }
    return clamp_unit(outer - sqrtf(sq));
}

MaskProcessorResult expand_mask_native(
    const float* mask,
    float* output,
    int width,
    int height,
    int border_width
) {
    size_t total_pixels = 0;
    size_t total_bytes = 0;
    if (!mask || !output || border_width < 0 ||
        !checked_total_pixels(width, height, &total_pixels) ||
        !checked_total_bytes(total_pixels, sizeof(float), &total_bytes)) {
        return MASK_PROCESSOR_ERROR_INVALID_PARAMS;
    }

    if (border_width == 0) {
        for (size_t i = 0; i < total_pixels; i++) {
            output[i] = mask[i] > MASK_THRESHOLD ? 1.0f : 0.0f;
        }
        return MASK_PROCESSOR_SUCCESS;
    }

    float* field = (float*)malloc(total_bytes);
    if (!field) {
        return MASK_PROCESSOR_ERROR_MEMORY;
    }

    MaskProcessorResult result = compute_squared_distance_field(mask, width, height, field);
    if (result == MASK_PROCESSOR_SUCCESS) {
        for (size_t i = 0; i < total_pixels; i++) {
            output[i] = border_coverage_from_sqdist(field[i], border_width);
        }
    }

    free(field);
    return result;
}

// ---------------------------------------------------------------------------
// Compositing
// ---------------------------------------------------------------------------

// Shared compositing loop.
//
// - `expanded_mask` (optional): explicit per-pixel border coverage (0..1).
// - `sqdist` (optional): squared distance field used to derive the border
//   coverage on the fly (fused path).
// - When neither is provided the border silhouette follows the subject alpha.
static void composite_sticker(
    uint8_t* pixels,
    const float* smoothed_mask,
    size_t total_pixels,
    int add_border,
    RGBColor border_color,
    int border_width,
    const float* expanded_mask,
    const float* sqdist
) {
    const float border_r = (float)border_color.r;
    const float border_g = (float)border_color.g;
    const float border_b = (float)border_color.b;
    const int draw_border = add_border && border_width > 0;

    for (size_t i = 0; i < total_pixels; i++) {
        const float mask_value = smoothed_mask[i];
        const float inner = clamp_unit((mask_value - MASK_THRESHOLD_LOW) / MASK_THRESHOLD_RANGE);

        float border_a = 0.0f;
        if (draw_border) {
            if (sqdist) {
                border_a = border_coverage_from_sqdist(sqdist[i], border_width);
            } else if (expanded_mask) {
                border_a = clamp_unit(expanded_mask[i]);
            } else {
                border_a = inner;
            }
        }

        const float border_weight = border_a * (1.0f - inner);
        const float out_alpha = (inner + border_weight) * 255.0f;

        const size_t pixel_index = i * 4;
        const float src_r = (float)pixels[pixel_index];
        const float src_g = (float)pixels[pixel_index + 1];
        const float src_b = (float)pixels[pixel_index + 2];

        pixels[pixel_index] = clamp_byte(src_r * inner + border_r * border_weight);
        pixels[pixel_index + 1] = clamp_byte(src_g * inner + border_g * border_weight);
        pixels[pixel_index + 2] = clamp_byte(src_b * inner + border_b * border_weight);
        pixels[pixel_index + 3] = clamp_byte(out_alpha);
    }
}

MaskProcessorResult apply_sticker_mask_native(
    uint8_t* pixels,
    const float* mask,
    int width,
    int height,
    int add_border,
    RGBColor border_color,
    int border_width,
    const float* expanded_mask
) {
    size_t total_pixels = 0;
    size_t total_bytes = 0;
    if (!pixels || !mask || border_width < 0 ||
        !checked_total_pixels(width, height, &total_pixels) ||
        !checked_total_bytes(total_pixels, 4, &total_bytes)) {
        return MASK_PROCESSOR_ERROR_INVALID_PARAMS;
    }

    composite_sticker(pixels, mask, total_pixels, add_border, border_color, border_width,
                      expanded_mask, NULL);
    return MASK_PROCESSOR_SUCCESS;
}

MaskProcessorResult process_sticker_native(
    uint8_t* pixels,
    const float* mask,
    int width,
    int height,
    int add_border,
    RGBColor border_color,
    int border_width,
    int smooth_kernel_size
) {
    size_t total_pixels = 0;
    size_t mask_bytes = 0;
    size_t pixel_bytes = 0;
    if (!pixels || !mask || border_width < 0 || smooth_kernel_size < 0 ||
        !checked_total_pixels(width, height, &total_pixels) ||
        !checked_total_bytes(total_pixels, sizeof(float), &mask_bytes) ||
        !checked_total_bytes(total_pixels, 4, &pixel_bytes)) {
        return MASK_PROCESSOR_ERROR_INVALID_PARAMS;
    }

    float* smoothed = (float*)malloc(mask_bytes);
    if (!smoothed) {
        return MASK_PROCESSOR_ERROR_MEMORY;
    }

    MaskProcessorResult result = smooth_mask_native(mask, smoothed, width, height, smooth_kernel_size);
    if (result != MASK_PROCESSOR_SUCCESS) {
        free(smoothed);
        return result;
    }

    float* distance_field = NULL;
    if (add_border && border_width > 0) {
        distance_field = (float*)malloc(mask_bytes);
        if (!distance_field) {
            free(smoothed);
            return MASK_PROCESSOR_ERROR_MEMORY;
        }
        result = compute_squared_distance_field(smoothed, width, height, distance_field);
        if (result != MASK_PROCESSOR_SUCCESS) {
            free(distance_field);
            free(smoothed);
            return result;
        }
    }

    composite_sticker(pixels, smoothed, total_pixels, add_border, border_color, border_width,
                      NULL, distance_field);

    free(distance_field);
    free(smoothed);
    return MASK_PROCESSOR_SUCCESS;
}

// ---------------------------------------------------------------------------
// Exported entry points bound from Dart
// ---------------------------------------------------------------------------

MaskProcessorResult process_sticker_optimized(
    uint8_t* pixels,
    const float* mask,
    int width,
    int height,
    int add_border,
    RGBColor border_color,
    int border_width,
    int smooth_kernel_size
) {
    return process_sticker_native(pixels, mask, width, height, add_border, border_color,
                                  border_width, smooth_kernel_size);
}

MaskProcessorResult smooth_mask_optimized(
    const float* mask,
    float* output,
    int width,
    int height,
    int kernel_size
) {
    return smooth_mask_native(mask, output, width, height, kernel_size);
}

MaskProcessorResult expand_mask_optimized(
    const float* mask,
    float* output,
    int width,
    int height,
    int border_width
) {
    return expand_mask_native(mask, output, width, height, border_width);
}
