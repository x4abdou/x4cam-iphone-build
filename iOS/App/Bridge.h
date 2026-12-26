#include <stdint.h>
#include <stddef.h>
void * _Nonnull x4_begin(const uint8_t * _Nonnull code, uint8_t * _Nonnull hello);
void * _Nonnull x4_resume(const uint8_t * _Nonnull secret, uint8_t * _Nonnull hello);
void x4_cancel(void * _Nonnull pending);
uint8_t x4_control(void * _Nonnull session,const uint8_t * _Nonnull data,uint8_t * _Nonnull output);
void * _Nullable x4_start(void * _Nonnull pending, const uint8_t * _Nonnull request, uint8_t * _Nonnull settings);
void x4_frame(void * _Nonnull link, const uint8_t * _Nonnull src, size_t length, uint8_t * _Nonnull output);
void x4_free(void * _Nonnull link);
