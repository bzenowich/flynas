#!/bin/sh
# T4 CPU benchmark, same commands natively (DragonFly) and in the guest.
# usage: cpubench.sh FILE   (FILE = input for xz/gzip, e.g. vmlinuz-virt)
F=$1
t() { s=$(date +%s.%N 2>/dev/null); "$@" > /dev/null 2>&1; e=$(date +%s.%N 2>/dev/null); echo "$s $e"; }
echo "== openssl $(openssl version)"
openssl speed sha256 aes-128-cbc 2>/dev/null | grep -E '^(sha256|aes-128 cbc|type)'
for c in "xz -6 -T1" "gzip -6" "bzip2 -9"; do
  /usr/bin/time -p sh -c "$c -c $F > /tmp/cb.out" 2>&1 | grep real | sed "s/^/$c: /"
done
xz -6 -T1 -c $F > /tmp/cb.xz; /usr/bin/time -p sh -c "xz -d -c /tmp/cb.xz > /dev/null" 2>&1 | grep real | sed 's/^/xz -d: /'
rm -f /tmp/cb.out /tmp/cb.xz
