#!/bin/sh
# FlyNAS installer — run on a fresh DragonFlyBSD system as root
#
#   sh install.sh
#
# Optional:
#   FLYNAS_ALPINE_IMAGE=/path/to/alpine.qcow2  install the app-VM base image
#       (x86_64: the no_timer_check-patched nocloud image; aarch64: Alpine's
#       nocloud aarch64 UEFI cloud-init image, used as is)
#   FLYNAS_RUNTIME=/path/flynas-runtime-aarch64.tgz
#       install a prebuilt web stack + helper instead of pkg + cc: the
#       Raspberry Pi, which has neither (built by bin/arm-flynas-runtime)
#   FLYNAS_NVMM=no
#       aarch64: do not load the arm64 NVMM backend at boot (default: load
#       it when the kernel booted at EL2 and /boot/kernel/nvmm.ko exists);
#       app VMs then run under QEMU TCG
#   FLYNAS_QEMU=/path/qemu-aarch64-dragonfly.tgz
#       install a prebuilt QEMU (built by bin/arm-qemu); on aarch64 this is
#       what enables app VMs (TCG emulation, no NVMM)
#
# What this leaves behind: OpenResty serving the UI/API over TLS, the setuid
# helper, the guest-VM plumbing (NVMM, dnsmasq, pf, seed/image dirs), and the
# snapshot cron. See docs/FlyNAS-plan.md §2.11 for the guest-provisioning
# design this sets up.
set -e

FLYNAS_DIR="/usr/local/flynas"
FLYNAS_GROUP="flynas"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OVERLAY_DIR="${SCRIPT_DIR}/overlay"

step() {
    echo "==> $1"
}

warn() {
    echo "WARNING: $1" >&2
}

# --- Checks ---

if [ "$(id -u)" -ne 0 ]; then
    echo "Error: must run as root" >&2
    exit 1
fi

if [ "$(uname -s)" != "DragonFly" ]; then
    echo "Error: this script is for DragonFlyBSD" >&2
    exit 1
fi

# App VMs need QEMU. x86_64 gets it from pkg and runs guests under NVMM;
# aarch64 (the Pi) has no pkg, so VMs are on only when a QEMU is supplied
# (FLYNAS_QEMU) or already installed; they run under TCG, or under the arm64
# NVMM backend with FLYNAS_NVMM=yes. Without QEMU FlyNAS is storage-only.
ARCH="$(uname -p)"
RUNTIME="${FLYNAS_RUNTIME:-}"
if [ -n "$RUNTIME" ] && [ ! -f "$RUNTIME" ]; then
    echo "Error: FLYNAS_RUNTIME=$RUNTIME not found" >&2
    exit 1
fi
QEMU_TGZ="${FLYNAS_QEMU:-}"
if [ -n "$QEMU_TGZ" ] && [ ! -f "$QEMU_TGZ" ]; then
    echo "Error: FLYNAS_QEMU=$QEMU_TGZ not found" >&2
    exit 1
fi
HAVE_VMS=no
case "$ARCH" in
x86_64)
    HAVE_VMS=yes ;;
aarch64)
    if [ -n "$QEMU_TGZ" ] || [ -x /usr/local/bin/qemu-system-aarch64 ]; then
        HAVE_VMS=yes
    fi ;;
esac

if [ ! -d "$OVERLAY_DIR" ]; then
    echo "Error: no overlay/ next to install.sh (run from a checkout)" >&2
    exit 1
fi

# --- Packages ---
#
# Beyond the web stack: dnsmasq serves DHCP reservations on the guest bridge,
# qemu runs the app VMs under NVMM, and cdrtools supplies the `mkisofs` that
# builds each guest's NoCloud `cidata` seed.
if [ -n "$RUNTIME" ]; then
    # openresty/LuaJIT, cjson, sqlite3, libargon2, pcre2, flynas-helper
    # and flcrypt, cross-built; libs in /usr/local/lib via the hints file
    step "Installing prebuilt runtime $(basename "$RUNTIME")"
    tar -xzpf "$RUNTIME" -C /
    ldconfig -m /usr/local/lib
elif [ "$HAVE_VMS" = yes ]; then
    step "Installing packages"
    ASSUME_ALWAYS_YES=yes pkg install -y \
        openresty git sqlite3 lua51-cjson libargon2 \
        dnsmasq qemu cdrtools
else
    step "Installing packages"
    ASSUME_ALWAYS_YES=yes pkg install -y \
        openresty git sqlite3 lua51-cjson libargon2
fi

if [ -n "$QEMU_TGZ" ]; then
    # qemu-system-*, qemu-img, edk2 firmware, its glib/pixman/slirp libs
    step "Installing prebuilt QEMU $(basename "$QEMU_TGZ")"
    tar -xzpf "$QEMU_TGZ" -C /
    ldconfig -m /usr/local/lib
