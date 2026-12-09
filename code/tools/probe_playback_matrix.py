#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""指定剧集 × 全源 × 全线路 的播放/延迟矩阵探针。

和 probe_all_sources.py 的区别
------------------------------
probe_all_sources.py 用「庆余年」这类通用热词打每个源的首屏接口，只证明
「接口活着」，不代表用户点进去能播。本脚本反过来：拿用户真正在追的两部剧，
走完 搜索 → 选条目 → 详情 → 逐线路取址 → 探首字节 → 探分片 的完整链路，
每条线路给出可播判定和分段耗时。

判「可播」的标准（比 status==200 严）
------------------------------------
  m3u8   清单 200 且含 #EXTM3U，且首个分片（或子清单）能取到 200
  mp4    200 且回的是 video/* 或能读到内容
  其它   Content-Type 为 text/html 说明拿到的是错误页，判不可播

只读探针：不写任何源配置，失败记录原因后继续。
"""
import argparse
import hashlib
import hmac
import json
import os
import re
import secrets
import ssl
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from urllib.parse import parse_qsl, urlsplit, urlunsplit, urljoin, urlencode

import requests
import urllib3
from requests.adapters import HTTPAdapter

urllib3.disable_warnings()

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
INDEX = os.path.join(ROOT, 'config', 'plugins', 'index.json')
OUT_DIR = os.path.join(ROOT, 'dist', 'probe')

UA = ('Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36')
PROXY = 'http://127.0.0.1:7870'
PROXY_GROUPS = ('需系统代理',)

SEG_EXT = ('.ts', '.m4s', '.mp4', '.jpg', '.jpeg', '.png', '.webp')


# ---------------------------------------------------------------- 工具

def norm(s):
    """剧名归一化：全角转半角、去空白与常见标点、小写。"""
    s = str(s or '')
    out = []
    for ch in s:
        o = ord(ch)
        if 0xFF01 <= o <= 0xFF5E:
            out.append(chr(o - 0xFEE0))
        elif ch in '　':
            out.append(' ')
        else:
            out.append(ch)
    s = ''.join(out).lower()
    return re.sub(r'[\s\-_:：·,，.。!！?？()（）\[\]【】《》"\'’“”|/\\]', '', s)


def fill(t, params):
    s = str(t)
    for k, v in params.items():
        s = s.replace('{' + k + '}', str(v))
    return s


def build(pl, req, params):
    """按清单拼请求。返回 (去 query 的 url, query dict)，交给 requests 编码。"""
    base = str(pl.get('baseUrl', '')).rstrip('/')
    path = fill(req.get('path', ''), params)
    if path.startswith('http://') or path.startswith('https://'):
        full = path
    else:
        full = base + '/' + path.lstrip('/')
    u = urlsplit(full)
    qp = dict(parse_qsl(u.query, keep_blank_values=True))
    for k, v in (req.get('query') or {}).items():
        qp[k] = fill(v, params)
    return urlunsplit((u.scheme, u.netloc, u.path, '', '')), qp


def mk_session(pl):
    s = requests.Session()
    # 不让 requests 自己读环境变量里的代理：直连源必须走直连，
    # 否则「延迟」测的是本机代理的出网速度，和 App 真实体验不符。
    s.trust_env = False
    s.headers.update({'User-Agent': UA, 'Accept': '*/*'})
    for k, v in (pl.get('defaultHeaders') or {}).items():
        if k.lower() in ('host', 'cookie', 'content-length'):
            continue
        s.headers[k] = v
    s.mount('https://', HTTPAdapter(pool_connections=4, pool_maxsize=8))
    return s


def use_proxy(pl):
    return pl.get('group') in PROXY_GROUPS


BLOCK_HINTS = ('请完成验证', 'slidecaptcha', 'cf-challenge', 'just a moment',
               'attention required', '访问验证', '人机验证', '安全检查')


def detect_block(text):
    """识别站点把请求拦到验证页/防火墙页的情况。"""
    low = (text or '')[:4000].lower()
    for h in BLOCK_HINTS:
        if h in low:
            return h
    return ''


BIZ_FAIL_HINTS = ('获取失败', '上游接口无响应', '无响应', '请稍后重试',
                  '接口异常', '数据获取失败')


def detect_biz_fail(text):
    """接口返回 200，但正文是业务错误提示。"""
    low = (text or '')[:1500]
    for h in BIZ_FAIL_HINTS:
        if h in low:
            return h
    return ''


def req_auto(sess, url, params, pl, proxy, **kw):
    """发请求；直连失败时自动用系统代理再试一次，并记下走了代理。

    用户日常开着代理，App 端请求实际也受系统代理影响。所以「直连失败、
    代理能通」不能判成源挂了，要标成「需代理」。
    """
    r = req(sess, url, params, proxy=proxy, **kw)
    if r['status'] == -1 and not proxy:
        r2 = req(sess, url, params, proxy=True, **kw)
        if r2['status'] != -1:
            r2['viaProxy'] = True
            return r2
        r['err'] = '直连失败(%s) 代理也失败(%s)' % (r['err'][:50], r2['err'][:50])
        return r
    if r['status'] == -1:
        # 已经走代理还失败，再给一次机会
        r2 = req(sess, url, params, proxy=proxy, **kw)
        if r2['status'] != -1:
            return r2
    # 挑战式验证：首访 403 并下发 Set-Cookie，带 cookie 重发才 200。
    # 与宿主 cookieJar 语义一致，只对清单开了 cookieJar 的源生效。
    # requests 会自动把 Set-Cookie 收进 session，所以这里重发一次即可。
    # 2026-12-09 补：剧踪搜索「凡人修仙传」首访 403、重发 200 带 20KB 结果，
    # 漏了这步就会把一个好源判成死源。
    if r['status'] in (401, 403) and pl.get('cookieJar'):
        r2 = req(sess, url, params, proxy=proxy, **kw)
        if r2['status'] not in (401, 403, -1):
            r2['cookieRetry'] = True
            return r2
    return r



