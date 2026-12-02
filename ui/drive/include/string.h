/* Minimal <string.h> for the freestanding wasm32 build of BLAKE3:
 * clang lowers these builtins to memory.copy/memory.fill (-mbulk-memory). */
#ifndef DRIVE_WASM_STRING_H
#define DRIVE_WASM_STRING_H
#include <stddef.h>
void *memcpy(void *, const void *, size_t);
void *memset(void *, int, size_t);
int memcmp(const void *, const void *, size_t);
size_t strlen(const char *);
#endif
