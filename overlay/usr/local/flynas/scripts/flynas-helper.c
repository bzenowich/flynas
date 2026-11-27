/*
 * flynas-helper.c — setuid root helper for FlyNAS
 *
 * Installed as /usr/local/flynas/bin/flynas-helper
 * Owned root:flynas, mode 4750
 *
 * Only allows whitelisted operations for system user/group management.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <fcntl.h>
#include <ctype.h>
#include <pwd.h>
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <sys/param.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <signal.h>
#include <grp.h>
#include <dirent.h>
#include <syslog.h>
#include <errno.h>
#include <sys/sysctl.h>
#include <sys/linker.h>
#include <sys/module.h>
#include <sys/mman.h>
#include <sys/ioctl.h>
#include <sys/diskslice.h>
#include <stdint.h>

#define MAX_NAME_LEN 32
#define MAX_SHELL_LEN 64
#define MAX_GROUPS_LEN 256
#define MAX_KEYS_LEN 65536
#define MAX_VOL_DISKS 8
#define PW_CMD "/usr/sbin/pw"
#define SMARTCTL_CMD "/usr/local/sbin/smartctl"
#define NEWFS_HAMMER2_CMD "/sbin/newfs_hammer2"
#define MOUNT_HAMMER2_CMD "/sbin/mount_hammer2"
#define HAMMER2_CMD "/sbin/hammer2"
#define UMOUNT_CMD "/sbin/umount"
#define FSTAB_PATH "/etc/fstab"
#define FLCRYPT_RC "/usr/local/etc/rc.d/flcrypt"
#define FLCRYPT_CMD "/usr/local/sbin/flcrypt"
#define FLCRYPT_CONF "/etc/rc.conf.d/flcrypt"
#define DATA_ROOT "/data"
#define SERVICE_CMD "/usr/sbin/service"
#define RCCONF_PATH "/etc/rc.conf"
#define ZONEINFO_DIR "/usr/share/zoneinfo"
#define LOCALTIME_PATH "/etc/localtime"
#define ZONEDB_PATH "/var/db/zoneinfo"

static const char *allowed_shells[] = {
    "/bin/sh",
    "/bin/csh",
    "/bin/tcsh",
    "/usr/local/bin/bash",
    "/usr/local/bin/zsh",
    "/usr/sbin/nologin",
    NULL
};

/* Validate name: ^[a-z_][a-z0-9_-]*$, max 32 chars */
static int valid_name(const char *s)
{
    size_t len;

    if (!s || !*s)
        return 0;
    if (!(islower((unsigned char)s[0]) || s[0] == '_'))
        return 0;

    len = strlen(s);
    if (len > MAX_NAME_LEN)
        return 0;

    for (size_t i = 1; i < len; i++) {
        char c = s[i];
        if (!(islower((unsigned char)c) || isdigit((unsigned char)c) ||
              c == '_' || c == '-'))
            return 0;
    }
    return 1;
}

/* Validate shell against whitelist */
static int valid_shell(const char *s)
{
    if (!s)
        return 0;
    for (int i = 0; allowed_shells[i]; i++) {
        if (strcmp(s, allowed_shells[i]) == 0)
            return 1;
    }
    return 0;
}

/* Validate disk name: ^[a-z]+[0-9]+$ (e.g. vbd0, da1, ad2) */
static int valid_disk(const char *s)
{
    size_t i = 0, len;

    if (!s || !*s)
        return 0;
    len = strlen(s);
    if (len > 16)
        return 0;

    while (s[i] && islower((unsigned char)s[i]))
        i++;
    if (i == 0 || !s[i])
        return 0;
    while (s[i]) {
        if (!isdigit((unsigned char)s[i]))
            return 0;
        i++;
    }
    return 1;
}

/* A disk or one of its slices: da0, da0s1.  Volumes may live on a
 * slice (a disk that also carries other slices, like the Pi's). */
static int valid_vol_disk(const char *s)
{
    char base[17];
    const char *sl;

    if (valid_disk(s))
        return 1;
    if (!s || strlen(s) > 16 || !(sl = strrchr(s, 's')) || sl == s ||
        !isdigit((unsigned char)sl[-1]) || !sl[1])
        return 0;
    for (const char *q = sl + 1; *q; q++)
        if (!isdigit((unsigned char)*q))
            return 0;
    snprintf(base, sizeof(base), "%.*s", (int)(sl - s), s);
    return valid_disk(base);
}

/* Validate comma-separated list of names */
static int valid_name_list(const char *s)
{
    char buf[MAX_GROUPS_LEN + 1];
    char *tok, *saveptr;

    if (!s || !*s)
        return 0;
    if (strlen(s) > MAX_GROUPS_LEN)
        return 0;

    strncpy(buf, s, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\0';

    tok = strtok_r(buf, ",", &saveptr);
    while (tok) {
        if (!valid_name(tok))
            return 0;
        tok = strtok_r(NULL, ",", &saveptr);
    }
    return 1;
}

static void die(const char *msg)
{
    fprintf(stderr, "flynas-helper: %s\n", msg);
    exit(1);
}

/* Execute a command with given args (NULL-terminated) */
static int run(const char *path, char *const argv[])
{
    pid_t pid = fork();
    if (pid < 0)
        die("fork failed");
    if (pid == 0) {
        execv(path, argv);
        _exit(127);
    }
    int status;
    waitpid(pid, &status, 0);
    if (WIFEXITED(status))
        return WEXITSTATUS(status);
    return 1;
}

/* Read password from stdin, pipe to pw usermod -h 0 */
static int do_passwd(const char *username)
{
    char passwd[256];
    ssize_t n;
    int pipefd[2];
    pid_t pid;
    int status;

    n = read(STDIN_FILENO, passwd, sizeof(passwd) - 1);
    if (n <= 0)
        die("failed to read password from stdin");
    /* Strip trailing newline */
    if (n > 0 && passwd[n - 1] == '\n')
        n--;
    passwd[n] = '\0';

    if (pipe(pipefd) < 0)
        die("pipe failed");

    pid = fork();
    if (pid < 0)
        die("fork failed");

    if (pid == 0) {
        close(pipefd[1]);
        dup2(pipefd[0], STDIN_FILENO);
        close(pipefd[0]);
        char *args[] = { "pw", "usermod", (char *)username, "-h", "0", NULL };
        execv(PW_CMD, args);
        _exit(127);
    }

    close(pipefd[0]);
    write(pipefd[1], passwd, strlen(passwd));
    write(pipefd[1], "\n", 1);
    close(pipefd[1]);

    /* Clear password from memory */
    memset(passwd, 0, sizeof(passwd));

    waitpid(pid, &status, 0);
    if (WIFEXITED(status))
        return WEXITSTATUS(status);
    return 1;
}

/* Write SSH keys from stdin to ~username/.ssh/authorized_keys */
static int do_sshkeys_write(const char *username)
{
    struct passwd *pw;
    char path[512];
    char sshdir[512];
    char keys[MAX_KEYS_LEN];
    ssize_t n;
    FILE *f;

    pw = getpwnam(username);
    if (!pw)
        die("user not found");

    snprintf(sshdir, sizeof(sshdir), "%s/.ssh", pw->pw_dir);
    snprintf(path, sizeof(path), "%s/.ssh/authorized_keys", pw->pw_dir);

    /* Create .ssh directory if needed */
    if (access(sshdir, F_OK) != 0) {
        if (mkdir(sshdir, 0700) != 0)
            die("failed to create .ssh directory");
        if (chown(sshdir, pw->pw_uid, pw->pw_gid) != 0)
            die("failed to chown .ssh directory");
    }

    /* Read keys from stdin */
    n = read(STDIN_FILENO, keys, sizeof(keys) - 1);
    if (n < 0)
        die("failed to read keys from stdin");
    keys[n] = '\0';

    f = fopen(path, "w");
    if (!f)
        die("failed to open authorized_keys");

    fprintf(f, "%s", keys);
    fclose(f);

    /* Set ownership and permissions */
    if (chown(path, pw->pw_uid, pw->pw_gid) != 0)
        die("failed to chown authorized_keys");
    if (chmod(path, 0600) != 0)
        die("failed to chmod authorized_keys");

    return 0;
}

/* Remove authorized_keys file */
static int do_sshkeys_remove(const char *username)
{
    struct passwd *pw;
    char path[512];

    pw = getpwnam(username);
    if (!pw)
        die("user not found");

    snprintf(path, sizeof(path), "%s/.ssh/authorized_keys", pw->pw_dir);

    if (access(path, F_OK) == 0) {
        if (unlink(path) != 0)
            die("failed to remove authorized_keys");
    }
    return 0;
}

/* ---- HAMMER2 volume management ------------------------------- */

/* Stable path for a disk: its /dev/serno/<serial> alias, which
 * follows the disk across renumbering (a replug, a reboot with the
 * drives on other ports).  Falls back to /dev/<disk> when the disk
 * reports no serial.  Returns 1 if a serno path was found. */
static int disk_stable_path(const char *disk, char *out, size_t outlen)
{
    char dev[64], path[MAXPATHLEN];
    struct stat dst, st;
    struct dirent *de;
    DIR *d;
    int found = 0;

    snprintf(dev, sizeof(dev), "/dev/%s", disk);
    snprintf(out, outlen, "%s", dev);
    if (stat(dev, &dst) != 0 || !S_ISCHR(dst.st_mode))
        return 0;

    d = opendir("/dev/serno");
    if (!d)
        return 0;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.')
            continue;
        snprintf(path, sizeof(path), "/dev/serno/%s", de->d_name);
        /* Same rdev: the alias of this disk (or of this slice;
         * every slice has its own rdev and its own serno alias) */
        if (stat(path, &st) == 0 && S_ISCHR(st.st_mode) &&
            st.st_rdev == dst.st_rdev) {
            snprintf(out, outlen, "%s", path);
            found = 1;
            break;
        }
    }
    closedir(d);
    return found;
}

/* Does haystack name dev?  A device name ends where the next
 * character could not continue it: vbd1 must not match vbd10, nor
 * serno/AB match serno/ABC.
 *   REF_DISK   /dev/<disk> or one of its slices (da0 matches da0s1)
 *   REF_SERIAL /dev/serno/<serial> or one of its slices (<serial>.s1)
 *   REF_EXACT  that path only, not its slices */
#define REF_DISK	0
#define REF_SERIAL	1
#define REF_EXACT	2
static int path_referenced(const char *haystack, const char *dev, int mode)
{
    const char *p = haystack;
    size_t len = strlen(dev);

    while ((p = strstr(p, dev)) != NULL) {
        unsigned char next = p[len];
        int cont;

        if (mode == REF_DISK)
            cont = isdigit(next);
        else if (mode == REF_SERIAL)
            cont = isalnum(next) || next == '-' || next == '_';
        else
            cont = isalnum(next) || next == '-' || next == '_' || next == '.';
        if (!cont)
            return 1;
        p += len;
    }
    return 0;
}

/* A disk is "in use" if any mounted filesystem or fstab entry
 * references /dev/<disk> or its /dev/serno alias (including slices
 * and multi-volume specials like /dev/vbd1:/dev/vbd2@DATA).  For a
 * slice (da0s1), the whole disk used as such counts too, but not its
 * other slices. */
static int dev_referenced(const char *haystack, const char *disk)
{
    char dev[64], serno[MAXPATHLEN], parent[32];
    size_t plen;

    snprintf(dev, sizeof(dev), "/dev/%s", disk);
    if (path_referenced(haystack, dev, REF_DISK))
        return 1;
    if (disk_stable_path(disk, serno, sizeof(serno)) &&
        path_referenced(haystack, serno, REF_SERIAL))
        return 1;
    if (!valid_disk(disk)) {
        /* a slice: its disk is the name up to the last 's' */
        plen = strrchr(disk, 's') - disk;
        snprintf(parent, sizeof(parent), "%.*s", (int)plen, disk);
        snprintf(dev, sizeof(dev), "/dev/%s", parent);
        if (path_referenced(haystack, dev, REF_EXACT))
            return 1;
        if (disk_stable_path(parent, serno, sizeof(serno)) &&
            path_referenced(haystack, serno, REF_EXACT))
            return 1;
    }
    return 0;
}

static int disk_in_use(const char *disk)
{
    struct statfs *mntbuf;
    int n, i;
    FILE *f;
    char line[2048];

    n = getmntinfo(&mntbuf, MNT_NOWAIT);
    for (i = 0; i < n; i++) {
        if (dev_referenced(mntbuf[i].f_mntfromname, disk))
            return 1;
    }

    f = fopen(FSTAB_PATH, "r");
    if (f) {
        while (fgets(line, sizeof(line), f)) {
            if (line[0] != '#' && dev_referenced(line, disk)) {
                fclose(f);
                return 1;
            }
        }
        fclose(f);
    }

    /* flcrypt members are taken even while locked (nothing mounted) */
    static const char *const rcs[] = { RCCONF_PATH, "/etc/rc.conf.d/flcrypt" };
    for (i = 0; i < 2; i++) {
        if ((f = fopen(rcs[i], "r")) == NULL)
            continue;
        while (fgets(line, sizeof(line), f)) {
            const char *p = line;

            while (*p == ' ' || *p == '\t')
                p++;
            if (strncmp(p, "flcrypt_devices=", 16) == 0 &&
                dev_referenced(p + 16, disk)) {
                fclose(f);
                return 1;
            }
        }
        fclose(f);
    }
    return 0;
}

/* Split a comma-separated disk list into validated names */
static int parse_disks(const char *arg, char disks[][32])
{
    char buf[512];
    char *tok, *saveptr;
    int count = 0;

    if (!arg || strlen(arg) >= sizeof(buf))
        die("invalid disk list");
    strncpy(buf, arg, sizeof(buf) - 1);
    buf[sizeof(buf) - 1] = '\0';

    tok = strtok_r(buf, ",", &saveptr);
    while (tok) {
        if (!valid_vol_disk(tok))
            die("invalid disk name");
        if (count >= MAX_VOL_DISKS)
            die("too many disks");
        strncpy(disks[count], tok, 31);
        disks[count][31] = '\0';
        count++;
        tok = strtok_r(NULL, ",", &saveptr);
    }
    if (count == 0)
        die("no disks given");
    return count;
}

