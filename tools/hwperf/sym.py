#!/usr/bin/env python3
"""sym.py KERNEL.debug PCFILE: histogram of pctrack PCs by function."""
import bisect, subprocess, sys, collections
syms=[]
for l in subprocess.run(["llvm-nm-18","-n",sys.argv[1]],capture_output=True,text=True).stdout.splitlines():
    f=l.split()
    if len(f)==3 and f[1] in "tTwW": syms.append((int(f[0],16),f[2]))
addrs=[a for a,_ in syms]
c=collections.Counter(); n=0
for l in open(sys.argv[2]):
    l=l.strip()
    if not l.startswith("0x"): continue
    pc=int(l,16)
    if pc==0: continue
    i=bisect.bisect_right(addrs,pc)-1; n+=1
    c[syms[i][1] if i>=0 else "?"]+=1
idle=sum(v for k,v in c.items() if k in ("cpu_idle","cpu_idle_hook","lwkt_switch","cpu_halt","cpu_idle_default_hook") or "idle" in k)
print("samples %d" % n)
for k,v in c.most_common(int(sys.argv[3]) if len(sys.argv)>3 else 25): print("%6.1f%%  %s" % (100.0*v/n,k))
