{
const $ = i => document.getElementById(i), esc = s => String(s).replace(/[&<>"']/g, c => '&#' + c.charCodeAt(0) + ';'), num = n => Math.round(n).toLocaleString('ja-JP');

// ---------------------------------------------------------------- the machine
const PROGS = [
  ['coremark', 'CoreMark', '組み込み向けの標準ベンチマークです。リストの探索、行列の計算、文字列の判定、誤り検出を3周します。', 260242],
  ['matmul', '行列積', '40×40の倍精度の行列どうしの掛け算です。互いに関係のない計算が並ぶので、同時に実行しやすい例です。', 65008],
  ['pi', '円周率', '160桁を整数の割り算で求めます。前の割り算の答えが出るまで次に進めないので、演算器がいくつあっても速くなりません。', 172250],
  ['mandel', 'マンデルブロ集合', '倍精度の浮動小数点計算です。1点ごとの計算が一列につながっていて、待ち時間が速さを決めます。', 178720],
  ['queens', 'クイーン問題', '4〜8個のクイーンの置き方を数えます。再帰呼び出しと、行き先の読みにくい分岐が続きます。', 44668],
  ['dijkstra', 'ダイクストラ法', '600頂点、3,600辺のグラフで最短経路を求めます。前半はグラフ作りです。', 311151],
  ['sort', 'クイックソート', '3,000個の乱数を並べ替えます。比べた結果は予測しようがないので、分岐予測の外れが速さを決めます。', 297945],
  ['mine', '自分で書く', '下の欄のプログラムを機械語に直して動かします。'],
], MINE = PROGS.length - 1, KEEP = 'asura-code';
const HELLO = `# 1から10000までの和を求めて表示する
main:
    li    a1, 0           # 合計
    li    t0, 10000       # これから足す数
loop:
    add   a1, a1, t0
    addi  t0, t0, -1
    bnez  t0, loop

    addi  sp, sp, -16
    sd    ra, 8(sp)
    la    a0, msg
    call  printf          # a0に書式、a1に値
    ld    ra, 8(sp)
    addi  sp, sp, 16
    li    a0, 0           # 終了コード
    ret

    .data
msg:
    .string "合計は %ld です\\n"
`;
const SAMPLE = @@SCENE@@;
const drafts = {}, opened = {}; let sel = 0, own = null, scenes = [], shown = -1, follow = false, job = 0, busy = false, worker = null, drawn = 0, sample = true, best = -1;

$('progs').innerHTML = PROGS.map((p, i) => `<label><input type="radio" name="prog" id="p-${p[0]}" value="${i}"${i ? '' : ' checked'}>${p[1]}</label>`).join('');
const what = () => {
  const mine = sel === MINE, open = !own && (mine || opened[sel]); $('edit').hidden = !open; $('peek').hidden = mine || !!own; $('peek').textContent = open ? 'アセンブリを閉じる' : 'アセンブリを開く'; $('err').innerHTML = '';
  if (open) { const i = sel; source(i).then(t => { if (i === sel && $('code').dataset.of !== String(i)) { $('code').value = t; $('code').dataset.of = i; } }, () => state('プログラムを読み込めませんでした。')); }
  $('note').textContent = !own && !sel ? '「ERROR!」と「Errors detected」は、10秒より短い実行への決まり文句です。計算の答えは規定の値と合っています。' : ''; $('what').textContent = own ? `${own.name}（${num(own.data.byteLength / 1024)} KB）を動かします。先頭番地が0x80000000で、OSを使わずに動くRV64GCのELFが対象です。` : PROGS[sel][2];
};
const state = s => { $('state').textContent = s; };

// ---- programs are kept as assembly text and turned into machine code here
const texts = {}, file = n => texts[n] = texts[n] || fetch(`demo/${n}.txt`).then(r => { if (!r.ok) throw Error(n); return r.text(); }).catch(e => { delete texts[n]; throw e; });
async function source(i) { return drafts[i] ?? (i === MINE ? HELLO : await file(PROGS[i][0])); }
async function machineCode(i) {
  const src = await source(i), units = [{ name: 'crt0', text: await file('crt0') }]; let line = 0;
  for (const t of src.split(/^(?=#file )/m)) { units.push({ name: 'main@' + line, text: t + (/^\s*main\s*:/m.test(t) ? '\n.globl main' : '') }); line += t.split('\n').length - 1; }
  units.push({ name: 'rt', text: await file('rt') });
  const r = Asm.build(units); if (!r.errors.length) return r.elf;
  throw { asm: r.errors.slice(0, 6).map(e => { const [u, at] = e.unit.split('@'); return { line: u === 'main' ? e.line + +at : 0, text: u !== 'main' && e.text.includes('「main」') ? 'mainというラベルが必要です' : e.text }; }) };
}
try { const t = localStorage.getItem(KEEP); if (t) drafts[MINE] = t; } catch (e) { }
$('code').addEventListener('input', e => { drafts[sel] = e.target.value; if (sel === MINE) try { localStorage.setItem(KEEP, e.target.value); } catch (x) { } });
$('code').addEventListener('keydown', e => { if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) { e.preventDefault(); if (!busy && worker) run(); } });
$('undo').addEventListener('click', () => { delete drafts[sel]; $('code').dataset.of = ''; if (sel === MINE) try { localStorage.removeItem(KEEP); } catch (e) { } what(); });
$('peek').addEventListener('click', () => { opened[sel] = !opened[sel]; what(); });

// ---- how each instruction moved through the pipeline
function drawFlow() {
  const el = $('flow'), w = el.clientWidth, sc = shown < 0 ? SAMPLE : scenes[shown]; if (!w || !sc) return;
  const R = sc.rows, h = 15, top = 24, L = Math.round(Math.min(214, Math.max(112, w * .3)));
  $('cap').textContent = shown < 0 ? `上の図は、CoreMarkの${num(sc.at)}クロック目からを記録した例です。` : `いまは${num(sc.at)}クロック目から${best === shown ? 'で、いちばん速く進んでいたところ' : ''}です。`;
  if (!R.length) { el.innerHTML = `<text x="${w / 2}" y="90" text-anchor="middle">データ待ちで、この間に確定した命令はありません</text>`; el.rows = null; return; }
  const f0 = Math.min(...R.map(r => r[1])), t0 = Math.max(f0, Math.min(...R.map(r => r[2])) - 5), t1 = Math.max(...R.map(r => r[5])) + 1, k = (w - L - 6) / (t1 - t0), x = t => (L + (t - t0) * k).toFixed(1);
  const gap = [1, 2, 5, 10, 20, 50].find(s => s * k > 42) || 100, chars = Math.floor((L - 10) / 7.85);
  let s = '';
  for (let t = 0; t < t1 - t0; t += gap) s += `<path class="g" d="M${x(t0 + t)} ${top - 5}V${top + R.length * h}"/><text class="ax" x="${x(t0 + t)}" y="13" text-anchor="${t ? 'middle' : 'start'}">${t}</text>`;
  R.forEach((r, i) => {
    const y = top + i * h + h / 2, txt = r[6].length > chars ? r[6].slice(0, chars - 1) + '…' : r[6], was = r[3] || r[2];
    s += `<rect class="hov" y="${y - h / 2}" width="${w}" height="${h}"/><text x="0" y="${y + 4.5}">${esc(txt)}</text><rect class="f" x="${x(Math.max(t0, r[1]))}" y="${y - 2.5}" width="${((r[2] - Math.max(t0, r[1])) * k).toFixed(1)}" height="5"/><path class="w" d="M${x(r[2])} ${y}H${x(r[5])}"/>`;
    s += r[3] ? `<rect class="e" x="${x(was)}" y="${y - 5}" width="${Math.max(3, (r[4] - was) * k).toFixed(1)}" height="10" rx="2"/>` : `<path class="c" d="M${x(was)} ${y - 5}l5 5-5 5-5-5z"/>`;
    s += `<circle class="c" cx="${x(r[5])}" cy="${y}" r="2.8"/>`;
  });
  el.innerHTML = s; el.rows = R; el.t0 = t0; $('cutl').textContent = f0 < t0 ? '（左端より前は省略）' : '';
}
const tip = (e, html) => { const t = $('tip'); if (!html) { t.style.display = 'none'; return; } t.innerHTML = html; t.style.display = 'block'; t.style.left = Math.min(e.clientX + 14, innerWidth - t.offsetWidth - 8) + 'px'; t.style.top = (e.clientY + t.offsetHeight + 24 > innerHeight ? e.clientY - t.offsetHeight - 12 : e.clientY + 16) + 'px'; };
$('flow').addEventListener('pointermove', e => {
  const el = $('flow'), i = Math.floor((e.clientY - el.getBoundingClientRect().top - 24) / 15), r = el.rows && el.rows[i];
  el.querySelectorAll('.hov').forEach((n, j) => n.classList.toggle('on', j === i)); if (!r) return tip(e);
  const t = v => num(v - el.t0);
  tip(e, `<b>${esc(r[6])}</b><br>番地 ${r[0].toString(16)}<br>取り込み ${r[1] < el.t0 ? `図の${el.t0 - r[1]}クロック前` : t(r[1])}、割り当て ${t(r[2])}、${r[3] ? `発行 ${t(r[3])}、完了 ${t(r[4])}` : '演算器は不要'}、確定 ${t(r[5])}クロック目`);
});
$('flow').addEventListener('pointerleave', e => { tip(e); $('flow').querySelectorAll('.on').forEach(n => n.classList.remove('on')); });

// ---- instructions per cycle over the run
const span = () => Math.max(own || sample || drafts[sel] ? 0 : PROGS[sel][3] || 0, scenes.length ? scenes[scenes.length - 1].end : 1);
function drawTime() {
  const el = $('time'), w = el.clientWidth; if (!w) return;
  const L = 22, B = 84, T = 8, X = span(), x = c => L + c / X * (w - L - 2), y = v => B - v / 8 * (B - T);
  let s = [0, 4, 8].map(v => `<path class="g" d="M${L} ${y(v)}H${w}"/><text class="ax" x="${L - 6}" y="${y(v) + 4.5}" text-anchor="end">${v}</text>`).join('');
  if (!scenes.length) s += `<text class="ax" x="${(w + L) / 2}" y="${y(4) - 8}" text-anchor="middle">実行するとここに出ます</text>`;
  let c = 0; scenes.forEach((q, i) => { const a = x(c), b = x(q.end); s += `<rect class="${i === shown ? 'now' : 'ar'}" x="${a.toFixed(1)}" y="${y(q.ipc).toFixed(1)}" width="${Math.max(1, b - a - (b - a > 4 ? 1 : 0)).toFixed(1)}" height="${(B - y(q.ipc)).toFixed(1)}"/>`; c = q.end; });
  if (scenes.length) s += `<text class="ax" x="${L}" y="101">0</text><text class="ax" x="${w}" y="101" text-anchor="end">${num(X)}クロック</text>`;
  el.innerHTML = s;
}
const nearest = e => { const r = $('time').getBoundingClientRect(), c = (e.clientX - r.left - 22) / (r.width - 24) * span(), i = scenes.findIndex(q => q.end > c); return i < 0 ? scenes.length - 1 : i; };
const show = i => { if (i < 0 || i >= scenes.length) return; follow = false; shown = i; $('pick').value = i; drawFlow(); drawTime(); };
$('time').addEventListener('pointermove', e => { if (!scenes.length) return; const q = scenes[nearest(e)]; if (e.buttons) show(nearest(e)); tip(e, `${num(q.at)}クロック目から<br>1クロックあたり <b>${q.ipc.toFixed(2)}</b> 命令`); });
$('time').addEventListener('pointerdown', e => { if (scenes.length) show(nearest(e)); });
$('time').addEventListener('pointerleave', e => tip(e));
$('pick').addEventListener('input', e => show(+e.target.value));

// ---- running
function stats(q) {
  $('ipc').textContent = (q.insts / q.cycles).toFixed(2); $('cyc').textContent = num(q.cycles); $('ins').textContent = num(q.insts); $('mis').textContent = q.branches ? (q.missed / q.branches * 100).toFixed(1) + '%' : '–';
  $('chk').textContent = `${num(q.insts)}命令の結果が、別に書いた参照モデルとすべて一致しています。`;
}
function finish(text) { busy = false; $('run').textContent = '実行する'; state(text); if (follow) { follow = false; } drawFlow(); drawTime(); }
async function run() {
  if (busy) { worker.postMessage({ t: 'stop' }); job++; return finish('止めました。'); }
  const id = ++job; busy = true; sample = false; scenes = []; shown = best = -1; follow = true; $('con').textContent = ''; $('pick').disabled = true; $('run').textContent = '止める'; state('実行中です。');
  try {
    $('err').innerHTML = ''; const elf = own ? own.data.slice(0) : await machineCode(sel); if (id !== job) return;
    worker.postMessage({ t: 'run', id, elf, fine: !!own || sel === MINE }, [elf]);
  } catch (e) {
    if (id !== job) return; finish(e.asm ? '機械語に直せませんでした。' : 'プログラムを読み込めませんでした。もう一度押してください。');
    if (e.asm) { if ($('edit').hidden) { opened[sel] = true; what(); } $('err').innerHTML = e.asm.map(q => `<li>${q.line ? q.line + '行目：' : ''}${esc(q.text)}</li>`).join(''); }
  }
}
function message(m) {
  if (m.id !== job) return;
  if (m.t === 'step') {
    scenes.push({ at: m.at, end: m.cycles, ipc: m.ipc, rows: m.rows }); stats(m);
    if (m.text) { const c = $('con'); c.textContent += m.text; c.scrollTop = c.scrollHeight; }
    const p = $('pick'); p.max = scenes.length - 1; p.disabled = false;
    if (follow && (scenes.length === 1 || performance.now() - drawn > 380)) { drawn = performance.now(); shown = scenes.length - 1; p.value = shown; drawFlow(); }
    drawTime();
  } else if (m.t === 'end') { if (follow) { best = shown = scenes.reduce((b, q, i) => q.rows.length > 20 && (b < 0 || q.ipc > scenes[b].ipc) ? i : b, -1); if (shown < 0) shown = scenes.reduce((b, q, i) => q.rows.length > scenes[b].rows.length ? i : b, 0); $('pick').value = shown; } finish(m.code ? `終了しました（終了コード${m.code}）。` : '終了しました。'); }
  else if (m.t === 'fail') finish(m.why === 'format' ? 'このファイルはRISC-VのELFとして読めませんでした。' : m.why === 'entry' ? '先頭番地が0x80000000のELFだけを動かせます。' : m.why === 'mismatch' ? '参照モデルと食い違うか、応答がなくなったので止めました。' : '回路が止まりました。ページを読み込み直してください。');
}
async function get(url, on) {
  const r = await fetch(url); if (!r.ok) throw Error(url + ' ' + r.status); if (!on || !r.body) return r.arrayBuffer();
  const rd = r.body.getReader(), parts = []; let n = 0; for (;;) { const { done, value } = await rd.read(); if (done) break; parts.push(value); n += value.length; on(n); } return new Blob(parts).arrayBuffer();
}
const boot = (make, wasm) => new Promise((ok, no) => { const w = make(); w.onerror = e => { w.terminate(); no(e); }; w.onmessage = e => { if (e.data.t === 'ready') { w.onerror = null; ok(w); } else { w.terminate(); no(Error(e.data.why)); } }; w.postMessage({ t: 'init', wasm }); });
async function load() {
  try {
    const wasm = await get('asura.wasm', n => state(`回路を読み込んでいます（${(n / 1048576).toFixed(1)} / 2.3 MB）。`)); state('回路を組み立てています。');
    worker = await boot(() => new Worker('worker.js'), wasm).catch(async () => {
      const src = await Promise.all(['asura.js', 'worker.js'].map(async u => (await fetch(u)).text())); return boot(() => new Worker(URL.createObjectURL(new Blob([src.join('\n')], { type: 'text/javascript' }))), wasm);
    });
    worker.onmessage = e => message(e.data); $('run').disabled = false; state('動かせます。');
    if (!matchMedia('(prefers-reduced-motion:reduce)').matches && !document.hidden) run();
  } catch (e) { state('この環境では回路を動かせませんでした。図は記録した例です。'); }
}
$('run').addEventListener('click', run);
$('progs').addEventListener('click', e => {
  if (e.target.name !== 'prog' || (+e.target.value === sel && !own)) return; sel = +e.target.value; own = null; what(); if (!worker) return;
  if (busy) run(); if (sel !== MINE) run(); else state('書けたら「実行する」を押してください。');
});
$('file').addEventListener('change', async e => { const f = e.target.files[0]; e.target.value = ''; if (!f) return; own = { name: f.name, data: await f.arrayBuffer() }; what(); if (worker) { if (busy) run(); run(); } });

// ---------------------------------------------------------------- comparisons
const L = 'https://linuxgizmos.com/', CM = [
  ['ASURA', 'この設計、シミュレーション', 14.5, ''], ['Intel Xeon', '同じ設定で実測', 9.5, ''],
  ['Andes AX65', '2022年', 9.25, 'https://www.allaboutcircuits.com/news/andes-introduces-risc-v-out-of-order-superscalar-multicore-processor/'],
  ['SpacemiT X100', '2025年', 7.7, 'https://www.cnx-software.com/2025/07/22/three-high-performance-risc-v-processors-to-watch-in-h2-2025-ultrarisc-ur-dp1000-zizhe-a210-and-spacemit-k3/'],
  ['StarFive Dubhe', '2021年', 7.6, L + 'two-64-bit-risc-v-cores-debut-starfive-dubhe-and-cas-nanhu/'],
  ['XuanTie C910', '2019年', 7.1, L + 'risc-v-gains-new-performance-leader-with-alibabas-16-core-xt-910/'],
  ['SonicBOOM', '2020年、UCバークレー', 6.2, 'https://people.eecs.berkeley.edu/%7Ekrste/papers/SonicBOOM-CARRV2020.pdf'],
  ['SiFive U74', '2018年', 5.1, L + 'risc-v-gains-new-performance-leader-with-alibabas-16-core-xt-910/'],
];
$('cm').tBodies[0].innerHTML = CM.map((r, i) => `<tr class="${i ? '' : 'on'}"><th scope="row">${r[3] ? `<a href="${r[3]}">${r[0]}</a>` : r[0]}<small>${r[1]}</small></th><td class="b"><i style="width:${r[2] / 14.5 * 100}%"></i></td><td class="v">${r[2]}</td></tr>`).join('');
const JP = { crc32: '誤り検出符号', edn: '信号処理のフィルター', qrduino: 'QRコードを作る', xgboost: '決定木で予測する', tarfind: 'tarの中を探す', ud: '連立方程式（LU分解）', 'sglib-combined': 'リストや木の操作', 'nettle-sha256': 'ハッシュ関数SHA-256', 'aha-mont64': '64ビットの剰余乗算', nsichneu: 'ペトリネットの模擬', depthconv: '画像の畳み込み', huffbench: 'ハフマン符号', 'matmult-int': '整数の行列積', wikisort: '安定な並べ替え', 'nettle-aes': '暗号AES', picojpeg: 'JPEGを開く', md5sum: 'ハッシュ関数MD5', statemate: '自動車の制御コード', slre: '正規表現の照合' };
const EMB = @@EMB@@;
$('emb').tBodies[0].innerHTML = EMB.map(r => { const q = r[2] / r[1]; return `<tr class="${q >= 1 ? 'on' : ''}"><th scope="row">${JP[r[0]]}<small>${r[0]}</small></th><td class="b"><i style="width:${(q * 50).toFixed(1)}%"></i><span class="m">${num(r[1])} / ${num(r[2])}</span></td><td class="v">${q.toFixed(2)}</td><td class="n">${num(r[1])}</td><td class="n">${num(r[2])}</td></tr>`; }).join('');
const ST = [
  [8.3, '最初に動いた版', ''], [9.3, 'コンパイラを新しくした', 'GCC 13からGCC 14へ。回路は変えていません'],
  [11.1, '前の結果をすぐ使う計算の待ちを縮めた', '続きの2つの計算を一度に実行し、読み出した値を3クロックで次の読み出しに渡す'],
  [11.7, '分岐のあとの空きをなくした', '行き先を1クロックで予測し、続けて取り込む'], [12.2, '好きな位置から取り込めるようにした', '32バイトの区切りをまたいでも途切れない'],
  [12.8, '整数の計算を1クロックに6個まで送り出す', '待ち行列3本から2個ずつ'], [13.9, '読み出しの待ち行列を広げた', '80個まで待たせられる'],
  [14.5, '1クロックに2か所から取り込む', '分岐を1クロックに2回またげる'],
];
$('st').tBodies[0].innerHTML = ST.map((r, i) => `<tr class="${i === ST.length - 1 ? 'on' : ''}"><th scope="row">${r[1]}${r[2] ? `<small>${r[2]}</small>` : ''}</th><td class="b"><i style="width:${(r[0] / 14.5 * 100).toFixed(1)}%"></i></td><td class="v">${r[0].toFixed(1)}</td></tr>`).join('');

// ---------------------------------------------------------------- structure
const q = (name, n) => `<div class="q"><span>${name} ${n}</span><u style="--n:${n / 8};width:${(n / 256 * 100).toFixed(2)}%"></u></div>`, sq = (name, n) => `<div class="q sq"><span>${name} ${n}</span><b>${'<s></s>'.repeat(n)}</b></div>`;
const PIPE = [
  ['取り込み（フェッチ）', '分岐の行き先を2回分先まで予測し、1クロックに2か所から32バイトずつ読み出します。予測には、最長240ビットの分岐の履歴を見る7枚の表（TAGE）などを使います。命令キャッシュは64KBです。', q('取り込み済みの命令', 96)],
  8,
  ['割り当て（リネーム）', '命令ごとに新しいレジスタを割り当て、名前が重なっているだけの待ち合わせを消します。コピー命令はここで終わります。書いたばかりの値を読む命令には、書いた側のレジスタを先に渡します。これを止めて測ると、Embenchは平均で7%、誤り検出符号（crc32）は80%多くクロックがかかりました。', q('整数レジスタ', 256) + q('浮動小数点レジスタ', 192)],
  8,
  ['順番待ち（発行キュー）', '材料がそろった命令から、プログラムの順に関係なく送り出します。', q('整数', 96) + q('読み出し', 80) + q('書き込み', 64) + q('浮動小数点', 48)],
  15,
  ['実行', 'データキャッシュは48KB、その下に2MBの二次キャッシュがあります。境界をまたぐ読み書きも、割り算や平方根も、すべて回路が処理します。', sq('整数', 6) + sq('読み出し', 3) + sq('書き込み', 2) + sq('浮動小数点', 2)],
  0,
  ['確定（コミット）', '結果をプログラムの順に戻します。1クロックに8命令まで確定でき、予測が外れたときは10クロックで正しい道に戻ります。', q('並べ替え中の命令', 256)],
];
$('pipe').innerHTML = PIPE.map(r => Array.isArray(r) ? `<li><div><h3>${r[0]}</h3><p>${r[1]}</p></div><div>${r[2]}</div></li>` : `<li class="rate">${r ? `1クロックに${r}個まで` : '終わった順に'}</li>`).join('');

$('copy').addEventListener('click', async () => { try { await navigator.clipboard.writeText($('cmd').textContent); $('cpd').textContent = 'コピーしました'; } catch (e) { const s = getSelection(); s.selectAllChildren($('cmd')); $('cpd').textContent = '選択しました。コピーの操作をしてください'; } });
const seen = new ResizeObserver(() => { drawFlow(); drawTime(); }); seen.observe($('flow')); seen.observe($('time'));
what(); drawFlow(); drawTime(); load();
}