fi

for cmd in /usr/local/bin/openresty /usr/local/bin/sqlite3; do
    [ -x "$cmd" ] || warn "$cmd missing after install"
done
if [ "$HAVE_VMS" = yes ] && [ "$ARCH" = x86_64 ]; then
    for cmd in /usr/local/bin/mkisofs /usr/local/sbin/dnsmasq \
               /usr/local/bin/qemu-system-x86_64; do
        [ -x "$cmd" ] || warn "$cmd missing after package install"
    done
elif [ "$HAVE_VMS" = yes ]; then
    # dnsmasq comes with the runtime tarball; seed ISOs use base makefs
    for cmd in /usr/local/sbin/dnsmasq /usr/local/bin/qemu-system-aarch64 \
               /usr/local/bin/qemu-img /usr/sbin/makefs \
               /usr/local/share/qemu/edk2-aarch64-code.fd \
               /usr/local/share/qemu/edk2-arm-vars.fd; do
        [ -e "$cmd" ] || warn "$cmd missing; app VMs will not work"
    done
fi

# --- Group ---
#
# There is no flynas USER: nginx runs as `www`, which joins the flynas group.
# Everything group-owned by flynas is what www is allowed to write.
step "Creating flynas group"
if ! pw groupshow "$FLYNAS_GROUP" >/dev/null 2>&1; then
    pw groupadd "$FLYNAS_GROUP"
fi
pw groupmod "$FLYNAS_GROUP" -m www

# --- Deploy overlay ---
#
# `/.` not `/` — with a trailing slash BSD cp would create /overlay.
step "Deploying files"
cp -R "${OVERLAY_DIR}/." /
chmod +x /usr/local/etc/rc.d/flynas /usr/local/etc/rc.d/flvolumes \
    /usr/local/etc/rc.d/flcrypt /usr/local/etc/rc.d/flvms \
    /usr/local/etc/rc.d/flusbss "${FLYNAS_DIR}"/scripts/usbss.sh
