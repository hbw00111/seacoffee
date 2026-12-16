<img src="docs/icon.png" width="96" alt="Sea Coffee 图标">

# Sea Coffee

[English](README.en.md) | 简体中文

一个住在 MacBook 刘海里的 AI 状态岛：一眼看到 Codex、Claude Code、Antigravity、Cline、Pi、DSH 的任务是否在跑，以及各家订阅和余额还剩多少。

原生 SwiftUI + AppKit，无 Electron，无第三方运行时依赖。

![Sea Coffee 收起、展开、完成与提问状态](docs/preview.jpg)

## 功能

- **统一界面**：参考 open-claude-ui 的暖色设计，设置支持暖白、深色和跟随系统。账号概览显示各服务的剩余额度、重置倒计时与连接状态，点击跳转到对应账号；任务监测列出正在运行的对话并可逐项开关；开关类偏好立即生效，只有站点地址、API Key 等字段改动后才出现保存栏。刘海保持深色，额度偏低时数字变色，展开后可直接刷新额度。

- **用量模块**：CC Switch 请求与 DSH 会话统一显示在“使用记录”，按时间混排，共用当天、近 24 小时、近 7 / 14 / 30 天、全部，以及应用 / 供应商 / 模型筛选。保留已知成本、请求与会话数量、真实消耗 Tokens、缓存命中率和记录明细 / 供应商 / 模型表格；不再显示使用趋势或热力图。DSH 行标明“会话”，点开可看项目、轮次、步数与首字延迟，Token 计入统一汇总，未提供的费用显示“—”；时间筛选按最近提问时间选取整段会话累计量。CC Switch 明细保留约 30 天，更早的按天汇总；成本按其价格表计算，未定价请求不计入已知成本，不等同于账单。额度与余额趋势从首次成功查询开始积累，每 15 分钟保留最新快照，保留约 30 天。

- **任务状态**：本地监听 Codex、Claude Code、Antigravity（`agy`、桌面应用，以及 T3 Code、Kettu 里的 Antigravity）、Cline、Pi（含 PI-Desktop）、DSH 的会话记录，显示运行中的对话数；任务完成时在刘海处播放对勾动效，并注明是哪个工具、哪个模型完成的（如 `Claude Code · claude-opus-5-5`）；AI 向你提问时刘海处同样弹出徽章，画出问号并注明是哪个工具、哪个项目在问（目前支持 Claude Code 的 `AskUserQuestion` 和 Codex 的 `request_user_input`；Claude Code 提问后一直没回答，左侧液滴会变成紫蓝色脉动，展开面板写明在等你回答）；失败或中断时文字提醒。
- **额度与余额**，每家独立刷新、互不影响：

  | 来源 | 显示内容 | 接入方式 |
  |---|---|---|
  | Codex API（Sub2API 中转） | 钱包余额、Key 限额、订阅窗口 | 站点地址 + API Key |
  | Codex 官方 | 5 小时 / 每周额度 | 通过 `codex app-server` 浏览器登录 |
  | Cline Pass | 5 小时 / 每周 / 每月 | API Key，或设备码登录 |
  | Claude | 5 小时 / 每周 / Sonnet、Opus 每周 | 复用本机 Claude Code 登录 |
  | Antigravity | Gemini 的 5 小时 / 每周（收起时显示 5 小时） | 向本机运行中的 Antigravity 应用读取，应用没开时读 `agy acp`（如 Kettu、T3 Code 启动的） |

- **隐私优先**：只读取事件类型、时间、项目目录名和模型名，不保存、不上传对话内容；复用其他工具的登录时只读不写。
- **刘海上显示哪些由你选**：设置的账号概览下方有一行复选框，取消勾选的账号不再出现在刘海上（收起和展开都不显示），只在设置里能看到。
- 额度指示（收起为小圆环，展开为额度条）：与 CC Switch 一致，剩余 ≥20% 绿、<20% 橙、用完红，未知为灰，不把未知伪装成 0 或 100%。重置时间写倒计时（如“2h30m后重置”），更新时间写“3 分钟前更新”。额度刷新间隔可在设置中选 1–30 分钟，默认 5 分钟。
- 设置导航与账号切换采用连续滑动高亮，提供悬停和键盘焦点反馈；额度面板按内容平滑调整高度。
- 用量记录按需构建卡片与表格，减少滚动时的重复绘制；各来源共用相同列宽与每页 20 条的分页。
- 遵循系统与应用内“减少动态效果”；无刘海屏显示为顶部胶囊。

## 安装

需要 macOS 14+ 和 Swift 6 工具链（安装 Xcode Command Line Tools 即可）。

```bash
git clone https://github.com/hbw00111/seacoffee.git
cd seacoffee
bash scripts/build-app.sh
open "dist/Sea Coffee.app"
```

构建产物位于 `dist/Sea Coffee.app`，可拖到“应用程序”文件夹。应用常驻菜单栏、不显示 Dock 图标；菜单栏的液滴图标提供设置、预览动画、预览提问提示和退出。

> 本项目未经 Apple 公证。首次打开若提示无法验证开发者，请在 Finder 中右键应用选择“打开”。

## 作为 Droppy 插件使用

也可以把 Sea Coffee 接到 Droppy 16.0.1+：任务与额度在 Shelf 卡片中查看，收起的刘海两侧常驻各账号额度圆环和百分比，并保留任务指示，完成、提问、失败通过 Droppy HUD 提示。插件直接复用本项目的监听、解析和账号代码，不需要启动独立 Sea Coffee。

```bash
bash scripts/build-droplet.sh
```

