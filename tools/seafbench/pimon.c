/*
 * pimon: one CSV line every INTERVAL seconds of host load, for the Seafile
 * stress test (tools/seafbench).  DragonFly, static, runs on the Pi.
 *   pimon INTERVAL IFACE DISK...   e.g. pimon 5 genet0 da0 da1 da2 da3
 * Columns: unix time, CPU % (user nice sys intr idle, all cores), memory MB
 * (free active inactive wired cache), IFACE rx/tx MB/s, SoC degC, then per
 * disk read MB/s, write MB/s, reads/s, writes/s (devstat).
 */
#include <sys/types.h>
#include <sys/sysctl.h>
#include <sys/socket.h>
#include <sys/sensors.h>
#include <sys/time.h>
#include <net/if.h>
#include <ifaddrs.h>
#include <devstat.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define	MAXDISK	8

static long cp[5], ocp[5];
static uint64_t rx, tx, orx, otx;
static uint64_t dr[MAXDISK][4], odr[MAXDISK][4];
static int ndisk;
static char *dname[MAXDISK];
static struct statinfo si;

static long
vmstat(const char *n)
{
	u_int v = 0;
	size_t l = sizeof(v);

	sysctlbyname(n, &v, &l, NULL, 0);
	return (long)v;
}

static double
soc_temp(void)
{
	int mib[5] = { CTL_HW, HW_SENSORS, 0, SENSOR_TEMP, 0 };
	struct sensordev sd;
	struct sensor s;
	size_t l;
	int dev;

	for (dev = 0; dev < 16; dev++) {
		mib[2] = dev;
		l = sizeof(sd);
		if (sysctl(mib, 3, &sd, &l, NULL, 0) != 0)
			continue;
		if (strncmp(sd.xname, "bcmtemp", 7) != 0)
			continue;
		l = sizeof(s);
		if (sysctl(mib, 5, &s, &l, NULL, 0) == 0)
			return (s.value - 273150000) / 1e6;
	}
	return 0;
}

static void
sample(const char *ifn)
{
	struct ifaddrs *ifa, *i;
	struct devstat *d;
	size_t l = sizeof(cp);
	int k, n;

	sysctlbyname("kern.cp_time", cp, &l, NULL, 0);
	if (getifaddrs(&ifa) == 0) {
		for (i = ifa; i; i = i->ifa_next) {
			if (i->ifa_addr && i->ifa_addr->sa_family == AF_LINK &&
			    strcmp(i->ifa_name, ifn) == 0 && i->ifa_data) {
				rx = ((struct if_data *)i->ifa_data)->ifi_ibytes;
				tx = ((struct if_data *)i->ifa_data)->ifi_obytes;
			}
		}
		freeifaddrs(ifa);
	}
	if (getdevs(&si) == -1)
		return;
	for (n = 0; n < si.dinfo->numdevs; n++) {
		char nm[64];

		d = &si.dinfo->devices[n];
		snprintf(nm, sizeof(nm), "%s%d", d->device_name, d->unit_number);
		for (k = 0; k < ndisk; k++) {
			if (strcmp(nm, dname[k]) == 0) {
				dr[k][0] = d->bytes_read;
				dr[k][1] = d->bytes_written;
				dr[k][2] = d->num_reads;
				dr[k][3] = d->num_writes;
			}
		}
	}
}

int
main(int ac, char **av)
{
	struct timeval tv, otv;
	double dt, tot;
	long pg;
	int iv, k, j;

	if (ac < 3) {
		fprintf(stderr, "usage: pimon INTERVAL IFACE [DISK...]\n");
		return 2;
	}
	iv = atoi(av[1]);
	for (k = 3; k < ac && ndisk < MAXDISK; k++)
		dname[ndisk++] = av[k];
	si.dinfo = calloc(1, sizeof(struct devinfo));
	pg = vmstat("vm.stats.vm.v_page_size") / 1024;	/* KB */

	printf("time,cpu_user,cpu_nice,cpu_sys,cpu_intr,cpu_idle,"
	    "mem_free_mb,mem_active_mb,mem_inactive_mb,mem_wired_mb,mem_cache_mb,"
	    "%s_rx_mbs,%s_tx_mbs,soc_c", av[2], av[2]);
	for (k = 0; k < ndisk; k++)
		printf(",%s_rd_mbs,%s_wr_mbs,%s_rd_ops,%s_wr_ops",
		    dname[k], dname[k], dname[k], dname[k]);
	printf("\n");
	fflush(stdout);

	sample(av[2]);
	gettimeofday(&otv, NULL);
	for (;;) {
		memcpy(ocp, cp, sizeof(cp));
		orx = rx; otx = tx;
		memcpy(odr, dr, sizeof(dr));
		sleep(iv);
		sample(av[2]);
		gettimeofday(&tv, NULL);
		dt = (tv.tv_sec - otv.tv_sec) + (tv.tv_usec - otv.tv_usec) / 1e6;
		otv = tv;
		tot = 0;
		for (j = 0; j < 5; j++)
			tot += cp[j] - ocp[j];
		if (tot <= 0)
			tot = 1;
		printf("%ld", (long)tv.tv_sec);
		for (j = 0; j < 5; j++)
			printf(",%.1f", 100.0 * (cp[j] - ocp[j]) / tot);
		printf(",%ld,%ld,%ld,%ld,%ld",
		    vmstat("vm.stats.vm.v_free_count") * pg / 1024,
		    vmstat("vm.stats.vm.v_active_count") * pg / 1024,
		    vmstat("vm.stats.vm.v_inactive_count") * pg / 1024,
		    vmstat("vm.stats.vm.v_wire_count") * pg / 1024,
		    vmstat("vm.stats.vm.v_cache_count") * pg / 1024);
		printf(",%.2f,%.2f,%.1f", (rx - orx) / dt / 1e6,
		    (tx - otx) / dt / 1e6, soc_temp());
		for (k = 0; k < ndisk; k++)
			printf(",%.2f,%.2f,%.0f,%.0f",
			    (dr[k][0] - odr[k][0]) / dt / 1e6,
			    (dr[k][1] - odr[k][1]) / dt / 1e6,
			    (dr[k][2] - odr[k][2]) / dt,
			    (dr[k][3] - odr[k][3]) / dt);
		printf("\n");
		fflush(stdout);
	}
}
