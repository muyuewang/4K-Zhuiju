#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把探针产出的 JSON 汇总成一份可读报告。

口径说明（很关键，否则会把 App 里根本看不到的线路算成「失败」）
--------------------------------------------------------------
`dropIndirectLines: true` 的源，App 会直接隐藏「非直链」线路
（网页播放页需要二次解析的那些）。这些线路用户在选择面板里看不到，
所以「App 可见线路」才是分母。报告里两者都列，避免把 1/2 误读成可播率 50%。
"""
import argparse
import glob
import json
import os
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
INDEX = os.path.join(ROOT, 'config', 'plugins', 'index.json')
OUT_DIR = os.path.join(ROOT, 'dist', 'probe')


def latest(pattern):
    files = glob.glob(os.path.join(OUT_DIR, pattern))
    if not files:
        return None
    return max(files, key=os.path.getmtime)


def load_main():
    f = latest('playback_matrix_*.json')
    if not f:
        raise SystemExit('没有 playback_matrix_*.json，先跑 probe_playback_matrix.py')
    return f, json.load(open(f, encoding='utf-8'))


def load_zhuiju():
    f = latest('zhuiju_matrix_*.json')
    if not f:
        return None, []
    d = json.load(open(f, encoding='utf-8'))
    res = {'id': 'zhuiju', 'name': '橘汁', 'group': '常用',
           'baseUrl': d.get('base', ''), 'script': 'zhuiju.js', 'targets': {}}
    for t in d.get('results') or []:
        res['targets'][t['keyword']] = t
    return f, [res]


def visible_lines(pl, lines):
    """按清单的 dropIndirectLines 还原「App 里能看到的线路」。"""
    if not pl or not pl.get('dropIndirectLines'):
        return lines
    return [l for l in lines if l.get('kind') != 'indirect']


def classify(per, pl):
    """给源一个总体结论。per 是该源每部剧的统计。"""
    if not per:
        return '无数据'
    oks = [v['okVisible'] for v in per.values()]
    vis = [v['visible'] for v in per.values()]
    errs = [v['error'] or '' for v in per.values()]
    joined = ' '.join(errs)
    if all(o > 0 for o in oks):
        return '可用'
    if any(o > 0 for o in oks):
        return '部分可用'
    if any(v > 0 for v in vis):
        return '线路全失败'
    if pl and pl.get('searchUnsupported'):
        return '不支持搜索'
    if pl and pl.get('id') == 'ddys':
        return '未适配（详情页无直链）'
    if '无同名/近似条目' in joined and any((v['items'] or 0) >= 10 for v in per.values()):
        return '搜索忽略关键词'
    if 'HTTP -1' in joined or 'Timeout' in joined or 'SSLError' in joined or 'Connection' in joined:
        return '网络不可达'
    if '403' in joined:
        return '站点拒绝(403)'
    if '验证' in joined:
        return '人机验证'
    if '业务错误' in joined:
        return '上游故障'
    if '404' in joined:
        return '接口 404'
    if '502' in joined or '500' in joined:
        return '站点 5xx'
    if '未命中' in joined:
        return '无此剧'
    return '不可用'


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--with-zhuiju', action='store_true', default=True)
    args = ap.parse_args()

    src_main, data = load_main()
    kws = data.get('keywords') or []
    results = data['results']
    zf, zres = load_zhuiju()
    if args.with_zhuiju and zres:
        by_id = {r['id']: r for r in results}
        for z in zres:
            by_id['zhuiju'] = z
        order = [p['id'] for p in json.load(open(INDEX, encoding='utf-8'))['plugins']]
        results = [by_id[i] for i in order if i in by_id]

    plugins = {p['id']: p for p in json.load(open(INDEX, encoding='utf-8'))['plugins']}

    # ---------- 汇总行 ----------
    table = []
    for r in results:
        if r.get('fatal'):
            table.append({'id': r['id'], 'name': r.get('name', ''), 'fatal': r['fatal'],
                          'per': {}, 'verdict': '探针异常'})
            continue
        per = {}
        for kw in kws:
            t = (r.get('targets') or {}).get(kw) or {}
            pl = plugins.get(r['id'])
            lines = t.get('lines') or []
            vis = visible_lines(pl, lines)
            ok_vis = [l for l in vis if l.get('ok')]
            ttfb = [(l.get('play') or {}).get('ttfb') for l in ok_vis
                    if (l.get('play') or {}).get('ttfb') is not None]
            per[kw] = {
                'searchMs': (t.get('search') or {}).get('ms'),
                'items': (t.get('search') or {}).get('items'),
                'matched': (t.get('matched') or {}).get('name', ''),
                'detailMs': (t.get('detail') or {}).get('ms'),
                'visible': len(vis), 'okVisible': len(ok_vis),
                'all': len(lines), 'okAll': sum(1 for l in lines if l.get('ok')),
                'minTtfb': min(ttfb) if ttfb else None,
                'error': t.get('error') or '',
                'bootstrap': (r.get('bootstrap') or {}).get('status'),
            }
        table.append({'id': r['id'], 'name': r.get('name', ''),
                      'group': r.get('group', ''), 'per': per,
                      'verdict': classify(per, plugins.get(r['id']))})

    # ---------- 写报告 ----------
    L = []
    now = time.strftime('%Y-%m-%d %H:%M')
    L.append('# 全源播放实测报告')
    L.append('')
    L.append('目标剧：%s　生成时间：%s　源数：%d' % ('、'.join(kws), now, len(table)))
    L.append('数据来源：`%s`' % os.path.basename(src_main) +
             ('、`%s`' % os.path.basename(zf) if zf else ''))
    L.append('')
    L.append('> 口径：**可播/可见** 中的「可见」是按源清单 `dropIndirectLines` 还原的，'
             '即 App 线路面板里用户真正能点到的条数。「可播」= m3u8 清单 200 且首个分片可取。')
    L.append('')

    # 概览
    ok_src = [t for t in table if t['verdict'] in ('可用', '部分可用')]
    L.append('## 一、总体')
    L.append('')
    L.append('| 结论 | 源数 | 源 |')
    L.append('|---|---|---|')
    for v in ('可用', '部分可用', '线路全失败', '不支持搜索', '搜索忽略关键词',
              '无此剧', '上游故障', '人机验证', '站点拒绝(403)', '接口 404',
              '站点 5xx', '网络不可达', '不可用', '探针异常'):
        grp = [t for t in table if t['verdict'] == v]
        if grp:
            L.append('| %s | %d | %s |' % (v, len(grp), '、'.join(t['name'] for t in grp)))
    L.append('')

    # 主表
    L.append('## 二、源 × 剧 明细')
    L.append('')
    head = '| 源 | 组 |'
    sep = '|---|---|'
    for kw in kws:
        head += ' %s 可播/可见 | 首字节 |' % kw
        sep += '---|---|'
    head += ' 搜索 | 详情 | 结论 |'
    sep += '---|---|---|'
    L.append(head)
    L.append(sep)
    for t in table:
        if t.get('fatal'):
            L.append('| %s | — |' % t['name'] + ' — | — |' * len(kws) + ' — | — | 探针异常 |')
            continue
        row = '| %s | %s |' % (t['name'], t.get('group', ''))
        for kw in kws:
            p = t['per'][kw]
            if p['visible'] or p['okVisible']:
                cell = '**%d/%d**' % (p['okVisible'], p['visible'])
                if p['all'] != p['visible']:
                    cell += '（全 %d/%d）' % (p['okAll'], p['all'])
            elif p['error']:
                cell = '—'
            else:
                cell = '0/0'
            row += ' %s | %s |' % (cell, ('%sms' % p['minTtfb']) if p['minTtfb'] else '—')
        any_p = list(t['per'].values())
        row += ' %s | %s | %s |' % (
            next((('%sms' % p['searchMs']) for p in any_p if p['searchMs']), '—'),
            next((('%sms' % p['detailMs']) for p in any_p if p['detailMs']), '—'),
            t['verdict'])
        L.append(row)
    L.append('')

    # 可播线路排行
    L.append('## 三、可播线路延迟排行（两剧合并，取每条线路首字节）')
    L.append('')
    line_rows = []
    for r in results:
        if r.get('fatal'):
            continue
        for kw in kws:
            t = (r.get('targets') or {}).get(kw) or {}
            for l in visible_lines(plugins.get(r['id']), t.get('lines') or []):
                p = l.get('play') or {}
                if l.get('ok') and p.get('ttfb') is not None:
                    line_rows.append((p['ttfb'], r['name'], l.get('line'),
                                      p.get('kind'), p.get('status'), kw))
    line_rows.sort()
    L.append('| # | 首字节 | 源 | 线路 | 类型 | 剧 |')
    L.append('|---|---|---|---|---|---|')
    for i, (ttfb, src, ln, kind, st, kw) in enumerate(line_rows[:25], 1):
        L.append('| %d | **%dms** | %s | %s | %s | %s |' % (i, ttfb, src, ln, kind, kw))
    L.append('')
    if line_rows:
        slow = line_rows[-5:][::-1]
        L.append('最慢 5 条：')
        L.append('')
        for ttfb, src, ln, kind, st, kw in slow:
            L.append('- %sms　%s · %s（%s）' % (ttfb, src, ln, kw))
        L.append('')

    # 失败清单
    L.append('## 四、失败线路与原因')
    L.append('')
    by_reason = {}
    for r in results:
        if r.get('fatal'):
            continue
        for kw in kws:
            t = (r.get('targets') or {}).get(kw) or {}
            for l in t.get('lines') or []:
                if l.get('ok') or l.get('kind') == 'indirect':
                    continue
                note = l.get('note') or '未知'
                key = note.split('HTTP')[0].strip() or note
                by_reason.setdefault(key, []).append(
                    '%s·%s（%s）' % (r['name'], l.get('line'), kw))
    for k, v in sorted(by_reason.items(), key=lambda x: -len(x[1])):
        L.append('- **%s** × %d：%s' % (k, len(v), '、'.join(sorted(set(v))[:12])))
    L.append('')

    # 源级故障
    L.append('## 五、源级故障')
    L.append('')
    for t in table:
        if t['verdict'] in ('可用', '部分可用'):
            continue
        errs = [p['error'] for p in t['per'].values() if p['error']]
        L.append('- **%s**（%s）：%s' % (t['name'], t.get('group', ''), errs[0] if errs else t['verdict']))
    L.append('')

    out = os.path.join(OUT_DIR, 'FINAL_probe_%s.md' % time.strftime('%Y%m%d_%H%M'))
    with open(out, 'w', encoding='utf-8') as f:
        f.write('\n'.join(L) + '\n')
    print('报告：', out)
    return out


if __name__ == '__main__':
    main()