def req(sess, url, params=None, method='GET', data=None, headers=None,
        timeout=15, proxy=False, stream=False):
    """发一次请求，记录状态 / 耗时 / 首字节耗时。"""
    kw = dict(timeout=timeout, verify=False, allow_redirects=True, stream=stream)
    if params:
        kw['params'] = params
    if data is not None:
        kw['data'] = data
    if headers:
        kw['headers'] = headers
    if proxy:
        kw['proxies'] = {'http': PROXY, 'https': PROXY}

    t0 = time.time()
    out = {'status': -1, 'ms': 0, 'ttfb': None, 'size': 0, 'text': '',
           'ctype': '', 'final': url, 'err': ''}
    try:
        r = sess.request(method, url, **kw)
        out['status'] = r.status_code
        out['final'] = r.url
        out['ctype'] = (r.headers.get('Content-Type') or '').lower()
        if stream:
            chunk = b''
            for c in r.iter_content(4096):
                chunk = c
                break
            out['ttfb'] = int((time.time() - t0) * 1000)
            out['raw'] = chunk
            out['size'] = len(chunk)
            r.close()
        else:
            body = r.content
            out['ttfb'] = int((time.time() - t0) * 1000)
            out['size'] = len(body)
            out['text'] = body.decode('utf-8', 'replace')
            out['raw'] = body
        out['ms'] = int((time.time() - t0) * 1000)
    except Exception as e:
        out['ms'] = int((time.time() - t0) * 1000)
        out['err'] = type(e).__name__ + ': ' + str(e)[:110]
    return out


# ---------------------------------------------------------------- 列表解析

def parse_items_json(text):
    try:
        d = json.loads(text)
    except Exception:
        return []
    arr = []
    if isinstance(d, dict):
        for k in ('list', 'data', 'videos', 'cards', 'records'):
            v = d.get(k)
            if isinstance(v, list):
                arr = v
                break
            if isinstance(v, dict):
                for k2 in ('list', 'video', 'cards', 'records'):
                    if isinstance(v.get(k2), list):
                        arr = v[k2]
                        break
                if arr:
                    break
    elif isinstance(d, list):
        arr = d
    out = []
    for it in arr:
        if not isinstance(it, dict):
            continue
        out.append({
            'id': str(it.get('vod_id') or it.get('id') or it.get('vid') or ''),
            'name': str(it.get('vod_name') or it.get('name') or it.get('title') or ''),
            'year': str(it.get('vod_year') or it.get('year') or ''),
            'remark': str(it.get('vod_remarks') or it.get('remark') or it.get('subTitle') or ''),
            'pic': str(it.get('vod_pic') or it.get('pic') or ''),
        })
    return out


def parse_items_xml(text):
    out = []
    for m in re.finditer(r'<video>(.*?)</video>', text, re.S):
        blk = m.group(1)

        def g(tag):
            mm = re.search(r'<%s>(.*?)</%s>' % (tag, tag), blk, re.S)
            if not mm:
                return ''
            v = mm.group(1)
            return (v.replace('<![CDATA[', '').replace(']]>', '')
                    .replace('&amp;', '&').replace('&lt;', '<').replace('&gt;', '>')
                    .replace('&quot;', '"').strip())
        out.append({'id': g('id'), 'name': g('name'), 'year': g('year'),
                    'remark': g('remarks') or g('note'), 'pic': g('pic')})
    return out


def parse_items_html(text, pattern=r'href="/voddetail/(\d+)/?"'):
    """网页模板站的搜索结果页：抽详情链接 + 标题。"""
    out, seen = [], set()
    for m in re.finditer(pattern, text):
        vid = m.group(1)
        if vid in seen:
            continue
        seen.add(vid)
        tail = text[m.start():m.start() + 700]
        t = re.search(r'title="([^"]{2,60})"', tail) or \
            re.search(r'alt="([^"]{2,60})"', tail)
        name = t.group(1).strip() if t else ''
        if not name:
            t2 = re.search(r'>([^<>]{2,40})</a>', tail)
            name = t2.group(1).strip() if t2 else ''
        out.append({'id': vid, 'name': name, 'year': '', 'remark': '', 'pic': ''})
    return out


# ---------------------------------------------------------------- 详情/线路

