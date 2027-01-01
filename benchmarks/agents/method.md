# 怎样读这 80 场记录

[结论](README.md) · [各题明细](results.md) · [实测前的方案](protocol.md) · [答卷和用量](trials.jsonl) · [汇总表](summary.csv)

## 四组到底差在哪

2027 年 1 月 1 日，在同一台 Windows 11 x64 电脑上运行，处理器为 Intel Core Ultra 7 255H。用 Pi 1.12.0 启动独立进程，模型为 magpie 提供的 `opencode-go/deepseek-v4.1-flash`，思考强度 low。除了本场指定工具，不提供 Shell、别的 Skill、项目说明或历史。每场只问一题。四组用的是同一个智能体，rg 一组也由 Pi 驱动。

| 组别 | 给模型的入口 | 模型自己决定的部分 |
| --- | --- | --- |
| PathLilt | v0.9.0 随包的完整 SKILL.md 和 `--worker --normalize --guided` | 发什么请求、选哪种返回方式 |
| Everything ES | “请使用 Everything。”和官方 es.exe 1.1.0.38 参数入口，可查帮助 | 选哪些参数、如何处理输出。没有提供搜索技能或命令范例 |
| rg | Codex 随附的 ripgrep 15.2.0，固定 `--files` | 选通配符和处理方法 |
| Pi find | Pi 自带的 `createFindToolDefinition`，调用 fd 10.5.2 | 选通配符、返回上限和处理方法 |

查询对象是 480 个空白内容的合成文件，文件名含中文，四个子目录各 120 个，扩展名为 pdf、docx、txt。只用元数据，文件内容没有真实试卷。Everything 1.5.0.1424 已索引。测前测后用磁盘和两种索引客户端逐项核对路径与字节数，另用 rg 和 fd 核对路径集合。真值从[生成清单](cases.py)独立计算。文件名年份题特意包含 `20245`、`2022-2024`、`2024-2025` 和无年文件。

[适配器](search.mjs)把根目录和仅文件条件固定下来，去掉绝对路径前缀，统一斜杠，过滤 find 的目录项。ES 重定向输出按 UTF-8 解码，遇到本机代码页的中文时回退 GBK。ES 和 rg 只开放指定只读参数，可能拒绝完整命令行本可执行的写法。PathLilt 每次请求都另起进程。所有组均允许在同一次调用中自行编写 JavaScript，在数据传给模型前处理结果。执行环境是 QuickJS WASM，无 Node API。每行一个路径时，可用 `size(p)` 查大小。回传上限 16,000 个 UTF-16 码元，超出会标记截断。所有组都能先在本地处理长清单，无须让模型通读清单。

统一的是最终答卷的格式，工具中间输出保留原有结构。PathLilt、ES 和 rg 的单次子进程上限为 5 秒、1 MiB 缓冲，JS 限 16 MiB、约 1.2 秒。每次最多读取 10,000 次符合本题命名规则的独立路径行，越界返回 NaN。PathLilt 可直接用分组结果，ES 可用大小列。find 只暴露 pattern 和 limit。参数限制见适配器。本轮 80 场都有完整用量，没有超时或超出调用上限。

## 计分和计量

- 5 道题，每组每题 4 场。每题内四组各占第一、第二、第三、第四位一次。串行执行，90 秒超时，超过 6 次调用判超限。每场保留最终答卷和全部用量，失败也进分母。至少一次查询成功，且最终答案是精确匹配的 JSON 才算答对。排名要对顺序，不接受重复键、代码围栏、额外解释或错误的数字类型。
- **token** 取 Pi 每次模型回复上报的总用量并逐轮相加，包含未缓存输入、缓存读取、缓存写入和输出，也包括随对话反复进入上下文的内容。PathLilt 每场都加载 Skill。因而一次调用少传路径，也可能整场用量更高。不同部分的单价可能不同，不能据此算账单。未完整上报的失败场次不填零。
- **秒数** 从启动 Pi 前计到进程结束，包括加载、网络、模型和工具，排除准备样本和事后判分。图和表按同一题、同一组取中位数。偶数个数取中间两项的平均。每项只有 4 次观测，缓存命中、服务延迟、生成策略和本机调度均可能影响排序。
- **写 JS** 统计主动提交非空后处理代码的场次，含失败尝试。另列代码总长度（UTF-16 码元）、工具调用、查帮助和文件大小读取次数。`size(p)` 每次实际读元数据计一次，命令自带的大小列不计。无需 JS 也可能需要读表、换格式或心算。这些数只反映可观察的动作，不能换算成人力。
- 本轮未覆盖长期会话、真实目录、不同模型和设备、首次建索引、未索引目录、正文搜索、忽略规则和并发。题目和参数限制会影响结果。这里的 rg 数据不能代表 Codex 完整产品的耗时和用量。

