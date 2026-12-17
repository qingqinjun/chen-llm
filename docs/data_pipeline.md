# 数据处理流程（Data pipeline）

目标是把原始章节整理成 LLaMA-Factory 可用的 `sharegpt` JSONL：

```
输入 user      = 本章章纲 + 上一章摘要
输出 assistant = 本章正文原文（逐字保留，不改写）
```

所有生成的数据（备份、JSONL、元数据）都**不进入 Git**；`.gitignore` 已排除 `*.jsonl`、`01_备份/`、`metadata/` 等。

## 0. 输入与隐私

- 章节输入是任意的 JSON 章节文件目录；每个文件至少包含 `title` 和 `content`。
- 可选字段：`id`、`revision`、`order`、`volumeId`、`contentHash`、`deleted`。
- 本仓库不包含任何小说正文、章纲或摘要；请把自己的数据放在仓库目录之外，或放在被忽略的位置。

## 1. 导出章节备份（只读）

```bash
python3 scripts/data/export_chapters.py \
  --source /path/to/chapter-json-tree \
  --out ./backup
```

生成：

- `./backup/第001章_<标题>.md`（`# 标题` + 正文）
- `./backup/第001章_<标题>.json`（源 JSON 的原样副本）
- `./backup/manifest.json`（章号、标题、字数、checksum、md/json 文件名）

脚本只读取 `--source`，不会写回；同一 `id` 有多份时保留 `revision` 最高的一份并报告重复。

## 2. 准备章纲与摘要

在 `./metadata.json` 中为每章提供：

```json
{
  "workTitle": "你的作品名",
  "chapters": [
    {
      "chapterNo": 1,
      "outline": ["章纲要点 1", "章纲要点 2"],
      "summary": "本章摘要，用作下一章的前情摘要。",
      "outlineSource": "author_provided"
    }
  ]
}
```

- `outline` 可以是字符串数组或单个字符串。
- `outlineSource` 请如实填写：
  - `author_provided`：作者提供的章纲/摘要；
  - `generated_from_chapter_text`：原库没有章纲，根据本章原文生成的章纲/摘要；
  - `unspecified`：未注明（`merge_metadata.py` 的默认值）。
- **章纲/摘要只依据对应章正文**，不要编造原文没有的情节。若要逐章生成，可先用 `inspect_chapters.py` 每章打印正文，再分片段写入 metadata 文件并用 `merge_metadata.py` 合并。
- 章号以 `chapterNo`（与章节标题里的数字）对应；每章的前情摘要取 `chapterNo - 1` 的 `summary`。

示例见 `examples/metadata.example.json`。

### 辅助脚本

```bash
# 一次只看几章正文（避免把整本一次读入上下文）
python3 scripts/data/inspect_chapters.py --backup ./backup 1 2 3

# 把多个章纲片段文件合并进 metadata.json
python3 scripts/data/merge_metadata.py --out metadata.json fragment1.json fragment2.json
```

## 3. 生成对话 JSONL

先试跑 3 章：

```bash
python3 scripts/data/build_dataset.py \
  --backup ./backup \
  --metadata ./metadata.json \
  --out-dir ./data \
  --pilot --pilot-count 3
# -> ./data/pilot.jsonl（检查样本无误后再跑全量）
```

全量（最后 3 章只做测试集，不进入 train）：

```bash
python3 scripts/data/build_dataset.py \
  --backup ./backup \
  --metadata ./metadata.json \
  --out-dir ./data \
  --test-last 3
# -> ./data/train.jsonl   （前面所有章）
# -> ./data/test.jsonl    （最后 3 章）
```

选项：

- `--test-last N`：最后 N 章只写入 `test.jsonl`（默认 3；`0` 表示不设测试集）。
- `--max-chars N`：整章不超过 N 字不切；超过则按**段落边界**切成接近 N 字的块（默认 2400）。单段超过 N 字时整段保留，不截断。每个 assistant 块都是原文的精确切片，不改写、不去空格。
- `--work-title`：覆盖 metadata 中的 `workTitle`。
- `--test-last` 使用章号排序后的最后 N 章；测试集与训练集不会重叠。

每条记录的 `metadata` 记录 `chapterNo/title/chapterId/chunk/chunks/paraRange/charCount/outlineSource`。其中 `chunk/chunks` 可用于多块章节的上下文拼装；`outlineSource` 标明章纲来源。
