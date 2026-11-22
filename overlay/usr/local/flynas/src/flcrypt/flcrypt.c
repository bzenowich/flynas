/*
 * flcrypt — FlyNAS disk encryption headers and unlock.
 *
 * Each RAID6 member is a dm-crypt mapping of a disk slice.  The slice
 * starts with a 4 KB header (a copy sits in the last 4 KB), which holds
 * the cipher, sector size and data area of the mapping and up to eight
 * key slots.  Each slot wraps the member's random master key with a key
 * derived from a passphrase, a recovery key or a keyfile, so any of them
 * opens the member and each can be changed without rewriting data.
 * Every member has its own master key and salts; the same passphrase
 * opens all of them.  The format is in docs/encryption.md §8 of
 * hammer2-raid6, and in the comments on struct flc_hdr below.
 *
 *   flcrypt format [-f] [-c cipher] [-b keybytes] [-s secsize] [-t ms]
 *                  [-L label] [-r] [-k keyfile] [-P passfile] DEV...
 *   flcrypt open   [-n] [-p prefix] [-k keyfile | -P passfile] DEV...
 *   flcrypt close  NAME... | -a
 *   flcrypt dump   DEV...
 *   flcrypt addkey [-s slot] [-t ms] [-k keyfile | -P passfile]
 *                  (-N | -Q newpassfile | -K newkeyfile | -r) [-l name] DEV...
 *   flcrypt delkey -s slot [-f] [-k keyfile | -P passfile] DEV...
 *   flcrypt passwd [-t ms] [-k keyfile | -P passfile] [-Q newpassfile] DEV...
 *   flcrypt join   -m LIVEDEV -i INDEX [-f] [-t ms] [-P passfile]
 *                  [-k keyfile] [-R recoveryfile] NEWDEV
 *   flcrypt backup DEV FILE
 *   flcrypt restore [-f] DEV FILE
 *   flcrypt repair DEV...
 *
 * -P FILE reads the passphrase from the first line of FILE ("-" is stdin);
 * without it, flcrypt asks on /dev/tty.  open maps member i as
 * /dev/mapper/<prefix>i (prefix "h2c") and unlocks the members in
 * parallel; it exits 0 if all opened, 2 if none did, 3 if some did.
 *
 * Builds on DragonFly (LibreSSL in libprivate_crypto, libdevmapper) and
 * on Linux with OpenSSL; -DFLC_NO_DM leaves out open/close (used for the
 * host-side tests of the header code).
 */
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <sys/time.h>
#include <ctype.h>
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <signal.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#ifdef __DragonFly__
#include <sys/mount.h>
#include <sys/diskslice.h>
#include <sys/param.h>
#include <sys/linker.h>
#include <sys/module.h>
#include <machine/endian.h>
#elif defined(__linux__)
#include <linux/fs.h>
#include <endian.h>
#endif

#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/rand.h>
#include <openssl/sha.h>

#ifndef FLC_NO_DM
#include <libdevmapper.h>
#endif

#if BYTE_ORDER != LITTLE_ENDIAN
#error "flcrypt stores the header in host order: little-endian only"
#endif

#define FLC_MAGIC	"FLYNASCR"
#define FLC_VERSION	1
#define FLC_HDR_SIZE	4096
#define FLC_RESERVE	(1024 * 1024)	/* head and tail areas, bytes */
#define FLC_NSLOTS	8
#define FLC_SALT	32
#define FLC_KEYMAX	64
#define FLC_NONCE	12
#define FLC_TAG		16
#define FLC_SUMOFF	(FLC_HDR_SIZE - SHA256_DIGEST_LENGTH)

#define SLOT_EMPTY	0
#define SLOT_PASS	1	/* passphrase, PBKDF2 calibrated to -t ms */
#define SLOT_KEYFILE	2	/* contents of a keyfile (>= 32 bytes) */
#define SLOT_RECOVERY	3	/* generated recovery key (160 bits) */

#define KDF_PBKDF2_SHA512 1

#define FLAG_IV_LARGE	0x0001	/* dm option iv_large_sectors */

#define DEF_CIPHER	"xchacha12,aes-adiantum-plain64"
#define DEF_SECSIZE	4096
#define DEF_MS		1000
#define MIN_ITER	100000
#define FAST_ITER	1000	/* keyfile and recovery slots: high entropy */

/*
 * One key slot, 160 bytes.  The master key is wrapped with AES-256-GCM
 * under PBKDF2-HMAC-SHA512(secret, salt, iter); the additional data is
 * the header's fixed part (bytes 24..200), the slot index and the
 * slot's own type, kdf, iter, salt and name, so a slot cannot be moved
 * to another header or slot, and changing the cipher, sizes or offsets
 * makes every slot fail to open.
 */
struct flc_slot {
	uint32_t	type;
	uint32_t	kdf;
	uint32_t	iter;
	uint32_t	reserved;
	uint8_t		salt[FLC_SALT];
	uint8_t		nonce[FLC_NONCE];
	uint8_t		pad[4];
	uint8_t		wrapped[FLC_KEYMAX];	/* key_bytes used */
	uint8_t		tag[FLC_TAG];
	char		name[16];
};

/*
 * The header, 4096 bytes, little-endian, at byte 0 of the slice and in
 * its last 4096 bytes (rounded down to 4 KB).  Of two valid copies the
 * one with the higher seq wins.  The data area (the mapping) starts at
 * data_offset (1 MB) and ends 1 MB before the end of the slice; the IV
 * sector numbers count from the start of the data area.  sum is
 * SHA-256 over bytes 0..4063 and only detects damage: integrity of the
 * fields that matter comes from the slots' GCM tags.
 */
struct flc_hdr {
	char		magic[8];		/*   0 */
	uint32_t	version;		/*   8 */
	uint32_t	hdr_size;		/*  12 */
	uint64_t	seq;			/*  16 */
	/* fixed part: never changes after format */
	uint8_t		array_uuid[16];		/*  24 */
	uint8_t		member_uuid[16];	/*  40 */
	uint32_t	member_index;		/*  56 */
	uint32_t	member_count;		/*  60 */
	char		label[32];		/*  64 */
	char		cipher[64];		/*  96 */
	uint32_t	key_bytes;		/* 160 */
	uint32_t	sector_size;		/* 164 */
	uint32_t	flags;			/* 168 */
	uint32_t	reserved0;		/* 172 */
	uint64_t	data_offset;		/* 176 bytes */
	uint64_t	data_size;		/* 184 bytes */
	uint64_t	created;		/* 192 unix time */
	/* end of fixed part (200) */
	uint8_t		pad0[56];		/* 200 */
	struct flc_slot	slots[FLC_NSLOTS];	/* 256 */
	uint8_t		key_check[32];		/* 1536 HMAC-SHA256 */
	uint8_t		pad1[FLC_SUMOFF - 1568];
	uint8_t		sum[SHA256_DIGEST_LENGTH];	/* 4064 */
};

#define FIXED_OFF	offsetof(struct flc_hdr, array_uuid)
#define FIXED_END	offsetof(struct flc_hdr, pad0)

_Static_assert(sizeof(struct flc_slot) == 160, "slot size");
_Static_assert(sizeof(struct flc_hdr) == FLC_HDR_SIZE, "header size");
_Static_assert(offsetof(struct flc_hdr, slots) == 256, "slots offset");
_Static_assert(FIXED_END == 200, "fixed part");

/* One device and what we know about it. */
struct dev {
	const char	*path;
	int		fd;
	off_t		media;		/* bytes */
	struct flc_hdr	hdr;		/* newest valid copy */
	int		valid[2];	/* primary, backup */
	uint64_t	seq[2];
};

static int verbose;
static const char *passfile;	/* -P */
static const char *keyfile;	/* -k */

