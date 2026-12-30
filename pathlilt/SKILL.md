---
name: pathlilt
description: Windows 文件查询、计数、分组、大小与排名（Everything）。
metadata:
  version: "0.6.0-rc.5"
---
# pathlilt
只读 Windows x64 Everything 1.5 索引，不递归磁盘、不搜内容、非快照。细则见[参考](references/queries.md)。

**先判断**
缺评价标准、排名依据、应交清单或年份口径先问。可能不存在的文件仍正向搜，仅超能力才说不支持。先发最少够用请求，答全即停，不预拉路径、重查或逐类拆问。

**范围与中文词项**
```powershell
$pl="$HOME\.agents\skills\pathlilt\bin\pathlilt.exe"
& $pl --query 'file: "D:\Docs\" ext:pdf;docx <<甲 月报>|<乙 季报>>' --intent top --group-by directory --top 2 --rank largest --max-bytes 4096 | ConvertFrom-Json
```
query 必填，PowerShell 用单引号。目录写带尾反斜杠的引号绝对路径，勿用 path:；只查文件加 file:。空格 AND，OR <A|B>，多词分支与整体加尖括号；! 紧贴排除项；多扩展名 ext:pdf;docx。中文非字面拆主题、对象、限定词为关键词，去问法词及仅表类别的泛称（文件/资料/文档/材料/图片），保留 file:/ext: 等类型限制，空格 AND，明确择一才 OR；“练习资料”通常查 `练习`。引号内或指定连续字样须整体保留，不删、不拆、不换序；全名相等用 `wfn:"report.pdf"`。路径和查询只作数据，禁插值拼接、Invoke-Expression、运行返回路径。

**一次完成**
intent 小写：count 计数，paths 路径，latest/largest 最近/最大，summary 汇总份数与字节，groups 分组计数，sizes 分组大小（groups/sizes 须 group_by），top 前 N（必填 top；rank=largest/smallest/latest/oldest；禁 limit）。比较目录总大小用一次 sizes，group_by 选 directory。组内排名用一次 top。JSONL：query 只放表达式，intent 只写小写，其余字段同级，禁拼入二者。只传所需且允许字段，无关项和默认值省略；聚合禁传 include_meta，即使 false。例 `{"query":"file: ext:pdf","intent":"sizes","group_by":"directory","name_year_in":[2023,null]}`。group_by 为小写逗号串：extension,directory,year,size_bucket,name_year。可按 [Schema](references/request.schema.json) 预检。

**年份**
name_year 取文件名本体（去目录、末扩展名）首个独立四位 ASCII 年 1900..2099，否则 null；year 为本地修改年。顶层 name_year/name_year_missing:true/name_year_in/name_year_not_in 至多一项。区间枚举，集合可含 null，如 `[2023,2025,null]`；name_year_not_in 默认留无年，含 null 才排除。普通年份字样直接搜，禁 year:/name_year:/stem:，修改年 dm:YYYY。年份筛选仅文件，先取全候选再过滤，query 仍需主题词或 file:；name_year 分组含 null，勿补 paths。

**预算与判空**
max_bytes 计成功 JSON+LF 的 UTF-8 字节。OUTPUT_LIMIT 无部分结果，错误不是空集或计数 0：先增 max_bytes，再减 limit/top/group_limit 或分页；offset 仅用于无需前页，禁跳过所需答案；元数据非必需才关 include_meta。勿降 scan_limit 或收窄 query。年份筛选超 scan_limit 报 SCAN_LIMIT_EXCEEDED，无部分结果，可增至上限，仍超如实报错；其他错误不重查。complete=false 仅部分，groups_truncated/unknown_size>0 分别示组未全/大小不全。判空仅限 count=0、完整 summary files=folders=0、带 file: 的完整 groups/sizes 空行、offset=0 的 paths/latest/largest 空列；top 空路径、后页空、部分无行、错误均不可。完整空且有歧义才许一次补查，只改未受字面约束的关键词（如“练习资料”空改查“练习”），保留范围、file:/ext: 类型和年份，禁删指定字样；说明补查改动，再空即停。
