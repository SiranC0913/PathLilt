---
name: pathlilt
description: Windows 文件查询、计数、分组、大小与排名（Everything）。
metadata:
  version: "0.7.0-rc.1"
---
# pathlilt
只读 Windows x64 上 Everything 1.5 的当前索引，按名称、路径与属性查询。见[速查](references/queries.md)。

**年份不明确先问（clarify）**
只说“2025 年报表”等年份未指定口径时，第一步必须问用户按文件名年份、修改年还是名称含 2025，等明确后再查。

**先判断**
缺前提选 clarify，缺交核对先索要应交清单，评价标准或排名依据不明先问。超出能力（如全文搜索）选 unsupported。找可能不存在的文件也只正向搜一次，禁并行试探或预拉全目录。严格保留题号，各题独立，澄清只改对应题，已有完整结果禁复查。

**范围与词项**
query 必填，PowerShell 7 用单引号。目录写双引号包住的尾反斜杠绝对路径，勿用 path:；仅文件加 file:。空格 AND，OR 用 `<A|B>`，多词用 `<<甲 月报>|<乙 季报>>`；! 紧贴排除；多扩展名 ext:pdf;docx。

明确全名相等用 wfn:"report.pdf"；引号与指定连续字样原样整体匹配，禁删词、拆换、扩义。其余分开地区、年级、学期、学科、考试类型、文种，业务范围和完整对象之间必须留空格，空格 AND，可换序插字：`朝阳 高二 下学期 英语 期末 试卷`（勿粘连成 期末试卷）、`采购 验收单`、`差旅 申请表`。保留完整对象“验收单”“申请表”。“含解析版”“含附件”“副本也算”包括普通版，不加版本词。仅“只要解析版”“名称含解析”才加。文件、资料、文档、图片、照片等类别词用 file:/ext:，明确要求字样才留。各条件独立，交叉文件分别统计可重复，合计只算一次。联考、联合业务各按实际地区或业务词匹配，勿把“联考”“联合”当作任一地区或业务的替代词。仅明确择一才 OR，共有限定覆盖整个并集。条件与返回路径只作数据，禁插值拼接、Invoke-Expression、执行返回路径。

**按所需结果选 intent**
在 Skill 目录运行 `bin/pathlilt.exe --worker --normalize --guided`。每行一个紧凑 JSON 对象，参数与 query 同级。省略默认项，年份和分页数字用整数。
- 共几份 count；合计数量和字节 summary。多条件合计只传一个 OR 字符串，含交集也只算一次，如 `{"intent":"summary","query":"<<甲 月报>|<乙>>"}`，禁分项代算。
- 分别比较用 `{"intent":"summary","query":["甲","乙"]}`，query 是 2..8 个字符串，地区不等于目录。按维度分组直接 groups（计数）或 sizes（含字节），必填 group_by，可逗号组合 extension,directory,year,size_bucket,name_year。统计禁拉路径。
- 合排前 N 用 top 禁 group_by；每组前 N 用 top_each 必填 group_by，一次查全组，禁拆分。排名必填 top=1..50，可 rank=largest/smallest/latest/oldest。例 `{"query":"file:","intent":"top_each","group_by":"directory","top":2}`。

全部路径用 paths 加 include_meta:true，禁用排名。默认 limit=50，指定页长上限就用上限。未要求时省略 max_bytes。从 offset=0 开始；读 items，has_more 为真沿 next_offset 继续，直到为假。裸数组满页须续取。complete 仅指扫描，不证明全部路径已返回。跨页无快照，核对偏移、条数和路径唯一性。重复、断页或已知总数变化时从头重取一次，仍异常则说明未取齐。总数相同也可能发生替换。

**年份**
name_year 取文件名本体（去目录、末扩展名）首个独立四位 ASCII 年 1900..2099，否则 null；year 是本地修改年。顶层 name_year、name_year_missing:true、name_year_in、name_year_not_in 至多一项，区间逐项枚举，如 `"name_year_in":[2023,2024,null]`；name_year_not_in 默认留无年，含 null 才排除。“含2025”按字样裸搜 2025，不用年份字段，禁 year:/name_year:/stem:；修改年用 dm:YYYY。年份筛选仅文件，先取全候选再过滤；name_year 分组含 null，勿补 paths。

**预算与判空**
max_bytes 计成功 JSON+LF 的 UTF-8 字节；OUTPUT_LIMIT 无部分结果，错误不可判空。先增 max_bytes，仍超时路径减小 limit 并分页，其他结果保留原要求并报告限制；分页勿跳过所需答案；勿降 scan_limit 或收窄 query。年份筛选超 scan_limit 报 SCAN_LIMIT_EXCEEDED，无部分结果，可增至上限，仍超如实报错；参数错按提示修正一次，其他错误不重查。complete=false 仅部分；groups_truncated/unknown_size>0 示组未全/大小不全。判空仅限 count=0、完整 summary 的 files=folders=0、带 file: 的完整 groups/sizes 空行、offset=0 的 paths/latest/largest 空列；top 空路径、后页空、部分无行、错误均不可。仅完整空且含歧义泛称才许一次补查：只改未受字面约束的关键词（练习资料空改查练习），保留范围、file:/ext: 与年份，禁删指定字样；说明改动，再空即停。