static void
usage(void)
{
	fprintf(stderr,
"usage: flcrypt format [-f] [-c cipher] [-b keybytes] [-s secsize] [-t ms]\n"
"                      [-L label] [-r] [-k keyfile] [-P passfile] DEV...\n"
"       flcrypt open [-n] [-p prefix] [-k keyfile | -P passfile] DEV...\n"
"       flcrypt close NAME... | -a\n"
"       flcrypt dump DEV...\n"
"       flcrypt addkey [-s slot] [-t ms] [-k keyfile | -P passfile]\n"
"                      (-N | -Q newpassfile | -K newkeyfile | -r) [-l name] DEV...\n"
"       flcrypt delkey -s slot [-f] [-k keyfile | -P passfile] DEV...\n"
"       flcrypt passwd [-t ms] [-k keyfile | -P passfile] [-Q newpassfile] DEV...\n"
"       flcrypt join -m LIVEDEV -i INDEX [-f] [-t ms] [-P passfile]\n"
"                    [-k keyfile] [-R recoveryfile] NEWDEV\n"
"       flcrypt backup DEV FILE\n"
"       flcrypt restore [-f] DEV FILE\n"
"       flcrypt repair DEV...\n");
	exit(1);
}

/* ---------------------------------------------------------------- */
/* secrets                                                          */

struct secret {
	int		type;		/* SLOT_PASS (also tries RECOVERY), SLOT_KEYFILE */
	size_t		len;
	unsigned char	buf[1024 * 1024];
};

static void *
secure_alloc(size_t len)
{
	void *p;

	p = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE,
	    -1, 0);
	if (p == MAP_FAILED)
		err(1, "mmap");
	(void)mlock(p, len);	/* best effort */
	return p;
}

static void
secure_free(void *p, size_t len)
{
	explicit_bzero(p, len);
	munlock(p, len);
	munmap(p, len);
}

static struct secret *
secret_new(void)
{
	struct secret *s = secure_alloc(sizeof(*s));

	s->len = 0;
	return s;
}

static void
secret_free(struct secret *s)
{
	if (s != NULL)
		secure_free(s, sizeof(*s));
}

static void
read_line(int fd, struct secret *s, const char *what)
{
	ssize_t n;
	char c;

	s->len = 0;
	for (;;) {
		n = read(fd, &c, 1);
		if (n < 0 && errno == EINTR)
			continue;
		if (n <= 0 || c == '\n')
			break;
		if (s->len >= 1024)
			errx(1, "%s too long (1024 bytes at most)", what);
		s->buf[s->len++] = c;
	}
	if (s->len > 0 && s->buf[s->len - 1] == '\r')
		--s->len;
	c = 0;
}

static void
tty_prompt(const char *prompt, struct secret *s)
{
	struct termios t, t0;
	int fd;

	if ((fd = open("/dev/tty", O_RDWR)) < 0)
		errx(1, "no terminal to ask for the passphrase on (use -P)");
	if (tcgetattr(fd, &t0) < 0)
		err(1, "tcgetattr");
	t = t0;
	t.c_lflag &= ~(ECHO | ECHONL);
	t.c_lflag |= ICANON;
	(void)write(fd, prompt, strlen(prompt));
	tcsetattr(fd, TCSAFLUSH, &t);
	read_line(fd, s, "passphrase");
	tcsetattr(fd, TCSAFLUSH, &t0);
	(void)write(fd, "\n", 1);
	close(fd);
}

/* Read a passphrase from FILE ("-" = stdin), or from the terminal. */
static struct secret *
get_pass(const char *file, const char *prompt, int confirm)
{
	struct secret *s = secret_new(), *s2;
	int fd;

	s->type = SLOT_PASS;
	if (file != NULL) {
		if (strcmp(file, "-") == 0)
			fd = 0;
		else if ((fd = open(file, O_RDONLY)) < 0)
			err(1, "%s", file);
		read_line(fd, s, "passphrase");
		if (fd != 0)
			close(fd);
	} else {
		tty_prompt(prompt, s);
		if (confirm) {
			s2 = secret_new();
			tty_prompt("Repeat: ", s2);
			if (s2->len != s->len ||
			    memcmp(s2->buf, s->buf, s->len) != 0)
				errx(1, "the passphrases differ");
			secret_free(s2);
		}
	}
	if (s->len == 0)
		errx(1, "empty passphrase");
	if (confirm && s->len < 8)
		errx(1, "passphrase too short (8 characters at least)");
	return s;
}

static struct secret *
get_keyfile(const char *file)
{
	struct secret *s = secret_new();
	ssize_t n;
	int fd;

	s->type = SLOT_KEYFILE;
	if ((fd = open(file, O_RDONLY)) < 0)
		err(1, "%s", file);
	while (s->len < sizeof(s->buf)) {
		n = read(fd, s->buf + s->len, sizeof(s->buf) - s->len);
		if (n < 0)
			err(1, "%s", file);
		if (n == 0)
			break;
		s->len += n;
	}
	close(fd);
	if (s->len < 32)
		errx(1, "%s: a keyfile needs 32 bytes at least", file);
	return s;
}

/* The secret that authorises this command: -k, -P or the terminal. */
static struct secret *
get_auth(void)
{
	if (keyfile != NULL)
		return get_keyfile(keyfile);
	return get_pass(passfile, "Passphrase: ", 0);
}

/*
 * Recovery keys: 20 random bytes as 32 base32 characters in groups of
 * four.  When opening, any passphrase is also tried, canonicalised
 * (dashes and spaces dropped, upper case), against the recovery slots.
 */
static const char b32[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

static struct secret *
recovery_new(char *display, size_t dlen)
{
	struct secret *s = secret_new();
	unsigned char r[20];
	int i, bits = 0, n = 0;
	unsigned int acc = 0;

	if (RAND_bytes(r, sizeof(r)) != 1)
		errx(1, "RAND_bytes failed");
	s->type = SLOT_RECOVERY;
	for (i = 0; i < 20; ++i) {
		acc = (acc << 8) | r[i];
		bits += 8;
		while (bits >= 5) {
			s->buf[n++] = b32[(acc >> (bits - 5)) & 31];
			bits -= 5;
		}
	}
	s->len = n;		/* 32 */
	explicit_bzero(r, sizeof(r));
	for (i = 0, n = 0; i < 32 && (size_t)n + 2 < dlen; ++i) {
		if (i > 0 && i % 4 == 0)
			display[n++] = '-';
		display[n++] = s->buf[i];
	}
	display[n] = 0;
	return s;
}

static int
canon_recovery(const struct secret *in, struct secret *out)
{
	size_t i;
	int c;

	out->len = 0;
	for (i = 0; i < in->len; ++i) {
		c = in->buf[i];
		if (c == '-' || c == ' ')
			continue;
		c = toupper(c);
		if (strchr(b32, c) == NULL || c == 0)
			return 0;
		out->buf[out->len++] = c;
	}
	return out->len == 32;
}

/* ---------------------------------------------------------------- */
/* crypto                                                           */

/* Returns 0 for a KDF this version doesn't know (a newer flcrypt's slot). */
static int
kdf(const struct secret *s, const struct flc_slot *sl, unsigned char kek[32])
{
	if (sl->kdf != KDF_PBKDF2_SHA512)
		return 0;
	if (PKCS5_PBKDF2_HMAC((const char *)s->buf, s->len, sl->salt,
	    FLC_SALT, sl->iter, EVP_sha512(), 32, kek) != 1)
		errx(1, "PBKDF2 failed");
	return 1;
}

static void
slot_aad(const struct flc_hdr *h, int idx, const struct flc_slot *sl,
    unsigned char *aad, size_t *len)
{
	uint32_t i = idx;
	size_t n = 0;

	memcpy(aad + n, (const char *)h + FIXED_OFF, FIXED_END - FIXED_OFF);
	n += FIXED_END - FIXED_OFF;
	memcpy(aad + n, &i, 4);
	n += 4;
	memcpy(aad + n, sl, offsetof(struct flc_slot, nonce));
	n += offsetof(struct flc_slot, nonce);
	memcpy(aad + n, sl->name, sizeof(sl->name));
	n += sizeof(sl->name);
	*len = n;
}

/* Wrap (enc = 1) or unwrap the master key.  Unwrap returns 0 on a bad tag. */
static int
gcm(int enc, const unsigned char kek[32], const struct flc_hdr *h, int idx,
    struct flc_slot *sl, unsigned char *key)
{
	unsigned char aad[256];
	size_t aadlen;
	EVP_CIPHER_CTX *c;
	int len, ok = 0;

	slot_aad(h, idx, sl, aad, &aadlen);
	if ((c = EVP_CIPHER_CTX_new()) == NULL)
		errx(1, "EVP_CIPHER_CTX_new");
	if (EVP_CipherInit_ex(c, EVP_aes_256_gcm(), NULL, NULL, NULL, enc) != 1 ||
	    EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_GCM_SET_IVLEN, FLC_NONCE, NULL) != 1 ||
	    EVP_CipherInit_ex(c, NULL, NULL, kek, sl->nonce, enc) != 1 ||
	    EVP_CipherUpdate(c, NULL, &len, aad, aadlen) != 1)
		errx(1, "AES-GCM setup failed");
	if (enc) {
		if (EVP_CipherUpdate(c, sl->wrapped, &len, key,
		    h->key_bytes) != 1 ||
		    EVP_CipherFinal_ex(c, sl->wrapped + len, &len) != 1 ||
		    EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_GCM_GET_TAG, FLC_TAG,
		    sl->tag) != 1)
			errx(1, "AES-GCM encrypt failed");
		ok = 1;
	} else {
		if (EVP_CipherUpdate(c, key, &len, sl->wrapped,
		    h->key_bytes) != 1 ||
		    EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_GCM_SET_TAG, FLC_TAG,
		    sl->tag) != 1)
			errx(1, "AES-GCM decrypt failed");
		ok = EVP_CipherFinal_ex(c, key + len, &len) == 1;
		if (!ok)
			explicit_bzero(key, h->key_bytes);
	}
	EVP_CIPHER_CTX_free(c);
	explicit_bzero(aad, sizeof(aad));
	return ok;
}

