/*
 * fastcdc.c: FlyNAS Drive FastCDC chunker; see fastcdc.h and
 * docs/drive-api.md §9 for the exact definition this implements.
 *
 * Per chunk, with j the 0-based index of a byte within the chunk:
 *   j <  MIN          not hashed (skipped in one step)
 *   MIN <= j < AVG    fp = (fp << 1) + gear[b]; cut after b if !(fp & MASK_S)
 *   AVG <= j < MAX    same with MASK_L
 *   j == MAX - 1      cut after b regardless
 * fp starts at 0 for every chunk; all arithmetic is mod 2^64. A stream
 * that ends mid-chunk ends with a short final chunk (fastcdc_finish).
 */
#include "fastcdc.h"
#include "fastcdc_gear.h"

void
fastcdc_init(fastcdc_state *s)
{
	s->fp = 0;
	s->pos = 0;
}

size_t
fastcdc_state_size(void)
{
	return sizeof(fastcdc_state);
}

size_t
fastcdc_update(fastcdc_state *s, const uint8_t *buf, size_t len,
    size_t *cuts, size_t ncap)
{
	uint64_t fp = s->fp, pos = s->pos;
	size_t i = 0, n = 0;

	if (ncap == 0)
		return 0;
	while (i < len) {
		size_t avail = len - i;
		uint64_t mask, stop, k;
		const uint8_t *p, *e;
		int hit = 0;

		if (pos < FASTCDC_MIN) {	/* the first MIN bytes are never hashed */
			k = FASTCDC_MIN - pos;
			if (k > avail)
				k = avail;
			pos += k;
			i += (size_t)k;
			continue;
		}
		if (pos < FASTCDC_AVG) {
			mask = FASTCDC_MASK_S;
			stop = FASTCDC_AVG;
		} else {
			mask = FASTCDC_MASK_L;
			stop = FASTCDC_MAX;
		}
		k = stop - pos;
		if (k > avail)
			k = avail;
		p = buf + i;
		e = p + k;
		while (p < e) {
			fp = (fp << 1) + fastcdc_gear[*p++];
			if ((fp & mask) == 0) {
				hit = 1;
				break;
			}
		}
		k = (uint64_t)(p - (buf + i));
		pos += k;
		i += (size_t)k;
		if (hit || pos == FASTCDC_MAX) {
			cuts[n++] = i;
			fp = 0;
			pos = 0;
			if (n == ncap)
				break;
		}
	}
	s->fp = fp;
	s->pos = pos;
	return n;
}

uint64_t
fastcdc_finish(fastcdc_state *s)
{
	uint64_t last = s->pos;

	fastcdc_init(s);
	return last;
}
