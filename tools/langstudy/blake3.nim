## Minimal BLAKE3 binding: compiles the official C sources (NEON on arm64)
## straight into the Nim program. Set -d:blake3Dir=/path/to/BLAKE3/c.
const blake3Dir {.strdefine.} = "BLAKE3/c"
const nf = "-O3 -DBLAKE3_USE_NEON=1 -DBLAKE3_NO_SSE2 -DBLAKE3_NO_SSE41 -DBLAKE3_NO_AVX2 -DBLAKE3_NO_AVX512"
{.passC: "-I" & blake3Dir.}
{.compile(blake3Dir & "/blake3.c", nf).}
{.compile(blake3Dir & "/blake3_dispatch.c", nf).}
{.compile(blake3Dir & "/blake3_portable.c", nf).}
{.compile(blake3Dir & "/blake3_neon.c", nf).}

type Blake3* {.importc: "blake3_hasher", header: "blake3.h", bycopy.} = object

proc init*(h: var Blake3) {.importc: "blake3_hasher_init", header: "blake3.h".}
proc update*(h: var Blake3, p: pointer, n: csize_t) {.importc: "blake3_hasher_update", header: "blake3.h".}
proc finalize(h: var Blake3, o: ptr uint8, n: csize_t) {.importc: "blake3_hasher_finalize", header: "blake3.h".}

proc update*(h: var Blake3, s: openArray[byte]) {.inline.} =
  if s.len > 0: h.update(unsafeAddr s[0], csize_t s.len)
proc digest*(h: var Blake3): array[32, uint8] = h.finalize(addr result[0], 32)
proc hex*(d: array[32, uint8]): string =
  const hx = "0123456789abcdef"
  for b in d: result.add hx[b shr 4]; result.add hx[b and 15]