static void
key_check(const struct flc_hdr *h, const unsigned char *key,
    unsigned char out[32])
{
	unsigned char msg[13 + 16];
	unsigned int len = 32;

	memcpy(msg, "flcrypt-check", 13);
	memcpy(msg + 13, h->member_uuid, 16);
	if (HMAC(EVP_sha256(), key, h->key_bytes, msg, sizeof(msg), out,
	    &len) == NULL)
		errx(1, "HMAC failed");
}

static double
now_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

/* PBKDF2-SHA512 iterations that take about ms milliseconds here. */
static uint32_t
calibrate(int ms)
{
	struct secret *s = secret_new();
	struct flc_slot sl;
	unsigned char kek[32];
	uint32_t iter = 20000;
	double t, dt;

	memset(&sl, 0, sizeof(sl));
	sl.kdf = KDF_PBKDF2_SHA512;
	memcpy(s->buf, "calibrate", 9);
	s->len = 9;
	for (;;) {
		sl.iter = iter;
		t = now_ms();
		kdf(s, &sl, kek);
		dt = now_ms() - t;
		if (dt > 150 || iter >= (1U << 30))
			break;
		iter *= 4;
	}
	secret_free(s);
	t = (double)iter * ms / (dt > 0.001 ? dt : 0.001);
	if (t < MIN_ITER)
		t = MIN_ITER;
	if (t > 4e9)
		t = 4e9;
	return (uint32_t)t;
}

/* Fill slot idx of h with secret s wrapping key. */
static void
slot_set(struct flc_hdr *h, int idx, const struct secret *s, uint32_t iter,
    const char *name, const unsigned char *key)
{
	struct flc_slot *sl = &h->slots[idx];
	unsigned char kek[32];

	memset(sl, 0, sizeof(*sl));
	sl->type = s->type;
	sl->kdf = KDF_PBKDF2_SHA512;
	sl->iter = s->type == SLOT_PASS ? iter : FAST_ITER;
	if (name != NULL)
		strncpy(sl->name, name, sizeof(sl->name) - 1);
	if (RAND_bytes(sl->salt, FLC_SALT) != 1 ||
	    RAND_bytes(sl->nonce, FLC_NONCE) != 1)
		errx(1, "RAND_bytes failed");
	kdf(s, sl, kek);
	gcm(1, kek, h, idx, sl, (unsigned char *)key);
	explicit_bzero(kek, sizeof(kek));
}

/*
 * Find the master key with secret s.  Returns the slot index, or -1.
 * A passphrase is also tried against the recovery slots.
 */
static int
unlock_hdr(const struct flc_hdr *h, const struct secret *s, unsigned char *key)
{
	struct secret *rc = NULL;
	const struct secret *try;
	unsigned char kek[32], chk[32];
	struct flc_slot sl;
	int i, found = -1;

	for (i = 0; i < FLC_NSLOTS && found < 0; ++i) {
		sl = h->slots[i];
		try = s;
		if (sl.type == SLOT_EMPTY)
			continue;
		if (s->type == SLOT_KEYFILE && sl.type != SLOT_KEYFILE)
			continue;
		if (s->type == SLOT_PASS && sl.type == SLOT_KEYFILE)
			continue;
		if (sl.type == SLOT_RECOVERY) {
			if (rc == NULL)
				rc = secret_new();
			if (!canon_recovery(s, rc))
				continue;
			try = rc;
		}
		if (!kdf(try, &sl, kek))
			continue;
		if (gcm(0, kek, h, i, &sl, key)) {
			key_check(h, key, chk);
			if (memcmp(chk, h->key_check, 32) == 0)
				found = i;
			else
				explicit_bzero(key, h->key_bytes);
		}
	}
	explicit_bzero(kek, sizeof(kek));
	secret_free(rc);
	return found;
}

/* ---------------------------------------------------------------- */
/* devices and headers                                              */

static off_t
media_size(int fd, const char *path)
{
	struct stat st;

	if (fstat(fd, &st) < 0)
		err(1, "%s", path);
	if (S_ISREG(st.st_mode))
		return st.st_size;
#ifdef __DragonFly__
	{
		struct partinfo pi;

		if (ioctl(fd, DIOCGPART, &pi) < 0)
			err(1, "%s: DIOCGPART", path);
		return (off_t)pi.media_size;
	}
#elif defined(__linux__)
	{
		uint64_t sz;

		if (ioctl(fd, BLKGETSIZE64, &sz) < 0)
			err(1, "%s: BLKGETSIZE64", path);
		return (off_t)sz;
	}
#else
	errx(1, "%s: unsupported device type", path);
#endif
}

static off_t
backup_off(off_t media)
{
	return (media & ~(off_t)(FLC_HDR_SIZE - 1)) - FLC_HDR_SIZE;
}

static void
hdr_sum(const struct flc_hdr *h, unsigned char out[SHA256_DIGEST_LENGTH])
{
	SHA256((const unsigned char *)h, FLC_SUMOFF, out);
}

static int
hdr_ok(const struct flc_hdr *h)
{
	unsigned char sum[SHA256_DIGEST_LENGTH];

	if (memcmp(h->magic, FLC_MAGIC, 8) != 0 || h->version != FLC_VERSION ||
	    h->hdr_size != FLC_HDR_SIZE)
		return 0;
	hdr_sum(h, sum);
	if (memcmp(sum, h->sum, sizeof(sum)) != 0)
		return 0;
	if (h->key_bytes == 0 || h->key_bytes > FLC_KEYMAX ||
	    h->sector_size < 512 || (h->sector_size & (h->sector_size - 1)) ||
	    h->data_offset % h->sector_size || h->data_size % h->sector_size ||
	    memchr(h->cipher, 0, sizeof(h->cipher)) == NULL)
		return 0;
	return 1;
}

static void
xpread(int fd, void *buf, size_t len, off_t off, const char *path)
{
	ssize_t n = pread(fd, buf, len, off);

	if (n < 0)
		err(1, "%s: read at %jd", path, (intmax_t)off);
	if ((size_t)n != len)
		errx(1, "%s: short read at %jd", path, (intmax_t)off);
}

static void
xpwrite(int fd, const void *buf, size_t len, off_t off, const char *path)
{
	ssize_t n = pwrite(fd, buf, len, off);

	if (n < 0)
		err(1, "%s: write at %jd", path, (intmax_t)off);
	if ((size_t)n != len)
		errx(1, "%s: short write at %jd", path, (intmax_t)off);
}

/*
 * Refuse to write a header onto a device that is mounted or under a
 * device-mapper table (an open member): that would destroy live data.
 */
