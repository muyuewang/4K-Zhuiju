#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""量首页 list 接口响应中位数，用于更新 README 的源表格。

只测 maccms-json / maccms-xml 这类标准采集源 —— 网页解析源（看剧、橘汁、
4K路线……）的 list 走的是完全不同的接口，混在一张表里比没意义。

用法：
    python probe_list_latency.py            # 全量启用的采集源，5 次取中位
    python probe_list_latency.py feifan suoni
"""
import json
import os
import statistics
import sys
import time
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed

HERE = os.path.dirname(os.path.abspath(__file__))
CFG = os.path.join(HERE, "..", "..", "config", "plugins", "index.json")
TIMEOUT = 8
SAMPLES = 5
UA = "okhttp/3.12.0"
COLLECT = {"maccms-json.js", "maccms-xml.js"}


def build_url(plugin):
    base = plugin.get("baseUrl", "").rstrip("/")
    spec = plugin.get("list") or {}
    path = spec.get("path", "/")
    cat = ""
    for c in plugin.get("categories", []):
        if c.get("id"):
            cat = c["id"]
            break
    q = {}
    for k, v in (spec.get("query") or {}).items():
        v = str(v).replace("{category}", cat).replace("{page}", "1")
        q[k] = v
    qs = urllib.parse.urlencode(q)
    return base + path + ("?" + qs if qs else "")


def probe(plugin):
    url = build_url(plugin)
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    times, err = [], ""
    for _ in range(SAMPLES):
        req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "*/*"})
        t0 = time.time()
        try:
            with opener.open(req, timeout=TIMEOUT) as r:
                r.read(2048)
            times.append(time.time() - t0)
        except Exception as e:  # noqa: BLE001
            err = type(e).__name__
    med = statistics.median(times) if times else None
    return plugin, med, err, len(times)


def main():
    want = set(sys.argv[1:])
    data = json.load(open(CFG, encoding="utf-8"))
    plugins = [p for p in data["plugins"] if p.get("enabled", True)]
    plugins = [p for p in plugins
               if (p.get("script") or "").rsplit("/", 1)[-1] in COLLECT]
    if want:
        plugins = [p for p in plugins if p["id"] in want]
    print("探测 %d 个采集源（%d 次取中位，超时 %ds）\n" % (len(plugins), SAMPLES, TIMEOUT))
    rows = []
    with ThreadPoolExecutor(max_workers=12) as ex:
        futs = [ex.submit(probe, p) for p in plugins]
        for f in as_completed(futs):
            rows.append(f.result())
    rows.sort(key=lambda r: (r[1] is None, r[1] or 99))
    for p, med, err, ok in rows:
        ms = "%5dms" % (med * 1000) if med else "  --  "
        print("%s  %-9s %-12s %s  (%d/%d 成功)"
              % (ms, p["id"], p.get("name", ""), err, ok, SAMPLES))
    print()


if __name__ == "__main__":
    main()
