#ifndef ZARAZARA_C_H
#define ZARAZARA_C_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum {
    ZARAZARA_BILATERAL = 0,
    ZARAZARA_MEDIAN = 1,
    ZARAZARA_NON_LOCAL_MEANS = 2,
    ZARAZARA_WAVELET = 3,
    ZARAZARA_BM3D = 4,
    ZARAZARA_TOTAL_VARIATION = 5
};

enum {
    ZARAZARA_OK = 0,
    ZARAZARA_INVALID_ARGUMENT = 1,
    ZARAZARA_PROCESSING_ERROR = 2,
    ZARAZARA_INTERNAL_ERROR = 3
};

typedef struct {
    uint32_t algorithm;
    float luminance_strength;
    float chroma_strength;
    float detail_preservation;
    /* -1 estimates automatically; otherwise use a value from 0 to 1.
       A manual value applies to all components for wavelet, BM3D and TV. */
    float noise_sigma;
    /* Returns to edges what denoising removed from them. */
    bool protects_edges;
} ZarazaraSettings;

/*
 * Input and output contain width * height * 4 native-endian, straight-alpha
 * RGBA16 samples. Both buffers must be valid and aligned for sample_count
 * samples for the duration of this synchronous call. They may alias.
 * The output buffer is unchanged on errors.
 */
int32_t zarazara_denoise_rgba16(const uint16_t *input, uint16_t *output,
                                size_t sample_count, size_t width, size_t height,
                                ZarazaraSettings settings);

/*
 * Receives denoising progress as a fraction in 0.0..=1.0. Runs on the
 * denoising thread; must be cheap and must not call back into the engine.
 */
typedef void (*ZarazaraProgressFn)(float fraction, void *context);

/*
 * As zarazara_denoise_rgba16, but reports progress through `progress(context)`
 * after each stage. `progress` may be NULL, in which case nothing is
 * reported. The same safety requirements as zarazara_denoise_rgba16 apply.
 */
int32_t zarazara_denoise_rgba16_progress(
    const uint16_t *input, uint16_t *output, size_t sample_count, size_t width,
    size_t height, ZarazaraSettings settings, ZarazaraProgressFn progress,
    void *context);

/*
 * Denoises one interleaved tile of side * side pixels in place, RGB unless
 * noted otherwise, given the noise standard deviation of its values. Returns 0
 * on success; any other value aborts with ZARAZARA_PROCESSING_ERROR.
 */
typedef int32_t (*ZarazaraNetworkFn)(float *rgb, size_t side, float noise_sigma,
                                     void *context);

/* Side of the tiles passed to a ZarazaraNetworkFn. */
#define ZARAZARA_NETWORK_TILE_SIDE 512

/*
 * As zarazara_denoise_rgba16_progress, but filters with a neural network that
 * the caller evaluates in `network(context)`, on the calling thread. The
 * algorithm setting is ignored. Set `blind` for a network that ignores the
 * noise sigma; detail_preservation then has no effect. `network` must not be
 * NULL; it receives the same `context` as `progress`.
 */
int32_t zarazara_denoise_rgba16_network(
    const uint16_t *input, uint16_t *output, size_t sample_count, size_t width,
    size_t height, ZarazaraSettings settings, ZarazaraNetworkFn network,
    bool blind, ZarazaraProgressFn progress, void *context);

/*
 * Sharpens the edges of width * height RGBA16 pixels in place. Areas that only
 * hold noise, and alpha, stay unchanged. amount ranges from 0 to 1; 0 changes
 * nothing. The pixels are unchanged on errors.
 */
int32_t zarazara_sharpen_rgba16(uint16_t *pixels, size_t sample_count,
                                size_t width, size_t height, float amount);

/* Side of the tiles passed to a `map_network`. */
#define ZARAZARA_MAP_TILE_SIDE 256

/* Layout and levels of a Bayer mosaic. */
typedef struct {
    size_t width;
    size_t height;
    /* Column and row, 0 or 1, of the red pixel in each 2x2 block. */
    size_t red_x;
    size_t red_y;
    /* Black level of the 2x2 block in row-major order. */
    float black[4];
    float white;
} ZarazaraBayer;

/*
 * Denoises width * height native-endian sensor values in place with the Pro RAW Denoise
 * method, for which `network` receives interleaved RGGB tiles of
 * side * side * 4 floats. If `map_network` is not NULL, that one makes the
 * result from tiles of side * side * 8 floats: red, green in red rows, blue
 * and green in blue rows, then the noise sigma of each. It writes
 * side * side * 4 floats to the start of the tile and gets no single sigma.
 * detail_preservation ranges from 0 to 1; 0.7 uses the noise as estimated.
 * The mosaic is unchanged on errors. `progress` may be NULL.
 */
int32_t zarazara_denoise_bayer16(uint16_t *mosaic, size_t sample_count,
                                 ZarazaraBayer bayer, float detail_preservation,
                                 bool protects_edges,
                                 ZarazaraNetworkFn network,
                                 ZarazaraNetworkFn map_network,
                                 ZarazaraProgressFn progress, void *context);

/*
 * Whether zarazara_convert_to_dng makes a linear DNG file of a RAW file. Reads
 * only the metadata.
 */
bool zarazara_becomes_linear_dng(const uint8_t *raw, size_t raw_size);

/*
 * Converts a RAW file to an uncompressed DNG file. Files with a Bayer pattern,
 * such as CR3, keep it. X-Trans files and linear DNG files, such as Apple
 * ProRAW, become linear DNG files with three colors in every pixel. On success
 * `dng` and `dng_size` receive a buffer to release with zarazara_free_dng;
 * they are unchanged on errors. On iOS only linear DNG files are supported.
 */
int32_t zarazara_convert_to_dng(const uint8_t *raw, size_t raw_size,
                                uint8_t **dng, size_t *dng_size);

void zarazara_free_dng(uint8_t *dng, size_t dng_size);

#endif