static void
refuse_busy(const char *path)
{
	(void)path;		/* unused when neither check is built */
#ifdef __DragonFly__
	struct statfs *mnt;
	const char *p, *base;
	size_t len = strlen(path);
	int i, n;

	n = getmntinfo(&mnt, MNT_NOWAIT);
	for (i = 0; i < n; ++i) {
		/* hammer2 RAID6: "dev1:dev2:...@LABEL" */
		for (p = mnt[i].f_mntfromname; (p = strstr(p, path)) != NULL;
		    p += len) {
			base = mnt[i].f_mntfromname;
			if ((p == base || p[-1] == ':') &&
			    (p[len] == 0 || p[len] == ':' || p[len] == '@'))
				errx(1, "%s is mounted on %s", path,
				    mnt[i].f_mntonname);
		}
	}
#endif
#ifndef FLC_NO_DM
	{
		struct dm_task *dmt, *t;
		struct dm_names *nm;
		unsigned next;
		uint64_t start, length;
		char *type, *params, pat[1100];
		void *it;

		snprintf(pat, sizeof(pat), " %s ", path);
		if ((dmt = dm_task_create(DM_DEVICE_LIST)) == NULL ||
		    !dm_task_run(dmt))
			return;		/* dm not loaded: nothing mapped */
		nm = dm_task_get_names(dmt);
		if (nm != NULL && nm->dev != 0) {
			do {
				next = nm->next;
				if ((t = dm_task_create(DM_DEVICE_TABLE)) &&
				    dm_task_set_name(t, nm->name) &&
				    dm_task_run(t)) {
					it = NULL;
					do {
						it = dm_get_next_target(t, it,
						    &start, &length, &type,
						    &params);
						if (params != NULL &&
						    (strstr(params, pat) ||
						    strncmp(params, pat + 1,
						    strlen(pat + 1)) == 0))
							errx(1, "%s is in use "
							    "by /dev/mapper/%s",
							    path, nm->name);
					} while (it != NULL);
				}
				if (t != NULL)
					dm_task_destroy(t);
				nm = (struct dm_names *)((char *)nm + next);
			} while (next != 0);
		}
		dm_task_destroy(dmt);
	}
#endif
}

/* Open DEV and read its headers.  need: 1 = a valid header is required. */
static void
dev_open(struct dev *d, const char *path, int rw, int need)
{
	static struct flc_hdr h[2] __attribute__((aligned(4096)));
	off_t off[2];
	int i, best;

	memset(d, 0, sizeof(*d));
	d->path = path;
	if ((d->fd = open(path, rw ? O_RDWR : O_RDONLY)) < 0)
		err(1, "%s", path);
	d->media = media_size(d->fd, path);
	if (d->media < 4 * FLC_RESERVE)
		errx(1, "%s: too small (%jd bytes)", path, (intmax_t)d->media);
	off[0] = 0;
	off[1] = backup_off(d->media);
	best = -1;
	for (i = 0; i < 2; ++i) {
		xpread(d->fd, &h[i], FLC_HDR_SIZE, off[i], path);
		d->valid[i] = hdr_ok(&h[i]);
		d->seq[i] = d->valid[i] ? h[i].seq : 0;
		if (d->valid[i] && (best < 0 || h[i].seq > h[best].seq))
			best = i;
	}
	if (best >= 0) {
		d->hdr = h[best];
		/* both copies valid but different: the older is stale */
		if (d->valid[0] && d->valid[1] && d->seq[0] != d->seq[1])
			warnx("%s: %s header is stale (seq %ju vs %ju); "
			    "run flcrypt repair", path,
			    best == 0 ? "backup" : "primary",
			    (uintmax_t)d->seq[1 - best],
			    (uintmax_t)d->seq[best]);
		else if (!d->valid[0] || !d->valid[1])
			warnx("%s: %s header is damaged; run flcrypt repair",
			    path, d->valid[0] ? "backup" : "primary");
		if ((off_t)(d->hdr.data_offset + d->hdr.data_size) >
		    backup_off(d->media))
			errx(1, "%s: header's data area runs past the device",
			    path);
	} else if (need) {
		errx(1, "%s: no flcrypt header", path);
	}
	explicit_bzero(h, sizeof(h));
}

/* Write h as both copies with seq + 1. */
static void
dev_write(struct dev *d, struct flc_hdr *h)
{
	static struct flc_hdr buf __attribute__((aligned(4096)));

	h->seq++;
	hdr_sum(h, h->sum);
	buf = *h;
	xpwrite(d->fd, &buf, FLC_HDR_SIZE, backup_off(d->media), d->path);
	if (fsync(d->fd) < 0 && errno != EINVAL && errno != ENOTSUP)
		warn("%s: fsync", d->path);
	xpwrite(d->fd, &buf, FLC_HDR_SIZE, 0, d->path);
	if (fsync(d->fd) < 0 && errno != EINVAL && errno != ENOTSUP)
		warn("%s: fsync", d->path);
	explicit_bzero(&buf, sizeof(buf));
	d->hdr = *h;
	d->valid[0] = d->valid[1] = 1;
	d->seq[0] = d->seq[1] = h->seq;
}

static void
hexstr(const uint8_t *b, size_t n, char *out)
{
	size_t i;

	for (i = 0; i < n; ++i)
		sprintf(out + 2 * i, "%02x", b[i]);
}

static void
uuid_str(const uint8_t *u, char *out)
{
	char h[33];

	hexstr(u, 16, h);
	sprintf(out, "%.8s-%.4s-%.4s-%.4s-%.12s", h, h + 8, h + 12, h + 16,
	    h + 20);
}

static void
new_uuid(uint8_t *u)
{
	if (RAND_bytes(u, 16) != 1)
		errx(1, "RAND_bytes failed");
	u[6] = (u[6] & 0x0f) | 0x40;
	u[8] = (u[8] & 0x3f) | 0x80;
}

static int
slot_free(const struct flc_hdr *h)
{
	int i;

	for (i = 0; i < FLC_NSLOTS; ++i)
		if (h->slots[i].type == SLOT_EMPTY)
			return i;
	return -1;
}

static int
slot_count(const struct flc_hdr *h)
{
	int i, n = 0;

	for (i = 0; i < FLC_NSLOTS; ++i)
		n += h->slots[i].type != SLOT_EMPTY;
	return n;
}

static const char *
slot_type(uint32_t t)
{
	switch (t) {
	case SLOT_PASS:		return "passphrase";
	case SLOT_KEYFILE:	return "keyfile";
	case SLOT_RECOVERY:	return "recovery";
	default:		return "?";
	}
}

/* ---------------------------------------------------------------- */
/* commands                                                         */