static int fstab_has_mountpoint(const char *mountpoint)
{
    FILE *f = fopen(FSTAB_PATH, "r");
    char line[2048], dev[1024], mnt[256];

    if (!f)
        return 0;
    while (fgets(line, sizeof(line), f)) {
        if (line[0] == '#')
            continue;
        if (sscanf(line, "%1023s %255s", dev, mnt) == 2 &&
            strcmp(mnt, mountpoint) == 0) {
            fclose(f);
            return 1;
        }
    }
    fclose(f);
    return 0;
}

/* Make a rename in dir durable */
static void fsync_dir(const char *dir)
{
    int fd = open(dir, O_RDONLY);

    if (fd >= 0) {
        fsync(fd);
        close(fd);
    }
}

/* Remove fstab lines whose mountpoint matches; atomic via rename */
static void fstab_remove_mountpoint(const char *mountpoint)
{
    FILE *in, *out;
    char line[2048], dev[1024], mnt[256];
    char tmppath[] = FSTAB_PATH ".flynas.tmp";

    in = fopen(FSTAB_PATH, "r");
    if (!in)
        die("cannot read fstab");
    out = fopen(tmppath, "w");
    if (!out) {
        fclose(in);
        die("cannot write fstab temp file");
    }
    while (fgets(line, sizeof(line), in)) {
        if (line[0] != '#' &&
            sscanf(line, "%1023s %255s", dev, mnt) == 2 &&
            strcmp(mnt, mountpoint) == 0)
            continue;
        fputs(line, out);
    }
    fclose(in);
    /* On disk before the rename, or a crash right after it can leave
     * /etc/fstab naming blocks that were never written, and boot
     * stops at the file system check */
    if (fflush(out) != 0 || fsync(fileno(out)) != 0 || fclose(out) != 0)
        die("fstab write failed");
    if (chmod(tmppath, 0644) != 0 || rename(tmppath, FSTAB_PATH) != 0)
        die("fstab rename failed");
    fsync_dir("/etc");
}

/* volcreate <label> <disk1,disk2,...>:
 * newfs_hammer2 across all disks, mount at /data/<label>, add fstab */
static int do_volcreate(const char *label, const char *disklist)
{
    char disks[MAX_VOL_DISKS][32];
    char mountpoint[256], special[MAXPATHLEN], dev[MAXPATHLEN];
    char *newfs_args[MAX_VOL_DISKS + 7];
    char devbufs[MAX_VOL_DISKS][64];
    int count, i, rc;
    FILE *f;

    count = parse_disks(disklist, disks);
    /* One disk, or RAID6 over 4+: two or three would be a plain
     * multi-disk volume, lost with any one of them */
    if (count == 2 || count == 3)
        die("RAID6 needs at least 4 disks (or use a single disk)");
    for (i = 0; i < count; i++) {
        if (disk_in_use(disks[i])) {
            fprintf(stderr, "flynas-helper: disk %s is in use\n", disks[i]);
            exit(1);
        }
    }

    snprintf(mountpoint, sizeof(mountpoint), "%s/%s", DATA_ROOT, label);
    if (fstab_has_mountpoint(mountpoint))
        die("volume already exists");

    /* newfs_hammer2 [-R 6] -L <label> /dev/d1 [/dev/d2 ...] */
    int a = 0;
    newfs_args[a++] = "newfs_hammer2";
    if (count >= 4) {
        newfs_args[a++] = "-R";
        newfs_args[a++] = "6";
    }
    newfs_args[a++] = "-L";
    newfs_args[a++] = (char *)label;
    for (i = 0; i < count; i++) {
        snprintf(devbufs[i], sizeof(devbufs[i]), "/dev/%s", disks[i]);
        newfs_args[a++] = devbufs[i];
    }
    newfs_args[a] = NULL;
    rc = run(NEWFS_HAMMER2_CMD, newfs_args);
    if (rc != 0)
        die("newfs_hammer2 failed");

    /* special = /dev/serno/s1[:/dev/serno/s2...]@label, so that the
     * fstab entry still finds the disks if they are renumbered */
    special[0] = '\0';
    for (i = 0; i < count; i++) {
        if (i)
            strlcat(special, ":", sizeof(special));
        disk_stable_path(disks[i], dev, sizeof(dev));
        strlcat(special, dev, sizeof(special));
    }
    strlcat(special, "@", sizeof(special));
    strlcat(special, label, sizeof(special));

    mkdir(DATA_ROOT, 0755);
    if (mkdir(mountpoint, 0755) != 0 && access(mountpoint, F_OK) != 0)
        die("cannot create mountpoint");

    char *mount_args[] = { "mount_hammer2", special, mountpoint, NULL };
    rc = run(MOUNT_HAMMER2_CMD, mount_args);
    if (rc != 0)
        die("mount_hammer2 failed");

    f = fopen(FSTAB_PATH, "a");
    if (!f)
        die("cannot append to fstab");
    /* noauto: rc.d/flvolumes mounts it at boot.  A failed mount -a
     * aborts startup (DragonFly has no failok), so one missing disk,
     * or a USB disk late to attach, would leave the NAS in single-user
     * mode, off the network. */
    fprintf(f, "%s\t%s\thammer2\trw,noauto\t0\t0\n", special, mountpoint);
    if (fflush(f) != 0 || fsync(fileno(f)) != 0 || fclose(f) != 0)
        die("fstab write failed");

    printf("%s\n", mountpoint);
    return 0;
}

/* voldestroy <label>: umount /data/<label>, drop fstab entry.
 * Data on the disks is not wiped; a later volcreate reformats. */
static int crypt_label(char *, size_t, char *, size_t);
static int cryptdestroy(const char *);

static int do_voldestroy(const char *label)
{
    char mountpoint[256];
    int rc;

    snprintf(mountpoint, sizeof(mountpoint), "%s/%s", DATA_ROOT, label);
    {
        char clabel[256], cmp[256];
        if (crypt_label(clabel, sizeof(clabel), cmp, sizeof(cmp)) &&
            strcmp(clabel, label) == 0 && strcmp(cmp, mountpoint) == 0)
            return cryptdestroy(mountpoint);
    }

    char *umount_args[] = { "umount", mountpoint, NULL };
    rc = run(UMOUNT_CMD, umount_args);
    /* Tolerate "not mounted", fail on busy: umount exits 1 either
     * way, so check whether it is still mounted afterwards */
    struct statfs sb;
    if (statfs(mountpoint, &sb) == 0 &&
        strcmp(sb.f_mntonname, mountpoint) == 0)
        die("umount failed (volume busy?)");
    (void)rc;

    fstab_remove_mountpoint(mountpoint);
    rmdir(mountpoint);
    return 0;
}

/* ---- Snapshots ------------------------------------------------ */

/* Snapshot PFS names are forced to a "snap-" prefix so snapdelete
 * can never address a volume's root PFS. */
static int valid_snapname(const char *s)
{
    size_t len;

    if (!s || strncmp(s, "snap-", 5) != 0)
        return 0;
    len = strlen(s);
    if (len < 6 || len > 64)
        return 0;
    for (size_t i = 0; i < len; i++) {
        char c = s[i];
        if (!(islower((unsigned char)c) || isdigit((unsigned char)c) ||
              c == '-' || c == '.'))
            return 0;
    }
    return 1;
}

static void volume_mountpoint(const char *label, char *buf, size_t size)
{
    struct statfs sb;

    snprintf(buf, size, "%s/%s", DATA_ROOT, label);
    if (statfs(buf, &sb) != 0 || strcmp(sb.f_mntonname, buf) != 0)
        die("volume not mounted");
}

static int do_snapcreate(const char *label, const char *snapname)
{
    char mountpoint[256];

    volume_mountpoint(label, mountpoint, sizeof(mountpoint));
    char *args[] = { "hammer2", "snapshot", mountpoint, (char *)snapname, NULL };
    return run(HAMMER2_CMD, args);
}

static int do_snapdelete(const char *label, const char *snapname)
{
    char mountpoint[256];

    volume_mountpoint(label, mountpoint, sizeof(mountpoint));
    char *args[] = { "hammer2", "-s", mountpoint, "pfs-delete",
                     (char *)snapname, NULL };
    return run(HAMMER2_CMD, args);
}

static int do_snaplist(const char *label)
{
    char mountpoint[256];

    volume_mountpoint(label, mountpoint, sizeof(mountpoint));
    char *args[] = { "hammer2", "-s", mountpoint, "pfs-list", NULL };
    return run(HAMMER2_CMD, args);
}

/* ---- fstab migration ------------------------------------------ */

/* Is rc.d/flvolumes installed and enabled?  Only then may a volume's
 * fstab line be noauto: nothing else mounts it at boot. */
static int flvolumes_enabled(void)
{
    FILE *f;
    char line[512];
    int on = 0;

    if (access("/usr/local/etc/rc.d/flvolumes", X_OK) != 0)
        return 0;
    f = fopen(RCCONF_PATH, "r");
    if (!f)
        return 0;
    while (fgets(line, sizeof(line), f)) {
        char *p = line;
        while (*p == ' ' || *p == '\t')
            p++;
        if (strncmp(p, "flvolumes_enable=", 17) != 0)
            continue;
        p += 17;
        if (*p == '"' || *p == '\'')
            p++;
        on = strncasecmp(p, "YES", 3) == 0;
    }
    fclose(f);
    return on;
}

/* volmigrate: bring the fstab lines of volumes made before volumes
 * were named by serial up to date: each /dev/<disk> member becomes its
 * /dev/serno alias (when the disk has a serial), and the line becomes
 * noauto when rc.d/flvolumes is there to mount it (a failed mount -a
 * stops the boot in single-user mode).  Only hammer2 lines under
 * /data/ are touched.  Prints "migrated <mountpoint> <old> <new>" for
 * each line changed (old and new are the member lists, ':'-joined, in
 * the same order), nothing when there is nothing to do. */
static int do_volmigrate(void)
{
    FILE *in, *out;
    char line[4096], spec[2048], mnt[256], type[32], opts[512], rest[512];
    char newspec[4096], newopts[600], label[256], stable[MAXPATHLEN];
    char changed[16][MAXPATHLEN * 2 + 300];
    char tmppath[] = FSTAB_PATH ".flynas.tmp";
    int nchanged = 0, noauto_ok = flvolumes_enabled();

    in = fopen(FSTAB_PATH, "r");
    if (!in)
        die("cannot read fstab");
    out = fopen(tmppath, "w");
    if (!out) {
        fclose(in);
        die("cannot write fstab temp file");
    }
    while (fgets(line, sizeof(line), in)) {
        int n;
        rest[0] = '\0';
        if (line[0] == '#' ||
            (n = sscanf(line, "%2047s %255s %31s %511s %511[^\n]",
                        spec, mnt, type, opts, rest)) < 4 ||
            strcmp(type, "hammer2") != 0 ||
            strncmp(mnt, DATA_ROOT "/", strlen(DATA_ROOT) + 1) != 0 ||
            strchr(spec, '@') == NULL) {
            fputs(line, out);
            continue;
        }
        char *at = strrchr(spec, '@');
        snprintf(label, sizeof(label), "%s", at + 1);
        *at = '\0';

        /* members */
        char members[2048], *save, *tok;
        snprintf(members, sizeof(members), "%s", spec);
        newspec[0] = '\0';
        for (tok = strtok_r(members, ":", &save); tok;
             tok = strtok_r(NULL, ":", &save)) {
            const char *use = tok;
            if (strncmp(tok, "/dev/", 5) == 0 &&
                strncmp(tok, "/dev/serno/", 11) != 0 &&
                valid_vol_disk(tok + 5) &&
                disk_stable_path(tok + 5, stable, sizeof(stable)))
                use = stable;
            if (newspec[0])
                strlcat(newspec, ":", sizeof(newspec));
            strlcat(newspec, use, sizeof(newspec));
        }

        /* options */
        snprintf(newopts, sizeof(newopts), "%s", opts);
        char probe[600];
        snprintf(probe, sizeof(probe), ",%s,", opts);
        if (noauto_ok && strstr(probe, ",noauto,") == NULL)
            strlcat(newopts, ",noauto", sizeof(newopts));

        if (strcmp(newspec, spec) == 0 && strcmp(newopts, opts) == 0) {
            fputs(line, out);
            continue;
        }
        fprintf(out, "%s@%s\t%s\thammer2\t%s\t%s\n", newspec, label, mnt,
                newopts, rest[0] ? rest : "0\t0");
        if (nchanged < 16)
            snprintf(changed[nchanged++], sizeof(changed[0]),
                     "migrated %s %s %s", mnt, spec, newspec);
    }
    fclose(in);
    if (nchanged == 0) {
        fclose(out);
        unlink(tmppath);
        return 0;
    }
    if (fflush(out) != 0 || fsync(fileno(out)) != 0 || fclose(out) != 0)
        die("fstab write failed");
    if (chmod(tmppath, 0644) != 0 || rename(tmppath, FSTAB_PATH) != 0)
        die("fstab rename failed");
    fsync_dir("/etc");
    for (int i = 0; i < nchanged; i++) {
        printf("%s\n", changed[i]);
        syslog(LOG_NOTICE, "volmigrate: %s", changed[i]);
    }
    return 0;
}

/* ---- RAID6 member state -------------------------------------- */

#define RAID_LOG_DIR "/var/log/flynas"

/* The member devices of a volume, from its fstab line
 * (dev1:dev2:...@label): at most max of them, into members[] (each
 * MAXPATHLEN).  Returns the count; 0 if the volume has no line. */
static int fstab_members(const char *mountpoint, char members[][MAXPATHLEN],
                         int max)
{
    FILE *f = fopen(FSTAB_PATH, "r");
    char line[4096], spec[2048], mnt[256], type[32];
    int n = 0;

    if (!f)
        return 0;
    while (fgets(line, sizeof(line), f)) {
        if (line[0] == '#')
            continue;
        if (sscanf(line, "%2047s %255s %31s", spec, mnt, type) != 3 ||
            strcmp(mnt, mountpoint) != 0 || strcmp(type, "hammer2") != 0)
            continue;
        char *at = strrchr(spec, '@');
        if (at)
            *at = '\0';
        char *save, *tok;
        for (tok = strtok_r(spec, ":", &save); tok && n < max;
             tok = strtok_r(NULL, ":", &save))
            snprintf(members[n++], MAXPATHLEN, "%s", tok);
        break;
    }
    fclose(f);
    return n;
}

