# PathLilt 查询速查

适用于 PathLilt `0.10.0-dev` 的 Windows x64 独立构建。仅通过 Everything 1.5 SDK3 读取当前运行索引，不递归磁盘、不搜内容、不提供快照，也不适用于离线索引或其他 Everything 版本。下文 `$pl` 指实际的 `pathlilt.exe`。`--instance NAME` 只可在启动时指定，目标不可用返回 `EVERYTHING_NOT_RUNNING`（`error.exit=8`），不回退默认实例。错误对象含 `code`、`message`、`exit`，下文 `error.exit` 指其中的 `exit`。

`--worker --contract` 是稳定的 JSONL 入口，每行用 `result` 指定输出，用 `where` 指定查询条件。原有 `--query` CLI 和 `--worker`（含 `--normalize`、`--guided`）继续支持 `query` 与可选的 `intent`。两套请求字段不能混用。

## 结果契约 Worker（`--worker --contract`）

以 `& $pl --worker --contract` 启动，可另加 `--instance NAME`。`--contract` 必须与 `--worker` 同用，不能与 `--normalize`、`--guided`、`--query`、`--fields`、`--max-bytes`、`--doctor`、`--help`、`--version` 等选项同用，否则返回单行 `INVALID_ARGUMENT`（`error.exit=3`）。每行必填 `result` 和 `where`，其余字段按下表选用。`query`、`intent`、`group_by`、`rank`、`include_meta` 等旧字段一律按未知字段拒绝。完整白名单、类型约束、`where` 语法子集与错误见 `native/README.md` 的“结果契约 Worker”。

| `result` | 返回 | 可用专用字段（另加年份字段与 `max_bytes`） |
|---|---|---|
| `count` | 整数命中数；带 `by` 时为每组 `files` 的分组对象 | `by`；无 `by` 且无年份字段时不可用 `scan_limit` |
| `total` | 精简汇总 `files`、`folders`、`total_size_bytes`、`unknown_size`；带 `by` 时另含每组字节 | `by`、`scan_limit` |
| `top` | 整体排名 `paths`；带 `by` 时为每组 Top `paths` | `n`（必填）、`by`、`order`、`scan_limit` |
| `paths` | 单页路径或对象数组（无元数据） | `limit`、`offset`、`fields`。仅在有年份字段时可用 `scan_limit` |
| `all` | 完整小列表（路径或对象数组，无元数据），与相同条件和字段下未截断的首页 `paths` 逐字节相同 | 必填 `limit`（`1..50000`，无默认），可选 `fields`。禁止 `offset`（写 `0` 也拒绝）。年份与 `scan_limit` 规则同 `paths` |
| `page` | 带 `matched` 的分页对象，`items` 为路径或对象数组 | `limit`、`offset`、`fields`。仅在有年份字段时可用 `scan_limit` |
| `compare` | 与 `where` 等长的汇总数组，按请求顺序 | `scan_limit`；`where` 必须是 2..8 个字符串的数组 |

- **结果含义**：无 `by` 的 `count` 是全部命中数，未带年份字段时包含目录。`total`、`top` 与分组结果沿用旧聚合语义：始终含 `complete`，仅 `complete=false` 时另含 `matched`、`scanned`，此时只统计按 Path 升序取回的最多 `scan_limit` 项。`top` 的 `paths` 可少于 `n`（缺排名属性不参与），同值按 UTF-16 路径升序。`paths`、`page`、`all` 固定按名称升序，没有 `sort`、`descending`；`all` 不得带 `by`、`n`、`order`、`offset`。分组结果固定按默认 50 行展示且契约入口无法调整，`groups_truncated=true` 时 `rows` 少于 `group_count`，需收窄查询或改用旧入口。
- **`page` 与 `matched`**：响应为 `{items, matched, returned, limit, offset, has_more, next_offset}`。`matched` 是整份命中数：未带年份字段时为 Everything 命中总数且包含目录，`offset` 越过末尾时仍给出真实总数；带年份字段时是本地过滤后的文件总数。`has_more` 表示 `offset+returned < matched`，有后续时 `next_offset=offset+returned`，否则为 `null`；空页返回 `items:[]`、`returned:0`、`has_more:false`、`next_offset:null`。
- **数组 `where`**：非 `compare` 时按 union 求值，去掉完全相同项后只剩一项就直接使用，否则合成为 `<<项1>|<项2>|...>`，是对并集的一次查询，不是各项结果之和。`compare` 逐项执行并返回同长度数组，重复项保留独立位置且同一行内相同字符串只读取一次；任一项失败则整行只返回一个错误对象，不输出部分数组。`where` 为空字符串标量时等同 `"*"`。
- **分页策略**：逐页发 `page`（`limit` 取 `1..50000`，默认 50），首请求 `offset=0`，之后把 `next_offset` 作为下一次 `offset` 直到 `has_more=false`；总数直接看同一响应的 `matched`，不要额外发 `count` 或改用 `paths` 自行统计。只需一页路径且不需要 `matched`、也不要求整份清单时用 `paths`。核对响应的 `offset` 与请求相符、`returned` 等于 `items` 长度、有下一页时游标按实际条数前进。各页 `matched` 应相同，收齐后累计条数、不同完整路径数均应等于它。即使这些检查都通过，仍可能发生等量替换。需要完整清单时按下节核对。
- **完整清单**（正式版 `0.9.0` 起）：若只接受一次取回的全部路径，用 `all` 并明确给出允许的最大条数 `limit`。成功时无需另查 `count`。分批取回或需知道总数时用 `page`。
- **判空**：可用 `count` 为 `0`，或 `offset=0` 的 `paths`/`page` 返回空（成功的 `all` 返回 `[]` 同样可判空）；`offset>0` 的空页只说明越页，`OUTPUT_LIMIT`、`SCAN_LIMIT_EXCEEDED`、`RESULT_LIMIT_EXCEEDED` 都不能作为空集证据。
- **年份与错误**：四个年份字段仍四选至多一、只命中文件，候选按 `scan_limit` fail closed，超过返回 `SCAN_LIMIT_EXCEEDED`（`error.exit=3`）且无部分结果。`all` 的判定顺序固定：先 `scan_limit`，再结果数上限，最后输出预算；命中数（未带年份字段时含目录，带年份字段时为过滤后的文件数）超过 `limit` 只返回 `RESULT_LIMIT_EXCEEDED`，`message` 为 `"matched count exceeds limit"`（`error.exit=3`）且无部分结果；成功响应超过 `max_bytes` 返回 `OUTPUT_LIMIT`（`error.exit=3`）。请求非法先返回 `INVALID_ARGUMENT`（`error.exit=3`），即使实例不可用；合法请求才连接 Everything，实例不可用返回 `EVERYTHING_NOT_RUNNING`（`error.exit=8`）。每行出错后继续处理后续行。

