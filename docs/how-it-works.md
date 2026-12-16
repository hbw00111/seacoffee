# 工作原理

本文记录 Sea Coffee 读取的每个数据来源、判断规则和安全边界。所有接口均为只读查询，不发送模型请求。

## 用量与历史

设置“用量”分为使用记录和额度趋势。使用记录将 CC Switch 请求与 DSH 会话按时间混排，共用时间范围、应用 / 供应商 / 模型筛选、数字汇总和分页表格；不再展示使用趋势或热力图。CC Switch 的 Token、花费、去重与格式化规则沿用其 4.0 源码（`usage_stats.rs`、`calculator.rs`、`components/usage`），在 `IslandCore/UsageAnalytics.swift`、`ModelPricing.swift`、`UsageFormat.swift` 里实现并有检查：

- **读取**：`UsageStats.read()` 以 SQLite 只读方式打开 `~/.cc-switch/cc-switch.db`，读取全部 `proxy_request_logs` 明细（CC Switch 保留约 30 天）、全部 `usage_daily_rollups` 按天汇总、`model_pricing` 价格表和服务商名称。只取数值、时间、模型与服务商标签，不读取提示词、错误正文或凭据。本机约 1.7 万条明细读取约 0.2 秒，之后的筛选与汇总都在内存里完成。
- **去重与合并**：会话日志行（`session_log`、`codex_session`、`gemini_session`、`opencode_session`）若在 ±600 秒内有一条 Token 相同、模型相同的成功代理请求，就不再计数。`claude-desktop` 并入 `claude`。按天汇总只计入时间范围完整覆盖的本地日期（`compute_rollup_date_bounds`），与明细相加。
- **Token**：`input_token_semantics` 归一化缓存（Codex、Gemini、Grok Build：legacy 扣 cache read，total 扣 read + write，fresh 不扣）；真实消耗 Tokens = 新增输入 + 输出 + 缓存创建 + 缓存命中；缓存命中率 = 缓存命中 ÷ (新增输入 + 缓存创建 + 缓存命中)。请求日志的“新增输入”列沿用 CC Switch 前端的算法，只扣 cache read。
- **花费**：用 CC Switch 记录的 `total_cost_usd`。记录为 $0 但有 Token 的行，按 CC Switch 的回填规则在内存里重新计价（不写回数据库）：计价模型取 `pricing_model`，否则 `model`，`model` 为占位时取 `request_model`；模型名按其规则归一化（去厂商前缀、`:后缀`、`[1m]`、日期与版本后缀、推理强度后缀等），先精确匹配，再按家族规则做前缀匹配；`Decimal` 计算，倍率只乘总额。仍找不到价格的成功请求显示“未定价”，不计入总额；失败请求、无 Token 或倍率为 0 的行是真实的 $0。
- **速度（tok/s）**：单条 = 输出 Token ÷ ((`latency_ms` − `first_token_ms`) / 1000)，要求有首字时间、输出 ≥100、生成时间 ≥100 ms；没有首字时间的会话日志行若输出 ≥200、耗时 ≥1 秒，显示“≈”估算值（输出 ÷ 总耗时）。供应商与模型表格用合格行的总和之比，按天汇总不参与。
- **时间范围**：当天（本地 0 点起）、近 24 小时、近 7 / 14 / 30 天（从 N−1 天前的本地 0 点起）、全部。请求按请求时间筛选；DSH 按最近提问时间筛选，显示的是整个会话累计值，不是该时间范围内的增量。
- **分组**：CC Switch 供应商按（`provider_id`，应用），名称取 `providers.name`；DSH 供应商按其最后使用的供应商与 `dsh` 应用分组。模型按 `pricing_model`（为空时用 `model`）或 DSH 最后使用的模型名分组。表格按请求数加会话数排序，每页 20 条；成功率只统计有 HTTP 状态码的请求，成功 = 200–299。

DSH 没有单独的记录页：`DshStore` 读取 `~/.dsh/storages/session_projcache/sessions/session-<id>.json`，这是 DSH 自己写的会话投影（原始事件日志是 zstd 压缩的 JSONL，不读）。每个会话作为 `UsageRecord.dsh` 进入统一记录，使用带来源前缀的 ID，避免与请求 ID 冲突；不截断为 40 条，也不限制只读最近 30 天缓存。只取轮次、步数、Token 总量、模型 / 工具时间、首字时间、解码时长与解码 Token；速度 = 解码 Token ÷ 解码时长，首字 = 首字总时长 ÷ 有首字记录的步数。轮次、项目、首字延迟等在行详情中查看。文件每 200 个事件或 5 秒落盘一次，数字可能晚几秒；空白会话不列出。

DSH Tokens 计入总量、缓存命中率与供应商 / 模型汇总，会话数单独计数，不冒充请求数或成功请求；按状态码筛选时只列请求。DSH 没有费用字段，行成本显示“—”，已知成本与平均每请求成本只用 CC Switch 金额；仅有 DSH 数据时成本显示“—”。会话中切换模型后，累计量无法拆到各模型，统一归在最后使用的模型 / 供应商并在详情注明。没有 CC Switch 数据库时 DSH 仍可显示；请求读取失败保留已有请求并提示。不同来源若覆盖同一批调用，缺少逐请求关联标记，无法从 DSH 会话累计量中精确去重。

