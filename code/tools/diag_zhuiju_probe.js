// 复现 App 详情页「线路探活」的判定过程（橘汁），回答「为什么面板说整源不可播、
// 但点进去几秒就能播」。
//
// 与 App 侧 `lib/core/line_probe.dart` 的 `probeMedia` 口径一致：
//   GET + Range: bytes=0-16383，只带 UA 与 Accept: */*，绝不发 Referer；
//   2xx 且不是 image/html/json 才算通；m3u8 再往下钻一层取第一个分片。
//
// 用法：node code/tools/diag_zhuiju_probe.js "时光代理人"
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const crypto = require('crypto');

const root = path.resolve(__dirname, '../..');
const BASE = process.env.ZHUIJU_BASE || 'https://vip1.hzhcbkj.cn';

const host = {
  aesEcbEncrypt({ key, keyFmt = 'utf8', plain, plainFmt = 'utf8', outFmt = 'base64' }) {
    const k = Buffer.from(key, keyFmt === 'hex' ? 'hex' : 'utf8');
    const p = Buffer.from(plain, plainFmt === 'hex' ? 'hex' : 'utf8');
    const c = crypto.createCipheriv('aes-256-ecb', k, null);
    const out = Buffer.concat([c.update(p), c.final()]);
    return outFmt === 'hex' ? out.toString('hex') : out.toString('base64');
  },
  rsaEncrypt({ nHex, e = '65537', data, dataFmt = 'utf8', outFmt = 'base64' }) {
    const key = crypto.createPublicKey({
      key: {
        kty: 'RSA',
        n: Buffer.from(nHex, 'hex').toString('base64url'),
        e: Buffer.from([0x01, 0x00, 0x01]).toString('base64url'),
      },
      format: 'jwk',
    });
    const out = crypto.publicEncrypt(
      { key, padding: crypto.constants.RSA_PKCS1_PADDING },
      Buffer.from(data, dataFmt === 'hex' ? 'hex' : 'utf8'));
    return outFmt === 'hex' ? out.toString('hex') : out.toString('base64');
  },
  randomAlnum(n) {
    const chars = '1234567890ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
    const b = crypto.randomBytes(n);
    let s = '';
    for (let i = 0; i < n; i++) s += chars[b[i] % chars.length];
    return s;
  },
  hex(text, fmt) { return Buffer.from(text, fmt === 'hex' ? 'hex' : 'utf8').toString('hex'); },
  b64e(s, fmt) { return Buffer.from(s, fmt === 'hex' ? 'hex' : 'utf8').toString('base64'); },
  b64d(s, fmt = 'utf8') {
    const b = Buffer.from(s, 'base64');
    return fmt === 'hex' ? b.toString('hex') : b.toString('utf8');
  },
};

const code = fs.readFileSync(path.join(root, 'config/plugins/zhuiju.js'), 'utf8');
const sandbox = { host, console };
vm.createContext(sandbox);
vm.runInContext(code, sandbox);
const ctx = { baseUrl: BASE, vars: {}, sourceId: 'zhuiju' };

const UA = 'Mozilla/5.0 (Linux; Android 9; SM-N9700) AppleWebKit/537.36 '
  + '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

async function call(pathname, query) {
  const url = `${BASE}${pathname}?${new URLSearchParams(query).toString()}`;
  const signed = sandbox.sign({ url, method: 'POST', query, headers: {}, body: '', vars: {}, ctx });
  const res = await fetch(url, {
    method: 'POST', headers: signed.headers,
    body: Buffer.from(signed.body || '', 'hex'),
  });
  return Buffer.from(await res.arrayBuffer());
}

// ---- 与 line_probe.dart 一致的媒体探测 ----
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
    return { ok: false, note: '返回网页/XML', ms, ct, sniff: head.slice(0, 60) };
  if (ct.includes('json')) return { ok: false, note: '返回接口数据', ms, ct };

  const isHls = ct.includes('mpegurl') || text.includes('#EXTM3U');
  if (!isHls) return { ok: true, note: '直链', ms, ct, size: buf.length };

  if (depth >= 2) return { ok: true, note: '清单层数到底已通', ms, ct };
  const line = text.split(/\r?\n/).find((l) => { const s = l.trim(); return s && !s.startsWith('#'); });
  if (!line) return { ok: false, note: '清单无分片', ms, ct };
  const next = new URL(line.trim(), url).toString();
  const isMaster = text.includes('#EXT-X-STREAM-INF');
  const r2 = await probeMedia(next, depth + 1);
  return { ...r2, note: (isMaster ? '主清单→' : '分片→') + r2.note, ms };
}

(async () => {
  const kw = process.argv[2] || '时光代理人';
  const sBuf = await call('/api/proto/v5/drama/search', { page: '1', pagesize: '20', searchKeys: kw });
  const list = sandbox.parseList(sBuf.toString('base64'), ctx);
  const hit = (list.items || []).find((d) => (d.name || '').includes(kw)) || (list.items || [])[0];
  if (!hit) { console.log('搜不到', kw); return; }
  console.log('命中:', hit.name, '(', hit.id, ')  year=', hit.year);

  const detBuf = await call('/api/proto/v5/drama/getDetail', { id: hit.id });
  const det = sandbox.parseDetail(detBuf.toString('base64'), { ...ctx, dramaId: hit.id });
  console.log('集数:', (det.lines[0] || { episodes: [] }).episodes.length,
    '| 线路:', det.lines.map((l) => `${l.line}(${l.episodes.length})`).join(' '), '\n');

  for (const line of det.lines) {
    const ep = line.episodes[0];
    if (!ep) continue;
    let resolved;
    try {
      const r = await call('/api/proto/v5/videoUsableUrl',
        { vodPlayFrom: line.line, playUrl: ep.url || ep.token });
      resolved = sandbox.parseResolve(r.toString('base64'), { ...ctx, line: line.line });
    } catch (e) {
      console.log(`${line.line.padEnd(12)} 取址异常 ${e.message}`);
      continue;
    }
    const url = resolved.url || '';
    if (!url.startsWith('http')) {
      console.log(`${line.line.padEnd(12)} 取址失败 ${resolved.error || '(空)'}`);
      continue;
    }
    const p = await probeMedia(url);
    const tag = p.ok ? '✓' : '✗';
    console.log(`${tag} ${line.line.padEnd(12)} ${String(p.ms).padStart(5)}ms  ct=${p.ct || '-'}`
      + `  ${p.note}  ${url.slice(0, 60)}`);
    if (p.sniff) console.log('     首段:', p.sniff.replace(/\s+/g, ' '));
  }
})().catch((e) => { console.error('失败:', e.message); process.exitCode = 1; });
