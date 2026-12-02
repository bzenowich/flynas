#!/bin/sh
# remote.sh h2dev|pi — run stdin as an sh script, as root, on the target
# (the harness identity for h2dev, tools/pisd's key for the Pi). Used by
# mksession.sh and the Drive tests for database probes.
cd "$(dirname "$0")/../.."
case $1 in
h2dev) REPO=$(pwd); . bin/_common.sh; vssh sh ;;	# bin/exec drops stdin
pi) ssh -F /dev/null -i tools/pisd/id_ed25519 -o ConnectTimeout=10 \
        -o UserKnownHostsFile=tools/pisd/known_hosts root@${PI_HOST:-192.168.25.194} sh ;;
*) echo "usage: $0 h2dev|pi < script" >&2; exit 2 ;;
esac
