# 训练、合并、转 GGUF 与量化

> 本页命令在本项目中**未完整跑过一次真实训练**（没有 GPU）；配置与版本依据官方模型页与 `XHToken/LlamaFactory` fork 的约束整理，请在 GPU 机器上按你的环境调整。数据流程与本地 llama.cpp 加载已另见 `docs/termux.md`。

## 1. 环境

```bash
# Python >= 3.11，建议 CUDA + bf16 GPU
git clone https://github.com/XHToken/LlamaFactory
cd LlamaFactory
pip install -e ".[torch,metrics]"
pip install -r /path/to/chen-llm/requirements.txt
# requirements.txt 会把 transformers 钉回 4.57.1（官方模型页推荐）
```

另需准备 `llama.cpp`（仅合并后的 GGUF 转换/量化会用到）：

```bash
# 可放在 chen-llm 仓库根目录下的 llama.cpp/（已被 .gitignore 忽略）
git clone --depth 1 https://github.com/ggml-org/llama.cpp llama.cpp
# 只需要量化工具时编译：
cmake -S llama.cpp -B llama.cpp/build -DCMAKE_BUILD_TYPE=Release -DLLAMA_CURL=OFF
cmake --build llama.cpp/build --target llama-quantize -j"$(nproc)"
```

> 注意：`llama.cpp` 对 Spark-X2.6（`spark2_5`）的支持与版本有关；转换前请确认使用的检出能加载该架构。Termux 部署脚本里的检测/回退见 `docs/termux.md`。

## 2. 准备数据

按 `docs/data_pipeline.md` 生成：

```
data/train.jsonl          # 训练集（build_dataset.py 产出）
data/test.jsonl           # 测试集，最后 N 章，仅用于验证
data/code_samples.jsonl   # 简单代码样本，sharegpt 格式
```

`data/code_samples.jsonl` 不在本仓库里（`.gitignore` 排除所有 `*.jsonl`），需要自备；每行同样使用 `{"messages":[{"role":"system",...},{"role":"user",...},{"role":"assistant",...}]}`。

`configs/dataset_info.json` 定义了 `novel_train`、`novel_test`、`code_samples` 三个数据集；`configs/train_lora.yaml` 默认使用 `novel_train,code_samples`。如果暂时没有代码样本，把 `dataset` 临时改成 `novel_train` 即可。

## 3. LoRA 微调

```bash
cd /path/to/chen-llm
bash scripts/train_lora.sh
# 等价于：llamafactory-cli train configs/train_lora.yaml
```

默认：`model_name_or_path: XHToken/Spark-X2.6-4B`、`template: spark`、`trust_remote_code: true`、LoRA rank 16 / alpha 32 / dropout 0.05 / target all、bf16、batch 1 × 梯度累积 8、3 epoch、lr 1e-4 cosine。输出在 `outputs/chen-lora/`（被忽略）。数据量/显存不同请改 `configs/train_lora.yaml`。

## 4. 合并 LoRA

```bash
bash scripts/merge_lora.sh
# 等价于 llamafactory-cli export ...（见脚本）
```

默认输出 `outputs/chen-merged/`；可用环境变量覆盖：`BASE_MODEL`、`ADAPTER`、`MERGED`、`TEMPLATE`。

## 5. 转 GGUF（f16）

```bash
bash scripts/convert_to_gguf.sh
# 默认读取 outputs/chen-merged/，写到 outputs/chen-f16.gguf
# LLAMA_CPP 可指向你的 llama.cpp 检出（默认 ./llama.cpp）
```

## 6. 量化 Q4_K_M

```bash
bash scripts/quantize_gguf.sh
# 默认读取 outputs/chen-f16.gguf，输出 outputs/chen-Q4_K_M.gguf
# 可覆盖：IN、OUT、QUANT、LLAMA_CPP、LLAMA_QUANTIZE
```

完成后可将 `outputs/chen-Q4_K_M.gguf` 复制到手机默认模型目录（`/storage/emulated/0/AI模型/`）供 Termux 的 `start.sh` 发现；不要把它提交到 Git。

## 7. 合并/量化后的检查

- 用 `llama-server -m outputs/chen-Q4_K_M.gguf --jinja` 起服务，检查 `/health` 与简单对话。
- 用 `data/test.jsonl` 的 user 消息当 prompt，与模型生成对比（测试集不参与训练）。
- 若出现重复 token，先确认加载原始/合并权重时的 `transformers` 版本为 4.57.1，而不是 5.0.0。
- 官方模型页提醒：思考会占用生成额度，抽取/验证类任务可以先关闭思考（`chat_template_kwargs: {"enable_thinking": false}`）。
