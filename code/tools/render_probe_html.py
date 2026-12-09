#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把探针 JSON 渲染成单文件 HTML 报告（无外部依赖，可直接双击打开）。

数据全部来自 probe_playback_matrix.py / probe_zhuiju_matrix.js 的产物，
这里只做展示，不重新测、不猜数据。
"""
import glob
import html
import json
import os
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OUT_DIR = os.path.join(ROOT, 'dist', 'probe')
INDEX = os.path.join(ROOT, 'config', 'plugins', 'index.json')


def latest(pat):
    fs = glob.glob(os.path.join(OUT_DIR, pat))
    return max(fs, key=os.path.getmtime) if fs else None


def load_all():
    main = latest('playback_matrix_*.json')
    d = json.load(open(main, encoding='utf-8'))
    results = {r['id']: r for r in d['results']}
    zf = latest('zhuiju_matrix_*.json')
    if zf:
        z = json.load(open(zf, encoding='utf-8'))
        targets = {t['keyword']: t for t in z.get('results') or []}
        results['zhuiju'] = {'id': 'zhuiju', 'name': '橘汁', 'group': '常用',
                             'targets': targets, 'script': 'zhuiju.js'}
    return d, results, os.path.basename(main), (os.path.basename(zf) if zf else '')


def esc(s):
    return html.escape(str(s or ''))


def main():
    d, results, main_name, zname = load_all()
    kws = d.get('keywords') or []
    idx = json.load(open(INDEX, encoding='utf-8'))
    plugins = idx['plugins']
    order = [p['id'] for p in plugins]

    rows = []
    for p in plugins:
        r = results.get(p['id'])
        if not r:
            continue
        per = {}
        for kw in kws:
            t = (r.get('targets') or {}).get(kw) or {}
            lines = t.get('lines') or []
            vis = lines
            if p.get('dropIndirectLines'):
                vis = [l for l in lines if l.get('kind') != 'indirect']
            okv = [l for l in vis if l.get('ok')]
            ttfbs = [(l.get('play') or {}).get('ttfb') for l in okv
                     if (l.get('play') or {}).get('ttfb') is not None]
            per[kw] = {
                'vis': len(vis), 'ok': len(okv), 'all': len(lines),
                'okAll': sum(1 for l in lines if l.get('ok')),
                'ttfb': min(ttfbs) if ttfbs else None,
                'searchMs': (t.get('search') or {}).get('ms'),
                'detailMs': (t.get('detail') or {}).get('ms'),
                'items': (t.get('search') or {}).get('items'),
                'matched': (t.get('matched') or {}).get('name', ''),
                'error': t.get('error') or '',
            }
        rows.append({'id': p['id'], 'name': p['name'], 'group': p.get('group', ''),
                     'per': per, 'script': p.get('script', '').split('/')[-1]})

    # 结论分类
    def verdict(row):
        oks = [v['ok'] for v in row['per'].values()]
        vis = [v['vis'] for v in row['per'].values()]
        errs = ' '.join(v['error'] for v in row['per'].values())
        p = next(x for x in plugins if x['id'] == row['id'])
        if all(o > 0 for o in oks):
            return 'ok', '可用'
        if any(o > 0 for o in oks):
            return 'part', '部分可用'
        if any(v > 0 for v in vis):
            return 'bad', '线路全失败'
        if p.get('searchUnsupported'):
            return 'off', '不支持搜索'
        if '无同名/近似条目' in errs and any((v['items'] or 0) >= 10 for v in row['per'].values()):
            return 'off', '搜索忽略关键词'
        if 'HTTP -1' in errs or 'Connection' in errs or 'SSLError' in errs or 'Timeout' in errs:
            return 'off', '网络不可达'
        if '403' in errs:
            return 'off', '403 拒绝'
        if '验证' in errs:
            return 'off', '人机验证'
        if '业务错误' in errs:
            return 'off', '上游故障'
        if '404' in errs:
            return 'off', '接口 404'
        if '500' in errs or '502' in errs:
            return 'off', '站点 5xx'
        if p['id'] == 'ddys':
            return 'off', '未适配'
        return 'off', '无此剧'

    for r in rows:
        r['level'], r['verdict'] = verdict(r)

    groups = {}
    for r in rows:
        groups.setdefault(r['verdict'], []).append(r['name'])

    # 可播线路排行
    line_rows = []
    for p in plugins:
        r = results.get(p['id'])
        if not r:
            continue
        for kw in kws:
            t = (r.get('targets') or {}).get(kw) or {}
            lines = t.get('lines') or []
            if p.get('dropIndirectLines'):
                lines = [l for l in lines if l.get('kind') != 'indirect']
            for l in lines:
                pm = l.get('play') or {}
                if l.get('ok') and pm.get('ttfb') is not None:
                    line_rows.append({'ttfb': pm['ttfb'], 'src': p['name'],
                                      'line': l.get('line'), 'kind': pm.get('kind'),
                                      'kw': kw})
    line_rows.sort(key=lambda x: x['ttfb'])
    top = line_rows[:18]
    maxt = max((x['ttfb'] for x in top), default=1)

    # 失败原因聚合
    reasons = {}
    for p in plugins:
        r = results.get(p['id'])
        if not r:
            continue
        for kw in kws:
            t = (r.get('targets') or {}).get(kw) or {}
            for l in t.get('lines') or []:
                if l.get('ok') or l.get('kind') == 'indirect':
                    continue
                note = (l.get('note') or '未知').split('HTTPSConnectionPool')[0].strip()
                key = note.split('：')[0][:40] or '未知'
                reasons.setdefault(key, []).append('%s·%s' % (p['name'], l.get('line')))

    n_ok = sum(1 for r in rows if r['level'] == 'ok')
    n_part = sum(1 for r in rows if r['level'] == 'part')
    n_bad = sum(1 for r in rows if r['level'] == 'bad')
    n_off = sum(1 for r in rows if r['level'] == 'off')
    total_lines = sum(v['all'] for r in rows for v in r['per'].values())
    total_ok = sum(v['okAll'] for r in rows for v in r['per'].values())

    stamp = time.strftime('%Y-%m-%d %H:%M')

    CSS = """
