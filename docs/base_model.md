# 底座模型与依赖（Base model & dependencies）

## 底座模型

| 项目 | 内容 |
| --- | --- |
| 模型名 | **Spark-X2.6-4B**（注意：官方仓库里是 4B，不是 “4.0B”） |
| 开发方 | SparkLLM / XHToken Team |
| 许可证 | Apache License 2.0 |
| 模型页 | https://huggingface.co/XHToken/Spark-X2.6-4B |
| 国内镜像 | https://modelscope.cn/models/XHToken/Spark-X2.6-4B |
| 官方 GGUF | https://huggingface.co/XHToken/Spark-X2.6-4B-GGUF |
| 官方微调框架 | https://github.com/XHToken/LlamaFactory |
| 架构 | `spark2_5`（`Spark2_5ForCausalLM`，自定义 remote code） |
| 原生长度 | `max_position_embeddings = 1048576`（约 1M token） |

本仓库中的 “尘 / Chen” 是对上述底座的 LoRA 微调与本地部署方案；仓库本身**不包含**底座权重、微调后权重或训练数据。底座模型及其名称、商标归其作者所有；本项目与 SparkLLM / XHToken 没有隶属或背书关系。

## 对话模板

- 官方仓库文件：`chat_template.jinja`。
- 特殊 token：BOS `<｜start▁of▁sentence｜>`、EOS `<｜end▁of▁sentence｜>`、PAD `<｜▁pad▁｜>`；角色 `<|System|>`、`<|User|>`、`<|Bot|>`、`<|Tool|>`。
- 官方 LlamaFactory fork 已注册模板名 **`spark`**（`SparkReasoningTemplate`）。本仓库的 `configs/train_lora.yaml` 与合并脚本都使用 `template: spark`。
- 官方模板的思考由 `enable_thinking` 控制，`reasoning_effort` 支持 **`low` / `high`**（默认 `high`）；不支持的自定义取值会由模板抛错。因此 Pi 界面虽然提供 `off / low / high / max` 四档，但 `max` 在 `models.json` 中映射为 `high`（见 `termux/deploy.sh` 与 `docs/termux.md`）。
- 关闭思考：在 API 请求中传 `chat_template_kwargs: {"enable_thinking": false}`。

## 依赖版本

- **transformers==4.57.1**：官方模型页明确推荐；曾出现 5.0.0 重新初始化权重导致重复 token 的问题。不要随意升级。
- 官方 fork 的约束（来自其 `pyproject.toml`）：`transformers>=4.55.0,<=5.8.0,!=4.57.0,!=5.6.0`，`torch>=2.4.0`，`accelerate>=1.3.0,<=1.11.0`，`peft>=0.18.0,<=0.18.1`，`trl>=0.18.0,<=0.24.0`，`datasets>=2.16.0,<=4.0.0`；Python `>=3.11`。
- 模型需要 `trust_remote_code: true`（仓库带 `modeling_spark.py` / `configuration_spark.py`）。
- GGUF 转换/量化使用独立检出的 `llama.cpp`（`convert_hf_to_gguf.py` 与 `llama-quantize`）。

以上信息查证日期：2026-12-17。模型页与依赖版本可能更新，训练前请再核对官方页面。