产物是 `dist/SeaCoffeeDroplet.droplet`。在 Droppy → Droplet Store → Local droplets 中选择它，确认运行后，在 Shelf 的组件页选择 Sea Coffee。账号连接和监听开关由卡片右上角的设置按钮打开，沿用独立版的配置与凭据；使用插件时退出独立版，避免重复查询。插件设置不提供退出宿主或修改宿主自启的按钮。

本地未由 Droppy 签名的插件每次启动宿主都需要确认；修改已加载的插件需要重启 Droppy。音乐、会议、录屏等内置活动优先占用刘海，卡片仍保留任务状态与额度。额度按设置的间隔查询（默认 5 分钟），Claude / Antigravity 最短 120 秒；任务完成也会触发刷新，并非逐秒推送。构建要求 Swift 6.2+；脚本固定使用 DroppyKit v1.20.1，并为 Command Line Tools 缺失的 SwiftUI 宏准备独立构建副本。详见 [插件开发说明](Droplet/README.md)。

## 使用

打开 **设置**，按需连接各个来源：

每个账号卡片底部的“额度详情”显示钱包余额、接口返回的全部额度周期、剩余比例、重置时间及上次成功查询时间。超时数据标为待更新，未知额度不显示为零。

已保存的 Codex API 与 Cline API Key 在输入框内显示首尾脱敏摘要；输入新 Key 即可替换，未输入时继续使用已有密钥。

- **Codex API**：填写 Sub2API 站点地址、API Key 和钱包满格基准，点击“保存并刷新”。仅调用 `GET /v1/usage`，不发送模型请求。之后每次充值，基准会自动更新为充值后的余额；若余额已超过旧基准，刷新时也会自动纠正。
- **Codex 官方**：切换接入方式后点击“连接官方账号”。使用独立的 Codex 主目录，不影响你现有的 Codex 登录。
- **Cline Pass**：推荐在 [app.cline.bot](https://app.cline.bot) 生成 API Key 粘贴保存；也可以用设备码在浏览器登录。
- **Claude**：先在终端运行 `claude` 并登录，然后点击“连接 Claude Code”。
- **Antigravity**：保持 Antigravity 应用打开（或在 Kettu、T3 Code 等工具里用着 Antigravity，即有 `agy acp` 在运行），点击“连接 Antigravity”。两者都没有时保留上次额度，之后自动恢复。
- **任务状态**：默认监听全部六个工具，可逐个关闭。通过 Pi 使用 Cline Pass 时，完成提示会注明渠道，额度也计入 Cline 额度。

需要开机自动运行时，在设置“外观与交互”中打开“开机自启”（立即生效）。

悬停顶部即展开，移开即收起；菜单栏“固定展开”可保持展开，“预览动画”“预览提问提示”可查看效果而不影响真实数据。

## 安全与隐私

- 自己保存的凭据（Sub2API Key、Cline 登录或 Key）存放在 `~/Library/Application Support/SeaIsland/credentials.json`，权限 `0600`，原子写入。选择文件而非钥匙串，是因为未使用 Apple Developer ID 签名时，钥匙串授权会绑定到每次构建的二进制哈希，重新编译后全部失效。
- Antigravity 不读登录、不联网：额度只向本机运行中的 Antigravity 应用或 `agy acp` 读取（`127.0.0.1`），从不启动它们。
- Claude 的令牌只读、仅保存在内存，从不刷新或写回，不会影响原工具的登录。令牌过期时只让原工具自己续期：Claude 在后台从不启动 Claude Code，只保留上次额度并提示，等你下次使用 Claude Code 时由它自己续期，点击“重新读取”时才在独立目录里打开一次 `/usage` 读取额度（无工具、无钩子、不发提问，结束后删除会话记录）。
- 所有请求拒绝跟随重定向，凭据不写入日志或 UserDefaults。
- Claude、Cline 的额度接口是各家官网或 CLI 使用的接口，Antigravity 用的是应用自己的本地接口，都不是公开稳定的 API，格式变化时会保留旧值并提示，而不是显示错误数字。

详细的数据来源、协议和实现说明见 [docs/how-it-works.md](docs/how-it-works.md)，当前进度、待办与已知问题见 [docs/progress.md](docs/progress.md)。

## 开发

```bash
swift run IslandChecks                   # 解析、状态机、凭据文件等核心检查
bash scripts/check-account-isolation.sh  # 各来源的额度与状态互不覆盖
bash scripts/check-credentials.sh        # 凭据存储与旧钥匙串导入（使用独立测试条目）
```

- `Sources/IslandCore`：与界面无关的逻辑，包括各家额度解析、会话事件状态机、凭据文件。
- `Sources/SeaCoffee`：界面、浮层、网络请求和各账号接入。
- 检查程序不依赖完整 Xcode，也不会访问网络或你的真实凭据。

欢迎提交 Issue 和 Pull Request，参见 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 致谢

- [open-claude-ui](https://github.com/Caho1/open-claude-ui)（MIT）：表面层级、陶土色和控件交互的视觉参考，以原生 SwiftUI 适配。

- [CodexBar](https://github.com/steipete/CodexBar)（MIT）：各服务商额度接口的调研，以及内嵌的服务图标（`ProviderIcon-*.svg`）。
- [NotchAI](https://github.com/Winnie-Wong2026/NotchAI)：AppKit 浮层与本地监测思路。
- [Sub2API](https://github.com/Wei-Shaw/sub2api)、[Codex App Server](https://developers.openai.com/codex/app-server)、[Cline SDK](https://github.com/cline/cline)：接口字段与登录协议。

Codex、Claude、Cline、Antigravity 的名称和标志归 OpenAI、Anthropic、Cline、Google 所有，DSH 归 DeepSeek，本项目与它们没有任何隶属关系，标志仅用于标识对应的来源。

## 许可证

[MIT](LICENSE)
