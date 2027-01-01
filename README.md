<h1 align="center">
  <img src="assets/banner.svg" width="100%" alt="PathLilt">
</h1>

<p align="center">
  <strong>在 Windows 上用 Everything 查文件，直接得到脚本和智能体能用的 JSON。</strong>
</p>

<p align="center">
  <a href="https://github.com/SiranC0913/PathLilt/releases/tag/v0.9.0">下载 v0.9.0</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="benchmarks/README.md">实测数据</a> ·
  <a href="pathlilt/SKILL.md">Agent Skill</a> ·
  <a href="pathlilt/references/queries.md">查询速查</a> ·
  <a href="native/README.md">接口手册</a> ·
  <a href="CHANGELOG.md">更新日志</a>
</p>

PathLilt 只读本机 Everything 索引。你可以找出最近修改的 5 份报告，按年份汇总文件大小，或比较两组目录。它适合让脚本和智能体按需取回结果。查正文、找未索引文件或保留某一时刻的目录快照，需要另外的工具。

**运行条件**　Windows x64 和已启动、已建立索引的 Everything 1.5。下文示例使用 PowerShell 7。预编译程序无需安装 Python、Node.js 或编译器。

> [!NOTE]
> **正式版 v0.9.0** 可直接下载，支持下文前三个查询示例。**主分支 0.10.0-dev** 另有字段选择、创建时间、连接诊断和 PowerShell 对象管道。`--worker --contract` 在 v0.9.0 中为实验接口，在主分支中已稳定。

## 查 1,000 个文件，需要取回多少数据？

只问“有多少份”时，两版都只返回 **5 字节**（`1000` 加换行）。要逐份打开文件，就需要路径。本次取回全部路径是 **114,802 字节**。两种结果能回答的问题不同，路径越长，清单也越大。

<p align="center">
  <img src="assets/benchmark-bytes.png" width="392" alt="同一批文件，计数 5 字节，数量与大小 86，按扩展名分组 147，最大 10 项 1,178，前 50 项 5,846，全部路径 114,802。横轴为对数刻度。">
  <img src="assets/benchmark-times.png" width="392" alt="9 项查询各自中位数的范围，单位毫秒。新进程下正式版 17.17 至 20.03，开发版 16.70 至 20.21。常驻下正式版 1.31 至 3.52，开发版 1.32 至 3.55。">
</p>

| 你要做什么 | 建议 | 要留意什么 |
| --- | --- | --- |
| 统计份数、总大小或各格式的数量 | 用 `count`、`total` 或分组 | 看汇总是否完整、是否有未知大小或分组截断 |
| 找几个候选文件，或核对完整清单 | 取前几项用 `top`，能一次取齐用 `all` | 分页期间索引可能变化，超限也不代表零命中 |
| 在同一脚本里连续查询 | 复用一个 Worker | 单次查询仍要付出启动开销 |

**版本怎么选？** 常用查询用正式版即可。需要指定返回字段或 PowerShell 对象时再考虑开发版。两版在 9 项相同请求上的响应字节数一致。交换先后顺序后，18 组对照中有 16 组的快慢方向反转，无法据此判断哪版普遍更快。

本次在一台 Windows 电脑上串行查询已索引的合成文件。耗时图展示 9 项查询各自中位数的最小值到最大值。2,340 次正式请求均通过结果校验，另有 90 次预热。未比较其他搜索工具，也未测冷缓存或模型成本。

[查看方法、逐项耗时与 p95](benchmarks/README.md) · [逐次记录](benchmarks/samples.csv) · [汇总表](benchmarks/summary.csv) · [HTML 图表源码](benchmarks/charts.html)

## 快速开始