/* volstatus <label>: hammer2 volume-list (slot -> device, "(missing)"
 * for a member left out of the mount), raid status (slot states,
 * resilver progress), then one "member <path> <0|1>" line per fstab
 * member saying whether its device is attached now.  Read-only. */
static int do_volstatus(const char *label)
{
    char mountpoint[256];
    char members[MAX_VOL_DISKS][MAXPATHLEN];
    struct stat st;
    int n;

    volume_mountpoint(label, mountpoint, sizeof(mountpoint));
    char *list[] = { "hammer2", "-s", mountpoint, "volume-list", NULL };
    char *status[] = { "hammer2", "-s", mountpoint, "raid", "status", NULL };
    fflush(stdout);
    if (run(HAMMER2_CMD, list) != 0)
        return 1;
    if (run(HAMMER2_CMD, status) != 0)
        return 1;
    n = fstab_members(mountpoint, members, MAX_VOL_DISKS);
    for (int i = 0; i < n; i++)
        printf("member %s %d\n", members[i],
               stat(members[i], &st) == 0 && S_ISCHR(st.st_mode));
    return 0;
}

/* volreadd <label> <slot> <dev>: resilver a failed member back into
 * its array.  Only a re-add: dev must be one of the volume's own fstab
 * members, and slot either that same device (a disk that missed a
 * degraded mount, now attached again) or "missing" (a slot the mount
 * left out, whose disk is back).  Putting a new disk in is a separate
 * job (fstab names the member).  The resilver runs detached, logging
 * to /var/log/flynas/raid-<label>.log; this waits a few seconds so a
 * refusal (or a small array's whole resilver) comes back to the caller
 * with its output. */
static int do_volreadd(const char *label, const char *slot, const char *dev)
{
    char mountpoint[256], log[MAXPATHLEN];
    char members[MAX_VOL_DISKS][MAXPATHLEN];
    const char *old;
    struct stat st;
    int n, i, fd, status;
    pid_t pid;

    volume_mountpoint(label, mountpoint, sizeof(mountpoint));
    n = fstab_members(mountpoint, members, MAX_VOL_DISKS);
    for (i = 0; i < n; i++)
        if (strcmp(members[i], dev) == 0)
            break;
    if (i == n)
        die("not a member of this volume");
    if (strcmp(slot, "missing") == 0)
        old = "(missing)";
    else if (strcmp(slot, dev) == 0)
        old = dev;
    else
        die("slot must be the device itself or \"missing\"");
    if (stat(dev, &st) != 0 || !S_ISCHR(st.st_mode))
        die("device not attached");

    mkdir(RAID_LOG_DIR, 0750);
    snprintf(log, sizeof(log), "%s/raid-%s.log", RAID_LOG_DIR, label);
    fd = open(log, O_WRONLY | O_CREAT | O_TRUNC, 0640);
    if (fd < 0)
        die("cannot open log");

    pid = fork();
    if (pid < 0)
        die("fork failed");
    if (pid == 0) {
        setsid();
        freopen("/dev/null", "r", stdin);
        dup2(fd, STDOUT_FILENO);
        dup2(fd, STDERR_FILENO);
        close(fd);
        char *args[] = { "hammer2", "-s", mountpoint, "raid", "replace",
                         (char *)old, (char *)dev, NULL };
        execv(HAMMER2_CMD, args);
        _exit(127);
    }
    close(fd);
    syslog(LOG_NOTICE, "volreadd %s: %s -> %s", label, old, dev);
    for (i = 0; i < 30; i++) {
        if (waitpid(pid, &status, WNOHANG) == pid) {
            FILE *f = fopen(log, "r");
            char line[512];
            while (f && fgets(line, sizeof(line), f))
                fputs(line, stdout);
            if (f)
                fclose(f);
            return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
        }
        usleep(100000);
    }
    printf("resilver started\n");
    return 0;
}

/* backupsync: detach scripts/backup-sync.sh as root. The job spec
 * is read by the script from RUN_DIR/backup-job.json; concurrency
 * is the script's problem (status-file lock). */
#define BACKUP_SCRIPT "/usr/local/flynas/scripts/backup-sync.sh"

static int do_backupsync(void)
{
    pid_t pid = fork();

    if (pid < 0)
        die("fork failed");
    if (pid == 0) {
        setsid();
        /* Detach stdio so nginx's pipe read returns immediately */
        freopen("/dev/null", "r", stdin);
        freopen("/dev/null", "w", stdout);
        freopen("/dev/null", "w", stderr);
        char *args[] = { "sh", BACKUP_SCRIPT, NULL };
        execv("/bin/sh", args);
        _exit(127);
    }
    return 0;
}

/* ---- Network / time configuration ---------------------------- */

/* Validate interface name: ^[a-z]+[0-9]+$ (vtnet0, em0, re0) */
static int valid_iface(const char *s)
{
    return valid_disk(s);
}

static int valid_ipv4(const char *s)
{
    struct in_addr a;
    return s && inet_pton(AF_INET, s, &a) == 1;
}

/* Hostname for NTP: letters, digits, dot, dash */
static int valid_hostname(const char *s)
{
    size_t len;

    if (!s || !*s)
        return 0;
    len = strlen(s);
    if (len > 255)
        return 0;
    for (size_t i = 0; i < len; i++) {
        char c = s[i];
        if (!(isalnum((unsigned char)c) || c == '.' || c == '-'))
            return 0;
    }
    return 1;
}

/* Replace every "key=..." line in rc.conf with key="value" (or drop
 * it when value is NULL); appends if absent. Atomic via rename.
 * rc.conf accumulates duplicates (installer + harness) — all
 * occurrences are removed so the appended line wins. */
static void rcconf_set(const char *key, const char *value)
{
    FILE *in, *out;
    char line[1024];
    char tmppath[] = RCCONF_PATH ".flynas.tmp";
    size_t keylen = strlen(key);

    in = fopen(RCCONF_PATH, "r");
    if (!in)
        die("cannot read rc.conf");
    out = fopen(tmppath, "w");
    if (!out) {
        fclose(in);
        die("cannot write rc.conf temp file");
    }
    while (fgets(line, sizeof(line), in)) {
        const char *p = line;
        while (*p == ' ' || *p == '\t')
            p++;
        if (strncmp(p, key, keylen) == 0 && p[keylen] == '=')
            continue;
        fputs(line, out);
    }
    if (value)
        fprintf(out, "%s=\"%s\"\n", key, value);
    fclose(in);
    if (fflush(out) != 0 || fsync(fileno(out)) != 0 || fclose(out) != 0)
        die("rc.conf write failed");
    if (chmod(tmppath, 0644) != 0 || rename(tmppath, RCCONF_PATH) != 0)
        die("rc.conf rename failed");
    fsync_dir("/etc");
}

static int run_service(const char *name, const char *action)
{
    char *args[] = { "service", (char *)name, (char *)action, NULL };
    return run(SERVICE_CMD, args);
}

/* netconfig <iface> dhcp
 * netconfig <iface> static <ip> <netmask> <gateway>
 * Writes rc.conf and restarts netif (+ routing for static). The
 * caller's HTTP connection may drop if the address changes. */
static int do_netconfig(int argc, char *argv[])
{
    const char *iface = argv[2];
    const char *mode = argv[3];
    char key[64], value[128];
    int rc;

    if (!valid_iface(iface))
        die("invalid interface name");
    snprintf(key, sizeof(key), "ifconfig_%s", iface);

    if (strcmp(mode, "dhcp") == 0) {
        if (argc != 4)
            die("usage: flynas-helper netconfig <iface> dhcp");
        rcconf_set(key, "DHCP");
        rcconf_set("defaultrouter", NULL);  /* DHCP supplies the route */
    } else if (strcmp(mode, "static") == 0) {
        if (argc != 7)
            die("usage: flynas-helper netconfig <iface> static <ip> <netmask> <gateway>");
        if (!valid_ipv4(argv[4]) || !valid_ipv4(argv[5]) || !valid_ipv4(argv[6]))
            die("invalid IPv4 address");
        snprintf(value, sizeof(value), "inet %s netmask %s", argv[4], argv[5]);
        rcconf_set(key, value);
        rcconf_set("defaultrouter", argv[6]);
    } else {
        die("netconfig: unknown mode (use dhcp or static)");
    }

    rc = run_service("netif", "restart");
    if (rc != 0)
        die("netif restart failed");
    /* routing restart installs/clears the static default route;
     * under DHCP dhclient handles it */
    if (strcmp(mode, "static") == 0) {
        rc = run_service("routing", "restart");
        if (rc != 0)
            die("routing restart failed");
    }
    return 0;
}

/* timezone <zone>: copy /usr/share/zoneinfo/<zone> to /etc/localtime
 * and record the name in /var/db/zoneinfo (like tzsetup) */
static int do_timezone(const char *zone)
{
    char src[512], buf[8192];
    struct stat st;
    FILE *in, *out;
    size_t n;

    if (!zone || !*zone || strlen(zone) > 64 || zone[0] == '/' ||
        strstr(zone, ".."))
        die("invalid timezone");
    for (const char *p = zone; *p; p++) {
        if (!(isalnum((unsigned char)*p) || *p == '/' || *p == '_' ||
              *p == '-' || *p == '+'))
            die("invalid timezone");
    }

    snprintf(src, sizeof(src), "%s/%s", ZONEINFO_DIR, zone);
    if (stat(src, &st) != 0 || !S_ISREG(st.st_mode))
        die("unknown timezone");

    in = fopen(src, "r");
    if (!in)
        die("cannot read zoneinfo file");
    out = fopen(LOCALTIME_PATH ".flynas.tmp", "w");
    if (!out) {
        fclose(in);
        die("cannot write localtime temp file");
    }
    while ((n = fread(buf, 1, sizeof(buf), in)) > 0) {
        if (fwrite(buf, 1, n, out) != n) {
            fclose(in);
            fclose(out);
            die("localtime write failed");
        }
    }
    fclose(in);
    if (fclose(out) != 0)
        die("localtime write failed");
    if (chmod(LOCALTIME_PATH ".flynas.tmp", 0644) != 0 ||
        rename(LOCALTIME_PATH ".flynas.tmp", LOCALTIME_PATH) != 0)
        die("localtime rename failed");

    out = fopen(ZONEDB_PATH, "w");
    if (!out)
        die("cannot write " ZONEDB_PATH);
    fprintf(out, "%s\n", zone);
    fclose(out);
    return 0;
}

/* ntp <server>: enable dntpd against the given server
 * ntp off: disable dntpd */
static int do_ntp(const char *server)
{
    if (strcmp(server, "off") == 0) {
        rcconf_set("dntpd_enable", "NO");
        /* onestop: plain stop refuses once dntpd_enable=NO */
        run_service("dntpd", "onestop");
        return 0;
    }
    if (!valid_hostname(server))
        die("invalid NTP server");
    rcconf_set("dntpd_enable", "YES");
    rcconf_set("dntpd_flags", server);
    if (run_service("dntpd", "restart") != 0)
        die("dntpd restart failed");
    return 0;
}

/* ---- Virtual machines (QEMU + NVMM, or TCG on arm64) --------- */

/* The helper is compiled per architecture (cc on x86_64, cross-built for
 * the Pi by bin/arm-flynas-runtime), so the QEMU flavour is chosen at
 * compile time: x86_64 runs q35 guests under NVMM; aarch64 runs `virt`
 * guests with edk2 UEFI firmware in pflash, under NVMM when the arm64
 * backend is loaded (/dev/nvmm exists: the admin or rc.conf loaded it;
 * the helper does not, see docs/hypervisor.md P6) and under TCG (pure
 * emulation, slow) otherwise. See docs/qemu.md T8. */
#if defined(__aarch64__)
#define QEMU_CMD "/usr/local/bin/qemu-system-aarch64"
#define QEMU_EFI_CODE "/usr/local/share/qemu/edk2-aarch64-code.fd"
#define QEMU_EFI_VARS "/usr/local/share/qemu/edk2-arm-vars.fd"
#define NVMM_DEV "/dev/nvmm"
#else
#define QEMU_CMD "/usr/local/bin/qemu-system-x86_64"
#endif
#define QEMU_IMG_CMD "/usr/local/bin/qemu-img"
#define MKISOFS_CMD "/usr/local/bin/mkisofs"
#define MAKEFS_CMD "/usr/sbin/makefs"     /* base system; seed ISOs without cdrtools */
#define KLDLOAD_CMD "/sbin/kldload"
#define IFCONFIG_CMD "/sbin/ifconfig"
#define VM_RUN_DIR "/var/run/flynas"
#define VM_SYS_DIR "/usr/local/flynas/vms"
#define VM_IMAGES_DIR "/usr/local/flynas/images"   /* cached base cloud images */
#define VM_SEED_DIR "/usr/local/flynas/seeds"       /* per-VM NoCloud cidata seeds (root 0700) */
#define VM_LOG_DIR "/var/log/flynas"                 /* per-VM guest serial console logs */
#define MAX_USERDATA 65536
#define VM_BRIDGE "flynas0"

static int iface_exists(const char *name);   /* defined with the bridge ops */

/* unsigned integer in [min,max] */
static int valid_uint(const char *s, long min, long max)
{
    char *end;
    long v;

    if (!s || !*s)
        return 0;
    for (const char *p = s; *p; p++)
        if (!isdigit((unsigned char)*p))
            return 0;
    v = strtol(s, &end, 10);
    return (*end == '\0' && v >= min && v <= max);
}

/* MAC: xx:xx:xx:xx:xx:xx (hex) */
static int valid_mac(const char *s)
{
    if (!s || strlen(s) != 17)
        return 0;
    for (int i = 0; i < 17; i++) {
        if ((i % 3) == 2) {
            if (s[i] != ':')
                return 0;
        } else if (!isxdigit((unsigned char)s[i])) {
            return 0;
        }
    }
    return 1;
}

/* tap name: ^tap[0-9]+$ */
static int valid_tap(const char *s)
{
    if (!s || strncmp(s, "tap", 3) != 0 || !s[3])
        return 0;
    for (const char *p = s + 3; *p; p++)
        if (!isdigit((unsigned char)*p))
            return 0;
    return 1;
}