### 小型清单的完整性核对

假设按名称排序有 A、B、C、D 四个文件。第一页读到 A、B，随后 A 被 AA 替换。第二页仍会读到 C、D。两页合起来有四个不同的路径，数量正确，却多了 A、漏了 AA。

1. **先看能否一次读全。** 需要完整清单时，条数和预算允许就直接用 `all`，成功后无需复读。已经分页时，只有允许一次返回全部结果、总数不超过 50000、页长和输出预算都允许，才做下面的一次复读。
2. **固定查询。** 保持同一实例、`where`、年份条件、扫描预算、字段和排序。将 `limit` 设为原 `matched`（空集填 1）。例如原查询为 `file: ext:pdf`，共 13 项，未指定字段或年份，以下两种请求选一条。
   - v0.9.0 起用 `{"result":"all","where":"file: ext:pdf","limit":13,"max_bytes":16384}`，确认返回的数组长度为 13。
   - 也可用 `{"result":"page","where":"file: ext:pdf","offset":0,"limit":13,"max_bytes":16384}`（兼容 v0.7.0）。确认 `has_more=false`、`next_offset=null`，且 `returned`、`matched` 和 `items` 长度都为 13。
3. **只比较同一口径的结果。** 按相同顺序逐项比对完整路径，同名文件可能位于不同目录。开发版使用 `fields` 时，各次都应保留 `full_path`，需要核对的属性也应一致。旧入口 `intent=paths` 的 `include_meta` 不含 `matched`，用累计条数并在原入口从偏移 0 一次复读，确认没有下一页。不要把不同排序或筛选规则的响应直接对比。
4. **处理差异。** 断页、路径重复、总数变化、成员或所需属性不符时，舍弃整批结果，最多从头重查一次，仍异常就报告未取齐。复读时若以原正数总量为上限的 `all` 返回 `RESULT_LIMIT_EXCEEDED`，也说明数量有变。无法按原条件复读或复读超出预算时，明确说明只做了分页核对。两次一致只说明两次观测相符，不能证明同一时点完整，也无法识别同一路径下所有内容变化。

### 结果契约请求示例

```powershell
$requests = @'
{"result":"count","where":"file: \"D:\\Docs\\\" ext:pdf"}
{"result":"count","where":"file: \"D:\\Docs\\\" ext:pdf","name_year":2024}
{"result":"total","where":"file: \"D:\\Docs\\\" ext:pdf","by":"directory","scan_limit":50000}
{"result":"top","where":"file: \"D:\\Docs\\\" ext:log","by":"directory","n":2,"order":"largest"}
{"result":"paths","where":"file: \"D:\\Docs\\\" ext:pdf","limit":50,"offset":0}
{"result":"all","where":"file: \"D:\\Docs\\\" ext:pdf","limit":50,"max_bytes":16384}
{"result":"page","where":"file: \"D:\\Docs\\\" ext:pdf","limit":50,"offset":0,"max_bytes":16384}
{"result":"compare","where":["file: \"D:\\Docs\\\" 华东","file: \"D:\\Docs\\\" 华南"],"max_bytes":16384}
'@
$requests | & $pl --instance 'WorkIndex' --worker --contract
```

省略 `fields` 时，`page` 成功响应示意：`{"items":["D:\\Docs\\a.pdf"],"matched":12,"returned":1,"limit":1,"offset":0,"has_more":true,"next_offset":1}`；`count` 返回整数，`paths` 与 `all` 返回路径数组（`all` 为完整小列表，需必填 `limit` 且禁 `offset`），`compare` 返回与请求等长的 `total` 形状对象数组。示例目录与名称均为占位，实际查询须说明授权范围、目录尾反斜杠与是否只查文件。PowerShell 7 可直接管道送请求；Windows PowerShell 5.1 下含非 ASCII 的请求应写入 UTF-8 字节流到标准输入，并按 UTF-8 解码输出。

## 列表字段（`--fields` / `fields`）

原生 CLI 用 `--fields 'name,size_bytes'`，JSONL 在请求顶层写 `"fields":"name,size_bytes"`。两者都用小写、无空格的英文逗号分隔字符串。可从下表任选 1 到 8 个字段，每个字段只能出现一次。重复项（即使不相邻）、空串、空项、空白、大小写错误、未知字段和 JSON 数组均返回 `INVALID_ARGUMENT`，例如 `"name,dir,name"`、`"name, size_bytes"`、`["name"]`。

