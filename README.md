# PathLilt

PathLilt 是本机文件检索工具，以 C17 编写，通过 Everything SDK3 命名管道只读查询本机正在运行的 Everything 当前索引。程序不使用 `ES.exe`。

PathLilt 适用于 Windows x64 与 Everything 1.5。当前稳定版 `0.7.0` 的 JSONL 接口支持计数、合计、分组、排名、逐项比较及带总数的分页。

本分支源码构建为 `0.9.0-dev`。实验接口 `--worker --contract` 的 `all` 为 `0.8.0` 新增，可一次读取完整清单。

## 下载与校验

从 [v0.7.0 发布页](https://github.com/SiranC0913/PathLilt/releases/tag/v0.7.0) 下载 Windows x64 技能包和 SHA-256 校验文件。在下载目录用 PowerShell 7 校验后解压到新目录。

~~~powershell
$zip = 'PathLilt-0.7.0-skill-win-x64.zip'
$actual = (Get-FileHash -LiteralPath $zip -Algorithm SHA256 -ErrorAction Stop).Hash
$expected = Get-Content -Raw -LiteralPath 'PathLilt-0.7.0-SHA256SUMS.txt' -ErrorAction Stop
if ($expected.Trim() -ine "$actual  $zip") { throw 'SHA-256 校验失败' }
if (Test-Path -LiteralPath '.\pathlilt-0.7.0') { throw '解压目录已存在' }
Expand-Archive -LiteralPath $zip -DestinationPath '.\pathlilt-0.7.0' -ErrorAction Stop
$pl = (Resolve-Path '.\pathlilt-0.7.0\pathlilt\bin\pathlilt.exe').Path
& $pl --version
& $pl --query 'file: ext:pdf' --intent count
~~~

版本应为 `PathLilt 0.7.0`。计数命令返回索引中 PDF 文件的数量。安装时复制解压出的整个 `pathlilt` 文件夹，先备份已有的同名目录。从源码构建和打包的步骤见下文。

默认 [Skill](pathlilt/SKILL.md) 使用 `--worker --normalize --guided`。未指定年份口径会先询问，明确后再按文件名年份、修改年份或连续字样查询。统计结果取决于查询范围，建议在重要检索中说明目录、文件类型和必须连续出现的词。

使用 JSONL 的调用方可按 [请求结构](pathlilt/references/request.schema.json) 预检带 `intent` 的请求。该 Schema 本版未变，仍拒绝 `count`、`summary`、`groups`、`sizes`、`top` 的 `include_meta`，也不包含 `--guided` 专用的 `top_each` 与数组 `query`；预检时应继续按默认严格请求书写，最终以原生校验为准。

## 按结果查询（实验接口）

可选的 `--worker --contract` 每行接受一条 JSON 请求。以下示例沿用上面的 `$pl`。下面先统计 PDF 和 DOCX 的并集，再按原顺序分别汇总，最后读取第一页。

~~~powershell
@(
  '{"result":"count","where":["file: ext:pdf","file: ext:docx"]}'
  '{"result":"compare","where":["file: ext:pdf","file: ext:docx"]}'
  '{"result":"page","where":"file: ext:pdf;docx","limit":10}'
) | & $pl --worker --contract
~~~

每页检查匹配总数 `matched` 和本页实际条数 `returned`。若 `has_more` 为真，将 `next_offset` 作为下一次请求的 `offset`。跨页期间索引可能变化，即使总数相同也可能出现成员替换。完整字段与边界见[原生接口说明](native/README.md)，常用写法见[查询速查](pathlilt/references/queries.md)。

`all` 需 `0.8.0` 的 `--worker --contract`。若只接受一次取回完整清单而不分批，可以发送 `{"result":"all","where":"file: ext:pdf","limit":100}`。`all` 必须显式给出 `limit`（`1..50000`，无默认值），禁止 `offset`（写 `offset:0` 也拒绝），也不能带 `by`、`n`、`order`。成功时返回按名称升序的完整路径数组，无元数据，与未截断的 `paths` 响应逐字节相同。未带年份字段时 `limit` 计入目录命中（目录路径以 `\` 结尾）；带年份字段时先按 `scan_limit` 检查含目录的全部候选，`limit` 只计本地过滤后命中的文件。判定顺序固定为先 `scan_limit`、再实际命中数、最后输出预算：候选超过 `scan_limit` 返回 `SCAN_LIMIT_EXCEEDED`，命中数超过 `limit` 返回 `RESULT_LIMIT_EXCEEDED`（`message` 为 `"matched count exceeds limit"`），成功响应超过 `max_bytes` 返回 `OUTPUT_LIMIT`；三者 `error.exit` 均为 `3`，都不输出部分结果，Worker 输出该行错误后继续处理后续行。需要分批取回或先知道总数时改用 `page`；核对已有清单时可将上次 `matched` 作为 `limit` 复读一次，0.7.0 则用 `page` 一次复读并检查 `has_more=false`、`next_offset=null`。

## 兼容接口速览

- 旧查询使用 `--query TEXT`，可按 `name`、`path`、`size`、`extension`、`modified`、`created` 排序，支持 `--descending`、`--limit 1..50000`、`--offset`、`--include-meta`、`--count-only`。
- 完整聚合使用无值的 `--aggregate`。`--group-by` 可从 `extension`、`directory`、`year`、`size_bucket`、`name_year` 组合。`--scan-limit` 默认 `100000`，范围 `1..250000`。
- 精简 intent 包括 `count`、`paths`、`latest`、`largest`、`summary`、`groups`、`sizes`、`top`。出现 `--intent` 后不得混入未列出的旧参数、显式 `aggregate`、`count_only`、`sort` 或 `descending`。
- JSONL Worker 使用 `--worker` 启动，可选 `--instance NAME`、`--normalize` 与 `--guided`。标准输入每行一个 UTF-8 JSON 请求，单行上限 65536 字节，标准输出逐行返回结果或该行错误。公开请求结构参考位于 `pathlilt/references/request.schema.json`，打包 Skill 后位于 `references/request.schema.json`。实际可接受字段、组合及错误行为以对应启动模式的运行时校验为准；需要兼容显式 `include_meta:false` 时使用 `--normalize`，需要引导式排名或数组 `summary` 时使用 `--guided`。
- 输出上限由 CLI 的 `--max-bytes N` 或 Worker 的 `max_bytes` 设置，范围 `128..16777216`。成功结果超过上限时返回 `OUTPUT_LIMIT` 和退出码 `3`，不返回部分数据。

### Worker 归一化

默认 `--worker` 保持严格校验。使用 `--worker --normalize` 启动后，仅当请求显式提供 `intent` 且其值为 `count`、`summary`、`groups`、`sizes` 或 `top`，同时顶层 `include_meta` 是 JSON 布尔值 `false` 时，Worker 在检查类型和重复字段后、检查意图允许的字段前忽略该成员；有效参数、查询结果和输出结构不变。

该选项不放宽其他输入。`include_meta:true` 和非布尔值不因 `--normalize` 变为允许，无显式 `intent` 的聚合请求仍拒绝 `include_meta:false`，`paths`、`latest`、`largest` 继续遵循原有 `include_meta` 规则；其他未允许字段、错误类型和缺失的必填参数也照常拒绝。`--normalize` 只能与 `--worker` 一起使用。`request.schema.json` 保持严格且未被修改，按 Schema 预检仍须省略上述五个 intent 的 `include_meta`。例如：

```powershell
'{"query":"file: ext:log","intent":"summary","include_meta":false}' | & .\outputs\pathlilt\bin\pathlilt.exe --worker --normalize
```

### Worker 引导模式

`--guided` 只能与 `--worker` 一起使用，可与 `--instance NAME`、`--normalize` 同用，不能用于普通 `--query` CLI，也不是 JSONL 请求字段。省略 `--guided` 时，默认 Worker 的字段和返回值完全不变。

- 引导 Worker 中，`intent=top` 只表示整体排名，出现 `group_by` 时拒绝；缺少 `group_by` 时 `group_limit` 也按原规则拒绝。
- 各组分别排名使用 `intent=top_each`，必须提供 `group_by`。`top` 必填，`rank`、`group_limit`、`scan_limit` 的取值规则沿用 `top`，返回分组 `top` 的精简行结构；与 `--normalize` 同用时，布尔 `include_meta:false` 按 `top` 的规则忽略。默认 Worker 不识别 `top_each`。
- 引导 Worker 中，显式 `intent=summary` 的 `query` 可改为包含 2..8 个字符串的数组。`scan_limit`、`max_bytes` 与年份筛选字段对该行所有查询共用，仍须满足原有类型、范围与互斥规则。
- 数组 `summary` 返回一个 JSON 数组，元素顺序与 `query` 一致，每项使用普通 `summary` 的精简对象结构。同一行中相同的查询字符串只读取一次，并在对应位置复用同一结果。
- `max_bytes` 约束整条成功 JSON 与末尾 LF，不按单项计算。任一查询失败时，该行只返回一个错误对象，不返回部分 `summary`，Worker 继续处理后续行。
- 去重只限同一行，不跨行缓存；结果也不是快照。每个唯一查询读取请求处理时的当前索引状态，不保证同一次数组请求中的各项来自同一冻结时点。

```powershell
'{"query":"file: ext:log","intent":"top","top":3}' | & .\outputs\pathlilt\bin\pathlilt.exe --worker --guided
'{"query":"file: ext:log","intent":"top_each","top":2,"group_by":"extension"}' | & .\outputs\pathlilt\bin\pathlilt.exe --worker --guided
'{"query":["file: ext:log","file: ext:pdf"],"intent":"summary"}' | & .\outputs\pathlilt\bin\pathlilt.exe --worker --guided
```

### 年份筛选

- CLI 使用 `--name-year N`、`--name-year-missing`、`--name-year-in LIST` 或 `--name-year-not-in LIST`。
- JSON 顶层字段使用 `name_year`（整数 `1900..2099`）、`name_year_missing`（仅接受 `true`）、`name_year_in` 或 `name_year_not_in`，四者至多出现一个，旧行为不变。
- `name_year_in` 与 `name_year_not_in` 的值为 1..201 个互不相同的整数（`1900..2099`）或 `null`，例如 `[2023,2025,null]`。CLI 列表用逗号分隔的年份或 `missing` 表示，如 `--name-year-in '2023,2025,missing'`、`--name-year-not-in '2024,2026'`，不允许空格、前导零或空项。
- `name_year_in` 仅保留所列名称年份或 `null`。`name_year_not_in` 默认保留无年份文件，只有列表包含 `null`（CLI 为 `missing`）时才排除无年份文件。`name_year` 按现有文件名年份识别结果筛选文件，`name_year_missing` 用于筛选未识别出年份的文件。
- 年份筛选适用于全部 intent、聚合和旧查询接口，现有必填 `query` 不变。启用年份筛选后只命中文件，目录永不命中。
- 启用年份筛选后，程序保留原 SDK 查询和排序，先完整取得候选（含目录），再在本地执行年份过滤，之后完成分页、计数、聚合或排名。
- 启用年份筛选时，`scan_limit` 默认 `100000`，可显式设置为 `1..250000`，CLI 使用 `--scan-limit N`。非聚合请求仅在年份筛选生效时可设置 `scan_limit`。候选数量超过上限时返回 `SCAN_LIMIT_EXCEEDED` 和退出码 `3`，禁止返回部分答案。
- 未启用年份筛选时，旧接口的查询与结果行为保持不变。

`--query` 是 Everything 原生表达式，PathLilt 不预先验证其语法。默认也命中目录，只查文件时加 `file:`。启用年份筛选后目录始终不命中。指定 `--instance NAME` 时只连接该实例，不可用则返回 `EVERYTHING_NOT_RUNNING` 和退出码 `8`，不会回退到默认实例。`--instance` 仅用于启动，不写入 Worker 请求。

未启用年份筛选时，聚合的 `matched`、`scanned` 含目录，`files`、`folders` 只拆分实际取回的子集。`complete=false` 表示只覆盖 `scan_limit` 内的部分命中，`groups_truncated=true` 只表示显示截断。目录和缺失属性不参与相应的大小统计或排名。

## 从 GitHub 获取、构建与打包

下载当前分支的源码归档并解压，或克隆仓库并切换到该分支。以下命令均在源码根目录运行。

环境要求为 Windows x64、PowerShell 7 或更高版本、Zig `0.13.0`，以及正在运行并已建立索引的 Everything 1.5。将 `-Zig` 后的占位符替换为本机 `zig.exe` 路径，在源码根目录执行：

```powershell
pwsh -NoProfile -File .\native\build.ps1 -Fetch -Zig '<本机 zig.exe 路径>'
```

`-Fetch` 仅在缺少依赖时访问上游，下载和提取内容均按脚本中的固定 SHA-256 校验。已有匹配缓存时可省略。脚本会拒绝错误哈希或非 `0.13.0` 的 Zig。构建产物为 `pathlilt.exe`。

### SDK 工作副本补丁

构建不修改缓存中的上游 Everything SDK3 源码，只修补并编译工作副本：

1. 将 `_everything3_read_journal` 的旧前向声明替换为与实际定义一致的回调签名。
2. `native\sdk-compat.ps1` 校验比较器原型、排序调用点和二分查找调用点各恰好出现一次，插入 `pathlilt_compare` 适配函数，并让两个调用点改用该适配函数。

补丁前后会核对文本。签名数量、原型或调用点不符合预期，或出现非预期改写时，构建终止。

### Skill 打包

先完成构建，再执行：

```powershell
pwsh -NoProfile -File .\native\package-skill.ps1 -Destination .\outputs\pathlilt
```

`-Destination` 必须指向新目录。脚本核对 `bin/pathlilt.exe --version` 与 `SKILL.md` 的版本，复制和验证全部通过后才创建目标目录。若版本不符，请先重新构建。

打包目录还包含 `LICENSE`、`THIRD-PARTY.md`、`licenses/` 与必需的 `references/queries.md`。源目录中如有 `references/request.schema.json`，脚本也会一并复制。

### 安装到 Agent

PathLilt 无需系统级安装，也无需修改全局 `PATH`。以下步骤以当前分支从源码构建并打包得到的 `outputs\pathlilt` 为例。手工安装时复制整个打包目录，不要只复制可执行文件。可供支持该目录约定的 Agent 发现的位置是 `$env:USERPROFILE\.agents\skills\pathlilt`，即 `%USERPROFILE%\.agents\skills\pathlilt`。其他 Agent 使用各自的技能根目录。复制前确认目标不存在，或自行备份，避免覆盖已有内容。

将 `$pl` 设为安装后的实际可执行文件路径。`--version` 应输出 `PathLilt 0.9.0-dev`：

```powershell
$pl = '<pathlilt.exe 实际路径>'
& $pl --version
& $pl --query 'file: ext:log' --name-year 2024 --intent count --max-bytes 8192 | ConvertFrom-Json
& $pl --query 'file: ext:log' --name-year-in '2023,2025,missing' --intent count --max-bytes 8192 | ConvertFrom-Json
& $pl --query 'file: ext:log' --name-year-not-in '2024,2026' --intent paths --limit 20 --max-bytes 8192 | ConvertFrom-Json
& $pl --query 'file: ext:log' --aggregate --top 5 | ConvertFrom-Json
'{"query":"file: ext:log","intent":"summary","include_meta":false}' | & $pl --worker --normalize
'{"query":"file: ext:log","intent":"top_each","top":2,"group_by":"extension"}' | & $pl --worker --guided
'{"query":["file: ext:log","file: ext:pdf"],"intent":"summary"}' | & $pl --worker --guided
```

## 冒烟测试

完成构建后，在公开源码根目录运行不查询真实索引、不联网的默认检查：

```powershell
pwsh -NoProfile -File ./smoke-test.ps1
```

脚本会在源码根目录和 `work` 下查找 `pathlilt.exe`，也可用 `-Exe` 指定实际路径。默认命令检查 `PathLilt 0.9.0-dev` 的版本输出及 CLI 与 Worker 的离线行为，包括年份参数校验、默认 Worker 的严格拒绝、`--worker --normalize` 对目标意图的 `include_meta:false` 放行，以及 `--guided` 的启动限制、`top`/`top_each` 组合和数组 `summary` 参数校验。离线部分使用无效实例，确认合法请求通过参数校验后返回 `EVERYTHING_NOT_RUNNING`，非法组合仍返回 `INVALID_ARGUMENT`。确认本机 Everything 1.5 正在运行且已建立索引后，可显式运行真实索引检查：

```powershell
pwsh -NoProfile -File ./smoke-test.ps1 -Live
```

`-Live` 会在本机临时目录创建并清理合成文件和年份样本，再查询 Everything 当前索引，覆盖年份筛选、目录排除、候选上限和失败关闭，并核对 `--worker --normalize` 对 `count`、`summary`、`groups`、`sizes`、`top` 的返回结果与严格模式等价请求是否一致。它还会核对引导 Worker 的整体 `top`、分组 `top_each`、有序数组 `summary` 及重复查询去重结果与默认 Worker 的等价基线。未确认可以查询真实索引时不要使用 `-Live`。

## 限制

- 运行环境仅限 Windows x64 与正在运行、已建立索引的 Everything 1.5。已验证基线为 Windows x64 与 Everything `1.5.0.1424b`，其他系统、架构或 Everything 版本未验证，也不支持 Everything 1.4、离线索引或未运行的实例。
- 只读取本机 Everything 当前索引的命中项及其元数据，不递归遍历磁盘，不搜索文件内容，不提供快照、离线索引或独立解析 Everything 索引文件的能力。Worker 的请求去重只在单行内生效，不跨行缓存，也不冻结索引状态。
- 未被 Everything 索引、被其排除规则过滤、位于离线卷或索引尚未更新的内容不在结果中。返回路径和元数据以 Everything 为准。
- 年份筛选仍需先取得完整候选，候选数量受 `scan_limit` 限制，超过上限会失败。筛选先于分页、计数、聚合和排名，也不支持用范围简写或通配符代替集合枚举。输出上限或候选上限错误都不等于空结果。
- 单页 `limit` 最大 `50000`，`scan_limit` 最大 `250000`，JSONL 单行上限为 `65536` 字节，`max_bytes` 范围为 `128..16777216`。这些上限不会自动扩展现有索引或产生分页。
- 返回路径仅作数据处理，调用方不得拼接为命令或脚本执行。

## 许可、来源与隐私

PathLilt 自有代码采用 MIT 许可证，版权为 `Copyright (c) 2026 PathLilt contributors`，全文见根目录 `LICENSE`。第三方组件、版本、许可及来源清单以根目录 `deps/sources.csv` 为准。分发含第三方组件的二进制时，必须保留相应版权和许可材料。公开源码不随附上游源码，显式使用 `-Fetch` 时由构建脚本按固定校验值获取缓存。

PathLilt 自身不联网、不采集遥测、设备标识或用户标识，也不写入日志文件或持久缓存。运行时，查询文本、可选实例名和参数经本机命名管道交给 Everything，完整路径、大小、修改时间等以 UTF-8 JSON 写到标准输出。Everything 自身的索引及网络行为由其安装和设置决定。

路径和元数据可能泄露目录名、文件名、项目名称及使用习惯。请将查询、标准输出、调用方日志和截图按敏感数据处理，勿公开真实路径、用户名、主机名、内部共享路径、令牌或完整原始日志。提交示例时使用合成路径并脱敏。返回值只作数据，不执行路径内容。

只有显式运行带 `-Fetch` 的构建脚本才会访问上游依赖。默认烟测不联网、不查询真实索引。`-Live` 只在本机创建并清理临时合成文件，再通过命名管道查询本机 Everything。

反馈问题请先阅读 [CONTRIBUTING.md](CONTRIBUTING.md) 并使用[故障报告模板](.github/ISSUE_TEMPLATE/bug_report.md)，版本变化见 [CHANGELOG.md](CHANGELOG.md)。