/* Path must live under /data/ or the system VM dir, no traversal,
 * restricted charset. Used for disk images and ISOs. */
static int valid_vmpath(const char *p)
{
    size_t len;

    if (!p || !*p)
        return 0;
    len = strlen(p);
    if (len >= 512 || strstr(p, ".."))
        return 0;
    if (strncmp(p, "/data/", 6) != 0 &&
        strncmp(p, VM_SYS_DIR "/", strlen(VM_SYS_DIR) + 1) != 0)
        return 0;
    for (const char *c = p; *c; c++) {
        if (!(isalnum((unsigned char)*c) || *c == '/' || *c == '.' ||
              *c == '_' || *c == '-'))
            return 0;
    }
    return 1;
}

/* Build the disk image path for <name> on <volume> ("-" = system dir).
 * Verifies a data volume is actually mounted. */
/* A cached base-image filename: basename only (no '/'), no "..", starts
 * alnum, drawn from [alnum . _ -]. Resolved under VM_IMAGES_DIR by the
 * caller — www never passes a path, only a name. */
static int valid_basename(const char *s)
{
    size_t len;
    if (!s || !*s) return 0;
    len = strlen(s);
    if (len >= 128 || strstr(s, "..") || strchr(s, '/')) return 0;
    if (!isalnum((unsigned char)s[0])) return 0;
    for (const char *c = s; *c; c++) {
        if (!(isalnum((unsigned char)*c) || *c == '.' ||
              *c == '_' || *c == '-'))
            return 0;
    }
    return 1;
}

/* True if the file begins with the qcow2 magic ("QFI\xfb"). Lets vmstart
 * pick the -drive format without threading it through the DB: app VMs are
 * qcow2 overlays, plain VMs are raw, both named <name>.img. */
static int is_qcow2(const char *path)
{
    unsigned char m[4];
    int fd = open(path, O_RDONLY);
    ssize_t r;
    if (fd < 0) return 0;
    r = read(fd, m, 4);
    close(fd);
    return r == 4 && m[0] == 'Q' && m[1] == 'F' && m[2] == 'I' && m[3] == 0xfb;
}

static void vm_image_path(const char *name, const char *volume,
                          char *buf, size_t size)
{
    if (strcmp(volume, "-") == 0) {
        snprintf(buf, size, "%s/%s.img", VM_SYS_DIR, name);
    } else {
        char mp[256];
        struct statfs sb;
        if (!valid_name(volume))
            die("invalid volume");
        snprintf(mp, sizeof(mp), "%s/%s", DATA_ROOT, volume);
        if (statfs(mp, &sb) != 0 || strcmp(sb.f_mntonname, mp) != 0)
            die("volume not mounted");
        snprintf(buf, size, "%s/%s/vms/%s.img", DATA_ROOT, volume, name);
    }
}

static void vm_paths(const char *name, char *sock, char *serial, char *pid,
                     size_t size)
{
    snprintf(sock, size, "%s/vm-%s.sock", VM_RUN_DIR, name);
    snprintf(serial, size, "%s/vm-%s.serial", VM_RUN_DIR, name);
    snprintf(pid, size, "%s/vm-%s.pid", VM_RUN_DIR, name);
}

/* Per-VM UEFI variable store, next to the disk image: <dir>/<name>.efivars.
 * <image> is an already-validated image path for <name>. Used on aarch64
 * (pflash unit 1); vmdelete removes it on every arch. */
static void vm_efivars_path(const char *image, const char *name,
                            char *buf, size_t size)
{
    const char *slash = strrchr(image, '/');
    int dirlen = slash ? (int)(slash - image) : 0;
    snprintf(buf, size, "%.*s/%s.efivars", dirlen, image, name);
}

#if defined(__aarch64__)
/* Create the per-VM vars file from the edk2 template on first start; keep
 * an existing one (it holds the guest's boot entries). Refuses anything but
 * a regular file and never follows a symlink. */