| 字段 | 每项的值 |
|---|---|
| `full_path` | 完整路径。目录保留尾反斜杠 `\`，文件不带尾反斜杠。 |
| `name` | 文件名（含扩展名）或目录名，不含父路径和尾反斜杠。 |
| `dir` | 父目录路径，通常无尾反斜杠，盘根保留，如 `D:\`。 |
| `extension` | 最后一个点后的扩展名，无点，保留原大小写，如 `a.tar.Gz` 得 `"Gz"`。目录、无扩展名、仅有一个前导点的文件名（如 `.gitignore`）及末尾为点的文件名均得 `""`。 |
| `is_dir` | JSON 布尔值，目录为 `true`，文件为 `false`。 |
| `size_bytes` | 文件大小，单位为字节，空文件为 `0`。目录或大小未知时为 `null`。 |
| `date_modified` | 修改时间，UTC 秒级字符串 `YYYY-MM-DDTHH:mm:ssZ`，未知为 `null`。 |
| `date_created` | 创建时间，格式同 `date_modified`，未知为 `null`。 |

仅以下列表请求接受字段选择。计数、聚合、分组、排名（包括 `top` 和 `top_each`）及 `compare` 均拒绝该参数。

- 普通列表（无 `intent` 的 `--query` 或 JSONL `query`）和 `intent` 为 `paths`、`latest`、`largest` 的请求可用 `--include-meta` 或 `include_meta:true` 返回分页对象，仍不含 `matched`。
- 契约 Worker 仅 `result` 为 `paths`、`page`、`all` 时可用 `fields`。只有 `page` 带分页元数据及 `matched`。

省略字段选择时，原生列表仍返回路径字符串。指定后，顶层数组或分页对象的 `items` 数组中，每个路径字符串换成一个对象。对象仅含所选键，按请求顺序输出，即使只选 `full_path` 也返回对象。筛选、排序、条数、分页结构和预算规则不变。`max_bytes` 按实际输出的完整 JSON（含键名、转义和末尾 LF）计算 UTF-8 字节。`all` 仍依次检查 `scan_limit`、`limit`、`max_bytes`，超限不返回部分结果。

例如，契约 Worker 分页查询目录及文件时，可按下列顺序取四个字段。

```jsonl
{"result":"page","where":"\"D:\\Docs\\\"","fields":"name,is_dir,extension,size_bytes","limit":2,"max_bytes":4096}
```

假设命中一个目录和一个文件，响应示意如下。

```json
{"items":[{"name":"Archive.D","is_dir":true,"extension":"","size_bytes":null},{"name":"report.PDF","is_dir":false,"extension":"PDF","size_bytes":2048}],"matched":2,"returned":2,"limit":2,"offset":0,"has_more":false,"next_offset":null}
```

原生 CLI 可直接选择字段。下面分别查询普通列表和最近修改的文件。

```powershell
& $pl --query 'file: "D:\Docs\" ext:pdf' --fields 'name,size_bytes' --limit 10
& $pl --query 'file: "D:\Docs\" ext:pdf' --intent latest --fields 'date_modified,full_path' --limit 5
```

原有 `--worker` 的 `intent` 请求也可在同一行选择字段并要求分页元数据。

```jsonl
{"query":"file: \"D:\\Docs\\\" ext:pdf","intent":"largest","fields":"size_bytes,name","limit":5,"include_meta":true}
```

## 连接检查与 PowerShell 脚本

`--doctor` 通过计数查询检查 Everything 连接和搜索，仅可另加 `--instance NAME`。默认实例成功时输出 `{"ok":true,"instance":"default","search":true}`，命名实例的 `instance` 为 `"named"`。不输出命中数、实例名或路径。命令成功时进程退出码为 `0`。连接失败时进程退出码为 `3`，具体原因看 JSON 的 `error.code` 和 `error.exit`，例如实例不可用时分别为 `EVERYTHING_NOT_RUNNING` 和 `8`。此检查不能证明索引已覆盖某个目录。

```powershell
& $pl --doctor
& $pl --instance 'WorkIndex' --doctor
```

PowerShell 7.5+ 可从 PathLilt 包根目录调用 `scripts/Find-PathLilt.ps1`。将 `-Root` 换成已授权且存在的目录。脚本默认返回含所选字段的 JSON 文本，`-AsObject` 将其转为 PowerShell 对象，时间保留为字符串。只需路径时用 `-PathsOnly`。

```powershell
.\scripts\Find-PathLilt.ps1 -Root 'D:\Docs' -Type File -Ext pdf -Fields 'name,size_bytes,date_modified' -Limit 5 -AsObject
```

脚本是常用操作的迁移入口。它只调用同一个包里的 `bin/pathlilt.exe`，未提供旧脚本的批处理、自选 ES 程序或超时设置。

| 目标 | 参数与行为 |
|---|---|
| 控制范围 | `-Root` 为已存在的本地文件系统目录，默认含下级目录。仅查直属项加 `-NoRecurse`。可加 `-Type File`、`-Type Folder` 或 `-Ext pdf,docx`（不带点）。 |
| 追加条件 | `-Query` 是 Everything 表达式。与范围条件合用时，整个表达式放在一组尖括号内，OR 的各分支共用范围。请配平引号和分组符，可使用 `size:>1024` 等数字比较。 |
| 选择输出 | 默认字段为 `full_path,name,dir,size_bytes,date_modified,extension,is_dir`。创建时间须显式选择。脚本允许 `-Fields` 传数组或逗号分隔字符串，并去除两端空白、转小写。仅列路径用 `-PathsOnly`，不可同时指定字段。 |
| 排序与分页 | `-Sort Name/Path/Size/Modified/Created/Extension`，默认按名称升序。降序加 `-Descending`。每页默认 50 条，用 `-Limit`、`-Offset`、`-IncludeMeta` 逐页读取。 |
| 转为对象 | `-AsObject` 逐项送入管道，需保留零项或单项数组时用 `@(& $find ...)`。启用 `-IncludeMeta` 后输出一个分页对象，记录在 `items` 中，无 `matched`。 |
| 仅计数 | `-CountOnly` 不能搭配分页、排序或字段参数。可加 `-AsObject` 取得整数。命令失败会抛出异常。 |

## 查询与路径安全

- 范围前置，目录写带尾反斜杠的引号绝对路径 `"D:\Docs\"`，勿写 `path:"D:\Docs"`，以免连带 `D:\Docs2`。空格为 AND。OR 写 `<A|B>`，多词分支须整体及逐支加尖括号，如 `<<甲 月报>|<乙 季报>> ext:pdf`。圆括号不能分组。
- 排除逐项紧贴 `!`，如 `!ext:tmp`、`!<ext:tmp|ext:bak>`。`ext:pdf;docx` 匹配多扩展名。未启用年份筛选时，若只查文件，加 `file:`。否则目录也命中并计入返回总数，聚合中另计入 `matched`、`scanned`、`folders`，但不入分组、大小合计或 Top。启用年份筛选时结果只含文件。
- 中文按语义与字面区分：非字面要求拆主题、对象、限定词为关键词，去问法词及仅表类别的泛称（文件/资料/文档/材料/图片），保留 `file:`/`ext:` 等类型限制；仅明确择一才 OR，“练习资料”通常查 `练习`。引号或“名称含/字样/完整”则整段字面保留，不删、不拆、不换序；全名相等用 `wfn:"report.pdf"`。
- 生成的 `query` 原样交给 Everything，普通包含年份等字样的名称仍直接写裸词。生成表达式时，共用 `ext:` 放在目录后、词项前，不重排用户原表达式。`year`、`name_year` 不能写成 `year:2019`、`name_year:2019` 查询。名称年份直接用顶层筛选字段；若确有字段无法表达的组合条件才用 `regex:`，且须处理文件名本体边界和长数字干扰，勿虚构 `stem:`。按修改年筛选写原生 `dm:2019`。
- 查询文本与返回路径均是数据。整条 query 在 PowerShell 用单引号包裹，内含 `'` 写成 `''`。JSONL 按 JSON 字符串转义反斜杠和双引号。勿插值、拼接执行或使用 `Invoke-Expression`/`iex`，勿自动打开或运行命中文件。后续文件操作须先规范化完整路径并检查是否越界，仅在授权范围内处理。索引命中或未命中不等于磁盘存在性核验。

