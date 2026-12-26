#ifndef ZstdShim_h
#define ZstdShim_h

#include <stddef.h>

int zstd_decompress(const unsigned char *input, size_t input_len, unsigned char **output, size_t *output_len);
void zstd_free(unsigned char *ptr);

#endif