:root{--bg:#0f1013;--card:#17191e;--line:#252932;--fg:#e8eaee;--muted:#8b92a0;
--ok:#3fb950;--part:#d29922;--bad:#f85149;--off:#6e7681;--accent:#58a6ff;
--bar:#1f6feb}
@media (prefers-color-scheme: light){
 :root{--bg:#f6f7f9;--card:#fff;--line:#e4e7ec;--fg:#1a1d23;--muted:#5f6773;
 --ok:#1a7f37;--part:#9a6700;--bad:#cf222e;--off:#8c959f;--accent:#0969da;--bar:#4d9bff}
}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--fg);
font-family:-apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif;
line-height:1.6;-webkit-font-smoothing:antialiased}
.wrap{max-width:1080px;margin:0 auto;padding:40px 24px 80px}
h1{font-size:26px;font-weight:600;margin:0 0 6px;letter-spacing:-.2px}
.sub{color:var(--muted);font-size:13px;margin-bottom:28px}
@media (prefers-color-scheme: light){.sub{color:var(--muted)}}
.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:12px;margin-bottom:36px}
.card{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:16px 18px}
.card .n{font-size:28px;font-weight:600;font-variant-numeric:tabular-nums;line-height:1.2}
.card .l{font-size:12px;color:var(--muted);margin-top:2px}
.card.ok .n{color:var(--ok)}.card.part .n{color:var(--part)}
.card.bad .n{color:var(--bad)}.card.off .n{color:var(--off)}
h2{font-size:15px;font-weight:600;margin:36px 0 14px;padding-bottom:8px;
border-bottom:1px solid var(--line);letter-spacing:.2px}
table{width:100%;border-collapse:collapse;font-size:13px}
th{text-align:left;font-weight:500;color:var(--muted);font-size:12px;
padding:8px 10px;border-bottom:1px solid var(--line);white-space:nowrap}
td{padding:9px 10px;border-bottom:1px solid var(--line);vertical-align:middle}
tr:last-child td{border-bottom:none}
td.num{font-variant-numeric:tabular-nums;white-space:nowrap}
.tag{display:inline-block;padding:1px 7px;border-radius:5px;font-size:11px;
border:1px solid currentColor;line-height:1.5;white-space:nowrap}
.tag.ok{color:var(--ok)}.tag.part{color:var(--part)}
.tag.bad{color:var(--bad)}.tag.off{color:var(--off)}
.amber{color:var(--part)}.green{color:var(--ok)}.red{color:var(--bad)}.gray{color:var(--off)}
.bar{height:20px;display:flex;align-items:center;gap:8px}
.bar i{display:block;height:6px;border-radius:3px;background:var(--bar);min-width:3px}
.bar b{font-size:12px;font-weight:500;font-variant-numeric:tabular-nums;white-space:nowrap}
.mono{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px}
.note{background:var(--card);border:1px solid var(--line);border-left:3px solid var(--accent);
border-radius:8px;padding:14px 16px;font-size:13px;color:var(--muted);margin:18px 0}
.note b{color:var(--fg);font-weight:500}
ul{margin:8px 0 0;padding-left:20px}
li{margin:4px 0;font-size:13px}
.foot{margin-top:44px;padding-top:16px;border-top:1px solid var(--line);
font-size:12px;color:var(--muted)}
"""

    H = ['<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">',
         '<meta name="viewport" content="width=device-width,initial-scale=1">',
         '<title>全源播放实测报告</title><style>%s</style></head><body><div class="wrap">' % CSS]

    H.append('<h1>全源播放实测报告</h1>')
    H.append('<div class="sub">目标剧：%s　·　%d 个源　·　%s　·　数据：%s%s</div>' % (
        '、'.join(kws), len(rows), stamp, esc(main_name),
        ('、' + esc(zname)) if zname else ''))

    H.append('<div class="cards">')
    H.append('<div class="card ok"><div class="n">%d</div><div class="l">两部剧都能播</div></div>' % n_ok)
    H.append('<div class="card part"><div class="n">%d</div><div class="l">只有一部能播</div></div>' % n_part)
    H.append('<div class="card bad"><div class="n">%d</div><div class="l">有线路但全失败</div></div>' % n_bad)
    H.append('<div class="card off"><div class="n">%d</div><div class="l">源级不可用</div></div>' % n_off)
    H.append('<div class="card"><div class="n">%d/%d</div><div class="l">可见线路可播</div></div>'
             % (total_ok, total_lines))
    H.append('</div>')

    # 表
    H.append('<h2>源 × 剧</h2>')
    H.append('<table><thead><tr><th>源</th><th>组</th>')
    for kw in kws:
        H.append('<th>%s</th><th>首字节</th>' % esc(kw))
    H.append('<th>搜索</th><th>结论</th></tr></thead><tbody>')
    for r in rows:
        cls = {'ok': 'ok', 'part': 'part', 'bad': 'bad', 'off': 'off'}[r['level']]
        H.append('<tr><td><b>%s</b></td><td class="gray">%s</td>' % (esc(r['name']), esc(r['group'])))
        for kw in kws:
            v = r['per'][kw]
            if v['vis'] or v['ok']:
                s = '<b class="%s">%d/%d</b>' % ('green' if v['ok'] else 'red', v['ok'], v['vis'])
                if v['all'] != v['vis']:
                    s += ' <span class="gray">全%d/%d</span>' % (v['okAll'], v['all'])
            else:
                s = '<span class="gray">—</span>'
            H.append('<td>%s</td><td class="num %s">%s</td>' % (
                s, 'green' if (v['ttfb'] or 9999) < 1000 else '',
                ('%dms' % v['ttfb']) if v['ttfb'] else '—'))
        sm = next((v['searchMs'] for v in r['per'].values() if v['searchMs']), None)
        H.append('<td class="num gray">%s</td>' % (('%dms' % sm) if sm else '—'))
        H.append('<td><span class="tag %s">%s</span></td></tr>' % (cls, esc(r['verdict'])))
    H.append('</tbody></table>')

    # 延迟排行
    H.append('<h2>可播线路首字节排行</h2>')
    H.append('<table><thead><tr><th style="width:34px">#</th><th>源 / 线路</th>'
             '<th>剧</th><th style="width:260px">首字节</th></tr></thead><tbody>')
    for i, x in enumerate(top, 1):
        w = max(3, int(x['ttfb'] / maxt * 210))
        H.append('<tr><td class="num gray">%d</td><td><b>%s</b> <span class="gray mono">%s</span></td>'
                 '<td class="gray">%s</td><td><div class="bar"><i style="width:%dpx"></i>'
                 '<b>%dms</b></div></td></tr>' % (
                     i, esc(x['src']), esc(x['line']), esc(x['kw']), w, x['ttfb']))
    H.append('</tbody></table>')

    # 故障
    H.append('<h2>失败线路原因</h2><ul>')
    for k, v in sorted(reasons.items(), key=lambda x: -len(x[1]))[:10]:
        H.append('<li><b>%s</b> × %d　<span class="gray">%s</span></li>' % (
            esc(k), len(v), esc('、'.join(sorted(set(v))[:8]))))
    H.append('</ul>')

    # 说明
    H.append('<div class="note"><b>口径</b><br>'
             '「可/见」= 可播线路数 / App 线路面板里能点到的线路数。清单配了 '
             '<span class="mono">dropIndirectLines</span> 的源会隐藏网页播放线，'
             '这些线路用户看不到，所以不计入分母；括号里的「全 x/y」是含被隐藏线路的原始数字。<br><br>'
             '<b>可播</b> = m3u8 清单返回 200 且含 <span class="mono">#EXTM3U</span>，'
             '并且第一个分片（或子清单）也能取到。只测到清单不算可播——'
             '这正是「点了转圈却不出画面」的常见原因。<br><br>'
             '<b>延迟</b> = 该线路首个响应字节耗时，含 CDN 建连与首包，不含播放器解码。</div>')

    H.append('<div class="foot">数据：%s　·　由 code/tools/probe_playback_matrix.py 与 '
             'probe_zhuiju_matrix.js 实测生成，未使用估算值。</div>' % esc(main_name))
    H.append('</div></body></html>')

    out = os.path.join(OUT_DIR, 'report_%s.html' % time.strftime('%Y%m%d_%H%M'))
    with open(out, 'w', encoding='utf-8') as f:
        f.write('\n'.join(H))
    print('HTML：', out)
    print('摘要：可用 %d / 部分 %d / 线路全失败 %d / 源级不可用 %d' % (n_ok, n_part, n_bad, n_off))
    print('可见线路可播 %d/%d' % (total_ok, total_lines))
    return out


if __name__ == '__main__':
    main()
