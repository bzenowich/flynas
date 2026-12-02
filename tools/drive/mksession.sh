#!/bin/sh
# mksession.sh h2dev|pi [del TOKEN] — make (or delete) a 2-hour FlyNAS
# session, for the Drive tests and load runs, by inserting a row into
# flynas.db's sessions table (as www, so WAL files keep their owner).
# Prints the token: send it as Cookie: flynas_session=TOKEN.
# The session is for the first admin user, or with DRIVE_USER=name for
# that (non-admin, login-less) user, created if missing: the API tests run
# as their own users so they never touch anyone's real drive.
# This skips login+TOTP on purpose; it is a test tool and needs root ssh.
set -e
cd "$(dirname "$0")"
case $1 in
h2dev|pi) ;;
*) echo "usage: $0 h2dev|pi [del TOKEN]" >&2; exit 2 ;;
esac
DB=/usr/local/flynas/flynas.db
SQL="su -m www -c \"sqlite3 -cmd '.timeout 5000' $DB"
if [ "$2" = del ]; then
    echo "$SQL \\\"DELETE FROM sessions WHERE token = '$3'\\\"\"" | sh remote.sh "$1"
    exit 0
fi
TOK=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')
if [ -n "$DRIVE_USER" ]; then
    case $DRIVE_USER in *[!a-z0-9_-]*) echo "bad DRIVE_USER" >&2; exit 2 ;; esac
    WHO="username = '$DRIVE_USER'"
    MK="$SQL \\\"INSERT OR IGNORE INTO users (username, is_admin) VALUES ('$DRIVE_USER', 0)\\\"\""
else
    WHO="is_admin = 1"
    MK=:
fi
sh remote.sh "$1" <<EOS
$MK
$SQL \"INSERT INTO sessions (token, user_id, state, expires_at) SELECT '$TOK', id, 'active', datetime('now', '+7200 seconds') FROM users WHERE $WHO ORDER BY id LIMIT 1\""
EOS
echo "$TOK"
