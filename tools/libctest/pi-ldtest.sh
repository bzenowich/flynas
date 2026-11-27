#!/bin/sh
# Run dynamic system binaries with stock /lib/libc.so.8 and with
# /root/libctest/lib/libc.so.8 (LD_LIBRARY_PATH); compare outputs.
cd /root/libctest
L=/root/libctest/lib
echo "== which libc gets loaded"
LD_LIBRARY_PATH=$L ldd /usr/bin/sort | grep libc
ldd /usr/bin/sort | grep libc
file /bin/sh /bin/ls /usr/bin/awk 2>/dev/null | sed 's/,.*interpreter/ interp/' | cut -c1-90
[ -f big.txt ] || { for i in 1 2 3 4 5 6 7 8; do cat /usr/share/dict/words 2>/dev/null || find /usr/share -type f -name '*.txt' -exec cat {} + ; done | awk '{print NR % 9973, $0, length($0)}' > big.txt; }
ls -la big.txt
[ -f k_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -f k_ed25519 >/dev/null
pass=0; fail=0
t() {	# name, command (sh -c)
	a=$(sh -c "$2" 2>&1 | md5)
	b=$(LD_LIBRARY_PATH=$L sh -c "$2" 2>&1 | md5)
	if [ "$a" = "$b" ]; then pass=$((pass+1)); echo "same  $1"; else fail=$((fail+1)); echo "DIFF  $1"; fi
}
t "ls -l /usr/bin" "ls -l /usr/bin"
t "sh loop" 'i=0; s=""; while [ $i -lt 3000 ]; do s="$s$i"; i=$((i+1)); done; echo ${#s}; echo "$s" | cut -c1000-1100'
t "sort big" "sort big.txt | md5"
t "sort -n -k3 big" "sort -n -k3 big.txt | tail -3"
t "grep big" "grep -c 'ing' big.txt; grep -n 'zz' big.txt | tail -5"
t "grep -F -i" "grep -F -i -c 'ation' big.txt"
t "awk big" "awk '{n[\$1]++; l+=length(\$2)} END {print length(n), l}' big.txt"
t "sed big" "sed -e 's/a/A/g' -e 's/[0-9]*//' big.txt | md5"
t "tr/wc" "tr a-z A-Z < big.txt | wc"
t "uniq -c" "cut -d' ' -f2 big.txt | sort | uniq -c | sort -rn | head -5"
t "ssh-keygen -l" "ssh-keygen -l -f k_ed25519.pub"
t "openssl dgst" "openssl dgst -sha256 big.txt 2>/dev/null | cut -d= -f2"
t "find /usr/include" "find /usr/include -name '*.h' | sort | md5"
t "tar cf | tar tf" "tar cf - /usr/include/sys 2>/dev/null | tar tf - | md5"
t "gzip roundtrip" "gzip -c big.txt | gunzip | md5"
command -v sqlite3 >/dev/null && t "sqlite3" "sqlite3 :memory: \"create table t(a text); with recursive c(x) as (select 1 union all select x+1 from c where x<20000) insert into t select printf('row%08d', x*7919 % 20000) from c; select count(*), min(a), max(a), sum(length(a)) from t; select a from t where a like '%777%' order by a limit 3;\""
command -v luajit >/dev/null && t "luajit" "luajit -e 'local t={} for i=1,100000 do t[#t+1]=tostring(i) end print(#table.concat(t,\",\"))'"
echo "pass=$pass fail=$fail"
