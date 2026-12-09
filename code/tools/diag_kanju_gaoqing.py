# -*- coding: utf-8 -*-
"""诊断：看剧「高清-官方B」为何探针 403、浏览器却能播。

探针 probe_media 会强行带 `Referer: https://kanju.ai/`，
而 kanju 网页 index.html 有 `<meta name="referrer" content="no-referrer">`，
浏览器发媒体请求时不带 Referer。两者差一个头，可能就是 403 的原因。

用法：python code/tools/diag_kanju_gaoqing.py
"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import requests

from probe_playback_matrix import (UA, build, kanju_req, mk_session, unwrap)

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
INDEX = os.path.join(ROOT, 'config', 'plugins', 'index.json')

TARGET_ID = 'av_P-2fvsUWEahkU1ofbAB1UZI7ehaRWVSzZKiwoEzs1_oIaPbKzyKBl17pziV2cPhM9pFDJhgikk983lI'
TARGET_NAME = '凡人修仙传'
WANT_LABELS = ('高清-官方B', '1080P-官方S')


def load_plugin():
    with open(INDEX, encoding='utf-8') as f:
        data = json.load(f)
    items = data.get('plugins') if isinstance(data, dict) else data
    for p in items:
        if p.get('id') == 'kanju':
            return p
    raise SystemExit('index.json 里没有 kanju')


def main():
    pl = load_plugin()
    base = pl['baseUrl'].rstrip('/')
    sess = mk_session(pl)

    boot = pl.get('bootstrap') or {}
    burl, bqp = build(pl, boot, {})
    r = kanju_req(sess, burl, bqp, pl, boot.get('method', 'POST'),
                  boot.get('body'), {'Content-Type': 'application/json'})
    print('bootstrap ->', r['status'], 'cookie=', bool(sess.cookies.get_dict()))

    dr = kanju_req(sess, base + '/v1/catalog/' + TARGET_ID, {}, pl)
    d = unwrap(json.loads(dr['text']))
    eps = d.get('episodes') or []
    print('%s 集数=%d' % (TARGET_NAME, len(eps)))
    token = eps[0].get('token')
    print('第一集 token=', token[:24] + '...')

    rr = kanju_req(sess, base + '/v1/playback/resolve/' + token, {'view': 'compact'}, pl)
    rd = unwrap(json.loads(rr['text']))
    opts = rd.get('line_options') or []
    print('线路数=%d' % len(opts))

    for o in opts:
        label = (o.get('display_label') or o.get('label') or o.get('provider_name') or '')
        if label not in WANT_LABELS:
            continue
        u = o.get('url') or ''
        print('\n===== %s  (%s)' % (label, o.get('url_kind') or '?'))
        if u.startswith('resolve://'):
            tk = u[len('resolve://'):]
            lr = kanju_req(sess, base + '/v1/playback/resolve-line', {'view': 'compact'},
                           pl, method='POST',
                           body=json.dumps({'ticket': tk}),
                           headers={'Content-Type': 'application/json'})
            ld = unwrap(json.loads(lr['text']))
            u = ((ld.get('line') or {}).get('url') or '')
            print(' 换票 %s -> %s' % (lr['status'], u[:110]))
        if not u.startswith('http'):
            print(' 无可用地址，跳过')
            continue
        try_tests(u)


def try_tests(url):
    """四种头组合，看 403 到底由哪个头引起。"""
    cases = [
        ('裸请求（无 Referer / 无 Range）', {}),
        ('Referer=kanju.ai（探针当前做法）', {'Referer': 'https://kanju.ai/'}),
        ('Range 0-1024 + 无 Referer', {'Range': 'bytes=0-1024'}),
        ('Referer=kanju.ai + Range 0-1024', {'Referer': 'https://kanju.ai/',
                                            'Range': 'bytes=0-1024'}),
    ]
    for name, extra in cases:
        h = {'User-Agent': UA, 'Accept': '*/*'}
        h.update(extra)
        try:
            r = requests.get(url, headers=h, timeout=15, stream=True, allow_redirects=True)
            raw = next(r.iter_content(2048), b'') or b''
            ct = r.headers.get('content-type', '')
            print('  %-32s %s  %-28s %d bytes  head=%r'
                  % (name, r.status_code, ct[:28], len(raw), raw[:60]))
            r.close()
        except Exception as e:
            print('  %-32s ERR %s' % (name, type(e).__name__ + ': ' + str(e)[:60]))


if __name__ == '__main__':
    main()