def detail_local(pl, sess, item, proxy):
    """取详情并解析出线路。返回 (detail, lines, meta)。"""
    script = str(pl.get('script', '')).split('/')[-1]
    hdr_extra = {}
    detail = pl.get('detail') or {}
    if not detail:
        return None, [], {}

    url, qp = build(pl, detail, {'id': item['id'], 'category': ''})
    r = req_auto(sess, url, qp, pl, proxy,
                 method=detail.get('method', 'GET'),
                 data=detail.get('body') if detail.get('body') else None,
                 headers=({'Content-Type': 'application/json'}
                          if detail.get('bodyType') == 'json' else None),
                 timeout=20)

    info = {'status': r['status'], 'ms': r['ms'], 'size': r['size'],
            'url': r['final'], 'err': r['err']}
    if r['status'] != 200:
        return info, [], {}

    lines = []
    meta = {}
    if script == 'maccms-json.js' or 'fuying4k' in script or 'kanju' in script:
        try:
            d = json.loads(r['text'])
        except Exception:
            d = {}
        arr = []
        if isinstance(d, dict):
            arr = d.get('list') if isinstance(d.get('list'), list) else []
        if arr:
            it = arr[0]
            meta = {'name': str(it.get('vod_name') or ''),
                    'year': str(it.get('vod_year') or ''),
                    'remark': str(it.get('vod_remarks') or '')}
            froms = str(it.get('vod_play_from') or '').split('$$$')
            urls = str(it.get('vod_play_url') or '').split('$$$')
            for n, chunk in enumerate(urls):
                if not chunk:
                    continue
                lname = froms[n].strip() if n < len(froms) else '线路%d' % (n + 1)
                eps = []
                for seg in chunk.split('#'):
                    if not seg:
                        continue
                    ep_name, _, ep_url = seg.rpartition('$')
                    if not ep_url:
                        ep_name, ep_url = '', seg
                    if ep_url.startswith('//'):
                        ep_url = 'https:' + ep_url
                    eps.append({'name': ep_name or '第%d集' % (len(eps) + 1), 'url': ep_url})
                if eps:
                    lines.append({'line': lname, 'eps': eps})
    elif script == 'maccms-xml.js':
        m = re.search(r'<video>(.*?)</video>', r['text'], re.S)
        blk = m.group(1) if m else ''

        def g(tag):
            mm = re.search(r'<%s>(.*?)</%s>' % (tag, tag), blk, re.S)
            return '' if not mm else mm.group(1).replace('<![CDATA[', '').replace(']]>', '').strip()
        meta = {'name': g('name'), 'year': g('year'), 'remark': g('remarks')}
        for dd in re.finditer(r'<dd[^>]*flag="([^"]*)"[^>]*>(.*?)</dd>', blk, re.S):
            lname = dd.group(1)
            body = dd.group(2).replace('<![CDATA[', '').replace(']]>', '')
            body = body.replace('&amp;', '&')
            eps = []
            for seg in body.split('#'):
                if not seg:
                    continue
                ep_name, _, ep_url = seg.rpartition('$')
                if not ep_url:
                    ep_name, ep_url = '', seg
                if ep_url.startswith('//'):
                    ep_url = 'https:' + ep_url
                if ep_url.startswith('http'):
                    eps.append({'name': ep_name or '第%d集' % (len(eps) + 1), 'url': ep_url})
            if eps:
                lines.append({'line': lname, 'eps': eps})
    else:
        # 网页模板：tab + pane + 播放页链接
        html = r['text']
        tabs = {}
        for tm in re.finditer(r'data-target="(playlist-\d+)"[^>]*>([^<]+)</span>', html):
            tabs[tm.group(1)] = tm.group(2).strip()
        panes = [(pm.start(), pm.end(), pm.group(1))
                 for pm in re.finditer(r'id="(playlist-\d+)"', html)]
        play_re = re.compile(r'href="(/vodplay/(\d+)-(\d+)-(\d+)\.html)"')
        for n, (_, pend, pid) in enumerate(panes):
            stop = panes[n + 1][0] if n + 1 < len(panes) else len(html)
            seg = html[pend:stop]
            eps, seen = [], set()
            for em in play_re.finditer(seg):
                key = (em.group(3), em.group(4))
                if key in seen:
                    continue
                seen.add(key)
                tail = seg[em.start():em.start() + 260]
                t = re.search(r'title="([^"]+)"', tail)
                eps.append({'name': (t.group(1).strip() if t else '第%s集' % em.group(4)),
                            'url': urljoin(r['final'], em.group(1))})
            if eps:
                lines.append({'line': tabs.get(pid, pid), 'eps': eps})

        # 极速追剧：没有 playlist-N 的 tab 结构，但播放页是同样的
        # /vodplay/{id}-{线路}-{集}.html，直接按线路名分组。
        if not lines and script == 'jisu.js':
            groups = {}
            for m in re.finditer(r'(/vodplay/(\d+)-([A-Za-z0-9_]+)-(\d+)\.html)', html):
                line, ep = m.group(3), int(m.group(4))
                groups.setdefault(line, {})
                if ep not in groups[line]:
                    groups[line][ep] = {'name': '第%d集' % ep,
                                        'url': urljoin(r['final'], m.group(1))}
            for line, eps in groups.items():
                lines.append({'line': line, 'eps': [eps[k] for k in sorted(eps)]})
    return info, lines, meta


def resolve_fuying(pl, sess, page_url, proxy):
    """4K路线：把平台网页地址换成真实播放地址。"""
    cfg = pl.get('resolve') or {}
    url, qp = build(pl, cfg, {'url': page_url})
    r = req_auto(sess, url, qp, pl, proxy, timeout=40)
    out = {'status': r['status'], 'ms': r['ms'], 'url': '', 'err': r['err'],
           'code': '', 'quality': '', 'note': ''}
    if r['status'] != 200:
        return out
    try:
        d = json.loads(r['text'])
    except Exception:
        out['note'] = '响应非 JSON'
        return out
    out['code'] = str(d.get('code'))
    out['quality'] = str(d.get('quality') or d.get('type') or '')
    u = str(d.get('url') or '')
    out['note'] = str(d.get('msg') or '')
    out['url'] = u
    return out


def resolve_html_page(pl, sess, page_url, proxy):
    """网页模板：请求播放页，抠出 m3u8。"""
    r = req_auto(sess, page_url, None, pl, proxy, timeout=25)
    out = {'status': r['status'], 'ms': r['ms'], 'url': '', 'err': r['err']}
    if r['status'] != 200:
        return out
    html = r['text']
    cands = []
    for pat in (r'"url"\s*:\s*"([^"]+\.m3u8[^"]*)"',
                r"url\s*:\s*'([^']+\.m3u8[^']*)'",
                r'(https?://[^\s"\'<>\\)]+\.m3u8[^\s"\'<>\\)]*)'):
        for m in re.finditer(pat, html):
            u = m.group(1).replace('\\/', '/')
            if u.startswith('//'):
                u = 'https:' + u
            cands.append(u)
    if cands:
        out['url'] = cands[0]
    else:
        out['err'] = out['err'] or '播放页里没有 m3u8'
    return out


# ---------------------------------------------------------------- 播放探测

