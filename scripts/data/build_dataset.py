#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
build_dataset.py — turn an exported chapter backup + chapter metadata into
LLaMA-Factory sharegpt JSONL conversations.

Per sample:
  system    = generic writing-assistant instruction
  user      = chapter outline + previous-chapter summary + task
  assistant = original chapter text (never rewritten)

Long chapters are split only at paragraph boundaries. The assistant text of
each chunk is a verbatim slice of the original chapter.

Inputs
------
--backup     directory produced by export_chapters.py (contains manifest.json)
--metadata   JSON file with per-chapter outline/summary, e.g.
             {
               "workTitle": "Untitled",
               "chapters": [
                 {"chapterNo": 1, "outline": ["..."], "summary": "...",
                  "outlineSource": "author_provided"}
               ]
             }
             outline may be a list of strings or one string. `outlineSource`
             is copied into each row; use "author_provided" or
             "generated_from_chapter_text" to state where an outline came from.

Outputs
-------
By default writes <out-dir>/train.jsonl and <out-dir>/test.jsonl.
The last N chapters (default 3) go to test.jsonl only. With --pilot, only
the first K chapters are written to <out-dir>/pilot.jsonl for inspection.

No dataset files are kept in the repository; *.jsonl is gitignored.
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import re
import sys

SYSTEM_PROMPT = (
    "你是一个严谨的中文写作助手。请严格依据给定的章纲与前情摘要续写正文，"
    "保持人物、设定、时间线与文风一致；不要提前揭示后文，也不要解释你的写作过程。"
)

USER_TEMPLATE = (
    "【作品】{work}\n"
    "【章纲】\n{outline}\n\n"
    "【前情摘要】\n{prev}\n\n"
    "【任务】请依据以上章纲与前情摘要，写出本章正文。"
)

NO_PREV = "（无前情摘要）"


def find_manifest(backup: str) -> str:
    direct = os.path.join(backup, "manifest.json")
    if os.path.isfile(direct):
        return direct
    found = sorted(glob.glob(os.path.join(backup, "*", "manifest.json")))
    if not found:
        sys.exit("[ERROR] manifest.json not found under %s; run export_chapters.py first" % backup)
    return found[-1]


def read_body(md_path: str, title: str) -> str:
    """Inverse of export_chapters.py's markdown writer (exact chapter body)."""
    with open(md_path, "r", encoding="utf-8", newline="") as f:
        text = f.read()
    prefix = "# %s\n\n" % title
    if text.startswith(prefix):
        text = text[len(prefix):]
    elif text.startswith("# "):
        idx = text.find("\n\n")
        text = text[idx + 2:] if idx != -1 else text
    if text.endswith("\n"):
        text = text[:-1]
    return text


def paragraph_spans(text: str):
    """Half-open (start, end) spans of paragraphs separated by blank lines."""
    spans = []
    pos = 0
    for m in re.finditer(r"\n\s*\n", text):
        s, e = m.span()
        if text[pos:s].strip():
            spans.append((pos, s))
        pos = e
    if text[pos:].strip():
        spans.append((pos, len(text)))
    return spans