static int
cmd_format(int argc, char **argv)
{
	const char *cipher = DEF_CIPHER, *label = "";
	int ch, i, force = 0, recovery = 0, ms = DEF_MS, keybytes = 0;
	int secsize = DEF_SECSIZE;
	struct secret *pass, *kf = NULL, *rk = NULL;
	struct dev *d;
	struct flc_hdr h;
	unsigned char key[FLC_KEYMAX];
	uint8_t array_uuid[16];
	char rdisp[48], u[40];
	uint32_t iter;
	off_t end;
	void *zero;

	while ((ch = getopt(argc, argv, "b:c:fk:L:P:rs:t:v")) != -1) {
		switch (ch) {
		case 'b': keybytes = atoi(optarg); break;
		case 'c': cipher = optarg; break;
		case 'f': force = 1; break;
		case 'k': keyfile = optarg; break;
		case 'L': label = optarg; break;
		case 'P': passfile = optarg; break;
		case 'r': recovery = 1; break;
		case 's': secsize = atoi(optarg); break;
		case 't': ms = atoi(optarg); break;
		case 'v': verbose = 1; break;
		default: usage();
		}
	}
	argc -= optind;
	argv += optind;
	if (argc < 1)
		usage();
	if (keybytes == 0)
		keybytes = strstr(cipher, "xts") != NULL ? 64 : 32;
	if (keybytes < 16 || keybytes > FLC_KEYMAX)
		errx(1, "key size %d out of range", keybytes);
	if (strlen(cipher) >= sizeof(h.cipher) || strchr(cipher, ' '))
		errx(1, "bad cipher name");
	if (secsize < 512 || secsize > 4096 || (secsize & (secsize - 1)))
		errx(1, "sector size must be 512, 1024, 2048 or 4096");
	if (strlen(label) >= sizeof(h.label))
		errx(1, "label too long");
	if (ms < 100)
		ms = 100;

	d = calloc(argc, sizeof(*d));
	for (i = 0; i < argc; ++i) {
		refuse_busy(argv[i]);
		dev_open(&d[i], argv[i], 1, 0);
		if ((d[i].valid[0] || d[i].valid[1]) && !force)
			errx(1, "%s already has an flcrypt header (-f to "
			    "overwrite; the data on it is lost)", argv[i]);
	}

	pass = get_pass(passfile, "New passphrase: ", 1);
	if (keyfile != NULL)
		kf = get_keyfile(keyfile);
	if (recovery)
		rk = recovery_new(rdisp, sizeof(rdisp));
	iter = calibrate(ms);
	if (verbose)
		fprintf(stderr, "PBKDF2-SHA512: %u iterations for %d ms\n",
		    iter, ms);

	new_uuid(array_uuid);
	zero = calloc(1, FLC_RESERVE);
	for (i = 0; i < argc; ++i) {
		memset(&h, 0, sizeof(h));
		memcpy(h.magic, FLC_MAGIC, 8);
		h.version = FLC_VERSION;
		h.hdr_size = FLC_HDR_SIZE;
		memcpy(h.array_uuid, array_uuid, 16);
		new_uuid(h.member_uuid);
		h.member_index = i;
		h.member_count = argc;
		strncpy(h.label, label, sizeof(h.label) - 1);
		strncpy(h.cipher, cipher, sizeof(h.cipher) - 1);
		h.key_bytes = keybytes;
		h.sector_size = secsize;
		h.data_offset = FLC_RESERVE;
		end = (backup_off(d[i].media) + FLC_HDR_SIZE - FLC_RESERVE) &
		    ~(off_t)(secsize - 1);
		h.data_size = end - FLC_RESERVE;
		h.created = time(NULL);
		if (RAND_bytes(key, keybytes) != 1)
			errx(1, "RAND_bytes failed");
		key_check(&h, key, h.key_check);
		slot_set(&h, 0, pass, iter, "passphrase", key);
		if (rk != NULL)
			slot_set(&h, 1, rk, iter, "recovery", key);
		if (kf != NULL)
			slot_set(&h, rk != NULL ? 2 : 1, kf, iter, "keyfile",
			    key);
		explicit_bzero(key, sizeof(key));

		/* clear the head and tail areas (old headers live there) */
		xpwrite(d[i].fd, zero, FLC_RESERVE, 0, argv[i]);
		xpwrite(d[i].fd, zero, FLC_RESERVE,
		    backup_off(d[i].media) + FLC_HDR_SIZE - FLC_RESERVE,
		    argv[i]);
		h.seq = 0;
		dev_write(&d[i], &h);
		uuid_str(h.member_uuid, u);
		printf("%s: member %d of %d, %s, %u-byte sectors, %ju MB data, "
		    "uuid %s\n", argv[i], i, argc, cipher, secsize,
		    (uintmax_t)(h.data_size >> 20), u);
	}
	uuid_str(array_uuid, u);
	printf("array %s%s%s\n", u, *label ? " label " : "", label);
	if (rk != NULL) {
		printf("\nRecovery key (opens every member; write it down "
		    "and keep it off this box):\n\n    %s\n\n", rdisp);
		explicit_bzero(rdisp, sizeof(rdisp));
	}
	explicit_bzero(&h, sizeof(h));
	secret_free(pass);
	secret_free(kf);
	secret_free(rk);
	return 0;
}

static void
print_hdr(const struct dev *d)
{
	const struct flc_hdr *h = &d->hdr;
	char u[40], t[64];
	time_t c = h->created;
	int i;

	printf("%s:\n", d->path);
	printf("  headers      primary %s (seq %ju), backup %s (seq %ju)\n",
	    d->valid[0] ? "ok" : "BAD", (uintmax_t)d->seq[0],
	    d->valid[1] ? "ok" : "BAD", (uintmax_t)d->seq[1]);
	uuid_str(h->array_uuid, u);
	printf("  array        %s%s%.32s\n", u, h->label[0] ? "  label " : "",
	    h->label);
	uuid_str(h->member_uuid, u);
	printf("  member       %u of %u  %s\n", h->member_index,
	    h->member_count, u);
	strftime(t, sizeof(t), "%Y-%m-%d %H:%M:%S", localtime(&c));
	printf("  created      %s\n", t);
	printf("  cipher       %s, %u-bit key, %u-byte sectors%s\n", h->cipher,
	    h->key_bytes * 8, h->sector_size,
	    (h->flags & FLAG_IV_LARGE) ? ", iv_large_sectors" : "");
	printf("  data         offset %ju, %ju bytes (%ju MB) of %jd\n",
	    (uintmax_t)h->data_offset, (uintmax_t)h->data_size,
	    (uintmax_t)(h->data_size >> 20), (intmax_t)d->media);
	for (i = 0; i < FLC_NSLOTS; ++i) {
		if (h->slots[i].type == SLOT_EMPTY)
			continue;
		printf("  slot %d       %-10s  PBKDF2-SHA512 %u  %.16s\n", i,
		    slot_type(h->slots[i].type), h->slots[i].iter,
		    h->slots[i].name);
	}
}

static int
cmd_dump(int argc, char **argv)
{
	struct dev d;
	int i, rc = 0;

	if (argc < 2)
		usage();
	for (i = 1; i < argc; ++i) {
		dev_open(&d, argv[i], 0, 0);
		if (!d.valid[0] && !d.valid[1]) {
			printf("%s: no flcrypt header\n", argv[i]);
			rc = 1;
		} else {
			print_hdr(&d);
		}
		close(d.fd);
	}
	return rc;
}

/*
 * Authenticate on every device with one secret and run fn on each with
 * the master key.  All devices are checked before any is changed.
 */
typedef void (*keyfn_t)(struct dev *, unsigned char *key, int slot, void *);

static int
with_keys(int argc, char **argv, keyfn_t check, keyfn_t fn, void *arg)
{
	struct secret *s = get_auth();
	struct dev *d = calloc(argc, sizeof(*d));
	unsigned char *keys = secure_alloc(FLC_KEYMAX * argc);
	int *slot = calloc(argc, sizeof(int));
	int i;

	for (i = 0; i < argc; ++i) {
		dev_open(&d[i], argv[i], 1, 1);
		slot[i] = unlock_hdr(&d[i].hdr, s, keys + i * FLC_KEYMAX);
		if (slot[i] < 0)
			errx(2, "%s: no key slot opens with that %s", argv[i],
			    s->type == SLOT_KEYFILE ? "keyfile" : "passphrase");
	}
	secret_free(s);
	if (check != NULL)
		for (i = 0; i < argc; ++i)
			check(&d[i], keys + i * FLC_KEYMAX, slot[i], arg);
	for (i = 0; i < argc; ++i) {
		fn(&d[i], keys + i * FLC_KEYMAX, slot[i], arg);
		close(d[i].fd);
	}
	secure_free(keys, FLC_KEYMAX * argc);
	return 0;
}

struct addkey_arg {
	struct secret	*s;
	uint32_t	iter;
	int		slot;		/* -1: first free */
	const char	*name;
	int		replace;	/* passwd: the slot that opened */
};

static void
addkey_one(struct dev *d, unsigned char *key, int opened, void *v)
{
	struct addkey_arg *a = v;
	struct flc_hdr h = d->hdr;
	int idx;

	if (a->replace)
		idx = opened;
	else if (a->slot >= 0)
		idx = a->slot;
	else if ((idx = slot_free(&h)) < 0)
		errx(1, "%s: all %d slots are in use", d->path, FLC_NSLOTS);
	if (!a->replace && h.slots[idx].type != SLOT_EMPTY)
		errx(1, "%s: slot %d is in use (delkey it first)", d->path,
		    idx);
	slot_set(&h, idx, a->s, a->iter,
	    a->name ? a->name : a->replace ? h.slots[idx].name :
	    slot_type(a->s->type), key);
	dev_write(d, &h);
	printf("%s: slot %d %s\n", d->path, idx,
	    a->replace ? "changed" : "added");
	explicit_bzero(&h, sizeof(h));
}

