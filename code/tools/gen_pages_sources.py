# -*- coding: utf-8 -*-
"""为 pages-direct-upload 里可达的新源生成 index.json 条目片段。

做四件事：
  1. 抓 ac=list 拿分类，按大类归并成「电影 / 剧集 / 综艺 / 动漫 / 短剧 / 纪录片 / 体育」
  2. 抓 ac=detail&ids=<首条> 拿线路标识 -> lineNameCn
  3. 测 ?ac=list&wd=庆余年 判断搜索是否可用
  4. 输出 dist/probe/new_sources.json（不直接改 index.json）

用法：python code/tools/gen_pages_sources.py
"""
import json
import os
import re
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

import requests
import urllib3

urllib3.disable_warnings()

ROOT = os.path.join(os.path.dirname(__file__), "..", "..")
OUT_JSON = os.path.join(ROOT, "dist", "probe", "new_sources.json")
UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

# (id, 名称, 完整接口地址, 类型, 一句话描述)
SOURCES = [
    ("mdzy", "魔都资源", "https://www.mdzyapi.com/api.php/provide/vod", "json", "直连采集，线路直出 m3u8；片库偏新剧"),
    ("xigua", "西瓜资源", "https://caiji.xgzyapi.com/api.php/provide/vod/at/xml/", "xml", "XML 接口，线路直出 m3u8；港台日韩剧齐全"),
    ("wsyzy", "无水印资源", "https://api.wsyzy.net/api.php/provide/vod", "json", "直连采集，线路直出 m3u8；无水印片源"),
    ("hhzy", "豪华资源", "https://hhzyapi.com/api.php/provide/vod", "json", "直连采集，线路直出 m3u8"),
    ("uku", "U酷资源", "https://api.ukuapi88.com/api.php/provide/vod", "json", "直连采集，线路直出 m3u8"),
    ("zuida", "最大资源", "https://api.zuidapi.com/api.php/provide/vod", "json", "直连采集，线路直出 m3u8；片库量最大之一"),
    ("zy360", "360资源", "https://360zyzz.com/api.php/provide/vod", "json", "直连采集，线路直出 m3u8；含漫剧"),
    ("maotai", "茅台资源", "https://caiji.maotaizy.cc/api.php/provide/vod", "json", "直连采集，线路直出 m3u8"),
    ("niuniu", "牛牛资源", "https://api.niuniuzy.me/api.php/provide/vod", "json", "直连采集，线路直出 m3u8；日番更新快"),
    ("mg", "MG资源", "https://caiji.mgzyapi.com/api.php/provide/vod", "json", "直连采集，线路直出 m3u8"),
]

# 按优先级匹配，先命中先归属
GROUPS = [
    ("短剧", ("短剧", "微短", "漫剧")),
    ("纪录片", ("纪录", "记录")),
    ("体育", ("体育", "赛事", "足球", "篮球")),
    ("动漫", ("动漫", "动画", "番")),
    ("综艺", ("综艺", "秀")),
    ("电影", ("电影", "片")),
    ("剧集", ("剧",)),
]

# 非影视 / 擦边分类，整类丢弃（不往 App 里带）
BLOCK_WORDS = ("伦理", "里番", "写真", "两性", "擦边", "女恋", "男恋",
               "福利", "资讯", "新闻", "明星", "预告", "课堂", "热舞")

# 站方硬拒搜索的源（实测：wsyzy/niuniu 返回「暂不支持搜索」，maotai 返回 code 1002）
NO_SEARCH = {"wsyzy", "maotai", "niuniu"}

LINE_CN = {
    "modum3u8": "魔都线路",
    "wsym3u8": "无水印线路",
    "hhm3u8": "豪华线路", "hhyun": "豪华云",
    "ukyun": "U酷云",
    "zuidam3u8": "最大线路",
    "360zy": "360线路", "360zym3u8": "360线路",
    "mtm3u8": "茅台线路", "mtyun": "茅台云",
    "nnm3u8": "牛牛线路",
    "mgtv": "MG线路",
    "xiguam3u8": "西瓜线路", "xigua": "西瓜",
}


def sess():
    s = requests.Session()
    s.trust_env = False
    s.headers.update({"User-Agent": UA, "Accept": "application/json,text/xml,*/*"})
    return s


def fetch(url, timeout=20):
    return sess().get(url, timeout=timeout, verify=False)


def split_api(api):
    """把完整接口地址拆成 baseUrl + path。"""
    m = re.match(r"(https?://[^/]+)(/.*)$", api)
    return m.group(1), m.group(2)


