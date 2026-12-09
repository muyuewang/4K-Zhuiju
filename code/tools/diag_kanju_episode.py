"""复现「网页能播、App 报网络异常」的取址链路。

现象（2026-12-09 用户截图）：kanju 网页上「现在就出发 第4季 2026-12-08 第9期 加更」
能播；App 点进去报「网络异常，请重试」。详情页线路探活却显示 4 条可用
（探活用**第一集**的 token），说明签名与域名都是通的 —— 问题可能只出在该集的 token。

本脚本按 App 的真实顺序走：首页 → 详情拿 episodes → 逐集 resolve，
把每集的 HTTP 状态、code、line_options 数量并排打出来，定位是「某一类集」还是「全部」。

用法：
    python code/tools/diag_kanju_episode.py "现在就出发"
    python code/tools/diag_kanju_episode.py "现在就出发" --ep 12-08
"""

import hashlib
import hmac
import http.cookiejar
import json
import secrets
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

KEY = '557d0e4ae929f438da6bd84412374e6086b8af09b3fed54bf22601d5bf8c54a0'
BASE = 'https://kanju.ai'
UA = ('Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36')

_CTX = ssl.create_default_context()
_CTX.check_hostname = False
_CTX.verify_mode = ssl.CERT_NONE

# 官方线换票要求会话：没有 `/v1/users/anonymous` 下发的 Cookie，
# 每次 POST resolve-line 都回 401 `playback_user_session_required`。
# 这是 App 里清单 `bootstrap` + `cookieJar` 干的事，这里必须模拟出来，
# 否则测出来的「官方线全挂」是脚本自己的问题，不是 App 的问题。
_JAR = http.cookiejar.CookieJar()
_OPENER = urllib.request.build_opener(
    urllib.request.HTTPSHandler(context=_CTX),
    urllib.request.HTTPCookieProcessor(_JAR))


def anonymous_session():
    """拿游客会话，返回 (status, 说明)。签名照旧，body 是 `{}`。"""
    st, txt = req('/v1/users/anonymous', method='POST', body='{}')
    names = [c.name for c in _JAR]
    print('游客会话 HTTP %s | cookie: %s' % (st, ', '.join(names) or '（无）'))
    if st != 200:
        print('  ', txt[:200])
    return st


def sign(method, path_query, ts, nonce):
    msg = '%s\n%s\n%s\n%s' % (method.upper(), path_query, ts, nonce)
    return hmac.new(KEY.encode(), msg.encode(), hashlib.sha256).hexdigest()


def req(path_query, method='GET', body=None, extra=None):
    """返回 (status, text)。status 为负数表示网络层失败，见返回值说明。"""
    ts = str(int(time.time() * 1000))
    nonce = secrets.token_hex(16)
    h = {
        'x-ai-movie-timestamp': ts,
        'x-ai-movie-nonce': nonce,
        'x-ai-movie-signature': sign(method, path_query, ts, nonce),
        'x-ai-movie-client-name': 'dianyingtiantang-frontend',
        'x-ai-movie-client-version': '1.0.0',
        'x-ai-movie-protocol-version': '2026-07-05.library-v2.playback-v1',
        'Accept': 'application/json',
        'Origin': BASE,
        'Referer': BASE + '/',
        'User-Agent': UA,
    }
    if extra:
        h.update(extra)
    data = body.encode() if body is not None else None
    if data is not None:
        h['Content-Type'] = 'application/json'
    r = urllib.request.Request(BASE + path_query, data=data, headers=h, method=method)
    try:
        with _OPENER.open(r, timeout=20) as resp:
            return resp.status, resp.read().decode('utf-8', 'replace')
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode('utf-8', 'replace')
    except Exception as e:  # noqa: BLE001 - 网络层失败要原样报出来
        return -1, '%s: %s' % (type(e).__name__, e)


def find_id(keyword):
    for scope in ('public',):
        q = '/v1/feed/home?scope=%s&mode=page&sections=3&cards=12' % scope
        st, txt = req(q)
        print('feed HTTP', st, 'len', len(txt))
        if st != 200:
            print(txt[:200])
            return None, None
        d = json.loads(txt)
        cards = list(d.get('cards') or [])
        for s in d.get('sections') or []:
            cards += s.get('cards') or []
        for c in cards:
            if keyword in (c.get('title') or ''):
                return c.get('id'), c.get('title')
    return None, None