static int
cmd_addkey(int argc, char **argv)
{
	struct addkey_arg a;
	const char *newkf = NULL;
	char rdisp[48];
	const char *newfile = NULL;
	int ch, newpass = 0, recovery = 0, ms = DEF_MS;

	memset(&a, 0, sizeof(a));
	a.slot = -1;
	while ((ch = getopt(argc, argv, "k:K:l:NP:Q:rs:t:")) != -1) {
		switch (ch) {
		case 'Q': newfile = optarg; newpass = 1; break;
		case 'k': keyfile = optarg; break;
		case 'K': newkf = optarg; break;
		case 'l': a.name = optarg; break;
		case 'N': newpass = 1; break;
		case 'P': passfile = optarg; break;
		case 'r': recovery = 1; break;
		case 's': a.slot = atoi(optarg); break;
		case 't': ms = atoi(optarg); break;
		default: usage();
		}
	}
	argc -= optind;
	argv += optind;
	if (argc < 1 || !!newpass + recovery + (newkf != NULL) != 1)
		usage();
	if (a.slot >= FLC_NSLOTS)
		errx(1, "slot %d out of range", a.slot);
	if (passfile != NULL && newfile != NULL &&
	    strcmp(passfile, "-") == 0 && strcmp(newfile, "-") == 0)
		errx(1, "-P and -Q cannot both be stdin");
	/* the new secret first, so a typo doesn't cost a KDF round */
	if (newpass)
		a.s = get_pass(newfile, "New passphrase: ", 1);
	else if (newkf != NULL)
		a.s = get_keyfile(newkf);
	else
		a.s = recovery_new(rdisp, sizeof(rdisp));
	a.iter = calibrate(ms < 100 ? 100 : ms);
	with_keys(argc, argv, NULL, addkey_one, &a);
	if (recovery) {
		printf("\nRecovery key:\n\n    %s\n\n", rdisp);
		explicit_bzero(rdisp, sizeof(rdisp));
	}
	secret_free(a.s);
	return 0;
}

static int
cmd_passwd(int argc, char **argv)
{
	struct addkey_arg a;
	const char *newfile = NULL;
	int ch, ms = DEF_MS;

	memset(&a, 0, sizeof(a));
	while ((ch = getopt(argc, argv, "k:P:Q:t:")) != -1) {
		switch (ch) {
		case 'k': keyfile = optarg; break;
		case 'P': passfile = optarg; break;
		case 'Q': newfile = optarg; break;
		case 't': ms = atoi(optarg); break;
		default: usage();
		}
	}
	argc -= optind;
	argv += optind;
	if (argc < 1 || keyfile != NULL)
		usage();
	if (passfile != NULL && newfile != NULL &&
	    strcmp(passfile, "-") == 0 && strcmp(newfile, "-") == 0)
		errx(1, "-P and -Q cannot both be stdin");
	a.s = get_pass(newfile, "New passphrase: ", 1);
	a.replace = 1;
	a.iter = calibrate(ms < 100 ? 100 : ms);
	with_keys(argc, argv, NULL, addkey_one, &a);
	secret_free(a.s);
	return 0;
}

struct delkey_arg {
	int	slot;
	int	force;
};

static void
delkey_check(struct dev *d, unsigned char *key, int opened, void *v)
{
	struct delkey_arg *a = v;

	(void)key;
	(void)opened;
	if (d->hdr.slots[a->slot].type == SLOT_EMPTY)
		errx(1, "%s: slot %d is empty", d->path, a->slot);
	if (slot_count(&d->hdr) == 1)
		errx(1, "%s: slot %d is the last key; deleting it would lose "
		    "the data", d->path, a->slot);
	if (opened == a->slot && !a->force)
		errx(1, "%s: slot %d is the key you gave; give another (or "
		    "-f)", d->path, a->slot);
}

static void
delkey_one(struct dev *d, unsigned char *key, int opened, void *v)
{
	struct delkey_arg *a = v;
	struct flc_hdr h = d->hdr;

	delkey_check(d, key, opened, v);
	memset(&h.slots[a->slot], 0, sizeof(h.slots[a->slot]));
	dev_write(d, &h);
	printf("%s: slot %d deleted\n", d->path, a->slot);
}

static int
cmd_delkey(int argc, char **argv)
{
	struct delkey_arg a = { -1, 0 };
	int ch;

	while ((ch = getopt(argc, argv, "fk:P:s:")) != -1) {
		switch (ch) {
		case 'f': a.force = 1; break;
		case 'k': keyfile = optarg; break;
		case 'P': passfile = optarg; break;
		case 's': a.slot = atoi(optarg); break;
		default: usage();
		}
	}
	argc -= optind;
	argv += optind;
	if (argc < 1 || a.slot < 0 || a.slot >= FLC_NSLOTS)
		usage();
	/* every device is checked before any is changed */
	with_keys(argc, argv, delkey_check, delkey_one, &a);
	return 0;
}

/*
 * join: give a replacement disk a header for an existing array, from a
 * live member's header.  Same array UUID, cipher and sector size, the
 * index of the member it replaces, a new member UUID and master key.
 * Only secrets the caller supplies can be put in its slots, and each is
 * checked against the live member first: the passphrase always, a
 * keyfile (-k) and the existing recovery key (-R) if given.
 */
static int
cmd_join(int argc, char **argv)
{
	const char *live = NULL, *rfile = NULL;
	struct secret *pass, *kf = NULL, *rk = NULL, *rc;
	struct dev l, n;
	struct flc_hdr h;
	unsigned char key[FLC_KEYMAX];
	int ch, idx = -1, force = 0, ms = DEF_MS, slot = 0;
	uint32_t iter;
	off_t end;
	void *zero;
	char u[40];

	while ((ch = getopt(argc, argv, "fi:k:m:P:R:t:")) != -1) {
		switch (ch) {
		case 'f': force = 1; break;
		case 'i': idx = atoi(optarg); break;
		case 'k': keyfile = optarg; break;
		case 'm': live = optarg; break;
		case 'P': passfile = optarg; break;
		case 'R': rfile = optarg; break;
		case 't': ms = atoi(optarg); break;
		default: usage();
		}
	}
	argc -= optind;
	argv += optind;
	if (argc != 1 || live == NULL || idx < 0)
		usage();
	dev_open(&l, live, 0, 1);
	if ((uint32_t)idx >= l.hdr.member_count)
		errx(1, "index %d: the array has members 0-%u", idx,
		    l.hdr.member_count - 1);
	if ((uint32_t)idx == l.hdr.member_index)
		errx(1, "%s is member %d itself", live, idx);
	refuse_busy(argv[0]);
	dev_open(&n, argv[0], 1, 0);
	if ((n.valid[0] || n.valid[1]) && !force)
		errx(1, "%s already has an flcrypt header (-f to overwrite)",
		    argv[0]);

	pass = get_pass(passfile, "Array passphrase: ", 0);
	if (unlock_hdr(&l.hdr, pass, key) < 0)
		errx(2, "%s: the passphrase does not open it", live);
	if (keyfile != NULL) {
		kf = get_keyfile(keyfile);
		if (unlock_hdr(&l.hdr, kf, key) < 0)
			errx(2, "%s: the keyfile does not open it", live);
	}
	if (rfile != NULL) {
		rc = get_pass(rfile, "Recovery key: ", 0);
		rk = secret_new();
		if (!canon_recovery(rc, rk))
			errx(1, "that is not a recovery key");
		rk->type = SLOT_RECOVERY;
		secret_free(rc);
		if (unlock_hdr(&l.hdr, rk, key) < 0)
			errx(2, "%s: the recovery key does not open it", live);
	}
	explicit_bzero(key, sizeof(key));
	iter = calibrate(ms < 100 ? 100 : ms);

	memset(&h, 0, sizeof(h));
	memcpy(&h, &l.hdr, FIXED_END);		/* magic .. created */
	h.seq = 0;
	new_uuid(h.member_uuid);
	h.member_index = idx;
	h.data_offset = FLC_RESERVE;
	end = (backup_off(n.media) + FLC_HDR_SIZE - FLC_RESERVE) &
	    ~(off_t)(h.sector_size - 1);
	h.data_size = end - FLC_RESERVE;
	if (h.data_size < l.hdr.data_size)
		errx(1, "%s: data area %ju MB is smaller than the members' "
		    "%ju MB", argv[0], (uintmax_t)(h.data_size >> 20),
		    (uintmax_t)(l.hdr.data_size >> 20));
	h.created = time(NULL);
	if (RAND_bytes(key, h.key_bytes) != 1)
		errx(1, "RAND_bytes failed");
	key_check(&h, key, h.key_check);
	slot_set(&h, slot++, pass, iter, "passphrase", key);
	if (rk != NULL)
		slot_set(&h, slot++, rk, iter, "recovery", key);
	if (kf != NULL)
		slot_set(&h, slot++, kf, iter, "keyfile", key);
	explicit_bzero(key, sizeof(key));

	zero = calloc(1, FLC_RESERVE);
	xpwrite(n.fd, zero, FLC_RESERVE, 0, argv[0]);
	xpwrite(n.fd, zero, FLC_RESERVE,
	    backup_off(n.media) + FLC_HDR_SIZE - FLC_RESERVE, argv[0]);
	dev_write(&n, &h);
	uuid_str(h.member_uuid, u);
	printf("%s: member %d of %u, %s, uuid %s (%d slot%s)\n", argv[0], idx,
	    h.member_count, h.cipher, u, slot, slot > 1 ? "s" : "");
	explicit_bzero(&h, sizeof(h));
	secret_free(pass);
	secret_free(kf);
	secret_free(rk);
	return 0;
}

