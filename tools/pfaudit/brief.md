# Brief: differential review of OpenBSD pf fixes against DragonFly's pf

Goal: find bugs that OpenBSD fixed in pf after August 2008 and that are still present in
DragonFly's pf. Read-only task: do not edit any repository, do not run anything on VMs or
the Pi, do not build anything.

## Trees
- OpenBSD history (partial clone, blobs fetched on demand, so `git show` works but each
  first access downloads): `/home/bz/code/flynas/dfly/tools/obsd-src` (branch
  `origin/master`). Use `git -C <that dir> show <hash> -- sys/net` to read a fix.
- DragonFly (our fork): `/home/bz/code/flynas/dragonfly`. pf lives in `sys/net/pf/`
  (pf.c, pf_norm.c, pf_ioctl.c, pf_table.c, pf_ruleset.c, pf_osfp.c, pf_if.c, pfvar.h,
  if_pfsync.c, if_pflog.c). There is no pf_lb.c (address pools are still in pf.c).
  pfctl is in `usr.sbin/pfctl`.

## Baseline facts (already established, don't re-derive)
- DragonFly's pf = OpenBSD pf as of the OPENBSD_4_4 branch, ~2008-08-15 (pf.c 1.614,
  2008/08/02). Imported to DragonFly 2010-10-11 (commit ed1f0be2a6), then DragonFly
  made its own changes: per-CPU state trees (`tree_id[cpu]`, `pf_statetbl`),
  `pf_consistency_lock`, LWKT tokens, kmalloc instead of pool(9), host-order changes in
  2023, its own adaptive-timeout rewrite (2019), SMP fixes for src nodes (2019).
  `git -C /home/bz/code/flynas/dragonfly log --oneline ed1f0be2a6..HEAD -- sys/net/pf`
  lists DragonFly's own pf commits (some are backports of OpenBSD fixes).
- Features OpenBSD added after 4.4 that DragonFly does NOT have (fixes to these are
  N/A unless the underlying bug predates the feature): pfsync v5+ rewrite (4.5),
  pf_lb.c split (4.5), new NAT syntax match/nat-to/rdr-to (4.7), prio/queueing
  (5.x), IPv6 fragment reassembly in pf_norm.c (pf_reassemble6, 5.0), the 2011
  pf_norm fragment rewrite (pf_frent queues), divert-to/divert-packet, af-to/NAT64,
  syncookies, pf_syncookies.c, SMR/MP locking, pflow, rdomains/rtable checks beyond
  rtableid, `pf_pdesc` rework where `pd->hdr` became a union of structs (4.9+),
  once rules, `pf_state_key_link`/pcb linking (#if 0 in DragonFly).
- Errata patches (OpenBSD's own security list) are ALREADY reviewed; skip these commits
  if you meet them: ICMPv6-in-IPv4 translation NULL deref (2009), pf_match_addr_range
  ntohl (2011), DIOCADDRULE pf_rule_copyin (2010), ICMP outer-dst check (2019),
  adaptive timeout overflow (2017), src_tracking removal (2017), pf6frag (2019),
  pffrag (2021/2025), divert-to port 0 (2023), pfsync assertions, syncookies.

## Your job
You get a batch file of candidate commits (one per line: `hash|date|author|subject`),
selected by fix-like keywords from all OpenBSD commits touching sys/net/pf*.c,
pfvar.h, if_pfsync.c, if_pflog.c since 2008-08-15. For EACH commit:

1. Read the diff (`git show <hash> -- sys/net`), and the full commit message.
2. Decide whether the code it fixes exists in DragonFly (find the matching function in
   `sys/net/pf/`; names mostly match; DragonFly uses kmalloc/kfree, kprintf, KKASSERT,
   lockmgr, `mycpu->gd_cpuid`).
3. Classify:
   - `AFFECTED`: the buggy code is in DragonFly and the fix is absent. Say exactly where
     (file:line in DragonFly) and what goes wrong (crash, filter bypass, wrong state,
     leak, info leak to userland, root-to-kernel corruption, ...).
   - `FIXED`: DragonFly has the same fix or an equivalent (name the DragonFly commit or
     the code that shows it).
   - `NA`: the code the fix touches doesn't exist in DragonFly (feature added after 4.4,
     or DragonFly rewrote it). Say which.
   - `NOTFIX`: not actually a bug fix (refactor, style, feature, debug output).
   - `UNSURE`: you couldn't decide; say why.
4. Severity for AFFECTED: `critical` (remote crash or filter bypass reachable with common
   rules), `high` (remote but needs unusual rules/config, or local root -> kernel memory
   corruption), `medium` (wrong behaviour/state tracking, DoS needing volume, leaks),
   `low` (cosmetic, logging, rare edge case).

Be skeptical and concrete: an AFFECTED verdict needs the DragonFly code you looked at.
Don't assume a bug exists because the function name matches; check the lines. Don't
assume it's fixed because DragonFly rewrote nearby code; check.

## Output
Write a TSV file (path given in your prompt) with columns:
`hash	date	verdict	severity	dragonfly_location	summary`
(severity empty unless AFFECTED; summary = one or two sentences). One row per commit,
all commits in your batch. Then reply with: counts per verdict, and the AFFECTED rows
(hash, severity, location, summary), most severe first. Keep the reply under 600 words.
Note: the OpenBSD clone fetches blobs over the network on first `git show`; that's
expected. Don't fetch anything else from the network.