def entries_of(cid):
    st, txt = req('/v1/catalog/%s' % cid)
    print('catalog HTTP', st, 'len', len(txt))
    if st != 200:
        print(txt[:300])
        return []
    d = json.loads(txt)
    for k in ('data', 'object'):
        if isinstance(d.get(k), dict):
            d = d[k]
            break
    eps = d.get('episodes') or []
    print('集数:', len(eps))
    if eps:
        print('首集键:', sorted(eps[0].keys()))
    return eps


def main():
    kw = sys.argv[1] if len(sys.argv) > 1 else '现在就出发'
    ep_hint = ''
    deep = '--deep' in sys.argv
    for i, a in enumerate(sys.argv):
        if a == '--ep' and i + 1 < len(sys.argv):
            ep_hint = sys.argv[i + 1]

    anonymous_session()

    cid, title = find_id(kw)
    if not cid:
        print('没在首页找到「%s」，换 keyword 或直接给 id' % kw)
        return
    print('命中:', title, cid)

    eps = entries_of(cid)
    if not eps:
        return

    # 按提示筛，命中不了就看全部
    picked = [e for e in eps if ep_hint and ep_hint in (e.get('title') or '')]
    if not picked:
        picked = eps

    print('\n序号 | title | token 前缀 | resolve 状态 | code | 线路数')
    for e in picked:
        tok = e.get('token') or ''
        if not tok:
            print('%-4s | %-28s | (无 token)' % (e.get('number'), e.get('title')))
            continue
        st, txt = req('/v1/playback/resolve/%s' % urllib.parse.quote(tok, safe=''))
        code = ''
        nlines = 0
        opts = []
        if st == 200:
            try:
                d = json.loads(txt)
                code = str(d.get('code', ''))
                opts = d.get('line_options') or []
                d2 = d.get('data') or {}
                opts = opts or (d2.get('line_options') or [])
                nlines = len(opts)
            except Exception:
                code = 'parse'
                nlines = -1
        print('%-4s | %-28s | %-10s | %-13s | %-4s | %s%s' % (
            e.get('number'), (e.get('title') or '')[:28], tok[:10], st, code, nlines,
            '' if st == 200 else '  ' + txt[:80].replace('\n', ' ')))
        if deep and opts:
            dump_lines(opts)


def dump_lines(opts):
    """再把每条线路的取址/换票走到底：
    官方线的 url 是 resolve://<票据>，要 POST resolve-line 换真实地址；
    换完还要看首个分片能不能取（206/200 + video/*）。"""
    print('\n-- 线路明细 --')
    for i, o in enumerate(opts, 1):
        name = o.get('name') or o.get('label') or '?'
        u = o.get('url') or ''
        tag = '官方' if u.startswith('resolve://') else '普通'
        state, detail = '', ''
        try:
            if u.startswith('resolve://'):
                ticket = u[len('resolve://'):]
                st, txt = req('/v1/playback/resolve-line?view=compact', method='POST',
                              body=json.dumps({'ticket': ticket}))
                if not (200 <= st < 300):
                    state, detail = '换票失败', 'HTTP %s %s' % (st, txt[:60])
                else:
                    d = json.loads(txt)
                    line = d.get('line') or (d.get('data') or {}).get('line') or {}
                    real = line.get('url') or ''
                    if not real:
                        state, detail = '换票无地址', txt[:80]
                    else:
                        state, detail = '换票OK', probe_head(real)
            else:
                state, detail = '直出', probe_head(u)
        except Exception as e:  # noqa: BLE001
            state, detail = '异常', '%s: %s' % (type(e).__name__, e)
        print('%2d [%s] %-14s %-10s %s' % (i, tag, name[:14], state, detail))


def probe_head(url):
    """取 m3u8 清单，或对 mp4 发 Range 首字节。裸试，不带 Referer。"""
    if not url.startswith('http'):
        return 'url=' + url[:60]
    h = {'User-Agent': UA, 'Accept': '*/*', 'Range': 'bytes=0-1'}
    try:
        r = urllib.request.Request(url, headers=h)
        with urllib.request.urlopen(r, timeout=12, context=_CTX) as resp:
            body = resp.read(4096)
            ct = resp.headers.get('Content-Type', '')
            if 'mpegurl' in ct or body.startswith(b'#EXTM3U'):
                return '%s m3u8 OK(%.0fB)' % (resp.status, len(body))
            if ct.startswith('image/'):
                return '%s 图片占位(%s)' % (resp.status, ct)
            return '%s %s %.0fB' % (resp.status, ct or '?', len(body))
    except urllib.error.HTTPError as e:
        return 'HTTP %s' % e.code
    except Exception as e:  # noqa: BLE001
        return '%s: %s' % (type(e).__name__, str(e)[:50])


if __name__ == '__main__':
    main()