static int
cmd_backup(int argc, char **argv)
{
	struct dev d;
	static struct flc_hdr h __attribute__((aligned(4096)));
	int fd;

	if (argc != 3)
		usage();
	dev_open(&d, argv[1], 0, 1);
	h = d.hdr;
	if ((fd = open(argv[2], O_WRONLY | O_CREAT | O_EXCL, 0600)) < 0)
		err(1, "%s", argv[2]);
	xpwrite(fd, &h, FLC_HDR_SIZE, 0, argv[2]);
	if (fsync(fd) < 0 || close(fd) < 0)
		err(1, "%s", argv[2]);
	printf("%s: header (seq %ju) saved to %s\n", argv[1],
	    (uintmax_t)h.seq, argv[2]);
	return 0;
}

static int
cmd_restore(int argc, char **argv)
{
	static struct flc_hdr h __attribute__((aligned(4096)));
	struct dev d;
	int ch, fd, force = 0;

	while ((ch = getopt(argc, argv, "f")) != -1) {
		if (ch == 'f')
			force = 1;
		else
			usage();
	}
	argc -= optind;
	argv += optind;
	if (argc != 2)
		usage();
	if ((fd = open(argv[1], O_RDONLY)) < 0)
		err(1, "%s", argv[1]);
	xpread(fd, &h, FLC_HDR_SIZE, 0, argv[1]);
	close(fd);
	if (!hdr_ok(&h))
		errx(1, "%s: not a valid flcrypt header", argv[1]);
	refuse_busy(argv[0]);
	dev_open(&d, argv[0], 1, 0);
	if ((d.valid[0] || d.valid[1]) && !force &&
	    memcmp(d.hdr.member_uuid, h.member_uuid, 16) != 0)
		errx(1, "%s: its header belongs to another member (-f to "
		    "overwrite)", argv[0]);
	if ((off_t)(h.data_offset + h.data_size) > backup_off(d.media))
		errx(1, "%s: the saved header's data area does not fit",
		    argv[0]);
	if ((d.valid[0] || d.valid[1]) && d.hdr.seq > h.seq)
		h.seq = d.hdr.seq;	/* stay newest */
	dev_write(&d, &h);
	printf("%s: header restored from %s (seq %ju)\n", argv[0], argv[1],
	    (uintmax_t)h.seq);
	return 0;
}

static int
cmd_repair(int argc, char **argv)
{
	struct flc_hdr h;
	struct dev d;
	int i;

	if (argc < 2)
		usage();
	for (i = 1; i < argc; ++i) {
		dev_open(&d, argv[i], 1, 1);
		if (d.valid[0] && d.valid[1] && d.seq[0] == d.seq[1]) {
			printf("%s: both headers ok\n", argv[i]);
		} else {
			h = d.hdr;
			dev_write(&d, &h);
			printf("%s: both headers rewritten (seq %ju)\n",
			    argv[i], (uintmax_t)h.seq);
		}
		close(d.fd);
	}
	return 0;
}

/* The devices given to open must be distinct members of one array. */
static void
check_members(struct dev *d, int n)
{
	int i, j;

	for (i = 0; i < n; ++i) {
		for (j = 0; j < i; ++j) {
			if (memcmp(d[i].hdr.array_uuid, d[j].hdr.array_uuid,
			    16) != 0)
				errx(1, "%s and %s belong to different arrays",
				    d[j].path, d[i].path);
			if (d[i].hdr.member_index == d[j].hdr.member_index)
				errx(1, "%s and %s are both member %u",
				    d[j].path, d[i].path,
				    d[i].hdr.member_index);
		}
	}
}

#ifndef FLC_NO_DM

static int
dm_create(const struct dev *d, const char *name, const unsigned char *key)
{
	const struct flc_hdr *h = &d->hdr;
	struct dm_task *dmt;
	struct dm_info dmi;
	char *params, uu[64], opts[48];
	uint32_t cookie = 0;
	int ok = 0;

	params = secure_alloc(1024);
	memcpy(uu, "FLCRYPT-", 8);
	hexstr(h->member_uuid, 16, uu + 8);
	/* optional arguments, as Linux dm-crypt: <#opt> sector_size:N ... */
	{
		char ss[24] = "", il[20] = "";
		int nopt = 0;

		if (h->sector_size != 512) {
			snprintf(ss, sizeof(ss), " sector_size:%u",
			    h->sector_size);
			++nopt;
		}
		if (h->flags & FLAG_IV_LARGE) {
			strcpy(il, " iv_large_sectors");
			++nopt;
		}
		if (nopt > 0)
			snprintf(opts, sizeof(opts), " %d%s%s", nopt, ss, il);
		else
			opts[0] = 0;
	}
	/* <cipher> <key> <iv_offset> <dev> <offset> [<#opt> <opts>] */
	snprintf(params, 1024, "%s ", h->cipher);
	hexstr(key, h->key_bytes, params + strlen(params));
	snprintf(params + strlen(params), 1024 - strlen(params),
	    " 0 %s %ju%s", d->path, (uintmax_t)(h->data_offset / 512), opts);

	if ((dmt = dm_task_create(DM_DEVICE_CREATE)) == NULL)
		goto out;
	if (!dm_task_set_name(dmt, name) || !dm_task_set_uuid(dmt, uu) ||
	    !dm_task_add_target(dmt, 0, h->data_size / 512, "crypt", params) ||
	    !dm_task_set_cookie(dmt, &cookie, 0))
		goto out;
	if (!dm_task_run(dmt)) {
		dm_udev_wait(cookie);
		goto out;
	}
	ok = dm_task_get_info(dmt, &dmi) && dmi.exists;
	dm_udev_wait(cookie);
out:
	if (dmt != NULL)
		dm_task_destroy(dmt);
	secure_free(params, 1024);
	return ok;
}

static int
dm_remove(const char *name)
{
	struct dm_task *dmt;
	int ok;

	if ((dmt = dm_task_create(DM_DEVICE_REMOVE)) == NULL)
		return 0;
	ok = dm_task_set_name(dmt, name) && dm_task_run(dmt);
	dm_task_destroy(dmt);
	return ok;
}

