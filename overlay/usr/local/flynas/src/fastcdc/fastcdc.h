/*
 * fastcdc.h: FlyNAS Drive content-defined chunker (FastCDC, Xia et al.
 * 2016, normalized chunking level 2). The parameters and the gear table
 * are part of the Drive protocol (docs/drive-api.md §9): every client
 * must cut the same bytes at the same places, so do not change them.
 *
 * Freestanding: no libc, so the same file builds for the server
 * (libfastcdc.so, LuaJIT FFI), the CLI and the browser (wasm32).
 *
 * Streaming use:
 *     fastcdc_state s; size_t cuts[N];
 *     fastcdc_init(&s);
 *     for each buffer b of length n:
 *         size_t off = 0;
 *         for (;;) {
 *             size_t k = fastcdc_update(&s, b + off, n - off, cuts, N);
 *             ... cuts[0..k-1] are chunk ends, as offsets into b + off ...
 *             if (k < N) break;              // whole buffer consumed
 *             off += cuts[k - 1];            // array full: continue after it
 *         }
 *     last = fastcdc_finish(&s);             // length of the final chunk, 0 if none
 * Buffers may be any size, including 0 and 1 byte; the cut points do not
 * depend on how the stream is split. N >= FASTCDC_MAX_CUTS(n) always
 * consumes the whole buffer in one call.
 */
#ifndef FLYNAS_FASTCDC_H
#define FLYNAS_FASTCDC_H

#include <stddef.h>
#include <stdint.h>

#define FASTCDC_MIN	(256u * 1024)		/* 262144 */
#define FASTCDC_AVG	(1024u * 1024)		/* 1048576 */
#define FASTCDC_MAX	(4u * 1024 * 1024)	/* 4194304 */
/* normalization level 2: 2 more mask bits below AVG, 2 fewer above */
#define FASTCDC_MASK_S	0xFFFFFC0000000000ull	/* top 22 bits */
#define FASTCDC_MASK_L	0xFFFFC00000000000ull	/* top 18 bits */

/* upper bound on the cut points one update over n bytes can report */
#define FASTCDC_MAX_CUTS(n)	((n) / FASTCDC_MIN + 1)

typedef struct {
	uint64_t fp;	/* gear hash of the current chunk */
	uint64_t pos;	/* bytes of the current chunk seen so far */
} fastcdc_state;

extern const uint64_t fastcdc_gear[256];

void fastcdc_init(fastcdc_state *s);
/*
 * Scan buf[0..len). Writes the end offset (relative to buf, 1..len) of each
 * chunk that ends inside buf to cuts[], at most ncap of them, and returns
 * how many. If it returns ncap, it stopped right after cuts[ncap-1] and the
 * rest of buf is unconsumed; otherwise all of buf was consumed.
 */
size_t fastcdc_update(fastcdc_state *s, const uint8_t *buf, size_t len,
    size_t *cuts, size_t ncap);
/* End of stream: returns the length of the final chunk (0 if the stream
 * ended on a cut or was empty) and resets the state for a new stream. */
uint64_t fastcdc_finish(fastcdc_state *s);
/* sizeof(fastcdc_state), for FFI/WASM callers that allocate it */
size_t fastcdc_state_size(void);

#endif