def probe_media(url, sess, referer, proxy, timeout=20, depth=2):
    """探一个播放地址：状态 / 首字节 / 类型 / m3u8 分片。

    Referer 必须**先不带**试一次，403/401 才补上再试一次。

    2026-12-09 踩过：看剧的「高清-官方B」走字节 CDN（bdxiguavod /
    onewsvod / toutiaovod），带 `Referer: https://kanju.ai/` 一律 403，
    不带则 200 video/mp4。原先这里无条件塞 Referer，把一条好好的 720P
    官方线判成死线，还得出「高清-官方 全是坑」的错误结论。
    kanju 网页本身也印证这点：index.html 里有
    `<meta name="referrer" content="no-referrer">`，浏览器压根不发 Referer。

    反过来有些站（fuying4k、kvm4k）只认 Referer，所以不能直接删掉这个头，
    只能「先裸试，失败再补」。
    """
    # `Referer: None` 是 requests 的「显式不发这个头」写法，必须这样写：
    # mk_session 把清单的 defaultHeaders（含 Referer）灌进了 session，
    # 只传 headers={'Accept': '*/*'} 是盖不掉 session 级 Referer 的。
    base_hdr = {'Accept': '*/*', 'Referer': None}
    # 换票后直接给图片地址的，不用再发请求：看剧「1080P-官方Z」就是把
    # 一张 byteimg 的 .jpg 当占位图返回，形态和防盗链回图一模一样。
    if re.search(r'\.(jpe?g|png|gif|webp|avif)(\?|#|$)', url, re.I):
        return {'status': 200, 'ttfb': 0, 'ms': 0, 'ctype': 'image/*',
                'size': 0, 'err': '', 'referer': 'none', 'kind': 'image',
                'ok': False, 'seg': None,
                'note': '换票给的就是图片地址（占位图）'}
    hdr = dict(base_hdr)
    used_referer = False
    r = req(sess, url, headers=hdr, timeout=timeout, proxy=proxy, stream=True)
    if r['status'] in (401, 403) and referer:
        h2 = dict(base_hdr, Referer=referer)
        r2 = req(sess, url, headers=h2, timeout=timeout, proxy=proxy, stream=True)
        if r2['status'] in (200, 206):
            hdr, r, used_referer = h2, r2, True
    res = {'status': r['status'], 'ttfb': r['ttfb'], 'ms': r['ms'],
           'ctype': r['ctype'], 'size': r['size'], 'err': r['err'],
           'referer': 'sent' if used_referer else 'none',
           'kind': '', 'ok': False, 'seg': None, 'note': ''}
    if r['status'] not in (200, 206):
        res['note'] = 'HTTP %s %s' % (r['status'], r['err'])
        return res

    raw = r.get('raw') or b''
    head = raw[:2048]
    lower_ct = r['ctype']
    is_m3u8 = ('mpegurl' in lower_ct or b'#EXTM3U' in head
               or '.m3u8' in url.split('?')[0].lower())
    if is_m3u8:
        res['kind'] = 'm3u8'
        text = head.decode('utf-8', 'replace')
        if '#EXTM3U' not in text:
            # 只读到前 4KB，可能还没到；再整取一次（清单一般很小）
            r2 = req(sess, url, headers=hdr, timeout=timeout, proxy=proxy)
            text = r2.get('text', '')
            if r2['status'] != 200:
                res['note'] = '清单二次请求 HTTP %s' % r2['status']
                return res
        if '#EXTM3U' not in text:
            res['note'] = '返回内容不是 m3u8（%s）' % (lower_ct or '无类型')
            return res
        res['ok'] = True
        if depth > 0:
            # 优先取子清单，其次取分片
            target, is_variant = None, False
            for ln in text.splitlines():
                ln = ln.strip()
                if not ln or ln.startswith('#'):
                    continue
                target = ln
                if ln.split('?')[0].lower().endswith('.m3u8'):
                    is_variant = True
                break
            if target:
                seg_url = urljoin(url, target)
                sr = req(sess, seg_url, headers=hdr, timeout=timeout, proxy=proxy, stream=True)
                sraw = (sr.get('raw') or b'')[:512]
                # 206 是 Range 请求的正常响应，不能当失败
                seg_ok = sr['status'] in (200, 206) and (
                    (is_variant and b'#EXTM3U' in sraw and depth > 1)
                    or (not is_variant and len(sraw) > 0))
                res['seg'] = {'status': sr['status'], 'ttfb': sr['ttfb'],
                              'size': sr['size'], 'variant': is_variant}
                if not seg_ok:
                    res['ok'] = False
                    res['note'] = '分片不可取 HTTP %s' % sr['status']
                elif is_variant and depth > 1:
                    # 子清单再下一层分片
                    vt = ((sr.get('raw') or b'')[:512]).decode('utf-8', 'replace')
                    if '#EXTM3U' in vt:
                        for ln in vt.splitlines():
                            ln = ln.strip()
                            if ln and not ln.startswith('#'):
                                sr2 = req(sess, urljoin(seg_url, ln), headers=hdr,
                                          timeout=timeout, proxy=proxy, stream=True)
                                res['seg']['leaf'] = {'status': sr2['status'],
                                                      'ttfb': sr2['ttfb'],
                                                      'size': sr2['size']}
                                if sr2['status'] not in (200, 206) or not sr2['size']:
                                    res['ok'] = False
                                    res['note'] = '分片不可取 HTTP %s' % sr2['status']
                                break
        return res

    if ('video/' in lower_ct or 'octet-stream' in lower_ct
            or '.mp4' in url.split('?')[0].lower()):
        res['kind'] = 'mp4'
        res['ok'] = len(raw) > 0
        if not res['ok']:
            res['note'] = '空响应'
        return res

    if 'text/html' in lower_ct:
        res['kind'] = 'html'
        res['note'] = '拿到的是网页不是媒体流'
        return res

    # CDN 拦截时常常回一张图而不是 403，不能因为「有内容」就当可播
    if lower_ct.startswith('image/'):
        res['kind'] = 'image'
        res['note'] = '返回的是图片不是视频（多半被防盗链拦了）'
        return res

    res['kind'] = lower_ct or 'unknown'
    res['ok'] = len(raw) > 0
    if not res['ok']:
        res['note'] = '空响应'
    return res


