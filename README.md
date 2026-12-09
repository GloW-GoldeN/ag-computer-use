# ag-pilot

将开源项目 [momasiku/dsh-pilot](https://github.com/momasiku/dsh-pilot)（MIT License）移植为 **Antigravity 独立插件**，提供 Windows 桌面视觉识别与键鼠操控能力。

## 功能

通过标准本地 MCP 服务暴露 3 个工具：

* **`screen_view`**：高分屏物理像素对齐截屏，自带屏幕坐标刻度尺，支持按屏幕 / 窗口 / 区域截取，自动去重未变化画面。
* **`desktop_control`**：窗口列表、Windows 控件树读取、按控件编号精准点击、移动/点击/拖拽/滚轮/粘贴输入/快捷键/聚焦窗口。
* **`desktop_sequence`**：把多步操作合成一次批量执行并仅在末尾截屏确认；支持风险分级确认、干跑校验（`dryRun`）、遇错即停、以及 `Esc` 急停浮层。

## 目录结构

* `plugin.json`：Antigravity 插件清单
* `mcp_config.json`：本地 MCP 服务启动配置（缓存默认落在插件目录 `.cache/`，不占用 C 盘）
* `src/server.js`：MCP 适配层（优先使用 PowerShell 7 `-STA` 常驻后台进程）
* `lib/scripts/`：来自 `momasiku/dsh-pilot` 的 Windows 原生 PowerShell 执行脚本
* `skills/ag-pilot/SKILL.md`：供 Antigravity 自动遵循的使用指南

## 致谢与许可

底层 Windows 执行脚本源自 [momasiku/dsh-pilot](https://github.com/momasiku/dsh-pilot)，本项目同样采用 MIT 许可证发布。
