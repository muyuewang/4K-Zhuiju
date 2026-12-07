# -*- coding: utf-8 -*-
"""4K路线（fuying4k）域名体检 / 自动改配置。

## 为什么需要它

这个站的域名**换得比其他源勤**，而且换的时候不是「连不上」，
是「老域名照常解析、照常返回 302/404」——2026-12-07 的故障就是这样：
`kuyingju.cc` 仍可访问（根路径 302），但它自己的发布页 `kuyingju.cn/app.js`
已经把这条线标记成 `tag: "未开通"`，于是 `/api/fuyingapi.php` 全部 404。
宿主层的 `baseUrlFallbacks` 只在**网络层失败**时切换域名（4xx 不切，
避免把报错的接口乘以域名数重打），所以这类「站点主动停用」只能靠改配置。

站点自己有一个永久发布页 `kuyingju.cn`，`app.js` 里的 `CONFIG.routes`
就是当前线路清单。本脚本读它，逐个探活，再决定要不要改 `index.json`。

## 用法

    python code/tools/check_fuying4k.py            # 只体检，打印表格
    python code/tools/check_fuying4k.py --apply    # 探活后写回 index.json
    python code/tools/check_fuying4k.py --proxy http://127.0.0.1:2300

`--apply` 做的事：把最快且能解析出真地址的域名写成 `baseUrl`，
其余可用域名按延迟排成 `baseUrlFallbacks`，`Referer` 跟主域名对齐，
`version` +1（宿主据此判断配置有更新）。
"""
import argparse
import json
import os
import re
import sys
import time

import requests
import urllib3

urllib3.disable_warnings()

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
INDEX_JSON = os.path.join(ROOT, "config", "plugins", "index.json")

PUBLISH_PAGE = "https://kuyingju.cn"
PUBLISH_APP_JS = PUBLISH_PAGE + "/app.js"

PLUGIN_ID = "fuying4k"
API_PATH = "/api/fuyingapi.php"

UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)

# 发布页拿不到时的兜底候选。留最近一次确认可用的几个，
# 免得发布页本身被墙时脚本完全没法干活。
FALLBACK_CANDIDATES = [
    "https://kyj1.cc",
    "https://kuyingju.top",
    "https://feikuju.com",
    "https://kuyingju.cc",
]


def session(proxy=None):
    s = requests.Session()
    s.headers.update({
        "User-Agent": UA,
        "Accept": "application/json, text/plain, */*",
    })
    if proxy:
        s.proxies = {"http": proxy, "https": proxy}
    return s


def discover_routes(sess, timeout=20):
    """从发布页 app.js 里抠 CONFIG.routes 的 url。

    文件是纯静态 JS，`routes: [{ name: '酷影聚1', url: 'https://kyj1.cc', ...}]`。
    只取 url 与 disabled 就够了 —— name/tag 只是给人看的。
    """
    try:
        r = sess.get(PUBLISH_APP_JS, timeout=timeout, verify=False)
        r.raise_for_status()
        text = r.text
    except Exception as e:
        print("! 发布页读取失败：%s（改用内置候选）" % e)
        return [], []
    if "CONFIG" not in text:
        print("! 发布页 app.js 结构不认识，改用内置候选")
        return [], []

    # 先切出 routes: [ ... ] 这一段，避免把 qqUrl 之类的地址也算进来。
    m = re.search(r"routes\s*:\s*\[(.*?)\]\s*\n?\s*\};", text, re.S)
    block = m.group(1) if m else text

    enabled, disabled = [], []
    for obj in re.findall(r"\{[^{}]*\}", block):
        um = re.search(r"url\s*:\s*['\"]([^'\"]+)['\"]", obj)
        if not um:
            continue
        url = um.group(1).rstrip("/")
        if "disabled: true" in obj.replace(" ", ""):
            disabled.append(url)
        else:
            enabled.append(url)
    return enabled, disabled


def probe(sess, base, timeout=25, rounds=3):
    """探一个域名：列表接口 + 解析接口。

    返回 dict：ok_list / ok_resolve / latency_ms / note。
    「能列但解析不出」也算不可用 —— 用户真正的动作是点播放。

    列表接口测 `rounds` 轮取**最小**延迟：单次 500ms 可能只是 DNS 冷启动，
    拿一次抖动去决定主域名，下次换域名又得重新赌。
    """
    out = {"base": base, "ok_list": False, "ok_resolve": False,
           "latency_ms": None, "note": ""}
    list_url = "%s%s?fy=4k&ac=detail&pg=1" % (base, API_PATH)

    best_ms, last_err, resp = None, "", None
    for _ in range(max(1, rounds)):
        t0 = time.time()
        try:
            got = sess.get(list_url, timeout=timeout, verify=False)
        except Exception as e:
            last_err = "连不上：%s" % type(e).__name__
            continue
        ms = int((time.time() - t0) * 1000)
        if best_ms is None or ms < best_ms:
            best_ms = ms
        if got.status_code != 200:
            last_err = "列表 HTTP %d" % got.status_code
            # 4xx/5xx 不重试：这不是抖动，是站方把这条线停了。
            break
        last_err = ""
        resp = got  # 后面用这份 body 判内容，别让后来的超时把它冲掉
    out["latency_ms"] = best_ms
    if resp is None:
        out["note"] = last_err or "连不上"
        return out

    try:
        data = resp.json()
    except Exception:
        out["note"] = "列表返回非 JSON（可能被限流）"
        return out

    lst = data.get("list") or data.get("data") or []
    if not isinstance(lst, list) or not lst:
        out["note"] = "列表为空（count=%s）" % data.get("total")
        return out
    out["ok_list"] = True
    out["items"] = len(lst)

    # 拿首条的第一集播放页去解析。解析接口带签名、会过期，所以每次现算。
    page = ""
    for seg in str(lst[0].get("vod_play_url") or "").split("#"):
        idx = seg.find("$")
        if idx >= 0 and seg[idx + 1:].startswith("http"):
            page = seg[idx + 1:].strip()
            break
    if not page:
        out["note"] = "首条没有平台播放页（字段变了？）"
        return out

    try:
        rr = sess.get("%s%s" % (base, API_PATH),
                      params={"fy": "4k", "url": page},
                      timeout=max(timeout, 45), verify=False)
        j = rr.json() if rr.status_code == 200 else {}
    except Exception as e:
        out["note"] = "解析请求失败：%s" % type(e).__name__
        return out

    if str(j.get("code")) == "200" and str(j.get("url", "")).startswith("http"):
        out["ok_resolve"] = True
        out["quality"] = j.get("quality") or j.get("type") or ""
    else:
        out["note"] = "解析失败：%s" % (j.get("msg") or "code=%s" % j.get("code"))
    return out


