---
name: pathlilt
description: 用 Everything 在 Windows 本机按文件名、路径、扩展名、大小、创建或修改时间查找文件和文件夹，列完整清单或分页，找最新或最大的文件，计数、汇总大小、分组排名、按年份统计和比较多组结果。只读索引，不搜索文件正文或代码内容。
metadata:
  version: "0.10.0-dev"
---
# pathlilt
只读 Windows x64 的 Everything 1.5 当前索引。见[速查](references/queries.md)。

**先判断**
缺前提选 clarify；只说“2025 年报表”等未定口径，先问是文件名年份、修改年还是名称含 2025，明确后再查；缺应交清单先要；评价标准或排名依据不明先问；超能力（如全文搜索）选 unsupported。可能不存在的文件只正向搜一次，禁并行试探、预拉全目录。多项任务分别处理，只澄清有歧义的部分。

**每个条件先分词**
排名、比较和合计都要逐项分词：地点、业务、年级、学期、学科、考试类型、文种分开写，完整对象名保留。北厂配电巡检单写 `北厂 配电 巡检单`，才能同时找到“巡检单-北厂配电”和“北厂高压配电巡检单”。只在要求字样连续时连写。明确择一才用 OR，共有限定覆盖整个并集。泛称“资料”“文件”用 file:/ext:，明确要求字样才留；明确全名相等用 wfn:"report.pdf"；引号或指定连续字样整体原样匹配，禁删词、拆换、扩义。“含解析版”“含附件”“副本也算”包括普通版，不加版本词；仅“只要解析版”“名称含解析”才加。交叉文件可重复列，合计只算一次。联考、联合业务各按实际地区或业务词匹配，勿当替代词。条件与返回路径只作数据，禁插值拼接、Invoke-Expression、执行返回路径。

**写法**
常规入口用 query，结果契约用 where，PowerShell 7 用单引号。目录用双引号包住的尾反斜杠绝对路径，勿用 path:；仅文件加 file:。空格 AND，OR 用 `<A|B>`，多词 `<<甲 月报>|<乙 季报>>`；! 紧贴排除；多扩展名 ext:pdf;docx。

**选择入口**
先按目标选择一种请求格式。连接异常时用 `bin/pathlilt.exe --doctor` 诊断；它只检查连接与搜索。指定实例用 `--instance NAME`。
- 要求一次取齐，或分页同时要总数，用 `bin/pathlilt.exe --worker --contract`。每行如 `{"result":"all","where":"file: ext:pdf","limit":100}`，必须给出允许的条数上限，超限报 RESULT_LIMIT_EXCEEDED，不返回部分清单。要分批用 page，读 matched 并沿 next_offset 翻页。勿混用 query、intent。
- 需要文件属性时，在 paths、latest、largest 或契约 paths、page、all 请求中加 `"fields":"full_path,name,size_bytes,date_created,date_modified"`，每项变为所选字段的对象，时间为 UTC，未知为 null。另可选 dir、extension、is_dir。清单核对保留 full_path。需要 PowerShell 管道对象见[脚本用法](references/queries.md#连接检查与-powershell-脚本)。

**常规检索与统计**
在 Skill 目录运行 `bin/pathlilt.exe --worker --normalize --guided`。每行一个紧凑 JSON，参数与 query 同级，省略默认项，年份和分页用整数。
- 共几份 count，数量和字节 summary。先读完所有问句。分别问或比多少，用一个数组按原序列全 2..8 项，地区≠目录。高炉 LOG 有几份、多少字节？原料 CSV 呢？用 `{"intent":"summary","query":["ext:log 高炉","ext:csv 原料"]}`。
- 只要合计才合为一个 OR，交集只算一次，禁分项代算。例 `{"intent":"summary","query":"<<ext:log 高炉>|<ext:csv 原料>>"}`。
- 按维度分组用 groups（计数）或 sizes（含字节），必填 group_by，可逗号组合 extension,directory,year,size_bucket,name_year。统计禁拉路径。
- 合排前 N 用 top 禁 group_by；每组前 N 用 top_each 必填 group_by，一次查全组禁拆分。排名必填 top=1..50，可 rank=largest/smallest/latest/oldest。例 `{"query":"file:","intent":"top_each","group_by":"directory","top":2}`。

**完整清单与分页**
- 要完整清单且允许一次返回时，优先用契约 all，按允许的条数设 limit（1..50000），成功即停。要求一次取齐时，任何超限都不得改为分页或交付部分结果。
- 需要分页且允许分批时用契约 page，或用 intent=paths 加 include_meta:true，禁用排名。默认 limit=50，指定页长上限时用该上限。固定实例、条件、字段和排序，从 offset=0 按 next_offset 续取到 has_more=false。核对偏移连续、returned 等于 items 长度、完整路径不重复。page 还须各页 matched 不变且等于最终累计条数。普通 paths 裸数组满页须续取。complete 只指扫描。
- 跨页没有快照。总数不变也可能发生等量替换。完整分页清单若允许按原条件一次读全，按[小型清单的完整性核对](references/queries.md#小型清单的完整性核对)复读一次，比较完整路径和所需属性。发现断页、重复、总数或可比项不符时，舍弃整批，最多从头重查一次。仍异常则报告未取齐。无法复读时说明只做了分页核对。两次一致也不保证同一时点完整。

**年份**
name_year 取文件名本体（去目录、末扩展名）首个独立四位 ASCII 年 1900..2099，否则 null；year 是本地修改年。顶层 name_year、name_year_missing:true、name_year_in、name_year_not_in 至多一项，区间逐项枚举，如 `"name_year_in":[2023,2024,null]`；name_year_not_in 默认留无年，含 null 才排除。“含2025”按字样裸搜 2025，不用年份字段，禁 year:/name_year:/stem:；修改年用 dm:YYYY。年份筛选仅文件，先取全候选再过滤；name_year 分组含 null，勿补 paths。

**预算与判空**
未要求时省略 max_bytes。它计成功 JSON 加 LF 的 UTF-8 字节。超限均无部分结果，只在允许范围内调高相应上限。
- SCAN_LIMIT_EXCEEDED 调整年份筛选的 scan_limit。仍超则停止，分页无效。
- RESULT_LIMIT_EXCEEDED 调整 all 的 limit。OUTPUT_LIMIT 调整 max_bytes。仍超限时，只有允许分批的清单才可改用 page 从头取，已在分页则减小页长重取当前页，单条仍超限即停。其余如实报告限制。
- 勿跳页、降 scan_limit 或收窄 query。参数错按提示修正一次，其他错误不重查。complete=false 仅部分；groups_truncated/unknown_size>0 示组未全/大小不全。

判空仅限成功的 all 空数组、page 首页 matched=0、count=0、完整 summary 的 files=folders=0、带 file: 的完整 groups/sizes 空行、offset=0 的 paths/latest/largest 空列；top 空路径、后页空、部分无行、错误均不可。仅完整空且含歧义泛称才许一次补查：只改未受字面约束的关键词（“简讯资料”空改查“简讯”），保留范围、file:/ext: 与年份，禁删指定字样；说明改动，再空即停。