`QuotaHistoryStore` 将成功额度查询的数值快照保存到应用支持目录 `SeaIsland/quota-history.json`，每服务商每 15 分钟保留最新一次，保留约 31 天，文件权限 0600。原子写入与跨进程文件锁保护独立版和 Droppy 重叠运行；历史损坏时保留原文件并提示。历史不保存密钥或对话。没有旧额度历史可回溯，首次启动后才开始记录；充值、重置、账号切换都可能改变曲线，不据此推算账单。超过 30 分钟的采样间隔和额度周期变化分段显示。

用量页打开期间每 60 秒重新读取本地数据，也可手动刷新，不额外触发额度网络查询。统一报告与筛选项在后台生成，读取时算好一次。页面卡片、记录行、供应商 / 模型行使用懒布局，屏幕外内容不提前全部构建。表格的翻页、状态筛选和详情弹窗保留在表格自身。快速切换筛选会丢弃过时结果，设置窗口保留数据模型，一分钟内重新进入复用记录。已删除调用统计的时间分桶、热力图分位数计算与相关绘图视图。

统一记录表的列宽包含所有列间距和卡片内边距：880 pt 设置窗口扣除 192 pt 侧栏、0.5 pt 分隔线和 64 pt 内容边距后可用 623.5 pt，卡片内部可用 587.5 pt。长模型名截断，完整模型与项目在悬停提示及行详情中查看，避免表格滚入视口时撑宽整页。

## 额度来源

各来源并行、独立刷新：一方登录、退出或查询失败不会清空另一方的数据。查询失败时保留旧值并提示，没有数据时展开面板写“额度没查到 · 原因”。刷新间隔在“外观与交互”中设置（1 / 2 / 5 / 10 / 30 分钟，默认 5 分钟，与 CC Switch 一致），任务完成时也会刷新；Claude / Antigravity 两次查询至少间隔 2 分钟。连续错过两次刷新（间隔 × 2 + 1 分钟，且不少于 Codex / Cline 3 分钟、Claude / Antigravity 5 分钟）后额度指示减淡，展开面板标注“待更新”。

### Codex API（Sub2API）

- 请求 `GET <站点>/v1/usage`，`Authorization: Bearer <API Key>`。站点地址可填写控制台地址或 OpenAI 兼容的 base URL，会被规范化为 `/v1/usage`；仅接受 HTTPS（本机地址除外）。
- 支持三种计费模式：钱包余额、Key 总额度（`quota`）、订阅窗口（`subscription` 的每日 / 每周 / 每月及 `rate_limits`）。
- 钱包百分比 = 余额 ÷ 满格基准，限制在 0–100%，金额保留真实值。
- **充值自动更新基准**：每次查询都会记下余额（按站点区分）。本次余额比上次多出半美分以上，就视为充值；若新余额与当前基准不同，基准自动改为新余额，额度回到满格，状态栏提示“检测到充值，满格基准已更新为 $…”。余额超过旧基准半美分以上时也会纠正基准，覆盖旧版升级、缺少历史记录或错过充值的情况。余额不超过基准时，消费、余额不变、第一次查询或换站点不会改变基准；充值后即使余额低于旧基准，只要比上次余额增加，仍会更新。设置页打开时会同步显示新基准，避免保存时被旧值覆盖。只对钱包模式生效，Key 限额与订阅窗口使用服务端总额度，不受影响。
- 按设置的刷新间隔查询（默认 5 分钟），任务结束后补刷一次。

### Codex 官方

- 启动已安装的 `codex app-server`，通过 JSON-RPC 调用 `account/login/start`（浏览器登录）和 `account/rateLimits/read`。
- 使用独立的 `CODEX_HOME=~/Library/Application Support/SeaIsland/OfficialAccount`，并移除 `OPENAI_API_KEY` 等环境变量，不影响现有 Codex 登录或中转配置。凭据由 Codex CLI 管理。

### Cline Pass