# ---------------------------------------------------------------- 看剧专用

KJ_KEY = '557d0e4ae929f438da6bd84412374e6086b8af09b3fed54bf22601d5bf8c54a0'


def kanju_req(sess, url_base, params, pl, method='GET', body=None,
              headers=None, timeout=20):
    """看剧的每个请求都要 HMAC-SHA256 签名。

    签名串 = METHOD\\npath?query\\ntimestamp\\nnonce，密钥写死在 kanju.js 里。
    关键：签名用的 path?query 必须是**编码后**实际发出的那串，所以这里
    先手工 urlencode 再签，然后把完整 URL 交给 requests（params=None），
    避免 requests 二次编码导致签名对不上。
    """
    qs = urlencode(params or {}, safe='')
    url = url_base + (('?' + qs) if qs else '')
    rest = url[url.index('://') + 3:] if '://' in url else url
    pq = rest[rest.index('/'):] if '/' in rest else '/'

    ts = str(int(time.time() * 1000))
    nonce = secrets.token_hex(16)
    msg = '%s\n%s\n%s\n%s' % (method.upper(), pq, ts, nonce)
    sig = hmac.new(KJ_KEY.encode(), msg.encode(), hashlib.sha256).hexdigest()

    h = {'x-ai-movie-timestamp': ts, 'x-ai-movie-nonce': nonce,
         'x-ai-movie-signature': sig,
         'x-ai-movie-client-name': 'dianyingtiantang-frontend',
         'x-ai-movie-client-version': '1.0.0',
         'x-ai-movie-protocol-version': '2026-07-05.library-v2.playback-v1'}
    for k, v in (pl.get('defaultHeaders') or {}).items():
        h.setdefault(k, v)
    if headers:
        h.update(headers)
    return req(sess, url, None, method=method, data=body, headers=h, timeout=timeout)


def unwrap(d):
    """接口可能把业务对象包在 data / result 里。"""
    if not isinstance(d, dict):
        return {}
    for k in ('data', 'result'):
        v = d.get(k)
        if isinstance(v, dict):
            return v
    return d


def probe_kanju(pl, kws, args):
    """看剧：游客会话 + 详情只给 token，线路清单在 resolve 接口里。

    官方线给的是票据（resolve://xxx），要再 POST resolve-line 换真实地址。
    """
    out = {'id': pl['id'], 'name': pl['name'], 'group': pl.get('group', ''),
           'baseUrl': pl.get('baseUrl', ''), 'script': 'kanju.js',
           'proxy': False, 'targets': {}}
    sess = mk_session(pl)
    proxy = False

    boot = pl.get('bootstrap')
    if boot:
        burl, bqp = build(pl, boot, {})
        br = kanju_req(sess, burl, bqp, pl, boot.get('method', 'POST'),
                       boot.get('body'), {'Content-Type': 'application/json'},
                       args.timeout)
        out['bootstrap'] = {'status': br['status'], 'ms': br['ms'], 'err': br['err'],
                            'viaProxy': br.get('viaProxy', False)}
        if br.get('viaProxy'):
            proxy = True

    referer = str((pl.get('defaultHeaders') or {}).get('Referer') or pl.get('baseUrl', ''))

    for kw in kws:
        t = {'keyword': kw}
        surl, sqp = build(pl, pl['search'], {'keyword': kw, 'page': 1, 'category': ''})
        sr = kanju_req(sess, surl, sqp, pl, 'GET', None, None, args.timeout)
        t['search'] = {'status': sr['status'], 'ms': sr['ms'], 'size': sr['size'],
                       'err': sr['err'], 'viaProxy': sr.get('viaProxy', False)}
        if sr['status'] != 200:
            t['error'] = '搜索失败 HTTP %s %s' % (sr['status'], sr['err'][:60])
            out['targets'][kw] = t
            continue
        try:
            sd = unwrap(json.loads(sr['text']))
        except Exception:
            sd = {}
        cards = sd.get('cards') or sd.get('sections') or []
        items = []
        flat = []
        for c in cards if isinstance(cards, list) else []:
            if isinstance(c, dict) and isinstance(c.get('cards'), list):
                flat.extend(c['cards'])
            else:
                flat.append(c)
        for c in flat:
            if not isinstance(c, dict) or not c.get('id'):
                continue
            items.append({'id': str(c.get('id')), 'name': str(c.get('title') or ''),
                          'year': str(c.get('year') or ''),
                          'remark': str(c.get('remarks') or ''), 'pic': str(c.get('poster_url') or '')})
        t['search']['items'] = len(items)
        item, why = pick_item(items, kw)
        t['matchType'] = why
        if not item:
            t['error'] = '未命中：%s（共 %d 条）' % (why, len(items))
            t['sample'] = [x['name'] for x in items[:5]]
            out['targets'][kw] = t
            continue
        t['matched'] = {'id': item['id'], 'name': item['name'],
                        'year': item['year'], 'remark': item['remark']}

        # 详情
        if 'detail' in pl:
            durl, dqp = build(pl, pl['detail'], {'id': item['id']})
        else:
            durl, dqp = pl['baseUrl'].rstrip('/') + '/v1/catalog/' + item['id'], {}
        dr = kanju_req(sess, durl, dqp, pl, 'GET', None, None, 20)
        t['detail'] = {'status': dr['status'], 'ms': dr['ms'], 'size': dr['size'],
                       'err': dr['err'], 'url': dr['final'][:180]}
        if dr['status'] != 200:
            t['error'] = '详情失败 HTTP %s' % dr['status']
            out['targets'][kw] = t
            continue
        try:
            det = unwrap(json.loads(dr['text']))
        except Exception:
            det = {}
        eps = det.get('episodes') or []
        t['meta'] = {'name': str(det.get('title') or ''), 'year': str(det.get('year') or ''),
                     'remark': str(det.get('remarks') or '')}
        token = ''
        for e in eps:
            if isinstance(e, dict) and e.get('token'):
                token = str(e['token'])
                break
        if not token:
            t['error'] = '详情无剧集 token（%d 集）' % len(eps)
            out['targets'][kw] = t
            continue

        # 线路清单
        rurl, rqp = build(pl, pl['resolve'], {'token': token})
        rqp.setdefault('view', 'compact')
        rr = kanju_req(sess, rurl, rqp, pl, 'GET', None, None, 25)
        t['resolveList'] = {'status': rr['status'], 'ms': rr['ms'], 'size': rr['size'],
                            'err': rr['err']}
        try:
            rd = unwrap(json.loads(rr['text']))
        except Exception:
            rd = {}
        opts = rd.get('line_options') or []
        if not opts:
            t['error'] = '解析接口无 line_options（HTTP %s，%s 字节）' % (rr['status'], rr['size'])
            out['targets'][kw] = t
            continue

        line_rows = []
        seen_label = set()
        for o in opts:
            if not isinstance(o, dict):
                continue
            label = str(o.get('display_label') or o.get('label') or o.get('provider_name') or '')
            if not label or label in seen_label:
                continue
            seen_label.add(label)
            src = str(o.get('url') or '')
            row = {'line': label, 'eps': len(eps), 'ep': '第1集', 'src': src[:200]}
            play_url, row_kind = '', ''
            if src.startswith('resolve://'):
                row_kind = 'ticket'
                ticket = src[len('resolve://'):]
                lurl, lqp = build(pl, pl['resolveLine'], {})
                lqp.setdefault('view', 'compact')
                lr = kanju_req(sess, lurl, lqp, pl,
                               pl['resolveLine'].get('method', 'POST'),
                               json.dumps({'ticket': ticket}),
                               {'Content-Type': 'application/json'}, 30)
                row['resolve'] = {'status': lr['status'], 'ms': lr['ms'], 'err': lr['err']}
                try:
                    lj = unwrap(json.loads(lr['text']))
                    # 换票结果嵌在 line 对象里（顶层 url 只是兜底形态）
                    line_obj = lj.get('line') if isinstance(lj.get('line'), dict) else {}
                    play_url = str(line_obj.get('url') or lj.get('url') or '')
                    row['resolve']['code'] = str(lj.get('code') or '')
                    row['resolve']['msg'] = str(lj.get('message') or '')
                    if not play_url and row['resolve']['code']:
                        row['resolve']['note'] = row['resolve']['msg'] or row['resolve']['code']
                    row['resolve']['url'] = play_url[:160]
                except Exception:
                    pass
            elif src.startswith('http'):
                row_kind = 'direct'
                play_url = src
            else:
                row['kind'] = 'invalid'
                row['ok'] = False
                row['note'] = '线路地址既不是 http 也不是票据'
                line_rows.append(row)
                continue
            row['kind'] = row_kind
            if not play_url:
                row['ok'] = False
                rv = row.get('resolve') or {}
                row['note'] = rv.get('note') or ('换票 HTTP %s 无地址' % rv.get('status', '?'))
                line_rows.append(row)
                continue
            pm = probe_media(play_url, sess, referer, proxy, timeout=args.media_timeout)
            row['play'] = {'status': pm['status'], 'ttfb': pm['ttfb'], 'ms': pm['ms'],
                           'ctype': pm['ctype'][:40], 'kind': pm['kind'], 'seg': pm['seg']}
            row['ok'] = pm['ok']
            row['note'] = pm['note']
            row['playUrl'] = play_url[:200]
            line_rows.append(row)

        ok = sum(1 for x in line_rows if x.get('ok'))
        t['lines'] = line_rows
        t['lineStats'] = {'total': len(line_rows), 'ok': ok,
                          'tested': sum(1 for x in line_rows if 'play' in x)}
        out['targets'][kw] = t
    sess.close()
    return out


