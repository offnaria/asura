#!/bin/bash
# puts the demo page together in build/page (after web/build_web.sh); look at it with: python3 -m http.server -d build/page
cd $(dirname $0)/..; O=build/page; rm -rf $O; mkdir -p $O; cp build/web/asura.js build/web/asura.wasm web/asm.js web/page/worker.js $O/
web/make_programs.sh $PWD/$O/demo > /dev/null
python3 - $O <<'PY'
import sys, json, re
r = lambda p: open(p, encoding='utf-8').read()
asura = {m[1]: int(m[2]) for m in re.finditer(r'^emb_(\S+)\s+ok\s+cycles\s+(\d+)', r('results/embench_asura.txt'), re.M)}
xeon = {m[1]: int(m[2]) for m in re.finditer(r'^(\S+)\s+(\d+)$', r('results/embench_xeon.txt'), re.M)}
emb = sorted(([k, v, xeon[k]] for k, v in asura.items()), key=lambda e: e[1] / e[2])
js = r('web/page/app.js').replace('@@SCENE@@', r('web/page/scene.json')).replace('@@EMB@@', json.dumps(emb))
open(sys.argv[1] + '/index.html', 'w', encoding='utf-8').write(r('web/page/index.html').replace('<script src="app.js"></script>', '<script>\n' + js + '</script>'))
PY
ls $O $O/demo | tr '\n' ' '; echo
