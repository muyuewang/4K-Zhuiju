# -*- coding: utf-8 -*-
"""把 dist/probe/new_sources.json 里的条目合并进 config/plugins/index.json。

幂等：同 id 已存在则原地替换（保持位置），不存在则插到 jinying 之后。
用法：python code/tools/merge_pages_sources.py [--dry]
"""
import json
import os
import shutil
import sys

ROOT = os.path.join(os.path.dirname(__file__), "..", "..")
IDX = os.path.join(ROOT, "config", "plugins", "index.json")
SRC = os.path.join(ROOT, "dist", "probe", "new_sources.json")
ANCHOR = "jinying"


def main():
    dry = "--dry" in sys.argv
    with open(SRC, encoding="utf-8") as f:
        rows = json.load(f)["rows"]
    entries = [r["entry"] for r in rows if r.get("entry")]
    with open(IDX, encoding="utf-8") as f:
        idx = json.load(f)

    new_ids = [e["id"] for e in entries]
    plugins = [p for p in idx["plugins"] if p["id"] not in new_ids]
    anchor = next((i for i, p in enumerate(plugins) if p["id"] == ANCHOR), len(plugins) - 1)
    added = [e["id"] for e in entries if e["id"] not in {p["id"] for p in idx["plugins"]}]
    replaced = [e["id"] for e in entries if e["id"] in {p["id"] for p in idx["plugins"]}]
    idx["plugins"] = plugins[: anchor + 1] + entries + plugins[anchor + 1:]

    print("新增:", added)
    print("替换:", replaced)
    print("总计:", len(idx["plugins"]))
    if dry:
        print("(dry-run，未写入)")
        return
    shutil.copy2(IDX, IDX + ".bak")
    with open(IDX, "w", encoding="utf-8", newline="\n") as f:
        json.dump(idx, f, ensure_ascii=False, indent=2)
        f.write("\n")
    print("已写入", IDX)


if __name__ == "__main__":
    main()
