/*
 * chunker_wasm.c: the browser's Drive chunker and hasher (wasm32), from the
 * same C the server runs: FastCDC (src/fastcdc) + BLAKE3 (src/blake3,
 * portable). docs/drive-api.md §9 defines what it must compute. Built by
 * ui/build-drive-wasm.sh into static/drive/chunker.wasm; driven by
 * static/drive/js/chunk-worker.js (one instance per Worker, so the state
 * is global).
 *
 * Stream use (JS):
 *   dw_begin(want_file_hash)
 *   repeat: copy <= dw_in_cap() bytes to dw_in(); n = dw_feed(len);
 *           read n records from dw_out()
 *   n = dw_end(); read n (0 or 1) records; dw_digest() = content_hash[32]
 *           followed by the whole-file BLAKE3[32] (if asked for)
 * A record is 36 bytes: the chunk's BLAKE3-256, then its length as u32 LE,
 * which is exactly one entry of the packed manifest (§9.3).
 */
#include <stdint.h>
#include <string.h>
#include "blake3.h"
#include "fastcdc.h"

#define IN_CAP	(1u << 20)	/* bytes per dw_feed */
#define NCAP	16		/* >= FASTCDC_MAX_CUTS(IN_CAP) = 5 */
#define REC	36

static uint8_t inbuf[IN_CAP];
static uint8_t outbuf[(NCAP + 1) * REC];
static uint8_t digest[64];
static fastcdc_state cdc;
static blake3_hasher chunk_h, man_h, file_h;
static uint32_t chunk_len;
static int want_file;

#define EXPORT(name) __attribute__((export_name(#name)))

EXPORT(dw_in) uint8_t *dw_in(void) { return inbuf; }
EXPORT(dw_in_cap) uint32_t dw_in_cap(void) { return IN_CAP; }
EXPORT(dw_out) uint8_t *dw_out(void) { return outbuf; }
EXPORT(dw_digest) uint8_t *dw_digest(void) { return digest; }

static void
emit(uint8_t *rec)
{
	blake3_hasher_finalize(&chunk_h, rec, 32);
	rec[32] = chunk_len & 0xff;
	rec[33] = (chunk_len >> 8) & 0xff;
	rec[34] = (chunk_len >> 16) & 0xff;
	rec[35] = (chunk_len >> 24) & 0xff;
	blake3_hasher_update(&man_h, rec, REC);
	blake3_hasher_reset(&chunk_h);
	chunk_len = 0;
}

EXPORT(dw_begin) void
dw_begin(int file_hash)
{
	fastcdc_init(&cdc);
	blake3_hasher_init(&chunk_h);
	blake3_hasher_init(&man_h);
	blake3_hasher_init(&file_h);
	chunk_len = 0;
	want_file = file_hash;
}

EXPORT(dw_feed) uint32_t
dw_feed(uint32_t len)
{
	size_t cuts[NCAP], prev = 0, k, j;
	uint32_t n = 0;

	if (len > IN_CAP)
		len = IN_CAP;
	if (want_file)
		blake3_hasher_update(&file_h, inbuf, len);
	k = fastcdc_update(&cdc, inbuf, len, cuts, NCAP);
	for (j = 0; j < k; j++) {
		blake3_hasher_update(&chunk_h, inbuf + prev, cuts[j] - prev);
		chunk_len += (uint32_t)(cuts[j] - prev);
		prev = cuts[j];
		emit(outbuf + REC * n++);
	}
	blake3_hasher_update(&chunk_h, inbuf + prev, len - prev);
	chunk_len += (uint32_t)(len - prev);
	return n;
}

EXPORT(dw_end) uint32_t
dw_end(void)
{
	uint32_t n = 0;

	if (fastcdc_finish(&cdc) > 0)
		emit(outbuf + REC * n++);
	blake3_hasher_finalize(&man_h, digest, 32);
	blake3_hasher_finalize(&file_h, digest + 32, 32);
	return n;
}

/* One-shot BLAKE3-256 of dw_in()[0..len) into dw_digest()[0..32). */
EXPORT(dw_hash) void
dw_hash(uint32_t len)
{
	blake3_hasher h;

	if (len > IN_CAP)
		len = IN_CAP;
	blake3_hasher_init(&h);
	blake3_hasher_update(&h, inbuf, len);
	blake3_hasher_finalize(&h, digest, 32);
}