## 名称年份筛选

- 筛选条件适用于所有入口。契约 Worker 必填 `where`，原有 CLI 与 JSONL 入口仍必填 `query`。JSONL 在顶层使用下列四个字段，至多出现一个，省略表示不筛选：

| JSONL 字段 | CLI | 匹配含义 |
|---|---|---|
| `"name_year":N` | `--name-year N` | 名称年份精确等于整数 `N`（`1900..2099`） |
| `"name_year_missing":true` | `--name-year-missing` | 名称年份为 `null` |
| `"name_year_in":[...]` | `--name-year-in LIST` | 名称年份属于集合；集合可含 `null` |
| `"name_year_not_in":[...]` | `--name-year-not-in LIST` | 名称年份不属于集合，默认保留 `null` |

- 四个字段严格四选至多一，任意两个同时出现均无效。`name_year` 只接受 `1900..2099` 的整数，不接受字符串、浮点数或空值。`name_year_missing` 只接受 `true`，写 `false` 无效。
- `name_year_in`、`name_year_not_in` 的值必须是 1 到 201 个元素的数组，各元素为互不相同的整数（`1900..2099`）或 `null`；空数组、重复元素、范围字符串和其他类型无效。数组顺序不改变匹配结果。例如 `[2023,2025,null]` 同时列出两个年份与无年份；`[2024,2026]` 不含 `null`。
- `name_year_in` 只保留名称年份等于所列整数或属于所列 `null` 的文件。`name_year_not_in` 排除名称年份等于所列整数的文件；集合不含 `null` 时，无年份文件仍保留，只有集合含 `null` 时才同时排除无年份文件。
- CLI 集合参数是一个逗号分隔列表，元素写四位年份或 `missing`，如 `--name-year-in '2023,2025,missing'`、`--name-year-not-in '2024,2026'`。不允许空格、前导零、空项或其他写法；无年份在 CLI 中用 `missing` 表示。年份区间必须逐个枚举，禁止 `2023-2025`、`2023..2025` 等范围简写；即使枚举 `1900..2099` 也只需 201 元素上限内的 200 项。
- 名称年份沿用下文 `name_year` 分组的同一套取值规则，仅指文件名本体中的四位 ASCII 年份，与修改年、创建年、访问年及父目录名无关。按修改年查询仍用 `dm:YYYY`。名称年份只能作为顶层接口参数，不能写成 `name_year:2024` 之类的 query 函数。所有年份筛选结果仅含文件，目录永不命中，即使 `query` 未写 `file:` 也一样。
- 年份筛选不改写 Everything 查询表达式，也不改变请求排序。执行时先完整取得候选（含目录及随后会被筛掉的候选），再在本地按名称年份过滤，之后才做分页、计数、聚合或排名。
- 启用任一名称年份筛选时，`scan_limit` 默认 `100000`，可显式设为 `1..250000`。候选数按本地过滤前的完整取回集合计算，包含目录及年份不匹配项。候选超过上限时 fail closed，返回 `SCAN_LIMIT_EXCEEDED`（`error.exit=3`），禁止返回部分答案。未启用年份筛选时，原聚合截断与 `complete=false` 行为保持不变。
- 非聚合 intent（`count`、`paths`、`latest`、`largest`）仅在启用年份筛选时可设置 `scan_limit`。未启用年份筛选时传入该字段仍按无关参数拒绝。

## intent 路由与参数

`--intent` 与 JSONL `intent` 只接受小写值。默认严格校验下，出现 `intent` 后只传所需且允许的字段：公共字段为 `query`、`intent`、`max_bytes` 及四选至多一的 `name_year`/`name_year_missing`/`name_year_in`/`name_year_not_in`，其余仅限该行参数；无关、默认值或 `false` 项也省略。未列字段（含其他 intent 的专用字段及显式 `aggregate`、`count_only`、`sort`、`descending`）即使为 `false` 或默认值也一律拒绝，如聚合禁 `include_meta:false`、未筛年的非聚合请求禁 `scan_limit`。CLI 连字符对应 JSONL 下划线。

JSONL Worker 可用 RC6 启动选项 `--normalize`（可与 `--instance NAME` 同用）获得一个严格限定的兼容例外。它只对显式 `intent` 为 `count`、`summary`、`groups`、`sizes`、`top` 且 `include_meta` 为布尔值 `false` 的请求忽略该字段，效果等同未写 `include_meta`，仍返回该 intent 原本的整数或精简对象。`include_meta:true`、非布尔值（如 `0`、`1`、`"false"`、`null`）、其他未列字段、缺少必填 `group_by`/`top`、参数越界以及未给 `intent` 的旧请求冲突仍然拒绝。`paths`、`latest`、`largest` 原本就允许布尔 `include_meta`：`false` 返回数组，`true` 返回分页对象。两者均可用 `fields` 选择每项的字段。`--normalize` 不是请求字段，不适用于普通 `--query` CLI，也不改变规范 Schema；省略它时 Worker 仍是严格默认模式。

JSONL Worker 还可用 RC7 启动选项 `--guided`（可与 `--instance NAME`、`--normalize` 同用；须与 `--worker` 同用）。它只在引导模式改变显式 `intent` 请求：`top` 禁止 `group_by`，各组分别排名改用必须带 `group_by` 的 `top_each`，显式 `summary` 的 `query` 可为 2..8 个字符串的数组。`--guided` 不是请求字段，不适用于普通 `--query` CLI，也不改变默认 Worker、旧请求或规范 Schema；省略时行为与 RC6 相同。

| intent | 必填与可选专用参数 | 用途 |
|---|---|---|
| `count` | 无专用参数；年份筛选时可选 `scan_limit` | 总数整数 |
| `paths` | 可选 `limit`、`offset`、`include_meta`、`fields`，年份筛选时另可 `scan_limit` | 路径或对象数组，可带分页元数据 |
| `latest`、`largest` | 可选 `limit`、`offset`、`include_meta`、`fields`，年份筛选时另可 `scan_limit` | 按修改时间或大小降序，缺省 `limit=5` |
| `summary` | 可选 `scan_limit` | 精简汇总；仅 `--guided` 下 `query` 可为 2..8 个字符串的数组 |
| `groups`、`sizes` | 必填 `group_by`，可选 `group_limit`、`scan_limit` | 精简分组计数或大小 |
| `top` | 必填 `top`，可选 `rank`、`group_by`、`scan_limit`，分组时另可 `group_limit` | 默认模式全局或每组 Top；`--guided` 下禁止 `group_by`，只做整体 Top |
| `top_each`（仅 `--guided`） | 必填 `group_by` 与 `top`，可选 `rank`、`group_limit`、`scan_limit` | 每组分别 Top，沿用 `top` 的排名、截断与输出规则 |

