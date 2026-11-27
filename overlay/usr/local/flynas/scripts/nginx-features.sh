#!/bin/sh
# nginx-features.sh [NGINX] — write the nginx include files that depend on
# how the installed nginx was built. Run as root by install.sh and
# bin/deploy (and by hand after swapping the nginx binary), then reload.
#
#   conf/drive-threads.conf  `thread_pool drive threads=4;` when nginx has
#                            --with-threads (the Pi's cross-built runtime),
#                            removed otherwise (h2dev's pkg openresty
#                            rejects thread_pool). docs/drive.md §1.3.
#   conf/tls-openssl.conf    TLS 1.3 suite order for OpenSSL builds (h2dev's
#                            pkg openresty, OpenSSL 3; the Pi's runtime,
#                            static OpenSSL 3.5): ssl_conf_command
#                            Ciphersuites. LibreSSL (a SSL_LIB=libressl Pi
#                            runtime) takes the TLS 1.3 names in ssl_ciphers
#                            instead and has no SSL_CONF API, so nginx would
#                            refuse ssl_conf_command there; removed otherwise.
#   conf/drive.conf          created only if missing: the Drive root and
#                            io = thread | inline to match the build. An
#                            existing file (e.g. root moved to a data
#                            volume) is left alone.
set -e
NGINX=${1:-/usr/local/bin/openresty}
CONF=/usr/local/flynas/conf
V=$("$NGINX" -V 2>&1) || { echo "nginx-features: cannot run $NGINX -V" >&2; exit 1; }

case $V in
*--with-threads*)
    echo "thread_pool drive threads=4;" > "$CONF/drive-threads.conf"
    io=thread ;;
*)
    rm -f "$CONF/drive-threads.conf"
    io=inline ;;
esac

case $V in
*"built with OpenSSL"*)
    # Server order, ChaCha20 first: the Pi 4 has no AES instructions
    # (nginx.conf has the TLS 1.2 list and ssl_prefer_server_ciphers on,
    # which OpenSSL also applies to TLS 1.3).
    echo "ssl_conf_command Ciphersuites TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384;" \
        > "$CONF/tls-openssl.conf" ;;
*)
    rm -f "$CONF/tls-openssl.conf" ;;
esac

if [ ! -f "$CONF/drive.conf" ]; then
    cat > "$CONF/drive.conf" <<EOF
# Drive settings (lua/drive/config.lua); written by scripts/nginx-features.sh
root = /var/db/flynas-drive
io = $io
EOF
fi
chgrp flynas "$CONF"/drive-threads.conf "$CONF"/tls-openssl.conf "$CONF"/drive.conf 2>/dev/null || true
install -d -o www -g flynas -m 2770 /var/db/flynas-drive
echo "nginx-features: threads=$( [ $io = thread ] && echo yes || echo no )" \
    "tls=$(case $V in *"built with OpenSSL"*) echo openssl ;; *LibreSSL*) echo libressl ;; *) echo other ;; esac)"
