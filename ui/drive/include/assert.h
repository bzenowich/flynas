/* Minimal <assert.h> for the freestanding wasm32 build: asserts compile out. */
#ifndef DRIVE_WASM_ASSERT_H
#define DRIVE_WASM_ASSERT_H
#define assert(x) ((void)0)
#endif