static int
dm_exists(const char *name, char *uuid, size_t len)
{
	struct dm_task *dmt;
	struct dm_info dmi;
	const char *u;
	int ok = 0;

	if ((dmt = dm_task_create(DM_DEVICE_INFO)) == NULL)
		return 0;
	if (dm_task_set_name(dmt, name) && dm_task_run(dmt) &&
	    dm_task_get_info(dmt, &dmi) && dmi.exists) {
		ok = 1;
		if (uuid != NULL) {
			u = dm_task_get_uuid(dmt);
			snprintf(uuid, len, "%s", u ? u : "");
		}
	}
	dm_task_destroy(dmt);
	return ok;
}

static void
load_modules(void)
{
#ifdef __DragonFly__
	if (modfind("dm_target_crypt") < 0 &&
	    kldload("dm_target_crypt") < 0 && errno != EEXIST)
		warn("kldload dm_target_crypt");
#endif
}

static int
cmd_open(int argc, char **argv)
{
	const char *prefix = "h2c";
	struct secret *s;
	struct dev *d;
	unsigned char *key;
	char name[64], uu[64];
	pid_t *pid;
	int ch, i, st, dry = 0, nok = 0, nbad = 0, slot;

	while ((ch = getopt(argc, argv, "k:nP:p:v")) != -1) {
		switch (ch) {
		case 'k': keyfile = optarg; break;
		case 'n': dry = 1; break;
		case 'P': passfile = optarg; break;
		case 'p': prefix = optarg; break;
		case 'v': verbose = 1; break;
		default: usage();
		}
	}
	argc -= optind;
	argv += optind;
	if (argc < 1 || strlen(prefix) > 32 || strchr(prefix, '/'))
		usage();

	d = calloc(argc, sizeof(*d));
	pid = calloc(argc, sizeof(*pid));
	for (i = 0; i < argc; ++i)
		dev_open(&d[i], argv[i], 0, 1);
	check_members(d, argc);
	for (i = 0; i < argc; ++i) {
		snprintf(name, sizeof(name), "%s%u", prefix,
		    d[i].hdr.member_index);
		if (!dry && dm_exists(name, uu, sizeof(uu)))
			errx(1, "/dev/mapper/%s exists already%s", name,
			    strncmp(uu, "FLCRYPT-", 8) == 0 ? " (open)" : "");
	}
	if (!dry)
		load_modules();
	s = get_auth();

	/* one child per member: the KDF runs in parallel */
	for (i = 0; i < argc; ++i) {
		if ((pid[i] = fork()) < 0)
			err(1, "fork");
		if (pid[i] > 0)
			continue;
		key = secure_alloc(FLC_KEYMAX);
		slot = unlock_hdr(&d[i].hdr, s, key);
		secret_free(s);
		if (slot < 0)
			_exit(2);
		if (!dry) {
			snprintf(name, sizeof(name), "%s%u", prefix,
			    d[i].hdr.member_index);
			if (!dm_create(&d[i], name, key))
				_exit(1);
		}
		secure_free(key, FLC_KEYMAX);
		_exit(0);
	}
	secret_free(s);
	for (i = 0; i < argc; ++i) {
		while (waitpid(pid[i], &st, 0) < 0 && errno == EINTR)
			;
		snprintf(name, sizeof(name), "%s%u", prefix,
		    d[i].hdr.member_index);
		st = WIFEXITED(st) ? WEXITSTATUS(st) : 1;
		if (st == 0) {
			++nok;
			if (dry)
				printf("%s: key ok\n", argv[i]);
			else
				printf("%s: /dev/mapper/%s\n", argv[i], name);
		} else {
			++nbad;
			printf("%s: %s\n", argv[i], st == 2 ?
			    "wrong passphrase or key" : "dm create failed");
		}
	}
	if (!dry && nok > 0)
		dm_task_update_nodes();
	if (nbad == 0)
		return 0;
	return nok == 0 ? 2 : 3;
}

static int
cmd_close(int argc, char **argv)
{
	struct dm_task *dmt;
	struct dm_names *n;
	unsigned next;
	char uu[64];
	int i, all = 0, rc = 0;

	if (argc >= 2 && strcmp(argv[1], "-a") == 0)
		all = 1;
	else if (argc < 2)
		usage();
	if (!all) {
		for (i = 1; i < argc; ++i) {
			if (!dm_exists(argv[i], uu, sizeof(uu))) {
				warnx("%s: no such mapping", argv[i]);
				rc = 1;
			} else if (strncmp(uu, "FLCRYPT-", 8) != 0) {
				warnx("%s: not an flcrypt mapping", argv[i]);
				rc = 1;
			} else if (!dm_remove(argv[i])) {
				warnx("%s: remove failed (in use?)", argv[i]);
				rc = 1;
			}
		}
		dm_task_update_nodes();
		return rc;
	}
	if ((dmt = dm_task_create(DM_DEVICE_LIST)) == NULL || !dm_task_run(dmt))
		errx(1, "cannot list device-mapper devices");
	n = dm_task_get_names(dmt);
	if (n != NULL && n->dev != 0) {
		do {
			next = n->next;
			if (dm_exists(n->name, uu, sizeof(uu)) &&
			    strncmp(uu, "FLCRYPT-", 8) == 0) {
				if (dm_remove(n->name)) {
					printf("%s closed\n", n->name);
				} else {
					warnx("%s: remove failed (in use?)",
					    n->name);
					rc = 1;
				}
			}
			n = (struct dm_names *)((char *)n + next);
		} while (next != 0);
	}
	dm_task_destroy(dmt);
	dm_task_update_nodes();
	return rc;
}

#else

static int
cmd_open(int argc, char **argv)
{
	struct secret *s;
	struct dev *d;
	unsigned char key[FLC_KEYMAX];
	int ch, i, bad = 0;

	/* FLC_NO_DM: key test only (-n is implied) */
	while ((ch = getopt(argc, argv, "k:nP:p:v")) != -1) {
		switch (ch) {
		case 'k': keyfile = optarg; break;
		case 'P': passfile = optarg; break;
		case 'n': case 'p': case 'v': break;
		default: usage();
		}
	}
	argc -= optind;
	argv += optind;
	if (argc < 1)
		usage();
	d = calloc(argc, sizeof(*d));
	for (i = 0; i < argc; ++i)
		dev_open(&d[i], argv[i], 0, 1);
	check_members(d, argc);
	s = get_auth();
	for (i = 0; i < argc; ++i) {
		if (unlock_hdr(&d[i].hdr, s, key) < 0) {
			printf("%s: wrong passphrase or key\n", argv[i]);
			++bad;
		} else {
			printf("%s: key ok\n", argv[i]);
		}
		close(d[i].fd);
	}
	explicit_bzero(key, sizeof(key));
	secret_free(s);
	return bad == 0 ? 0 : bad == argc ? 2 : 3;
}

static int
cmd_close(int argc, char **argv)
{
	(void)argc;
	(void)argv;
	errx(1, "built without device-mapper support");
}

#endif

int
main(int argc, char **argv)
{
	const char *cmd;

	if (argc < 2)
		usage();
	signal(SIGPIPE, SIG_IGN);
	umask(077);
	cmd = argv[1];
	--argc;
	++argv;
	optind = 1;
#ifdef __DragonFly__
	optreset = 1;
#endif
	if (strcmp(cmd, "format") == 0)
		return cmd_format(argc, argv);
	if (strcmp(cmd, "open") == 0)
		return cmd_open(argc, argv);
	if (strcmp(cmd, "close") == 0)
		return cmd_close(argc, argv);
	if (strcmp(cmd, "dump") == 0)
		return cmd_dump(argc, argv);
	if (strcmp(cmd, "addkey") == 0)
		return cmd_addkey(argc, argv);
	if (strcmp(cmd, "delkey") == 0)
		return cmd_delkey(argc, argv);
	if (strcmp(cmd, "passwd") == 0)
		return cmd_passwd(argc, argv);
	if (strcmp(cmd, "join") == 0)
		return cmd_join(argc, argv);
	if (strcmp(cmd, "backup") == 0)
		return cmd_backup(argc, argv);
	if (strcmp(cmd, "restore") == 0)
		return cmd_restore(argc, argv);
	if (strcmp(cmd, "repair") == 0)
		return cmd_repair(argc, argv);
	usage();
}