def parse_classes(body, typ):
    if typ == "xml" or body.lstrip().startswith("<?xml"):
        blk = re.search(r"<class>([\s\S]*?)</class>", body)
        if not blk:
            return []
        return [(t.group(1), t.group(2).strip())
                for t in re.finditer(r'<ty\s+id="(\d+)"\s*>([\s\S]*?)</ty>',
                                     blk.group(1))]
    d = json.loads(body)
    return [(str(c.get("type_id")), str(c.get("type_name") or "").strip())
            for c in (d.get("class") or [])]


def merge_groups(classes):
    named = {}
    for cid, name in classes:
        if any(w in name for w in BLOCK_WORDS):
            continue
        for gname, keys in GROUPS:
            if any(k in name for k in keys):
                named.setdefault(gname, []).append(cid)
                break
    order = [g for g, _ in GROUPS]
    out = [{"id": "", "name": "推荐"}]
    for g in order:
        if named.get(g):
            ids = ",".join(dict.fromkeys(named[g]))
            out.append({"id": ids, "name": g})
    return out


def parse_first(body, typ):
    if typ == "xml" or body.lstrip().startswith("<?xml"):
        m = re.search(r"<video>([\s\S]*?)</video>", body)
        if not m:
            return None, [], None
        blk = m.group(1)
        i = re.search(r"<id>([\s\S]*?)</id>", blk)
        frm = re.search(r"<dt>([\s\S]*?)</dt>", blk)
        lines = [x.strip() for x in re.split(r"[,$]", frm.group(1) if frm else "") if x.strip()]
        return (i.group(1).strip() if i else None), lines, None
    d = json.loads(body)
    lst = d.get("list") or []
    if not lst:
        return None, [], None
    f = lst[0]
    lines = [x.strip() for x in re.split(r"[,$]", f.get("vod_play_from") or "") if x.strip()]
    return str(f.get("vod_id")), lines, d.get("total")


def first_m3u8(api, sep, fid, typ):
    """详情里抠第一条 m3u8 并验证可访问。"""
    try:
        r = fetch(f"{api}{sep}ac=detail&ids={fid}")
        txt = r.text
        if typ == "xml" or txt.lstrip().startswith("<?xml"):
            blob = " ".join(re.findall(r"<dd(?:\s[^>]*)?>([\s\S]*?)</dd>", txt))
        else:
            d = json.loads(txt)
            lst = d.get("list") or []
            blob = lst[0].get("vod_play_url") or "" if lst else ""
        m = re.search(r"(https?://[^\s$#<]+?\.m3u8)", blob)
        if not m:
            return None, False
        url = m.group(1)
        h = sess().get(url, timeout=12, stream=True,
                       headers={"Range": "bytes=0-512", "Accept": "*/*"})
        ok = h.status_code in (200, 206)
        head = h.raw.read(64) if ok else b""
        h.close()
        return url, ok and (b"#EXTM3U" in head or head.startswith(b"#EXT"))
    except Exception:  # noqa: BLE001
        return None, False


def count_ok(api, sep, cid, typ):
    """单个分类 id 是否有内容。"""
    try:
        r = fetch(f"{api}{sep}ac=list&t={cid}&pg=1", timeout=15)
        if r.status_code != 200:
            return 0
        t = r.text
        if typ == "xml" or t.lstrip().startswith("<?xml"):
            return len(re.findall(r"<video>", t))
        return len(json.loads(t).get("list") or [])
    except Exception:  # noqa: BLE001
        return 0


def verify_categories(api, sep, cats, typ):
    """多 id 混拼在部分源会返回空（实测豪华 38,53 为空、53 单独有数据），
    所以逐个 id 验证，只保留有内容的。"""
    ids = []
    for c in cats:
        if not c["id"]:
            continue
        ids.extend(c["id"].split(","))
    ids = list(dict.fromkeys(ids))
    alive = set()
    with ThreadPoolExecutor(max_workers=8) as ex:
        futs = {ex.submit(count_ok, api, sep, i, typ): i for i in ids}
        for f in as_completed(futs):
            if f.result() > 0:
                alive.add(futs[f])
    out = []
    for c in cats:
        if not c["id"]:
            out.append(c)
            continue
        keep = [i for i in c["id"].split(",") if i in alive]
        if keep:
            out.append({"id": ",".join(keep), "name": c["name"]})
    return out