从 [v0.9.0 发布页](https://github.com/SiranC0913/PathLilt/releases/tag/v0.9.0) 下载 [Windows x64 技能包](https://github.com/SiranC0913/PathLilt/releases/download/v0.9.0/PathLilt-0.9.0-skill-win-x64.zip) 和 [SHA-256 校验文件](https://github.com/SiranC0913/PathLilt/releases/download/v0.9.0/PathLilt-0.9.0-SHA256SUMS.txt)，放在同一目录。在该目录运行以下命令。

```powershell
$zip = 'PathLilt-0.9.0-skill-win-x64.zip'
$sum = 'PathLilt-0.9.0-SHA256SUMS.txt'
$hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256 -ErrorAction Stop).Hash
$expected = Get-Content -LiteralPath $sum -Raw -ErrorAction Stop
if ($expected.Trim() -ine "$hash  $zip") { throw 'SHA-256 校验失败' }

$dest = '.\pathlilt-0.9.0'
if (Test-Path -LiteralPath $dest) { throw '请改用新的解压目录' }
Expand-Archive -LiteralPath $zip -DestinationPath $dest -ErrorAction Stop
$pl = (Resolve-Path "$dest\pathlilt\bin\pathlilt.exe").Path
& $pl --version
```

看到 `PathLilt 0.9.0` 即可继续。命令行直接使用上面的 `$pl`。要让智能体发现它，请将解压后的整个 `pathlilt` 文件夹复制到智能体的技能目录，保留 `SKILL.md` 与 `bin` 的相对位置。升级前请先备份同名目录。

换电脑试用时，可按[第二台 Windows 设备验证指南](docs/windows-verification.md)检查正式包或独立构建开发版。两条路线都用临时样本，无需覆盖已安装的 Skill。

## 三个常用查询

以下例子查询当前索引。只查某个目录时，可将带尾反斜杠的绝对路径放进双引号，例如 `'file: "D:\Docs\" ext:pdf'`。只查直属项时用 `parent:"D:\Docs\"`。

### 1. 找最近修改的 5 份 PDF 报告

```powershell
& $pl --query 'file: ext:pdf 报告' --intent latest --limit 5
```

结果是按修改时间降序排列的路径数组。换成 `largest` 就按大小排序。只想统计份数时，用 `--intent count` 并去掉 `--limit`。

### 2. 分别统计两组文件，再算去重总数

假设一份文件名为 `项目预算与决算.pdf`。它应该同时出现在两组统计中，算总数时只算一份。把两条 JSON 请求送入同一个 Worker，每行会得到一条独立响应。

```powershell
@(
  '{"result":"compare","where":["file: ext:pdf 预算","file: ext:pdf 决算"]}'
  '{"result":"count","where":["file: ext:pdf 预算","file: ext:pdf 决算"]}'
) | & $pl --worker --contract
```

第一行按输入顺序返回两份汇总，包括文件数与总字节数。第二行返回并集的命中数。核对汇总时先看 `complete`，再看 `unknown_size`。后者非零意味着有文件大小未知。

### 3. 一次取齐，或按页取回

```powershell
'{"result":"all","where":"file: ext:pdf 报告","limit":100}' |
  & $pl --worker --contract
```

如果命中 101 份，`all` 只返回 `RESULT_LIMIT_EXCEEDED`，不会交付前 100 份。允许分批取回时，改用 `page`。

```powershell
'{"result":"page","where":"file: ext:pdf 报告","limit":20,"offset":0}' |
  & $pl --worker --contract
```

| 需要判断什么 | 看哪个字段 |
| --- | --- |
| 一共有多少条，本页拿到多少条 | `matched` 和 `returned` |
| 是否继续 | `has_more` 为真时，将 `next_offset` 用作下次的 `offset` |
| 能否把空页当作没有命中 | 只有第一页成功且 `matched=0` 才能这样判断 |

**跨页没有快照。** 即使总数不变，索引中的文件也可能被替换。完整清单优先用 `all`。必须分页时，可按[小型清单的完整性核对](pathlilt/references/queries.md#小型清单的完整性核对)复读比对。发现差异就舍弃旧结果，最多从头重查一次。

## 主分支新功能

下面的命令需要从源码构建的 **0.10.0-dev**。构建方法见下节。

### 只返回需要的属性

```powershell
$pl = (Resolve-Path '.\outputs\pathlilt\bin\pathlilt.exe').Path
& $pl --doctor
& $pl --query 'file: ext:pdf' --fields 'name,size_bytes,date_created' --limit 1
```

`--doctor` 检查连接和搜索，不打印命中数或路径。第二条命令的示例结果如下。

```json
[{"name":"年度报告.pdf","size_bytes":245760,"date_created":"2026-05-18T09:30:00Z"}]
```

还可选 `full_path`、`dir`、`extension`、`is_dir` 和 `date_modified`。时间采用 UTC，未知的大小或时间用 `null`。省略 `--fields` 时仍返回路径字符串。JSONL 请求在顶层写 `"fields":"name,size_bytes"`，适用于列表类请求。

### 把结果交给 PowerShell 管道

可选脚本需要 PowerShell 7.5 或更新版本。下面只查当前目录直属的 PDF 和 DOCX 文件，按大小降序取前 10 份。

```powershell
$find = '.\outputs\pathlilt\scripts\Find-PathLilt.ps1'
$options = @{
  Root = $PWD.Path
  NoRecurse = $true
  Type = 'File'
  Ext = 'pdf', 'docx'
  Sort = 'Size'
  Descending = $true
  Limit = 10
}
& $find @options -Fields name,size_bytes,date_created -AsObject |
  Format-Table -AutoSize
```

去掉 `-AsObject` 可获得 JSON 文本。脚本提供常用的范围、排序、分页与字段选项，完整参数见[脚本用法](pathlilt/references/queries.md#连接检查与-powershell-脚本)。

## 从源码构建

克隆仓库或下载源码并解压。在仓库根目录打开 PowerShell 7，准备 Zig **0.13.0**。以下命令假定 `zig.exe` 已在 PATH 中。

```powershell
$zig = (Get-Command zig.exe -ErrorAction Stop).Source
.\native\build.ps1 -Fetch -Zig $zig
.\native\package-skill.ps1 -Destination .\outputs\pathlilt
.\smoke-test.ps1 -Exe .\outputs\pathlilt\bin\pathlilt.exe
```

`-Fetch` 下载缺少的依赖并校验固定的 SHA-256，已有匹配缓存时可省略。脚本只修补 SDK 的构建副本。打包会核对程序与 Skill 版本，目标必须是新目录。

默认测试检查离线行为。若本机 Everything 已索引临时目录，可运行下面的实时测试。它会创建合成样本，测试结束后清理。

```powershell
.\smoke-test.ps1 -Exe .\outputs\pathlilt\bin\pathlilt.exe -Live
```

## 接口与边界

| 入口 | 适合的任务 |
| --- | --- |
| `--query` | 一次查询。用 `--intent` 选择计数、汇总、分组或排名 |
| `--worker --contract` | 按结果写 `result` 与 `where`，可选 `count`、`total`、`top`、`paths`、`page`、`all`、`compare` |
| `--worker` | 复用已有的 `query` 与 `intent` 请求。[请求 Schema](pathlilt/references/request.schema.json) 只校验带 `intent` 的严格模式 |
| `--worker --normalize --guided` | 默认 Skill 采用的入口，支持分组内排名和多组汇总 |

- **检索范围** 取决于 Everything 当前索引及排除规则。PathLilt 不搜索文件正文，也不提供离线索引。已验证的环境为 Windows x64 和 Everything 1.5.0.1424b。
- **时间口径** 按文件名年份统计用 `name_year`，按本地修改年份分组用 `year`，只找名称含“2025”的文件则直接搜字样。详见[年份筛选](pathlilt/references/queries.md#名称年份筛选)。
- **容量限制** 单页最多 50,000 条，扫描候选最多 250,000 条。JSONL 单行最多 65,536 字节。`max_bytes` 限制成功响应的 UTF-8 字节数，含末尾换行。超限错误不能当作空结果。
- **隐私** 程序经本机命名管道访问 Everything，无遥测。查询和输出可能含敏感信息。请将路径作为数据处理，勿拼接执行。提交问题时只附脱敏的最小示例。

## 贡献者

- [SiranC0913](https://github.com/SiranC0913) 负责项目设计、维护和版本发布。
- **ChatGPT（OpenAI，GPT-6.3 Astra）** 作为 AI 开发助手，参与代码实现、回归测试、文档编写，以及项目图标和题图设计。

---

<img src="assets/pathlilt.svg" width="24" height="24" alt="" align="left">

[参与开发](CONTRIBUTING.md) · [报告问题](.github/ISSUE_TEMPLATE/bug_report.md) · [MIT 许可](LICENSE) · [第三方声明](native/THIRD-PARTY.md) · [依赖来源](deps/sources.csv)
