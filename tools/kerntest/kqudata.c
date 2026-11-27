/*
 * kqudata: EVFILT_USER must return the udata of the latest change.
 *
 * nginx's thread pool registers EVFILT_USER with udata NULL, then
 * fires it with NOTE_TRIGGER and the handler as udata (no EV_ADD).
 * FreeBSD, NetBSD, OpenBSD and macOS store the new udata on every
 * change; DragonFly kernels before the fix kept the old one, so the
 * event came back with NULL and nginx crashed.
 *
 * Exit 0 = pass, 1 = fail, 2 = setup error.
 */
#include <sys/types.h>
#include <sys/event.h>
#include <sys/time.h>
#include <err.h>
#include <stdint.h>
#include <stdio.h>

static int
check(int kq, const char *what, int flags, void *want)
{
	struct kevent kev, out;
	struct timespec ts = { 1, 0 };
	int n;

	EV_SET(&kev, 1, EVFILT_USER, flags, NOTE_TRIGGER, 0, want);
	if (kevent(kq, &kev, 1, NULL, 0, NULL) < 0)
		err(2, "%s: trigger", what);
	n = kevent(kq, NULL, 0, &out, 1, &ts);
	if (n < 0)
		err(2, "%s: wait", what);
	if (n == 0) {
		printf("FAIL %s: no event\n", what);
		return (1);
	}
	if (out.udata != want) {
		printf("FAIL %s: udata %p, want %p\n", what, out.udata, want);
		return (1);
	}
	printf("ok   %s: udata %p\n", what, out.udata);
	return (0);
}

int
main(void)
{
	struct kevent kev;
	int kq, bad = 0;

	if ((kq = kqueue()) < 0)
		err(2, "kqueue");
	/* nginx ngx_kqueue_notify_init(): EV_ADD|EV_CLEAR, udata NULL */
	EV_SET(&kev, 1, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, NULL);
	if (kevent(kq, &kev, 1, NULL, 0, NULL) < 0)
		err(2, "register");

	/* ngx_kqueue_notify(): flags 0, NOTE_TRIGGER, udata = handler */
	bad |= check(kq, "modify sets udata", 0, (void *)(uintptr_t)0x1234);
	bad |= check(kq, "modify changes udata", 0, (void *)(uintptr_t)0x5678);
	/* EV_ADD on an existing knote modifies it too */
	bad |= check(kq, "re-add sets udata", EV_ADD,
		     (void *)(uintptr_t)0x9abc);
	printf("%s\n", bad ? "FAIL" : "PASS");
	return (bad);
}