def score(p):
    if p["ok_list"] and p["ok_resolve"]:
        return (0, p["latency_ms"] or 99999)
    if p["ok_list"]:
        return (1, p["latency_ms"] or 99999)
    return (2, 99999)


def load_index():
    with open(INDEX_JSON, encoding="utf-8") as f:
        return json.load(f)


def find_plugin(index):
    for p in index["plugins"]:
        if p.get("id") == PLUGIN_ID:
            return p
    raise SystemExit("index.json 里没有 %s" % PLUGIN_ID)


def save_index(index):
    # 保持原文件的缩进与结尾换行，避免整份 diff。
    with open(INDEX_JSON, "w", encoding="utf-8", newline="\n") as f:
        json.dump(index, f, ensure_ascii=False, indent=2)
        f.write("\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--apply", action="store_true",
                    help="把探活结果写回 config/plugins/index.json")
    ap.add_argument("--proxy", default=os.environ.get("FUYING_PROXY", ""),
                    help="可选代理，如 http://127.0.0.1:2300")
    ap.add_argument("--timeout", type=int, default=25)
    ap.add_argument("--rounds", type=int, default=3,
                    help="每个域名列表接口测几轮取最小延迟（默认 3，"
                         "一次抖动不该决定主域名）")
    args = ap.parse_args()

    sess = session(args.proxy or None)

    print("发布页：%s" % PUBLISH_APP_JS)
    enabled, disabled = discover_routes(sess, args.timeout)
    if disabled:
        print("发布页标记未开通：%s" % ", ".join(disabled))
    cands = []
    for u in enabled + FALLBACK_CANDIDATES:
        if u and u not in cands:
            cands.append(u)
    if not cands:
        raise SystemExit("没有任何候选域名，无法继续")

    print("候选 %d 个：%s" % (len(cands), ", ".join(cands)))
    results = []
    for u in cands:
        p = probe(sess, u, args.timeout, args.rounds)
        results.append(p)
        flag = "OK " if (p["ok_list"] and p["ok_resolve"]) else (
            "HALF" if p["ok_list"] else "FAIL")
        print("  %-5s %-28s %5sms  %s  %s" % (
            flag, p["base"], p["latency_ms"] if p["latency_ms"] is not None else "-",
            p.get("quality", ""), p["note"]))
    results.sort(key=score)

    good = [p for p in results if p["ok_list"] and p["ok_resolve"]]
    if not good:
        print("\n没有任何域名能同时列表+解析。可能是全站挂了，稍后重试；"
              "也可能是发布页线路全换，需要人工看一眼 %s" % PUBLISH_PAGE)
        return 1

    index = load_index()
    plugin = find_plugin(index)
    new_base = good[0]["base"]
    others = [p["base"] for p in good[1:]]
    old_base = plugin.get("baseUrl", "")
    old_fb = plugin.get("baseUrlFallbacks", []) or []

    print("\n建议主域名：%s（%sms，画质 %s）" % (
        new_base, good[0]["latency_ms"], good[0].get("quality", "")))
    if others:
        print("备用域名：%s" % ", ".join(others))
    print("当前配置：%s  备用：%s" % (old_base, old_fb or "无"))

    changed = (new_base != old_base or others != old_fb)
    if not changed:
        print("\n配置已是最优，无需改动。")
        return 0

    if not args.apply:
        print("\n不改文件。确认无误后加 --apply 写回。")
        return 0

    plugin["baseUrl"] = new_base
    plugin["baseUrlFallbacks"] = others
    headers = plugin.get("defaultHeaders") or {}
    # Referer 跟着主域名走：上游按来源放行，写旧域名等于自曝「我来自别处」。
    headers["Referer"] = new_base + "/"
    plugin["defaultHeaders"] = headers
    plugin["version"] = int(plugin.get("version") or 0) + 1
    save_index(index)
    print("\n已写回 %s" % INDEX_JSON)
    print("  baseUrl        %s -> %s" % (old_base, new_base))
    print("  fallbacks      %s -> %s" % (old_fb or "无", others or "无"))
    print("  version        -> %s" % plugin["version"])
    print("  下一步：跑 4K路线两个测试文件，然后提交并推送（客户端下次启动生效）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
