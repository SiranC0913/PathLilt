# 更新日志

## 0.9.0-dev

- 开发版本起点。
- 未设置字节预算且未按文件名年份筛选时，较短的纯 ASCII 路径直接读取 SDK 的 UTF-8 结果，并核对长度与结束符；其他路径仍沿用原 UTF-16 路径。

## 0.8.0

- 聚合时复用文件名和扩展名的分界位置。短文件名可在临时缓冲区内解析，长名称仍按需分配内存。
- 按扩展名、文件名年份分组或按文件名年份筛选汇总时，若无需排名和目录分组，仅向索引请求文件名及所需的数值属性，减少客户端内存占用。
- 按文件名年份计数时只读取名称，减少大批候选的路径传输和客户端内存占用。
- 补充分词和换序示例，区分两组分别统计与合并去重。速查中给出扩展名重叠时的查询写法。
- 实验契约新增 `result=all`。必须显式指定 `limit` 并禁止 `offset`，成功后一次取回完整的路径数组，命中数超过上限返回 `RESULT_LIMIT_EXCEEDED`。年份过滤先检查候选扫描量，再检查实际命中数，最后检查输出预算。
- 复制 SDK 文本前先标记预期终止位置，校验正文长度等于探长减一，并检查内嵌零与 UTF-16 有效性；名称、路径和聚合读取共用该检查。聚合结果长度或结尾不符时仍最多尝试四次。
- 普通 UTF-16 文本改用 SSE2 分块检查，每次处理 8 个单元；含零字符或代理项的块及其后续文本退回逐单元验证，以处理跨块代理对与报错优先级，减少逐单元检查次数。
- 已确定输出超限后，若按每单元最多 3 字节估算仍在 int 范围内，跳过后续 UTF-8 长度查询，保留路径读取与校验；更长的输入仍交给原转换函数。
- 查询速查补充混合条件示例，用数组 `summary` 分别统计两个可重叠的集合，并保留各自指定的连续字样。
- 展示的分组数不超过总组数一半时，先用堆选出需展示的组，再按原规则排序。

## 0.7.0

- 新增可选实验接口 `--worker --contract`，支持分项比较、去重合计、分组、排名和分页。
- `page` 的 `matched` 给出命中总数，旧入口的 `include_meta` 仅提供分页信息。无年份时含目录，带年份时仅统计过滤后的文件。
- 索引在请求间可变化，无快照。`page` 可能断页、重复或等量替换。按 `next_offset` 续页，异常重查一次，仍异常报告不完整。
- 默认 Skill 使用引导 Worker，区分文件名年份、修改年份和连续字样。年份集合改为单次迭代，超出扫描上限会返回错误。
- 示例：`{"result":"page","where":"ext:pdf","limit":50,"offset":0}`。支持范围：Windows x64 与 Everything 1.5。

## 0.7.0-rc.1（发布候选版）

- 新增 `--worker --contract`，使用 `result` 和 `where` 选择查询。多条件支持并集和分项比较，分组使用 `by`。
- `result=page` 返回过滤后的总数、当前页路径及续页偏移。索引在请求间可以变化。
- 扩展离线、真实索引和错误恢复检查。

## 0.6.0-rc.7（发布候选版）

- 版本标识更新为 `0.6.0-rc.7`。JSONL Worker 新增 `--guided` 启动选项，可与 `--instance`、`--normalize` 同用；普通 CLI、默认 Worker 和既有请求 Schema 不变。
- 仅在引导 Worker 中，`intent=top` 禁止 `group_by`，新增必填 `group_by` 的 `intent=top_each` 表示各组分别排名。两者均必填 `top`，可设 `rank` 与 `scan_limit`；`top_each` 可设 `group_limit`，均不接受 `limit`。
- 仅在引导 Worker 中，显式 `intent=summary` 的 `query` 可传 2..8 个字符串组成的数组，其他字段由各项共用。响应按输入顺序返回由各项精简 `summary` 组成的 JSON 数组；同一行相同查询字符串只读取一次，整行共用 `max_bytes`，任一项失败时整行只返回一个错误对象。
- 数组 `summary` 不跨行缓存，也不提供快照语义。默认 Worker 仍拒绝 `top_each` 与数组 `query`。
- 公开烟测增加 `--guided` 的离线参数拒绝检查，并在 `-Live` 中核对整体 `top`、`top_each`、有序数组 `summary` 与默认 Worker 等价基线的一致性。
- 支持范围仍以 Windows x64 与 Everything 1.5 为限，其他系统、架构或 Everything 版本未验证。

## 0.6.0-rc.6（历史记录）

