# 更新日志

## 0.6.0-rc.6（发布候选版）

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