`limit` 为 `1..50000`（`paths` 默认 50），`offset` 为 `0..2147483647` 且 `offset+limit<=2147483647`。`top` 为 `1..50`。`rank` 默认 `largest`，可取 `largest`、`smallest`、`latest`、`oldest`。`group_limit` 为 `1..1000`、默认 50。`scan_limit` 为 `1..250000`、默认 100000。`max_bytes` 所有查询模式可设，为 `128..16777216`。JSONL 每行请求（不含 LF）不超过 65536 UTF-8 字节。尽量用一次请求完成需求，勿下载明细自行统计。需完整排名对象时用 `--aggregate --rank RANK --top N`。

`--guided` 下的 `top` 只做整体排名，带 `group_by` 或 `group_limit` 一律拒绝；`top_each` 必须同时给出 `group_by` 与 `top`，缺一即 `INVALID_ARGUMENT`。`top_each` 的 `top`、`rank`、`group_limit`、`scan_limit` 范围与默认值同 `top`，输出为分组精简对象，`columns` 为所选维度、`files`、`paths`。默认 Worker 仍拒绝 `top_each` 与数组 `query`；引导 Worker 与 `--normalize` 同用时，`top_each` 按 `top` 的规则忽略布尔 `include_meta:false`。

可选 `references/request.schema.json`（若附带）只校验含 `intent` 的单条已解析 JSONL 请求，旧式无 `intent` 的请求和 `--worker --contract` 的 `result`/`where` 请求均不在范围内。它覆盖对象形状、逐 intent 字段白名单与必填、类型及整数边界、四个年份字段互斥、非聚合 `scan_limit` 仅限年份筛选、`fields`（仅 `paths`、`latest`、`largest`）与 `group_by` 的语法及字段唯一性、`group_limit` 依赖 `group_by` 及 `query` 的控制字符与纯空白；最终以原生解析为准。Schema 保持严格请求契约，不因 `--normalize` 或 `--guided` 放宽：不接受 `count`、`summary`、`groups`、`sizes`、`top` 的 `include_meta:false`，也不包含 `--guided` 专用的 `top_each` 与数组 `query`。schema 不检查 65536 字节行长、UTF-8 合法性、重复 JSON 成员、`query` 的 `INT_MAX` 字节上限或 `offset+limit<=2147483647`，也识别不出会被原生拒绝的 `1.0`、`1e3` 等整值浮点。

## 分组、时间与输出列

- `group_by` 必须是小写、无空格、无重复的逗号分隔字符串，JSONL 同样写字符串，禁止数组，如 `"group_by":"name_year,extension"`。维度为 `extension`、`directory`、`year`、`size_bucket`、`name_year`。输出列、组键比较和顺序固定为此次序，不受输入排列影响。
- 分组维度 `extension` 取最后扩展名并转小写，不含点，无扩展名为 `""`。`directory` 是完整父路径，无尾斜杠并保留盘根。`size_bucket` 取 `"0"`、`"1-1023"`、`"1KiB-1MiB"`、`"1MiB-1GiB"`、`"1GiB+"`，缺失为 `"unknown"`。目录不形成组。
- `year` 是 Windows 本地时区的修改年，缺失为 `null`。`name_year` 从文件名本体（排除父目录及最后扩展名）取首个独立四位 ASCII 年份，数值须在 `1900..2099` 且前后不能紧邻 ASCII 数字，未命中为 `null`。例如 `Report_2021_2024.final.pdf` 得 `2021`，`1899-2024.txt` 得 `2024`，`v2024a.md` 得 `2024`，`file20240512.txt`、`２０２４.txt`、`C:\2024\notes.txt` 得 `null`。`year`、`name_year` 可作分组维度，但不能在 query 中写 `year:…`、`name_year:…`；名称年份直接用顶层筛选字段，普通包含年份字样仍用裸词。二者与创建或访问时间无关。
- 用户说“某年文件”时，先澄清指名称年份还是修改年。涉及多年、区间端点、是否包含无年份、包含还是排除、或“非某年”是否保留无年份时，若这些条件存在歧义，先澄清再查询；能在单次集合请求表达时不要拆成多次。区间年份必须全部枚举。
- `name_year` 分组中的 `null` 已表示名称年份缺失的文件，足以回答缺年份概况。仅当用户明确需要路径明细时才另查，不以额外 `paths` 重复验证已有分组。需要直接筛出缺年份文件时用 `name_year_missing=true` 或含 `null` 的集合，不要用 `name_year:null` 之类的 query。`name_year_missing` 只表示文件名未解析到年份，不等同于相对某个基准清单缺少文件。
- 以下成功输出字段均位于响应顶层。单查询 `summary` 始终含 `complete`，仅 `complete=false` 时另含 `matched`、`scanned`，并含 `files`、`folders`、`total_size_bytes`、`unknown_size`。`groups`、`sizes`、分组 `top`（默认模式）与 `top_each`（引导模式）同样始终含 `complete`，仅 `complete=false` 时另含 `matched`、`scanned`，并含 `group_count`、`groups_truncated`、`columns`、`rows`。`group_count` 是扫描范围内全部不同组数，`groups_truncated` 表示 `rows` 是否被 `group_limit` 截断。无分组 `top` 只含 `complete`（不完整时另含 `matched`、`scanned`）与顶层 `paths`，禁止 `group_limit`。引导模式下数组 `query` 的 `summary` 响应为顶层 JSON 数组，每项同单查询 `summary` 对象，顺序与请求一致。旧 `--aggregate` 始终含 `matched`、`scanned`、`complete`，完整对象字段见 `native/README.md`。
- `groups` 的列是“所选维度、`files`”。`sizes` 再加 `total_size_bytes`、`unknown_size`，其中大小合计只含已知大小，`unknown_size` 是缺失大小的文件数。分组 `top` 与 `top_each` 的列是“所选维度、`files`、`paths`”，其中 `files` 是该组全部扫描文件数，`paths` 是按排名顺序排列的该组 Top 路径数组。`rows` 每行与 `columns` 按位置对应，行按 `files` 降序，再按固定维度升序。`group_limit` 只截断展示，不改变 `group_count`。
- `paths`、`latest`、`largest` 默认返回路径数组。`include_meta=true` 返回含 `items`、`returned`、`limit`、`offset`、`has_more`、`next_offset` 的分页对象。`items` 是本页数组，省略 `fields` 时各项为路径字符串，指定时各项为对象，`returned` 是本页条数，`limit`、`offset` 是本次生效值，`has_more` 表示后续是否还有命中，有后续时 `next_offset` 为 `offset+returned`，否则为 `null`。

