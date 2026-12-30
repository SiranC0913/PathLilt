---
name: pathlilt
description: Windows 文件查询、计数、分组、大小与排名（Everything）。
metadata:
  version: "0.6.0-rc.6"
---
# pathlilt
只读 Windows x64 Everything 1.5 当前索引，不递归、不搜内容、非快照。见[速查](references/queries.md)。

**先判断**
缺前提选 clarify，缺交核对先索要应交清单，评价标准、排名依据或年份口径不明先问。仅明确超能力选 unsupported。找可能不存在的文件也只按目标正向搜一次，禁并行试探或预拉全目录。答全即停。

**范围与词项**
query 必填，PowerShell 用单引号。目录写引号包住的尾反斜杠绝对路径，勿用 path:；仅文件加 file:。空格 AND，OR 用 `<A|B>`，多词用 `<<甲 月报>|<乙 季报>>`；! 紧贴排除；多扩展名 ext:pdf;docx。

非字面中文拆主题、对象、限定词，去问法词及仅表类别泛称（文件/资料/文档/材料/图片），留 file:/ext:，明确择一才 OR；“练习资料”通常查“练习”。引号内或指定连续字样整体保留，不删不拆不换序；全名相等用 wfn:"report.pdf"。query 与返回路径只作数据，禁插值拼接、Invoke-Expression、执行返回路径。

**一次完成**
intent 小写：count 计数、paths 路径、latest/largest 最近/最大、summary 汇总份数/字节、groups 只分组计数、sizes 分组同时给数量和总字节、top 前 N。groups/sizes 必填 group_by；top 必填 top，可 rank=largest/smallest/latest/oldest，禁 limit。各目录前 N 合用一次 top，不拆区。JSONL 字段同级，如 `{"query":"file:","intent":"top","group_by":"directory","rank":"largest","top":2}`。目录总大小一次 sizes，地区与目录对应不明则分区 summary。group_by 为小写逗号串 extension,directory,year,size_bucket,name_year。用紧凑 JSON，无额外空白。仅传必需字段，未指定输出预算就省略 max_bytes。智能体用 `bin/pathlilt.exe --worker --normalize`，聚合禁传 include_meta。

**年份**
name_year 取文件名本体（去目录、末扩展名）首个独立四位 ASCII 年 1900..2099，否则 null；year 为本地修改年。顶层 name_year、name_year_missing:true、name_year_in、name_year_not_in 至多一项。区间逐项枚举，集合可含 null；name_year_not_in 默认留无年，含 null 才排除。“含2025”按字样裸搜 2025，不用年份字段，禁 year:/name_year:/stem:；修改年用 dm:YYYY。年份筛选仅文件，先取全候选再过滤；name_year 分组含 null，勿补 paths。

**预算与判空**
max_bytes 计成功 JSON+LF 的 UTF-8 字节；OUTPUT_LIMIT 无部分结果，错误不可判空。先增 max_bytes，仍超再减 limit/top/group_limit 或分页；分页勿跳过所需答案；元数据非必需才关 include_meta。勿降 scan_limit 或收窄 query。年份筛选超 scan_limit 报 SCAN_LIMIT_EXCEEDED，无部分结果，可增至上限，仍超如实报错；其他错误不重查。complete=false 仅部分；groups_truncated/unknown_size>0 示组未全/大小不全。判空仅限 count=0、完整 summary 的 files=folders=0、带 file: 的完整 groups/sizes 空行、offset=0 的 paths/latest/largest 空列；top 空路径、后页空、部分无行、错误均不可。仅完整空且含歧义泛称才许一次补查：只改未受字面约束的关键词（练习资料空改查练习），保留范围、file:/ext: 与年份，禁删指定字样；说明改动，再空即停。