static void vm_efivars_init(const char *vars)
{
    struct stat st;
    char buf[65536];
    ssize_t r;
    int in, out;

    if (lstat(vars, &st) == 0) {
        if (!S_ISREG(st.st_mode))
            die("efivars is not a regular file");
        return;
    }
    in = open(QEMU_EFI_VARS, O_RDONLY);
    if (in < 0)
        die("no UEFI vars template (" QEMU_EFI_VARS ")");
    out = open(vars, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (out < 0) {
        close(in);
        die("cannot create efivars file");
    }
    while ((r = read(in, buf, sizeof(buf))) > 0) {
        if (write(out, buf, (size_t)r) != r) {
            r = -1;
            break;
        }
    }
    close(in);
    if (r < 0 || fsync(out) != 0) {
        close(out);
        unlink(vars);
        die("failed to copy UEFI vars template");
    }
    close(out);
}
#endif

/* vmcreate <name> <gb> <volume|-> [base|-]: allocate a VM disk image.
 * base == "-" → a plain raw image (empty disk, e.g. ISO-installed VMs).
 * base == a filename under VM_IMAGES_DIR → a copy-on-write qcow2 overlay
 * backed by that cached cloud image (app VMs; see plan §2.11). The overlay
 * is tiny until written; <gb> sets the virtual size (grows the guest FS). */
static int do_vmcreate(const char *name, const char *gb, const char *volume,
                       const char *base)
{
    char path[512], dir[512], size_arg[32], backing[640];
    struct stat st;
    char *p;

    if (!valid_uint(gb, 1, 4096))
        die("invalid disk size (GB)");
    vm_image_path(name, volume, path, sizeof(path));

    /* mkdir -p the parent directory */
    strncpy(dir, path, sizeof(dir) - 1);
    dir[sizeof(dir) - 1] = '\0';
    p = strrchr(dir, '/');
    if (p) {
        *p = '\0';
        mkdir(DATA_ROOT, 0755);   /* harmless if it exists */
        mkdir(dir, 0755);
    }
    if (access(path, F_OK) == 0)
        die("disk image already exists");

    snprintf(size_arg, sizeof(size_arg), "%sG", gb);

    if (base && strcmp(base, "-") != 0) {
        if (!valid_basename(base))
            die("invalid base image name");
        snprintf(backing, sizeof(backing), "%s/%s", VM_IMAGES_DIR, base);
        if (stat(backing, &st) != 0 || !S_ISREG(st.st_mode))
            die("base image not found");
        char *args[] = { "qemu-img", "create", "-f", "qcow2",
            "-b", backing, "-F", "qcow2", path, size_arg, NULL };
        if (run(QEMU_IMG_CMD, args) != 0)
            die("qemu-img create (qcow2 overlay) failed");
    } else {
        char *args[] = { "qemu-img", "create", "-f", "raw",
            path, size_arg, NULL };
        if (run(QEMU_IMG_CMD, args) != 0)
            die("qemu-img create failed");
    }
    printf("%s\n", path);
    return 0;
}

/* Like run(), but forces the child's *real* uid to root before exec. cdrtools
 * mkisofs drops privileges to the real uid when it detects it's setuid; our
 * seed dir is root-only (it holds the OIDC secret), so mkisofs must keep
 * ruid=0 to read it and write the ISO. euid is already 0 here (setuid bit). */
static int run_root(const char *path, char *const argv[])
{
    pid_t pid = fork();
    if (pid < 0)
        die("fork failed");
    if (pid == 0) {
        if (setreuid(0, 0) != 0)
            _exit(126);
        execv(path, argv);
        _exit(127);
    }
    int status;
    waitpid(pid, &status, 0);
    if (WIFEXITED(status))
        return WEXITSTATUS(status);
    return 1;
}

/* Slurp all of stdin into buf (NUL-terminated), up to cap-1 bytes.
 * A single read() can short-read on a pipe, so loop. */
static ssize_t slurp_stdin(char *buf, size_t cap)
{
    size_t total = 0;
    ssize_t n;
    while (total < cap - 1 &&
           (n = read(STDIN_FILENO, buf + total, cap - 1 - total)) > 0)
        total += (size_t)n;
    buf[total] = '\0';
    return (ssize_t)total;
}

/* vmseed <name> <hostname>: build a NoCloud "cidata" seed ISO for a VM.
 * user-data is read from stdin (it may carry the once-only OIDC secret);
 * meta-data is synthesized (instance-id + hostname). Output ISO lands at
 * VM_SEED_DIR/<name>.iso (root, 0600); do_vmstart auto-attaches it when it
 * exists. Re-running rebuilds it. Plan §2.11 step 3. */
static int do_vmseed(const char *name, const char *hostname)
{
    char dir[512], meta[600], user[600], iso[600];
    static char udata[MAX_USERDATA];
    ssize_t n;
    FILE *f;

    if (!valid_name(name)) die("invalid vm name");
    if (!valid_name(hostname)) die("invalid hostname");

    n = slurp_stdin(udata, sizeof(udata));
    if (n <= 0) die("empty user-data on stdin");

    mkdir(VM_SEED_DIR, 0700);
    chmod(VM_SEED_DIR, 0700);
    snprintf(dir, sizeof(dir), "%s/%s.d", VM_SEED_DIR, name);
    mkdir(dir, 0700);
    chmod(dir, 0700);

    snprintf(meta, sizeof(meta), "%s/meta-data", dir);
    f = fopen(meta, "w");
    if (!f) die("failed to write meta-data");
    fprintf(f, "instance-id: flynas-%s\nlocal-hostname: %s\n", name, hostname);
    fclose(f);
    chmod(meta, 0600);

    snprintf(user, sizeof(user), "%s/user-data", dir);
    f = fopen(user, "w");
    if (!f) die("failed to write user-data");
    fwrite(udata, 1, (size_t)n, f);
    fclose(f);
    chmod(user, 0600);

    snprintf(iso, sizeof(iso), "%s/%s.iso", VM_SEED_DIR, name);
    unlink(iso);
    struct stat st;
    if (stat(MKISOFS_CMD, &st) == 0) {
        char *args[] = { "mkisofs", "-quiet", "-output", iso,
            "-volid", "cidata", "-joliet", "-rock", dir, NULL };
        if (run_root(MKISOFS_CMD, args) != 0)
            die("mkisofs failed");
    } else {
        /* No cdrtools (the Pi's cross-built runtime): base makefs. ISO 9660
         * upper-cases the volume id to CIDATA, which cloud-init's NoCloud
         * also accepts; Rock Ridge keeps the user-data/meta-data names. */
        char *args[] = { "makefs", "-t", "cd9660",
            "-o", "rockridge,label=cidata", iso, dir, NULL };
        if (run_root(MAKEFS_CMD, args) != 0)
            die("makefs (cd9660) failed");
    }
    chmod(iso, 0600);
    printf("%s\n", iso);
    return 0;
}

/* Remove a VM's seed ISO + staging dir (best-effort; called from delete). */
static void vmseed_cleanup(const char *name)
{
    char iso[600], user[600], meta[600], dir[512];
    snprintf(iso, sizeof(iso), "%s/%s.iso", VM_SEED_DIR, name);
    snprintf(dir, sizeof(dir), "%s/%s.d", VM_SEED_DIR, name);
    snprintf(user, sizeof(user), "%s/user-data", dir);
    snprintf(meta, sizeof(meta), "%s/meta-data", dir);
    unlink(iso);
    unlink(user);
    unlink(meta);
    rmdir(dir);
}

/* vmstart <name> <cpus> <ram_mb> <imagepath> <tap> <mac|-> <iso|->:
 * load nvmm, bring up the tap, launch QEMU daemonized under NVMM
 * (aarch64: the `virt` machine with UEFI pflash, NVMM when loaded, else
 * TCG). */
static int do_vmstart(char *argv[])
{
    const char *name = argv[2], *cpus = argv[3], *ram = argv[4];
    const char *image = argv[5], *tap = argv[6], *mac = argv[7], *iso = argv[8];
    char sock[256], serial[256], pid[256];
    char drivebuf[600], netbuf[128], devbuf[128];
    char qmpbuf[300], serbuf[700], conlog[300];
    char seedpath[600], seeddrivebuf[640];
#if defined(__aarch64__)
    char efivars[600], codebuf[700], varsbuf[700], cdbuf[600];
    int use_nvmm;
#endif
    int knet = 0;   /* in-kernel virtio-net (aarch64 nvmm only) */
    int have_seed;
    struct stat st;

    if (!valid_name(name)) die("invalid vm name");
    if (!valid_uint(cpus, 1, 256)) die("invalid cpus");
    if (!valid_uint(ram, 64, 1048576)) die("invalid ram");
    if (!valid_vmpath(image) || stat(image, &st) != 0 || !S_ISREG(st.st_mode))
        die("invalid disk image");
    if (!valid_tap(tap)) die("invalid tap name");
    if (strcmp(mac, "-") != 0 && !valid_mac(mac)) die("invalid mac");
    if (strcmp(iso, "-") != 0 &&
        (!valid_vmpath(iso) || stat(iso, &st) != 0 || !S_ISREG(st.st_mode)))
        die("invalid iso path");

    /* Run dir setgid-flynas + umask 007 so QEMU's QMP/serial unix
     * sockets come out group-writable (mode 0770 root:flynas). nginx
     * (www, in flynas) needs *write* on the socket file to connect().
     *
     * 02770 gives no world access on purpose, so anything else that must read
     * a file in here has to be IN the flynas group — dnsmasq is, via
     * `group=flynas` in conf/dnsmasq.conf. Without that it drops to plain
     * `nobody`, cannot traverse this directory, and serves no reservations at
     * all while logging only a single "Permission denied" line. */
    mkdir(VM_RUN_DIR, 0770);
    {
        struct group *g = getgrnam("flynas");
        if (g) chown(VM_RUN_DIR, 0, g->gr_gid);
        chmod(VM_RUN_DIR, 02770);
    }
    umask(007);
    vm_paths(name, sock, serial, pid, sizeof(sock));

    /* Already running? */
    if (access(pid, F_OK) == 0) {
        FILE *pf = fopen(pid, "r");
        long oldpid = 0;
        if (pf) { if (fscanf(pf, "%ld", &oldpid) != 1) oldpid = 0; fclose(pf); }
        if (oldpid > 0 && kill((pid_t)oldpid, 0) == 0)
            die("vm already running");
    }

#if defined(__aarch64__)
    /* UEFI: read-only code + a per-VM writable vars copy (pflash 0/1) */
    if (stat(QEMU_EFI_CODE, &st) != 0 || !S_ISREG(st.st_mode))
        die("no UEFI firmware (" QEMU_EFI_CODE ")");
    vm_efivars_path(image, name, efivars, sizeof(efivars));
    vm_efivars_init(efivars);
    /* stat, not access(): the helper is setuid and the device is root's */
    use_nvmm = stat(NVMM_DEV, &st) == 0 && S_ISCHR(st.st_mode);
#else
    /* NVMM accelerator (idempotent; ignore "already loaded") */
    char *kld[] = { "kldload", "nvmm", NULL };
    run(KLDLOAD_CMD, kld);
#endif

    /* Bring up the tap (create may fail if it exists — tolerate) */
    char *tc[] = { "ifconfig", (char *)tap, "create", NULL };
    run(IFCONFIG_CMD, tc);
    char *tu[] = { "ifconfig", (char *)tap, "up", NULL };
    run(IFCONFIG_CMD, tu);

    /* Join the NAT bridge if it's been set up (else tap stays
     * standalone — VM runs but has no network). */
    if (iface_exists(VM_BRIDGE)) {
        char *addm[] = { "ifconfig", VM_BRIDGE, "addm", (char *)tap, NULL };
        run(IFCONFIG_CMD, addm);
    }

    /* discard=unmap: a guest fstrim frees qcow2 clusters for reuse, so
     * the image stops growing with deleted data (the app recipes run
     * fstrim weekly).  On a raw image QEMU cannot punch holes on
     * DragonFly and drops the request, which is harmless. */
#if defined(__aarch64__)
    /* An explicit device with a bootindex: the UEFI boot order then names
     * the disk (fw_cfg), whatever NICs come and go. With none, a VM whose
     * QEMU NIC went away (the in-kernel one below) stopped at the EFI
     * shell instead of booting its disk. The install CD keeps index 0. */
    snprintf(drivebuf, sizeof(drivebuf),
        "file=%s,format=%s,if=none,id=hd0,discard=unmap", image,
        is_qcow2(image) ? "qcow2" : "raw");
#else
    snprintf(drivebuf, sizeof(drivebuf),
        "file=%s,format=%s,if=virtio,discard=unmap", image,
        is_qcow2(image) ? "qcow2" : "raw");
#endif

    /* Auto-attach a NoCloud seed if one was built for this VM (cloud-init
     * reads the "cidata" label off this 2nd virtio disk on first boot). */
    snprintf(seedpath, sizeof(seedpath), "%s/%s.iso", VM_SEED_DIR, name);
    have_seed = (stat(seedpath, &st) == 0 && S_ISREG(st.st_mode));
    snprintf(netbuf, sizeof(netbuf),
        "tap,id=net0,ifname=%s,script=no,downscript=no", tap);
    /* rx_queue_size: the default 256 descriptors overflow under bursts
     * (a guest woken late drops them); 1024 tripled what a Pi 4 guest
     * took of a 1400 B flood (docs/hypervisor.md). */
    if (strcmp(mac, "-") == 0)
        snprintf(devbuf, sizeof(devbuf),
            "virtio-net-pci,netdev=net0,rx_queue_size=1024");
    else
        snprintf(devbuf, sizeof(devbuf),
            "virtio-net-pci,netdev=net0,rx_queue_size=1024,mac=%s", mac);
#if defined(__aarch64__)
    /* Under nvmm, the kernel's own virtio-net (nvmm_aarch64_vio.c) on the
     * tap when the loaded nvmm.ko has it: frames go between the guest's
     * rings and the tap in the vCPU thread, with checksum offload and TSO,
     * instead of through QEMU's userspace device (docs/hypervisor.md
     * §3.7). The guest sees a virtio-mmio NIC instead of a PCI one. */
    {
        u_long vio;
        size_t vl = sizeof(vio);

        knet = use_nvmm && strcmp(mac, "-") != 0 &&
            sysctlbyname("debug.nvmm_vio.notify", &vio, &vl, NULL, 0) == 0;
    }
    if (knet)
        snprintf(devbuf, sizeof(devbuf),
            "nvmm-vdev,id=vn0,dev=net,ifname=%s,mac=%s,slot=31", tap, mac);
#endif
    snprintf(qmpbuf, sizeof(qmpbuf), "unix:%s,server,nowait", sock);
    /* Serial is a socket chardev (unchanged socket path — the WebSocket
     * console in vms.lua still connects to <serial>) that ALSO tees the
     * guest's console to a persistent logfile, so cloud-init / provisioning
     * output survives when nobody is attached. logappend keeps first-boot
     * output across a later stop/start. */
    mkdir(VM_LOG_DIR, 0750);
    snprintf(conlog, sizeof(conlog), "%s/vm-%s.log", VM_LOG_DIR, name);
    snprintf(serbuf, sizeof(serbuf),
        "socket,id=console0,path=%s,server=on,wait=off,logfile=%s,logappend=on",
        serial, conlog);

    char *a[48];
    int n = 0;
#if defined(__aarch64__)
    a[n++] = "qemu-system-aarch64";
    a[n++] = "-cpu"; a[n++] = "cortex-a72";
    if (use_nvmm) {
        /* Stage A: QEMU's GICv2 model, the vCPU's IRQ line in HCR_EL2.VI */
        a[n++] = "-machine"; a[n++] = "virt,gic-version=2";
        a[n++] = "-accel"; a[n++] = "nvmm";
    } else {
        a[n++] = "-machine"; a[n++] = "virt";
        a[n++] = "-accel"; a[n++] = "tcg,thread=multi,tb-size=256";
    }
    snprintf(codebuf, sizeof(codebuf),
        "if=pflash,format=raw,unit=0,readonly=on,file=%s", QEMU_EFI_CODE);
    snprintf(varsbuf, sizeof(varsbuf),
        "if=pflash,format=raw,unit=1,file=%s", efivars);
    a[n++] = "-drive"; a[n++] = codebuf;
    a[n++] = "-drive"; a[n++] = varsbuf;
#else
    a[n++] = "qemu-system-x86_64";
    a[n++] = "-machine"; a[n++] = "type=q35,accel=nvmm";
#endif
    a[n++] = "-m"; a[n++] = (char *)ram;
    a[n++] = "-smp"; a[n++] = (char *)cpus;
    a[n++] = "-drive"; a[n++] = drivebuf;
#if defined(__aarch64__)
    a[n++] = "-device"; a[n++] = "virtio-blk-pci,drive=hd0,bootindex=1";
#endif
    if (have_seed) {
        snprintf(seeddrivebuf, sizeof(seeddrivebuf),
            "file=%s,format=raw,if=virtio", seedpath);
        a[n++] = "-drive"; a[n++] = seeddrivebuf;
    }
    if (knet) {
        /* -nic none: with no -netdev, QEMU would add its default user-mode
         * NIC, which becomes the guest's eth0 and takes its DHCP. */
        a[n++] = "-object"; a[n++] = devbuf;
        a[n++] = "-nic"; a[n++] = "none";
    } else {
        a[n++] = "-netdev"; a[n++] = netbuf;
        a[n++] = "-device"; a[n++] = devbuf;
    }
    if (strcmp(iso, "-") != 0) {
#if defined(__aarch64__)
        /* virt has no IDE: the CD sits on virtio-scsi. bootindex=0 is
         * -boot d's equivalent for the UEFI boot order (fw_cfg). */
        snprintf(cdbuf, sizeof(cdbuf),
            "if=none,id=cd0,media=cdrom,readonly=on,file=%s", iso);
        a[n++] = "-device"; a[n++] = "virtio-scsi-pci,id=scsi0";
        a[n++] = "-drive"; a[n++] = cdbuf;
        a[n++] = "-device"; a[n++] = "scsi-cd,drive=cd0,bootindex=0";
#else
        a[n++] = "-cdrom"; a[n++] = (char *)iso;
        a[n++] = "-boot"; a[n++] = "d";
#endif
    }
    a[n++] = "-qmp"; a[n++] = qmpbuf;
    a[n++] = "-chardev"; a[n++] = serbuf;
    a[n++] = "-serial"; a[n++] = "chardev:console0";
    a[n++] = "-vga"; a[n++] = "none";
    a[n++] = "-display"; a[n++] = "none";
    a[n++] = "-daemonize"; a[n++] = "-pidfile"; a[n++] = pid;
    a[n] = NULL;

    if (run(QEMU_CMD, a) != 0)
        die("qemu launch failed");

    /* QEMU creates the QMP/serial unix sockets 0750 regardless of
     * umask. Wait for them, then widen to 0770 so nginx (www, flynas
     * group) can connect() — connect needs write on the socket. */
    for (int i = 0; i < 30 && access(sock, F_OK) != 0; i++)
        usleep(100000);
    chmod(sock, 0770);
    chmod(serial, 0770);
    return 0;
}

/* vmstop <name> <tap>: force-stop a VM (graceful ACPI powerdown is
 * attempted by the API over QMP first) and tear down its tap/sockets. */
static int do_vmstop(const char *name, const char *tap)
{
    char sock[256], serial[256], pid[256];
    FILE *pf;
    long vmpid = 0;

    if (!valid_name(name)) die("invalid vm name");
    if (!valid_tap(tap)) die("invalid tap name");
    vm_paths(name, sock, serial, pid, sizeof(sock));

    pf = fopen(pid, "r");
    if (pf) {
        if (fscanf(pf, "%ld", &vmpid) != 1) vmpid = 0;
        fclose(pf);
    }
    if (vmpid > 0 && kill((pid_t)vmpid, 0) == 0) {
        kill((pid_t)vmpid, SIGTERM);
        for (int i = 0; i < 30 && kill((pid_t)vmpid, 0) == 0; i++)
            usleep(100000);          /* up to 3s for a clean exit */
        if (kill((pid_t)vmpid, 0) == 0)
            kill((pid_t)vmpid, SIGKILL);
    }

    char *td[] = { "ifconfig", (char *)tap, "destroy", NULL };
    run(IFCONFIG_CMD, td);
    unlink(sock);
    unlink(serial);
    unlink(pid);
    return 0;
}

/* Send QMP commands to a VM's monitor socket: greeting, capabilities,
 * then each of cmds[] (each waits for its reply line).  0 on success. */
static int qmp_send(const char *sockpath, const char *const cmds[])
{
    struct sockaddr_un sun;
    struct timeval tv = { 3, 0 };
    char buf[4096];
    int fd, i;

    if (strlen(sockpath) >= sizeof(sun.sun_path))
        return -1;
    fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0)
        return -1;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    memset(&sun, 0, sizeof(sun));
    sun.sun_family = AF_UNIX;
    strlcpy(sun.sun_path, sockpath, sizeof(sun.sun_path));
    if (connect(fd, (struct sockaddr *)&sun, sizeof(sun)) != 0) {
        close(fd);
        return -1;
    }
    /* greeting, then one reply per command; a reply is a line, and
     * QMP events (also lines) may come in between: read until the
     * reply carries "return" or "error" */
    if (read(fd, buf, sizeof(buf) - 1) <= 0) {
        close(fd);
        return -1;
    }
    const char *caps = "{\"execute\":\"qmp_capabilities\"}\r\n";
    for (i = -1; i == -1 || cmds[i] != NULL; i++) {
        const char *c = i < 0 ? caps : cmds[i];
        if (write(fd, c, strlen(c)) != (ssize_t)strlen(c)) {
            close(fd);
            return -1;
        }
        for (int tries = 0; tries < 10; tries++) {
            ssize_t n = read(fd, buf, sizeof(buf) - 1);
            if (n <= 0) {
                close(fd);
                return -1;
            }
            buf[n] = '\0';
            if (strstr(buf, "\"return\"") || strstr(buf, "\"error\""))
                break;
        }
    }
    close(fd);
    return 0;
}

/* vmshutdown <seconds>: power every running VM down cleanly — ACPI
 * powerdown over QMP (a paused guest is resumed first, it cannot see
 * the button otherwise), wait up to <seconds> for the QEMUs to exit,
 * then SIGTERM/SIGKILL what is left.  For host shutdown (rc.d/flvms);
 * vmstop alone is a power cut.  Leaves taps alone (the host is going
 * down) and the DB too (vm_autostart.lua corrects it at the next boot). */
#define MAX_SHUTDOWN_VMS 64
static int do_vmshutdown(const char *secs)
{
    char names[MAX_SHUTDOWN_VMS][MAX_NAME_LEN + 1];
    long pids[MAX_SHUTDOWN_VMS];
    int nvm = 0, left, i;
    long timeout;
    struct dirent *de;
    DIR *d;
    time_t t0;

    if (!valid_uint(secs, 0, 3600))
        die("invalid timeout");
    timeout = strtol(secs, NULL, 10);
    d = opendir(VM_RUN_DIR);
    if (!d)
        return 0;
    while ((de = readdir(d)) != NULL && nvm < MAX_SHUTDOWN_VMS) {
        size_t len = strlen(de->d_name);
        char name[MAX_NAME_LEN + 1], sock[256], serial[256], pid[256];
        FILE *pf;
        long p = 0;

        if (len < 8 || strncmp(de->d_name, "vm-", 3) != 0 ||
            strcmp(de->d_name + len - 4, ".pid") != 0 ||
            len - 7 > MAX_NAME_LEN)
            continue;
        memcpy(name, de->d_name + 3, len - 7);
        name[len - 7] = '\0';
        if (!valid_name(name))
            continue;
        vm_paths(name, sock, serial, pid, sizeof(sock));
        pf = fopen(pid, "r");
        if (pf) {
            if (fscanf(pf, "%ld", &p) != 1) p = 0;
            fclose(pf);
        }
        if (p <= 0 || kill((pid_t)p, 0) != 0)
            continue;
        const char *cmds[] = { "{\"execute\":\"cont\"}\r\n",
            "{\"execute\":\"system_powerdown\"}\r\n", NULL };
        if (qmp_send(sock, cmds) == 0)
            printf("vm %s: powerdown sent\n", name);
        else
            printf("vm %s: QMP unreachable\n", name);
        fflush(stdout);
        strlcpy(names[nvm], name, sizeof(names[0]));
        pids[nvm++] = p;
    }
    closedir(d);

    t0 = time(NULL);
    for (;;) {
        left = 0;
        for (i = 0; i < nvm; i++)
            if (pids[i] > 0 && kill((pid_t)pids[i], 0) == 0)
                left++;
        if (left == 0 || time(NULL) - t0 >= timeout)
            break;
        usleep(250000);
    }
    for (i = 0; i < nvm; i++) {
        char sock[256], serial[256], pid[256];
        int forced = 0;

        if (kill((pid_t)pids[i], 0) == 0) {
            forced = 1;
            kill((pid_t)pids[i], SIGTERM);
            for (int j = 0; j < 30 && kill((pid_t)pids[i], 0) == 0; j++)
                usleep(100000);
            if (kill((pid_t)pids[i], 0) == 0)
                kill((pid_t)pids[i], SIGKILL);
        }
        printf("vm %s: %s after %ld s\n", names[i],
            forced ? "forced off" : "powered off", (long)(time(NULL) - t0));
        syslog(forced ? LOG_WARNING : LOG_NOTICE, "vmshutdown: %s %s",
            names[i], forced ? "did not power off in time; killed" :
            "powered off");
        vm_paths(names[i], sock, serial, pid, sizeof(sock));
        unlink(sock);
        unlink(serial);
        unlink(pid);
    }
    return 0;
}

