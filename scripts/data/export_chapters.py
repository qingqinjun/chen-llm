#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
export_chapters.py — read-only export of chapter JSON files to a Markdown backup.

Input
-----
A directory tree containing chapter JSON files. Each JSON object should provide:
  title    (str, required)  e.g. "第1章 标题"
  content  (str, required)  chapter body (plain text)
  id       (str, optional)  stable chapter id; used for de-duplication
  revision (int, optional)  higher revision wins when the same id appears twice
  order    (int, optional)  fallback ordering hint
  deleted  (bool, optional) deleted entries are skipped
  volumeId, contentHash (optional, carried into manifest.json)

Files that are not chapter objects (for example index.json) are ignored.
The source directory is opened read-only and is never modified.

Output
------
<out>/
  第001章_<title>.md
  第001章_<title>.json      (verbatim copy of the source JSON)
  manifest.json             (chapter list + checksums + counts)

Usage
-----
  python3 export_chapters.py --source /path/to/chapter/json/tree --out ./backup
  python3 export_chapters.py --source ... --out ... --dry-run
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
import re
import shutil
import sys

TITLE_RE = re.compile(r"^第\s*(\d+)\s*章")
SAFE_RE = re.compile(r'[\\/:*?"<>|\r\n\t]+')


def parse_chapter_no(title: str):
    m = TITLE_RE.match(title.strip())
    return int(m.group(1)) if m else None


def short_title(title: str) -> str:
    """Remove the leading '第N章' so the output filename does not repeat it."""
    t = title.strip()
    m = TITLE_RE.match(t)
    if m:
        t = t[m.end():].strip()
    t = SAFE_RE.sub("_", t).strip(" ._")
    return t or "untitled"


def load_chapter(path: str):
    try:
        with open(path, "r", encoding="utf-8") as f:
            d = json.load(f)
    except Exception as e:
        print("  [skip] cannot parse %s: %s" % (path, e), file=sys.stderr)
        return None
    if not isinstance(d, dict):
        return None
    if d.get("deleted") is True:
        return None
    title = d.get("title")
    content = d.get("content")
    if not isinstance(title, str) or not title.strip():
        return None
    if not isinstance(content, str):
        return None
    return d