- 精简 Skill 核心说明，说明何时先索要对照清单、何时直接检索，以及如何一次完成各目录的排名。
- JSONL Worker 新增启动选项 `--worker --normalize`。仅当请求显式给出 `intent` 为 `count`、`summary`、`groups`、`sizes` 或 `top`，且顶层 `include_meta` 为 JSON 布尔值 `false` 时，Worker 在检查类型和重复字段后、检查意图允许的字段前忽略该字段。其他输入仍按原规则处理：`include_meta:true` 与非布尔值不获放宽，无显式 `intent` 的聚合请求仍拒绝 `include_meta:false`，`paths`、`latest`、`largest` 继续遵循原有规则，未允许的字段组合仍被拒绝。
- 默认 `--worker` 的严格校验保持不变，`pathlilt/references/request.schema.json` 也保持不变；按该 Schema 预检时仍须省略上述五个 intent 的 `include_meta`。
- 公开烟测为 `--worker --normalize` 增加离线无效实例断言与 Live 等价断言。离线检查确认目标请求通过参数校验后返回 `EVERYTHING_NOT_RUNNING`，严格模式仍返回 `INVALID_ARGUMENT`；Live 检查确认归一化请求与严格模式下的等价请求返回相同 JSON。
- 支持范围仍以 Windows x64 与 Everything 1.5 为限，其他系统、架构或 Everything 版本未验证。

## 0.6.0-rc.5（历史记录）

- 版本标识更新为 `0.6.0-rc.5`。本版面向 GitHub 开源预发布用户，可从公开源码构建、试用并反馈问题。
- 原生协议与 `0.6.0-rc.3`、`0.6.0-rc.4` 一致。CLI 参数、JSONL Worker 字段、请求校验、年份筛选、输出结构、错误码与退出码均未改变，已有 RC3 或 RC4 调用无需调整。
- Skill 区分中文泛称、连续字样和完整文件名。仅在完整空结果存在词义歧义时，允许保留范围、类型和年份条件补查一次。
- 明确各意图允许的参数。聚合请求须省略 `include_meta`，包括值为 `false` 的情况。
- 公开导出白名单加入 `pathlilt/references/request.schema.json`；打包 Skill 时，该文件与 `queries.md` 一起进入 `references/`。
- 公开文档补充从 GitHub 获取源码、构建、打包、安装与限制说明。公开烟测保留既有离线与 `-Live` 用例，版本断言更新为 `PathLilt 0.6.0-rc.5`。
- 支持范围以 Windows x64 与 Everything 1.5 为限，其他系统、架构或 Everything 版本未验证。

## 0.6.0-rc.4（历史记录）

- 版本标识为 `0.6.0-rc.4`。
- 对外内容修订查询决策与成本指引。原生协议与 `0.6.0-rc.3` 一致，CLI 参数、JSONL Worker 字段、请求校验、年份筛选、输出结构、错误码与退出码均未改变；已有 RC3 调用无需调整。
- 公开烟测保留既有离线与 `-Live` 用例，版本断言为 `PathLilt 0.6.0-rc.4`。
- 当时记录的验证范围为 Windows x64 与 Everything `1.5.0.1424b`。

## 0.6.0-rc.3（历史记录）

- 版本标识为 `0.6.0-rc.3`。
- 所有模式新增互斥的顶层筛选字段 `name_year_in` 与 `name_year_not_in`，与既有 `name_year`、`name_year_missing` 四选至多一，旧行为不变。集合接受 1..201 个不同的整数（`1900..2099`）或 `null`，如 `[2023,2025,null]`。
- `name_year_not_in` 默认保留无年份文件，仅集合含 `null` 时排除无年份文件。CLI 新增 `--name-year-in` 与 `--name-year-not-in`，列表用逗号分隔的年份或 `missing`，不接受空格、前导零或空项。
- 新增筛选沿用先完整取候选、本地筛选、再分页或聚合的路径。候选超过 `scan_limit` 时仍返回 `SCAN_LIMIT_EXCEEDED` 与退出码 `3`，不返回部分结果。

## 0.6.0-rc.2（历史记录）

- 版本标识为 `0.6.0-rc.2`。
- 新增年份筛选。CLI 支持 `--name-year N` 和 `--name-year-missing`，JSON 请求支持互斥的顶层字段 `name_year`（整数 `1900..2099`）与 `name_year_missing`（仅接受 `true`）。
- 年份筛选适用于全部 intent、聚合和旧查询接口，现有必填 `query` 不变。启用后目录永不命中，并保留原 SDK 查询和排序，先完整取得候选，再本地过滤，之后完成分页、计数、聚合或排名。
- 启用年份筛选时，`scan_limit` 默认 `100000`，显式范围为 `1..250000`，非聚合请求仅在有年份筛选时可设置。候选超过上限时返回 `SCAN_LIMIT_EXCEEDED` 和退出码 `3`，不返回部分答案。
- 未启用年份筛选时，旧接口的查询、排序、聚合和输出行为保持不变。
- 烟测保留 CLI 与 Worker 离线检查、`-Live` 原有合成样本和安全清理，并增加年份筛选、目录排除、候选上限与失败关闭检查。
- 公开文档和烟测统一使用产品名称与通用临时标识，来源清单指向 `deps/sources.csv`。
- 当时记录的验证范围为 Windows x64 与 Everything `1.5.0.1424b`，其他环境未验证。