/* vmdelete <name> <volume|->: remove the disk image (VM must be stopped) */
static int do_vmdelete(const char *name, const char *volume)
{
    char path[512], pid[256], sock[256], serial[256];

    if (!valid_name(name)) die("invalid vm name");
    vm_paths(name, sock, serial, pid, sizeof(sock));
    if (access(pid, F_OK) == 0) {
        FILE *pf = fopen(pid, "r");
        long vmpid = 0;
        if (pf) { if (fscanf(pf, "%ld", &vmpid) != 1) vmpid = 0; fclose(pf); }
        if (vmpid > 0 && kill((pid_t)vmpid, 0) == 0)
            die("vm is running");
    }
    vm_image_path(name, volume, path, sizeof(path));
    if (access(path, F_OK) == 0 && unlink(path) != 0)
        die("failed to remove disk image");
    {
        char vars[600];
        vm_efivars_path(path, name, vars, sizeof(vars));
        unlink(vars);   /* aarch64 UEFI vars; absent on x86 */
    }
    vmseed_cleanup(name);
    /* Sweep the persistent console log (kept across stop/start, but the VM
     * is gone now). Reuse path[] — the disk image is already unlinked. */
    snprintf(path, sizeof(path), "%s/vm-%s.log", VM_LOG_DIR, name);
    unlink(path);
    return 0;
}

/* ---- VM NAT network (internal bridge + pf NAT) --------------- */
/* flynas0 is a host-internal bridge; the host is the guests' gateway
 * at 10.77.0.1/24, pf NATs them out the uplink, and (being on the
 * same subnet) the host can probe guests directly for monitoring.
 * This does NOT touch the management interface. */

#define VM_GW_CIDR "10.77.0.1/24"
#define VM_SUBNET "10.77.0.0/24"
#define PFCTL_CMD "/usr/sbin/pfctl"
#define SYSCTL_CMD "/sbin/sysctl"
#define PF_CONF VM_RUN_DIR "/pf.conf"
#define DNSMASQ_CMD "/usr/local/sbin/dnsmasq"
#define DNSMASQ_CONF "/usr/local/flynas/conf/dnsmasq.conf"
#define DHCP_HOSTS VM_RUN_DIR "/dhcp-hosts"
#define DNSMASQ_PID VM_RUN_DIR "/dnsmasq.pid"
/* Must match dhcp-leasefile in conf/dnsmasq.conf. */
#define DNSMASQ_LEASES VM_RUN_DIR "/dnsmasq.leases"
#define PF_FWD_SPEC VM_RUN_DIR "/fwd-spec"
#define PF_FWD_ANCHOR "flynas-fwd"
#define VM_NET_PREFIX "10.77.0."

/* Read a pid from a file; 0 if absent/unreadable. */
static long read_pidfile(const char *path)
{
    FILE *f = fopen(path, "r");
    long pid = 0;
    if (f) {
        if (fscanf(f, "%ld", &pid) != 1) pid = 0;
        fclose(f);
    }
    return pid;
}

static void start_dnsmasq(void)
{
    long pid = read_pidfile(DNSMASQ_PID);
    if (pid > 0 && kill((pid_t)pid, 0) == 0)
        return;   /* already running */
    /*
     * The hostsfile must exist before dnsmasq starts, and the API (www,
     * group flynas) rewrites it (vmnet.sync_dhcp): group-writable, or
     * after a reboot with the NAT network on (the bridge comes up before
     * any API write, /var/run is empty) no guest ever gets a reservation.
     * The directory is setgid flynas, so the group is right already.
     */
    int hfd = open(DHCP_HOSTS, O_WRONLY | O_CREAT, 0664);
    if (hfd >= 0) {
        fchmod(hfd, 0664);
        close(hfd);
    }
    char *args[] = { "dnsmasq", "-C", DNSMASQ_CONF, NULL };
    run(DNSMASQ_CMD, args);   /* dnsmasq daemonizes itself */
}

static void stop_dnsmasq(void)
{
    long pid = read_pidfile(DNSMASQ_PID);
    if (pid > 0 && kill((pid_t)pid, 0) == 0)
        kill((pid_t)pid, SIGTERM);
    unlink(DNSMASQ_PID);
}

static int iface_exists(const char *name)
{
    char *args[] = { "ifconfig", (char *)name, NULL };
    return run(IFCONFIG_CMD, args) == 0;
}

/* netbridge up <uplink>: ensure flynas0, forwarding, and pf NAT */
static int do_netbridge_up(const char *uplink)
{
    FILE *f;

    if (!valid_iface(uplink))
        die("invalid uplink interface");

    char *kld_bridge[] = { "kldload", "if_bridge", NULL };
    run(KLDLOAD_CMD, kld_bridge);
    char *kld_pf[] = { "kldload", "pf", NULL };
    run(KLDLOAD_CMD, kld_pf);

    if (!iface_exists(VM_BRIDGE)) {
        char *mk[] = { "ifconfig", "bridge", "create", "name", VM_BRIDGE, NULL };
        if (run(IFCONFIG_CMD, mk) != 0)
            die("failed to create " VM_BRIDGE);
    }
    char *ip[] = { "ifconfig", VM_BRIDGE, "inet", VM_GW_CIDR, "alias", NULL };
    run(IFCONFIG_CMD, ip);   /* alias: idempotent if already set */
    char *up[] = { "ifconfig", VM_BRIDGE, "up", NULL };
    run(IFCONFIG_CMD, up);

    char *fwd[] = { "sysctl", "net.inet.ip.forwarding=1", NULL };
    if (run(SYSCTL_CMD, fwd) != 0)
        die("failed to enable ip forwarding");

    /* Permissive ruleset (pass all = no filtering, just NAT + a
     * port-forward anchor) so enabling pf can't lock out management. */
    mkdir(VM_RUN_DIR, 0770);
    f = fopen(PF_CONF, "w");
    if (!f)
        die("cannot write pf.conf");
    fprintf(f,
        "ext_if = \"%s\"\n"
        "nat on $ext_if from %s to any -> ($ext_if)\n"
        "rdr-anchor \"flynas-fwd\"\n"
        "pass all\n",
        uplink, VM_SUBNET);
    fclose(f);

    char *en[] = { "pfctl", "-e", NULL };
    run(PFCTL_CMD, en);      /* ignore "already enabled" */
    char *load[] = { "pfctl", "-f", PF_CONF, NULL };
    if (run(PFCTL_CMD, load) != 0)
        die("pfctl -f failed");

    start_dnsmasq();
    return 0;
}

/* dhcpreload: SIGHUP dnsmasq so it re-reads the reservations file */
static int do_dhcpreload(void)
{
    long pid = read_pidfile(DNSMASQ_PID);
    if (pid > 0 && kill((pid_t)pid, 0) == 0)
        kill((pid_t)pid, SIGHUP);
    return 0;
}

/* Is this MAC still reserved in DHCP_HOSTS? Lines are "mac,ip,name". */
static int mac_is_reserved(const char *mac)
{
    FILE *f = fopen(DHCP_HOSTS, "r");
    char line[256];
    int found = 0;

    if (!f)
        return 0;
    while (!found && fgets(line, sizeof(line), f)) {
        char *comma = strchr(line, ',');
        if (!comma)
            continue;
        *comma = '\0';
        if (strcasecmp(line, mac) == 0)
            found = 1;
    }
    fclose(f);
    return found;
}

/* dhcpprune: drop leases whose MAC is no longer reserved, then restart.
 *
 * SIGHUP makes dnsmasq re-read the reservations file but NOT the lease file,
 * and a lease outlives the reservation that produced it. That matters when a
 * VM's MAC changes underneath a live lease: the address stays checked out to
 * the old MAC for the rest of the lease, the guest comes back on its new one,
 * finds its reserved address taken and gets nothing at all. So the file has to
 * be edited and dnsmasq bounced — and edited while it is down, because dnsmasq
 * rewrites the file itself and would overwrite us.
 *
 * Leases are rewritten in place rather than deleted wholesale so that guests
 * whose reservation did not change keep theirs and do not have to re-DHCP.
 */
static int do_dhcpprune(void)
{
    FILE *in, *out;
    char line[512], tmp[sizeof(DNSMASQ_LEASES) + 8];
    long pid;
    int dropped = 0;

    if (access(DNSMASQ_LEASES, F_OK) != 0)
        return 0;               /* nothing has ever leased; nothing to do */

    pid = read_pidfile(DNSMASQ_PID);
    if (pid > 0 && kill((pid_t)pid, 0) == 0) {
        kill((pid_t)pid, SIGTERM);
        /* Give it a moment to write out and exit before we touch the file. */
        for (int i = 0; i < 50 && kill((pid_t)pid, 0) == 0; i++)
            usleep(100000);
    }
    unlink(DNSMASQ_PID);

    snprintf(tmp, sizeof(tmp), "%s.new", DNSMASQ_LEASES);
    in = fopen(DNSMASQ_LEASES, "r");
    if (!in) {
        start_dnsmasq();
        return 0;
    }
    out = fopen(tmp, "w");
    if (!out) {
        fclose(in);
        start_dnsmasq();
        die("dhcpprune: cannot write the new lease file");
    }
    /* "<expiry> <mac> <ip> <name> <clientid>" — keep the line if its MAC is
     * still reserved. A malformed line is kept: dropping a lease we cannot
     * parse would be a worse failure than leaving it. */
    while (fgets(line, sizeof(line), in)) {
        char copy[512], *mac;
        snprintf(copy, sizeof(copy), "%s", line);
        strtok(copy, " ");                  /* expiry */
        mac = strtok(NULL, " ");
        if (mac && !mac_is_reserved(mac)) {
            dropped++;
            continue;
        }
        fputs(line, out);
    }
    fclose(in);
    fclose(out);

    if (rename(tmp, DNSMASQ_LEASES) != 0) {
        unlink(tmp);
        start_dnsmasq();
        die("dhcpprune: cannot replace the lease file");
    }
    /* We rewrote it as root; dnsmasq comes back as nobody:flynas and has to
     * keep writing it, so hand the group write access back. */
    {
        struct group *g = getgrnam("flynas");
        if (g) chown(DNSMASQ_LEASES, 0, g->gr_gid);
        chmod(DNSMASQ_LEASES, 0664);
    }
    fprintf(stderr, "dhcpprune: dropped %d unreserved lease(s)\n", dropped);

    start_dnsmasq();
    return 0;
}

/* pffwd <uplink>: rebuild the flynas-fwd rdr anchor from PF_FWD_SPEC,
 * a www-written CSV of "proto,hostport,guestip,guestport" lines. Each
 * field is validated here (www must not inject raw pf rules). */
static int do_pffwd(const char *uplink)
{
    FILE *in, *out;
    char line[256];
    char tmp[] = VM_RUN_DIR "/fwd.rules";

    if (!valid_iface(uplink))
        die("invalid uplink");

    out = fopen(tmp, "w");
    if (!out)
        die("cannot write rules file");

    in = fopen(PF_FWD_SPEC, "r");
    if (in) {
        while (fgets(line, sizeof(line), in)) {
            char proto[8], gip[32];
            int hport, gport;
            line[strcspn(line, "\n")] = '\0';
            if (line[0] == '\0')
                continue;
            if (sscanf(line, "%7[a-z],%d,%31[0-9.],%d",
                       proto, &hport, gip, &gport) != 4) {
                fclose(in); fclose(out);
                die("malformed forward spec");
            }
            if (strcmp(proto, "tcp") != 0 && strcmp(proto, "udp") != 0) {
                fclose(in); fclose(out);
                die("forward proto must be tcp or udp");
            }
            if (hport < 1 || hport > 65535 || gport < 1 || gport > 65535) {
                fclose(in); fclose(out);
                die("forward port out of range");
            }
            if (strncmp(gip, VM_NET_PREFIX, strlen(VM_NET_PREFIX)) != 0 ||
                !valid_ipv4(gip)) {
                fclose(in); fclose(out);
                die("forward target must be a 10.77.0.x address");
            }
            fprintf(out,
                "rdr pass on %s inet proto %s to port %d -> %s port %d\n",
                uplink, proto, hport, gip, gport);
        }
        fclose(in);
    }
    fclose(out);

    /* Load (or clear) the anchor. -f on an empty file flushes it. */
    char *args[] = { "pfctl", "-a", PF_FWD_ANCHOR, "-f", tmp, NULL };
    if (run(PFCTL_CMD, args) != 0)
        die("pfctl anchor load failed");
    return 0;
}

/* netbridge down: tear the NAT network down */
static int do_netbridge_down(void)
{
    stop_dnsmasq();
    char *dis[] = { "pfctl", "-d", NULL };
    run(PFCTL_CMD, dis);
    if (iface_exists(VM_BRIDGE)) {
        char *rm[] = { "ifconfig", VM_BRIDGE, "destroy", NULL };
        run(IFCONFIG_CMD, rm);
    }
    char *fwd[] = { "sysctl", "net.inet.ip.forwarding=0", NULL };
    run(SYSCTL_CMD, fwd);
    return 0;
}

