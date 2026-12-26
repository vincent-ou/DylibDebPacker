#include "ZstdShim.h"
#include <stdlib.h>
#include <string.h>

/* Minimal declarations for the vendored zstd decompressor (ZstdDecLib.c). */
typedef struct ZSTD_DStream_s ZSTD_DStream;
typedef struct { const void *src; size_t size; size_t pos; } ZSTD_inBuffer;
typedef struct { void *dst; size_t size; size_t pos; } ZSTD_outBuffer;
ZSTD_DStream *ZSTD_createDStream(void);
size_t ZSTD_freeDStream(ZSTD_DStream *zds);
size_t ZSTD_initDStream(ZSTD_DStream *zds);
size_t ZSTD_decompressStream(ZSTD_DStream *zds, ZSTD_outBuffer *output, ZSTD_inBuffer *input);
unsigned ZSTD_isError(size_t code);

int zstd_decompress(const unsigned char *input, size_t input_len, unsigned char **output, size_t *output_len) {
    if (!input || !output || !output_len) return -1;
    ZSTD_DStream *stream = ZSTD_createDStream();
    if (!stream) return -2;
    ZSTD_initDStream(stream);

    size_t capacity = input_len * 4 + 1024 * 1024;
    size_t length = 0;
    unsigned char *buffer = (unsigned char *)malloc(capacity);
    if (!buffer) { ZSTD_freeDStream(stream); return -3; }

    ZSTD_inBuffer in = { input, input_len, 0 };
    size_t ret = 1;
    while (in.pos < in.size) {
        if (length == capacity) {
            capacity *= 2;
            unsigned char *grown = (unsigned char *)realloc(buffer, capacity);
            if (!grown) { free(buffer); ZSTD_freeDStream(stream); return -4; }
            buffer = grown;
        }
        ZSTD_outBuffer out = { buffer + length, capacity - length, 0 };
        ret = ZSTD_decompressStream(stream, &out, &in);
        length += out.pos;
        if (ZSTD_isError(ret)) { free(buffer); ZSTD_freeDStream(stream); return -5; }
        if (ret == 0 && in.pos < in.size) {
            /* Frame finished; more frames may follow (concatenated zst). */
            ZSTD_initDStream(stream);
        }
    }
    ZSTD_freeDStream(stream);
    *output = buffer;
    *output_len = length;
    return 0;
}

void zstd_free(unsigned char *ptr) {
    free(ptr);
}