# ---------------------------------------------------------------- 单源主流程

def pick_item(items, kw):
    nk = norm(kw)
    if not items:
        return None, '搜索无结果'
    exact = [x for x in items if norm(x['name']) == nk]
    if exact:
        return exact[0], 'exact'
    contain = [x for x in items if nk and nk in norm(x['name'])]
    if contain:
        contain.sort(key=lambda x: len(norm(x['name'])))
        return contain[0], 'contains'
    # 兜底：反向包含（条目名是关键词的子串，如「凡人修仙传」vs「凡人修仙传 第二季」）
    rev = [x for x in items if norm(x['name']) and norm(x['name']) in nk]
    if rev:
        return rev[0], 'reverse'
    return None, '无同名/近似条目'


def probe_source(pl, kws, args):
    pid = pl['id']
    script = str(pl.get('script', '')).split('/')[-1]
    proxy = use_proxy(pl)
    sess = mk_session(pl)
    out = {'id': pid, 'name': pl['name'], 'group': pl.get('group', ''),
           'baseUrl': pl.get('baseUrl', ''), 'script': script,
           'proxy': proxy, 'targets': {}}

    search_cfg = pl.get('search')
    eff_proxy = proxy

    # 需要游客会话的源（看剧）：先拿 cookie，后续同 session 复用
    boot = pl.get('bootstrap')
    if boot:
        burl, bqp = build(pl, boot, {})
        bh = {'Content-Type': 'application/json'} if boot.get('bodyType') == 'json' else None
        br = req_auto(sess, burl, bqp, pl, proxy,
                      method=boot.get('method', 'POST'), data=boot.get('body'),
                      headers=bh, timeout=args.timeout)
        out['bootstrap'] = {'status': br['status'], 'ms': br['ms'],
                            'err': br['err'], 'viaProxy': br.get('viaProxy', False)}
        if br.get('viaProxy'):
            eff_proxy = True

    for kw in kws:
        t = {'keyword': kw}
        if not search_cfg:
            t['error'] = '源未配置搜索'
            out['targets'][kw] = t
            continue
        url, qp = build(pl, search_cfg, {'keyword': kw, 'page': 1, 'category': ''})
        r = req_auto(sess, url, qp, pl, eff_proxy,
                     method=search_cfg.get('method', 'GET'),
                     data=search_cfg.get('body') if search_cfg.get('body') else None,
                     headers=({'Content-Type': 'application/json'}
                              if search_cfg.get('bodyType') == 'json' else None),
                     timeout=args.timeout)
        if r.get('viaProxy'):
            eff_proxy = True
        t['search'] = {'status': r['status'], 'ms': r['ms'], 'size': r['size'],
                       'err': r['err'], 'url': r['final'][:200],
                       'viaProxy': r.get('viaProxy', False)}
        if r['status'] != 200:
            t['error'] = '搜索失败 HTTP %s %s' % (r['status'], r['err'][:70])
            out['targets'][kw] = t
            continue

        blocked = detect_block(r['text'])
        if blocked:
            t['error'] = '被站点验证页拦截（%s）' % blocked
            t['blocked'] = blocked
            out['targets'][kw] = t
            continue

        if script == 'maccms-xml.js':
            items = parse_items_xml(r['text'])
        elif script in ('maccms-html.js', 'juzong.js', 'jisu.js', 'ddys.js'):
            # 各站详情链接格式不同，按源取对应正则
            pat = r'href="/voddetail/(\d+)/?"'
            if pid == 'jisu':
                pat = r'href="/detail/(\d+)\.html"'
            elif pid == 'ddys':
                pat = r'href="/movie/([^"/?]+)"'
            items = parse_items_html(r['text'], pat)
        else:
            items = parse_items_json(r['text'])
            if not items and '<video' in r['text']:
                items = parse_items_xml(r['text'])
        # 接口 200 但正文是业务错误：别当成「搜到了 1 条」
        biz = detect_biz_fail(r['text'])
        if biz and (not items or all(biz in (x['name'] or '') for x in items)):
            t['error'] = '接口业务错误：%s' % biz
            t['bizFail'] = biz
            out['targets'][kw] = t
            continue
        t['search']['items'] = len(items)

        item, why = pick_item(items, kw)
        t['matchType'] = why
        if not item:
            t['error'] = '未命中：%s（共 %d 条）' % (why, len(items))
            t['sample'] = [x['name'] for x in items[:5]]
            out['targets'][kw] = t
            continue
        t['matched'] = {'id': item['id'], 'name': item['name'],
                        'year': item['year'], 'remark': item['remark']}

        info, lines, meta = detail_local(pl, sess, item, eff_proxy)
        t['detail'] = info
        t['meta'] = meta
        if not lines:
            t['error'] = '详情无线路（%s）' % ('HTTP %s' % info['status'] if info else '?')
            out['targets'][kw] = t
            continue

        detail_url = info.get('url') or pl.get('baseUrl', '')
        referer = str((pl.get('defaultHeaders') or {}).get('Referer') or pl.get('baseUrl', ''))

        line_rows = []
        for ln in lines:
            row = {'line': ln['line'], 'eps': len(ln['eps'])}
            ep = ln['eps'][0]
            row['ep'] = ep['name']
            src_url = ep['url']
            row['src'] = src_url[:220]
            play_url = ''

            if src_url.startswith('resolve://'):
                row['kind'] = 'ticket'
                row['note'] = '票据线路，本探针不解（需宿主 resolveLine）'
                line_rows.append(row)
                continue

            is_direct = bool(re.search(r'\.(m3u8|mp4|flv)(\?|$)', src_url.lower()))
            if is_direct:
                row['kind'] = 'direct'
                play_url = src_url
            elif pl.get('resolve') or pid == 'jisu':
                row['kind'] = 'page'
                if pid == 'fuying4k':
                    rv = resolve_fuying(pl, sess, src_url, eff_proxy)
                else:
                    rv = resolve_html_page(pl, sess, src_url, eff_proxy)
                row['resolve'] = rv
                play_url = rv.get('url', '')
                if not play_url:
                    row['ok'] = False
                    row['note'] = '解析失败：%s' % (rv.get('err') or rv.get('note') or '无地址')
                    line_rows.append(row)
                    continue
            else:
                row['kind'] = 'indirect'
                row['ok'] = False
                row['note'] = '非直链且源未配 resolve'
                line_rows.append(row)
                continue

            pm = probe_media(play_url, sess, referer, eff_proxy, timeout=args.media_timeout)
            row['play'] = {'status': pm['status'], 'ttfb': pm['ttfb'],
                           'ms': pm['ms'], 'ctype': pm['ctype'][:40],
                           'kind': pm['kind'], 'seg': pm['seg']}
            row['ok'] = pm['ok']
            row['note'] = pm['note']
            row['playUrl'] = play_url[:220]
            line_rows.append(row)

        ok = sum(1 for x in line_rows if x.get('ok'))
        t['lines'] = line_rows
        t['lineStats'] = {'total': len(line_rows), 'ok': ok,
                          'tested': sum(1 for x in line_rows if 'play' in x)}
        out['targets'][kw] = t
    sess.close()
    return out


