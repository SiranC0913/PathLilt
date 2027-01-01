# 参与 PathLilt

请先阅读 [README.md](README.md)，从当前分支构建并测试。已验证的环境为 Windows x64 与 Everything 1.5。

## 报告故障

- 使用[故障报告模板](.github/ISSUE_TEMPLATE/bug_report.md)，给出程序的 `--version` 实际输出、最小复现、预期与实际、退出码及错误码。
- 说明是否使用年份筛选、`--name-year`、`--name-year-missing`、`--name-year-in`、`--name-year-not-in`、`name_year`、`name_year_missing`、`name_year_in`、`name_year_not_in` 或 `scan_limit`，以及问题是否涉及 `SCAN_LIMIT_EXCEEDED`。
- 说明是否稳定复现、使用命令行还是 JSONL Worker、是否启用 `--normalize` 或 `--guided`，以及是否只在特定 Everything 实例或索引状态下出现。
- 若问题涉及 `pathlilt/references/request.schema.json` 或 `include_meta:false`，请注明是否同时用默认 `--worker` 与 `--worker --normalize` 复现，并附脱敏后的最小请求与实际响应。
- 若问题涉及 `top`、`top_each` 或数组 `summary`，请注明 Worker 是否带 `--guided`，并附脱敏后的最小请求、各项顺序或整行错误响应。
- 只提交脱敏后的合成路径和最小输出。不要公开真实目录、用户名、主机名、内部共享路径、令牌、截图、Everything 配置或索引文件。
- 仅在确认可以查询真实索引时运行 `pwsh -File ./smoke-test.ps1 -Live`，并只报告结果摘要。

## 修改约定

- 旧入口保留必填的 `query`。稳定的 `--worker --contract` 独立使用 `result` 和 `where`，保持既有请求的输出结构、错误码、分页和预算语义。未启用年份筛选时，不改变 CLI、Worker、旧查询、完整聚合、精简 intent、排序、完整性、错误码、退出码或输出上限语义。
- `fields` 只用于列表。应验证未选择字段时的原始路径响应、选择顺序、重复列、未知值、UTC 时间和 `max_bytes` 恰好足够及少一个字节时的行为。修改 PowerShell 脚本时，同时检查 JSON 文本、对象管道和目录范围。
- `--normalize` 仅作为 `--worker` 的启动选项。归一化只忽略显式 `intent` 为 `count`、`summary`、`groups`、`sizes` 或 `top` 且顶层 `include_meta` 为 JSON 布尔值 `false` 的成员；不得扩大到其他值类型、`include_meta:true`、无显式 intent 的聚合请求、其他未允许字段或缺失的必填参数，也不得改变其他 intent 的既有规则。
- 默认 `--worker` 保持严格拒绝。`pathlilt/references/request.schema.json` 不因 `--normalize` 变化，仍按原始请求校验并拒绝上述五个 intent 的 `include_meta`；按 Schema 预检时继续省略该字段。
- `--guided` 仅作为 `--worker` 的启动选项，可与 `--instance`、`--normalize` 同用。引导 Worker 中，`top` 禁止 `group_by`，`top_each` 必须提供 `group_by` 并沿用 `top` 的其他规则；与 `--normalize` 同用时，`top_each` 的布尔 `include_meta:false` 按 `top` 处理。默认 Worker、普通 CLI 和既有 Schema 不识别 `top_each`。
- 引导 Worker 的显式 `summary` 可接受 2..8 个字符串组成的 `query` 数组，其他字段由各项共用，响应按输入顺序返回由各项精简 `summary` 组成的 JSON 数组。相同行内相同查询字符串只读取一次；整行共用 `max_bytes`，任一项失败时整行只返回错误对象。不得引入跨行缓存或把结果表述为快照。
- 年份筛选使用四选至多一的 `name_year`（`1900..2099`）、仅接受 `true` 的 `name_year_missing`、`name_year_in` 与 `name_year_not_in`。集合必须是 1..201 个不同的整数（`1900..2099`）或 `null`；排除默认保留无年，集合含 `null` 才排除无年。同一规则统一覆盖全部 intent、聚合和旧接口。
- CLI 集合参数只接受以逗号分隔的年份或 `missing`，不允许空格、前导零或空项。
- 启用年份筛选时，只命中文件，目录永不命中。先完整取得候选（含目录），再本地过滤，之后分页、计数、聚合或排名。候选超过 `scan_limit` 时必须失败关闭并返回 `SCAN_LIMIT_EXCEEDED` 与退出码 `3`，不得返回部分答案。
- 保持 `scan_limit` 默认 `100000`、显式范围 `1..250000`。非聚合请求仅在年份筛选生效时允许显式设置。
- 保持只读行为、中文路径的 UTF-8 处理以及文档、Skill 与实现的一致性，不把未经验证的环境、性能、调用次数或成本收益写成事实。
- `pathlilt/references/request.schema.json` 属于公开导出白名单。修改它时必须与原生请求解析、Worker 文档及烟测保持一致，不得声明尚未实现或未验证的字段、类型、组合或默认值。
- 不引入隐藏的联网、遥测、日志或持久缓存。依赖版本、构建校验值、SDK 工作副本补丁与来源清单必须保持一致，第三方来源清单位于 `deps/sources.csv`。
- 面向使用者的可见变化写入 [CHANGELOG.md](CHANGELOG.md)。公开内容不得包含个人信息、内部目录、真实用户路径或对未验证能力的断言。

## 本地检查

按 [README.md](README.md) 从公开源码构建后，在源码根目录运行不查询真实索引的默认检查：

```powershell
pwsh -File ./smoke-test.ps1
```

默认烟测检查 `PathLilt 0.10.0-dev` 版本输出、连接诊断参数、列表字段、结果契约、CLI 与 Worker 的离线行为，以及使用无效实例验证的严格/归一化差异和 `--guided` 参数边界。`-Live` 会在本机临时目录创建并清理合成文件与年份样本，再查询本机 Everything 当前索引，并核对 `--worker --normalize`、整体 `top`、`top_each` 与数组 `summary` 的等价基线结果。确认可以访问该索引时运行：

```powershell
pwsh -File ./smoke-test.ps1 -Live
```

改动涉及协议路径、`request.schema.json`、`--normalize` 或 `--guided` 时，还应自行核对 CLI 与 Worker 的请求校验、严格默认、归一化与引导边界、年份过滤顺序、目录排除、`scan_limit` 失败关闭、聚合完整性、intent 精简结果、整行 `max_bytes`、整行错误和 `OUTPUT_LIMIT` 行为。不要提交可执行文件、下载缓存、打包目录、测试日志或机器专属配置。

## 许可与隐私

PathLilt 自有代码采用 MIT 许可证。提交贡献即表示同意按该许可纳入本项目，请保留版权声明，并确保 `deps/sources.csv` 中的第三方来源、版本、版权和许可信息准确。不要移除第三方许可材料。

贡献内容不得包含凭据、个人数据或真实用户路径。问题描述、验证数据与测试样例都应可公开复现，并使用合成路径脱敏。
