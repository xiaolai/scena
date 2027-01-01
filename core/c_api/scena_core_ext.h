#ifndef SCENA_CORE_EXT_H
#define SCENA_CORE_EXT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Additive flat-scalar companion to spina_buf_free (ABI v1) for FFI callers
 * that cannot portably pass a 24-byte struct by value (e.g., Go purego).
 */
void spina_buf_free_parts(uint8_t *ptr, size_t len, size_t cap);

#ifdef __cplusplus
}
#endif

#endif /* SCENA_CORE_EXT_H */
