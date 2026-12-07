# -*- coding: utf-8 -*-
"""双通道探活：直连 + 本机代理，取任一成功。

pages-direct-upload 站点下发的 27 个采集源，逐个测：
  1. ac=list&pg=1  -> 列表可解析、有分类
  2. ac=detail&ids=<首条id> -> 播放地址是否含 m3u8
输出 dist/probe/pages_sources_report.json
"""
import json
import os
import re
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

import requests
import urllib3

urllib3.disable_warnings()

OUT_DIR = os.path.join(os.path.dirname(__file__), "..", "..", "dist", "probe")
OUT_JSON = os.path.join(OUT_DIR, "pages_sources_report.json")
UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)
PROXY = {"http": "http://127.0.0.1:2300", "https": "http://127.0.0.1:2300"}

CANDIDATES = [
    # 4K路线的域名会换（2026-12-07 从 kuyingju.cc 换到 feikuju.com）。
    # 这份清单只用于粗探活，正式换域名请跑 code/tools/check_fuying4k.py。
    ("fuying4k", "4K路线", "https://feikuju.com/api/fuyingapi.php?fy=4k", "json"),
    ("hongniu", "红牛资源", "https://www.hongniuzy2.com/api.php/provide/vod", "json"),
    ("mdzy", "魔都资源", "https://www.mdzyapi.com/api.php/provide/vod", "json"),
    ("xinlang", "新浪资源", "https://api.xinlangapi.com/xinlangapi.php/provide/vod", "json"),
    ("xigua", "西瓜", "https://caiji.xgzyapi.com/api.php/provide/vod/at/xml/", "xml"),
    ("wsyzy", "无水印资源", "https://api.wsyzy.net/api.php/provide/vod", "json"),
    ("jszy", "极速资源", "https://jszyapi.com/api.php/provide/vod", "json"),
    ("yyzy1080", "优质资源", "https://api.yzzy-api.com/inc/apijson.php", "json"),
    ("ikun", "iKun资源", "https://ikunzyapi.com/api.php/provide/vod", "json"),
    ("suoni", "索尼资源", "https://suoniapi.com/api.php/provide/vod", "json"),
    ("iqiyi", "爱奇艺资源", "https://iqiyizyapi.com/api.php/provide/vod", "json"),
    ("ruyi", "如意资源", "https://cj.rycjapi.com/api.php/provide/vod", "json"),
    ("hhzy", "豪华资源", "https://hhzyapi.com/api.php/provide/vod", "json"),
    ("maoyan", "猫眼资源", "https://api.maoyanapi.top/api.php/provide/vod", "json"),
    ("dytt", "电影天堂", "http://caiji.dyttzyapi.com/api.php/provide/vod", "json"),
    ("dbzy", "豆瓣资源", "https://caiji.dbzy5.com/api.php/provide/vod", "json"),
    ("ffzy", "非凡资源", "https://api.ffzyapi.com/api.php/provide/vod", "json"),
    ("subo", "速播资源", "https://subocaiji.com/api.php/provide/vod", "json"),
    ("jinying", "金鹰资源", "https://jyzyapi.com/api.php/provide/vod", "json"),
    ("uku", "U酷资源", "https://api.ukuapi88.com/api.php/provide/vod", "json"),
    ("bfzy", "暴风资源", "https://bfzyapi.com/api.php/provide/vod", "json"),
    ("zuida", "最大资源", "https://api.zuidapi.com/api.php/provide/vod", "json"),
    ("wujin", "无尽资源", "https://api.wujinapi.me/api.php/provide/vod", "json"),
    ("zy360", "360资源", "https://360zyzz.com/api.php/provide/vod", "json"),
    ("maotai", "茅台资源", "https://caiji.maotaizy.cc/api.php/provide/vod", "json"),
    ("niuniu", "牛牛资源", "https://api.niuniuzy.me/api.php/provide/vod", "json"),
    ("liangzi", "量子资源", "https://cj.lzcaiji.com/api.php/provide/vod", "json"),
    ("mg", "mg", "https://caiji.mgzyapi.com/api.php/provide/vod", "json"),
]


def new_session(proxy):
    s = requests.Session()
    s.trust_env = False
    if proxy:
        s.proxies = PROXY
    return s


def get(url, proxy, timeout=14):
    s = new_session(proxy)
    r = s.get(url, headers={"User-Agent": UA, "Accept": "application/json,text/xml,*/*"},
              timeout=timeout, verify=False)
    return r


def parse_list(body, typ):
    out = {"items": 0, "classes": [], "first_id": None, "first_title": None}
    if typ == "xml" or body.lstrip().startswith("<?xml") or body.lstrip().startswith("<rss"):
        out["items"] = len(re.findall(r"<video>", body, re.I))
        m = re.search(r"<video>([\s\S]*?)</video>", body, re.I)
        if m:
            i = re.search(r"<id>([\s\S]*?)</id>", m.group(1), re.I)
            n = re.search(r"<name>([\s\S]*?)</name>", m.group(1), re.I)
            out["first_id"] = i.group(1).strip() if i else None
            out["first_title"] = n.group(1).strip() if n else None
        return out
    d = json.loads(body)
    lst = d.get("list") or []
    out["items"] = len(lst)
    out["classes"] = [{"id": str(c.get("type_id")), "name": c.get("type_name")}
                      for c in (d.get("class") or [])]
    if lst:
        out["first_id"] = lst[0].get("vod_id")
        out["first_title"] = lst[0].get("vod_name")
    return out


