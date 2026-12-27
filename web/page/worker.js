// Runs the ASURA core (RTL compiled to WebAssembly) away from the page's own thread.
// in : {t:'init', wasm}  {t:'run', id, elf, fine}  {t:'stop'}      fine: short steps at the start, for small programs
// out: {t:'ready'}  {t:'step', ...}  {t:'end', id, code}  {t:'fail', id, why}
if (typeof Asura === 'undefined') importScripts('asura.js');
const STEP = 3000, WINDOW = 170, ROWS = 36;      // cycles per step, cycles recorded at the start of each step, instructions kept
let M, f, current = 0;

async function init(wasm) {
  M = await Asura({ wasmBinary: wasm, print() {}, printErr() {} });
  const w = (name, ret, args) => M.cwrap(name, ret, args), n = 'number';
  f = {
    buf: w('asura_buf', n, [n]), load: w('asura_load', n, [n, n]), run: w('asura_run', n, [n]), stat: w('asura_stat', n, [n]), text: w('asura_console', n, []),
    capture: w('asura_capture', null, [n, n]), count: w('asura_pipe_n', n, []), pipe: w('asura_pipe', n, []), disasm: w('asura_disasm', 'string', [n]),
  };
}

// instructions fetched after the recording began: [address, fetch, rename, issue (0: needed no execution unit), done, commit, text]
function rows(lo) {
  const out = [], n = f.count(), q = f.pipe() >> 2;
  for (let i = 0; i < n && out.length < ROWS; i++) {
    const a = M.HEAP32.subarray(q + 6 * i, q + 6 * i + 6);
    if (a[1] > lo) out.push([a[0] >>> 0, a[1] - lo, a[2] - lo, a[3] ? a[3] - lo : 0, a[4] - lo, a[5] - lo, f.disasm(a[0] >>> 0)]);
  }
  return out;
}

function start(id, elf, fine) {
  const bytes = new Uint8Array(elf), p = f.buf(bytes.length); M.HEAPU8.set(bytes, p);
  const bad = f.load(p, bytes.length);
  if (bad) return postMessage({ t: 'fail', id, why: bad === 1 ? 'format' : 'entry' });
  let c0 = 0, i0 = 0; const utf8 = new TextDecoder(), text = () => { const p = f.text(); let q = p; while (M.HEAPU8[q]) q++; return utf8.decode(M.HEAPU8.slice(p, q), { stream: true }); };
  const step = () => {
    if (id !== current) return;
    const at = f.stat(0) + 2; const n = fine && at < 4000 ? 200 : STEP; f.capture(at, Math.min(n, WINDOW));
    const state = f.run(n), c = f.stat(0), i = f.stat(1);
    postMessage({ t: 'step', id, at, cycles: c, insts: i, ipc: (i - i0) / (c - c0), rows: rows(at), text: text(), branches: f.stat(2), missed: f.stat(3), renamed: f.stat(5) });
    c0 = c; i0 = i;
    if (state === 0) setTimeout(step, 0); else postMessage(state === 1 ? { t: 'end', id, code: f.stat(4) } : { t: 'fail', id, why: 'mismatch' });
  };
  step();
}

onmessage = async e => {
  const m = e.data;
  try {
    if (m.t === 'init') { await init(m.wasm); postMessage({ t: 'ready' }); }
    else if (m.t === 'run') { current = m.id; start(m.id, m.elf, m.fine); }
    else if (m.t === 'stop') current = 0;
  } catch (err) { postMessage({ t: 'fail', id: current, why: String(err && err.message || err) }); current = 0; }
};