/*
 * Encrypted array (flcrypt).  Both go through the rc.d script so the
 * boot path and the unlock page share one implementation; "one..." works
 * whether or not flcrypt_enable is set.  cryptunlock passes stdin (the
 * passphrase, one line) through to "flcrypt open -P -" and logs each
 * attempt with the caller's exit code: 0 unlocked, 2 wrong passphrase,
 * 3 too few members opened.
 */
static int do_cryptstatus(void)
{
    struct stat st;
    if (stat(FLCRYPT_RC, &st) != 0) {
        printf("state=unavailable\n");
        return 0;
    }
    char *argv[] = { "flcrypt", "onestatus", NULL };
    return run_root(FLCRYPT_RC, argv);
}

static int do_cryptunlock(const char *who)
{
    char *argv[] = { "flcrypt", "oneunlock", NULL };
    int rc;

    if (who != NULL && !valid_name(who))
        die("invalid user name");
    rc = run_root(FLCRYPT_RC, argv);
    openlog("flynas", LOG_PID, LOG_AUTH);
    syslog(rc == 0 ? LOG_NOTICE : LOG_WARNING,
        "storage unlock by %s: %s", who ? who : "?",
        rc == 0 ? "unlocked" : rc == 2 ? "wrong passphrase" :
        rc == 3 ? "too few members opened" : "failed");
    closelog();
    return rc;
}

/* Run a command as root with INPUT on its stdin; its stdout and stderr
 * go to OUT (truncated to outsz-1, NUL-terminated).  The input goes
 * through a pipe, never a command line.  Returns the exit status. */
static int run_input(const char *path, char *const argv[], const char *input,
                     char *out, size_t outsz)
{
    int in[2], op[2];
    size_t used = 0;
    ssize_t n;
    pid_t pid;
    int status;

    if (pipe(in) != 0 || pipe(op) != 0)
        die("pipe failed");
    pid = fork();
    if (pid < 0)
        die("fork failed");
    if (pid == 0) {
        dup2(in[0], STDIN_FILENO);
        dup2(op[1], STDOUT_FILENO);
        dup2(op[1], STDERR_FILENO);
        close(in[0]); close(in[1]); close(op[0]); close(op[1]);
        if (setreuid(0, 0) != 0)
            _exit(126);
        execv(path, argv);
        _exit(127);
    }
    close(in[0]);
    close(op[1]);
    signal(SIGPIPE, SIG_IGN);
    if (input != NULL)
        (void)!write(in[1], input, strlen(input));   /* a line: fits a pipe */
    close(in[1]);
    char sink[512];
    for (;;) {
        if (used + 1 < outsz)
            n = read(op[0], out + used, outsz - 1 - used);
        else
            n = read(op[0], sink, sizeof(sink));
        if (n <= 0)
            break;
        if (used + 1 < outsz)
            used += (size_t)n;
    }
    out[used] = '\0';
    close(op[0]);
    waitpid(pid, &status, 0);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}

/* Is an encrypted array configured?  (one per box: rc.d/flcrypt has
 * one set of members and one mapping prefix) */
static int crypt_conf_get(const char *key, char *val, size_t valsz)
{
    static const char *const files[] = { FLCRYPT_CONF, RCCONF_PATH };
    char line[2048];
    size_t klen = strlen(key);
    int found = 0;

    val[0] = '\0';
    for (int i = 0; i < 2 && !found; i++) {
        FILE *f = fopen(files[i], "r");
        if (!f)
            continue;
        while (fgets(line, sizeof(line), f)) {
            char *p = line, *e;
            while (*p == ' ' || *p == '\t')
                p++;
            if (strncmp(p, key, klen) != 0 || p[klen] != '=')
                continue;
            p += klen + 1;
            if (*p == '"' || *p == '\'')
                p++;
            snprintf(val, valsz, "%s", p);
            e = val + strcspn(val, "\"'\n");
            *e = '\0';
            found = 1;
        }
        fclose(f);
    }
    return found && val[0] != '\0';
}

/*
 * cryptcreate <label> <disk,...>   (passphrase on stdin, one line)
 *
 * An encrypted RAID6 volume (docs/encryption.md §9.1 of hammer2-raid6):
 * flcrypt format (with a recovery key) on each disk, open them as
 * /dev/mapper/h2c0..., newfs_hammer2 -R 6 on the mappings, mount on
 * /data/<label>, and point rc.d/flcrypt at the disks (by /dev/serno
 * path) with flcrypt_mount="<label> /data/<label>": at boot it opens
 * them with a keyfile or the console, or leaves them locked for the
 * unlock card.  No fstab line: nothing but flcrypt can mount it.
 *
 * Cipher: Adiantum (xchacha12,aes-adiantum-plain64, 4 KB sectors) when
 * the kernel's dm_target_crypt has it (the FlyNAS kernel, which also
 * has kern.dm_crypt), else AES-XTS with 512-byte sectors (a stock
 * kernel, e.g. the h2dev VM).
 *
 * Prints "mountpoint <path>", "cipher <name>" and "recovery <key>": the
 * recovery key is shown to the admin once and never stored.
 */
static int do_cryptcreate(const char *label, const char *disklist)
{
    char disks[MAX_VOL_DISKS][32], devs[MAX_VOL_DISKS][MAXPATHLEN];
    char maps[MAX_VOL_DISKS][32];
    char mountpoint[256], special[MAXPATHLEN * 2], devlist[MAXPATHLEN * 2];
    char conf[MAXPATHLEN * 3], *out;
    char *argv[MAX_VOL_DISKS + 16];
    static char pass[1100];
    int count, i, a, rc, adiantum;
    const size_t outsz = 16384;
    ssize_t plen;

    count = parse_disks(disklist, disks);
    if (count < 4)
        die("an encrypted volume is RAID6: it needs at least 4 disks");
    if (crypt_conf_get("flcrypt_devices", conf, sizeof(conf)))
        die("an encrypted volume already exists (one per box)");
    for (i = 0; i < count; i++) {
        if (disk_in_use(disks[i])) {
            fprintf(stderr, "flynas-helper: disk %s is in use\n", disks[i]);
            exit(1);
        }
    }
    snprintf(mountpoint, sizeof(mountpoint), "%s/%s", DATA_ROOT, label);
    if (fstab_has_mountpoint(mountpoint))
        die("volume already exists");
    struct statfs sfs;
    if (statfs(mountpoint, &sfs) == 0 && strcmp(sfs.f_mntonname, mountpoint) == 0)
        die("something is already mounted there");
    if (access("/dev/mapper/h2c0", F_OK) == 0)
        die("flcrypt mappings are already open");

    /* the passphrase: one line, 16..1024 bytes */
    mlock(pass, sizeof(pass));
    plen = slurp_stdin(pass, sizeof(pass));
    if (plen > 0 && pass[plen - 1] == '\n')
        pass[--plen] = '\0';
    if (plen < 16 || plen > 1024 || strchr(pass, '\n') || strchr(pass, '\r') ||
        strlen(pass) != (size_t)plen) {
        explicit_bzero(pass, sizeof(pass));
        die("the passphrase must be one line of 16 to 1024 characters");
    }
    strlcat(pass, "\n", sizeof(pass));

    out = malloc(outsz);
    if (!out)
        die("out of memory");

    /* The kernel's ciphers: dm_target_crypt is a module */
    if (kldfind("dm_target_crypt") < 0 && modfind("dm_target_crypt") < 0)
        (void)kldload("dm_target_crypt");
    size_t vl = sizeof(int);
    int workers;
    adiantum = sysctlbyname("kern.dm_crypt.workers", &workers, &vl, NULL, 0) == 0;

    devlist[0] = '\0';
    for (i = 0; i < count; i++) {
        disk_stable_path(disks[i], devs[i], sizeof(devs[i]));
        if (i)
            strlcat(devlist, " ", sizeof(devlist));
        strlcat(devlist, devs[i], sizeof(devlist));
    }

    openlog("flynas", LOG_PID, LOG_AUTH);

    /* format: -f because the disks are known free (an old header from a
     * removed array may still be there); -r adds the recovery key */
    a = 0;
    argv[a++] = "flcrypt"; argv[a++] = "format"; argv[a++] = "-f"; argv[a++] = "-r";
    argv[a++] = "-L"; argv[a++] = (char *)label;
    if (!adiantum) {
        argv[a++] = "-c"; argv[a++] = "aes-xts-plain64";
        argv[a++] = "-s"; argv[a++] = "512";
    }
    argv[a++] = "-P"; argv[a++] = "-";
    for (i = 0; i < count; i++)
        argv[a++] = devs[i];
    argv[a] = NULL;
    rc = run_input(FLCRYPT_CMD, argv, pass, out, outsz);
    if (rc != 0) {
        explicit_bzero(pass, sizeof(pass));
        fprintf(stderr, "flynas-helper: flcrypt format failed: %s\n", out);
        exit(1);
    }
    /* "Recovery key ...:\n\n    XXXX-...\n" */
    char recovery[64] = "";
    char *rk = strstr(out, "\nRecovery key");
    if (rk && (rk = strstr(rk, "\n    ")) != NULL) {
        rk += 5;
        size_t rl = strcspn(rk, "\n");
        if (rl < sizeof(recovery))
            memcpy(recovery, rk, rl), recovery[rl] = '\0';
    }
    explicit_bzero(out, outsz);
    if (recovery[0] == '\0') {
        explicit_bzero(pass, sizeof(pass));
        die("flcrypt format printed no recovery key");
    }

    /* open */
    a = 0;
    argv[a++] = "flcrypt"; argv[a++] = "open"; argv[a++] = "-P"; argv[a++] = "-";
    for (i = 0; i < count; i++)
        argv[a++] = devs[i];
    argv[a] = NULL;
    rc = run_input(FLCRYPT_CMD, argv, pass, out, outsz);
    explicit_bzero(pass, sizeof(pass));
    if (rc != 0) {
        char *cl[] = { "flcrypt", "close", "-a", NULL };
        run_input(FLCRYPT_CMD, cl, NULL, out + 8192, 8192);
        fprintf(stderr, "flynas-helper: flcrypt open failed: %s\n", out);
        exit(1);
    }

    /* newfs_hammer2 -R 6 -L label /dev/mapper/h2c0 ... */
    a = 0;
    argv[a++] = "newfs_hammer2"; argv[a++] = "-R"; argv[a++] = "6";
    argv[a++] = "-L"; argv[a++] = (char *)label;
    special[0] = '\0';
    for (i = 0; i < count; i++) {
        snprintf(maps[i], sizeof(maps[i]), "/dev/mapper/h2c%d", i);
        argv[a++] = maps[i];
        if (i)
            strlcat(special, ":", sizeof(special));
        strlcat(special, maps[i], sizeof(special));
    }
    argv[a] = NULL;
    strlcat(special, "@", sizeof(special));
    strlcat(special, label, sizeof(special));
    rc = run_input(NEWFS_HAMMER2_CMD, argv, NULL, out, outsz);
    if (rc == 0) {
        mkdir(DATA_ROOT, 0755);
        mkdir(mountpoint, 0755);
        char *mnt[] = { "mount_hammer2", special, mountpoint, NULL };
        rc = run_input(MOUNT_HAMMER2_CMD, mnt, NULL, out, outsz);
    }
    if (rc != 0) {
        char *cl[] = { "flcrypt", "close", "-a", NULL };
        char junk[256];
        run_input(FLCRYPT_CMD, cl, NULL, junk, sizeof(junk));
        fprintf(stderr, "flynas-helper: creating the file system failed: %s\n", out);
        exit(1);
    }

    /* rc.d/flcrypt's config, atomically */
    char tmppath[] = FLCRYPT_CONF ".flynas.tmp";
    FILE *f;
    mkdir("/etc/rc.conf.d", 0755);
    f = fopen(tmppath, "w");
    if (!f)
        die("cannot write " FLCRYPT_CONF);
    fprintf(f, "# written by flynas-helper cryptcreate: the encrypted volume %s\n"
               "flcrypt_devices=\"%s\"\n"
               "flcrypt_mount=\"%s %s\"\n", label, devlist, label, mountpoint);
    if (fflush(f) != 0 || fsync(fileno(f)) != 0 || fclose(f) != 0 ||
        chmod(tmppath, 0644) != 0 || rename(tmppath, FLCRYPT_CONF) != 0)
        die("cannot write " FLCRYPT_CONF);
    fsync_dir("/etc/rc.conf.d");
    rcconf_set("flcrypt_enable", "YES");

    syslog(LOG_NOTICE, "encrypted volume %s created on %s (%s)", label, devlist,
        adiantum ? "adiantum" : "aes-xts");
    closelog();
    printf("mountpoint %s\ncipher %s\nrecovery %s\n", mountpoint,
        adiantum ? "xchacha12,aes-adiantum-plain64" : "aes-xts-plain64", recovery);
    explicit_bzero(recovery, sizeof(recovery));
    free(out);
    return 0;
}

/* The encrypted volume's label (from flcrypt_mount), or 0 */
static int crypt_label(char *label, size_t sz, char *mp, size_t mpsz)
{
    char v[512];
    if (!crypt_conf_get("flcrypt_mount", v, sizeof(v)))
        return 0;
    const char *sp = strchr(v, ' ');
    if (sp == NULL || (size_t)(sp - v) >= sz)
        return 0;
    snprintf(label, sz, "%.*s", (int)(sp - v), v);
    snprintf(mp, mpsz, "%s", sp + 1);
    return 1;
}

/* voldestroy of the encrypted volume: unmount, close the mappings and
 * drop rc.d/flcrypt's config.  The headers stay (like an unencrypted
 * volume's data); a later create formats over them. */
