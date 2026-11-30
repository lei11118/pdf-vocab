# iPad Pro M4 阅读与翻译验收

## 构建和模型

真机构建使用固定的 llama.cpp b12499 官方 XCFramework。模拟器构建先运行
`bash scripts/prepare_translation_runtime.sh`，从同一个源码提交生成两种 iOS 切片。CI 对模拟器产物使用单独缓存。

设备开发构建在「设置 → 语境阅读 → 翻译模型」中列出可下载的 Hy-MT2 GGUF。8 GB 档可评测 1.8B Q4 与 2-bit，16 GB 档还可评测 Hy-MT2 7B Q4 和 Qwen3.5 4B Q4。发布构建的可下载列表需根据设备实测结果放行。

Core ML 候选使用同源 1.8B 权重、4-bit 分块量化和带状态的 KV 缓存。导出环境使用 Python 3.12、Transformers 5.6.0、PyTorch 2.8、NumPy 1.26.4 和 Core ML Tools 9。

```sh
python scripts/qualify_m4_translation_coreml.py Hy-MT2-1.8B.mlpackage
xcrun coremlcompiler compile Hy-MT2-1.8B.mlpackage .
```

把编译产物放在设备开发构建的 `Documents/TranslationLab/Hy-MT2-1.8B.mlmodelc`。下载 1.8B Q4 GGUF 提供同源词表，然后在模型页选择 Metal、Core ML 自动分配或 Core ML CPU 与 Neural Engine。Core ML 导出脚本先比较原始模型与带状态包装器的预填充及后续预测。量化后的输出和资源使用仍需在设备上评测。

本地导出的完整模型为 1,008,933,858 字节。检查了模型格式、两个状态缓存、输入输出及 225 个分块解压算子。Linux 能完成导出与格式检查，实际 Core ML 推理和功耗仍需实体 iPad。

原始权重的七条桌面试译均未通过当前严格输出格式检查。部分结果翻译了整句，另有结果在要求河岸的选区中误译为「银行」。四条选区另试了括号标注和短释义提示，仍出现错义或标注丢失。下载候选保留在测试入口。

## 桌面 CPU 复测

使用与 App 同版本的 llama.cpp b12499，在 WSL x86-64 CPU 上固定 6 线程、1024 上下文、贪心解码。每组运行全部 32 条语境样本。新提示用括号标出精确选区，并用三个独立示例说明短译义和「无」。llama.cpp 的 JSON 约束只保证输出结构，不能保证抽取语义。

| 模型与提示 | 通过结构校验 | 与预设参考完全匹配 | 请求中位数 |
| --- | ---: | ---: | ---: |
| Hy-MT2 1.8B Q4_K_M，当前 App 提示，无词典提示 | 2/32 | 1/32 | 1.20 秒 |
| Hy-MT2 1.8B Q4_K_M，短提示与约束 | 32/32 | 25/32 | 1.11 秒 |
| Qwen3.5 0.8B Q4_0，短提示与约束 | 32/32 | 19/32 | 0.64 秒 |
| Qwen3.5 2B Q4_K_M，短提示与约束 | 32/32 | 20/32 | 1.27 秒 |
| Qwen3.5 4B Q4_K_M，短提示与约束 | 32/32 | 29/32 | 2.84 秒 |

