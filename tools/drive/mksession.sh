#!/bin/sh
# mksession.sh h2dev|pi [del TOKEN] — make (or delete) a 2-hour FlyNAS
# session for the first admin user, for the Drive tests and load runs, by
# inserting a row into flynas.db's sessions table (as www, so WAL files keep
# their owner). Prints the token: send it as Cookie: flynas_session=TOKEN.
# This skips login+TOTP on purpose; it is a test tool and needs root ssh.
set -e
cd "$(dirname "$0")/../.."
case $1 in
h2dev) REPO=$(pwd); . bin/_common.sh; RUN() { vssh sh; } ;;	# bin/exec drops stdin
pi) RUN() { ssh -F /dev/null -i tools/pisd/id_ed25519 -o ConnectTimeout=10 \
        -o UserKnownHostsFile=tools/pisd/known_hosts root@${PI_HOST:-192.168.25.194} sh; } ;;
*) echo "usage: $0 h2dev|pi [del TOKEN]" >&2; exit 2 ;;
esac
DB=/usr/local/flynas/flynas.db
if [ "$2" = del ]; then
    echo "su -m www -c \"sqlite3 $DB \\\"DELETE FROM sessions WHERE token = '$3'\\\"\"" | RUN
    exit 0
fi
TOK=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')
RUN <<EOS
su -m www -c "sqlite3 -cmd '.timeout 5000' $DB \"INSERT INTO sessions (token, user_id, state, expires_at) SELECT '$TOK', id, 'active', datetime('now', '+7200 seconds') FROM users WHERE is_admin = 1 ORDER BY id LIMIT 1\""
EOS
echo "$TOK"