# ---------------------------------------------------------------- 汇总输出

def summarize(results, kws):
    rows = []
    for r in results:
        if r.get('fatal'):
            rows.append({'id': r['id'], 'name': r.get('name', ''), 'fatal': r['fatal']})
            continue
        for kw in kws:
            t = (r.get('targets') or {}).get(kw) or {}
            st = t.get('lineStats') or {}
            plays = [x['play'] for x in (t.get('lines') or []) if x.get('play')]
            ttfbs = [p['ttfb'] for p in plays if p.get('ttfb') is not None]
            rows.append({
                'id': r['id'], 'name': r['name'], 'group': r.get('group', ''),
                'keyword': kw,
                'searchMs': (t.get('search') or {}).get('ms'),
                'searchItems': (t.get('search') or {}).get('items'),
                'matchType': t.get('matchType', ''),
                'matched': (t.get('matched') or {}).get('name', ''),
                'detailMs': (t.get('detail') or {}).get('ms'),
                'lines': st.get('total', 0), 'ok': st.get('ok', 0),
                'tested': st.get('tested', 0),
                'minTtfb': min(ttfbs) if ttfbs else None,
                'error': t.get('error', ''),
            })
    return rows


def write_report(results, rows, kws, path_md, path_json):
    os.makedirs(os.path.dirname(path_md), exist_ok=True)
    with open(path_json, 'w', encoding='utf-8') as f:
        json.dump({'at': time.strftime('%Y-%m-%d %H:%M:%S'), 'keywords': kws,
                   'results': results}, f, ensure_ascii=False, indent=1)

    def cell(v):
        return '—' if v is None else str(v)

    L = []
    L.append('# 播放矩阵实测报告\n')
    L.append('生成时间：%s　目标剧：%s\n' % (time.strftime('%Y-%m-%d %H:%M:%S'), '、'.join(kws)))
    L.append('## 一、源 × 剧 总览\n')
    L.append('| 源 | 组 | 剧 | 搜索 | 命中 | 线路 | 可播 | 最快首字节 | 判定 |')
    L.append('|---|---|---|---|---|---|---|---|---|')
    for r in rows:
        if r.get('fatal'):
            L.append('| %s | — | — | — | — | — | — | — | 探针异常：%s |' % (r['name'] or r['id'], r['fatal'][:60]))
            continue
        verdict = '✅ 可播' if r['ok'] else ('⚠️ 有线路但全不可播' if r['lines'] else '❌ ' + (r['error'] or '无线路'))
        L.append('| %s | %s | %s | %s/%sms | %s | %d | %d | %s | %s |' % (
            r['name'], r['group'], r['keyword'],
            cell(r['searchItems']), cell(r['searchMs']),
            r['matched'] or '未命中', r['lines'], r['ok'],
            ('%sms' % r['minTtfb']) if r['minTtfb'] else '—', verdict))

    # 线路明细
    L.append('\n## 二、线路明细\n')
    for r in results:
        if r.get('fatal'):
            continue
        for kw in kws:
            t = (r.get('targets') or {}).get(kw) or {}
            lines = t.get('lines') or []
            if not lines:
                continue
            L.append('\n### %s · %s（%s）\n' % (r['name'], kw, (t.get('matched') or {}).get('name', '')))
            L.append('| 线路 | 集数 | 类型 | 解析 | 播放 | 首字节 | 分片 | 结果 |')
            L.append('|---|---|---|---|---|---|---|---|')
            for x in lines:
                rv = x.get('resolve') or {}
                pm = x.get('play') or {}
                seg = (pm.get('seg') or {})
                segtxt = '—'
                if seg:
                    segtxt = '%s/%sms' % (seg.get('status'), seg.get('ttfb'))
                    if seg.get('leaf'):
                        segtxt += '→%s' % seg['leaf'].get('status')
                L.append('| %s | %s | %s | %s | %s | %s | %s | %s |' % (
                    x.get('line'), x.get('eps', '—'), x.get('kind', '—'),
                    ('%s/%sms' % (rv.get('status'), rv.get('ms'))) if rv else '—',
                    ('%s' % pm.get('status')) if pm else '—',
                    ('%sms' % pm.get('ttfb')) if pm.get('ttfb') is not None else '—',
                    segtxt,
                    ('✅' if x.get('ok') else '❌ ' + str(x.get('note') or '')[:34])))

    with open(path_md, 'w', encoding='utf-8') as f:
        f.write('\n'.join(L) + '\n')
    return path_md


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--kw', default='凡人修仙传,第二个信号')
    ap.add_argument('--only', default='')
    ap.add_argument('--workers', type=int, default=8)
    ap.add_argument('--timeout', type=int, default=18)
    ap.add_argument('--media-timeout', type=int, default=20)
    args = ap.parse_args()

    kws = [x.strip() for x in args.kw.split(',') if x.strip()]
    data = json.load(open(INDEX, encoding='utf-8'))
    plugins = [p for p in data['plugins'] if p.get('enabled', True)]
    if args.only:
        want = set(x.strip() for x in args.only.split(',') if x.strip())
        plugins = [p for p in plugins if p['id'] in want]

    print('目标：%s　源数：%d　并发：%d' % ('、'.join(kws), len(plugins), args.workers), flush=True)
    results = []
    t_all = time.time()

    def run_one(p):
        if p['id'] == 'kanju':
            return probe_kanju(p, kws, args)
        return probe_source(p, kws, args)

    with ThreadPoolExecutor(max_workers=args.workers) as ex:
        futs = {ex.submit(run_one, p): p for p in plugins}
        for i, fu in enumerate(as_completed(futs), 1):
            p = futs[fu]
            try:
                r = fu.result()
            except Exception as e:
                r = {'id': p['id'], 'name': p['name'],
                     'fatal': type(e).__name__ + ': ' + str(e)[:150]}
            results.append(r)
            brief = []
            for kw in kws:
                t = (r.get('targets') or {}).get(kw, {})
                st = t.get('lineStats') or {}
                brief.append('%s: %s/%s' % (kw, st.get('ok', 0), st.get('total', 0)))
            print('[%2d/%d] %-14s %s' % (i, len(plugins), p['id'], '  '.join(brief)), flush=True)

    results.sort(key=lambda r: [p['id'] for p in plugins].index(r['id'])
                  if r['id'] in [p['id'] for p in plugins] else 99)
    rows = summarize(results, kws)
    stamp = time.strftime('%Y%m%d_%H%M%S')
    md = os.path.join(OUT_DIR, 'playback_matrix_%s.md' % stamp)
    js = os.path.join(OUT_DIR, 'playback_matrix_%s.json' % stamp)
    write_report(results, rows, kws, md, js)
    print('\n用时 %.1fs' % (time.time() - t_all))
    print('报告：%s' % md)
    print('明细：%s' % js)


if __name__ == '__main__':
    sys.exit(main())
