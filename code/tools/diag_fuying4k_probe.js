// 复现 4K路线（fuying4k）线路探活：解析出的地址到底是什么类型，
// 以及 App 的探针会怎么判它。
//
// 用法：node code/tools/diag_fuying4k_probe.js "时光代理人"
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const root = path.resolve(__dirname, '../..');
const BASE = 'https://feikuju.com';
const HEADERS = {
  'Accept': 'application/json',
  'Referer': 'https://feikuju.com/',
  'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    + '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
};

const code = fs.readFileSync(path.join(root, 'config/plugins/fuying4k.js'), 'utf8');
const sandbox = { console, b64e: (s) => Buffer.from(s).toString('base64'), b64d: (s) => Buffer.from(s, 'base64').toString('utf8') };
vm.createContext(sandbox);
vm.runInContext(code, sandbox);

const UA = 'Mozilla/5.0 (Linux; Android 9; SM-N9700) AppleWebKit/537.36 '
  + '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

async function get(query) {
  const url = `${BASE}/api/fuyingapi.php?${new URLSearchParams(query)}`;
  const res = await fetch(url, { headers: HEADERS, signal: AbortSignal.timeout(20000) });
  return await res.text();
}

async function probeMedia(url, depth = 0) {
  const t0 = Date.now();
  let res;
  try {
    res = await fetch(url, {
      headers: { 'User-Agent': UA, 'Accept': '*/*', 'Range': 'bytes=0-16383' },
      redirect: 'follow',
      signal: AbortSignal.timeout(4000),
    });
  } catch (e) {
    return { ok: false, note: '连接失败 ' + e.message, ms: Date.now() - t0, ct: '' };
  }
  const ct = (res.headers.get('content-type') || '').toLowerCase();
  const buf = Buffer.from(await res.arrayBuffer().catch(() => Buffer.alloc(0)));
  const text = buf.toString('utf8');
  const head = text.trimStart();
  const ms = Date.now() - t0;
  if (res.status >= 400) return { ok: false, note: `HTTP ${res.status}`, ms, ct };
  if (ct.startsWith('image/')) return { ok: false, note: '返回图片', ms, ct };
  if (ct.includes('html') || head.startsWith('<'))
    return { ok: false, note: '返回网页/XML', ms, ct, sniff: head.slice(0, 80) };
  if (ct.includes('json')) return { ok: false, note: '返回接口数据', ms, ct };
  const isHls = ct.includes('mpegurl') || text.includes('#EXTM3U');
  if (!isHls) return { ok: true, note: '直链', ms, ct, size: buf.length };
  if (depth >= 2) return { ok: true, note: '清单到底', ms, ct };
  const line = text.split(/\r?\n/).find((l) => { const s = l.trim(); return s && !s.startsWith('#'); });
  if (!line) return { ok: false, note: '清单无分片', ms, ct };
  const r2 = await probeMedia(new URL(line.trim(), url).toString(), depth + 1);
  return { ...r2, note: (text.includes('#EXT-X-STREAM-INF') ? '主清单→' : '分片→') + r2.note, ms };
}

(async () => {
  const kw = process.argv[2] || '时光代理人';
  const body = await get({ fy: '4k', ac: 'detail', wd: kw, pg: '1' });
  const data = JSON.parse(body);
  const items = data.list || [];
  const hit = items.find((it) => (it.vod_name || '').includes(kw)) || items[0];
  if (!hit) { console.log('搜不到', kw); return; }
  console.log('命中:', hit.vod_name, '(', hit.vod_id, ')  from=', hit.vod_play_from);

  const det = sandbox.parseDetail(await get({ fy: '4k', ac: 'detail', ids: hit.vod_id }), { baseUrl: BASE });
  console.log('线路:', det.lines.map((l) => `${l.line}(${l.episodes.length})`).join(' '), '\n');

  if (process.argv.includes('--url-only')) {
    for (const line of det.lines) {
      const ep = line.episodes[0];
      if (!ep) continue;
      const r = sandbox.parseResolve(await get({ fy: '4k', url: ep.url || ep.token }), { baseUrl: BASE });
      console.log(`${line.line}\t${r.url || '(失败)'}`);
    }
    return;
  }

  for (const line of det.lines) {
    const ep = line.episodes[0];
    if (!ep) continue;
    const rBody = await get({ fy: '4k', url: ep.url || ep.token });
    let r;
    try { r = sandbox.parseResolve(rBody, { baseUrl: BASE }); } catch (e) { r = { error: e.message }; }
    const url = r.url || '';
    if (!url.startsWith('http')) { console.log(`${line.line.padEnd(10)} 取址失败 ${r.error || '(空)'} ${rBody.slice(0, 100)}`); continue; }
    const p = await probeMedia(url);
    console.log(`${p.ok ? '✓' : '✗'} ${line.line.padEnd(10)} ${String(p.ms).padStart(5)}ms ct=${p.ct || '-'}`
      + `  ${p.note}  ${url.slice(0, 70)}`);
    if (p.sniff) console.log('    首段:', p.sniff.replace(/\s+/g, ' '));
  }
})().catch((e) => { console.error('失败:', e.message); process.exitCode = 1; });
