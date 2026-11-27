#!/usr/bin/env python3
"""Turn snap.sh output (mixed with phase lines) into per-phase CPU% and counter deltas."""
import sys
snaps=[]; cur=None; labels=[]
for line in open(sys.argv[1]):
    line=line.rstrip()
    if line.startswith("T "):
        cur={'t':int(line.split()[1]),'b':{},'i':{}}; snaps.append(cur); labels.append([])
    elif line.startswith("CP ") and cur: cur['cp']=list(map(int,line.split()[1:]))
    elif line.startswith("B ") and cur:
        k,v=line[2:].split(":",1); cur['b'][k.strip()]=int(v)
    elif line.startswith("I ") and cur:
        f=line.split(); cur['i'][f[1]]=int(f[-2])
    else:
        if labels: labels[-1].append(line)
for a,b,l in zip(snaps,snaps[1:],labels):
    dt=max(b['t']-a['t'],1)
    cp=[y-x for x,y in zip(a['cp'],b['cp'])]; tot=sum(cp) or 1
    busy=100.0*(tot-cp[-1])/tot
    print("--", " | ".join(x for x in l if x.strip()))
    print("   %ds  CPU busy %.1f%% of 4 cores (user %.1f sys %.1f intr %.1f)" % (dt,busy,100.0*cp[0]/tot,100.0*cp[2]/tot,100.0*cp[3]/tot))
    for k in b['b']:
        if k in a['b'] and b['b'][k]!=a['b'][k]: print("   %s +%d (%.0f/s)" % (k,b['b'][k]-a['b'][k],(b['b'][k]-a['b'][k])/dt))
    for k in b['i']:
        if k in a['i']: print("   irq %s %.0f/s" % (k,(b['i'][k]-a['i'][k])/dt))
