# 在第二台 Windows 电脑上验证 PathLilt

想知道下载后能不能用，先走 **A**。想验证下一版的新增功能，再用另一个空目录走 **B**。两条路线各自独立，不用从原电脑复制程序、配置、依赖缓存或索引。

| 路线 | 程序来源 | 配套测试 | 能验证什么 |
| --- | --- | --- | --- |
| [A 正式版](#a-正式版) | v0.9.0 技能包 | v0.9.0 标签下的脚本 | 发行包校验、启动、检索、统计和清单 |
| [B 开发版](#b-开发版) | 在新电脑构建主分支 | 同一份源码里的脚本 | 构建与打包、连接诊断、字段选择，另可测对象管道 |

**合格标准**是对应路线的校验和版本检查通过、离线测试通过、实时测试也通过。只测 A 不能证明 B 可用。缺少实时测试时，请记为“离线通过，实时未测”。

## 开始前

1. 使用一台 Windows x64 电脑和普通用户账户。安装 [PowerShell 7](https://learn.microsoft.com/zh-cn/powershell/scripting/install/install-powershell-on-windows)，建议 7.5 或更新版本。在开始菜单打开 **PowerShell 7**，遇到 5.1 请换窗口。
2. 从 [voidtools](https://www.voidtools.com/downloads/) 获取 Everything **1.5 x64**，启动后等首次索引完成。在“帮助 → 关于”记录完整版本号。只做离线测试可以先跳过这一步。
3. 在本机新建一个空目录，例如 `D:\PathLiltCheck\A`。没有 D 盘就选其他可写位置。用资源管理器打开该目录，在地址栏输入 `pwsh` 并回车。每条路线都在自己的窗口内按顺序执行，**一个代码块一次，报错就停**。

```powershell
$PSVersionTable.PSVersion.ToString()
[Runtime.InteropServices.RuntimeInformation]::OSArchitecture
[IO.Path]::GetTempPath()
```

前两行应显示 7.x 和 `X64`。最后一行是实时测试写入样本的位置，只在本机查看。以下步骤直接运行测试目录中的程序，不要求安装到智能体。

## A 正式版

从 [v0.9.0 发布页](https://github.com/SiranC0913/PathLilt/releases/tag/v0.9.0) 获取前两个文件，再取第三个文件。将三者保存在刚才的空目录中，保留原文件名。

- [PathLilt-0.9.0-skill-win-x64.zip](https://github.com/SiranC0913/PathLilt/releases/download/v0.9.0/PathLilt-0.9.0-skill-win-x64.zip) 是带程序的技能包。页面自动生成的 Source code 不含已编译的程序。
- [PathLilt-0.9.0-SHA256SUMS.txt](https://github.com/SiranC0913/PathLilt/releases/download/v0.9.0/PathLilt-0.9.0-SHA256SUMS.txt) 用来核对 ZIP。
- 打开 [v0.9.0 的 smoke-test.ps1](https://github.com/SiranC0913/PathLilt/blob/v0.9.0/smoke-test.ps1)，点击 **Download raw file**。测试脚本单独下载，保留原始字节。请勿保存网页或复制粘贴脚本正文。

先校验 ZIP 和脚本，再解压。脚本的校验值对应上面标签中的原始文件。已有 `release` 目录时，请换一个空目录重来。

```powershell
& {
    $ErrorActionPreference = 'Stop'
    $zip = 'PathLilt-0.9.0-skill-win-x64.zip'
    $sum = Get-Content -LiteralPath 'PathLilt-0.9.0-SHA256SUMS.txt' -Raw
    $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
    if ($sum.Trim() -ine "$hash  $zip") { throw '技能包 SHA-256 不符' }
    $testHash = (Get-FileHash -LiteralPath '.\smoke-test.ps1' -Algorithm SHA256).Hash
    if ($testHash -ine '381EC7F9ED32FF5F7FAD4A895C6CA98467EC9E01AB502C63B19EA4736346E9D2') {
        throw '测试脚本 SHA-256 不符'
    }
    if (Test-Path -LiteralPath '.\release') { throw '解压目录已存在' }
    Expand-Archive -LiteralPath $zip -DestinationPath '.\release'
    "校验通过，ZIP SHA-256 = $hash"
}
```

```powershell
$kit = (Resolve-Path -LiteralPath '.\release\pathlilt' -ErrorAction Stop).Path
$pl = Join-Path $kit 'bin\pathlilt.exe'
& $pl --version
```

看到 **`PathLilt 0.9.0`** 后直接跳到[共同测试](#共同测试)。此版可用实验性的 `--worker --contract`，没有 `--doctor`、`--fields` 或 PowerShell 包装脚本。

## B 开发版

另开一个空目录，例如 `D:\PathLiltCheck\B`，按“开始前”的方法打开新窗口。准备 [Git for Windows](https://git-scm.com/download/win) 和 [Zig 下载页](https://ziglang.org/download/)中 **0.13.0 的 Windows x86_64** 压缩包。完整解压 Zig，保留旁边的库目录。

```powershell
git clone --depth 1 --branch main https://github.com/SiranC0913/PathLilt.git source
```

克隆成功后进入源码根目录。记下提交号，因为 `main` 会继续变化。如需复测同一提交，先确认取到的提交号一致。

```powershell
Set-Location -LiteralPath '.\source' -ErrorAction Stop
git rev-parse HEAD
Select-String -LiteralPath '.\pathlilt\SKILL.md' -Pattern '^  version:'
```

下文针对 **`0.10.0-dev`**。若版本已变，请按该提交的 README 和测试脚本核对。把下一段第一行的路径改成刚解压出的 `zig.exe` 实际路径。

```powershell
$zig = 'D:\Tools\zig-windows-x86_64-0.13.0\zig.exe'
& $zig version
```

只有输出 `0.13.0` 才继续。第一次构建需要联网获取缺少的 Everything SDK3 和 yyjson，构建脚本会校验依赖的 SHA-256。`-Fetch` 不负责安装 Zig。

编译时可能看到来自 `Everything3.c` 的指针类型警告。若命令正常结束，可继续打包和测试。若显示 `compilation failed`，先处理构建错误。

```powershell
.\native\build.ps1 -Fetch -Zig $zig
```

```powershell
.\native\package-skill.ps1 -Destination .\outputs\pathlilt
```

```powershell
$kit = (Resolve-Path -LiteralPath '.\outputs\pathlilt' -ErrorAction Stop).Path
$pl = Join-Path $kit 'bin\pathlilt.exe'
& $pl --version
(Get-FileHash -LiteralPath $pl -Algorithm SHA256).Hash
```

预期为 **`PathLilt 0.10.0-dev`** 及本次程序的 SHA-256。请用它记录本次构建，勿拿它和 A 的 ZIP 校验值比较。打包要求使用新目录，重复测试已有包可直接进入下一节。

## 共同测试

此时当前目录应有与程序同版本的 `smoke-test.ps1`，变量 `$pl` 指向本轮程序。脚本会核对版本。A 留在下载目录，B 留在 `source` 根目录。

### 1. 离线测试

```powershell
.\smoke-test.ps1 -Exe $pl
```

预期最后出现 `Offline smoke test passed (use -Live to test the local Everything index).`。此步骤检查命令行、请求格式、错误响应和 Worker 恢复，不要求关闭正在运行的 Everything。

### 2. 实时测试

只有在允许查询这台电脑的本地索引、Everything 1.5 已运行且索引覆盖临时目录时才执行。测试会在 `[IO.Path]::GetTempPath()` 下新建随机命名的 `pathlilt-smoke-…` 子目录，写入带中文名的合成样本。它先等 4 个普通文件，再等 3 个带年份的文件和 1 个带年份的目录，两次各最多等约 30 秒。结束时会尝试清理自己创建的文件和目录。

使用默认实例时，两条路线都运行下面的命令。

```powershell
.\smoke-test.ps1 -Exe $pl -Live
```

预期最后出现 **`Smoke test passed, including live index checks.`**。这说明程序能访问本机索引，并通过样本上的中文检索、计数、年份筛选、分页和一次取齐等检查。它无法证明所有磁盘都已纳入索引，也不保证跨页快照。

**仅使用命名实例时**，B 请跳过上面的默认实例命令，改用以下两行，把 `WorkIndex` 换成实际名称。A 的配套脚本只测默认实例。若只有命名实例，请将 A 的实时测试记为未测。

```powershell
& $pl --instance 'WorkIndex' --doctor
.\smoke-test.ps1 -Exe $pl -Live -Instance 'WorkIndex'
```

### 3. 开发版可选检查

仅 B 使用。默认实例的诊断应返回 `{"ok":true,"instance":"default","search":true}`。命名实例对应 `"named"`，不会返回真实名称。

```powershell
& $pl --doctor
```

若使用 PowerShell 7.5 及以上，并且 Everything 也索引了打包目录，可用包自带的 `SKILL.md` 验证对象管道。命名实例请在调用脚本时加上 `-Instance '实际名称'`。

```powershell
$find = Join-Path $kit 'scripts\Find-PathLilt.ps1'
& $find -Root $kit -NoRecurse -Type File -Query 'wfn:"SKILL.md"' -Fields name,size_bytes,date_created -AsObject |
    Format-Table -AutoSize
```

应只显示一行 `SKILL.md`，列名为 `name`、`size_bytes` 和 `date_created`。可和资源管理器里的文件大小（字节）核对。索引缺失的大小或时间可为空。

## 遇到问题

| 现象 | 下一步 |
| --- | --- |
| 找不到文件、校验值不同 | 检查当前目录、扩展名、重复下载的文件名及版本。校验失败就停止，重新从对应标签获取文件 |
| 无法运行脚本 | 确认使用 PowerShell 7，查看设备的脚本运行政策。若受组织管理，按组织流程处理，勿关闭系统保护 |
| `Unexpected version` 或不支持某个参数 | 用 `& $pl --version` 核对程序和脚本来源。不要把主分支脚本用于正式包 |
| 构建下载失败或依赖校验失败 | 核对 Zig 版本及到 GitHub、raw.githubusercontent.com 的连接。用干净目录重试，保留校验。记录首条错误 |
| `EVERYTHING_NOT_RUNNING` 或 `Live doctor failed` | 确认 Everything 1.5 已启动、实例正确。B 可先单独跑诊断。连接成功也需检查索引范围 |
| `Timed out waiting` 或查询没有结果 | 在 Everything 界面检查临时目录所在卷、目录和文件类型是否被排除。等索引就绪再试。测试退出后样本通常已被清理 |
| 只在对象管道没有结果 | 核对 PowerShell 版本，确认 Everything 能找到本轮包根目录的 `SKILL.md`。打包目录与临时目录可能不在同一卷 |

## 记录与清理

每条路线各留一份记录。若需要[报告问题](../.github/ISSUE_TEMPLATE/bug_report.md)，只分享脱敏结果，不要粘贴真实路径、用户名、实例名、完整日志、索引或截图。

```text
日期 ____    路线 A / B ____
Windows 版本与架构 ____    PowerShell 版本 ____
Everything 完整版本 ____    实例（默认或命名）____    临时目录已索引 ____
PathLilt --version ____
A  ZIP SHA-256 ____    脚本校验 ____
B  提交号 ____    Zig 版本 ____    程序 SHA-256 ____
离线测试 ____    实时测试 ____    B 对象管道 ____    （通过、失败或未测）
失败步骤 ____    首个错误码或脱敏报错 ____    重试结果 ____
```

- 只做验证时，关闭测试窗口，确认专用目录里没有自己的其他文件，再用资源管理器移除这次新建的目录。若测试中断，逐个核对残留样本目录后再清理，不要清空整个临时目录。
- 如要保留 Skill，先把 `$kit` 指向的整个 `pathlilt` 文件夹复制到测试目录之外。将智能体技能目录里的同名旧文件夹完整备份到扫描范围之外，再把新文件夹放到原位置，保留 `SKILL.md` 和 `bin` 的相对位置。重新打开智能体并核对新位置的程序版本。需要回退时移走新文件夹，恢复原备份。

[返回项目首页](../README.md) · [查询速查](../pathlilt/references/queries.md) · [参与开发](../CONTRIBUTING.md)