static int cryptdestroy(const char *mountpoint)
{
    char junk[1024];
    struct statfs sb;
    char *um[] = { "umount", (char *)mountpoint, NULL };

    if (statfs(mountpoint, &sb) == 0 && strcmp(sb.f_mntonname, mountpoint) == 0) {
        run(UMOUNT_CMD, um);
        if (statfs(mountpoint, &sb) == 0 &&
            strcmp(sb.f_mntonname, mountpoint) == 0)
            die("umount failed (volume busy?)");
    }
    char *cl[] = { "flcrypt", "close", "-a", NULL };
    if (run_input(FLCRYPT_CMD, cl, NULL, junk, sizeof(junk)) != 0 &&
        access("/dev/mapper/h2c0", F_OK) == 0) {
        fprintf(stderr, "flynas-helper: flcrypt close failed: %s\n", junk);
        exit(1);
    }
    if (unlink(FLCRYPT_CONF) != 0 && errno != ENOENT)
        die("cannot remove " FLCRYPT_CONF);
    fsync_dir("/etc/rc.conf.d");
    rcconf_set("flcrypt_enable", NULL);
    rcconf_set("flcrypt_devices", NULL);
    rcconf_set("flcrypt_mount", NULL);
    rmdir(mountpoint);
    openlog("flynas", LOG_PID, LOG_AUTH);
    syslog(LOG_NOTICE, "encrypted volume on %s removed", mountpoint);
    closelog();
    return 0;
}

int main(int argc, char *argv[])
{
    int rc;

    if (argc < 2)
        die("usage: flynas-helper <command> [args...]");

    /* Ensure we're running as root (setuid should handle this) */
    if (geteuid() != 0)
        die("must be run as root (setuid)");

    /* Clear environment for safety */
    clearenv();
    setenv("PATH", "/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin", 1);

    /* Drop inherited descriptors (nginx listen sockets!) so daemons
     * spawned below (dhclient, dntpd, backup-sync.sh) can't hold
     * ports 80/443 open after an nginx restart */
    closefrom(3);

    const char *cmd = argv[1];

    if (strcmp(cmd, "useradd") == 0) {
        if (argc != 4)
            die("usage: flynas-helper useradd <username> <shell>");
        if (!valid_name(argv[2]))
            die("invalid username");
        if (!valid_shell(argv[3]))
            die("invalid shell");
        char *args[] = { "pw", "useradd", argv[2], "-m", "-s", argv[3], NULL };
        rc = run(PW_CMD, args);

    } else if (strcmp(cmd, "userdel") == 0) {
        if (argc != 3)
            die("usage: flynas-helper userdel <username>");
        if (!valid_name(argv[2]))
            die("invalid username");
        char *args[] = { "pw", "userdel", argv[2], "-r", NULL };
        rc = run(PW_CMD, args);

    } else if (strcmp(cmd, "usermod") == 0) {
        if (argc != 5)
            die("usage: flynas-helper usermod <username> shell|groups <value>");
        if (!valid_name(argv[2]))
            die("invalid username");

        if (strcmp(argv[3], "shell") == 0) {
            if (!valid_shell(argv[4]))
                die("invalid shell");
            char *args[] = { "pw", "usermod", argv[2], "-s", argv[4], NULL };
            rc = run(PW_CMD, args);
        } else if (strcmp(argv[3], "groups") == 0) {
            if (!valid_name_list(argv[4]))
                die("invalid group list");
            char *args[] = { "pw", "usermod", argv[2], "-G", argv[4], NULL };
            rc = run(PW_CMD, args);
        } else {
            die("usermod: unknown subcommand (use shell or groups)");
        }

    } else if (strcmp(cmd, "passwd") == 0) {
        if (argc != 3)
            die("usage: flynas-helper passwd <username>");
        if (!valid_name(argv[2]))
            die("invalid username");
        rc = do_passwd(argv[2]);

    } else if (strcmp(cmd, "groupadd") == 0) {
        if (argc != 3)
            die("usage: flynas-helper groupadd <name>");
        if (!valid_name(argv[2]))
            die("invalid group name");
        char *args[] = { "pw", "groupadd", argv[2], NULL };
        rc = run(PW_CMD, args);

    } else if (strcmp(cmd, "groupdel") == 0) {
        if (argc != 3)
            die("usage: flynas-helper groupdel <name>");
        if (!valid_name(argv[2]))
            die("invalid group name");
        char *args[] = { "pw", "groupdel", argv[2], NULL };
        rc = run(PW_CMD, args);

    } else if (strcmp(cmd, "groupmod") == 0) {
        if (argc != 4)
            die("usage: flynas-helper groupmod <oldname> <newname>");
        if (!valid_name(argv[2]))
            die("invalid old group name");
        if (!valid_name(argv[3]))
            die("invalid new group name");
        char *args[] = { "pw", "groupmod", argv[2], "-n", argv[3], NULL };
        rc = run(PW_CMD, args);

    } else if (strcmp(cmd, "groupmembers") == 0) {
        if (argc != 4)
            die("usage: flynas-helper groupmembers <name> <user1,user2,...>");
        if (!valid_name(argv[2]))
            die("invalid group name");
        if (!valid_name_list(argv[3]))
            die("invalid member list");
        char *args[] = { "pw", "groupmod", argv[2], "-M", argv[3], NULL };
        rc = run(PW_CMD, args);

    } else if (strcmp(cmd, "sshkeys") == 0) {
        if (argc != 4)
            die("usage: flynas-helper sshkeys <username> write|remove");
        if (!valid_name(argv[2]))
            die("invalid username");
        if (strcmp(argv[3], "write") == 0) {
            rc = do_sshkeys_write(argv[2]);
        } else if (strcmp(argv[3], "remove") == 0) {
            rc = do_sshkeys_remove(argv[2]);
        } else {
            die("sshkeys: unknown subcommand (use write or remove)");
        }

    } else if (strcmp(cmd, "smart") == 0) {
        /* Read-only SMART info+health; -d sat works around ahci bug #1412 */
        if (argc != 3)
            die("usage: flynas-helper smart <disk>");
        if (!valid_disk(argv[2]))
            die("invalid disk name");
        char dev[64];
        snprintf(dev, sizeof(dev), "/dev/%s", argv[2]);
        char *args[] = { "smartctl", "-d", "sat", "-i", "-H", dev, NULL };
        rc = run(SMARTCTL_CMD, args);

    } else if (strcmp(cmd, "diskinfo") == 0) {
        /*
         * Read-only size: "/dev/da0: <bytes> bytes <n> blksize", from the
         * disk layer (DIOCGPART).  Not fdisk -s: that rounds to BIOS
         * cylinders, and fdisk is only built on x86_64 (not on the Pi).
         */
        if (argc != 3)
            die("usage: flynas-helper diskinfo <disk>");
        if (!valid_disk(argv[2]))
            die("invalid disk name");
        char dev[64];
        struct partinfo pinfo;
        snprintf(dev, sizeof(dev), "/dev/%s", argv[2]);
        int dfd = open(dev, O_RDONLY);
        if (dfd < 0)
            die("cannot open disk");
        if (ioctl(dfd, DIOCGPART, &pinfo) < 0) {
            close(dfd);
            die("DIOCGPART failed");
        }
        close(dfd);
        printf("%s: %ju bytes %d blksize\n", dev,
               (uintmax_t)pinfo.media_size, pinfo.media_blksize);
        rc = 0;

    } else if (strcmp(cmd, "diskid") == 0) {
        /* Read-only: the path volcreate puts in the mount spec */
        if (argc != 3)
            die("usage: flynas-helper diskid <disk>");
        if (!valid_vol_disk(argv[2]))
            die("invalid disk name");
        char path[MAXPATHLEN];
        disk_stable_path(argv[2], path, sizeof(path));
        printf("%s\n", path);
        rc = 0;

    } else if (strcmp(cmd, "volcreate") == 0) {
        if (argc != 4)
            die("usage: flynas-helper volcreate <label> <disk1,disk2,...>");
        if (!valid_name(argv[2]))
            die("invalid volume label");
        rc = do_volcreate(argv[2], argv[3]);

    } else if (strcmp(cmd, "volmigrate") == 0) {
        if (argc != 2)
            die("usage: flynas-helper volmigrate");
        rc = do_volmigrate();

    } else if (strcmp(cmd, "volstatus") == 0) {
        if (argc != 3)
            die("usage: flynas-helper volstatus <label>");
        if (!valid_name(argv[2]))
            die("invalid volume label");
        rc = do_volstatus(argv[2]);

    } else if (strcmp(cmd, "volreadd") == 0) {
        if (argc != 5)
            die("usage: flynas-helper volreadd <label> <slot|missing> <dev>");
        if (!valid_name(argv[2]))
            die("invalid volume label");
        rc = do_volreadd(argv[2], argv[3], argv[4]);

    } else if (strcmp(cmd, "voldestroy") == 0) {
        if (argc != 3)
            die("usage: flynas-helper voldestroy <label>");
        if (!valid_name(argv[2]))
            die("invalid volume label");
        rc = do_voldestroy(argv[2]);

    } else if (strcmp(cmd, "scrub") == 0) {
        if (argc != 3)
            die("usage: flynas-helper scrub <label>");
        if (!valid_name(argv[2]))
            die("invalid volume label");
        char mountpoint[256];
        snprintf(mountpoint, sizeof(mountpoint), "%s/%s", DATA_ROOT, argv[2]);
        char *args[] = { "hammer2", "bulkfree", mountpoint, NULL };
        rc = run(HAMMER2_CMD, args);

    } else if (strcmp(cmd, "vollist") == 0) {
        /* Read-only: devices backing a mounted volume */
        if (argc != 3)
            die("usage: flynas-helper vollist <label>");
        if (!valid_name(argv[2]))
            die("invalid volume label");
        char mountpoint[256];
        snprintf(mountpoint, sizeof(mountpoint), "%s/%s", DATA_ROOT, argv[2]);
        char *args[] = { "hammer2", "-s", mountpoint, "volume-list", NULL };
        rc = run(HAMMER2_CMD, args);

    } else if (strcmp(cmd, "snapcreate") == 0) {
        if (argc != 4)
            die("usage: flynas-helper snapcreate <label> <snapname>");
        if (!valid_name(argv[2]))
            die("invalid volume label");
        if (!valid_snapname(argv[3]))
            die("invalid snapshot name");
        rc = do_snapcreate(argv[2], argv[3]);

    } else if (strcmp(cmd, "snapdelete") == 0) {
        if (argc != 4)
            die("usage: flynas-helper snapdelete <label> <snapname>");
        if (!valid_name(argv[2]))
            die("invalid volume label");
        if (!valid_snapname(argv[3]))
            die("invalid snapshot name");
        rc = do_snapdelete(argv[2], argv[3]);

    } else if (strcmp(cmd, "snaplist") == 0) {
        /* Read-only: PFS list including snapshots */
        if (argc != 3)
            die("usage: flynas-helper snaplist <label>");
        if (!valid_name(argv[2]))
            die("invalid volume label");
        rc = do_snaplist(argv[2]);

    } else if (strcmp(cmd, "cryptcreate") == 0) {
        if (argc != 4 || !valid_name(argv[2]))
            die("usage: flynas-helper cryptcreate <label> <disk,...> (passphrase on stdin)");
        rc = do_cryptcreate(argv[2], argv[3]);
    } else if (strcmp(cmd, "cryptstatus") == 0) {
        rc = do_cryptstatus();
    } else if (strcmp(cmd, "cryptunlock") == 0) {
        rc = do_cryptunlock(argc >= 3 ? argv[2] : NULL);
    } else if (strcmp(cmd, "backupsync") == 0) {
        if (argc != 2)
            die("usage: flynas-helper backupsync");
        rc = do_backupsync();

    } else if (strcmp(cmd, "netconfig") == 0) {
        if (argc < 4)
            die("usage: flynas-helper netconfig <iface> dhcp|static ...");
        rc = do_netconfig(argc, argv);

    } else if (strcmp(cmd, "timezone") == 0) {
        if (argc != 3)
            die("usage: flynas-helper timezone <zone>");
        rc = do_timezone(argv[2]);

    } else if (strcmp(cmd, "ntp") == 0) {
        if (argc != 3)
            die("usage: flynas-helper ntp <server>|off");
        rc = do_ntp(argv[2]);

    } else if (strcmp(cmd, "vmcreate") == 0) {
        if (argc != 5 && argc != 6)
            die("usage: flynas-helper vmcreate <name> <gb> <volume|-> [base|-]");
        if (!valid_name(argv[2]))
            die("invalid vm name");
        rc = do_vmcreate(argv[2], argv[3], argv[4], argc == 6 ? argv[5] : "-");

    } else if (strcmp(cmd, "vmstart") == 0) {
        if (argc != 9)
            die("usage: flynas-helper vmstart <name> <cpus> <ram_mb> <image> <tap> <mac|-> <iso|->");
        rc = do_vmstart(argv);

    } else if (strcmp(cmd, "vmseed") == 0) {
        if (argc != 4)
            die("usage: flynas-helper vmseed <name> <hostname>  (user-data on stdin)");
        rc = do_vmseed(argv[2], argv[3]);

    } else if (strcmp(cmd, "vmstop") == 0) {
        if (argc != 4)
            die("usage: flynas-helper vmstop <name> <tap>");
        rc = do_vmstop(argv[2], argv[3]);

    } else if (strcmp(cmd, "vmshutdown") == 0) {
        if (argc != 3)
            die("usage: flynas-helper vmshutdown <seconds>");
        rc = do_vmshutdown(argv[2]);

    } else if (strcmp(cmd, "vmdelete") == 0) {
        if (argc != 4)
            die("usage: flynas-helper vmdelete <name> <volume|->");
        rc = do_vmdelete(argv[2], argv[3]);

    } else if (strcmp(cmd, "netbridge") == 0) {
        if (argc == 3 && strcmp(argv[2], "down") == 0) {
            rc = do_netbridge_down();
        } else if (argc == 4 && strcmp(argv[2], "up") == 0) {
            rc = do_netbridge_up(argv[3]);
        } else {
            die("usage: flynas-helper netbridge up <uplink> | down");
        }

    } else if (strcmp(cmd, "dhcpreload") == 0) {
        rc = do_dhcpreload();

    } else if (strcmp(cmd, "dhcpprune") == 0) {
        rc = do_dhcpprune();

    } else if (strcmp(cmd, "pffwd") == 0) {
        if (argc != 3)
            die("usage: flynas-helper pffwd <uplink>");
        rc = do_pffwd(argv[2]);

    } else {
        die("unknown command");
    }

    return rc;
}
