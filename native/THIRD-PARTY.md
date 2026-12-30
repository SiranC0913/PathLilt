# 原生组件第三方声明

本项目自有代码采用根目录 [MIT 许可](../LICENSE)，版权为 `Copyright (c) 2026 PathLilt contributors`。该许可不覆盖下列第三方组件，也不取代其版权声明或许可条款，第三方权利仍归各权利人所有。

| 组件 | 来源与版本 | 许可与原文 |
| --- | --- | --- |
| Everything3 SDK | voidtools 官方 [Everything SDK 3.0.1.12](https://github.com/voidtools/everything_sdk3/releases/tag/3.0.1.12)，静态编译 | MIT。上游 `src/Everything3.c` 文件头载有 `Copyright (C) 2025 voidtools / David Carpenter` 及许可全文，去除 `//` 注释前缀与行尾空白后见 [Everything3.txt](licenses/Everything3.txt) |
| yyjson | [yyjson 0.10.0](https://github.com/ibireme/yyjson/tree/0.10.0)，静态编译 | MIT。上游 `LICENSE` 原文逐字节复制为 [yyjson.txt](licenses/yyjson.txt)，版权为 `Copyright (c) 2020 YaoYuan <ibireme@gmail.com>` |

分发含上述组件的原生二进制时，须保留各自的版权和许可声明。

本独立目录不包含旧 `everything-search` Skill 及其随包的 ES、Everything64.dll 等组件，也不包含该 Skill 的第三方声明；这些组件及其许可义务不属于本导出。本目录涉及的第三方组件仅以上表所列，许可证原文保留在 [Everything3.txt](licenses/Everything3.txt) 与 [yyjson.txt](licenses/yyjson.txt)。