def build(item):
    sid, name, api, typ, desc = item
    base, path = split_api(api)
    sep = "&" if "?" in api else "?"
    rec = {"id": sid, "name": name, "api": api, "ok": False, "err": None}

    # 1. 分类
    try:
        r = fetch(f"{api}{sep}ac=list")
        if r.status_code != 200:
            rec["err"] = f"list HTTP {r.status_code}"
            return rec
        classes = parse_classes(r.text, typ)
        rec["classes_raw"] = classes
        rec["classes"] = verify_categories(api, sep, merge_groups(classes), typ)
    except Exception as e:  # noqa: BLE001
        rec["err"] = f"list {type(e).__name__}"
        return rec

    # 2. 首条 + 线路
    try:
        r2 = fetch(f"{api}{sep}ac=list&pg=1")
        fid, lines, total = parse_first(r2.text, typ)
        rec["first_id"] = fid
        rec["lines"] = lines
        rec["total"] = total
    except Exception as e:  # noqa: BLE001
        rec["err"] = f"first {type(e).__name__}"
        return rec

    # 3. 搜索
    try:
        r3 = fetch(f"{api}{sep}ac=list&wd=%E5%BA%86%E4%BD%99%E5%B9%B4&pg=1")
        if r3.status_code == 200:
            if typ == "xml" or r3.text.lstrip().startswith("<?xml"):
                rec["search"] = len(re.findall(r"<video>", r3.text)) > 0
            else:
                d3 = json.loads(r3.text)
                rec["search"] = len(d3.get("list") or []) > 0
        else:
            rec["search"] = False
    except Exception:  # noqa: BLE001
        rec["search"] = False

    # 4. 播放地址实测
    if rec.get("first_id"):
        url, ok = first_m3u8(api, sep, rec["first_id"], typ)
        rec["m3u8"] = url
        rec["play_ok"] = ok

    script = "config/plugins/maccms-xml.js" if typ == "xml" else "config/plugins/maccms-json.js"
    lcn = {}
    for ln in rec.get("lines") or []:
        cn = LINE_CN.get(ln.lower()) or LINE_CN.get(ln)
        if cn and cn != ln:
            lcn[ln] = cn

    entry = {
        "id": sid,
        "name": name,
        "baseUrl": base,
        "script": script,
        "version": 1,
        "enabled": True,
        "description": desc,
        "dropIndirectLines": True,
        "preferDirectLine": True,
        "group": "采集站（直连）",
        "categories": rec["classes"],
        "list": {"path": path, "query": {"ac": "list", "t": "{category}", "pg": "{page}"}},
        "search": {"path": path, "query": {"ac": "list", "wd": "{keyword}", "pg": "{page}"}},
        "detail": {"path": path, "query": {"ac": "detail", "ids": "{id}"}},
    }
    if lcn:
        entry["lineNameCn"] = lcn
    # 站方明确拒搜（实测返回「暂不支持搜索」/ code 1002），按 README 3.3.7 处理
    if sid in NO_SEARCH:
        entry["searchUnsupported"] = True
    rec["entry"] = entry
    rec["ok"] = bool(rec["classes"]) and len(rec["classes"]) > 1
    return rec


def main():
    os.makedirs(os.path.dirname(OUT_JSON), exist_ok=True)
    rows = []
    with ThreadPoolExecutor(max_workers=5) as ex:
        for f in as_completed([ex.submit(build, s) for s in SOURCES]):
            rows.append(f.result())
    order = {s[0]: i for i, s in enumerate(SOURCES)}
    rows.sort(key=lambda r: order[r["id"]])

    for r in rows:
        print(f"{r['name']:<10} {'OK' if r['ok'] else 'FAIL':<5} "
              f"分类={len(r.get('classes') or [])} 原始={len(r.get('classes_raw') or [])} "
              f"线路={r.get('lines')} 搜索={r.get('search')} 可播={r.get('play_ok')} "
              f"总量={r.get('total')} {r.get('err') or ''}")

    # 概要：每个源选中的大类
    print("\n分类归并结果：")
    for r in rows:
        cats = r.get("classes") or []
        print(f"  {r['name']:<10} " + " | ".join(f"{c['name']}({c['id'] or '-'})" for c in cats))

    with open(OUT_JSON, "w", encoding="utf-8") as f:
        json.dump({"at": int(time.time()), "rows": rows}, f, ensure_ascii=False, indent=2)
    print("\n片段:", os.path.abspath(OUT_JSON))


if __name__ == "__main__":
    main()