chmod +x "${FLYNAS_DIR}"/cron/*.sh 2>/dev/null || true
# devd reads /usr/local/etc/devd/*.conf (flusbss.conf) only at start.
service devd restart >/dev/null 2>&1 || true

# --- Compile and install setuid helper ---

mkdir -p "${FLYNAS_DIR}/bin"
if [ -n "$RUNTIME" ]; then
    step "Using prebuilt flynas-helper and flcrypt"
    [ -x "${FLYNAS_DIR}/bin/flynas-helper" ] \
        || { echo "Error: runtime has no flynas-helper" >&2; exit 1; }
else
    step "Building flynas-helper"
    cc -o "${FLYNAS_DIR}/bin/flynas-helper" "${FLYNAS_DIR}/scripts/flynas-helper.c"
    # flcrypt (encrypted volumes); without it only plain volumes work
    step "Building flcrypt"
    cc -O2 -I/usr/include/priv -o /usr/local/sbin/flcrypt \
        "${FLYNAS_DIR}/src/flcrypt/flcrypt.c" \
        -L/usr/lib/priv -lprivate_crypto -ldevmapper -lprop -lutil \
        || warn "flcrypt build failed; encrypted volumes will not work"
    # libblake3.so for Drive uploads (the runtime tarball ships its own)
    step "Building libblake3"
    sh "${FLYNAS_DIR}/src/blake3/build.sh" /usr/local/lib/libblake3.so \
        || warn "libblake3 build failed; Drive uploads will not work"
    step "Building libfastcdc"
    sh "${FLYNAS_DIR}/src/fastcdc/build.sh" /usr/local/lib/libfastcdc.so \
        || warn "libfastcdc build failed; Drive uploads will not work"
fi
chown root:"$FLYNAS_GROUP" "${FLYNAS_DIR}/bin/flynas-helper"
chmod 4750 "${FLYNAS_DIR}/bin/flynas-helper"

# --- Directories and permissions ---
#
# 2775 on the tree: setgid so files created by www keep group flynas, and
# group-writable so SQLite can create its WAL/shm files next to the DB.
# seeds/ is root-only — it holds each guest's one-time OIDC client secret.
step "Setting permissions"
mkdir -p "${FLYNAS_DIR}/ssl" "${FLYNAS_DIR}/logs" "${FLYNAS_DIR}/run" \
         "${FLYNAS_DIR}/images" "${FLYNAS_DIR}/seeds" \
         /var/run/flynas /var/log/flynas

chgrp -R "$FLYNAS_GROUP" "$FLYNAS_DIR"
chmod 2775 "$FLYNAS_DIR"
chmod 0700 "${FLYNAS_DIR}/seeds"
chown root:"$FLYNAS_GROUP" "${FLYNAS_DIR}/seeds" "${FLYNAS_DIR}/images"
# run/ is www's private scratch: util/jwt.lua stages openssl input there (PKCE
# S256 check, id_token signing) and backup.lua keeps its job/status files there.
# Group-writable or every OIDC token exchange fails ("invalid_grant": pkce).
chown root:"$FLYNAS_GROUP" "${FLYNAS_DIR}/run"
chmod 2770 "${FLYNAS_DIR}/run"

chgrp "$FLYNAS_GROUP" /var/run/flynas /var/log/flynas
chmod 2775 /var/run/flynas /var/log/flynas

# --- Build-dependent nginx includes ---
#
# drive-threads.conf (thread_pool, only with --with-threads), tls-openssl.conf
# (TLS 1.3 suite order, only for OpenSSL builds) and a default drive.conf.
step "Writing build-dependent nginx config"
sh "${FLYNAS_DIR}/scripts/nginx-features.sh" /usr/local/bin/openresty \
    || warn "nginx-features.sh failed; Drive runs inline, TLS 1.3 order is the library default"

# --- SQLite database ---

step "Creating database"
DB_FILE="${FLYNAS_DIR}/flynas.db"
if [ ! -f "$DB_FILE" ]; then
    touch "$DB_FILE"
fi
chgrp "$FLYNAS_GROUP" "$DB_FILE"
chmod 664 "$DB_FILE"

# --- Self-signed SSL cert (if none exists) ---

step "Checking SSL certificate"
if [ ! -f "${FLYNAS_DIR}/ssl/cert.pem" ]; then
    step "Generating self-signed SSL certificate"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -keyout "${FLYNAS_DIR}/ssl/key.pem" \
        -out "${FLYNAS_DIR}/ssl/cert.pem" \
        -days 3650 -nodes \
        -subj "/CN=flynas"
    chgrp "$FLYNAS_GROUP" "${FLYNAS_DIR}/ssl/"*.pem
    chmod 600 "${FLYNAS_DIR}/ssl/key.pem"
fi

# --- OIDC signing keypair ---
#
# util/oidc_keys.lua generates this lazily on first use, but then it is owned
# by the nginx worker that happened to get there first. Minting it here keeps
# ownership and modes deterministic, and keeps the first SSO request fast.
step "Generating OIDC signing keypair"
if [ ! -f "${FLYNAS_DIR}/oidc_key.pem" ]; then
    openssl genrsa -out "${FLYNAS_DIR}/oidc_key.pem" 2048
    openssl rsa -in "${FLYNAS_DIR}/oidc_key.pem" \
        -pubout -out "${FLYNAS_DIR}/oidc_pub.pem"
fi
chgrp "$FLYNAS_GROUP" "${FLYNAS_DIR}/oidc_key.pem" "${FLYNAS_DIR}/oidc_pub.pem"
chmod 640 "${FLYNAS_DIR}/oidc_key.pem"
chmod 644 "${FLYNAS_DIR}/oidc_pub.pem"

if [ "$HAVE_VMS" = yes ]; then

if [ "$ARCH" = x86_64 ]; then
# --- NVMM (hardware virtualisation for app VMs) ---
#
# Without this every app VM silently falls back to emulation and a guest that
# took two minutes to boot takes twenty.
step "Enabling NVMM"
if ! grep -q '^nvmm_load' /boot/loader.conf 2>/dev/null; then
    echo 'nvmm_load="YES"' >> /boot/loader.conf
fi
kldstat -q -m nvmm 2>/dev/null || kldload nvmm 2>/dev/null \
    || warn "could not load nvmm now; it will load at the next boot"
elif [ "${FLYNAS_NVMM:-yes}" = yes ] && [ -f /boot/kernel/nvmm.ko ] &&
     [ "$(sysctl -n machdep.hyp.el2 2>/dev/null)" = 1 ]; then
    # arm64 NVMM (docs/hypervisor.md, P7 soak passed 2026-11-25). The
    # helper uses it whenever /dev/nvmm exists, TCG otherwise. The Pi
    # boots kernel8.img straight from the firmware, with no loader to
    # read loader.conf, so load it from rc.conf: rc.d/modules kldloads
    # every X_load="YES" there. FLYNAS_NVMM=no opts out.
    step "Enabling NVMM on $ARCH"
    if ! grep -q '^nvmm_load' /etc/rc.conf 2>/dev/null; then
        echo 'nvmm_load="YES"' >> /etc/rc.conf
    fi
    kldstat -q -m nvmm 2>/dev/null || kldload nvmm 2>/dev/null \
        || warn "could not load nvmm now; it will load at the next boot"
else
    # the helper runs guests under TCG unless nvmm is loaded
    step "App VMs run emulated on $ARCH (QEMU TCG: no EL2 or no /boot/kernel/nvmm.ko)"
fi

# --- Guest network prerequisites ---
#
# The bridge, pf NAT anchor and dnsmasq are brought up by the helper
# (`flynas-helper netbridge up`) when the first VM needs them, so nothing is
# enabled in rc.conf here — but the modules must be loadable, and dnsmasq
# reads its config from the overlay, not /usr/local/etc.
step "Checking guest network prerequisites"
for mod in if_bridge pf; do
    kldstat -q -m "$mod" 2>/dev/null || kldload "$mod" 2>/dev/null \
        || warn "could not load $mod; guest networking will fail"
done
[ -f "${FLYNAS_DIR}/conf/dnsmasq.conf" ] \
    || warn "${FLYNAS_DIR}/conf/dnsmasq.conf missing — guest DHCP will fail"

# --- App-VM base image ---
#
# The image's architecture must match the host's QEMU: on aarch64 it is
# Alpine's nocloud aarch64 UEFI cloud-init qcow2, used unmodified (the helper
# boots it with edk2 pflash firmware). On x86_64, Alpine's stock cloud image flakily kernel-panics under NVMM ("IO-APIC +
# timer doesn't work"), so the copy used here must have `no_timer_check` in
# its extlinux cmdline. Patching it means writing ext4, which DragonFly
# cannot do — it is prepared on a Linux host with `debugfs -w` (see
# docs/FlyNAS-plan.md §2.11 step 1) and supplied here.
step "Checking app-VM base image"
ALPINE_DEST="${FLYNAS_DIR}/images/alpine.qcow2"
if [ -n "${FLYNAS_ALPINE_IMAGE:-}" ] && [ -f "$FLYNAS_ALPINE_IMAGE" ]; then
    cp "$FLYNAS_ALPINE_IMAGE" "$ALPINE_DEST"
    chgrp "$FLYNAS_GROUP" "$ALPINE_DEST"
    chmod 644 "$ALPINE_DEST"
    echo "    installed from $FLYNAS_ALPINE_IMAGE"
fi
if [ ! -f "$ALPINE_DEST" ] && [ "$ARCH" = x86_64 ]; then
    warn "no ${ALPINE_DEST} — apps cannot be provisioned until one is supplied"
    warn "  (Alpine nocloud qcow2, patched with no_timer_check; then re-run"
    warn "   with FLYNAS_ALPINE_IMAGE=/path/to/alpine.qcow2)"
elif [ ! -f "$ALPINE_DEST" ]; then
    warn "no ${ALPINE_DEST} — apps cannot be provisioned until one is supplied"
    warn "  (Alpine nocloud aarch64 UEFI cloud-init qcow2; then re-run"
    warn "   with FLYNAS_ALPINE_IMAGE=/path/to/alpine.qcow2)"
fi

else
    step "Skipping app-VM setup (no QEMU on $ARCH; storage-only;"
    step "  on aarch64 supply FLYNAS_QEMU=/path/qemu-aarch64-dragonfly.tgz)"
fi

# --- Cron ---

step "Installing cron jobs"
if [ -f "${FLYNAS_DIR}/cron/hourly-snapshots.sh" ] \
   && ! grep -q 'hourly-snapshots.sh' /etc/crontab; then
    echo "0 * * * *  root  ${FLYNAS_DIR}/cron/hourly-snapshots.sh" >> /etc/crontab
fi

# --- Enable service ---

step "Enabling FlyNAS service"
if ! grep -q 'flynas_enable' /etc/rc.conf; then
    echo 'flynas_enable="YES"' >> /etc/rc.conf
fi
# data volumes are fstab "noauto"; rc.d/flvolumes mounts them at boot
if ! grep -q 'flvolumes_enable' /etc/rc.conf; then
    echo 'flvolumes_enable="YES"' >> /etc/rc.conf
fi
# VMs autostart from FlyNAS itself (lua/vm_autostart.lua); rc.d/flvms
# powers them down cleanly at shutdown.  A Docker guest needs more than
# rc.shutdown's default 30 s watchdog (flvms waits rcshutdown_timeout - 15).
if ! grep -q 'flvms_enable' /etc/rc.conf; then
    echo 'flvms_enable="YES"' >> /etc/rc.conf
fi
if ! grep -q 'rcshutdown_timeout' /etc/rc.conf; then
    echo 'rcshutdown_timeout="90"' >> /etc/rc.conf
fi

# --- Done ---

echo ""
echo "FlyNAS installed."
echo "Start with: service flynas start"
echo ""
