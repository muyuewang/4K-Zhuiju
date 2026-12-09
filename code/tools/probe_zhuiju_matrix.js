// 橘汁源「指定剧集 × 全部线路」实测探针。
//
// 为什么单开一个 node 脚本：
//   橘汁所有接口是 protobuf（hex 请求体 + bin 响应 + RSA 签名），
//   Python 侧复刻签名和 pb 解析的成本远高于直接用脚本自己的 sign/parse*。
//   这里用 vm 把 config/plugins/zhuiju.js 跑起来，喂真实响应给它解析，
//   和 App 内 QuickJS 的路径一致。
//
// 用法：
//   node code/tools/probe_zhuiju_matrix.js
//   KWS="凡人修仙传,第二个信号" node code/tools/probe_zhuiju_matrix.js
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const crypto = require('crypto');

const root = path.resolve(__dirname, '../..');
const BASE = 'http://juziappcc.hzhcbkj.cn';
const UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const KWS = (process.env.KWS || '凡人修仙传,第二个信号').split(',').map((s) => s.trim()).filter(Boolean);
const OUT = path.join(root, 'dist', 'probe', `zhuiju_matrix_${Date.now()}.json`);

// ---------- 复刻宿主注入的加密原语 ----------
const host = {
  aesEcbEncrypt({ key, keyFmt = 'utf8', plain, plainFmt = 'utf8', outFmt = 'base64' }) {
    const k = Buffer.from(key, keyFmt === 'hex' ? 'hex' : 'utf8');
    const p = Buffer.from(plain, plainFmt === 'hex' ? 'hex' : 'utf8');
    const c = crypto.createCipheriv('aes-256-ecb', k, null);
    c.setAutoPadding(true);
    const out = Buffer.concat([c.update(p), c.final()]);
    return outFmt === 'hex' ? out.toString('hex') : out.toString('base64');
  },
  rsaEncrypt({ nHex, e = '65537', data, dataFmt = 'utf8', outFmt = 'base64' }) {
    const nBuf = Buffer.from(nHex, 'hex');
    const key = crypto.createPublicKey({
      key: { kty: 'RSA', n: nBuf.toString('base64url'), e: Buffer.from([0x01, 0x00, 0x01]).toString('base64url') },
      format: 'jwk',
    });
    const d = Buffer.from(data, dataFmt === 'hex' ? 'hex' : 'utf8');
    const out = crypto.publicEncrypt({ key, padding: crypto.constants.RSA_PKCS1_PADDING }, d);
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
  b64d(s, fmt = 'utf8') { const b = Buffer.from(s, 'base64'); return fmt === 'hex' ? b.toString('hex') : b.toString('utf8'); },
};

const code = fs.readFileSync(path.join(root, 'config/plugins/zhuiju.js'), 'utf8');
const sandbox = { host, console, TextDecoder, TextEncoder, atob, btoa };
vm.createContext(sandbox);
vm.runInContext(code, sandbox);

const ctx = { baseUrl: BASE, vars: {}, sourceId: 'zhuiju' };

// ---------- 请求 ----------
async function call(pathname, query) {
  const qs = new URLSearchParams(query).toString();
  const url = `${BASE}${pathname}?${qs}`;
  const signed = sandbox.sign({ url, method: 'POST', query, headers: {}, body: '', vars: {}, ctx });
  const t0 = Date.now();
  try {
    const res = await fetch(url, {
      method: 'POST',
      headers: signed.headers,
      body: Buffer.from(signed.body || '', 'hex'),
      signal: AbortSignal.timeout(45000),
    });
    const buf = Buffer.from(await res.arrayBuffer());
    return { status: res.status, ms: Date.now() - t0, bytes: buf };
  } catch (e) {
    return { status: -1, ms: Date.now() - t0, bytes: Buffer.alloc(0), err: String(e).slice(0, 90) };
  }
}

function pbHead(buf) {
  let i = 0; const out = { code: null, msg: '' };
  try {
    if (buf[i] === 0x08) {
      i++; let v = 0, sh = 0, b;
      do { b = buf[i++]; v |= (b & 0x7f) << sh; sh += 7; } while (b & 0x80);
      out.code = v;
    }
    if (buf[i] === 0x12) {
      i++; let ln = 0, sh = 0, b;
      do { b = buf[i++]; ln |= (b & 0x7f) << sh; sh += 7; } while (b & 0x80);
      out.msg = buf.slice(i, i + ln).toString('utf8');
    }
  } catch (e) { /* 非 ApiResult */ }
  return out;
}

function norm(s) {
  return String(s || '').toLowerCase()
    .replace(/[\s\-_:：·,，.。!！?？()（）\[\]【】《》"'’“”|/\\]/g, '');
}

function pick(items, kw) {
  const nk = norm(kw);
  if (!items || !items.length) return [null, '搜索无结果'];
  let hit = items.find((x) => norm(x.name) === nk);
  if (hit) return [hit, 'exact'];
  const cand = items.filter((x) => norm(x.name).includes(nk));
  if (cand.length) { cand.sort((a, b) => norm(a.name).length - norm(b.name).length); return [cand[0], 'contains']; }
  return [null, '无同名/近似条目'];
}

// ---------- 播放探测 ----------
async function probeMedia(url, referer) {
  const h = { 'User-Agent': UA, 'Referer': referer || BASE + '/', 'Accept': '*/*' };
  const t0 = Date.now();
  let res, buf;
  try {
    res = await fetch(url, { headers: { ...h, Range: 'bytes=0-4095' }, signal: AbortSignal.timeout(22000) });
    buf = Buffer.from(await res.arrayBuffer());
  } catch (e) {
    return { status: -1, err: String(e).slice(0, 80), ok: false, note: '连接失败' };
  }
  const ttfb = Date.now() - t0;
  const ct = (res.headers.get('content-type') || '').toLowerCase();
  const txt = buf.toString('utf8');
  const isM3u8 = ct.includes('mpegurl') || txt.includes('#EXTM3U') || url.split('?')[0].toLowerCase().endsWith('.m3u8');
  const out = { status: res.status, ttfb, ctype: ct.slice(0, 40), size: buf.length, kind: '', ok: false, seg: null, note: '' };
  if (res.status !== 200 && res.status !== 206) { out.note = 'HTTP ' + res.status; return out; }

  if (isM3u8) {
    out.kind = 'm3u8';
    let full = txt;
    if (!full.includes('#EXTM3U')) {
      try {
        const r2 = await fetch(url, { headers: h, signal: AbortSignal.timeout(22000) });
        full = await r2.text();
      } catch (e) { out.note = '清单二次请求失败'; return out; }
    }
    if (!full.includes('#EXTM3U')) { out.note = '返回内容不是 m3u8（' + (ct || '无类型') + '）'; return out; }
    out.ok = true;
    const lines = full.split('\n').map((x) => x.trim()).filter((x) => x && !x.startsWith('#'));
    if (lines.length) {
      let su = lines[0];
      try { su = new URL(su, url).toString(); } catch (e) { /* 保持原样 */ }
      try {
        const sr = await fetch(su, { headers: { ...h, Range: 'bytes=0-1023' }, signal: AbortSignal.timeout(22000) });
        const sb = Buffer.from(await sr.arrayBuffer());
        out.seg = { status: sr.status, size: sb.length };
        if (sr.status !== 200 && sr.status !== 206) { out.ok = false; out.note = '分片不可取 HTTP ' + sr.status; }
      } catch (e) { out.ok = false; out.note = '分片不可达'; }
    } else {
      out.ok = false; out.note = '清单里没有分片';
    }
    return out;
  }
  if (ct.includes('video/') || ct.includes('octet-stream') || /\.mp4/.test(url.split('?')[0].toLowerCase())) {
    out.kind = 'mp4'; out.ok = buf.length > 0; if (!out.ok) out.note = '空响应';
    return out;
  }
  if (ct.includes('text/html')) { out.kind = 'html'; out.note = '拿到网页不是媒体流'; return out; }
  if (ct.startsWith('image/')) { out.kind = 'image'; out.note = '返回的是图片不是视频'; return out; }
  out.kind = ct || 'unknown';
  out.ok = buf.length > 0;
  return out;
}

async function mapLimit(items, limit, fn) {
  const out = new Array(items.length);
  let idx = 0;
  async function worker() {
    while (true) {
      const i = idx++;
      if (i >= items.length) return;
      out[i] = await fn(items[i], i);
    }
  }
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, worker));
  return out;
}

// ---------- 主流程 ----------
(async () => {
  const results = [];
  for (const kw of KWS) {
    const t = { keyword: kw };
    const sr = await call('/api/proto/v5/drama/search', { page: '1', pagesize: '20', searchKeys: kw });
    t.search = { status: sr.status, ms: sr.ms, size: sr.bytes.length, err: sr.err };
    if (sr.status !== 200 || sr.bytes.length < 20) {
      t.error = '搜索失败 HTTP ' + sr.status + ' ' + (sr.err || '');
      results.push(t); console.log(`[${kw}] ${t.error}`); continue;
    }
    const h = pbHead(sr.bytes);
    t.search.code = h.code; t.search.msg = h.msg;
    let items = [];
    try {
      items = sandbox.parseList(sr.bytes.toString('base64'), ctx).items || [];
    } catch (e) { t.error = 'parseList 异常: ' + e.message; results.push(t); continue; }
    t.search.items = items.length;

    const [item, why] = pick(items, kw);
    t.matchType = why;
    if (!item) {
      t.error = '未命中：' + why;
      t.sample = items.slice(0, 5).map((x) => x.name);
      results.push(t);
      console.log(`[${kw}] 未命中 ${why}，共 ${items.length} 条`);
      continue;
    }
    t.matched = { id: item.id, name: item.name, year: item.year, remark: item.remark };

    const dr = await call('/api/proto/v5/drama/getDetail', { id: String(item.id) });
    t.detail = { status: dr.status, ms: dr.ms, size: dr.bytes.length };
    if (dr.status !== 200) { t.error = '详情 HTTP ' + dr.status; results.push(t); continue; }
    let det = { lines: [] };
    try {
      det = sandbox.parseDetail(dr.bytes.toString('base64'), { ...ctx, dramaId: String(item.id) });
    } catch (e) { t.error = 'parseDetail 异常: ' + e.message; results.push(t); continue; }
    t.meta = { name: det.name, area: det.area, year: det.year, remark: det.remark };

    const lines = (det.lines || []).filter((l) => l.episodes && l.episodes.length);
    t.lineCount = lines.length;
    if (!lines.length) { t.error = '详情无线路线路'; results.push(t); continue; }

    const rows = await mapLimit(lines, 4, async (l) => {
      const ep = l.episodes[0];
      const row = { line: l.line, eps: l.episodes.length, ep: ep.name };
      const playFrom = l.line;
      const playUrl = ep.url || ep.token || '';
      const ur = await call('/api/proto/v5/videoUsableUrl', { vodPlayFrom: playFrom, playUrl });
      row.resolve = { status: ur.status, ms: ur.ms };
      if (ur.status !== 200) { row.ok = false; row.note = '取址 HTTP ' + ur.status; return row; }
      const hd = pbHead(ur.bytes);
      row.resolve.code = hd.code; row.resolve.msg = hd.msg;
      let rv = {};
      try {
        rv = sandbox.parseResolve(ur.bytes.toString('base64'), { ...ctx, line: playFrom }) || {};
      } catch (e) { row.ok = false; row.note = 'parseResolve 异常'; return row; }
      if (!rv.url) {
        row.ok = false;
        row.note = rv.error || hd.msg || ('取址无地址 code=' + hd.code);
        return row;
      }
      row.playUrl = rv.url.slice(0, 220);
      const pm = await probeMedia(rv.url, BASE + '/');
      row.play = { status: pm.status, ttfb: pm.ttfb, ms: pm.ms, ctype: pm.ctype, kind: pm.kind, seg: pm.seg };
      row.ok = pm.ok;
      row.note = pm.note || '';
      return row;
    });

    t.lines = rows;
    t.lineStats = {
      total: rows.length,
      ok: rows.filter((x) => x.ok).length,
      tested: rows.filter((x) => x.play).length,
    };
    results.push(t);
    console.log(`[${kw}] ${item.name} 线路 ${rows.length}，可播 ${t.lineStats.ok}`);
    rows.forEach((x) => {
      const p = x.play || {};
      console.log('   ' + String(x.line).padEnd(16) + ' ' + (x.ok ? '✅' : '❌') +
        ' ' + (p.status !== undefined ? p.status : '-') +
        ' ' + (p.ttfb !== undefined ? p.ttfb + 'ms' : '') + ' ' + (x.note || ''));
    });
  }

  fs.mkdirSync(path.dirname(OUT), { recursive: true });
  fs.writeFileSync(OUT, JSON.stringify({ at: new Date().toISOString(), base: BASE, results }, null, 1));
  console.log('\n明细：' + OUT);
})().catch((e) => {
  console.error('失败：', e && e.stack ? e.stack : e);
  process.exitCode = 1;
});
