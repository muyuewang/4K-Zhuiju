// 诊断：dump 详情里「一条剧集」的全部 protobuf 字段，用来校准集名字段号。
//
//   node code/tools/diag_zhuiju_video_fields.js 383724
//   node code/tools/diag_zhuiju_video_fields.js 223354   # CCTV 直播
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const crypto = require('crypto');

const root = path.resolve(__dirname, '../..');
const BASE = 'http://juziappcc.hzhcbkj.cn';
const ID = process.argv[2] || '383724';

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

async function call(pathname, query) {
  const url = `${BASE}${pathname}?${new URLSearchParams(query).toString()}`;
  const signed = sandbox.sign({ url, method: 'POST', query, headers: {}, body: '', vars: {}, ctx });
  const res = await fetch(url, {
    method: 'POST', headers: signed.headers,
    body: Buffer.from(signed.body || '', 'hex'),
  });
  return Buffer.from(await res.arrayBuffer());
}

function parse(buf) {
  const out = [];
  let i = 0;
  const readVar = () => {
    let v = 0, sh = 0, b;
    do { b = buf[i++]; v += (b & 0x7f) * Math.pow(2, sh); sh += 7; } while (b & 0x80);
    return v;
  };
  while (i < buf.length) {
    const tag = readVar();
    const no = Math.floor(tag / 8), wt = tag % 8;
    if (no === 0) break;
    if (wt === 0) out.push({ no, wt, v: readVar() });
    else if (wt === 2) { const len = readVar(); out.push({ no, wt, b: buf.slice(i, i + len) }); i += len; }
    else if (wt === 5) { i += 4; }
    else if (wt === 1) { i += 8; }
    else break;
  }
  return out;
}

const txt = (b) => {
  const t = b.toString('utf8');
  return /^[\x20-\x7e\u4e00-\u9fa5\s，。、：；！？（）《》·—…%\-]*$/.test(t) && t.length
    ? JSON.stringify(t.slice(0, 80)) : 'hex:' + b.toString('hex').slice(0, 24) + '…';
};

(async () => {
  const detBuf = await call('/api/proto/v5/drama/getDetail', { id: ID });
  const top = parse(detBuf);
  const d = top.find((f) => f.no === 3 && f.wt === 2);
  if (!d) { console.log('无 data 字段，响应', detBuf.length, '字节'); return; }
  const df = parse(d.b);
  const vids = df.filter((f) => f.no === 29 && f.wt === 2);
  console.log(`id=${ID}  剧集条目 ${vids.length} 个`);

  // 每个 source 各看前 3 条：确认「字段 3 = 真名」在所有线路上都成立
  const seen = {};
  for (const v of vids) {
    const flds = parse(v.b);
    const src = (flds.find((x) => x.no === 9 && x.wt === 2) || { b: Buffer.from('?') })
      .b.toString('utf8');
    seen[src] = (seen[src] || 0) + 1;
    if (seen[src] > 3) continue;
    console.log('  ' + flds.map((x) =>
      `[${x.no}]` + (x.wt === 2 ? txt(x.b) : '=' + x.v)).join('  '));
  }
})().catch((e) => { console.error('失败:', e.message); process.exitCode = 1; });
