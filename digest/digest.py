#!/usr/bin/env python3
"""digest.py - screen exported QQ group JSONL into a daily digest.

Reads probe/export/<group>.jsonl (produced by probe/qq_export.py), keeps
only messages newer than a watermark file, keyword-screens them for
actionable items (报名/截止/通知/考试/...), and writes:

  digest.json   machine-readable items for the dashboard front-end
  digest.md     human-readable summary

The watermark advances only after a successful run, so re-running never
re-reports old messages and a failed run loses nothing.

This is the deterministic first pass. In the original setup an LLM then
reads the keyword hits semantically and picks the truly actionable items;
digest.json is exactly the input that step (or the dashboard) consumes.

Usage:
    python digest.py --export-dir ../probe/export \
        --config ../config.json --out-dir .
"""
import argparse
import datetime as dt
import glob
import json
import os
import re
import sys

KEYWORDS = re.compile(
    r"报名|截止|通知|考试|期末|作业|提交|讲座|活动|志愿|招募|选课|评教|"
    r"放假|调课|停课|补课|签到|打卡|链接|https?://|收集表|问卷|接驳|"
    r"晚会|市集|献血|培训|会议|集合|名额|先到|抢"
)


def load_watermark(path):
    try:
        return int(open(path, encoding="utf-8").read().strip())
    except (OSError, ValueError):
        return 0


def main():
    ap = argparse.ArgumentParser(description="Screen QQ export JSONL into a daily digest.")
    ap.add_argument("--export-dir", required=True, help="probe export dir with <group>.jsonl")
    ap.add_argument("--config", default=None, help="config.json with group_names for display")
    ap.add_argument("--out-dir", default=".", help="where digest.json/digest.md go")
    ap.add_argument("--watermark", default=None, help="watermark file (default: <out-dir>/digest-watermark.txt)")
    args = ap.parse_args()

    names = {}
    if args.config and os.path.exists(args.config):
        with open(args.config, encoding="utf-8") as f:
            names = {str(k): v for k, v in json.load(f).get("group_names", {}).items()}

    wm_path = args.watermark or os.path.join(args.out_dir, "digest-watermark.txt")
    watermark = load_watermark(wm_path)

    items, per_group, newest = [], {}, watermark
    for path in sorted(glob.glob(os.path.join(args.export_dir, "*.jsonl"))):
        gid = os.path.splitext(os.path.basename(path))[0]
        if gid == "files-manifest" or not gid.isdigit():
            continue
        new = hits = 0
        with open(path, encoding="utf-8") as f:
            for line in f:
                try:
                    m = json.loads(line)
                except json.JSONDecodeError:
                    continue
                unix = m.get("unix", 0)
                if unix <= watermark:
                    continue
                new += 1
                newest = max(newest, unix)
                text = (m.get("text") or "").strip()
                if text and KEYWORDS.search(text):
                    hits += 1
                    items.append({
                        "ts": m.get("ts"),
                        "unix": unix,
                        "group": gid,
                        "group_name": names.get(gid, gid),
                        "sender": m.get("card") or m.get("nick") or str(m.get("sender", "")),
                        "text": text[:500],
                    })
        per_group[gid] = {"name": names.get(gid, gid), "new": new, "hits": hits}

    items.sort(key=lambda x: x["unix"])
    os.makedirs(args.out_dir, exist_ok=True)
    digest = {
        "generated_at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
        "window_from_unix": watermark,
        "window_to_unix": newest,
        "groups": per_group,
        "items": items,
    }
    with open(os.path.join(args.out_dir, "digest.json"), "w", encoding="utf-8") as f:
        json.dump(digest, f, ensure_ascii=False, indent=2)

    lines = [f"# 每日摘要 {dt.date.today().isoformat()}", ""]
    total_new = sum(g["new"] for g in per_group.values())
    lines.append(f"新消息 {total_new} 条，关键词命中 {len(items)} 条。")
    lines.append("")
    for it in items:
        lines.append(f"- [{it['ts']}] {it['group_name']} | {it['sender']}: {it['text'][:200]}")
    with open(os.path.join(args.out_dir, "digest.md"), "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")

    # Advance the watermark only after outputs are written.
    with open(wm_path, "w", encoding="utf-8") as f:
        f.write(str(newest) + "\n")

    print(f"new={total_new} hits={len(items)} watermark {watermark} -> {newest}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
