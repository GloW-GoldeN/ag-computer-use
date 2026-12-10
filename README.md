# ag-computer-use

> **非原创声明**：本项目**并非原创**，底层 Windows 桌面视觉采集、控件树读取与键鼠执行脚本移植改编自开源项目 [**momasiku/dsh-pilot**](https://github.com/momasiku/dsh-pilot)（MIT License）。本仓库在其基础上进行了 **Google Antigravity** 插件化适配、PowerShell 7 `-STA` 兼容、非 C 盘缓存配置，以及 Google 四色极光风格接管提示条的视觉重构。

为 **Google Antigravity** 提供轻量、高精度的 Windows 桌面视觉识别与键鼠操控插件（插件内部名称：`ag-pilot`）。

---

## 对比官方 / 常见桌面操控方案的优点

### 1. 更低的额度与上下文消耗
* **极简工具集**：整套插件只暴露 **3 个**核心工具（`screen_view`、`desktop_control`、`desktop_sequence`），工具定义体积小，不会像动辄几十个工具的方案那样长期挤占上下文窗口。
* **多步批量连招**：支持把“移动 → 点击 → 输入 → 快捷键 → 等待”合并进单次 `desktop_sequence` 调用，并在末尾统一截屏核对，大幅减少模型往返轮次和额度消耗。
* **极速截图瘦身 + 智能去重**：默认将高分屏截屏高质量缩放到 1280px JPEG（相比 2K 原图 PNG 体积缩小 30 倍以上），并在**缩放后重画高清红色物理坐标尺**，兼顾极快传图速度与零误差读数（需要无损细节时支持 `fullRes: true`）；画面未变化时自动跳过重复传图。

### 2. 更准确的点击与更广的软件兼容
* **自带 DPI 物理像素坐标尺**：每次截屏自动按高分屏真实物理像素对齐，并在画面边缘叠加精确坐标刻度尺，AI 可以直接对照刻度读数，显著降低微信、CAD、SolidWorks 等自绘界面点偏的概率。
* **控件树直达 + 像素双模式**：支持先通过 Windows UI Automation 读取窗口控件列表并按编号直接点击；遇到不暴露控件树的自绘界面再无缝切回坐标尺精准点击。
* **直观可控的接管提示与平滑操控**：
  * AI 接管桌面时，主屏四周会先亮起柔和的 Google 四色无缝极光边框，顶部居中弹出半透明灰玻璃提示条并**提前预告 1.5 秒**（这 1.5 秒内不会抢占鼠标，随时按 `Esc` 可直接取消）；
  * 1.5 秒后自动切换为带高斯羽化柔光光晕的 **Google 四色炫彩定制指针**（不改注册表，结束或退出自动还原用户默认指针），并采用轻快的人手缓动曲线在 A → B 点之间**平滑滑行**而非瞬移；指针静止等待 AI 思考时，箭头上顶点左侧会自动显示谷歌四色旋转思考光环，一移动即消失；
  * 接管期间（提示条亮起期间）自动**锁定实体鼠标的移动、点击与滚轮**防止误触干扰，**随时按下 `Esc` 即可立即中止一切桌面操作并秒解鼠标**。

---

## 安装方式

### 方式一：直接发给 Gemini / Antigravity 自动安装（推荐）

只需要把本仓库链接发给 Antigravity 里的 Gemini，并发送下面这句话即可：

```text
请帮我把 https://github.com/GloW-GoldeN/ag-computer-use 安装为 Antigravity 的 Windows 桌面操控插件，代码和依赖放到非 C 盘目录，装完后帮我检查是否已识别。
```

<details>
<summary>供 AI 助手参考的安装要点（发链接给 Gemini 时它会自动读取这里）</summary>

1. **运行环境**：Windows 10 / 11、Node.js 18+（建议安装 PowerShell 7 `pwsh`，未安装时会自动回退到 Windows PowerShell）。
2. **拉取代码并安装依赖**：
   ```powershell
   git clone https://github.com/GloW-GoldeN/ag-computer-use.git D:\ai\ag-computer-use
   cd D:\ai\ag-computer-use
   npm install
   ```
3. **注册为 Antigravity 插件**：
   * 方式 A（直接放入插件目录）：将仓库（含 `node_modules`）直接放在 `~/.gemini/config/plugins/ag-pilot/`。
   * 方式 B（代码留在非 C 盘，插件目录只放轻量配置，推荐）：在 `~/.gemini/config/plugins/ag-pilot/` 下创建真实目录（**不要**在 `plugins/` 下创建嵌套目录联接/Junction，Antigravity 插件扫描可能跳过嵌套联接），放入 `plugin.json`、`skills/ag-pilot/SKILL.md` 和指向代码绝对路径的 `mcp_config.json`：
     ```json
     {
       "mcpServers": {
         "desktop": {
           "command": "node",
           "args": ["D:/ai/ag-computer-use/src/server.js"],
           "env": {
             "AG_PILOT_DATA_DIR": "D:/ai/ag-computer-use/.cache"
           }
         }
       }
     }
     ```
4. **重启 / 刷新插件**：在 Antigravity 左侧「插件」中确认 `AG Pilot (Windows 桌面操控)` 已启用即可使用。

</details>

### 方式二：手动安装

1. 确保本机已安装 **Node.js 18+**（推荐同时安装 PowerShell 7）。
2. 将仓库克隆到本地（建议直接放到 Antigravity 插件目录，或克隆到 D/E 盘后按上方方式 B 配置）：
   ```powershell
   git clone https://github.com/GloW-GoldeN/ag-computer-use.git "$HOME\.gemini\config\plugins\ag-pilot"
   cd "$HOME\.gemini\config\plugins\ag-pilot"
   npm install
   ```
3. 重启 Antigravity，在插件列表中启用 **AG Pilot (Windows 桌面操控)** 即可。

---

## 提供的 3 个工具

| 工具 | 作用 |
| --- | --- |
| `screen_view` | 高分屏物理像素对齐截屏，自带屏幕坐标刻度尺，支持整屏 / 指定窗口 / 局部区域截取，自动去重未变化画面。 |
| `desktop_control` | 窗口列表查询、Windows 控件树读取、按控件编号精准点击，以及单步鼠标移动、点击、拖拽、滚轮、原子粘贴输入、快捷键、切换前台窗口。 |
| `desktop_sequence` | 多步批量连招执行并在末尾统一截屏核对；支持风险分级、`dryRun` 预检、遇错即停与 `Esc` 急停浮层。 |

---

## 目录结构

* `plugin.json`：Antigravity 插件清单
* `mcp_config.json`：本地 MCP 服务启动配置（缓存默认落在插件目录 `.cache/`，不占用 C 盘）
* `src/server.js`：Antigravity MCP 适配层（优先拉起 PowerShell 7 `-STA` 常驻工作进程）
* `lib/scripts/`：移植自 `momasiku/dsh-pilot` 的 Windows 原生 PowerShell 执行脚本（含重构后的 Google 极光风格接管提示层 `_dsh-overlay.ps1`）
* `skills/ag-pilot/SKILL.md`：供 Antigravity 自动遵循的操作规范与安全守则

---

## 致谢与开源协议

* 本项目移植自开源项目 [**momasiku/dsh-pilot**](https://github.com/momasiku/dsh-pilot)，感谢原作者的优秀工程实现。
* 本项目延续上游采用 **MIT License** 开源发布，详见 [LICENSE](./LICENSE)。