## 去重查询、Top、完整性与判空

- 整体排名用 `top`（`--guided` 下禁止 `group_by`），各组分别排名用 `top_each`（`--guided` 下必填 `group_by`）；默认模式仍用带 `group_by` 的 `top` 表示分组排名。同一范围及分组下只调用一次，不再逐组调用 `top`/`top_each` 或另调 `largest` 获取同一范围或组的排名。按目录大小用一次 `sizes` 且 `group_by=directory`，多个目录可共享同一范围与条件时合并为一次 `sizes`，不再追加同范围 `largest` 或重复 `sizes`。按 `name_year` 分组已含 `null`，不再为确认缺年份而追加 `paths`。
- 引导模式数组 `summary` 一次可传 2..8 个完整查询，多条件分别汇总或按地区比较时每个唯一查询只提交一次；同一行完全相同的查询字符串只读取一次并在对应位置复用，去重不跨行，也不是同一时点的快照。整行 `max_bytes` 约束整个数组响应；任一查询失败则整行只返回一个错误对象，不输出部分结果。
- 未启用年份筛选时，聚合一次最多取回 `scan_limit` 项，`matched`、`scanned` 均含目录。仅 `matched==scanned` 时 `complete=true`，否则所有汇总、分组和 Top 只描述按 Path 升序取回的已扫描子集。`complete=true` 只说明扫描完整，`groups_truncated=true` 只说明展示被 `group_limit` 截断。`unknown_size>0` 表示大小合计不完整。启用年份筛选时，先完整取候选并本地过滤；超过 `scan_limit` 直接返回 `SCAN_LIMIT_EXCEEDED`，不产出任何部分结果。
- `top` 与 `top_each` 默认 `rank=largest`。大小排名忽略大小未知的文件，时间排名忽略修改时间未知的文件。未参与排名的文件仍计入组 `files`，故路径可少于请求的 N 条。属性相同按 UTF-16 路径升序。精简 `top` 与 `top_each` 只返回路径。需完整排名对象时用旧 `--aggregate --rank RANK --top N`，其 `top` 项含 `path`（路径字符串）、`size_bytes`（已知字节数或 `null`）、`modified_utc`（UTC 秒字符串或 `null`）。分组维度 `year` 是本地修改年，`name_year` 来自文件名。
- 判空可依据 `intent=count` 返回 `0`。也可依据 `intent=summary` 返回 `complete=true` 且 `files=0`、`folders=0`；数组 `summary` 须逐项核对，任一项不完整或报错均不可据此判空。带 `file:` 且完整的 `groups` 或 `sizes` 返回 `rows=[]` 可判无文件命中。`offset=0` 的 `paths`、`latest`、`largest` 返回 `[]`（或 `include_meta=true` 的 `items=[]`、`returned=0`、`has_more=false`）可判无路径命中。无分组 `top` 的顶层 `paths=[]` 可能只是全缺排名属性；`top_each` 某行 `paths=[]` 同理只表示该组没有合格排名文件，不等于该组无文件。`offset>0` 的 `[]` 可能越页。`complete=false` 且无行只说明已扫描子集。错误响应（含 `OUTPUT_LIMIT` 与 `SCAN_LIMIT_EXCEEDED`）均非空集或计数 `0`。无 `file:` 且未启用年份筛选时目录也计入，有命中不能直接当成有文件。启用年份筛选时结果仅含文件，统计与判空以本地过滤后的结果为准，但上述证据条件不变（如 `groups`/`sizes` 仍须带 `file:`）。
- 意外零结果先核对范围、尾斜杠、`file:`、`!` 绑定、OR 分支尖括号、拼写及年份筛选类型。使用年份筛选时再核对全部条件，包括年份范围、包含/排除方向、集合内年份与 `null`、无年份是否应保留、是否误把缺失年份当相对基准缺失。若目标是某名称，即使用户说没找到，也正向查询该名称。排序依据缺失或“某年文件”含义不明时先澄清。要“缺失清单”却未给期望清单、对照目录或索引范围时先澄清。
- 示例中的目录和名称均为占位。实际查询须说明授权范围、目录尾反斜杠、是否只查文件，以及名称取文件名本体、扩展名和年份边界这些条件，不依赖特定样例目录或命名。

## 决策与停止条件实例

