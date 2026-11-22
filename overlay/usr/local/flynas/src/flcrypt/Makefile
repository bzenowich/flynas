# DragonFly: make && make install   (bin/deploy builds it on h2dev;
# the Pi binary is cross-built by build-arm.sh)
PROG=	flcrypt
NOMAN=
BINDIR=	/usr/local/sbin
CFLAGS+= -I/usr/include/priv
LDADD=	-L/usr/lib/priv -lprivate_crypto -ldevmapper -lprop -lutil
WARNS?=	3

.include <bsd.prog.mk>
