#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Reads upright pixel dimensions (EXIF orientation applied) without decoding pixels.
/// Returns 1 on success, 0 if the data isn't an image Windows can read.
int32_t udiff_wic_size(const uint8_t *data, size_t length, uint32_t *width, uint32_t *height);

/// Decodes to upright, top-down, premultiplied RGBA. `out` must hold width * height * 4 bytes,
/// using the dimensions reported by udiff_wic_size. Returns 1 on success.
int32_t udiff_wic_decode(const uint8_t *data, size_t length, uint8_t *out, size_t out_length);

#ifdef __cplusplus
}
#endif
