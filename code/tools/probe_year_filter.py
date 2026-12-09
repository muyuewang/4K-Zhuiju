"""探测各源分类接口是否支持按年份筛选。

要回答的问题只有一个：给 list 请求加 `year=2026` 之后，
返回条目的年份是否真的被筛到当年。判据不能只看"有没有报错"，
必须比对前后两批结果的 vod_year 分布 —— 有的接口对未知参数
静默忽略，状态照样 200。

用法：
    python code/tools/probe_year_filter.py            # 探全部候选源
    python code/tools/probe_year_filter.py kanju      # 只探一个
"""

import json
import re
import sys
import urllib.parse

import requests

requests.packages.urllib3.disable_warnings()

YEAR = 2026
UA = ('Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0 Safari/537.36')
PROXY = 'http://127.0.0.1:7870'


def get(url, params=None, proxy=None, headers=None, timeout=20):
    kw = dict(timeout=timeout, verify=False, headers=headers or {'User-Agent': UA})
    if proxy:
        kw['proxies'] = {'http': proxy, 'https': proxy}
    try:
        r = requests.get(url, params=params, **kw)
        return r.status_code, r.text
    except Exception as e:
        return -1, str(e)


def years_of(items):
    ys = []
    for it in items:
        y = it.get('year') or it.get('vod_year') or 0
        try:
            ys.append(int(y))
        except (TypeError, ValueError):
            ys.append(0)
    return ys


def mac_json_items(text):
    """MacCMS `{code:1,list:[...]}` 的条目列表。"""
    try:
        d = json.loads(text)
    except Exception:
        return None
    if isinstance(d, dict):
        lst = d.get('list')
        if isinstance(lst, dict):
            lst = lst.get('list')
        if isinstance(lst, list):
            return lst
    if isinstance(d, list):
        return d
    return None


def summarize(name, base, tests, proxy=None):
    print('\n================ %s ================' % name)
    for label, url, params in tests:
        code, text = get(url, params, proxy=proxy)
        if code == -1:
            print('  %-14s 连接失败: %s' % (label, text[:70]))
            continue
        items = mac_json_items(text)
        if items is None:
            print('  %-14s HTTP %s  非 MacCMS JSON  len=%d  head=%s'
                  % (label, code, len(text), text[:70].replace('\n', ' ')))
            continue
        ys = years_of(items)
        from collections import Counter
        c = Counter(ys)
        top = ', '.join('%d×%d' % (y, n) for y, n in c.most_common(6))
        hit = sum(1 for y in ys if y == YEAR)
        print('  %-14s HTTP %s  %2d 条  当年 %2d 条  | %s'
              % (label, code, len(items), hit, top))


def main():
    only = sys.argv[1] if len(sys.argv) > 1 else ''

    def want(pid):
        return not only or pid == only

    if want('fuying4k'):
        b = 'https://feikuju.com/api/fuyingapi.php'
        base = {'fy': '4k', 'ac': 'detail', 't': '2', 'pg': '1'}
        summarize('fuying4k 电视剧', b, [
            ('无 year', b, base),
            ('year=2026', b, dict(base, year='2026')),
            ('year=2025', b, dict(base, year='2025')),
        ])

    if want('jinying'):
        b = 'https://jyzyapi.com/provide/vod/'
        base = {'ac': 'detail', 't': '3', 'pg': '1'}
        summarize('jinying 剧集', b, [
            ('无 year', b, base),
            ('year=2026', b, dict(base, year='2026')),
        ])

    if want('juzong'):
        b = 'https://www.juzong01.me/index.php/ajax/data'
        base = {'mid': '1', 'ac': 'detail', 'page': '1', 'limit': '20', 'tid': '2'}
        summarize('juzong 剧集', b, [
            ('无 year', b, base),
            ('year=2026', b, dict(base, year='2026')),
        ])

    if want('kanju'):
        b = 'https://kanju.ai/v1/browse/catalog'
        base = {'page': '1', 'limit': '20', 'kind': 'series'}
        for label, extra in [('无 year', {}), ('year=2026', {'year': '2026'}),
                             ('years=2026', {'years': '2026'}),
                             ('year_from=2026', {'year_from': '2026'})]:
            code, text = get(b, dict(base, **extra),
                             headers={'User-Agent': UA, 'Accept': 'application/json'})
            print('  %-16s HTTP %s len=%d  %s'
                  % (label, code, len(text), text[:100].replace('\n', ' ')))

    if want('yuny'):
        b = 'https://www.yuny.app/app/video-search/label-v2'
        for label, body in [
            ('无 year', {'current': 1, 'size': 18, 'type': '剧集'}),
            ('year=2026', {'current': 1, 'size': 18, 'type': '剧集', 'year': '2026'}),
        ]:
            try:
                r = requests.post(b, json=body, timeout=20, verify=False,
                                  headers={'User-Agent': UA,
                                           'Content-Type': 'application/json'})
                print('  %-12s HTTP %s len=%d  %s'
                      % (label, r.status_code, len(r.text), r.text[:120].replace('\n', ' ')))
            except Exception as e:
                print('  %-12s 失败 %s' % (label, str(e)[:70]))

    if want('jisu'):
        b = 'https://jisuzhuiju.com/filter'
        base = {'channel': '1', 'sort': 'hot', 'page': '1'}
        for label, extra in [('无 year', {}), ('year=2026', {'year': '2026'}),
                             ('area=&year=2026', {'year': '2026', 'area': ''})]:
            code, text = get(b, dict(base, **extra), proxy=PROXY)
            cnt = len(re.findall(r'2026', text))
            print('  %-16s HTTP %s len=%-7d 页面出现 2026 %d 次'
                  % (label, code, len(text), cnt))

    if want('kvm4k'):
        b = 'https://www.4kvm.net/filter'
        base = {'classify': '2', 'page': '1'}
        for label, extra in [('无 year', {}), ('year=2026', {'year': '2026'})]:
            code, text = get(b, dict(base, **extra), proxy=PROXY)
            print('  %-14s HTTP %s len=%d  2026出现%d次'
                  % (label, code, len(text), len(re.findall(r'2026', text))))


if __name__ == '__main__':
    main()