def chunk_by_paragraphs(text: str, max_chars: int):
    """Return [(chunk_text, first_para_idx, last_para_idx_exclusive), ...].

    Every chunk is an exact slice of the original text; splitting only happens
    between paragraphs. If a single paragraph is longer than max_chars it stays
    intact in its own chunk (the text is never cut mid-paragraph).
    """
    if len(text) <= max_chars:
        return [(text, 0, len(paragraph_spans(text)))]
    spans = paragraph_spans(text)
    if not spans:
        return [(text, 0, 0)]
    total = len(text)
    n = (total + max_chars - 1) // max_chars
    target = min(max_chars, (total + n - 1) // n)

    chunks = []
    start = 0
    for i in range(len(spans)):
        if i > start and (spans[i][1] - spans[start][0]) > target:
            chunks.append((start, i - 1))
            start = i
    chunks.append((start, len(spans) - 1))

    # Avoid a tiny trailing chunk by moving the boundary one paragraph earlier
    # when the previous chunk can spare it.
    while len(chunks) >= 2:
        a0, a1 = chunks[-2]
        b0, b1 = chunks[-1]
        last_len = spans[b1][1] - spans[b0][0]
        if last_len >= target * 0.35:
            break
        if a1 - a0 < 1:
            break
        # move paragraph a1 from the previous chunk to the last chunk
        prev_len = spans[a1 - 1][1] - spans[a0][0]
        if prev_len < target * 0.2:
            break
        chunks[-2] = (a0, a1 - 1)
        chunks[-1] = (a1, b1)

    return [(text[spans[a][0]:spans[b][1]], a, b + 1) for a, b in chunks]


def outline_text(v) -> str:
    if isinstance(v, list):
        return "\n".join("- " + str(x).strip() for x in v)
    if isinstance(v, str):
        return v.strip()
    return ""


def write_jsonl(path: str, rows):
    with open(path, "w", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")


def main() -> int:
    ap = argparse.ArgumentParser(description="Build JSONL conversations from chapter backup + metadata")
    ap.add_argument("--backup", required=True, help="exported backup directory (or its parent)")
    ap.add_argument("--metadata", required=True, help="chapter outline/summary JSON")
    ap.add_argument("--out-dir", default="data", help="output directory (default: data)")
    ap.add_argument("--test-last", type=int, default=3,
                    help="number of final chapters reserved for testing (default: 3; 0 = none)")
    ap.add_argument("--pilot", action="store_true", help="only build a small pilot file")
    ap.add_argument("--pilot-count", type=int, default=3, help="chapters in pilot mode (default: 3)")
    ap.add_argument("--max-chars", type=int, default=2400,
                    help="chapters longer than this are split at paragraph boundaries")
    ap.add_argument("--work-title", default=None, help="override metadata.workTitle")
    args = ap.parse_args()

    manifest_path = find_manifest(args.backup)
    backup_dir = os.path.dirname(manifest_path)
    manifest = json.load(open(manifest_path, encoding="utf-8"))
    meta = json.load(open(args.metadata, encoding="utf-8"))
    meta_chapters = meta.get("chapters")
    if not isinstance(meta_chapters, list):
        sys.exit("[ERROR] metadata must contain a 'chapters' list")
    outline_by_no = {}
    for m in meta_chapters:
        n = m.get("chapterNo")
        if isinstance(n, int):
            outline_by_no[n] = m

    work_title = args.work_title or meta.get("workTitle") or "未命名作品"

    # map chapter number -> manifest row
    by_no = {}
    for c in manifest.get("chapters", []):
        n = c.get("chapterNo")
        if not isinstance(n, int):
            m = re.match(r"^第\s*(\d+)\s*章", c.get("title", ""))
            n = int(m.group(1)) if m else None
        if n is None:
            print("[warn] chapter without number ignored: %r" % c.get("title"), file=sys.stderr)
            continue
        if n in by_no:
            print("[warn] duplicate chapterNo %d in manifest; keeping later entry" % n, file=sys.stderr)
        by_no[n] = c
    all_nos = sorted(by_no)
    if not all_nos:
        sys.exit("[ERROR] manifest contains no chapters")

    if args.pilot:
        targets = all_nos[:max(1, args.pilot_count)]
        test_set = set()
        mode = "pilot"
    else:
        test_set = set(all_nos[-args.test_last:]) if args.test_last > 0 else set()
        targets = list(all_nos)
        mode = "all"

    rows, skipped = [], []
    for n in targets:
        c = by_no[n]
        m = outline_by_no.get(n)
        if not m:
            skipped.append(n)
            continue
        outline = outline_text(m.get("outline"))
        if not outline:
            skipped.append(n)
            continue
        md_path = os.path.join(backup_dir, c["md"])
        text = read_body(md_path, c.get("title", ""))
        declared = c.get("charCount")
        if isinstance(declared, int) and len(text) != declared:
            sys.exit("[ERROR] chapter %d: body length %d != manifest charCount %d (check export)"
                     % (n, len(text), declared))
        prev = ""
        pm = outline_by_no.get(n - 1)
        if pm and isinstance(pm.get("summary"), str):
            prev = pm["summary"].strip()
        chunks = chunk_by_paragraphs(text, args.max_chars)
        for k, (chunk, a, b) in enumerate(chunks):
            tag = ("（第%d块，共%d块，接前文）" % (k + 1, len(chunks))) if len(chunks) > 1 else ""
            user = USER_TEMPLATE.format(work=work_title, outline=outline,
                                        prev=prev if prev else NO_PREV) + tag
            rows.append({
                "messages": [
                    {"role": "system", "content": SYSTEM_PROMPT},
                    {"role": "user", "content": user},
                    {"role": "assistant", "content": chunk},
                ],
                "metadata": {
                    "chapterNo": n,
                    "title": c.get("title", ""),
                    "chapterId": c.get("chapterId"),
                    "chunk": k + 1,
                    "chunks": len(chunks),
                    "paraRange": [a, b],
                    "charCount": len(chunk),
                    "outlineSource": m.get("outlineSource", "unspecified"),
                },
            })

    if not rows:
        sys.exit("[ERROR] no rows produced; missing outlines for: %s" % skipped)

    os.makedirs(args.out_dir, exist_ok=True)
    if mode == "pilot":
        out_path = os.path.join(args.out_dir, "pilot.jsonl")
        write_jsonl(out_path, rows)
        print("[OK] pilot: %d rows -> %s (chapters %s; skipped %s)"
              % (len(rows), out_path, sorted({r["metadata"]["chapterNo"] for r in rows}), skipped))
    else:
        train_rows = [r for r in rows if r["metadata"]["chapterNo"] not in test_set]
        test_rows = [r for r in rows if r["metadata"]["chapterNo"] in test_set]
        train_path = os.path.join(args.out_dir, "train.jsonl")
        test_path = os.path.join(args.out_dir, "test.jsonl")
        write_jsonl(train_path, train_rows)
        write_jsonl(test_path, test_rows)
        print("[OK] train: %d rows -> %s (chapters %s)"
              % (len(train_rows), train_path, sorted({r["metadata"]["chapterNo"] for r in train_rows})))
        print("[OK] test:  %d rows -> %s (chapters %s)"
              % (len(test_rows), test_path, sorted({r["metadata"]["chapterNo"] for r in test_rows})))
        if skipped:
            print("[warn] chapters missing outline/summary were skipped: %s" % skipped, file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
