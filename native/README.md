# PathLilt 原生入口

PathLilt 是面向 Windows x64 的 C17 原生实现，只支持当前正在运行的 Everything 1.5，通过 SDK3 命名管道访问指定实例的当前索引。它不适用于其他操作系统或架构、Everything 1.4、离线索引或未运行实例；不递归磁盘，也不维护独立索引。年份过滤在本地判定文件名年份，其余查询表达式与排序均由 Everything 执行。原生 Skill 见 [pathlilt/SKILL.md](../pathlilt/SKILL.md)。

本文对应 `0.10.0-dev`，`--version` 输出 `PathLilt 0.10.0-dev`。兼容接口见下文“命令与参数”。

## 结果契约 Worker（`--worker --contract`）

`pathlilt.exe [--instance NAME] --worker --contract` 是独立于旧入口的结果契约 Worker，请求格式与旧 JSONL Worker 完全不通用；该入口在 `0.10.0-dev` 中已稳定，在 `0.9.0` 中仍为实验性。启动规则：

- `--contract` 必须与 `--worker` 同用，且不能与 `--normalize`、`--guided` 同用；单独使用 `--contract`、`--worker --contract --normalize`、`--worker --contract --guided` 等都返回单行 `INVALID_ARGUMENT`、退出码 3。
- Worker 启动命令行只接受 `--worker`、`--instance NAME`、`--normalize`、`--guided`、`--contract`；出现其他选项（含 `--query`、`--max-bytes`、`--fields`、`--include-meta`、`--doctor`、`--help`、`--version`）或重复选项时同样返回单行 `INVALID_ARGUMENT`。`--help`、`--version` 仍仅可单独使用。
- `--instance NAME` 省略时连接默认实例；指定实例不可用返回 `EVERYTHING_NOT_RUNNING`、`error.exit` 为 `8`，不回退默认实例。实例名须非空、无控制字符、不含 `/` 与 `\` 且不全为空白。
- 标准输入是 UTF-8 JSONL，每行一个 JSON 对象请求；标准输出为 UTF-8，每行一条结果，某行出错只输出该行错误对象并继续处理后续行。每行按不含 LF 的字节数最多 `65536`；超长、含 NUL 字节、不是合法 UTF-8 JSON 对象（空行也不例外）均返回 `INVALID_ARGUMENT`。输入末尾的单个换行只结束最后一个请求，不产生额外请求。

### 字段白名单

契约请求与旧 Worker 字段不通用：旧字段名 `query`、`intent`、`group_by`、`group_limit`、`sort`、`descending`、`include_meta`、`aggregate`、`count_only`、`rank` 在这里都不是已知字段。整行只允许下面 14 个小写字段；未知字段、大小写不符、重复 JSON 键（即使值相同）、类型不符或越界一律 `INVALID_ARGUMENT`。整个请求在连接 Everything 之前完成校验，因此非法请求即使目标实例不可用也先得到 `INVALID_ARGUMENT`，合法请求才会得到 `EVERYTHING_NOT_RUNNING`。

| 字段 | 类型与约束 | 出现位置 |
|---|---|---|
| `result` | 必填字符串，只取 `count`、`total`、`top`、`paths`、`page`、`all`、`compare`，小写精确匹配 | 全部 |
| `where` | `compare` 必填 2..8 个字符串的数组；其余 `result` 为字符串或 2..8 个字符串的数组，空字符串标量等同 `"*"`，语义与语法子集见下文 | 全部 |
| `by` | 分组维度字符串，见下文；省略不分组 | 仅 `count`、`total`、`top` |
| `n` | 必填 JSON 整数 `1..50` | 仅 `top` |
| `order` | `largest`、`smallest`、`latest`、`oldest`，默认 `largest` | 仅 `top` |
| `limit` | JSON 整数 `1..50000`，默认 `50`；`all` 时必填且无默认 | 仅 `paths`、`page`、`all` |
| `offset` | JSON 整数 `0..2147483647`，默认 `0`，且 `offset+limit<=2147483647`；`all` 禁止 `offset` | 仅 `paths`、`page` |
| `name_year` | JSON 整数 `1900..2099`，只命中该文件名年份的文件 | 全部（四选至多一） |
| `name_year_missing` | JSON 布尔 `true`，只命中文件名无年份的文件；写 `false` 拒绝 | 全部（四选至多一） |
| `name_year_in` | 数组，1..201 个互不相同的整数 `1900..2099` 或 `null` | 全部（四选至多一） |
| `name_year_not_in` | 同上；集合不含 `null` 时保留无年份文件 | 全部（四选至多一） |
| `max_bytes` | JSON 整数 `128..16777216`，省略不限 | 全部 |
| `scan_limit` | JSON 整数 `1..250000`，默认 `100000`；位置限制见下 | 按 `result` 而定 |
| `fields` | 小写、无空格的英文逗号分隔字段名字符串，1..8 个互不重复字段，严格校验见下文“列表字段（`--fields` / `fields`）”；非字符串、未知字段、空项与重复字段均拒绝 | 仅 `paths`、`page`、`all` |

- 字段放在不接受它的 `result` 上一律拒绝，即使值等于默认值：`count` 不得带 `limit`、`offset`、`n`、`order`、`fields`；`total` 不得带 `n`、`order`、`limit`、`offset`、`fields`；`top` 不得带 `limit`、`offset`、`fields`；`paths`、`page` 不得带 `by`、`n`、`order`；`all` 不得带 `by`、`n`、`order`、`offset`，且必须给 `limit`；`compare` 不得带 `by`、`n`、`order`、`limit`、`offset`、`fields`。`limit:50`、`offset:0` 也算显式给出，因此 `all` 即使写 `offset:0` 也拒绝。
- `scan_limit` 在 `total`、`top`、`compare` 以及带 `by` 的 `count`/`top` 中始终可用；在无 `by` 的 `count` 与 `paths`、`page`、`all` 中仅当同时给出某个年份字段时才可用，否则按未允许字段拒绝。
- 类型严格：数字不接受字符串、`null`、布尔、`1.0`、`1e3` 等整值浮点或负数；布尔字段不接受 `0`、`1`、`"true"`；`by`、`order`、`result`、`fields` 必须是字符串，`by`、`fields` 不接受数组或对象。`name_year_in`、`name_year_not_in` 的元素重复、空数组、超过 201 项或范围外整数均拒绝。
- 契约入口没有 `sort`、`descending`、`include_meta`、`group_limit`、`rank`：`paths`、`page`、`all` 固定按名称升序；分组结果固定按默认 `group_limit` 即 50 行截断；排序选项叫 `order`。
- `by` 取值与分组语义同下文“分组维度与缺失值”：小写、逗号分隔、无空格、无空段、无重复，从 `extension`、`directory`、`year`、`size_bucket`、`name_year` 中任取不重复组合；输出列与组键比较顺序固定为 `extension`、`directory`、`year`、`size_bucket`、`name_year`。
- 四个年份字段是顶层筛选参数，语义同下文年份过滤各章：四选至多一、仅命中文件、先取回含目录的候选再本地过滤、候选超过 `scan_limit` 返回 `SCAN_LIMIT_EXCEEDED`；它们不能写进 `where` 当查询函数（勿写 `name_year:2024`）。

### `where` 与语法子集

- `where` 为字符串或 2..8 个字符串的数组；字符串标量 `where:""` 合法且等同 `"*"`。数组项不能是空字符串。每个字符串必须非空白、合法 UTF-8、无控制字符（U+0000..U+001F 与 U+007F..U+009F）；只含 Unicode 空白（含 U+3000 与 U+FEFF）时视为空白并拒绝。
- 本地子集只检查结构：`"` 成对切换引号状态（不做反斜杠转义），引号内不再检查其余规则；引号未配对拒绝。引号外，`size:<` 与 `size:>`（`size` 大小写不敏感，且前一个字符不能是 ASCII 字母、数字、`_` 或 `:`）视作大小比较符，不算尖括号；其余 `<`、`>` 按尖括号配对，多余的 `>` 与未闭合的 `<` 均拒绝。引号外且尖括号深度为 0 的裸 `|` 拒绝，OR 必须写在 `<...>` 内。例：`size:>1kb`、`<size:>1kb|size:<1mb>` 接受，`<size:>1kb`、`ext:txt|ext:pdf`、`<ext:txt>|ext:pdf`、`<甲`、`甲>`、`"甲` 拒绝。
- 子集不校验 Everything 语义：字段名、通配符、正则等仍由目标索引解释；通过检查后原样传给 Everything。
- `result` 不是 `compare` 且 `where` 为数组时按 union 求值：逐项校验，去掉完全相同的字符串（按 UTF-8 字节比较），只剩一项就直接使用，否则合成为 `<<项1>|<项2>|...>`。结果是一次 union 查询的结果集（去重后的并集），不是各项结果之和。例如 `[S1,S2]` 等价于 `<<S1>|<S2>>`，`[S1,S1]` 等价于 `S1`。
- `result` 为 `compare` 时 `where` 必须是 2..8 项数组（标量 `where` 拒绝），每项作为独立汇总查询执行，输出为顶层 JSON 数组，长度与顺序同请求，重复项保留为独立位置；同一字符串在同行内只读取一次并复用，去重限于同一行、区分大小写、不裁剪空白，不跨行，也不构成同一时点快照。

### 结果形状

| `result` | 响应形状 | 说明 |
|---|---|---|
| `count` | JSON 整数 | 全部命中数，不受 `scan_limit` 截断；未带年份字段时含目录，带年份字段时为过滤后的文件数 |
| `count` + `by` | 分组精简对象 | `complete`、仅不完整时 `matched`/`scanned`、`group_count`、`groups_truncated`、`columns`（选中维度 + `files`）、`rows` |
| `total` | 汇总精简对象 | `complete`、仅不完整时 `matched`/`scanned`，及 `files`、`folders`、`total_size_bytes`、`unknown_size` |
| `total` + `by` | 分组精简对象 | `columns` 为选中维度 + `files`、`total_size_bytes`、`unknown_size` |
| `top` | 排名精简对象 | `complete`、仅不完整时 `matched`/`scanned`，及顶层 `paths`（排名顺序路径数组，可短于 `n`） |
| `top` + `by` | 分组精简对象 | `columns` 为选中维度 + `files`、`paths`；每行 `files` 是该组全部已扫描文件数，`paths` 是该组按 `order` 取前 `n` 条 |
| `paths` | 路径字符串数组或字段对象数组 | 无元数据，固定名称升序；省略 `fields` 时每项为路径字符串（目录命中以 `\` 结尾），给出 `fields` 后每项为只含所选键、按请求字段顺序输出的对象；带年份字段时只含文件 |
| `all` | 路径字符串数组或字段对象数组 | 完整小列表，无元数据，固定名称升序；相同条件与相同 `fields` 下与未截断的 `paths` 逐字节相同；省略 `fields` 时每项为路径字符串（目录命中以 `\` 结尾），给出后为字段对象；带年份字段时只含文件 |
| `page` | 分页对象 | `items`、`matched`、`returned`、`limit`、`offset`、`has_more`、`next_offset`；`items` 是路径字符串数组，给出 `fields` 时为字段对象数组 |
| `compare` | 汇总对象数组 | 与请求等长且同序，每项与无 `by` 的 `total` 同形，`complete` 按项独立给出 |

- 排名沿用旧聚合语义：`order` 为 `largest`/`smallest` 时排除大小未知的文件，为 `latest`/`oldest` 时排除修改时间未知的文件；未参与排名的文件仍计入组 `files`、`total_size_bytes` 或 `unknown_size`；同属性按 UTF-16 路径升序。`total` 的大小合计只含已知大小，`unknown_size` 是缺失大小的文件数。
- `page` 的 `items` 是本页路径数组，`returned` 是本页条数，`limit`、`offset` 是本次生效值，`has_more` 表示 `offset+returned < matched`，有后续时 `next_offset` 为 `offset+returned`，否则为 `null`。`matched` 是整份命中数：未带年份字段时为 Everything 命中总数且包含目录，即使 `offset` 已越过末尾仍返回真实总数；带年份字段时为本地过滤后的文件总数。空页返回 `items:[]`、`returned:0`、`has_more:false`、`next_offset:null`。
- 与旧入口对应：`count` 对应 `--intent count`/`--count-only`；带 `by` 的 `count` 对应 `--intent groups`；`total` 对应 `--intent summary`；带 `by` 的 `total` 对应 `--intent sizes`；`top` 对应 `--intent top`；带 `by` 的 `top` 对应引导 Worker 的 `intent=top_each`（默认模式旧 Worker 为带 `group_by` 的 `top`）；`paths` 对应 `--intent paths`；`all` 一次返回完整的路径清单；`page` 对应 `--intent paths --include-meta` 加整份命中数 `matched`；`compare` 对应引导模式下数组 `query` 的 `summary`。

### 完整性与限制

- 未带年份字段时：`count`、`paths`、`page` 直接计数或分页全部命中。`total`、`top` 与分组结果仍是聚合语义：一次按 Path 升序最多取 `scan_limit` 项，`matched`、`scanned` 均含目录，仅 `matched==scanned` 时 `complete=true`；`complete=false` 时汇总、分组和排名都只描述已取回子集，且 `matched`、`scanned` 只在这种情况下出现。`group_count` 是扫描范围内全部不同组数；`groups_truncated` 只说明 `rows` 被 50 行默认上限截断，与 `complete` 无关；`paths` 短于 `n` 不表示扫描不完整。
- 带年份字段时：先完整取回含目录的候选并本地过滤；候选总数超过 `scan_limit` 直接返回 `SCAN_LIMIT_EXCEEDED`（`error.exit=3`），不输出任何部分结果；未超限时过滤后的集合完整，`complete=true`，目录永不命中，统计、分组与排名只描述过滤后的文件。
- 从正式版 `0.9.0` 起，可用 `all` 在一次检索中取得完整清单。无年份条件时，`limit` 计入目录。有年份条件时先按 `scan_limit` 检查全部候选（含目录），`limit` 只计过滤后命中的文件。多次请求间索引仍可能变化。0.7.0 可使用 `page` 核对清单。
- 能力边界同旧入口：仅 Windows x64 + 运行中的 Everything 1.5 指定实例、只读取该实例当前索引、不递归磁盘、不搜内容、无快照。分组显示行数无法在契约入口调整（固定 50），`top` 最多 50 条，单页 `limit` 最多 50000，`scan_limit` 最高 250000；需要更多分组行时可通过旧入口设置 group_limit（至多 1000），仍有截断时须说明。

### 错误

| 情况 | `error.code` | `error.exit` |
|---|---|---|
| 启动选项组合不合法；行超 65536 字节、含 NUL、非法 UTF-8 JSON；字段、类型、范围、重复键、`fields` 非法、`where` 空白或语法子集不通过；字段不在该 `result` 允许范围 | `INVALID_ARGUMENT` | `3` |
| 指定实例不可用 | `EVERYTHING_NOT_RUNNING` | `8` |
| 年份过滤前候选超过 `scan_limit` | `SCAN_LIMIT_EXCEEDED` | `3` |
| `all` 的命中数超过 `limit`（`message` 为 `"matched count exceeds limit"`） | `RESULT_LIMIT_EXCEEDED` | `3` |
| 成功响应超过 `max_bytes` | `OUTPUT_LIMIT` | `3` |
| 内存或 IPC 失败（如 `OUT_OF_MEMORY`、`EVERYTHING_IPC_ERROR`） | 对应错误码 | `7` |

错误对象为 `{"error":{"code":"...","message":"...","exit":N}}`，`message` 以实际返回为准。`INVALID_ARGUMENT` 校验先于连接；`OUTPUT_LIMIT`、`SCAN_LIMIT_EXCEEDED` 与 `RESULT_LIMIT_EXCEEDED` 都不输出部分结果，Worker 输出该行错误后继续处理后续行。`max_bytes` 只限制成功 JSON 加末尾 LF 的 UTF-8 字节数，不中止校验、扫描或过滤，错误响应不受它约束；`all` 依次先判 `scan_limit`、再判结果数 `limit`、最后判 `max_bytes`。

PowerShell 7 的完整输入示例见[查询速查](../pathlilt/references/queries.md)。

## 命令与参数

~~~text
pathlilt.exe [--instance NAME] --query TEXT [年份过滤] [--max-bytes N] [--sort name|path|size|extension|modified|created] [--descending] [--limit 1..50000] [--offset 0..2147483647] [--include-meta] [--count-only] [--fields LIST]
pathlilt.exe [--instance NAME] --query TEXT --aggregate [年份过滤] [--max-bytes N] [--group-by DIMS] [--rank largest|smallest|latest|oldest --top 1..50] [--group-limit 1..1000] [--scan-limit 1..250000]
pathlilt.exe [--instance NAME] --query TEXT --intent INTENT [年份过滤] [--max-bytes N] [该 intent 允许的参数]
pathlilt.exe [--instance NAME] --worker [--normalize] [--guided]
pathlilt.exe [--instance NAME] --worker --contract
pathlilt.exe [--instance NAME] --doctor
pathlilt.exe --help | --version

年份过滤: --name-year N (1900..2099) | --name-year-missing | --name-year-in LIST | --name-year-not-in LIST
年份集合 LIST: 逗号分隔的年份 1900..2099 或 missing，1..201 项且不可重复；不允许空格、前导零或空项
字段列表 LIST: 逗号分隔的小写字段名，1..8 个互不重复字段，顺序即输出键顺序
非聚合查询仅在启用年份过滤时可额外使用 --scan-limit 1..250000
~~~

`--help` 和 `--version` 均单独使用。`--instance NAME` 只能用于启动，省略时连接默认实例；指定实例不可用时返回 `EVERYTHING_NOT_RUNNING`、`error.exit` 为 `8`，不回退默认实例。`--worker` 启动命令行只接受可选的 `--instance NAME`、`--normalize`、`--guided` 与 `--contract`，因此可用 `--worker --guided`、`--instance NAME --worker --normalize`、`--instance NAME --worker --normalize --guided` 或 `--instance NAME --worker --contract` 等顺序组合；`--contract` 不能与 `--normalize`、`--guided` 同用。`--normalize` 与 `--guided` 都不能单独使用，也不能与 `--query`、`--intent`、`--include-meta` 等其他查询选项同用。`--fields LIST` 只用于列表请求（见“列表字段”），`--doctor` 仅可另加 `--instance NAME`（见“连接检查”）。所有查询模式均支持输出上限：CLI 用 `--max-bytes N`，Worker 在每个 JSONL 请求用 `max_bytes`，范围为整数 `128..16777216`，详见下文“错误与输出上限”。未启用年份过滤的普通搜索默认可命中目录；只查文件时可使用 `file:` 修饰符，如 `'file: ext:log'`。启用任一年份过滤后只命中文件。

### 连接检查（`--doctor`）

`pathlilt.exe [--instance NAME] --doctor` 只用于确认连接与搜索通路可用：内部按计数查询走一遍正常的 IPC、viewport 与重试路径，但不请求任何结果属性，也不输出命中数、实例名或本地路径。它只接受可选的 `--instance NAME`；出现 `--query`、`--fields`、`--max-bytes`、`--worker`、`--normalize`、`--guided`、`--contract`、聚合、排序、分页或年份过滤等其他选项，或重复选项，均返回单行 `INVALID_ARGUMENT`、退出码 `3`。

成功时退出码为 `0`，输出一行 `{"ok":true,"instance":"default","search":true}`；指定 `--instance NAME` 时 `instance` 为 `"named"`，不打印实例名本身。失败时输出标准错误对象，进程退出码为 `3`，其 `message` 与 `error.exit` 以实际返回为准，例如目标实例不可用时为 `EVERYTHING_NOT_RUNNING`、`error.exit` 为 `8`。`--doctor` 不适用 `max_bytes`，也不接受 `--max-bytes`。

```powershell
& $exe --doctor
& $exe --instance 'WorkIndex' --doctor
```

### 旧接口（保留）

- `--instance NAME` 可选，只可在启动时指定。省略时连接默认实例。指定后只连接该实例，目标不可用时返回 `EVERYTHING_NOT_RUNNING`、`exit` 为 8，严禁回退到默认实例。
- `--query TEXT` 必填，不得为空白或包含控制字符。文本交给 Everything 作为原生表达式，其语法与匹配语义由目标索引解释，PathLilt 不声称预先验证表达式语法。
- `--sort` 取 `name`、`path`、`size`、`extension`、`modified`、`created`，默认 `name`。默认升序，`--descending` 改为降序。
- `--limit` 为 `1..50000` 的整数，默认 `50`。`--offset` 为零基整数 `0..2147483647`，默认 `0`。有效 `offset + limit <= 2147483647`。
- `--fields LIST` 按指定顺序选择列表属性，默认只返回路径。字段定义见下文“列表字段”。
- `--include-meta` 返回分页元数据。`--count-only` 只返回匹配总数。`--count-only` 与显式给出的 `--limit`、`--offset`、`--include-meta` 互斥，给出默认值也拒绝。`--sort`、`--descending` 不在互斥项内。

### 旧聚合模式（保留）

CLI 使用无值的 `--aggregate` 开关。Worker 请求必须显式提供 JSON 布尔字段 `"aggregate":true`，仅写聚合专用参数不算启用聚合。`--query`、`--instance` 及其连接语义不变，聚合对原生 `--query` 的命中项进行统计。

聚合专用参数如下。除启用年份过滤时 `scan_limit` 也可用于非聚合查询外，其余参数只可在聚合模式下使用。

| CLI 参数 | JSONL 字段 | 类型、范围与默认值 | 语义 |
|---|---|---|---|
| `--group-by DIMS` | `group_by` | 逗号分隔、无空格的小写字符串。省略时不分组 | 从 `extension`、`directory`、`year`、`size_bucket`、`name_year` 中取任意不重复组合 |
| `--rank RANK` | `rank` | `largest`、`smallest`、`latest`、`oldest`，默认 `largest` | 仅可与显式 `top` 一起使用 |
| `--top N` | `top` | 整数 `1..50`。省略时为默认值 `0`，表示未指定 | 分组时是每组 Top N，不分组时是全局 Top N |
| `--group-limit N` | `group_limit` | 整数 `1..1000`，默认 `50` | 仅分组聚合可用，只截断 `groups` 显示 |
| `--scan-limit N` | `scan_limit` | 整数 `1..250000`，默认 `100000` | 限制聚合一次取回的命中项数量；年份过滤下为过滤前候选硬上限 |

启用聚合后，旧查询参数中的 `limit`、`offset`、`sort`、`descending`、`count_only`、`include_meta` 任意一个显式出现都与 `aggregate:true` 互斥，即使显式值等于默认值或为 `false` 也拒绝。CLI 对应 `--limit`、`--offset`、`--sort`、`--descending`、`--count-only`、`--include-meta`。`rank` 缺少显式 `top`、非分组请求给出 `group_limit` 均属于非法请求。非聚合请求不得给出 `group_by`、`rank`、`top`、`group_limit`；未启用年份过滤时也不得给出 `scan_limit`，启用年份过滤的非聚合请求仅可额外使用 `scan_limit`。旧请求可省略 `intent`，未启用年份过滤时字段与响应均不改。

### Intent 路由

`--intent INTENT` 与 JSONL `intent` 可选，值必须是下列小写字符串之一，大小写不符即拒绝。`query` 始终必填。**默认严格校验下，出现 `intent` 时，除 `query`、`intent`、`max_bytes`、年份过滤字段（及仅用于启动的 `--instance`）外，只允许出现下表列出的该 intent 参数。** 显式 `aggregate`、`count_only`、`sort`、`descending` 以及任何未列参数都会被拒绝，即使值为 `false` 或与默认值相同。仅 RC6 的 `--worker --normalize` 会按下文“RC6 可选 Worker 归一化”对显式 `count`、`summary`、`groups`、`sizes`、`top` 忽略布尔 `include_meta:false`；默认 Worker、CLI、规范 Schema 和其他冲突不变。`--worker --guided` 下的差异见下文“RC7 引导模式（Worker 专用）”：显式 `top` 禁止 `group_by`，新增必填 `group_by` 的 `top_each`，显式 `summary` 的 `query` 可为 2..8 个字符串组成的数组。所有 `intent` 都可与四种年份过滤字段组合；`count`、`paths`、`latest`、`largest` 这四种非聚合 intent 在启用年份过滤时额外允许 `scan_limit`。

| `intent` | 除上述公共项外允许的参数 | 行为与响应 |
|---|---|---|
| `count` | 无；启用年份过滤时另可 `scan_limit` | 等同旧 `count_only`，返回整数 |
| `paths` | `limit`、`offset`、`include_meta`、`fields`；启用年份过滤时另可 `scan_limit` | 旧路径查询，默认 `sort=name`、升序、`limit=50`、`offset=0`；`include_meta` 返回旧分页对象 |
| `latest` | `limit`、`offset`、`include_meta`、`fields`；启用年份过滤时另可 `scan_limit` | 固定按 `modified` 降序的旧路径查询，未给 `limit` 时为 `5` |
| `largest` | `limit`、`offset`、`include_meta`、`fields`；启用年份过滤时另可 `scan_limit` | 固定按 `size` 降序的旧路径查询，未给 `limit` 时为 `5` |
| `summary` | `scan_limit` | 聚合扫描汇总，返回精简格式；默认 `query` 为字符串，`--guided` 下可为 2..8 个字符串的数组 |
| `groups` | 必填 `group_by`；可选 `group_limit`、`scan_limit` | 原分组聚合，返回精简行数组 |
| `sizes` | 必填 `group_by`；可选 `group_limit`、`scan_limit` | 原分组聚合，返回含大小统计的精简行数组 |
| `top` | 必填 `top`；可选 `rank`、`group_by`、`scan_limit`，分组时另可 `group_limit` | 原排名聚合，返回精简格式；`group_limit` 仅在同时给出 `group_by` 时允许；`--guided` 下禁止 `group_by`，各组排名改用 `top_each` |

除 `latest`、`largest` 的默认 `limit=5` 外，所有范围和默认值沿用旧接口：`limit` 为 `1..50000`、`offset` 为 `0..2147483647` 且 `offset + limit <= 2147483647`，`top` 为 `1..50`，`rank` 默认 `largest`，`group_limit` 默认 `50`，`scan_limit` 默认 `100000`。JSONL 字段名带下划线，CLI 对应参数带连字符，例如 `group_by` 对应 `--group-by`。引导模式新增的 `top_each` 仅接受“RC7 引导模式（Worker 专用）”列出的参数。

### 分组维度与 Top 行保留

- `name_year` 是第五个分组维度，可与既有维度组成任意不重复组合。完整 `--aggregate`（Worker 为 `"aggregate":true`）与精简 `intent` 的 `groups`、`sizes` 及分组 `top`（默认模式带 `group_by` 的 `top`，或引导模式的 `top_each`）都支持该维度。固定维度顺序为 `extension`、`directory`、`year`、`size_bucket`、`name_year`，分组排序规则不变。
- `year` 表示运行环境本地时区的文件修改年份。`name_year` 只从文件名本体（去掉最后一个扩展名并排除父目录）取值，与修改时间无关。未命中时对外为 `null`，内部以无符号 `0` 保存，因此按该维度升序比较时排在命中年份之前。原生枚举为 `GROUP_NAME_YEAR = 16`，聚合行对应 `AggRow.name_year`。详细定义与示例见下文“分组维度与缺失值”。
- 分组聚合按组累加，仅在请求 `top`（含引导模式的 `top_each`）时保留该组排名所需候选；无分组 `top` 限量保留最佳 N 个内部候选行。这些内部处理不减少 SDK 读取的命中项，也不改变 `scan_limit`、缺失属性排除规则、平局规则、分组排序或最终排名语义。

## RC2 年份过滤

`0.6.0-rc.2` 在 CLI、JSONL Worker、旧查询、旧 `--aggregate` 和所有 `intent` 上统一新增文件名年份过滤。`query` 仍必填，不能用年份过滤替代。

| 用途 | CLI | JSONL 顶层字段 | 类型与取值 |
|---|---|---|---|
| 指定文件名年份 | `--name-year N` | `name_year` | JSON 整数或 CLI 十进制整数 `1900..2099` |
| 指定文件名无年份 | `--name-year-missing` | `name_year_missing` | JSON 布尔值只允许 `true`；`false`、数字、字符串和 `null` 均拒绝 |

两项过滤互斥，同时给出或重复给出同一项都会被拒绝。省略两项即不启用过滤，原接口行为完全不变。JSONL 中顶层整数字段 `name_year` 是年份过滤器，与 `group_by` 字符串中的同名分组维度作用不同，二者可以同时使用。

原生请求结构约定：`Request` 新增 `uint32_t name_year`（`0` 表示未设置）和 `bool name_year_missing`。JSON/CLI 的 `name_year` 只接受 `1900..2099`，内部未命中使用 `0`。年份解析复用 `row.c` 的 `derive_name_year(const wchar_t *path, size_t length)`，RC2 将其改为非 `static` 函数，使过滤路径与 `name_year` 分组维度共用同一判定规则。

- **仅文件命中**：启用任一过滤器时，目录永远不会命中过滤结果；未启用过滤的请求仍按 Everything 原查询返回目录。
- **判定规则**：只看去掉最后一个扩展名后的文件名本体，排除父目录；取文件名本体中第一个长度恰为 4、前后不是数字且数值在 `1900..2099` 的连续 ASCII 数字串。`name_year_missing` 只命中该函数返回未命中的文件。
- **处理顺序**：Everything 原生查询表达式与排序不改。PathLilt 先按该排序完整取得全部候选（候选包含目录），再在本地执行年份过滤，最后对过滤后的文件执行 `offset`/`limit` 分页、`count_only` 计数、聚合或排名。分页、计数、聚合和排名都不会把目录或其他年份计入。
- **`scan_limit`**：年份过滤下默认 `100000`，可显式设 `1..250000`；上限按过滤前的候选总数判断，包含随后会被排除的目录。非聚合查询仅在启用年份过滤时允许 `scan_limit`（CLI 为 `--scan-limit`）；未启用年份过滤的非聚合查询仍拒绝该参数。聚合查询原本就可设 `scan_limit`。
- **fail closed**：过滤前候选总数超过 `scan_limit` 时，请求以 `SCAN_LIMIT_EXCEEDED` 失败，`error.exit` 和 CLI 退出码均为 `3`，Worker 输出该行错误后继续处理后续行，不会返回截断或部分结果。这与未启用年份过滤的聚合在扫描不足时返回 `complete:false` 的旧语义不同。
- **兼容性**：年份过滤可与全部旧接口和全部 `intent` 组合，不改变各接口自己的必填参数或输出形态；未启用年份过滤的所有请求参数、结果和报错行为保持不变。

## RC3 年份集合过滤

`0.6.0-rc.3` 在 CLI、JSONL Worker、旧查询、旧 `--aggregate` 和所有 `intent` 上新增两种顶层集合过滤器。`query` 仍必填，不能用年份集合过滤替代。

| 用途 | CLI | JSONL 顶层字段 | 类型与取值 |
|---|---|---|---|
| 指定文件名年份或无年份集合 | `--name-year-in LIST` | `name_year_in` | 数组，含 `1..201` 个互不相同的整数 `1900..2099` 或 `null`（表示无年份） |
| 排除文件名年份或无年份集合 | `--name-year-not-in LIST` | `name_year_not_in` | 同样为 `1..201` 个互不相同的整数 `1900..2099` 或 `null` |

- **包含与排除**：`name_year_in` 只命中文件名年份在集合中的文件。`name_year_not_in` 排除集合中的文件，其他年份默认保留；无年份文件默认保留，只有排除数组包含 `null` 时才排除无年份文件。例如 `name_year_not_in:[2024,2026]` 保留无年份文件，`[2024,null]` 同时排除 `2024` 与无年份文件。
- **数组约束**：数组必须包含 `1..201` 个互不相同的元素，每个元素只能是整数 `1900..2099`（含端点）或 JSON `null`。空数组、超过 201 项、重复年份、重复 `null`、范围外整数、布尔值、字符串、浮点数及其他类型均拒绝。`null` 只表示文件名未解析出年份。
- **CLI 约束**：`LIST` 是逗号分隔的年份或小写 `missing`，其中 `missing` 映射为 JSON `null`。列表须含 `1..201` 个互不相同的项，不允许空格、前导零或空项（包括首尾逗号和连续逗号）；例如 `--name-year-in 2023,2025,missing` 或 `--name-year-not-in 2024,2026`。CLI 将列表转换为数组后复用同一套数组校验。
- **互斥与兼容**：`name_year`、`name_year_missing`、`name_year_in`、`name_year_not_in` 四者至多给出一项，同时给出或重复给出同一项均拒绝。四种过滤器都只能作为顶层字段，并可与全部旧接口、聚合和 `intent` 组合；省略全部年份过滤器时，旧行为不变。
- **处理顺序与上限**：RC3 集合过滤复用 RC2 年份过滤路径，只匹配文件，并在 `offset`/`limit` 分页、`count_only` 计数、聚合或排名之前完成过滤。`scan_limit` 仍按过滤前的候选总数判断并包含目录，超过上限返回 `SCAN_LIMIT_EXCEEDED`（退出码 `3`），不返回部分结果。成功时，分页、计数、聚合与排名都只描述过滤后的文件集合。

## RC5 版本更新

`0.6.0-rc.5` 更新对外版本字符串，原生协议与 `0.6.0-rc.3` 完全一致。CLI 参数、JSONL Worker 字段、请求校验、年份过滤、输出结构、错误码与退出码均不变，现有 RC3、RC4 调用无需调整。上方 RC3 年份集合过滤说明作为 RC3 变更历史保留，并继续适用于 RC5。

## RC6 可选 Worker 归一化

`0.6.0-rc.6` 新增仅用于 JSONL Worker 的启动选项 `--normalize`，可与 `--instance NAME` 同用。它只影响传入 Worker 的单行请求归一化，不增加或修改 CLI 查询参数、JSONL 请求字段、响应字段或规范 `request.schema.json`。省略 `--normalize` 的 `--worker` 仍是严格的默认模式，RC3、RC4、RC5 请求和报错不变。

| 请求条件 | 默认 `--worker` | `--worker --normalize` |
|---|---|---|
| 显式 `intent` 为 `count`、`summary`、`groups`、`sizes` 或 `top`，且 `include_meta` 是布尔值 `false` | 拒绝 | 忽略该字段，结果等同请求中未写 `include_meta` |
| 上述五种 `intent`，`include_meta` 是 `true` | 拒绝 | 仍拒绝 |
| 上述五种 `intent`，`include_meta` 是 `0`、`1`、`"false"`、`null`、数组或对象 | 拒绝 | 仍拒绝 |
| 上述五种 `intent` 同时带其他不允许的字段、缺少必填参数或参数越界 | 拒绝 | 仍拒绝，忽略 `include_meta:false` 不跳过其他校验 |
| 显式 `intent` 为 `paths`、`latest` 或 `largest` | `include_meta` 可选布尔值；`false` 返回路径数组，`true` 返回分页对象 | 沿用原语义，不视为归一化冲突 |
| 未给 `intent` 的旧请求，如 `aggregate:true` 或 `count_only:true` 与 `include_meta:false` 同用 | 按旧规则拒绝 | 仍拒绝 |

归一化只删除显式五种 `intent` 下值为 `false` 的 `include_meta`，不会把 `include_meta:false` 当作开启元数据，也不会放宽 `aggregate`、`count_only`、`sort`、`descending`、必填 `group_by`/`top`、额外未知字段或 `max_bytes` 等边界。`--normalize` 是 Worker 进程的启动模式，不是请求字段，也不能出现在普通 `--query` CLI 或规范 Schema 中；严格模式仍拒绝上表所有原本冲突的请求。

~~~powershell
# 默认严格 Worker：以下请求会被拒绝
& $exe --worker
# 兼容模式：可与 --instance 组合，仍只按严格规则校验其余字段
& $exe --instance 'WorkIndex' --worker --normalize
& $exe --worker --normalize
~~~

向 `--worker --normalize` 输入的下列各行均合法，输出与删除各自 `include_meta:false` 后完全相同；同一行中的其他非法字段仍按严格规则报错。默认 Worker 会拒绝这些行：

~~~json
{"query":"file: ext:log","intent":"count","include_meta":false}
{"query":"file: ext:log","intent":"summary","scan_limit":50000,"include_meta":false}
{"query":"file: ext:log","intent":"groups","group_by":"extension","include_meta":false}
{"query":"file: ext:log","intent":"sizes","group_by":"directory","include_meta":false}
{"query":"file: ext:log","intent":"top","top":3,"rank":"latest","include_meta":false}
~~~

边界示例：`{"query":"file: ext:log","intent":"count","include_meta":true}`、`{"query":"file: ext:log","intent":"count","include_meta":0}`、`{"query":"file: ext:log","intent":"count","include_meta":false,"limit":50}` 以及 `{"query":"file: ext:log","aggregate":true,"include_meta":false}` 在归一化 Worker 中仍全部返回 `INVALID_ARGUMENT`。`paths`、`latest`、`largest` 的 `include_meta:false` 原本就合法，输出路径数组；只有五种原本不接收 `include_meta` 的显式 intent 使用此归一化例外。

## RC7 引导模式（Worker 专用）

`0.6.0-rc.7` 仅新增 Worker 启动选项 `--guided`，可与 `--instance NAME`、`--normalize` 同用。`--guided` 必须与 `--worker` 同用，不能用于普通 `--query` CLI，也不是 JSONL 请求字段。省略 `--guided` 时，默认 Worker、旧请求、`--normalize` 与规范 `request.schema.json` 均保持原行为；引导模式只改变下列显式 `intent` 请求，旧式无 `intent` 请求与其他 `intent` 不变。

| 引导模式下的显式 `intent` | 规则 | 响应 |
|---|---|---|
| `top` | 必填 `top`；可选 `rank`、`scan_limit`；禁止 `group_by`，因而也不接受 `group_limit` | 整体 Top N，返回无分组精简对象与顶层 `paths` |
| `top_each` | 必填 `group_by` 与 `top`；可选 `rank`、`group_limit`、`scan_limit` | 每组分别 Top N，返回分组精简对象 |
| `summary` | `query` 可为单个字符串，或 2..8 个字符串组成的数组；可选 `scan_limit` | 单字符串响应不变；数组按请求顺序返回 JSON 数组 |

引导模式下，`max_bytes` 与四选至多一的年份过滤字段仍对所有 intent 通用。与 `--normalize` 同用时，显式 `count`、`summary`、`groups`、`sizes`、`top`、`top_each` 的布尔 `include_meta:false` 按 `top` 的既有例外忽略；`include_meta:true`、非布尔值和其他未列字段仍拒绝。默认 Worker 仍拒绝 `top_each` 与数组 `query`。

### 整体 `top` 与每组 `top_each`

- 整体排名只用 `intent:"top"`。引导模式下携带 `group_by` 返回 `INVALID_ARGUMENT`；`group_limit` 依赖 `group_by`，同样拒绝。
- 每组分别排名只用 `intent:"top_each"`，且必须给出 `group_by`；缺少 `group_by` 或 `top` 均返回 `INVALID_ARGUMENT`。`top_each` 沿用 `top` 的其他规则：`top` 为 `1..50`；`rank` 默认 `largest`，可取 `largest`、`smallest`、`latest`、`oldest`；`group_limit` 为 `1..1000`、默认 `50`；`scan_limit` 为 `1..250000`、默认 `100000`。响应与分组 `top` 相同：列为所选维度、`files`、`paths`，每行 `files` 是该组全部已扫描文件数，`paths` 是该组按排名取前 N 条的路径数组。
- 缺失排名属性的文件不参与对应排名，但仍计入组 `files`；大小排名与时间排名的排除规则、同属性按 UTF-16 路径升序的平局规则、组按 `files` 降序再按固定维度升序的展示规则、`group_count`、`groups_truncated` 与 `complete` 语义均与 `top` 和分组聚合相同。
- 计数与字节的用途不同：`count` 只给总命中数；`summary` 给总份数、目录数与总字节；`groups` 只按组给文件数 `files`；`sizes` 按组同时给 `files`、`total_size_bytes`、`unknown_size`；`top` 与 `top_each` 给排名路径，不提供组内总字节。

### 数组 `summary`

- 仅引导模式下、显式 `intent:"summary"` 的 `query` 可为字符串数组，长度 `2..8`；空数组、1 项、超过 8 项、非字符串元素或空白、控制字符均返回 `INVALID_ARGUMENT`。其他 intent 与默认 Worker 仍只接受字符串 `query`。
- 数组元素分别作为独立查询执行；`scan_limit`、`max_bytes`、年份过滤字段以及 `--normalize` 的 `include_meta:false` 例外对该行所有查询共用，仍须满足原有类型、范围与互斥规则。
- 响应为顶层 JSON 数组，元素与请求 `query` 数组等长且顺序一致；每项与单查询 `summary` 同形：始终含 `complete`，`complete=false` 时另含 `matched`、`scanned`，并含 `files`、`folders`、`total_size_bytes`、`unknown_size`。
- 同一行内完全相同的查询字符串只读取一次，并在对应位置复用同一结果；只按字符串精确相等合并，区分大小写，不裁剪空白，也不合并语义相近的不同表达式。去重限于同一行，不跨行缓存；每个唯一查询读取执行时的当前索引，数组内各查询不构成同一时点的快照。
- `max_bytes` 约束整条成功响应（JSON 数组整体加末尾 LF 的 UTF-8 字节），不按单项计算。任一查询失败时，该行只返回一个错误对象，不输出部分数组；Worker 继续处理后续行。

以下请求以 `pathlilt.exe --instance NAME --worker --normalize --guided` 启动后逐行发送，目录与标签为示意：

~~~jsonl
{"query":"file: \"D:\\Docs\\\" ext:log","intent":"top","top":3,"rank":"largest"}
{"query":"file: \"D:\\Docs\\\" ext:log","intent":"top_each","group_by":"directory","top":2,"rank":"largest"}
{"query":["file: \"D:\\Docs\\\" 华东","file: \"D:\\Docs\\\" 华南","file: \"D:\\Docs\\\" 华东"],"intent":"summary","max_bytes":16384}
~~~

第一行返回整体前三名的 `paths`，不能带 `group_by`。第二行按目录分别返回每组大小最大的两条路径。第三行比较华东、华南的地区汇总：返回 3 项，第 3 项与第 1 项相同，因为同一行中查询字符串完全相同而只读取一次；整行共用 `max_bytes` 与其余字段。地区标签不一定对应目录，只有确认地区与目录一一对应时才按 `directory` 分组；否则按实际地区条件分别写入 `query` 数组，并逐项核对 `complete`。以下为数组 `summary` 的字段形状示意，不是实机结果：

~~~json
[{"complete":true,"files":3,"folders":0,"total_size_bytes":1536,"unknown_size":0},{"complete":false,"matched":120,"scanned":50,"files":49,"folders":1,"total_size_bytes":40960,"unknown_size":2}]
~~~

## PowerShell 7 示例

在仓库根目录完成构建与打包后运行，打包产物位于 `.\outputs\pathlilt\bin\pathlilt.exe`；安装、依赖与状态说明见根 [README.md](../README.md)，协议细节见 [协议速查](../pathlilt/references/queries.md)。以下命令只读取当前 Everything 索引，不附带实测结果：

~~~powershell
$exe = (Resolve-Path .\outputs\pathlilt\bin\pathlilt.exe).Path
& $exe --query 'file: ext:log' --aggregate --scan-limit 50000 | ConvertFrom-Json
# name_year 与旧维度组合，完整聚合和精简输出均支持
& $exe --query 'file: ext:pdf' --aggregate --group-by 'name_year,extension' --scan-limit 50000 | ConvertFrom-Json
& $exe --query 'file: ext:pdf' --intent groups --group-by 'name_year,year' --scan-limit 50000 | ConvertFrom-Json
& $exe --query 'file: ext:log' --intent latest | ConvertFrom-Json
& $exe --query 'file: ext:log' --intent sizes --group-by 'size_bucket,year' --scan-limit 50000 --max-bytes 65536 | ConvertFrom-Json
& $exe --query 'file: ext:log' --intent top --rank latest --group-by 'year' --top 3 --group-limit 10 | ConvertFrom-Json

# RC2 年份过滤：仅文件命中，可与旧接口、聚合和 intent 组合
& $exe --query 'ext:pdf' --name-year 2024 --limit 20 --include-meta | ConvertFrom-Json
& $exe --query 'ext:pdf' --name-year-missing --count-only --scan-limit 50000 | ConvertFrom-Json
& $exe --query 'ext:pdf' --name-year 2024 --aggregate --group-by 'extension' --scan-limit 50000 | ConvertFrom-Json
& $exe --query 'ext:pdf' --name-year 2024 --intent sizes --group-by 'name_year,extension' --scan-limit 50000 | ConvertFrom-Json

# RC3 年份集合过滤：先过滤，再分页、计数或聚合
& $exe --query 'ext:pdf' --name-year-in 2023,2025,missing --limit 20 --include-meta | ConvertFrom-Json
& $exe --query 'ext:pdf' --name-year-not-in 2024,2026 --count-only --scan-limit 50000 | ConvertFrom-Json
& $exe --query 'ext:pdf' --name-year-in 2023,2025,missing --aggregate --group-by 'extension' --scan-limit 50000 | ConvertFrom-Json

# RC7 引导 Worker：整体 top、每组 top_each 与一次比较多个地区汇总
$guidedRequests = @'
{"query":"file: \"D:\\Docs\\\" ext:log","intent":"top","top":3,"rank":"largest"}
{"query":"file: \"D:\\Docs\\\" ext:log","intent":"top_each","group_by":"directory","top":2,"rank":"largest"}
{"query":["file: \"D:\\Docs\\\" 华东","file: \"D:\\Docs\\\" 华南"],"intent":"summary","max_bytes":16384}
'@
$guidedRequests | & $exe --instance 'WorkIndex' --worker --normalize --guided
~~~

Windows PowerShell 5.1 读取含非 ASCII 字符的输出时应显式按 UTF-8 解码。发送含非 ASCII 字符的请求时，不要把文本经 PowerShell 5.1 管道直接送给 worker，应向其标准输入写入 UTF-8 字节流。

## JSONL worker

worker 的标准输入是 UTF-8 JSONL，每行一个 JSON 请求对象。标准输出也是 UTF-8，每行直接返回一个与命令行相同结构的结果，不加外层包装。某行出错时返回该行错误对象，随后继续处理下一行。

请求只允许以下小写字段，严格区分类型。字符串不代替布尔值或数字，整数不接受浮点数或字符串，也不接受 `null`（集合数组中的 `null` 除外）。默认模式下，未给 `intent` 时按下表旧规则校验；给出 `intent` 时只允许上文 Intent 路由矩阵中该 intent 的字段。仅以 `--worker --normalize` 启动时，显式 `count`、`summary`、`groups`、`sizes`、`top`（及引导模式下的 `top_each`）的布尔 `include_meta:false` 会被忽略，其余校验完全相同。以 `--worker --guided` 启动时另按“RC7 引导模式（Worker 专用）”允许 `top_each`、禁止 `top` 的 `group_by`，并允许显式 `summary` 的 `query` 数组；默认 `--worker` 不接受这些形态。`name_year`、`name_year_missing` 是 RC2 年份过滤字段，`name_year_in`、`name_year_not_in` 是 RC3 年份集合过滤字段；四种字段均由两种请求模式共同接受。

| 字段 | 类型与约束 |
|---|---|
| `query` | 必填字符串，非空白、无控制字符，语义同上；仅 `--guided` 的显式 `summary` 可为 2..8 个此类字符串的数组 |
| `fields` | 可选小写、无空格的英文逗号分隔字段名字符串，1..8 个互不重复字段，顺序即输出键顺序。仅列表请求接受：无 `intent` 且未启用 `count_only`/`aggregate` 的旧请求，或 `intent` 为 `paths`、`latest`、`largest`；计数、聚合、分组、排名与其他 `intent` 均拒绝。详见下文“列表字段（`--fields` / `fields`）” |
| `name_year` | 可选 RC2 年份过滤器。JSON 整数 `1900..2099`，只命中指定文件名年份的文件；与其余三种年份过滤字段互斥 |
| `name_year_missing` | 可选 RC2 年份过滤器。JSON 布尔值只允许 `true`，只命中文件名未解析出年份的文件；与其余三种年份过滤字段互斥 |
| `name_year_in` | 可选 RC3 年份集合过滤器。JSON 数组，含 `1..201` 个互不相同的整数 `1900..2099` 或 `null`；只命中集合中的文件名年份或无年份文件。与其余三种年份过滤字段互斥 |
| `name_year_not_in` | 可选 RC3 年份集合过滤器。JSON 数组，含 `1..201` 个互不相同的整数 `1900..2099` 或 `null`；排除集合中的年份，默认保留无年份文件，数组含 `null` 时才排除无年份文件。与其余三种年份过滤字段互斥 |
| `sort` | 可选字符串，取值同 `--sort`，默认 `"name"` |
| `descending` | 可选布尔值，默认 `false` |
| `limit` | 可选 JSON 整数 `1..50000`，默认 `50` |
| `offset` | 可选 JSON 整数 `0..2147483647`，默认 `0`，有效和不超过 `2147483647` |
| `include_meta` | 可选布尔值，默认 `false`。五种汇总/计数类显式 intent 默认拒绝该字段；仅 `--worker --normalize` 忽略布尔 `false`，不忽略 `true` 或其他类型。引导模式下 `top_each` 与 `top` 同规则 |
| `count_only` | 可选布尔值，默认 `false`。为 `true` 时与显式 `limit`、`offset`、`include_meta` 互斥，即使后者的值是默认值或 `false` |
| `aggregate` | 聚合时必填 JSON 布尔 `true`。省略时沿用原接口，此时不得携带 `group_by`、`rank`、`top`、`group_limit`；`scan_limit` 仅在同时启用 RC2 年份过滤时可用。字符串 `"true"`、数字 `1` 和 `null` 均不是 `true` |
| `group_by` | 仅聚合可用。逗号分隔、无空格的小写字符串，取 `extension`、`directory`、`year`、`size_bucket`、`name_year` 的任意不重复组合。省略时不分组 |
| `rank` | 仅聚合且显式提供 `top` 时可用。取值 `largest`、`smallest`、`latest`、`oldest`，默认 `largest` |
| `top` | 仅聚合可用。JSON 整数 `1..50`。省略时为默认值 `0`，表示未指定。分组时每组 Top N，不分组时全局 Top N |
| `group_limit` | 仅分组聚合可用。JSON 整数 `1..1000`，默认 `50`，只截断 `groups` 显示 |
| `scan_limit` | 可选 JSON 整数 `1..250000`，默认 `100000`。聚合可用；非聚合仅在启用年份过滤时可用。年份过滤下是过滤前候选硬上限，超出返回 `SCAN_LIMIT_EXCEEDED` |
| `intent` | 可选小写字符串：`count`、`paths`、`latest`、`largest`、`summary`、`groups`、`sizes`、`top`；仅 `--guided` 另接受 `top_each`。出现时禁止显式 `aggregate`、`count_only`、`sort`、`descending` 及该 intent 未列参数，即使值为 `false` 或默认值；仅 `--worker --normalize` 对 `count`、`summary`、`groups`、`sizes`、`top`（含引导模式 `top_each`）额外忽略布尔 `include_meta:false`。年份过滤字段对所有 intent 可用，非聚合 intent 在带年份过滤时可另用 `scan_limit` |
| `max_bytes` | 可选 JSON 整数 `128..16777216`，未指定不限；仅限制成功响应的 UTF-8 字节数，见下文“错误与输出上限” |

未知字段、大小写不符、重复字段（即使值相同）、缺失 `query` 或类型错误都会被拒绝。`--instance` 只能在启动时指定，不能写入请求。每行上限为 65536 字节，按不含 LF 的字节数计算。

~~~json
{"query":"file: ext:pdf","sort":"size","descending":true,"limit":2,"include_meta":true}
{"query":"file: ext:log","count_only":true}
{"query":"file: ext:log","aggregate":true}
{"query":"file: ext:log","aggregate":true,"rank":"smallest","top":5,"scan_limit":50000}
{"query":"file: ext:log","aggregate":true,"group_by":"extension,directory","rank":"latest","top":3,"group_limit":10,"scan_limit":50000}
{"query":"file: ext:log","aggregate":true,"group_by":"extension,directory,year,size_bucket","scan_limit":250000}
{"query":"file: ext:pdf","aggregate":true,"group_by":"name_year,extension","scan_limit":50000}
{"query":"file: ext:log","intent":"paths","limit":20,"offset":0,"include_meta":true,"max_bytes":65536}
{"query":"file: ext:log","intent":"summary","scan_limit":50000}
{"query":"file: ext:log","intent":"sizes","group_by":"year,extension","group_limit":10,"scan_limit":50000}
{"query":"file: ext:pdf","intent":"groups","group_by":"extension,name_year","group_limit":10,"scan_limit":50000}
{"query":"file: ext:log","intent":"top","top":3,"rank":"latest","group_by":"year,extension","group_limit":10}
{"query":"ext:pdf","name_year":2024,"limit":20}
{"query":"ext:pdf","name_year_missing":true,"count_only":true,"scan_limit":50000}
{"query":"ext:pdf","name_year":2024,"aggregate":true,"group_by":"extension","scan_limit":50000}
{"query":"ext:pdf","name_year":2024,"intent":"top","top":3,"rank":"latest","group_by":"extension","scan_limit":50000}
{"query":"ext:pdf","name_year_in":[2023,2025,null],"limit":20}
{"query":"ext:pdf","name_year_not_in":[2024,2026],"count_only":true,"scan_limit":50000}
{"query":"ext:pdf","name_year_in":[2023,2025,null],"intent":"sizes","group_by":"extension","scan_limit":50000}
~~~

PowerShell 7 中可将多行请求通过管道送给 `& $exe --instance 'WorkIndex' --worker`，需要 RC6 兼容归一化时改用 `& $exe --instance 'WorkIndex' --worker --normalize`，需要 RC7 引导模式时改用 `& $exe --instance 'WorkIndex' --worker --guided`，两者可同时给出；示例见根 [README.md](../README.md) 与上文 RC6、RC7 说明。

## 列表字段（`--fields` / `fields`）

CLI 用 `--fields 'name,size_bytes'`；JSONL 在请求顶层写 `"fields":"name,size_bytes"`，旧 Worker 与契约 Worker 同名。`--fields` 不能出现在 Worker 启动命令行，契约入口只在请求行内使用 `fields`。两者都用小写、无空格的英文逗号分隔字符串，可从下表任选 1 到 8 个字段，每个字段只能出现一次。

| 字段 | 每项的值 |
|---|---|
| `full_path` | 完整路径。目录保留尾反斜杠 `\`，文件不带尾反斜杠 |
| `name` | 文件名（含扩展名）或目录名，不含父路径和尾反斜杠 |
| `dir` | 父目录路径，通常无尾反斜杠，盘根保留，如 `D:\` |
| `extension` | 最后一个点后的扩展名，无点，保留原大小写，如 `a.tar.Gz` 得 `"Gz"`。目录、无扩展名、仅有一个前导点的名字（如 `.gitignore`）及末尾为点的名字均得 `""` |
| `is_dir` | JSON 布尔值，目录为 `true`，文件为 `false` |
| `size_bytes` | 文件大小（字节），空文件为 `0`；目录或大小未知时为 `null` |
| `date_modified` | 修改时间，UTC 秒级字符串 `YYYY-MM-DDTHH:MM:SSZ`，未知为 `null` |
| `date_created` | 创建时间，格式与 `date_modified` 相同，未知为 `null` |

- **适用**：只有列表请求接受字段选择。旧 CLI/旧 Worker 的无 `intent` 请求须未启用 `count_only` 与 `aggregate`，`intent` 仅 `paths`、`latest`、`largest` 可用；契约 Worker 仅 `result` 为 `paths`、`page`、`all` 可用。计数、聚合、分组、排名（`top`、`top_each` 与契约 `top`）及 `compare` 一律拒绝该参数，其他组合返回 `INVALID_ARGUMENT`。
- **严格校验**：重复字段（即使不相邻）、空串、空项、空白、大小写不符、未知字段，以及 JSON 数组、对象、数字均返回 `INVALID_ARGUMENT`，例如 `"name,dir,name"`、`"name, size_bytes"`、`["name"]`、`""`、`"name,"`。旧 CLI 退出码为 `3`，Worker 输出该行错误后继续处理后续行。
- **顺序**：对象仅含所选键，键的输出顺序就是请求中字段的书写顺序；即使只选 `full_path` 也返回对象。省略字段选择时仍返回路径字符串。
- **目录与 null**：目录命中输出 `is_dir:true`，`full_path` 保留尾反斜杠 `\`，`name` 不含父路径与尾反斜杠，`extension` 为 `""`，`size_bytes` 为 `null`。目录也可返回创建和修改时间。文件大小或任一时间未知时，相应字段为 `null`。
- **UTC**：`date_modified`、`date_created` 为 UTC 秒精度字符串 `YYYY-MM-DDTHH:MM:SSZ`；分组与排名口径不同，`year` 是运行环境本地修改年。
- **输出形状与预算**：指定字段后，顶层数组或分页对象的 `items` 中每个路径字符串换成一个对象；筛选、排序、条数、分页结构（`returned`、`limit`、`offset`、`has_more`、`next_offset`）、`matched`、`OUTPUT_LIMIT`、`SCAN_LIMIT_EXCEEDED` 与 `RESULT_LIMIT_EXCEEDED` 规则不变。`max_bytes` 按实际输出的完整 JSON（含键名、转义与末尾 LF）计算 UTF-8 字节，`all` 仍依次检查 `scan_limit`、`limit`、`max_bytes`，超限不返回部分结果；对象比纯路径更长，同一预算下更易触发 `OUTPUT_LIMIT`。

契约 Worker 分页选择字段的请求与成功响应示意（目录与数值为占位）：

```jsonl
{"result":"page","where":"\"D:\\Docs\\\"","fields":"name,is_dir,extension,size_bytes","limit":2,"max_bytes":4096}
```

```json
{"items":[{"name":"Archive.D","is_dir":true,"extension":"","size_bytes":null},{"name":"report.PDF","is_dir":false,"extension":"PDF","size_bytes":2048}],"matched":2,"returned":2,"limit":2,"offset":0,"has_more":false,"next_offset":null}
```

旧 CLI 与旧 Worker 的写法：

```powershell
& $exe --query 'file: "D:\Docs\" ext:pdf' --fields 'name,size_bytes' --limit 10
& $exe --query 'file: "D:\Docs\" ext:pdf' --intent latest --fields 'date_modified,full_path' --limit 5
```

```json
{"query":"file: \"D:\\Docs\\\" ext:pdf","intent":"largest","fields":"size_bytes,name","limit":5,"include_meta":true}
```

## 旧接口输出（响应不变）

标准输出为 UTF-8，正常结果和错误均为 JSON。普通查询省略字段选择时返回路径字符串数组，目录路径末尾带 `\`，无匹配返回 `[]`；给出 `--fields`/`fields` 时顶层数组与分页对象的 `items` 中每项为字段对象（见“列表字段”），结构、条数与预算规则不变。`--count-only` 返回单个计数整数，例如 `0`。

`--include-meta` 返回 `{items,returned,limit,offset,has_more,next_offset}`。`items` 是本页路径数组（给出字段选择时为字段对象数组），`returned` 是实际返回条数，`limit`、`offset` 是本次生效值，`has_more` 表示后面是否还有匹配，还有匹配时 `next_offset` 为 `offset + returned`，否则为 `null`。无匹配时仍返回完整对象，`items` 为 `[]`、`returned` 为 `0`、`has_more` 为 `false`、`next_offset` 为 `null`。

启用 RC2 年份过滤时，响应结构不变，但 `items`、`returned`、`has_more`、`next_offset` 与 `--count-only` 的结果都针对过滤后的文件集合；目录不会出现在 `items` 中。

## 错误与输出上限

错误统一为 `{error:{code,message,exit}}`，消息文本以实际返回为准。参数或请求错误时 CLI 退出码为 `3`，Worker 按行输出错误后继续。目标实例不可用时 `code` 为 `EVERYTHING_NOT_RUNNING`，`error.exit` 为 `8`。

启用 RC2 年份过滤后，若过滤前的候选总数超过 `scan_limit`，请求 fail closed：不输出任何部分正常结果，返回 `code` 为 `SCAN_LIMIT_EXCEEDED`、`error.exit` 为 `3` 的标准错误，CLI 退出码为 `3`；Worker 输出该行错误后继续处理下一行。

所有查询模式（包括旧接口）均可选设输出上限：CLI 为 `--max-bytes N`，JSONL 为 `max_bytes`。值必须是 `128..16777216` 的整数；省略时不限制。它只计算**成功** JSON（含末尾 LF）的 UTF-8 字节数。超出时不输出任何部分正常结果，而是返回标准错误，`code` 为 `OUTPUT_LIMIT`、`error.exit` 为 `3`；CLI 退出码为 `3`，Worker 输出该行错误后继续处理后续行。错误响应本身不受此上限约束。错误结构示意如下，`message` 以实际返回为准：

~~~json
{"error":{"code":"OUTPUT_LIMIT","message":"...","exit":3}}
{"error":{"code":"SCAN_LIMIT_EXCEEDED","message":"...","exit":3}}
~~~

## 旧 `--aggregate` 输出（响应不变）

未启用 RC2 年份过滤时，聚合成功时返回单个 UTF-8 JSON 对象，顶层字段固定为 `matched`、`scanned`、`complete`、`files`、`folders`、`total_size_bytes`、`unknown_size`、`group_count`、`groups_truncated`、`groups`、`top`。以下对象仅用于示意字段关系，不是实机查询结果：

~~~json
{
  "matched": 7,
  "scanned": 5,
  "complete": false,
  "files": 4,
  "folders": 1,
  "total_size_bytes": 1537,
  "unknown_size": 1,
  "group_count": 2,
  "groups_truncated": false,
  "groups": [
    {
      "key": {"extension": "log", "year": 2026},
      "files": 3,
      "total_size_bytes": 1536,
      "unknown_size": 1,
      "top": [
        {"path": "C:\\Work\\b.log", "size_bytes": 1024, "modified_utc": "2026-03-04T05:06:07Z"},
        {"path": "C:\\Work\\a.log", "size_bytes": 512, "modified_utc": "2026-01-02T03:04:05Z"}
      ]
    },
    {
      "key": {"extension": "tmp", "year": null},
      "files": 1,
      "total_size_bytes": 1,
      "unknown_size": 0,
      "top": [
        {"path": "C:\\Work\\empty.tmp", "size_bytes": 1, "modified_utc": null}
      ]
    }
  ],
  "top": []
}
~~~

| 字段 | 含义 |
|---|---|
| `matched` | Everything 对该 `--query` 的全部命中数，包含目录，不受 `scan_limit` 限制 |
| `scanned` | 本次实际取回的命中数，包含目录，最多受 `scan_limit` 限制 |
| `complete` | 布尔值，仅当 `matched == scanned` 时为 `true` |
| `files` | 实际取回的命中项中，文件的数量 |
| `folders` | 实际取回的命中项中，目录的数量，`files + folders == scanned` |
| `total_size_bytes` | 实际取回且已知大小的命中文件大小之和，不含目录，缺失大小不计入 |
| `unknown_size` | 实际取回的命中文件中，缺失大小的文件数 |
| `group_count` | 实际取回的命中文件形成的不同组数。不分组时为 `0` |
| `groups_truncated` | 布尔值，`groups` 是否因 `group_limit` 显示截断。不分组时为 `false` |
| `groups` | 分组结果数组。不分组时为 `[]` |
| `top` | 不分组时为全局排名数组。分组时顶层固定为 `[]`，排名放在各组的 `top` 中 |

分组时，每个组对象固定包含 `{key, files, total_size_bytes, unknown_size, top}`。`key` 只含选中的维度。选中 `name_year` 且未命中时，该字段为 `null`。`files` 是该组实际取回的命中文件数，`total_size_bytes` 只累加其中已知大小，`unknown_size` 是该组缺失大小的命中文件数。未指定 `top` 时不生成排名，相应的 `top` 为 `[]`。

`top` 的每一项固定包含 `{path, size_bytes, modified_utc}`。`size_bytes` 是已知大小的字节整数，未知为 `null`。`modified_utc` 是 UTC 秒精度字符串，格式为 `YYYY-MM-DDTHH:MM:SSZ`，未知为 `null`。

### 计数、扫描完整性与显示截断

- 未启用年份过滤的聚合通过 SDK 按 Path 升序只取一次 viewport，不翻页，不递归磁盘。`scan_limit` 控制这次取回的上限，默认 `100000`，有效范围 `1..250000`。
- 未启用年份过滤时，`matched` 是查询命中总数，`scanned` 是实际取回数。只有 `matched == scanned` 时 `complete` 为 `true`。当 `complete` 为 `false` 时，`files`、`folders`、大小汇总、缺失数、`group_count`、`groups` 和 `top` 都只描述按路径升序取回的那一部分命中项，不能当作完整查询或全库统计。
- 未启用年份过滤的聚合只统计实际取回的命中文件。目录计入 `matched`、`scanned` 和 `folders`，不计入 `files`、`total_size_bytes`、`unknown_size`、任何分组或 `top`，目录自身的大小也不计入。
- 启用 RC2 年份过滤时，先按原查询与排序完整取得含目录候选，候选超过 `scan_limit` 直接返回 `SCAN_LIMIT_EXCEEDED`，否则先本地过滤再聚合。成功结果只描述过滤后的文件集合，目录和其他年份都不进入汇总、分组或排名，不会因旧 viewport 窗口而返回部分聚合。
- `group_count` 是扫描范围内的不同组数。`group_limit` 只截断 `groups` 的显示条数。例如扫描到 120 组、`group_limit` 为 50 时，返回 `group_count: 120`、50 个 `groups` 项和 `groups_truncated: true`。只有 30 组时返回 30 项和 `groups_truncated: false`。这种显示截断不会改变 `complete`、`files`、`folders`、`total_size_bytes`、`unknown_size` 或 `group_count`。
- 未启用年份过滤时，旧接口的 `--count-only` 只返回整数总命中数，不能与聚合同时使用。聚合中的 `matched` 包含目录，`files` 与 `folders` 只拆分实际取回的部分，`group_count` 则是实际取回文件的组数，三者含义不同。
- 不分组时 `group_count` 为 `0`、`groups` 为 `[]`、`groups_truncated` 为 `false`，指定 `top` 后 `top` 是全局 Top N。分组时全局 `top` 固定为 `[]`，每组各自生成 Top N。

### 分组维度与缺失值

`--group-by` 与 `group_by` 中的每个维度名必须小写且只出现一次，省略时不分组的规则不变。固定维度顺序为 `extension`、`directory`、`year`、`size_bucket`、`name_year`。

| 维度 | 取值与边界 |
|---|---|
| `extension` | 取命中文件名最后一点之后的部分并转小写，不含点。最后一点是首字符或末字符时视为无扩展名，值为 `""`。例如 `.gitignore`、`report.` 都是 `""`，`archive.tar.gz` 是 `"gz"` |
| `directory` | 命中文件的完整父路径，不带尾随反斜杠，盘根保留。例如 `C:\Work\a.txt` 得 `C:\Work`，`C:\a.txt` 得 `C:\` |
| `year` | 命中文件修改时间的 Windows 本地年份整数，缺失修改时间时为 `null`。按运行环境本地时区计算，可能与 UTC 年份不同，与文件名无关 |
| `size_bucket` | 固定字符串之一，边界见下表。缺失大小时为 `"unknown"` |
| `name_year` | 在文件名本体中取第一个独立且合格的年份数字串。文件名本体指去掉最后一个扩展名后的文件名，排除父目录。候选必须是连续 4 个 ASCII 数字，其前后都不能是数字，数值须在 `1900..2099` 内（含端点），其余字符不限。未命中为 `null` |

| `size_bucket` | 字节数范围 |
|---|---|
| `"0"` | 大小等于 `0` |
| `"1-1023"` | `1..1023` |
| `"1KiB-1MiB"` | `1024..1048575`，下界含 `1 KiB`，不含上界 `1 MiB` |
| `"1MiB-1GiB"` | `1048576..1073741823`，下界含 `1 MiB`，不含上界 `1 GiB` |
| `"1GiB+"` | `1073741824` 及以上 |
| `"unknown"` | 大小缺失 |

`name_year` 的取值只看文件名本体。例如下面都是取值示意，不是实机查询结果。

| 路径 | 文件名本体 | `name_year` | 原因 |
|---|---|---|---|
| `C:\2020\notes.txt` | `notes` | `null` | 父目录中的 `2020` 被排除，文件名本体没有合格数字串 |
| `Report_2021_2024.final.pdf` | `Report_2021_2024.final` | `2021` | 只去掉最后的 `.pdf`，取本体中第一个合格数字串 |
| `photo_1899_2000.jpg` | `photo_1899_2000` | `2000` | `1899` 不在 `1900..2099` 内，继续看下一个独立四位数字串 |
| `v2024a.md` | `v2024a` | `2024` | 数字串前后分别为 `v` 和 `a`，都不是数字，其他字符不限 |
| `file20240512.txt` | `file20240512` | `null` | 连续数字串有 8 位，不能从中间截取 4 位，前后数字使其不是独立四位数字串 |
| `report２０２４.txt` | `report２０２４` | `null` | 全角数字不是 ASCII 数字 |

`name_year` 未命中时对外为 JSON `null`，内部以无符号 `0` 保存。因此按该维度升序比较组键时，未命中组排在命中年份之前，但输出仍为 `null`。原生分组枚举新增 `GROUP_NAME_YEAR = 16`，聚合行对应字段为 `AggRow.name_year`。

缺失大小只表现为 `unknown_size` 增加、`size_bucket` 为 `"unknown"` 和 Top 项 `size_bytes` 为 `null`，不会向 `total_size_bytes` 加入任何值。缺失修改时间表现为 `year` 为 `null` 和 Top 项 `modified_utc` 为 `null`，与文件名派生的 `name_year` 无关。无扩展名用空字符串表示，不是 `null`。

### 排序、排名与本地时间

- 扫描顺序由 SDK 固定为 Path 升序，只取一次 viewport。多张结果页的 `offset`、`limit`、`sort` 不参与聚合，也不能与聚合混用。
- `groups` 仍按 `files` 降序排列。`files` 相同时，按固定维度顺序 `extension`、`directory`、`year`、`size_bucket`、`name_year` 比较已选 `key` 的升序。`name_year` 只追加在该顺序末尾，分组排序规则不变。`group_limit` 在这套顺序之后截断显示。
- 指定 `top` 且省略 `rank` 时，默认 `largest`。`largest` 和 `smallest` 分别按已知 `size_bytes` 从大到小、从小到大排名。`latest` 和 `oldest` 分别按已知 `modified_utc` 从新到旧、从旧到新排名。
- 无分组的全局 top（旧 `--aggregate`、默认模式不带 `group_by` 的 `intent` `top` 与引导模式的 `top`）在扫描时保留最佳 N 个已扫描文件；分组聚合（含引导模式 `top_each`）按组累加并按需保留每组排名所需结果。这些处理不会减少 SDK 读取的命中项或消除读取成本，也不改变 `scan_limit`、匹配数、缺失属性排除规则、平局规则、分组排序或最终排名。本文不据此给出未经实测的耗时或内存结论。
- 缺失排名属性的文件不参与该次排名。`largest`、`smallest` 排除大小未知的文件，`latest`、`oldest` 排除修改时间未知的文件。未参与排名的文件仍计入 `files` 和所在组的文件统计，大小已知时计入 `total_size_bytes`，大小未知时计入 `unknown_size`，并可出现在另一种属性排名的 Top 项中。
- 所有 `top` 与 `top_each` 排名在属性值相同时，按 UTF-16 路径升序打破平局。`modified_utc` 始终以 UTC `YYYY-MM-DDTHH:MM:SSZ` 输出，分组维度 `year` 取本地修改年，两者时区口径不同，`name_year` 则只来自文件名，与修改时间无关。

## 原生 intent 精简输出

精简格式只用于 `intent` 为 `summary`、`groups`、`sizes`、`top` 及引导模式 `top_each` 的请求。`count` 仍返回整数，`paths`、`latest`、`largest` 仍返回旧路径或分页对象；未给 `intent` 的请求（含旧 `--aggregate`）继续使用原有完整格式。启用 RC2/RC3 年份过滤不改变上述输出形态，只改变被统计和返回的文件集合。

- 未启用年份过滤时，上述对象都始终含布尔字段 `complete`，仅当 `matched == scanned` 时为 `true`。只有不完整（`complete:false`）时才额外含 `matched` 和 `scanned`，完整时这两个字段不出现。二者沿用旧口径，均为含目录的命中数，`scanned` 受 `scan_limit` 限制。
- 启用 RC2/RC3 年份过滤且候选未超过 `scan_limit` 时，过滤前候选已完整取回，精简结果基于过滤后的完整文件集合；候选超过上限则直接返回 `SCAN_LIMIT_EXCEEDED`，不返回精简对象。目录不会进入过滤后的计数、分组或排名。
- `complete:false` 时，所有文件、目录、大小、分组和排名结果都只描述按 Path 升序实际取回的部分，不代表全部命中或全库。`complete:true` 只表示扫描完整，不表示分组显示未截断；后者由 `groups_truncated` 单独表示。
- `summary` 另含 `files`、`folders`、`total_size_bytes`、`unknown_size`。未启用年份过滤时沿用旧汇总口径：`files + folders == scanned`，大小只统计实际取回的命中文件，目录不计入大小或 `unknown_size`。启用年份过滤时只统计过滤后的文件。引导模式下数组 `query` 的 `summary` 响应是顶层 JSON 数组，每个元素与上述 `summary` 对象同形，长度与请求 `query` 一致、顺序相同；`complete` 等字段按各项独立给出。
- `groups`、`sizes`、带 `group_by` 的默认模式 `top` 与引导模式 `top_each` 是分组格式，另含 `group_count`、`groups_truncated`、`columns`、`rows`。`rows` 是行数组的数组，每行长度等于 `columns`，每个位置对应同名列的值。目录不形成分组；`group_count` 是扫描范围内全部不同组数，`groups_truncated` 表示 `rows` 是否被 `group_limit` 截断。显示顺序仍为 `files` 降序，再按已选维度在固定维度顺序下升序。
- `groups` 的 `columns` 先按固定顺序 `extension`、`directory`、`year`、`size_bucket`、`name_year` 列出被选维度，再列出 `files`。`sizes` 在其后追加 `total_size_bytes`、`unknown_size`。`groups`、`sizes`、默认模式带 `group_by` 的 `top` 与引导模式 `top_each` 都接受 `name_year`，输入 `group_by` 时只列选中的维度，输出始终采用上述固定顺序。`groups` 与 `sizes` 必须给出 `group_by`，不输出路径。
- 分组 `top` 与 `top_each` 的 `columns` 为上述选中维度、`files`、`paths`。每行最后一列是该组按原排名顺序排列的完整路径字符串数组，不是对象；没有合格文件时为 `[]`。`files` 仍计入该组全部扫描文件，包括因大小或修改时间缺失而不参与本次排名的文件。
- 无分组 `top`（默认模式省略 `group_by` 或引导模式）只含公共的 `complete`（不完整时另有 `matched`、`scanned`）和顶层 `paths`。它是按原排名顺序排列的完整路径字符串数组；缺失排名属性的文件不参与，故数组可以短于 `top`。此形态禁止 `group_limit`。
- `year` 缺失时在 `rows` 中保留 JSON `null`，`name_year` 未命中时也在 `rows` 中保留 JSON `null`。无扩展名仍为 `""`，大小缺失的 `size_bucket` 仍为 `"unknown"`。维度、大小桶、排名排除规则及平局规则均沿用上文聚合语义。

以下单行 JSON 仅示意精简格式的字段关系，不是实机查询结果：

~~~json
{"complete":false,"matched":7,"scanned":5,"files":4,"folders":1,"total_size_bytes":1537,"unknown_size":1}
{"complete":false,"matched":7,"scanned":5,"group_count":3,"groups_truncated":true,"columns":["extension","year","files"],"rows":[["log",2026,3],["log",null,1]]}
{"complete":true,"group_count":3,"groups_truncated":false,"columns":["extension","size_bucket","files","total_size_bytes","unknown_size"],"rows":[["log","1-1023",2,513,0],["log","1MiB-1GiB",1,1048576,0],["log","unknown",1,0,1]]}
{"complete":false,"matched":7,"scanned":5,"group_count":2,"groups_truncated":false,"columns":["extension","year","files","paths"],"rows":[["log",2026,3,["C:\\Work\\b.log","C:\\Work\\c.log"]],["log",null,2,[]]]}
{"complete":false,"matched":7,"scanned":5,"paths":["C:\\Work\\a.log","C:\\Work\\b.log","C:\\Work\\c.log"]}
{"complete":false,"matched":7,"scanned":5,"group_count":4,"groups_truncated":true,"columns":["extension","name_year","files"],"rows":[["log",null,2],["log",2024,2],["log",2025,1]]}
{"complete":true,"group_count":2,"groups_truncated":false,"columns":["directory","files","paths"],"rows":[["C:\\Docs",3,["C:\\Docs\\b.log","C:\\Docs\\c.log"]],["C:\\Work",1,["C:\\Work\\a.log"]]]}
[{"complete":true,"files":2,"folders":0,"total_size_bytes":1536,"unknown_size":0},{"complete":false,"matched":120,"scanned":50,"files":49,"folders":1,"total_size_bytes":40960,"unknown_size":2}]
~~~

从上到下依次为：不完整的 `summary`、被 `group_limit` 截断且扫描不完整的 `groups`、完整的 `sizes`、不完整的带分组 `top`、不完整的无分组 `top`、使用 `name_year` 且扫描与显示均不完整的 `groups`、引导模式完整的 `top_each`、引导模式数组 `summary`（含一项完整、一项不完整）。倒数第二行的 `top_each` 中，`C:\Docs` 的 `paths` 只取排名前两条，但 `files` 仍为 3 个。第六行中，`null` 表示未命中，内部按无符号 `0` 比较，因此在同为 2 个文件时排在 `2024` 前。

## 协议兼容

`0.10.0-dev` 将 `--worker --contract` 结果契约入口由实验转为稳定，并在请求白名单中为 `paths`、`page`、`all` 新增 `fields`、为旧列表请求新增 `--fields`/`fields`，另新增只读连接检查 `--doctor`。旧 CLI、旧 `--worker`（含 `--normalize`、`--guided`）、旧 `--aggregate`、年份过滤、既有响应形态与错误码保持原样。`0.9.0` 的契约入口仍为实验性，RC2 至 RC7 的变更记录作为历史保留。以下为既有记录：

`0.6.0-rc.7` 仅新增 Worker 启动选项 `--guided` 及其引导模式规则：显式 `top` 禁止 `group_by`，新增必填 `group_by` 的 `top_each`，显式 `summary` 的 `query` 可为 2..8 个字符串的数组。默认 Worker、普通 CLI、旧请求、旧 `--aggregate`、RC6 的 `--normalize`、输出与错误语义以及规范 `request.schema.json` 均不变。Schema 不包含 `--guided`、`top_each` 或数组 `query`，这些形态只在引导 Worker 的运行时校验中生效。

`0.6.0-rc.6` 仅在可选的 `--worker --normalize` 启动模式下，对显式 `count`、`summary`、`groups`、`sizes`、`top` 忽略布尔 `include_meta:false`。默认 Worker、旧请求、普通查询 CLI、规范 Schema、年份集合过滤、输出与错误语义均完整沿用 `0.6.0-rc.5`；`0.6.0-rc.5` 本身沿用 `0.6.0-rc.3`。以下兼容声明保留为 RC3 的变更记录。

`0.6.0-rc.3` 完整保留 `0.6.0-rc.2` 的单年份过滤以及已有 CLI、JSONL Worker、旧查询、旧 `--aggregate`、`intent`、分组维度、排序、缺失值和 `max_bytes` 输出上限协议。未启用年份过滤时，请求参数、结果结构和报错行为均不改。RC3 新增 `name_year_in`、`name_year_not_in` 两种集合过滤及其 CLI 选项；启用任一年份过滤时，沿用仅文件命中、过滤前候选完整取回、`scan_limit` 适用规则与 `SCAN_LIMIT_EXCEEDED` 失败语义。

## 真实限制与性能提醒

**真实限制**

- 仅支持 Windows x64 与当前正在运行的 Everything 1.5，只查询该实例已建立的索引。不适用于其他操作系统或架构、Everything 1.4、离线索引、未运行实例或未索引内容，也不读取磁盘来补充索引缺失项。
- 只通过 Everything 1.5 的 SDK3 命名管道通信，指定实例不可用时不会回退默认实例。PathLilt 不重写或预解析 Everything 查询表达式，原生匹配语义由目标索引决定；除 RC2/RC3 年份过滤外，不增加独立的磁盘扫描或索引层。
- 未启用年份过滤的普通查询可命中目录。启用任一年份过滤后目录永不命中；RC2 的 `name_year` 只支持精确年份 `1900..2099` 或缺失，RC3 的集合字段支持选择至多 201 个不同年份或无年份项，但不支持年份范围、通配年份或按修改时间过滤。文件名年份来自文件名本体，与按 Windows 本地修改时间计算的 `year` 不同。
- 输出属性受 Everything 返回数据约束。缺失大小表现为 `unknown_size` 增加、`size_bucket:"unknown"` 或 `size_bytes:null`，缺失修改时间表现为 `year:null` 或 `modified_utc:null`；缺失排名属性时不参与对应排名。`modified_utc` 使用 UTC，分组维度 `year` 使用运行环境本地时区。
- 单页 `limit` 最大 `50000`，`scan_limit` 最大 `250000`，JSONL 每行不含 LF 最多 `65536` 字节，`max_bytes` 只限制成功输出的 UTF-8 字节数。PathLilt 不提供自动翻页或离线缓存，批量分页需由调用方使用 `offset`/`limit` 完成；`fields` 只把命中项换成所选键的对象，不改变筛选、排序、条数或分页规则。
- RC7 引导模式的数组 `summary` 每行限 2..8 个查询，同一行完全相同的查询字符串只读取一次；去重不跨行，也不提供快照。整行 `max_bytes` 约束整个数组响应，任一查询失败则整行报错，Worker 继续处理后续行。

**性能提醒**

- RC2/RC3 年份过滤不会改写为 Everything 原生筛选。每次请求都要先按原查询和排序取回全部候选（含目录），再本地判定并过滤。因此即使最终只输出少量路径或一个计数，仍承担候选读取、路径转换与本地判断的开销；`count` 在启用年份过滤时也不能只依赖 Everything 的总命中数。
- 年份过滤的 `scan_limit` 按过滤前候选判断，包含随后会被排除的目录，默认 `100000`、最高 `250000`。宽泛查询、`name_year_missing` 或包含集合可能达到上限并返回 `SCAN_LIMIT_EXCEEDED`；调高上限会允许更多候选，也可能增加读取时间与内存。优先缩小原生 `query` 通常比仅堆高上限更直接，PathLilt 不会自动改写查询。
- 未启用年份过滤的聚合仍最多取 `scan_limit` 条并可能返回 `complete:false`，此时汇总、分组与排名只覆盖取回子集。分组累加、按需 Top 保留和全局 Top 候选裁剪只作用于 SDK 读取后的处理，不会减少 SDK 读取的命中数；多维分组和每组 Top 可能增加内存与输出体积。
- `max_bytes` 只限制最终成功 JSON 的 UTF-8 字节数，不会中止 SDK 读取、本地过滤或聚合。降低该上限只会让过大结果转为 `OUTPUT_LIMIT`，不能节省扫描成本。
- 数组 `summary` 的同一行去重只省去完全重复字符串的重复读取。不同查询仍分别读取当前索引，不构成同一时点的快照；每行最多 8 个查询，其读取与统计成本按唯一查询数计算，不会因合并成一行而消失。
- 本文不承诺未实测的耗时或内存数字。实际表现取决于 Everything 版本与索引状态、查询表达式、候选规模、系统缓存、分组维度、排名保留量和各项上限。

## 公开源码构建、打包与许可

原生实现使用 C17。在仓库根目录使用 PowerShell 7 执行以下命令，需 Zig `0.13.0`，把 `<zig.exe>` 换为实际路径：

~~~powershell
pwsh -NoProfile -File native/build.ps1 -Fetch -Zig <zig.exe>
~~~

构建脚本优先读取仓库根部的 `deps\sources.csv`，按其中 `sdk3-official` 行校验 SDK 归档和路径。`-Fetch` 会下载缺失的 SDK3 与 yyjson 源码并按固定 SHA256 校验；依赖已就绪时可省略 `-Fetch`。脚本只接受 Zig `0.13.0`。链接完成后，脚本验证新输出文件的 `MZ` 与 `PE\0\0` 签名，仅将 COFF `TimeDateStamp` 对应的 4 个字节清零，以固定 PE 构建时间戳并避免该字段随构建时刻变化；不会修改上游依赖文件或 PE 的其他字节。

构建完成后运行打包脚本，可生成可安装的 Skill 根目录：

~~~powershell
pwsh -NoProfile -File native/package-skill.ps1 -Destination .\outputs\pathlilt
~~~

打包目录包含 `bin/pathlilt.exe`、`SKILL.md`、可选用的 PowerShell 7.5+ 脚本 `scripts/Find-PathLilt.ps1`、查询速查和许可材料。`pathlilt/references/queries.md` 必须存在。脚本也会复制源目录中已有的 `request.schema.json`。

`-Destination` 必须指向新目录。脚本在临时目录中核对 `pathlilt.exe --version` 和 `SKILL.md` 的版本，验证通过后才创建目标目录。若版本不符，请先重新构建。

PathLilt 自有代码采用 [MIT 许可证](../LICENSE)，第三方声明见 [THIRD-PARTY.md](THIRD-PARTY.md)，打包结果保留 `licenses/Everything3.txt` 与 `licenses/yyjson.txt`。