完全匹配会漏计正确的同义词。逐条检查仍发现错误。Hy-MT2 把物理语境中的 work 译成「起作用」，把应显示「无」的从句连接词译成「似乎」。Qwen 0.8B 误解 hardly 的否定，Qwen 2B 把 strain 译为「张力」。Qwen 4B 正确处理了应变、拉应力和偏导数，仍会遗漏 hardly 的否定含义。4B 已加到 16 GB 档开发构建的 Metal 评测入口。用应用相同的 GBNF 结构约束复测 4B，32 条均可解码，逐条结果与原测试一致。这些桌面延迟仅用于本轮筛选。 [Qwen 原始权重与许可](https://huggingface.co/Qwen/Qwen3.5-0.8B) [0.8B 量化来源](https://huggingface.co/ggml-org/Qwen3.5-0.8B-GGUF/tree/004fd086eccea9f7cf867aa07ba328773beef81d) [2B 量化来源](https://huggingface.co/unsloth/Qwen3.5-2B-GGUF/tree/f6d5376be1edb4d416d56da11e5397a961aca8ae) [4B 量化来源](https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/tree/e87f176479d0855a907a41277aca2f8ee7a09523)

## 设备记录

- 使用 `Tests/Fixtures/ContextTranslation-M4.json` 的人工编写样本做首轮筛选。对可译项分别记正确、错误和缺失，语义等价的译法由双语评审判断。校验已展示译义准确率至少为 95%，可译项覆盖率至少为 85%。
- 在 8 GB 与 16 GB M4 上，以固定亮度和相同初始温度无线录制 Instruments Power Profiler。记录无翻译阅读基线，再轮换系统翻译与各本地后端。用 `LocalTranslation` 类别的 `Context gloss` signpost 标记推理区间。记录首次加载、热启动未命中、缓存命中、峰值内存、温升及每条正确译义的增量能耗。
- 在相同设备和负载上优先选达到质量标准且能耗距最低值不超过 10% 的最快 1.8B 配置。延迟相差不足 5% 时选能耗更低者。分别记录 7B 的专业译义增益。Core ML 的实际设备分配以性能报告和运行 trace 为准。

## CI 与截图

候选提交 `3336259` 的 ARM64 发布配置与开发配置 IPA 均已构建并下载检查。版本为 0.73.0，构建 124，最低系统为 iPadOS 26.0。两包均未签名，均包含 llama.framework 和 Qwen 许可。开发配置提供「设置 → 语境阅读 → 翻译模型」的端侧候选。

- 发布配置为 56,926,678 字节。SHA-256 为 `C59BC78A1D0DC432BA26A93F583A04CA990CCC66553D8722E78DCD4E82238421`。 [发布配置构建](https://github.com/lei11118/pdf-vocab/actions/runs/44321296157)
- 开发配置为 62,146,537 字节。SHA-256 为 `56BAF3EBBE5FBE4950BAEEBF1173443F11D3CF9388D1224BAE12531E64224FE2`。 [开发配置构建](https://github.com/lei11118/pdf-vocab/actions/runs/44321281360)

提交 `3098163` 的全量回归通过了 344 项单元测试和 10 项 UI 测试。最新候选 `3336259` 的 346 项单元测试全部通过，包括 4B 提示的重复词定位与控制标记转义。 [全量回归](https://github.com/lei11118/pdf-vocab/actions/runs/44317275153) [最新单元测试](https://github.com/lei11118/pdf-vocab/actions/runs/44321308601)

## 阅读分组

- 英语分组先分析同一句或可信版面段落里的词性，再选择完整、互不重叠的阅读单元。覆盖复合名词、介词连接术语、短语动词、穿插短宾语和否定范围。双栏、空行、标点、几何不可信时缩回局部。扫描阅读分组目前限同一 OCR 行。
- 本地 Qwen 桌面回归用固定权重、相同的 JSON 约束和原文选区。28 条扩展样本按预先确定的严格参考，从旧提示 19 条提升到应用当前路径 23 条。原 32 条基准为 29 条，新增 20 条独立样本为 18 条，总计 70/80。`hardly` 和 "don’t" 独立选中时由明确的词汇含义处理。`didn't differ` 的机器复核保留了否定，但参考原句还要求处理 "by much"，因此新分组有意包含该程度补语。仍发现统计语境的 "mode" 被误译为「模式」，未据这个单一例子定制提示。桌面结果不代表 iPad M4 性能或 Apple Translation 的成绩。
- 可用 `scripts/audit_reading_translation.py` 复跑，给出固定版本 llama-server、GGUF 和样本 JSON。词性分析使用 MIT 许可的 NLTK 英语词性模型，Swift 分组规则和样本在本项目实现。 [NLTK 模型许可](https://github.com/nltk/nltk_data/blob/gh-pages/DATASET-LICENSES.md) [Ramshaw 与 Marcus 的英语短语分块论文](https://aclanthology.org/W95-0107/)