### 记录字段

[每行一场](trials.jsonl)。`block/task/pos/arm` 表示轮次、题号、题内位置和组别。`ms/status/correct/answer` 为整场毫秒数、结束状态、判分和原样最终回答。`usage` 每行依次为未缓存输入、缓存读、缓存写、输出、合计。`calls` 按工具结束事件排列，每行依次为成功标记、帮助标记、后处理字符数、查大小次数、处理前文本的 UTF-8 字节数。最后一项已统一相对路径，不含外层协议。为保护隐私，未发布模型推理、系统路径和原始会话。

[汇总 CSV](summary.csv) 各行是同一题、同一组。`n/correct/metered` 为总场次、答对数和有完整用量的场次。`_min/_max` 为范围，`_correct` 是只看答对时的中位数。`_sum` 为合计，`with_js` 为写过 JS 的场次，`single` 为只调用一次就答对的场次。其余数值列取各自中位数，其中 `turns` 为模型回复数。各分项中位数不一定加起来等于总量中位数。

## 离线复算

在本目录用 Python 3.11+ 运行，无须模型或 Everything。复核脚本会重新评分，检查顺序、条数、用量加和及生成的两份表。

```powershell
python -B -m unittest test_score test_analysis
python -B summarize_agents.py --check
```

下载后直接打开 [charts.html](charts.html) 即可查看五题。重绘需要 Edge、Node.js 和[上一层说明](../README.md)中的两个绘图依赖，设置好 `NODE_PATH` 后执行 `node render.cjs . ./output`。绿色为 token，灰色为秒数，各题各指标独立从零到该题四组的最大中位数。不能跨图比较条长。

## 重新跑模型

**下面的步骤会使用当前 Pi 账号向模型服务发送合成题目、技能说明和工具结果，可能产生费用。** 先确认服务、模型、输入和用量预算。`--offline` 只限制 Pi 的自动联网操作，推理仍需要服务。测量程序不依赖开发仓库或本机委派脚本。

本轮使用 Python 3.12.12、Node.js 26.13.1、Pi 自带的 quickjs-wasi 3.6.2。准备与上表一致的程序，包括解压后的完整稳定版技能包、ES、rg、fd、Pi 和已建索引的 Everything。确保 `node`、`fd` 在 PATH 内，Pi 安装目录含 `dist/bundle/cli.js`，`pi --offline --no-approve --list-models` 列有指定服务及模型。替换下面的示例路径。在没有其他任务修改的已索引位置，选择全新的输出目录。目录名只用简单字母数字，避开 Everything 操作符。

```powershell
$env:PL = 'D:\Tools\pathlilt\bin\pathlilt.exe'
$env:ES = 'D:\Tools\es.exe'
$env:RG = (Get-Command rg.exe).Source
$env:PI_HOME = Join-Path (npm root -g) '@earendil-works/pi-coding-agent'
python -B run.py D:\Bench\probe --probe
python -B run.py D:\Bench\measured
python -B summarize_agents.py D:\Bench\measured
node render.cjs D:\Bench\measured D:\Bench\redrawn
```

先检查试跑的 4 场有实际工具调用，且通过测前测后核对，再进行正式 80 场。若更换服务或模型，须修改 [run.py](run.py) 中的常量并将结果分开报告。测量会保留合成文件、程序摘要和作答记录。发布前请单独审核输出，不上传整个目录。

另可设置 `$env:PL_DEV` 指向 0.10.0-dev 的程序，执行 `node fixed.mjs D:\Bench\measured`。这一步不调用模型，只验证两道题的固定写法，输出到该目录的 `fixed.json`。对照本轮的[固定示例](fixed.json)和[程序摘要](fingerprints.json)。比对时 JSON 对象键顺序不影响答案。
