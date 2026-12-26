#include <stdint.h>
#include <stddef.h>
void * _Nullable x4_start(const uint8_t * _Nonnull code, const uint8_t * _Nonnull salt, const uint8_t * _Nonnull request, uint8_t * _Nonnull settings);
void x4_frame(void * _Nonnull link, const uint8_t * _Nonnull src, size_t length, uint8_t * _Nonnull output);
void x4_free(void * _Nonnull link);