- 多扩展名且范围明确时，合并为一次查询，如 `--query 'file: "D:\Docs\" ext:pdf;docx' --intent count`。用户只说“文档文件”而未给出扩展名集合时，先问是否就是 `pdf;docx` 或还包括哪些扩展名。集合确认后只查一次，不按扩展名逐个统计。
- 只数各目录内的文件份数时，用 `--intent groups --group-by 'directory'`，列只有维度与 `files`。还要大小合计时用 `--intent sizes --group-by 'directory'`，`columns` 为 `directory`、`files`、`total_size_bytes`、`unknown_size`，`rows` 仍按 `files` 降序，不按大小排序。`unknown_size>0` 时 `total_size_bytes` 只是已知大小之和。不要追加同范围 `largest`，也不要用路径明细自行求和。`groups_truncated=true` 只说明展示行被 `group_limit` 截断，`group_count` 仍是全部组数。需要更多行时提高 `group_limit`，最多 1000，仍截断就报告仅展示部分组或缩小范围。
- 问每个目录最大的 2 个文件时，`--guided` Worker 用 `{"intent":"top_each","group_by":"directory","top":2,"rank":"largest"}`；默认模式或 CLI 用 `top` 配 `group_by`（如 `--intent top --top 2 --group-by 'directory' --rank largest`）。输出列是 `directory`、`files`、`paths`，`files` 是该组全部已扫描文件数，`paths` 才是按大小排出的该组路径。不要逐目录调用 `largest` 或 `top_each`。`paths` 少于 2 条可能只是文件大小缺失。`groups_truncated=true` 只截断展示的组，不等于扫描不完整。
- 整体 Top 与各组 Top 不同：只看所有命中合起来的前 N 名时用 `--intent top --top N`，`--guided` 下不得带 `group_by`；只有明确要每组各自前 N 名时才用 `top_each` 并给 `group_by`。`top_each` 在默认 Worker 返回 `INVALID_ARGUMENT`，引导 Worker 中 `top` 带 `group_by` 同样拒绝。
- 计数与字节不同：`count` 只给总命中数；`summary` 给总份数、目录数与总字节；`groups` 按组只给文件数；`sizes` 按组同时给文件数与字节合计。按地区比较时，用一次数组 `summary` 提交各地区完整查询，如 `{"intent":"summary","query":["file: \"D:\\Docs\\\" 华东","file: \"D:\\Docs\\\" 华南"]}`，按序读取并逐项核对 `complete`。地区不一定等于目录，不能直接把地区名当 `directory` 分组；只有确认地区与目录一一对应时才可按目录聚合。
- 精简 `summary`、`groups`、`sizes`、`top`、`top_each` 始终含 `complete`（数组 `summary` 的每一项各自含 `complete`），只有 `complete=false` 才另含 `matched`、`scanned`。`complete=true` 仅表示 `matched==scanned`。`complete=false` 时，上述汇总、分组和排名只覆盖按 Path 升序取回的 `scanned` 子集。`groups_truncated=true`、`unknown_size>0` 或 `paths` 少于 N 条都不表示扫描不完整。
- 未启用年份筛选时，`complete=false` 且 `scan_limit<250000` 可提高上限重查。到 250000 仍不完整就明确报告不完整并停止，不要反复重试或以部分子集作答。启用年份筛选时，候选超限直接返回 `SCAN_LIMIT_EXCEEDED`，无部分结果，可在范围内提高 `scan_limit`，仍失败就报告并停止。`OUTPUT_LIMIT` 按预算段处理，也无部分结果；数组 `summary` 超限时先调高整行 `max_bytes`，仍超再减少查询项数或缩小查询，不得把部分项当完整答案。
- 除下述有限补查外，已有上述判空确证即停止，不再追加确认查询；无分组 `top` 的顶层 `paths=[]` 不能单独判空。仅当结果属于完整判空且措辞是否必须整段字面仍有歧义时，才允许补查至多一次：只改未受字面约束的关键词（如“练习资料”空改查“练习”），保留范围、`file:`/`ext:` 类型、年份等其余限制与请求参数，禁删指定字样；再空即停。部分结果、错误或无歧义的空不补查。
- 先问再查的典型情况包括无法从上下文判断“2024 年文件”指名称年份还是修改年，包含或排除年份时是否保留无年份仍有歧义，“文档”未给出扩展名集合，“缺失清单”没有期望清单、对照目录或索引范围，以及取前几名时排序依据不明。确认为名称年份后用顶层年份字段，确认为修改年才用 `dm:YYYY`。上下文已明确时不重复追问。

### 两组分别统计与合并去重（`--guided`）

在指定目录中查找华东采购验收单。将“华东”“采购”“验收单”分开写，可以同时匹配“验收单-华东采购”和“华东设备采购验收单”。若用户要求连续字样，则保留原词组。