def parse_detail(body, typ):
    out = {"lines": [], "m3u8": None}
    if typ == "xml" or body.lstrip().startswith("<?xml") or body.lstrip().startswith("<rss"):
        if body.lstrip().startswith("{"):
            pass
        dds = re.findall(r"<dd(?:\s[^>]*)?>([\s\S]*?)</dd>", body, re.I)
        blob = " ".join(dds)
        m = re.search(r"(https?://[^\s<]+?\.m3u8)", blob)
        out["m3u8"] = m.group(1) if m else None
        out["lines"] = ["xml"] if out["m3u8"] else []
        return out
    d = json.loads(body)
    lst = d.get("list") or []
    if lst:
        f = lst[0]
        out["lines"] = [x for x in (f.get("vod_play_from") or "").split("$") if x]
        m = re.search(r"(https?://[^\s$#]+?\.m3u8)", f.get("vod_play_url") or "")
        out["m3u8"] = m.group(1) if m else None
    return out


def probe(item):
    key, name, api, typ = item
    rec = {"key": key, "name": name, "api": api, "type": typ, "ok": False,
           "channel": None, "http": None, "items": 0, "classes": [],
           "lines": [], "m3u8": None, "ms": None, "err": None,
           "direct": None, "proxy": None}
    sep = "&" if "?" in api else "?"
    list_url = f"{api}{sep}ac=list&pg=1"
    for ch, px in (("direct", False), ("proxy", True)):
        t0 = time.time()
        try:
            r = get(list_url, px)
            rec[ch] = f"HTTP {r.status_code}"
            if r.status_code != 200:
                continue
            info = parse_list(r.text.strip(), typ)
            if info["items"] <= 0:
                rec[ch] = "空列表"
                continue
            rec["channel"] = ch
            rec["http"] = r.status_code
            rec["items"] = info["items"]
            rec["classes"] = info["classes"]
            rec["first_id"] = info["first_id"]
            rec["first_title"] = info["first_title"]
            rec["ms"] = int((time.time() - t0) * 1000)
            rec[ch] = f"OK {rec['ms']}ms"
            break
        except Exception as e:  # noqa: BLE001
            rec[ch] = f"{type(e).__name__}"[:40]
    if not rec["channel"]:
        rec["err"] = f"直连={rec['direct']} 代理={rec['proxy']}"
        return rec

    if rec.get("first_id") is not None and key != "fuying4k":
        try:
            du = f"{api}{sep}ac=detail&ids={rec['first_id']}"
            r = get(du, rec["channel"] == "proxy", timeout=20)
            if r.status_code == 200:
                det = parse_detail(r.text.strip(), typ)
                rec["lines"] = det["lines"]
                rec["m3u8"] = det["m3u8"]
        except Exception as e:  # noqa: BLE001
            rec["detail_err"] = f"{type(e).__name__}"[:40]

    rec["ok"] = rec["items"] > 0
    return rec


def load_existing():
    p = os.path.join(os.path.dirname(__file__), "..", "..", "config", "plugins", "index.json")
    try:
        with open(p, encoding="utf-8") as f:
            d = json.load(f)
        return {re.sub(r"^https?://", "", x.get("baseUrl", "")).split("/")[0].lower(): x["id"]
                for x in d["plugins"]}
    except Exception:  # noqa: BLE001
        return {}


def main():
    os.makedirs(OUT_DIR, exist_ok=True)
    existing = load_existing()
    rows = []
    with ThreadPoolExecutor(max_workers=6) as ex:
        futs = [ex.submit(probe, c) for c in CANDIDATES]
        for fu in as_completed(futs):
            rows.append(fu.result())
    order = {c[0]: i for i, c in enumerate(CANDIDATES)}
    rows.sort(key=lambda r: order.get(r["key"], 99))
    for r in rows:
        host = re.sub(r"^https?://", "", r["api"]).split("/")[0].lower()
        r["existsAs"] = existing.get(host, "")

    print(f"{'源':<12}{'结果':<8}{'通道':<8}{'条目':<6}{'分类':<6}{'线路数':<7}{'m3u8':<7}{'重复':<10}样本")
    print("-" * 104)
    for r in rows:
        st = "OK" if r["ok"] else "DEAD"
        print(f"{r['name']:<12}{st:<8}{str(r['channel'] or '-'):<8}{r['items']:<6}"
              f"{len(r['classes']):<6}{len(r['lines']):<7}{('Y' if r['m3u8'] else 'n'):<7}"
              f"{r['existsAs']:<10}{(r.get('first_title') or r.get('err') or '')[:26]}")
    print("-" * 104)
    alive = [r for r in rows if r["ok"]]
    new = [r for r in alive if not r["existsAs"]]
    print(f"可达 {len(alive)}/{len(rows)}；可新增 {len(new)}；可播(m3u8) {sum(1 for r in alive if r['m3u8'])}")
    with open(OUT_JSON, "w", encoding="utf-8") as f:
        json.dump({"at": int(time.time()), "rows": rows}, f, ensure_ascii=False, indent=2)
    print("报告:", os.path.abspath(OUT_JSON))


if __name__ == "__main__":
    main()
