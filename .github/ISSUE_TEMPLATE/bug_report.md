---
name: 故障报告
about: 报告正式版或源码构建的问题
title: "[故障] "
labels: bug
assignees: ""
---

感谢反馈。请在提交前移除真实路径、用户名、主机名、内部共享路径、令牌和完整原始日志，示例请使用合成路径。

## 环境

- Windows 版本与架构（例如中文 Windows 11 x64）：
- Everything 版本（验证范围为 Windows x64 与 Everything `1.5.0.1424b`，其他环境请注明）：
- `& $pl --version` 的实际输出：
- 使用方式：命令行 / `--worker` / `--worker --normalize` / `--worker --guided` / `--worker --normalize --guided` / `--worker --contract` / `--doctor` / `Find-PathLilt.ps1` / 打包 Skill / 源码构建：
- 如涉及字段选择或对象输出，请注明字段、PowerShell 版本及是否使用 `-AsObject`：
- 实例：默认实例 / 命名实例（请用合成名称）：
- 是否使用 `--worker --normalize`，或请求中显式出现 `include_meta:false`；问题是否仅在归一化模式下出现：
- 是否使用 `--worker --guided`；问题是否涉及 `top`、`top_each`、数组 `query`、重复查询、整行 `max_bytes` 或整行错误：
- 是否使用年份筛选、`--name-year`、`--name-year-missing`、`--name-year-in`、`--name-year-not-in`、`name_year`、`name_year_missing`、`name_year_in`、`name_year_not_in` 或 `scan_limit`：

## 复现步骤

1.
2.
3.

最小命令或合成 JSONL 请求：

```powershell

```

## 预期与实际

- 预期结果：
- 实际结果：
- 复现频率：每次 / 偶发 / 仅一次
- 是否仅在 `-Live`（本地创建并清理临时合成文件与年份样本）或特定索引状态下出现：

## 退出码与错误

- 进程退出码：
- `error.code`（如有）：
- `error.exit`（如有）：
- 是否出现 `SCAN_LIMIT_EXCEEDED`、`RESULT_LIMIT_EXCEEDED` 或 `OUTPUT_LIMIT`：
- 可公开的最小脱敏输出或错误对象：

## 已做检查

- [ ] 已阅读 README.md 的验证范围与限制
- [ ] 已运行默认烟测，并记录通过或失败（不要粘贴含敏感信息的原始输出）
- [ ] 已确认问题可在所填版本复现
- [ ] 已移除真实路径、账号、主机名、凭据及无关的 Everything 数据

补充说明：