第一组包括 PDF 和 DOCX，第二组包括 DOCX 和 XLS。分别问两组各有几份、多少字节时，用第一行的数组。问两组合起来有几份、多少字节时，用第二行的并集。请将示例中的 `D:\Docs\` 替换为实际查询目录。

```jsonl
{"intent":"summary","query":["file: \"D:\\Docs\\\" 华东 采购 验收单 ext:pdf;docx","file: \"D:\\Docs\\\" 验收单 采购 华东 ext:docx;xls"],"max_bytes":16384}
{"intent":"summary","query":"file: \"D:\\Docs\\\" <<华东 采购 验收单 ext:pdf;docx>|<验收单 采购 华东 ext:docx;xls>>","max_bytes":16384}
```

例如，三种格式各命中一份时，两组各有两份，合并后共三份。两组共有的 DOCX 在合计时只算一次。

若两组都要求文件名含“供水”，第一组还要连续出现“夜间停水”，第二组还要连续出现“抢修记录”，用一个数组分别统计两组的份数和字节。保留指定的连续字样，并用空格连接各项条件。同一文件可同时计入两组。

```jsonl
{"intent":"summary","query":["file: \"D:\\Docs\\\" 夜间停水 供水 ext:pdf;docx","file: \"D:\\Docs\\\" 抢修记录 供水 ext:pdf;docx"],"max_bytes":16384}
```

## 预算、错误与示例

`max_bytes` 只计成功 JSON 加末尾 LF 的 UTF-8 字节，错误不计且不受限。下列超限均返回 `error.exit=3`，没有部分结果。Worker 会继续处理后续行。对 `all`，按下表顺序检查。

| 错误码 | 可调整项 | 处理方法 |
| --- | --- | --- |
| `SCAN_LIMIT_EXCEEDED` | 年份筛选的 `scan_limit` | 仅在允许范围内增加候选扫描上限。减小页长不会减少待筛选的候选数 |
| `RESULT_LIMIT_EXCEEDED` | `all` 的 `limit` | 命中数超过上限。仅在允许范围内调高，最大 50000 |
| `OUTPUT_LIMIT` | `max_bytes` | 在允许范围内增加预算。已允许分页时可减小页长，从原偏移重取该页 |

**必须一次取齐时，超限就报告原因，不得改成分页。** 条数或输出字节超限且允许分批时才可将 `all` 改为从偏移 0 开始的 `page`。不要跳过所需结果、降低 `scan_limit` 或缩小查询来绕过预算。引导模式数组 `summary` 的 `max_bytes` 按整条响应计算，不按单项；任一查询失败时整行只返回一个错误对象，不输出部分数组，Worker 继续处理后续行。其余错误原样报告，不自动重查。将 `$pl` 设为实际可执行路径后：

```powershell
& $pl --query 'file: "D:\Docs\" ext:pdf' --name-year 2024 --intent count --max-bytes 4096 | ConvertFrom-Json
& $pl --query 'file: "D:\Docs\"' --name-year-in '2023,2025,missing' --intent count --scan-limit 100000 --max-bytes 4096 | ConvertFrom-Json
& $pl --query 'file: "D:\Docs\"' --name-year-not-in '2024,2026' --intent paths --limit 50 --scan-limit 100000 --max-bytes 16384 | ConvertFrom-Json
& $pl --query 'file: "D:\Docs\"' --name-year-missing --intent paths --limit 50 --scan-limit 100000 --max-bytes 16384 | ConvertFrom-Json
& $pl --query 'file: "D:\Docs\"' --intent groups --group-by 'name_year' --max-bytes 16384 | ConvertFrom-Json
& $pl --query 'file: "D:\Docs\"' --intent sizes --group-by 'directory' --max-bytes 16384 | ConvertFrom-Json
& $pl --query 'file: "D:\Docs\" ext:pdf' --intent top --group-by 'directory' --top 2 --rank largest --max-bytes 32768 | ConvertFrom-Json
```

JSONL 示例中 `group_by` 是字符串，年份字段位于顶层，每行独立设置预算：

```jsonl
{"query":"file: \"D:\\Docs\\\" ext:pdf","intent":"count","name_year":2024,"max_bytes":4096}
{"query":"file: \"D:\\Docs\\\"","intent":"count","name_year_in":[2023,2025,null],"scan_limit":100000,"max_bytes":4096}
{"query":"file: \"D:\\Docs\\\"","intent":"paths","name_year_not_in":[2024,2026],"limit":50,"scan_limit":100000,"max_bytes":16384}
{"query":"file: \"D:\\Docs\\\"","intent":"count","name_year_missing":true,"scan_limit":100000,"max_bytes":4096}
{"query":"file: \"D:\\Docs\\\"","intent":"groups","group_by":"name_year","max_bytes":16384}
{"query":"file: \"D:\\Docs\\\"","intent":"sizes","group_by":"directory","max_bytes":16384}
{"query":"file: \"D:\\Docs\\\" ext:pdf","intent":"top","group_by":"directory","top":2,"rank":"largest","max_bytes":32768}
```

RC7 引导 Worker（可用 `& $pl --instance 'WorkIndex' --worker --normalize --guided` 启动）区分整体与分组排名，并可在同一行比较多个地区或其他条件的汇总。以下示例中，默认 Worker 拒绝 `top_each` 与数组 `query`，分组排名仍用带 `group_by` 的 `top`。响应中的路径与数值仅示意字段关系：

```jsonl
{"query":"file: \"D:\\Docs\\\" ext:log","intent":"top","top":3,"rank":"largest"}
{"query":"file: \"D:\\Docs\\\" ext:log","intent":"top_each","group_by":"directory","top":2,"rank":"largest"}
{"query":"file: \"D:\\Docs\\\" ext:log","intent":"groups","group_by":"directory"}
{"query":"file: \"D:\\Docs\\\" ext:log","intent":"sizes","group_by":"directory"}
{"query":["file: \"D:\\Docs\\\" 华东","file: \"D:\\Docs\\\" 华南","file: \"D:\\Docs\\\" 华东"],"intent":"summary","max_bytes":16384}
```

对应响应依次为整体 Top、每组 Top、每组份数、每组数量与字节，以及按序的 3 项 `summary` 数组（第 3 项复用第 1 项，同一行中完全相同的查询字符串只读取一次；整行共用 `max_bytes`）：

```json
{"complete":true,"paths":["C:\\Docs\\b.log","C:\\Docs\\c.log","C:\\Docs\\a.log"]}
{"complete":true,"group_count":2,"groups_truncated":false,"columns":["directory","files","paths"],"rows":[["C:\\Docs",3,["C:\\Docs\\b.log","C:\\Docs\\c.log"]],["C:\\Work",1,["C:\\Work\\a.log"]]]}
{"complete":true,"group_count":2,"groups_truncated":false,"columns":["directory","files"],"rows":[["C:\\Docs",3],["C:\\Work",1]]}
{"complete":true,"group_count":2,"groups_truncated":false,"columns":["directory","files","total_size_bytes","unknown_size"],"rows":[["C:\\Docs",3,1536,0],["C:\\Work",1,512,0]]}
[{"complete":true,"files":3,"folders":0,"total_size_bytes":1536,"unknown_size":0},{"complete":true,"files":1,"folders":0,"total_size_bytes":512,"unknown_size":0},{"complete":true,"files":3,"folders":0,"total_size_bytes":1536,"unknown_size":0}]
```

引导模式边界：`{"intent":"top","top":3,"group_by":"directory"}` 与 `{"intent":"top_each","top":2}` 均返回 `INVALID_ARGUMENT`；`top_each` 缺少 `top`、带 `limit` 等未列字段，或数组 `query` 为 1 项、9 项、空数组、非字符串、空白项时也拒绝。数组 `summary` 的 `scan_limit`、年份筛选与其他字段对整行共用；任一项失败（如某项超过 `scan_limit` 返回 `SCAN_LIMIT_EXCEEDED`）时整行只返回一个错误对象，不输出部分数组，Worker 继续处理后续行。去重只在同一行内生效，不跨行缓存，也不构成同一时点的快照。

RC6 的 `--normalize` 只用于已显式选择上述五种汇总类 intent、但仍发送 `include_meta:false` 的 Worker 客户端；与 `--guided` 同用时，`top_each` 也按 `top` 的规则忽略布尔 `include_meta:false`。先以 `& $pl --instance 'WorkIndex' --worker --normalize` 启动；默认 `--worker` 仍拒绝下列请求，普通 `--query` CLI 与 Schema 也不接受这一例外：

```jsonl
{"query":"file: \"D:\\Docs\\\"","intent":"count","include_meta":false,"max_bytes":4096}
{"query":"file: \"D:\\Docs\\\"","intent":"summary","scan_limit":50000,"include_meta":false}
{"query":"file: \"D:\\Docs\\\" ext:pdf","intent":"groups","group_by":"directory","include_meta":false}
{"query":"file: \"D:\\Docs\\\" ext:pdf","intent":"sizes","group_by":"directory","include_meta":false}
{"query":"file: \"D:\\Docs\\\" ext:pdf","intent":"top","top":2,"rank":"largest","include_meta":false}
```

边界：`include_meta:true`、`include_meta:0`、`include_meta:null`、同时夹带 `limit:50` 等未允许字段，或无 `intent` 的聚合/计数旧请求带 `include_meta:false`，在归一化 Worker 中仍返回 `INVALID_ARGUMENT`。不需要为这些合法归一化请求添加 `--include-meta`；默认 Worker、旧客户端和严格 Schema 继续按原规则工作。