def main() -> int:
    ap = argparse.ArgumentParser(description="Read-only export of chapter JSON files")
    ap.add_argument("--source", required=True, help="directory to scan for chapter JSON files")
    ap.add_argument("--out", required=True, help="output directory (created if missing)")
    ap.add_argument("--dry-run", action="store_true", help="only scan and print stats")
    args = ap.parse_args()

    source = os.path.abspath(args.source)
    out = os.path.abspath(args.out)
    if not os.path.isdir(source):
        print("[ERROR] source directory not found: %s" % source, file=sys.stderr)
        return 1
    if not args.dry_run and os.path.abspath(source) == out:
        print("[ERROR] --out must differ from --source (this script is read-only for the source)",
              file=sys.stderr)
        return 1

    # ---- collect JSON chapter objects -------------------------------------
    by_id = {}            # id -> (path, chapter dict)
    no_id = []            # list of (path, chapter dict)
    duplicate_ids = []
    duplicate_numbers = []
    skipped_files = 0

    for root, dirs, files in os.walk(source):
        if not args.dry_run and os.path.commonpath([root, out]) == out:
            dirs[:] = []
            continue
        dirs[:] = [d for d in dirs if not d.startswith(".")]
        for fn in sorted(files):
            if not fn.endswith(".json"):
                continue
            path = os.path.join(root, fn)
            if os.path.abspath(path).startswith(out + os.sep):
                continue
            d = load_chapter(path)
            if d is None:
                skipped_files += 1
                continue
            cid = d.get("id")
            if isinstance(cid, str) and cid:
                if cid in by_id:
                    old_path, old = by_id[cid]
                    duplicate_ids.append({"id": cid, "kept": path, "dropped": old_path})
                    old_rev = old.get("revision") if isinstance(old.get("revision"), int) else 0
                    new_rev = d.get("revision") if isinstance(d.get("revision"), int) else 0
                    if new_rev >= old_rev:
                        by_id[cid] = (path, d)
                    continue
                by_id[cid] = (path, d)
            else:
                no_id.append((path, d))

    chapters = []
    for cid, (path, d) in by_id.items():
        chapters.append({"path": path, "data": d})
    for path, d in no_id:
        chapters.append({"path": path, "data": d})

    for item in chapters:
        d = item["data"]
        n = parse_chapter_no(d["title"])
        if n is None:
            o = d.get("order")
            n = (o + 1) if isinstance(o, int) else None
        item["chapterNo_raw"] = n

    # If different ids still resolve to the same chapter number, keep the
    # highest revision and report the dropped entries instead of guessing later.
    by_no = {}
    for item in chapters:
        n = item["chapterNo_raw"]
        if n is None:
            by_no[("?", item["path"])] = item
            continue
        if n in by_no:
            prev = by_no[n]
            new_rev = item["data"].get("revision") if isinstance(item["data"].get("revision"), int) else 0
            old_rev = prev["data"].get("revision") if isinstance(prev["data"].get("revision"), int) else 0
            dropped = item if new_rev < old_rev else prev
            kept = prev if dropped is item else item
            duplicate_numbers.append({"chapterNo": n, "kept": kept["path"], "dropped": dropped["path"]})
            by_no[n] = kept
        else:
            by_no[n] = item

    items = list(by_no.values())
    # Assign chapter numbers after sorting; entries without a parsable number go last.
    def sort_key(it):
        n = it.get("chapterNo_raw")
        o = it["data"].get("order")
        return (n is None, n if isinstance(n, int) else 0,
                o if isinstance(o, int) else 0, it["path"])

    items.sort(key=sort_key)
    for i, it in enumerate(items, start=1):
        if not isinstance(it.get("chapterNo_raw"), int):
            it["chapterNo_final"] = i
            print("  [warn] no chapter number in title, assigned %d: %s" % (i, it["path"]),
                  file=sys.stderr)
        else:
            it["chapterNo_final"] = it["chapterNo_raw"]

    total_chars = sum(len(it["data"]["content"]) for it in items)
    print("[scan] chapters=%d total_chars=%d skipped_json=%d" % (len(items), total_chars, skipped_files))
    if duplicate_ids:
        print("[warn] duplicate ids: %d (kept highest revision)" % len(duplicate_ids), file=sys.stderr)
    if duplicate_numbers:
        print("[warn] duplicate chapter numbers: %d (kept highest revision)" % len(duplicate_numbers),
              file=sys.stderr)

    if args.dry_run:
        for it in items[:5]:
            print("  %03d %s (%d chars)" % (it["chapterNo_final"], it["data"]["title"],
                                            len(it["data"]["content"])))
        if len(items) > 5:
            print("  ...")
        return 0

    os.makedirs(out, exist_ok=True)
    manifest_rows = []
    for it in items:
        d = it["data"]
        n = it["chapterNo_final"]
        base = "第%03d章_%s" % (n, short_title(d["title"]))
        md_path = os.path.join(out, base + ".md")
        json_path = os.path.join(out, base + ".json")
        with open(md_path, "w", encoding="utf-8", newline="\n") as f:
            f.write("# %s\n\n" % d["title"])
            f.write(d["content"])
            f.write("\n")
        shutil.copy2(it["path"], json_path)
        content_hash = d.get("contentHash")
        if not isinstance(content_hash, str) or not content_hash:
            content_hash = hashlib.sha256(d["content"].encode("utf-8")).hexdigest()
        manifest_rows.append({
            "chapterNo": n,
            "title": d["title"],
            "chapterId": d.get("id"),
            "revision": d.get("revision"),
            "order": d.get("order"),
            "volumeId": d.get("volumeId"),
            "charCount": len(d["content"]),
            "contentHash": content_hash,
            "md": base + ".md",
            "json": base + ".json",
        })

    manifest = {
        "exportedAt": datetime.datetime.now().isoformat(timespec="seconds"),
        "source": source,
        "chapterCount": len(manifest_rows),
        "totalChars": total_chars,
        "duplicateIdsDropped": duplicate_ids,
        "duplicateChapterNumbersDropped": duplicate_numbers,
        "chapters": manifest_rows,
    }
    with open(os.path.join(out, "manifest.json"), "w", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=2)
    print("[done] wrote %d chapters -> %s" % (len(manifest_rows), out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
