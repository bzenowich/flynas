# Security audit log

Findings from the audit in `security.md` §7. One section per audit area;
each finding gives severity, whether it applies to our fork
(`../dragonfly`, branch arm64), its fix status, the upstream reference and the
DragonFly location.

Severity scale:

| Severity | Meaning |
|---|---|
| critical | remote crash or filter bypass, reachable with common rules |
| high | remote, but needs unusual rules or config; or local root to kernel memory corruption (matters once securelevel is used, and to the S-phase goal that root can't patch the kernel) |
| medium | wrong state tracking or behaviour, DoS that needs volume, leaks |
| low | cosmetic, logging, rare edge case |

## A1. pf: differential review against OpenBSD (started 2026-12-05)

### Baseline

- DragonFly's pf is OpenBSD's from the OPENBSD_4_4 branch: pf.c 1.614 of
  2008-08-02. It was imported on 2010-10-11 (ed1f0be2a6, "Update packetfilter
  to OpenBSD 4.4"). The 4.4 errata 013 patch is against 1.614, and the 08-02
  `#if 0` statekey change is present while the 08-26 `pf_pkt_addr_changed` is
  not. **Review window: OpenBSD commits since 2008-08-15.**
- DragonFly has since made 165 commits of its own to `sys/net/pf`: per-CPU
  state trees, LWKT tokens, kmalloc, SMP fixes, a 2019 adaptive-timeout
  rewrite, checksum offload, and a few backports of 2008-era OpenBSD fixes
  (557f890e44, ae12d7f3e2, 1fe2604d6d).

### Method

1. All OpenBSD security errata from 4.4 to 7.8 that touch pf, pfsync,
   carp or the related network paths (35 entries, 19 distinct patches),
   checked by hand. Results are in the errata table below.
2. All 1224 OpenBSD kernel commits to `sys/net/pf*.c`, `pfvar*.h`,
   `if_pfsync.c` and `if_pflog.c` since 2008-08-15, filtered by fix-like
   keywords down to 463 candidates, each read and classified as AFFECTED /
   FIXED / NA / NOTFIX / UNSURE. Raw verdicts:
   `tools/pfaudit/results.tsv`. The keyword filter can miss silent fixes; a
   second pass over the other 761 commits is still open.
3. The 417 `sbin/pfctl` commits: not yet done.
4. While reading the ioctl code for item 1, DragonFly-only bugs turned up as
   well; they are listed as D-findings.

Tools: a partial clone of OpenBSD `src` in `tools/obsd-src`
(`git clone --filter=blob:none --shallow-since=2008-06-01`; the GitHub mirror
has no tags) and the errata patches from `cdn.openbsd.org/pub/OpenBSD/patches/`.

### Errata results

| Erratum | Bug | DragonFly | Severity | Location |
|---|---|---|---|---|
| 4.4/013 (2009) | IPv4 packet with protocol 58 (ICMPv6) hits the ICMPv6 case of the NAT translation switch and dereferences the NULL `pd->hdr.icmp6` | **AFFECTED** | critical | `sys/net/pf/pf.c` pf_test_rule, translation switch `case IPPROTO_ICMPV6` (~3861); no drop in pf_test / pf_test6 |
| 4.6/011 (2010) | pfsync update struct not zeroed, kernel memory leaked onto the wire | fixed (`bzero(up, sizeof(*up))`) | | if_pfsync.c:1411 |
| 4.7/004 (2010) | pfsync + IPsec | N/A (no IPsec) | | |
| 4.7/009 (2010) | DIOCADDRULE copies the userland rule wholesale; kernel pointers in it survive (userland can make the kernel write through them) | **AFFECTED**, see F2 | high | pf_ioctl.c DIOCADDRULE 1137, DIOCCHANGERULE ~1408 |
| 4.7/013 (2011) | `pf_match_addr_range` compares addresses in network byte order: address ranges (`a.b.c.d - e.f.g.h`) match wrongly on little-endian (x86, arm64) | **AFFECTED** | high | pf.c:2397-2415 |
| 5.5/014 (2014) | pfctl forces a /32 mask on a dynamic interface address (`(if)/24` loses its mask with an inet6 address on the interface) | **AFFECTED** (pfctl) | medium | usr.sbin/pfctl/pfctl_parser.c:1121 |
| 5.9/004 (2016) | `m_dup_pkt` argument order | N/A (no m_dup_pkt) | | |
| 6.0/019 (2017) | adaptive timeout 32-bit overflow | not affected: DragonFly's 2019 rewrite multiplies by a 0-100 percentage; overflows only for timeouts > 497 days | | pf.c:1374-1404 |
| 6.1/005 (2017) | expired source nodes not removed | N/A (bug came with a 6.1 refactor; DragonFly removes inline) | | pf.c:1413 |
| 6.1/009 (2017) | ICMP reflect leaks the options mbuf | N/A (different `icmp_reflect`) | | |
| 6.4/014 (2019) | pf IPv6 reassembly | N/A (no pf_reassemble6; see F4) | | |
| 6.4/015 (2019) | ICMP error state match doesn't check that the outer destination equals the inner source, so an ICMP error can reach a host that didn't send the original packet | **AFFECTED** | medium | pf.c pf_test_state_icmp (5163), error branch |
| 6.5/010 (2019) | frag6 ECN use-after-free | N/A (DragonFly's frag6 has no ECN code) | | |
| 6.8/012 (2021) | carp bpf double free | N/A (FreeBSD-derived carp) | | |
| 6.8/014, 7.6/007 (2021, 2025) | overlapping IPv4 fragments in the pf_frent queues | N/A (2011 fragment rewrite not imported) | | |
| 7.2/008 (2022) | pfsync assertion | N/A (pfsync rewrite) | | |
| 7.2/013 (2023) | TCP destination port 0 | open: DragonFly pf has no port-0 check; reachability in tcp_input still to check | | |
| 7.4/009 (2023) | state expiry race (`PFTM_UNLINKED` overwritten) | N/A (mutex-based MP pf) | | |
| 7.7/004 (2025) | syncookies underflow | N/A (no syncookies) | | |

### Findings

**F1 (critical): IPv4 packets with ICMPv6 payload panic the kernel through
NAT.** OpenBSD errata 4.4/013. `pf_test()` zeroes `pd` and only sets
`pd.hdr.icmp6` for IPv6, but the translation switch in `pf_test_rule()`
handles `IPPROTO_ICMPV6` without an address-family check and calls
`pf_change_a6(saddr, &pd->hdr.icmp6->icmp6_cksum, ...)`. Any nat, rdr or
binat rule without a `proto` restriction that matches the packet triggers it.
FlyNAS is exposed: `flynas-helper.c:2090` generates
`nat on $ext_if from <vm net> to any -> ($ext_if)`, so a compromised app VM can
panic the host with one packet; on a router, any LAN host can.
Fix: port the erratum (drop IPv4 packets with protocol 58 in `pf_test()`, and
IPv6 packets with protocol 1 in `pf_test6()`). Workaround until then: give the
FlyNAS nat rule `inet proto { tcp udp icmp }`.

**F2 (high): rule ioctls trust kernel pointers from userland.** OpenBSD
errata 4.7/009. DIOCADDRULE `bcopy`s the whole user `struct pf_rule` and then
resets only some pointers. `overload_tbl` is assigned only when
`overload_tblname` is set, so otherwise the user's value survives, and
`pf_rm_rule()` (also reached on the ioctl's own error path) calls
`pfr_detach_table()` on it: a write to an address of the caller's choice.
DIOCCHANGERULE has the same pattern. Root only (`/dev/pf`), so it matters for
the securelevel / root-can't-patch-the-kernel goal rather than for remote
attackers. Fix: zero the allocation and copy fields one by one, as OpenBSD's
`pf_rule_copyin()` does.

**F3 (high): address ranges match the wrong addresses.** OpenBSD errata
4.7/013. `pf_match_addr_range()` compares `addr32[]` words without `ntohl()`,
so on little-endian machines `from 10.0.0.1 - 10.0.0.200` matches according to
byte-swapped values: a filter that misses addresses it should block, or blocks
ones it shouldn't. Fix: the erratum's four `ntohl()`s.

**F4 (info): IPv6 fragments are passed without reassembly.** DragonFly's
`pf_normalize_ip6()` jumps to `fragment:` and returns `PF_PASS` for any packet
with a fragment header (pf 4.4 behaviour). Rules with ports can't match
fragments, so `pass ... port 22` won't pass them, but a rule without ports
does, and stateful filtering of fragmented IPv6 is not possible. OpenBSD added
reassembly in 5.0. Belongs to the pf modernization (security.md §8), not a
spot fix.

**F5 (medium): ICMP errors aren't checked against the original sender.**
OpenBSD errata 6.4/015. Fix: the erratum's `PF_ANEQ(pd->dst, pd2.src)` check
in the error branch of `pf_test_state_icmp()`.

**F6 (medium, pfctl): dynamic interface addresses lose their netmask.**
OpenBSD errata 5.5/014: `gen_dynnode()` in parse.y and the removal of the /32
fix-up in `check_netmask()`.

**D1 (high, DragonFly only): DIOCADDADDR frees the ioctl argument
pointer.** `pf_ioctl.c` DIOCADDADDR, on a pool address whose interface
doesn't exist: `kfree(ap, M_PFPOOLADDRPL)` frees `ap` (the
`struct dev_ioctl_args *`), not `pa`. Root-triggerable panic, plus a leak of
`pa`. Introduced by 1186cbc024 (2011, zalloc to kmalloc). The same case
allocates `sizeof(struct pf_altq)` for a `struct pf_pooladdr` (harmless only
while pf_altq is the larger struct), and like F2 it keeps the user's `pa->kif`
when `ifname` is empty and later unrefs it.

### Candidate commit triage (463 commits, 2026-12-05)

Four reviewers, one batch each (brief and raw verdicts in `tools/pfaudit/`:
`brief.md`, `batch0?.txt`, `results.tsv`; the full and filtered commit lists
are `obsd-pf-all.txt` and `obsd-pf-cand.txt`). The top items were rechecked
by hand against the DragonFly code.

| Verdict | Count |
|---|---|
| AFFECTED | 47 (45 distinct bugs) |
| FIXED in DragonFly | 14 |
| NA (code not in DragonFly: pfsync v5, pf_lb, match/nat-to, af-to, syncookies, fragment rewrite, MP locking, ...) | 252 |
| NOTFIX (refactor, feature, style) | 150 |

**Critical and high** (the errata findings above aside):

| ID | Sev | OpenBSD | DragonFly | Bug |
|---|---|---|---|---|
| F1 | critical | 551ab43b6e, c8b05fab2d | pf.c ~3836-3870, pf_test, pf_test6 | Same bug as erratum 4.4/013. Port both commits; the af check in the translation switch is needed as well as the drop |
| F7 | high (latent) | 7ce93f3346 | pf.c 5600-5650 pf_test_state_icmp | Inner ICMP/ICMPv6 header af not checked: `pf_change_icmp(AF_INET6)` on the 20-byte stack `struct ip h2` (stack overflow), or a NULL checksum pointer. Unreachable today only because F1 panics first; fix together with F1 |
| F8 | high | 3e14320c4f | pf_ioctl.c:397 pf_rm_rule | Tables detached when `states_cur == 0` although `src_nodes > 0`; the src-node purge later detaches `overload_tbl` again: refcount underflow, table use-after-free on a routine reload with overload tables |
| F9 | high | 32a028bff7 | pf.c 2501-2565 anchor stepping | `*match` reset on every anchor step, so `anchor X quick` isn't honoured and a later rule can override a block inside a quick anchor; NULL `match` in translation rulesets |

**Medium:**

| OpenBSD | DragonFly | Bug |
|---|---|---|
| 425f1cf27b | pf.c 3005-3049 pf_get_sport | `u_int16_t tmp; tmp <= high` never ends for high = 65535 (default NAT range 50001:65535, ICMP ids): ports outside the range are handed out, and with no free port it loops forever in the packet path. Checked by hand |
| 39c2a1337a, 38bfd041cb | pf.c 3303-3310; no range check in DIOCADDRULE | rdr proxy port range not validated: crafted rule gives a modulus of 0, division-by-zero panic on the first matching packet (root loads the rule) |
| ea0f2f073a, 1af47697ef | if_pfsync.c 1089-1156 | pfsync keeps a raw `ifnet *` for syncdev; destroying that interface leaves it dangling |
| 5fd13239c8 | pf_if.c:647 | `memcpy(pfi_buffer, p, ...)`: arguments swapped. Over 64 interface addresses, dynamic-address tables are filled from uninitialised heap. Checked by hand |
| 5e6d0011f6 | all expiry code | State, source-node and fragment expiry use `time_second` (wall clock). The Pi has no RTC: the clock jump at NTP sync drops or stretches states. Use `time_uptime` |
| 5ed988c1dd | pf_norm.c 118-123, 966 | No fragment limit at all (pool limits commented out, `PF_LIMIT_FRAGS` never checked): fragment flood with scrub exhausts mbuf clusters |
| 18421856bb | pf.c pf_route, pf_route6 | route-to/reply-to doesn't decrement TTL / hop limit |
| 6dcfee2baa, 0c449d8997, 83813cf59e | pf.c pf_test_rule, pf_create_state | Translation state keys leak when no state is created or translation fails; failed NAT port allocation passes the packet untranslated (internal address leaks out) |
| 7ecdb3dad1 | pf_get_translation | Translation that changes nothing inserts the same key twice; packets dropped |
| 869678e2e7 | pf.c:880 pf_state_key_attach | Closing states (FIN_WAIT_2) never replaced: quick port reuse behind NAT dropped until expiry |
| 1b42bb2ec6 | pf.c 5495-5734 | ICMP errors for nat/rdr flows keep untranslated outer addresses; 5734 rewrites `pd2.src` instead of `pd2.dst` |
| b664558cb9 | pf.c:1438 | Src-node purge tests `max_src_nodes` instead of `src_nodes`: removed rules never freed |
| 8a5c19762b | pf.c:3640 pf_set_rt_ifp | rdr sticky-address + route-to/reply-to overwrites the sticky address |
| 3f91536217 | pf.c 2716-2730 pf_map_addr | Sticky address survives removal from the pool (DHCP/pppoe change) |
| 476042822b | pf_norm.c:1264 | Unsigned wrap in the IPv6 fragment length check: small valid fragments dropped, slightly oversized ones passed |

**Low:** 28 more (root-only string termination in ioctls, kernel pointers
copied out by DIOCGETSRCNODES, DIOCKILLSTATES port typo, pflog uid without
`log (user)`, synproxy on outbound rules, challenge ACK, pfsync clone-destroy
callout race, kif leak on pfsync import errors, unbounded anchor creation,
`icmp-type 255` truncating to "any", debug-print NULL derefs, ...). See
`results.tsv`.

**DragonFly-only bugs found during the triage:**

| ID | Sev | DragonFly | Bug |
|---|---|---|---|
| D2 | high | pf.c:148 `pf_anchor_stack[64]`; pf_ioctl.c:3205 | pfil hooks run `pf_test` under a **shared** `pf_token` on all CPUs, but the anchor stack (and `anchor->match`) is global and unlocked. Concurrent anchor evaluation corrupts each other's frames: wrong verdicts or a crash. **FlyNAS is exposed:** its ruleset has `rdr-anchor "flynas-fwd"`, evaluated for every new flow. Fix: per-CPU (or on-stack) anchor stack, match flags in the stack frame (as OpenBSD did for MP) |
| D3 | medium | pf.c:3898 | IPv6 translation: `PF_ACPY(saddr, &nk->addr[pd->didx], af)` writes the new destination into the source. IPv6 rdr/binat sends packets with the wrong source and the original destination. Checked by hand |
| D4 | medium | if_pfsync.c:933, 1604 | pfsync bulk updates never run (`callout_init` where 4.4 had `timeout_add`; re-arm schedules `pfsync_timeout`), and the per-CPU wrap at 1568-1585 would dereference NULL if revived; `pfsyncif` is never assigned. pfsync is effectively non-functional (the import commit said as much); replaced by the planned port anyway |
| D5 | low | pf_ioctl.c DIOCADDSTATE, if_pfsync.c:404 | No af / timeout validation on imported states (`PFTM_UNTIL_PACKET` indexes past `timeout[]`) |
| D6 | unsure | pf.c pf_state_key_attach | Calls `pf_state_key_detach` while holding `pf_global_statetbl_lock`; may recurse |

Open: second pass over the 761 commits the keyword filter dropped, and the
417 pfctl commits.

### Fix plan

Not applied yet. Proposed order:

1. F1 + F7 together (remote panic), D2 (SMP anchor race, hits FlyNAS),
   D3, the pf_get_sport loop.
2. D1, F2, F8, the rdr range check (root-to-kernel and reload safety).
3. F3, F5, F9, time_uptime, fragment limit, then the other mediums.
4. F6 and the pfctl review; the lows in batches.

Each with a regression test where practical (F1: send an IPv4 protocol-58
packet through a nat rule on h2dev; D2: anchor-heavy ruleset under
multi-CPU load; pf_get_sport: exhaust a small NAT range). pfsync (D4) is
not worth fixing: security.md §8 replaces it with a port.
