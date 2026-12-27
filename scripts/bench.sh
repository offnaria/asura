#!/bin/bash
# run benchmarks on the RTL: bench.sh [simulator] [pattern]
cd $(dirname $0)/..; V=${1:-build/sim/Vcore}; PAT=${2:-emb_}
one(){ p=$1; l=/tmp/bench_$p.log; $V -q -s -c 60000000 build/sw/$p > $l 2>&1; }
export -f one; export V
ls build/sw | grep -E "$PAT" | xargs -P 2 -I{} bash -c 'timeout 900 '$V' -s -c 60000000 build/sw/{} > /tmp/bench_{}.log 2>&1'
python3 - "$PAT" <<'PY'
import os,re,sys,math,json
ref={}
try: ref=json.load(open('ext/embench/baseline-data/speed.json'))
except Exception: pass
g=[];gi=[]
for p in sorted(os.listdir('build/sw')):
    if not re.search(sys.argv[1],p): continue
    t=open(f'/tmp/bench_{p}.log').read()
    ok='exit=0' in t and 'MISMATCH' not in t
    m=re.search(r'RESULT cycles=(\d+) insts=(\d+)',t)
    mp=re.search(r'branch mispredicts\s+(\d+)\s+\(([\d.]+)',t); l1=re.search(r'L1D misses\s+(\d+)\s+\(([\d.]+)',t); rp=re.search(r'memory-order replays\s+(\d+)\s+\(([\d.]+)',t)
    fe=re.search(r'front end\s+(\d+)\s+\(([\d.]+)',t); be=re.search(r'back end\s+(\d+)\s+\(([\d.]+)',t)
    if not m: print(f'{p:20s} {"ok" if ok else "FAILED"}', t[-200:].replace(chr(10),' ') if not ok else ''); continue
    c,i=int(m.group(1)),int(m.group(2)); s=ref.get(p[4:],0)*1000/c
    g.append(s); gi.append(i/c)
    print(f'{p:20s} {"ok" if ok else "FAILED"}  cycles {c:8d}  IPC {i/c:5.2f}  score/MHz {s:5.2f}  br-mpki {mp.group(2):>6}  L1D-mpki {l1.group(2):>6}  mo-replays/ki {rp.group(2):>5}  lost FE {float(fe.group(2)):6.0f} BE {float(be.group(2)):6.0f} /ki')
if g: print(f'geomean score/MHz {math.exp(sum(map(math.log,g))/len(g)):.2f}   geomean IPC {math.exp(sum(map(math.log,gi))/len(gi)):.2f}')
PY