- 额度接口：`GET https://api.cline.bot/api/v1/users/me/plan/usage-limits`，响应 `{success, data: {limits: [{type, percentUsed, resetsAt}]}}`，窗口为 `five_hour`、`weekly`、`monthly`。
- **API Key（推荐）**：`Authorization: Bearer <key>`，与 CodexBar 的做法相同。填写 Key 后优先使用。
- **设备码登录**：WorkOS device authorization → `POST /api/v1/auth/register`，之后用 `/api/v1/auth/refresh` 轮换令牌；请求头为 `Bearer workos:<accessToken>`（与 [Cline SDK](https://github.com/cline/cline) 的 `getAuthToken()` 一致，直接发送原始 JWT 会返回 401）。登录页域名限定为 `cline.bot` / `workos.com`。
- 轮换后的刷新令牌若暂时无法写入，会留在内存中并在下次读取前重试，避免重复使用已作废的旧令牌。
- 不会把按量付费的钱包余额当作 Cline Pass 配额。

### Claude

- 复用本机 Claude Code 的 OAuth 登录：先读 `~/.claude/.credentials.json`，再通过 `/usr/bin/security find-generic-password -s "Claude Code-credentials" -w` 读取钥匙串。
  - Claude Code 用 `security` 工具写入该项，因此项的访问列表信任它（`apple-tool:` 分区），读取不弹窗，也不受 Sea Coffee 重新编译影响。
  - 仅当上述方式失败时，才回退到钥匙串 API，并且只在用户点击时允许系统弹窗。
- 请求 `GET https://api.anthropic.com/api/oauth/usage`，请求头 `anthropic-beta: oauth-2025-04-20`。映射 `five_hour`、`seven_day`、`seven_day_sonnet`、`seven_day_opus`；没有 `utilization` 的窗口视为未知。
- 需要 `user:profile` 权限；`claude setup-token` 生成的令牌不可用。
- 只读不写、从不刷新令牌（刷新会轮换 Claude Code 的刷新令牌，导致其登录失效），令牌仅保存在内存。过期时提示在终端运行一次 `claude` 续期。
- 不发后台请求续期：`claude auth status`、`claude doctor`、非交互 `/status` 都不访问服务器，不会续期。2026-09-28 实测一次后台 `claude -p`：刷新令牌已失效时，CLI 续期失败后会**清空自己保存的登录**，因此不用 `claude -p`。
- 每 2 分钟查询一次，遇到 429 按 `Retry-After` 退避。
- 令牌过期时，后台刷新只保留上次额度并提示过期，不启动 Claude Code；等用户下次使用 Claude Code（终端、Claudian、VS Code 扩展）时由 CLI 自己续期，之后自动恢复。同类工具中最稳妥的做法也是这样（只读、过期只提示）。桌面版 Claude 用自己的登录，用它不会给这份登录续期。
- 手动 `/usage` 兜底（参考 CodexBar 的 CLI PTY 方式，`ClaudeUsageProbe` + `IslandCore/ClaudeUsageScreen`）：只在用户点击“连接 Claude Code”/“重新读取”时运行：
  - 在 `~/Library/Application Support/SeaIsland/ClaudeProbe` 里用 `openpty` 启动交互式 `claude --allowed-tools "" --strict-mcp-config --settings '{"disableAllHooks":true,"remoteControlAtStartup":false}'`，去掉继承的 `CLAUDE_CODE_*` 环境变量；看到输入提示后输入 `/usage` 回车，不发任何提问。文件夹信任提示只会出现在这个专用目录，出现时回车确认。
  - Claude Code 启动时会自己续期过期的令牌并写回钥匙串；Sea Coffee 随后重新读取凭据，优先用额度接口（重置时间更准确），读不到时才用屏幕结果。
  - 续期确认（参考 CodexBar 的 delegated refresh）：探针前后各用 `security find-generic-password`（不带 `-w`，不读令牌）读一次该项的 `cdat` / `mdat`（`IslandCore/KeychainItemStamp`）；探针要等 CLI 退出才返回，此时它的写入已经落盘。日期没变说明续期没有写回，即使屏幕读到额度也提示 `notRenewed`；读不到日期（例如只有凭据文件）时不做判断，按原流程处理。
  - 屏幕解析：去掉 ANSI 转义，把光标移动换成空格或换行；`Current session` → `five_hour`，`Current week (all models)` → `seven_day`，含 Sonnet / Opus 的每周行 → 对应窗口；取标题后 3 行内的 `NN% used`（或 `% left`），`Resets 3pm (Asia/Shanghai)`、`Resets Oct 21, 11am` 解析为重置时间，读不懂时视为未知。屏幕多次重绘，以最后一帧为准；读到数值后再等 2.5 秒让每周窗口加载。Team 账号只显示当前会话窗口。
  - 计时分两段：等输入提示最多 90 秒（续期发生在这一段，不能被打断），输入 `/usage` 后读屏最多 30 秒。
  - 结束顺序与 CodexBar 相同：按 Esc 关闭 `/usage`，输入 `/exit` 回车并等 5 秒让 Claude Code 自己退出（期间持续读走终端输出）；仍未退出时对整棵进程树（`proc_listchildpids` 递归列出）发 SIGTERM，再等 2 秒后 SIGKILL 剩余进程，已退出的根进程不再发信号。之后删除 `~/.claude/projects/` 下该目录对应的会话文件夹（路径中非字母数字字符替换为 `-`）。Claude Code 自己的 `history.jsonl` 会多一行 `/usage`，`~/.claude.json` 会记下该目录，Sea Coffee 不改这两个文件。
  - 后台从不触发；只在点击后遇到 `expired` 时运行，401 被拒（登录被撤销）不触发。

### Antigravity

- 不读登录、不联网：额度直接向本机运行中的 Antigravity 桌面应用读取，做法参考 CodexBar 的本地探测。应用启动后会在 `~/.gemini/antigravity/daemon/hub_<端口>.json` 写下自己本地服务的 `pid`、`httpsPort`、`httpPort` 与 `csrfToken`；Sea Coffee 读这个文件，用 `kill(pid, 0)` 确认进程还在（应用崩溃会留下旧文件）。
- 请求 `POST https://127.0.0.1:<httpsPort>/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary`，正文 `{"forceRefresh":true}`，请求头 `Connect-Protocol-Version: 1` 与 `X-Codeium-Csrf-Token`；HTTPS 不通时改用 `http://127.0.0.1:<httpPort>`。本地服务用自签名证书，只对 `127.0.0.1` 接受，其他主机仍走系统校验，拒绝重定向。
- 返回 `response.groups[]`（目前是 Gemini、Claude 与 GPT 两组），每组的 `buckets[]` 带 `bucketId`、`window`（`5h` / `weekly`）、`remainingFraction`（0–1）与 `resetTime`。只保留 Gemini 组（按用户要求，Claude/GPT 组不显示、不记录）。每个桶一行，标签是“Gemini + 周期”（如 `Gemini 5 小时`）。排序是：剩余最少的 5 小时桶、剩余最少的每周桶，然后其余桶按周期与剩余排列。收起的刘海显示第一个（5 小时），展开面板固定显示前两行（5 小时与每周），设置里列出全部。没有 `remainingFraction` 或标了 `disabled` 的桶视为未知，不显示。
- 账号邮箱与套餐名来自同一服务的 `GetUserStatus`（`userStatus.email`、`userStatus.userTier.name`），只在设置里显示，失败不影响额度。
- 桌面应用没开时，改找正在运行的 `agy acp`（编辑器接入用的 ACP 服务，包括 Kettu 启动的 `agy acp` 与 T3 Code 以 `agy acp --gemini-dir ~/.t3/userdata/providers/antigravity/<hash>` 启动的服务）。它不写发现文件，但日志 `<Gemini 目录>/antigravity-acp/log/acp-server-<时间>-<pid>.log` 或 `<Gemini 目录>/antigravity-cli/log/acp-server-<时间>-<pid>.log` 开头写明端口（`Language server listening on random port at <端口> for HTTPS (gRPC)` / `for HTTP`）。在 `~/.gemini` 与 T3 Code 的各目录里按文件名取进程号，要求进程仍在、且 `proc_pidpath` 的文件名是 `agy`（或含 `antigravity`），只读日志前 64 KB。这个服务不要求 CSRF 令牌，请求不带令牌头，接口与返回格式和桌面应用相同。顺序：桌面应用优先，其次最新启动的 `agy acp`。（任务状态的 `acpTurns` 仍只读 `antigravity-acp/log`，避免把 Kettu 跨轮复用的长流日志误判为一直运行中。）
- 两者都没有时提示并保留上次额度，从不启动它们。交互式 `agy` 的本地服务需要一个拿不到的 CSRF 令牌（不带时返回 401），所以只开交互式 `agy` 时读不到额度。每 2 分钟最多查询一次。
- 没有采用云端接口：最初直接请求 `daily-cloudcode-pa.googleapis.com` 的 `fetchAvailableModels`，真实账号返回 `403 PERMISSION_DENIED`（服务只接受自家客户端）。CodexBar 的云端方案靠冒用客户端标识并自己刷新令牌，这里不做。

## 任务状态

每 2 秒扫描一次，只考虑最近两天修改过的文件，每个工具最多 100 个会话；长文件只读取末尾 4 MB，之后增量读取，不完整的行不会被当作事件。启动时不提示历史上已经完成的任务；一个会话文件第一次进入扫描范围时（例如 DSH 重写了早已超出两天窗口的旧缓存），即使内容是已完成，也不提示完成——只有监控自己看到的“运行中 → 结束”变化才提示。运行中超过 45 分钟没有任何事件时视为“未知”，不会被当成成功。

扫描结果的会话列表与错误信息没有变化时，不重复发布界面更新；完成与提问通知仍逐轮处理，任务完成后的额度刷新也保留。分钟推进或任一账号跨过额度过期阈值时会发布一次时钟更新，让倒计时、更新时间和“待更新”继续变化。

| 工具 | 文件 | 开始 | 完成 | 中断 / 失败 |
|---|---|---|---|---|
| Codex | `~/.codex/sessions/**/*.jsonl` | `task_started` / `turn_started` | `task_complete` / `turn_complete` | `turn_aborted` 等 / `task_failed` 等 |
| Claude Code | `~/.claude/projects/*/*.jsonl` | 用户消息；撞到用量上限后改为 `api-request` 行 | `stop_reason: end_turn` | `[Request interrupted by user` / `refusal`、请求失败（`isApiErrorMessage`） |
| Antigravity | `~/.gemini/` 下 `antigravity-cli`、`antigravity`、`antigravity-acp` 三个文件夹的 `conversation_summaries.db`，以及 T3 Code 给 `agy acp` 的独立目录 `~/.t3/userdata/providers/antigravity/<hash>/` 下同样三个文件夹（每次轮询重新列出）的 `conversation_summaries` 表 | `status` 为 `CASCADE_RUN_STATUS_RUNNING` / `BUSY` / `CANCELING`，或 `IDLE` 但 `not_fully_idle = 1`（后台命令或子代理还在跑），或仍在运行的 `agy acp` 日志里有未结束的一轮 | 从运行回到 `IDLE` 且 `not_fully_idle = 0`；刚等完后台工作时再看一次轮询 | 回到 `IDLE` 前看到过 `CANCELING` 记为中断；失败无法区分 |
| Cline | `~/.cline/data/sessions/*/session_*.json` | `starting` / `running` / `pending` / `stopping` | `completed`，或从运行回到 `idle` | `cancelled` / `failed`、`error` |
| Pi（命令行） | `~/.pi/agent/sessions/*/*.jsonl` | 用户消息，`stopReason: toolUse` | `stopReason: stop`（或 `length`） | `aborted` / `error` |
| PI-Desktop | `~/.pi-desktop/pi.sqlite` 的 `turns` 表 | `status = running` | `completed` | `aborted` / `error` |
| DSH | `~/.dsh/storages/session_projcache/sessions/session-*.json` | `turnBoundary.openTurnStartSeq` 或 `sessionStats.openStep` 存在 | 轮次结束（`turn/end`） | 无（DSH 的投影只记录边界，不记录结果） |

Antigravity 的数据库只读打开：只选 `conversation_id`、`status`、`last_modified_time`、`workspace_uris`、`not_fully_idle`、嵌套层级六列（没有 `not_fully_idle` 的旧表按 0 读），标题、预览和全文索引表从不读取；模型名另读对话自己的库，见下文；项目名取第一个工作目录的文件夹名。嵌套对话（子代理，`nesting_depth > 0`）不单独计数。桌面应用开着时会把旁边命令行和 `agy acp` 的对话镜像进自己的库，但镜像一律写成 `IDLE`，并且每走一步就把修改时间更新到最新；命令行自己的那一行运行时是 `RUNNING`，修改时间却停在上一轮结束时，这一轮结束才更新（2026-12-12 用 Kettu 实测）。所以同一个对话同时出现在桌面应用库和命令行 / `agy acp` 库里时，状态（含 `not_fully_idle`）取命令行的行，时间取两边较新的；只有桌面应用的副本比命令行的行新、且自己写着运行中时才用它（桌面应用自己接着跑这个对话，未实测）。只在一边出现的对话取修改时间较新的一行。命令行的行运行时可能带着几天前的时间，所以桌面应用库里两天内有动静的对话，在命令行库里不论时间一并读出（按对话 ID 查）。没有 `-wal` 文件（没有进程在写）时用 `immutable` 打开，避免在 Antigravity 的目录里生成 `-wal` / `-shm` 文件；有 `-wal` 时普通只读打开以读到最新页。

后台任务：命令超过 `WaitMsBeforeAsync` 仍没结束时转入后台，智能体这一轮先结束（`status` 回到 `IDLE`），命令结束后 Antigravity 把智能体唤醒继续，应用里同时显示“1 task running”。这段时间 `not_fully_idle` 为 1（Antigravity 二进制里 `fullyIdle` 的说明是“所有后台任务都结束”；智能体自己在跑、子代理没结束时也是 1），所以 `IDLE` 加 1 仍算运行中。后台工作结束、回到 `IDLE` 加 0 时，智能体通常紧接着被唤醒，这一刻不立即记为完成，而是再等一次轮询：下一次仍是 `IDLE` 才记为完成，期间变回 `RUNNING` 就继续跑，这样一个任务只报一次完成。这些阶段记在 `transitionID` 的前缀里（`background:`、`settling:`，取消过的一轮保留 `canceling:`，结束时记为中断）。

T3 Code 会同时开多个 `agy acp` 进程共用一个目录，每个新进程启动时把库里所有行按自己的视角重写，别的进程正在跑的对话会被写成 `IDLE`。所以每次轮询还会读仍在运行的 `agy acp` 的日志（`<Gemini 目录>/antigravity-acp/log/acp-server-<时间>-<pid>.log`，进程在且可执行文件是 `agy`）：`] Sending user message to conversation <id>` 开始一轮，`] Stream goroutine exited for <id>` 结束一轮。日志里有未结束一轮的对话一律显示运行中，活动时间取日志的修改时间；结束仍以库里回到 `IDLE` 为准。日志从上次读到的位置增量读，每行只取对话 ID；进程退出后它的日志不再读。

Kettu 用不带 `--gemini-dir` 的 `agy acp`，数据写在默认的 `~/.gemini/antigravity-cli/`，日志在 `antigravity-cli/log/acp-server-*.log`，不读。它每发一条消息新开一个 `agy acp`（上一个随之退出），每分钟左右还跑一次 `agy usage --json` 查额度，两者启动时都会重写对话库；实测都发生在一轮结束之后。新版 `agy acp` 的 `Stream goroutine exited` 只在进程退出时出现，不是一轮结束的标记，Kettu 的进程在几轮之间一直开着，按 T3 Code 的办法读日志会让对话一直显示运行中。

- Claude Code 主对话忽略子代理（`isSidechain`）和 meta 记录，也忽略本地命令写下的用户行（`<command-name>`、`<local-command-…>`、`<bash-input>` / `<bash-stdout>` 等，来自 `/context`、`/compact` 与 `!` 命令）和 `/compact` 写下的摘要（`isCompactSummary`），它们不会开始一轮回复；会调用模型的命令由随后的 assistant 行标记为运行中。子代理不单独计数；同一条消息被拆成多行时只计一次完成。后台子代理（`<会话>/subagents/*.jsonl`）仍在工作时（最后状态为运行中且 15 分钟内有活动），主对话即使已 `end_turn` 也显示运行中，完成提示推迟到子代理全部结束后再弹出一次；子代理以调用 `SubagentHandback` 交回报告视为结束（它不写 `end_turn`）。
- Claude Code 的请求最终失败时（用量上限、登录失效、连接断开），会写一条模型为 `<synthetic>`、带 `isApiErrorMessage: true` 的 assistant 行，记为失败（`transitionID` 前缀 `api_error:`）；`stop_reason` 为 `tool_use` 的那种是回复中途断开、Claude Code 会在同一轮里重试，不算结束。撞到用量上限（`error: rate_limit`，如 `apiError: usage_limit_reached`）后，Claude Code 仍会把排队的提示（包括后台子代理完成时的 `<task-notification>`）写成用户行，但不发出请求，所以这之后的用户行不再开始一轮；Claude Code 每发出一次模型请求会写一行 `api-request`，看到它（或旧版本里第一条真正的 assistant 行）才重新算运行中，之后恢复常规判断。
- DSH 的投影缓存是整份重写的 JSON（`record.rows` 里每行是 `{ver, seq, val}`），只在修改时间变化时读取；`sessionStats` 的 `openStep` 与 `turnBoundary` 的 `openTurnStartSeq` 决定是否运行中，轮次结束即视为完成，投影里没有成功 / 失败 / 取消的区分。`userQuestions.questions.active` 里的 `callId` 作为等待回答的标记，回答或消失后清除。空白会话（轮次与 Token 都为 0）保持未知。
- PI-Desktop 不写 Pi 的 JSONL，而是存进自己的 SQLite 数据库。Sea Coffee 以只读方式（`mode=ro`，不用 `immutable`，以便看到最新的 WAL 数据）打开，每次只查询每个会话最新一轮的状态、起止时间、模型和项目名，不读取消息内容；数据库被占用时跳过这一轮，不等待 PI-Desktop。运行中的轮次用会话的 `updated_at` 判断是否仍有活动，长时间运行不会被误判为“未知”。
- Codex 续聊会写回原创建日期的目录，因此按修改时间而非目录日期发现文件。
- Codex 会话的 `session_meta.originator` 以 `-aux` 结尾（如 Obsidian Claudian 插件起标题用的 `claudian-aux`）时，视为其他工具的后台调用：不计入运行中，也不提示完成。这类调用常常只写 `task_started` 就中断。
- Codex 的内部帮手以子会话运行，各有自己的会话文件：自动审查时审批每条命令的 guardian（`session_meta.source` 为 `{"subagent":{"other":"guardian"}}`，`thread_source: guardian_review`）、`/review`（`{"subagent":"review"}`）、压缩、记忆整理。它们在主任务的一轮之内运行，每次几秒就写一对 `task_started` / `task_complete`（2026-12-12 在 Kettu 实测：主任务跑着时每 10–20 秒审一次），所以同样不计入运行中、不提示完成。主任务用 `thread_spawn` 派出的子代理在做用户的活，照旧单独显示。
- 超过 4 MB 的 Codex 会话文件第一次读取时只读末尾 4 MB，但先单独读第一行（`session_meta`，约 20 KB，最多读 256 KB 找换行），项目名和会话类型都只写在这一行。
- 同时记录最近一次作答的模型名，用于完成提示：Codex 取 `turn_context.payload.model`，Claude Code 取 assistant 消息的 `message.model`（忽略错误占位 `<synthetic>`），Antigravity 的对话表没有模型名，改在对话第一次出现和每次状态变化时只读打开该对话自己的 `conversations/<id>.db`，取 `idx` 最大的一行 `executor_metadata`（本轮运行配置，protobuf）里字段 10 → 1 → 28 的字符串（如 `gemini-4-hydrogen-medium`，是内部代号加推理强度；对话 id 只接受 UUID 字符，不会拼成任意路径；读不到时保留上次的模型名，从未读到则不写），Cline 取会话文件的 `model`，Pi 取 assistant 消息的 `model`，DSH 取 `modelSelection.lastUsed.model`（显示时去掉 `deepseek/`、`cline-pass/` 这类路由前缀）。
- Pi 可以接入多个渠道。模型前缀为 `cline-pass/` 时，完成提示会注明经由 Cline Pass，例如 `Pi · Cline Pass · glm-5.3-flash`；它消耗的额度计入同一个 Cline Pass 账号，岛上的 Cline 额度会随之变化。
- 只保留事件类型、时间、项目目录名和模型名，对话内容只在解析时经过内存，不保存、不上传。

### AI 向你提问

只认各工具明确的“向用户提问”工具调用，只记录调用编号和时间，不读取也不保存问题内容。

| 工具 | 提问标记 | 是否知道“已回答” |
|---|---|---|
| Claude Code | assistant 消息里 `tool_use` 名为 `AskUserQuestion`，取其 `id` | 是：出现同 `tool_use_id` 的 `tool_result` 即已回答；用户中断或本轮结束也视为不再等待 |
| Codex | `response_item` 里 `function_call`，名字以 `request_user_input` 开头，取其 `call_id` | 否：`request_user_input_async` 发出后立刻返回、模型继续执行（真实记录里紧接着就是 `exec`），所以只在提问那一刻提示一次 |

- 弹窗只在“新提问”出现时触发一次：启动前已存在的提问、同一次扫描内就已回答的提问、超过 5 分钟才被读到的提问都不提示；子代理（`isSidechain`）的提问忽略。
- Claude Code 的提问会话保持“运行中”，同时带“等待回答”标记（`SessionState.awaitingAnswer`）：左侧液滴变紫蓝色脉动，展开面板标题写“Claude Code 在等你回答”。运行中超过 45 分钟没有任何事件仍按上文规则转为“未知”，等待标记随之不再显示。
- Antigravity、Cline、Pi 没有可识别的提问标记，暂不支持。各工具的“等待审批”同样不判断。
- 只有明确的提问工具才算：AI 在回复正文里以问句结尾并结束本轮，仍按普通“完成”处理。

## 凭据存储

- 文件：`~/Library/Application Support/SeaIsland/credentials.json`，目录 `0700`、文件 `0600`；拒绝符号链接和不属于当前用户的文件，权限被放宽时自动收紧。
- 写入：在同目录的私有临时目录中以 `O_EXCL` 创建文件，`fsync` 后原子重命名，失败时保留原文件；保存后重新读取核验。
- 为什么不用钥匙串：没有 Apple Developer Team ID 时，登录钥匙串的分区列表只能按二进制 cdhash 识别应用，每次重新编译或更新都会失去访问权。文件存储与 Codex、Claude 的 CLI 凭据处于同一保护级别（同一用户下的其他进程也能读取）。
- 旧版本存于钥匙串的凭据会在首次读取时导入：后台只做不弹窗的读取；读不到时提示在设置中点击“授权读取已存凭据”。读取失败不会被当作“没有凭据”，只有成功导入或确认不存在后才标记完成，之后不会再用旧条目覆盖新值。
- 后台钥匙串访问同时使用 `LAContext.interactionNotAllowed` 与 `SecKeychainSetUserInteractionAllowed(false)`；后者是进程级开关，因此所有钥匙串操作由同一把锁串行执行并在结束后恢复原设置。
- 构建时可用 `SEACOFFEE_SIGNING_IDENTITY` 指定签名证书，或在 `~/Library/Application Support/SeaCoffee/Signing/identity.json` 中写入证书 SHA-1 指纹；配置存在但证书不可用时构建失败，未配置时使用 ad-hoc 签名。

## 界面与动效

设置页额度详情直接读取各账号真实 `UsageSnapshot`，展示全部 `quotas`，不使用刘海演示数据或紧凑窗口筛选。钱包基准明确标为比例显示基准。每 30 秒更新过期标记（阈值同上）；此定时器仅重绘，不发起网络查询。重置时间写成 CC Switch 的倒计时“2h30m后重置”（超过 24 小时写“3d12h后重置”），底部写“3 分钟前更新”，精确时间放在悬停提示里；用完的窗口写“已用完”。失败说明沿用同一卡片的连接状态，已有数据保留。

API Key 输入框的已保存摘要由 `CredentialPreview.masked` 生成，仅在编辑值为空时显示；真实前缀为 `sk-` 时保留该前缀，主体至少 16 字符才显示首尾各 4 字符，否则隐藏全部主体。固定八个星号不透露原长度。摘要不进入编辑绑定或保存参数。

- 设置导航采用 SwiftUI `matchedGeometryEffect` 连接选中底板与悬停底板；悬停只反馈位置，不切换分区。导航和接入方式控件提供显式键盘焦点，支持空格和回车激活。
- 共享控件以 `interfaceReduceMotion` 传递应用内设置，并与系统减少动态效果合并，关闭选中态弹簧、按钮缩放与成功图标弹跳。刘海额度行数变化时平滑调整容器高度，减少动态效果时取消该过渡。

- 左侧为液态融球：运行中为橙色，每个正在运行的对话是一颗绕核心公转的小球，靠近时与核心融合、远离时分开，新对话从中心长出（最多 4 颗，超过时旁边显示数字）；完成时收拢为绿色并轻跳，失败或中断为红色并轻抖，空闲为灰色缓慢呼吸。用模糊加 alpha 阈值实现融合，减少动态效果时保持静止。
- 收起时右侧：各账号的小圆环与剩余百分比，颜色与 CC Switch 一致：剩余 ≥20% 绿、<20% 橙、用完红、未知灰。最多四项时排成 2×2。
- 展开面板：顶部是任务摘要，下面是账号列表，用细线分隔、不使用独立卡片。每个账号先显示标题，再按 CC Switch 的规则列出最多两行：第一行是最短的窗口（通常是 5 小时），第二行是其余窗口里剩余最少的一个（Claude 的每周 Sonnet 只在详情里显示），每行左侧是周期与倒计时，右侧是细额度条与等宽百分比；Codex API 只显示总占比，余额放在标题右侧。面板高度按实际行数计算，窗口固定为 520 × 480 pt，内容不能超出可点击区域（由 `check-account-isolation.sh` 检查）。
- 设置窗口 880 × 720 pt，左侧分为“账号与额度”“用量”“任务监测”“外观与交互”四个分区；切换分区保留未保存的字段。开关与下拉（监听开关、主题、悬停展开、减少动态效果、刷新间隔、开机自启）立即生效；需要校验的文本字段（站点地址、API Key、满格基准、会话目录、Codex CLI 路径）与已保存值不同时，底部才出现保存栏，提供“还原”和“保存并刷新”，保存成功的提示 3 秒后自动收起。账号页标题右侧的“刷新额度”与菜单栏“刷新额度”、状态岛底部的刷新按钮都调用同一次 `IslandModel.refresh()`，不会触发 Claude 的 `/usage` 兜底。配色、字号与间距见 `DESIGN.md`。
- 悬停即以阻尼弹簧展开；移开不等待，以 180 ms 缓出收起，重新进入可直接反向展开。浮层不激活应用，只有鼠标位于岛区域时接收点击，透明区域穿透。
- 完成动效：岛保持顶部固定，两侧收拢、下沿延伸为与刘海等宽的黑色背景，白色轮廓向内立体翻转后描出对勾，对勾下方随之淡入完成任务的工具与模型（如 `Claude Code · claude-opus-5-5`），再展开恢复，共约 3.3 秒；减少动态效果时静态显示 1.35 秒。失败与中断使用文字提醒，多个结束事件排队展示。提问弹窗复用同一套动效与时长，只是画的是问号（紫蓝强调色）、下方写的是“工具 · 项目”（如 `Claude Code · seacoffee`），并与完成事件在同一队列里依次展示。
- 动效顺序参考了 Apple Pay 与 Face ID 的公开演示（先立体翻转、后描勾），刘海两侧合拢为本项目设计，并非逐帧复制。
- 开机自启：设置“外观与交互”中的开关直接调用系统的 `SMAppService.mainApp` 注册或移除登录项，立即生效，不经过“保存”；状态始终从系统读回，不另存一份。系统要求批准时显示“打开登录项”按钮；登录项记录的是应用当前所在位置，移动应用后需要重新打开一次开关。
- 导出静态预览：`--render-preview dist/preview.png`（岛的四种状态：运行中、完成、提问、收起）、`--render-settings /tmp/settings.png`（设置三个分区，隐藏用户站点与路径，不读取凭据）。
- 导出同一套参数的动效预览：`dist/Sea\ Coffee.app/Contents/MacOS/SeaCoffee --render-motion dist/motion-preview.gif`，加 `--question` 导出提问版本。

## 应用图标

- 设计源文件为 `docs/icon.svg`（液态一滴 · 奶白），与左侧液态融球同一视觉语言。
- `scripts/make-icon.swift` 用 CoreGraphics + CoreImage 按同一几何重画：AppKit 的 SVG 渲染不支持 SVG 里的融合滤镜，因此同样以“模糊 + alpha 阈值（×32 − 14）”生成融合轮廓，每颗液滴各自的径向渐变模糊后被轮廓裁出。修改图标时请同时更新两者。

## 已知边界

- 任务监听依赖各工具的本地文件格式，不是官方事件订阅；只有明确的结束事件才提示完成，只有明确的提问工具调用才提示提问，不推断进度，也不判断“等待审批”。DSH 的投影缓存是节流写入（每 200 个事件或 5 秒），运行状态与完成提示可能晚几秒，也不区分本轮是成功、失败还是取消。
- 多屏时优先选择带刘海的屏幕，暂不支持手动选屏；全屏与多 Spaces 下的行为可能因机器而异。
- 暂不支持组织套餐、多账号与自动更新。


## Droppy 接入

`Sources/SeaCoffee/DroppyExtension.swift` 在 `SEACOFFEE_DROPPY` 条件下编译。`SeaCoffeeDroplet` 创建同一个 `IslandModel`，将其发布到 Shelf、Live Activity 和 HUD；独立版的 AppDelegate 不进入插件构建。构建脚本把当前源文件复制到被忽略的 `.build/droppy-package`，保持一份维护源代码，再通过官方 SDK 构建脚本链接宿主 DroppyKit.framework。最终插件不携带第二份 SDK。

`SeaCoffeePreferences.shared` 在插件中使用 `com.seacoffee.SeaIsland` 配置域，避免读写 Droppy 的同名偏好；凭据继续使用 SeaIsland 的现有本地存储。账号设置在插件拥有的独立窗口中打开，关闭插件会关闭窗口、取消订阅、停止监听和刷新、清空通知队列并撤下活动。停止后的模型拒绝重新启动查询；监听 generation 失效阻止已排队回调重新触发通知。

通知通过 `noticePresented` 传给宿主；HUD 被宿主拒绝时不强占或重试，任务状态仍在 Shelf 的任务页可见。开发 harness 仅启用演示数据，不开始账号查询、会话扫描或凭据操作。

收起状态持续发布 `LiveActivityState` 并设置 `joinsPersistentActivitySet: true`；无任务也保留额度，只有停用时发布 nil。两翼使用宿主交互宽度，每侧最多两行，显示各来源的首个额度、服务商图标和圆环，左侧同时显示任务指示。未知显示破折号，首次查询显示加载环，过期值减淡并标记时钟；完整周期和错误信息留在 Shelf。模型变更会更新视图和活动辅助功能标题。刷新沿用设置的间隔（默认 5 分钟）和账号节流（Claude / Antigravity 最短 120 秒）。

插件回归检查：构建暂存目录后，在 `.build/droppy-package` 中设置 `SEACOFFEE_DROPPYKIT_PATH`，运行 `swift run SeaCoffeeDropletChecks`。覆盖真正空闲时常驻、查询结果更新、未知值与停用撤下。harness 设置 `SEACOFFEE_PREVIEW_IDLE=1` 可导出空闲演示预览，仍不访问真实账号。
