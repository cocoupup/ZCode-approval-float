# ZCode 审批浮窗 — 交接文档

> 更新时间：2026-12-05 14:30 ｜ 位置：仓库根目录
> ｜ 分支：`feat/p2a-stop-notify`（开发，含完整历史）；`publish` 与它同树，已推送
> GitHub `main`（`https://github.com/cocoupup/ZCode-approval-float`）
>
> 参照实现：一份 DeepSeek Harness 版审批浮窗（本地项目，未随本仓库发布）。
> **本项目代码与文档独立维护**，只借鉴它的 Toast 结构与踩坑结论，不改动它的任何文件。
>
> 给接手人：先读 §0 → §7（已验证）→ §9（未验证）→ §10（下一步）。
> 要动代码再看 §3（架构）与 §8（坑）。§2 是立项根据，改架构前必须确认仍然成立。

---

## 0. 一页速览

**做什么**：ZCode 在前台时，审批交还它的原生卡；被遮住、最小化或收进托盘时，
审批变成一条带三个按钮的 Windows Toast。主会话跑完一轮时，若用户不在 ZCode 前，
再弹一条完成通知：可以直接在通知里输入下一轮指令（点「发送」就续跑），也可以点
固定按钮（继续 / 知道了 / 重做），或点「回复…」弹小窗；点通知正文会把 ZCode 窗口
还原并提到前台。

**怎么做**：纯插件，只用 `PermissionRequest` 和 `Stop` 两个 hook，**不需要任何宿主补丁**，
不受 ZCode 升级影响。通知在 Windows 里注册的应用名是 **ZCode-Toast**（AUMID
`zcode-approval-float`），与 ZCode 自己的通知（`dev.zcode.app`）是两条独立通道。
唯一需要编译的部件是 COM 激活器（`activator\ZafToastActivator.cpp`，注册时用本机 MSVC
编译）：它既提供 Toast 内输入，也负责"点正文提窗口"——注册了 `CustomActivator` 后，
所有 Toast 激活都由它接走。没有工具链时自动退回「回复…」弹窗，提窗口改由协议 handler 做。

**现在能用到什么程度**

| 能力 | 状态 |
| --- | --- |
| 审批：Toast 投递 / 撤回 / 协议激活 | ✅ 真机 |
| 审批：前台判定（前台 / 最小化 / 托盘 / 其他程序 / 无前台） | ✅ 离线 + 真机 |
| 审批：点按钮 → allow / allow-session / deny | ✅ 离线全通 + 真机多次 |
| 审批：并发多会话互不串台 | ✅ 离线（双 hook 并发） |
| 审批：hook 被 ZCode 杀死后自动撤窗 | ✅ 真机（树杀，2 秒内） |
| 审批：超过 5 分钟的长等待 | ✅ 真机：330 秒后点 Toast 正常结算，旧 300 秒上限已消失 |
| 通知：一轮结束弹完成通知（仅 ZCode 不在前台时） | ✅ 真机，门控双向验过 |
| 通知按钮：继续 / 知道了 / 重做 | ✅ 离线全通；「知道了」只关窗、不带回复 |
| 快捷回复：固定按钮 / 「回复…」弹窗 → 会话续跑 | ✅ 真机（两条路径都验过） |
| 快捷回复：通知内直接输入（真 Toast 输入框） | ✅ 真机：输入「测试」→ `decision:"block"` |
| 点正文：还原 + 前置 ZCode 窗口 | ✅ 离线（托盘 / 最小化两种起点）；原生实现 32ms |
| 卸载：注册表 / 协议 / 看护任务 / 运行时文件全清 | ✅ 真机 `leftovers=0`，重装自动重建 |
| 图标：Toast 头部显示 ZCode 的 Z | ✅ 真机截图；旧安装自动删键重建 |

**几条命令确认环境没坏**

```powershell
powershell -NoProfile -File tools\control.ps1 -Status                    # 探针模式与日志
powershell -NoProfile -File tools\foreground-test.ps1                    # 前台判定
powershell -NoProfile -File tools\probe-toast-test.ps1 -Action allow     # 审批完整链路
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action dry       # 通知（走门控）
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action reply -ReplyIndex 0   # 「继续」
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action ack -ReplyIndex 1     # 「知道了」
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action open      # 点正文
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action inline    # 内嵌输入全链路
powershell -NoProfile -File tools\toast-test.ps1 -Action audit           # 注册/任务/文件残留
```

**关键文件**

```text
plugins\zcode-approval-float\hooks\permission-probe.ps1   # 审批 hook 入口，7 种模式
plugins\zcode-approval-float\hooks\stop-notify.ps1        # 完成通知 + 快捷回复
plugins\zcode-approval-float\activator\ZafToastActivator.cpp # COM 激活器源：Toast 内输入 + 点正文提窗口
plugins\zcode-approval-float\hooks\reply-input.ps1        # 「回复…」弹出的小输入框
plugins\zcode-approval-float\hooks\focus-window.ps1       # 点正文提窗口（无激活器时的回退路径）
plugins\zcode-approval-float\hooks\foreground.ps1         # 前台判定（纯库）
plugins\zcode-approval-float\hooks\toast-engine.ps1       # Toast / 注册 / 决策会合（纯库）
plugins\zcode-approval-float\hooks\toast-sweeper.ps1      # 孤儿 Toast 看护（任务计划宿主）
plugins\zcode-approval-float\assets\zcode-toast.ico       # Toast 头部图标（Z）
tools\                                                    # 验证、卸载、图标生成脚本
```

---

## 1. 目标与边界

- ZCode 在前台且可见 → 原生审批卡（默认行为，插件不干预）。
- ZCode 不在前台（被遮住 / 最小化 / 收进托盘 / 锁屏）→ 外部 Windows Toast，三按钮：
  「允许一次」「本会话允许」「拒绝」。
- 外部不可用或异常 → 回退原生，绝不阻断用户。
- 主会话一轮结束、且 ZCode 不在前台 → 完成通知；可配置成带回复按钮，点击后会话续跑。
- 点通知正文 → 把 ZCode 窗口还原并提到前台（不切到具体会话，见 §9）。
- **非目标**：不修改 ZCode 自身文件；不接管 `yolo`/全自动模式（该模式不产生审批请求）。

---

## 2. 关键前提：ZCode 的 hook 能力

以下结论取自本机运行时 `<ZCode 安装目录>\resources\glm\zcode.cjs`（2026-11-30 构建），
不是文档推测。**改架构前必须确认仍然成立。**

### 2.1 支持的事件（恰好 7 个）

```text
SessionStart / UserPromptSubmit / PreToolUse / PermissionRequest
PostToolUse / PostToolUseFailure / Stop
```

### 2.2 `PermissionRequest` 的返回值（严格校验，多一个键整条丢弃）

```js
{ hookSpecificOutput: { hookEventName: "PermissionRequest", decision:
    { behavior: "allow",
      permissionUpdates: [{ type: "addRules", behavior: "allow"|"deny"|"ask",
                            rules: [{ toolName, ruleContent? }] }],
      updatedInput? }
  | { behavior: "deny", message?, interrupt? }
} }
```

### 2.3 `Stop` 的输入与返回值（P2 用的就是这两个字段）

```text
输入  agent_type / hook_event_name / permission_mode / session_id /
      transcript_path / last_assistant_message / stop_hook_active
输出  顶层 decision:"approve"|"block"（不是 hookSpecificOutput）
      block + reason → 会话继续，reason 作为 hook_context 注入（不是用户消息）
      hookSpecificOutput 只有 { additionalContext? } 一种形态
续跑上限  U0c = 3，且要求 additionalContexts 非空
```

`stop_hook_active=true` 表示"本轮已经因为 Stop hook 续跑过一次"，拿来防连环通知。

### 2.4 输入字段与其它事实

```text
通用      agent_type / hook_event_name / permission_mode / session_id / transcript_path
工具事件  tool_name / tool_input / tool_use_id
审批额外  permission_suggestions     // 系统给出的授权建议，省掉自己拼权限指纹
```

- hook 走 stdin 传 JSON（**UTF-8 字节**，见 §8.4-20）；**stdout 只认 JSON**，日志一律写文件。
- 退出码 `0` 放行、`2` 阻断，其它非零算失败。
- `process` 类型 hook 是"可执行文件 + 参数数组"，不走 shell；`timeoutMs` 单位毫秒。
- 插件模板变量 `${CLAUDE_PLUGIN_ROOT}` / `${CLAUDE_PLUGIN_DATA}` 在命令、参数、环境变量里都可用。
- **`${ZCODE_PLUGIN_DATA}` 只注入 hook 进程**，终端里跑控制脚本拿不到——本项目统一用固定目录
  `%LOCALAPPDATA%\zcode-approval-float`，hook 与工具读同一份。

### 2.5 权限结算是一个三方竞速（这条决定了一切）

```js
Promise.race([ Promise.all([注册审批请求, hook 链]), 客户端决策 ])
```

- 请求一注册，**原生审批卡立刻渲染**；hook 在另一条赛道并行执行；
- **谁先返回谁生效**：hook 先返回 → 卡片关闭；用户点卡片 → hook 被
  `taskkill /pid <hook> /T /F` 杀掉（`/T` 连子进程树一起杀）。

由此推出的硬约束（都已在真机验证）：

1. **双弹窗无法从插件侧抑制**。只要 hook 不立刻返回，卡片就一直留着——这是把判定改成
   "ZCode 在前台就不弹 Toast"的直接原因（§4.1）。
2. **hook 被杀时不会执行任何清理代码**（PowerShell 不走 `finally`），Toast 的撤回必须由
   进程树之外的看护完成（§3.4）。
3. **超时不会自动放行**：hook 超时后 ZCode 继续等客户端决策。

### 2.6 hook runner 必须显式开启

`zcode.cjs` 的 `DTt()` 在 `config.enabled` 为假时直接返回空数组，runner 根本不创建：

```js
function DTt(e){
  let t = e.config.enabled ? QBa(e) : [];   // ← 关闭时直接空数组
  ...
}
```

所以 `~/.zcode/cli/config.json` 必须有 `"hooks": { "enabled": true }`。
官方文档"插件贡献 hook 时 runner 自动启用"在本版本**不成立**。

---

## 3. 架构

### 3.1 组件与两条数据流

```text
【审批】PermissionRequest
┌─ hook 进程（PowerShell，ZCode 拉起，随时可能被杀）────────────┐
│ 1. 读 stdin 的 hook JSON                                    │
│ 2. 前台判定 → 是 ZCode 就 exit 0（原生卡，不输出）           │
│ 3. 否则：写 pending\<tag>.json → 记 token → 投递 Toast       │
│ 4. 轮询 actions\*.url，用 token 认领自己那条 → 输出决策 JSON │
└──────────────────────────────────────────────────────────────┘
        │ 点击按钮                              │ 投递时
        ▼                                      ▼
  协议 handler（wscript + VBS）        计划任务 ZCodeApprovalFloatWatch
  写 actions\<随机>.url                → watch.vbs → toast-sweeper.ps1
                                       轮询 pending：hook 死了就撤 Toast

【通知与回复】Stop
hook 读 stdin → 门控（ZCode 在前台就退出）→ 投递通知
   ├ 普通通知：无按钮，正文带 launch=…open=1&session=<id>，投完即退
   └ reply 开启：带按钮，等 replyWaitMs
        ├ 固定按钮 → actions 文件带 &r=N → 映射回文案（ack 条目不产生回复）
        ├ 「回复…」→ handler 拉起 reply-input.ps1 → 弹窗 → 写 &reply=<文本>
        └ 拿到文本 → stdout 输出 {"decision":"block","reason":文本} → 会话续跑

【点正文】launch=…open=1
  注册了激活器（默认）→ AUMID 的 CustomActivator 接走：原生还原+前置窗口，
                        并写 actions 文件释放等待中的 hook
  没有激活器         → 协议 handler 的 open=1 分支 → focus-window.ps1 → 同上
```

### 3.2 文件与运行时数据

工程：

```text
<repo>\
  HANDOVER.md  README.md  .gitignore
  plugins\marketplace.json                         # 本地开发市场
  plugins\zcode-approval-float\
    .zcode-plugin\plugin.json                      # 插件清单
    assets\zcode-toast.ico                         # Toast 头部图标（ZCode 的 Z）
    activator\ZafToastActivator.cpp                # 内嵌输入的 COM 激活器源（注册时编译）
    hooks\hooks.json                               # PermissionRequest → probe；Stop → stop-notify
    hooks\permission-probe.ps1                     # 审批入口，7 种模式
    hooks\stop-notify.ps1                          # 完成通知 + 快捷回复
    hooks\reply-input.ps1                          # 「回复…」文本框
    hooks\focus-window.ps1                         # 点正文 → 前置 ZCode（注册时复制，VBS 调用）
    hooks\foreground.ps1                           # 前台判定（纯库）
    hooks\toast-engine.ps1                         # Toast/注册/会合（纯库）
    hooks\toast-sweeper.ps1                        # 孤儿 Toast 看护（任务计划宿主）
  tools\
    control.ps1 watch.ps1                          # 模式切换 / 跟日志
    toast-test.ps1 foreground-test.ps1             # M1 / M2 验证
    probe-toast-test.ps1                           # M3 端到端验证
    stop-notify-test.ps1 sample-stop.json          # P2 离线验证 / 样例输入
    make-icon.ps1                                  # 从 ZCode 图标生成 assets\zcode-toast.ico
    sample-permission-request.json                 # 离线样例输入
```

运行时（固定目录，hook 与工具共用）：

```text
%LOCALAPPDATA%\zcode-approval-float\
  probe.log      # 审批 hook：start / gate / toast-posted / toast-decision / end
  notify.log     # 通知 hook：start / gate / skip / posted / reply / reply-none
  toast.log      # Toast 投递、撤回、注册、看护动作
  actions.log    # 协议 handler 收到的每次点击（含弹窗写入）
  mode.json      # 审批探针模式，缺省 native
  notify.json    # 通知开关，可选（见 §5.2）
  actions\       # 每个点击一个 <随机>.url，被对应 hook 认领后删除
  pending\       # 每条待审批一个 <tag>.json（hookPid + 启动时间 + 过期时间）
  watch.vbs      # 任务计划启动器（按需生成）
  approval-handler.vbs   # 协议 handler（注册时生成；含 input=1 / open=1 两个分支）
  reply-input.ps1        # 文本框脚本副本（注册时复制，供 VBS 调用）
  focus-window.ps1       # 前置窗口脚本副本（注册时复制，供 VBS 调用）
  focus.log      # 点正文的记录：focused / no-window / focus-error
  zcode-toast.ico        # 图标副本（注册时复制，IconUri 指向它）
  ZafToastActivator.exe  # 内嵌输入激活器（注册时由 cpp 编译，CLSID 的 LocalServer32）
  activator.log  # 激活器日志：main-start / activate / recorded
  decision.json  # 仅 control 模式使用
```

### 3.3 一次审批的完整时序（含失败路径）

1. hook 启动 → `pending-created` → `Start-ZafToastWatcher`（任务计划 `/run`）→ `show-ok`。
2. **成功**：用户点 Toast → VBS 写 `actions\<随机>.url` → hook 按 token 认领 →
   输出 `hookSpecificOutput` → `remove-ok` + 删 pending → 看护自然退出。
3. **超时**：hook 等满 `waitMs` → `toast-timeout` → 删 Toast 与 pending → 输出空（回退原生）。
4. **用户点了原生卡**：ZCode `taskkill /T` 杀 hook → 看护发现 pid 消失 →
   撤 Toast + 删 pending（实测 2 秒内）。

### 3.4 并发与去重

- **tag**：每条 Toast 一个，≤16 字符（`z` + pid hex + 6 位随机）。只用于撤回。
- **token**：32 位随机 hex，写进所有按钮 URL，**只用于认领**。hook 扫到动作文件先比 token，
  不匹配就原样留着——A 的点击不会被 B 的轮询吃掉。
- 不需要端口分配、不需要 broker、不需要 PID→端口映射。
- 通知的 tag 不复用；续跑后的 Stop 因 `stop_hook_active` 直接跳过，不会连环弹。

### 3.5 超时的三层

| 层 | 位置 | 现状 | 能否改 |
| --- | --- | --- | --- |
| hook 进程上限 | `hooks.json` → `timeoutMs` | 审批 **1800000**（30 分钟）；Stop **90000**（盖住 `replyWaitMs`） | 能，本项目文件；**新会话生效** |
| ZCode 内部等待 | `zcode.cjs` → `permissionTimeoutMs` | 未配置时由 broker 决定 | 不能，用户侧无开关 |
| 探针自身等待 | `mode.json` → `waitMs` | 按场景设置 | 能 |

实测：旧值 300000 时，第 300.0 秒 ZCode 记 `hook.run.failed`（`durationMs=300021`），
随后仍等客户端决策（不自动放行）。提到 30 分钟后该现象消失，见 §7.3。

---

## 4. 判定规则

### 4.1 前台门控（`foreground.ps1`）

| 状态 | 判定 | reason |
| --- | --- | --- |
| 无前台窗口（锁屏 / 切桌面） | toast | `no-foreground-window` |
| 前台是别的程序 | toast | `foreground-<name>` |
| ZCode 窗口不可见（收进托盘，兜底分支） | toast | `zcode-hidden` |
| ZCode 已最小化 | toast | `zcode-minimized` |
| **ZCode 在前台、可见、未最小化** | **native** | `zcode-foreground` |

**空闲时间不参与判定**，只写日志。理由：ZCode 在前台时卡片本来就在屏幕上，再弹一个角标
只会让用户把同一个问题答两遍（2026-12-01 真机实测过这种双弹窗）。

判定只看 `GetForegroundWindow` 的进程名 + `IsWindowVisible` + `IsIconic`；
QUNS（`SHQueryUserNotificationState`）只用于选 Toast 通道，不参与门控。

### 4.2 Toast 通道选择

QUNS 枚举按 SDK 序号（**不是从 0 开始**）：

```text
1 NOT_PRESENT   2 BUSY   3 D3D_FULL_SCREEN   4 PRESENTATION
5 ACCEPTS_NOTIFICATIONS   6 QUIET_TIME   7 APP
```

抑制态（1–4、6、7）走 `urgent`（build ≥ 22621）或 `alarm`（更老系统），
其余（含查询失败 `-1`）走 `reminder`。本机 build 26300，抑制态用 `urgent`。

### 4.3 Toast 结构上的硬限制

- `Tag` ≤ 16 字符，`Group` ≤ 64；
- XML 元素顺序必须是 `visual → audio → actions`，`audio` 放到 `actions` 之后会被忽略，
  甚至让整条内容失效；
- `AUMID` 必须在 `HKCU\Software\Classes\AppUserModelId\<aumid>` 注册 `DisplayName`，
  否则 `CreateToastNotifier` 报 `0x80073D54`；
- 未打包应用的头部图标只能来自同一个键的 `IconUri`（全路径，指向数据目录里的副本）。
  它**不需要 Start 菜单快捷方式**（已用干净 AUMID 对照验证）；
- 通知平台按 AUMID **缓存**图标：先无图标投递过，之后补 `IconUri` 也不生效，必须把 AUMID
  键删掉重建。实测删键重建后同一 AUMID 立刻出新图标（§7.6），所以 `Register-ZafToastApp`
  在发现 `IconUri` 不匹配时会重建键；
- 借用别的应用的 AUMID 会把点击路由到对方的 activator，静默丢弃；
- **Toast 输入框的值只能走 background 激活**：按钮要同时带 `hint-inputId` 和
  `activationType="background"`，并且 AUMID 的 `CustomActivator` 指向自己的 CLSID。协议激活
  只带回 URL；缺 `hint-inputId` 时 `NOTIFICATION_USER_INPUT_DATA` 只有 Key、没有 Value；
- 协议激活只回传按钮的 `arguments`，**Toast 里文本框的值永远拿不到**（§8.4-21）。

---

## 5. 安装与配置

### 5.1 安装

1. **插件市场 → 添加 → 添插件市场**，目录填本仓库的 `plugins` 目录；
2. 进入 **个人 → dev-zcode-approval-float → ZCode Approval Float → 安装**；
3. 确认 `~/.zcode/cli/config.json` 有 `"hooks": { "enabled": true }`：

   ```powershell
   node -e "const j=require(process.env.USERPROFILE+'/.zcode/cli/config.json');console.log(j.hooks)"
   # 期望 {"enabled":true}
   ```

4. **新开一个会话**（`config.json` 与 `hooks.json` 都在会话启动时读取）。

### 5.2 运行时开关

审批（`mode.json`，用 `tools\control.ps1` 改）：

```powershell
powershell -NoProfile -File tools\control.ps1 -Mode native        # 缺省，插件完全隐形
powershell -NoProfile -File tools\control.ps1 -Mode toast -WaitMs 360000
```

通知（`notify.json`，可选，缺省即开启）：

```json
{
  "enabled": true,
  "silent": false,
  "reply": false,
  "replyWaitMs": 60000,
  "replyInput": true,
  "always": false,
  "maxBodyChars": 160,
  "replies": [
    { "label": "继续", "text": "继续" },
    { "label": "知道了", "ack": true },
    { "label": "重做", "text": "刚才的结果不对，换个思路重做" }
  ]
}
```

| 键 | 作用 |
| --- | --- |
| `enabled` | `false` 关掉全部通知 |
| `silent` | `true` 静音（缺省带声音；ZCode 自己的通知关了之后这是唯一提示音） |
| `reply` | `true` 时通知带按钮，点击后会话续跑；**默认关**，因为每轮最多多等 `replyWaitMs` |
| `replyWaitMs` | 等点击/输入的时长 |
| `replyInput` | `false` 时不显示「回复…」，只留固定按钮 |
| `replies[].ack` | `true` 表示该按钮只关通知、**不产生任何消息**（缺省的「知道了」） |
| `always` | 跳过前台门控，只用于测试 |
| `replies` | 固定按钮的文案与对应的话 |
| `maxBodyChars` | 通知正文截断长度（缺省 160） |
| `foregroundProcess` | 视作"应用在前台"的进程名（缺省 `ZCode`） |

### 5.3 改完代码必做

```powershell
# 1) 同步安装副本（ZCode 跑的是 cache 里的那份；assets 也要一起同步）
#    路径里的版本号跟着「当前已安装版本」走，现在是 0.2.1
cp -r plugins\zcode-approval-float\* `
   $env:USERPROFILE\.zcode\cli\plugins\cache\dev-zcode-approval-float\zcode-approval-float\0.2.1\

# 2) 改了协议 handler（VBS）、DisplayName、图标或激活器源码要重新注册
#    （激活器源码变新会自动重编，约 5 秒；没装 MSVC 会跳过并把内嵌输入降级成弹窗）
powershell -NoProfile -File tools\toast-test.ps1 -Action register

# 3) 新开一个会话让 hooks.json 生效
```

`Test-ZafToastRegistered` 现在**比对 `DisplayName` 和 `IconUri`**：改名或换图标都会自动重注册，
后者的注册会先删键重建（通知平台按 AUMID 缓存图标，见 §4.3）。但 VBS 内容变了它看不出来，
仍要手动跑第 2 步。

### 5.4 卸载

从市场移除插件只会停止调用 hook，Windows 侧的注册、任务和运行时文件都还在。手动清：

```powershell
powershell -NoProfile -File tools\toast-test.ps1 -Action audit              # 先看有什么
powershell -NoProfile -File tools\toast-test.ps1 -Action uninstall -DryRun  # 再看会删什么
powershell -NoProfile -File tools\toast-test.ps1 -Action uninstall          # 真删
powershell -NoProfile -File tools\toast-test.ps1 -Action audit              # 每行都应是 absent
```

`uninstall` 按这个顺序清：

1. 按 `pending\*.json` 里的 tag 撤掉还挂在屏幕上的 Toast（否则留下点不动的按钮）；
2. `HKCU\Software\Classes\AppUserModelId\zcode-approval-float`（连同 `CustomActivator`）；
3. `HKCU\Software\Classes\zcode-approval-float`（协议 handler）；
4. `approval-handler.vbs`、`reply-input.ps1`、`watch.vbs`、`zcode-toast.ico`、
   `ZafToastActivator.exe`；
5. `HKCU\Software\Classes\CLSID\{7C3E1B42-5A6D-4F0E-9B27-2E4D8A6C1F35}`（激活器）；
6. 计划任务 `ZCodeApprovalFloatWatch`；
7. `pending\`、`actions\`、`mode.json`、`notify.json`、`decision.json` 与五个日志，最后删空目录。

`-KeepLogs` 保留四个日志便于排障。删掉 `mode.json` 等于回到缺省 `native`，删掉
`notify.json` 等于回到缺省开启，所以清理不会改变下次重装的默认行为。

只想撤销注册、保留数据用 `-Action unregister`。

「注册时创建了什么」和「卸载时清什么」是同一份清单：`Get-ZafRuntimeArtifacts`
（`toast-engine.ps1`），`uninstall` / `audit` / 文档都从它取，新增产物只改一处。

---

## 6. 验证

### 6.1 离线（不需要 ZCode）

```powershell
# 审批探针
Get-Content tools\sample-permission-request.json -Raw |
  powershell -NoProfile -ExecutionPolicy Bypass -File `
    plugins\zcode-approval-float\hooks\permission-probe.ps1 -Mode allow
# 期望：{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}

powershell -NoProfile -File tools\toast-test.ps1 -Action status      # 注册状态
powershell -NoProfile -File tools\toast-test.ps1 -Action show        # 三按钮 Toast
powershell -NoProfile -File tools\toast-test.ps1 -Action remove
powershell -NoProfile -File tools\foreground-test.ps1               # 前台判定
powershell -NoProfile -File tools\probe-toast-test.ps1 -Action allow # 点击 → 决策

# 通知
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action dry              # 走门控，只打印
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action show             # 真弹一条
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action reply -ReplyIndex 0  # 「继续」
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action ack   -ReplyIndex 1  # 「知道了」
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action open             # 点正文（提窗口）
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action inline           # 内嵌输入全链路

# 卸载（audit 只读；uninstall 先 -DryRun 看清单，见 §5.4）
powershell -NoProfile -File tools\toast-test.ps1 -Action audit
powershell -NoProfile -File tools\toast-test.ps1 -Action uninstall -DryRun
```

`probe-toast-test.ps1` 以样例输入启动 `-Mode toast -ForceToast`，等探针发布 token，
再用真实协议 `zcode-approval-float://allow?token=…` 模拟点击，最后校验 stdout。
`stop-notify-test.ps1 -Action reply` 同理：投递带按钮的通知，然后模拟点击第 N 个按钮。

`ack` / `open` 两个用例**必须看到对应日志事件**才算通过（`notify.log` 里的 `ack` /
`opened`）——只检查 stdout 为空会把"hook 根本没收到点击、干等到超时"判成 PASS。

`-Action open` 只验证 hook 侧（收到 `open` 动作、不产生决策、立刻退出），**不会**真的去点
通知正文；提窗口本身要真机点一次，看 `focus.log` 的 `ok` 字段。

### 6.2 真机：审批

前置：会话权限模式会弹审批（`build` 之类，`yolo` 不产生请求）；runner 已开；源码已同步。

```powershell
powershell -NoProfile -File tools\control.ps1 -Mode toast -WaitMs 360000
# 触发一次工作区外操作（例如往桌面写文件）；观察 Toast / 卡片
powershell -NoProfile -File tools\control.ps1 -Mode native   # 看完切回
```

| 参数 | 作用 |
| --- | --- |
| `-Mode toast -ForceToast` | 跳过前台门控，强制走 Toast |
| `-Silent`（探针参数） | 投递时静音 |
| `-ForegroundProcess <name>` | 换一个"被监视进程"，构造分支 |

### 6.3 真机：通知与回复

```powershell
# reply 默认关，要测就先打开（必须用 Set-Content -Encoding UTF8，别用 > 重定向）
'{"always":true,"reply":true}' | Set-Content -LiteralPath "$env:LOCALAPPDATA\zcode-approval-float\notify.json" -Encoding UTF8
# 然后新开会话，随便跑一轮；通知会立即弹出（always 跳过门控）
# 测完删掉 notify.json
```

> 注意：`hooks.json` 只在会话启动时读，本会话改不了。用"新建会话"是最省事的验证方式
> （`CreateSession` 工具或界面上新开都行）。

---

## 7. 已验证结论

### 7.1 P0 三问（2026-12-01 21:04–21:07，真机）

| # | 问题 | 结果 | 证据 |
| --- | --- | --- | --- |
| 1 | hook `allow` 能放行并跳过原生审批 | ✅ | 文件被创建；`tool.permission.resolved` 记 `reason:"Allowed by PermissionRequest hook"` |
| 2 | hook `deny` 能阻断 | ✅ | 文件未创建；`reason:"Rejected from ZCode approval probe"` |
| 3 | 阻塞期间外部结算会不会终止 hook | ✅ 会 | hold 模式只留 `hold-begin`，外部结算后进程消失，没有 `hold-end` |

### 7.2 M1–M4

| 里程碑 | 结论 |
| --- | --- |
| M1 Toast 引擎 | 三按钮 Toast 可投递、可撤回；中文与 `urgent` 通道正常 |
| M2 前台判定 | 4 种状态判定正确；开关窗口 / 最小化 / 托盘分支与设计一致 |
| M3 决策回传 | allow / allow-session（带 `permissionUpdates`）/ reject / 超时回退全通过；双 hook 并发不串台 |
| M4 生命周期 | hook 被 `taskkill /T` 杀死后，任务计划看护 2 秒内撤窗；`pending` 归零 |

### 7.3 M5 长等待（2026-12-01 23:35–23:55，真机）

前两轮由人点原生卡结算，只能证明"不超时"：

| 时间 | 事件 | 数字 |
| --- | --- | --- |
| 23:35:18 | Toast 投递 | 起点 |
| 23:40:30 | 点原生卡 | hook `durationMs=312984`，`outcome=cancelled` |
| 23:40:34 | 第二次投递 | 起点 |
| 23:45:56 | 点原生卡 | `durationMs=322407`，`outcome=cancelled` |

第三轮由脚本点 Toast，完整闭环：

| 时间 | 事件 |
| --- | --- |
| 23:50:04.645 | Toast 投递（`tag z75c0dd7151`） |
| 23:55:34.644 | 按协议 URL 点「允许一次」＝投递后 **330.0 秒** |
| 23:55:34.752 | `action-taken` → `toast-decision allow` → `end outcome=toast-decision` |
| 23:55:34.795 | `tool.permission.resolved reason="Allowed by PermissionRequest hook"` |

结论：

- **旧值 300 秒的天花板已经消失**；当天三条 `≈300000 timed_out` 全属于改配置之前的旧会话。
- 排障要点：**成功的 PermissionRequest hook 不写 `hook.run.failed`**。看
  `tool.permission.resolved` 的 `reason`，或拿 `toast-posted` 与 `toast-decision` 两个时间戳相减。
- 测试经验：`-ForceToast` 下原生卡就摆在前台屏幕上，**坐着的人几乎必然会去点它**，一按 hook 就死。
  测 Toast 路径就让自动化点，人全程不碰屏幕。

### 7.4 P2 通知与快捷回复（2026-12-02 00:01–00:39）

离线用例（`tools\sample-stop.json` + `tools\stop-notify-test.ps1`）：

| 用例 | 结果 |
| --- | --- |
| ZCode 在前台（默认门控） | `skip reason=zcode-visible` |
| `-Always` 真投递 | `posted ok=true` |
| `stop_hook_active=true` | `skip reason=stop-hook-active` |
| `agent_type=explore`（子代理） | `skip reason=subagent` |
| `notify.json {"enabled":false}` | `skip reason=disabled` |
| `notify.json {"always":true}` | 跳过门控，进入 dry-run |
| `-Action reply -ReplyIndex 1` | `reason` = 第二个按钮的文案，PASS |

真机：

| 时间 | 事件 | 结论 |
| --- | --- | --- |
| 00:08:17/18 | 新会话 `hookCount=2`，一轮结束即 `posted` | `Stop` 与 `PermissionRequest` 都注册上了 |
| 00:10:21 | 前台是 ZCode → `skip zcode-visible` | 门控正向：不弹 |
| 00:10:43 | 前台是 msedge → `posted ok=true` | 门控反向：弹 |
| 00:22 | `posted` → `reply` → 会话续跑回「快捷回复已收到」 | `decision:"block"` 生效 |
| 00:22:26 | 续跑后的 Stop → `skip stop-hook-active` | 不会连环弹 |
| 00:33 | 真人点固定按钮 → URL 回来 `…&r=0` | 按钮的 `arguments` 原样回传 |
| 00:39:11 | 真人点「回复…」→ 对话框写回 `…&reply=hello` | 自由文本可用 |

**两个撞墙记录（别再走一遍）**：

1. Toast 自带文本框 + **协议激活**：只回传 URL，输入的文本丢失。
2. Toast 文本框 + **自写 COM activator，但按钮没加 `hint-inputId`**：激活确实到达
   （`aumid`/`args` 正确），`data` 里却只有输入框 id、没有值（两次真人输入都是
   `count=1, data[0]="reply"`）。

   **当时据此得出的"这个 build 上未打包应用拿不到输入值"是错的**。2026-12-02 复测：
   给按钮补上 `hint-inputId` + `activationType="background"` 就能拿到——DSH 的 activator 日志在
   这台机器上记着 `action=send inputs=1 messageLength=6`，本项目 §7.7 也完整跑通。

### 7.5 P3 卸载清理（2026-12-02 15:20–15:30，真机）

| 步骤 | 结果 |
| --- | --- |
| `-Action audit`（卸载前） | 11 项残留：2 注册表 + 3 生成文件 + 4 日志 + 2 目录 + 1 计划任务 |
| `-Action uninstall -DryRun` | 只打印计划；再跑 `audit` 状态不变 |
| `-Action uninstall` | `leftovers=0`；注册表两项、计划任务、数据目录全部消失 |
| 独立核对 | `reg query` 两项都报"系统找不到"；`Get-ScheduledTask` 为 absent |
| `-Action register` | `register=True`，handler / reply-input 自动重建 |
| `probe-toast-test -Action allow` | 卸载 → 重建后链路仍 `PASS` |

一个观察：**卸载与真实会话并发时可能留下一个空的数据目录**。原因是有 hook 进程正好在
`Set-ZafDataDir` 之后被 ZCode 杀掉，目录建好了、日志还没写。空目录无害（下次投递直接用），
`audit` 也只把目录算成 `dir` 行、不计入 `leftovers`。用临时 `-DataDir` 复现时它是干净消失的。

**测试隔离的坑（已踩）**：`-DataDir` 只换运行时目录，AUMID、协议项和计划任务是全局的。
拿临时目录跑 `-Action uninstall` 会把真实机器的注册和任务一起删掉，协议 handler 也会指向
那个已被删除的临时副本。工具现在会对 `-DataDir` + `unregister/uninstall` 打警告；真要隔离
测试，跑完必须用默认目录 `-Action register` 恢复。判断是否恢复：协议命令里应出现
`%LOCALAPPDATA%\zcode-approval-float\approval-handler.vbs`。

### 7.6 Toast 图标（2026-12-02 15:34–15:50，真机截图）

目标：Toast 头部显示 ZCode 的 Z 图标。源图取 ZCode 安装目录下的 `resources\icon_windows.png`（1024²），
`tools\make-icon.ps1` 缩成 16/20/24/32/40/48/64/256 八个 PNG 条目写进
`assets\zcode-toast.ico`；注册时复制到数据目录，`IconUri` 指向副本。

| 尝试 | 结果 |
| --- | --- |
| 已有 AUMID 上补 `IconUri`（ICO 或 PNG） | ❌ 头部仍是占位符 |
| 加 Start 菜单快捷方式（带 AUMID + 图标） | ❌ 同一 AUMID 仍不变；删掉快捷方式后图标照样出，说明**不需要**它 |
| 全新 AUMID + `IconUri` | ✅ 立刻出 Z |
| 删掉 AUMID 键 → 重建（`IconUri` 指向副本） | ✅ 原 AUMID 也出 Z |
| 模拟旧安装（只有 `DisplayName`）→ 一次投递 | ✅ `Test-ZafToastRegistered` 返回 false 自动重建，图标出现 |

结论：**通知平台按 AUMID 缓存图标，改 `IconUri` 必须删键重建**。这条已固化在
`Register-ZafToastApp`（检测到 `IconUri` 不匹配就重建），并记了 `identity-rebuilt` 日志。

方法上一条：判断图标对不对**只能靠截图**。`CopyFromScreen` 裁右下角再放大 4–6 倍，
比"注册返回 True"可靠得多——`register=True` 在图标没生效时照样成立。

### 7.7 P3b 通知内直接输入（2026-12-02 16:00–16:25）

目标：像 DSH 的完成通知那样，直接在 Toast 里输入下一轮指令，点「发送」就续跑。

**三件事必须同时成立**，少一件就拿不到文本：

1. Toast 里有 `<input id="reply" type="text" .../>`；
2. 发送按钮带 `activationType="background"` **和** `hint-inputId="reply"`；
3. AUMID 的 `CustomActivator` 指向自己的 CLSID，`CLSID\{…}\LocalServer32` 指向激活器 exe。

协议激活只回 URL；background 但缺 `hint-inputId` 时 `NOTIFICATION_USER_INPUT_DATA` 只有 Key。

实现：`activator\ZafToastActivator.cpp`（原生 COM LocalServer）。注册时用 `vswhere` 找到
`vcvars64.bat`，`cl.exe` 把源码编到数据目录；没有 VS 时 `Test-ZafActivatorReady` 为假，
通知自动退回「回复…」弹窗，功能不退化。

验收（离线全自动，`tools\stop-notify-test.ps1 -Action inline`）：

| 用例 | 结果 |
| --- | --- |
| 通知 → 激活器 `-SelfTest` → `decision:"block"` | ✅ reason 还原为「继续，用方案B」 |
| 带空格文本 `重建后 验证` | ✅ |
| 移走 exe（模拟没装 VS）→ `-Action reply` | ✅ 走固定按钮/弹窗 |
| 卸载 → `leftovers=0` → `register` 自动重编 → inline 复测 | ✅ |
| **真人点 Toast 的「发送」并输入「测试」（16:24:44）** | ✅ `activator.log: activate inputs=1` → `reply text="测试"` → `decision:"block" reason:"测试"` |

两个撞墙记录（别再走）：

1. **托管 C# 做 LocalServer 不行**。`CoRegisterClassObject` 返回 0，进程也起来了，但 shell 的
   激活调用永远到不了 `CreateInstance`（用最小 Echo 服务复现，同样卡住；同一客户端调 DSH 的
   原生激活器瞬间返回）。换原生 C++ 一次通过。
2. **`@('a', 'b' + $x + 'c')` 不是三个元素**：PowerShell 里逗号优先级高于加号，会被解析成
   `a, b, $x, c` 四个。生成 build.cmd 时踩到，命令行被拆成三行、`call "` 成了独立命令。
   先拼好字符串再放进数组。

---

### 7.8 通知按钮语义与正文跳转（2026-12-05，0.2.1）

三个按钮：**继续 / 知道了 / 重做**。中间那个是"确认收到"，点完通知消失，会话不会再跑一轮。

机制：`replies` 里 `ack: true` 的条目仍然占一个按钮和一个 `r=` 下标，但点击后 hook 只写
`ack` 日志、不输出 `decision`，所以这一轮就是"已结束"。

点**正文**（不是按钮）走 `zcode-approval-float://open?open=1&...`。**注意两个入口**：注册了
COM 激活器时，AUMID 的 `CustomActivator` 会把**所有**点击（含正文）都送到激活器，协议 handler
根本不会跑。所以提窗口有两处实现：激活器里的 `FocusZCodeWindow`（原生，主路径），以及
`focus-window.ps1` + VBS 的 `open=1` 分支（只在没装 MSVC、没有激活器时才是主路径）。

这两处逻辑必须保持一致，判定和顺序如下（三坑串在一起，缺一个都会"日志成功但屏幕没变"）：

1. **最小化要先 `SW_RESTORE`**。`IsWindowVisible` 对最小化窗口返回 **true**，所以"不可见才恢复"的
   写法会直接跳过还原，窗口一直躺在 -32000，而 `SetForegroundWindow` 依然算成功。
2. **托盘隐藏要 `SetWindowPos(SWP_SHOWWINDOW)` 兜底**。`SW_SHOW` 对 Electron 的隐藏窗口不一定生效。
3. **判定必须"可见 && 非最小化 && 前台"三者同时成立**。前两个单独看都会给出假成功；
   隐藏/最小化的窗口都可能被 `GetForegroundWindow` 返回。

顺序：`SW_RESTORE`（若最小化）→ `SW_SHOW`/`SetWindowPos`（若不可见）→
`SetWindowPos(HWND_TOP)` 压到非置顶带最上层（全屏视频会盖住）→ `SetForegroundWindow`，
失败再依次用 ALT 敲击、`AttachThreadInput`、`SwitchToThisWindow`。

**实现位置与延迟**：这一整套在**激活器里用原生 C++ 做**（`FocusZCodeWindow`），不是再起一个
PowerShell——`powershell.exe` 冷启动要 500ms 以上，用户能明显感到"点了半天才动"。实测原生
32ms（激活器进程已在前台存在），含冷启动 110ms 左右。`focus-window.ps1` 保留给 VBS 回退路径
（没装 MSVC、没有激活器时才会走到）。激活器空转保活从 120s 提到 600s，避免每次都付进程启动。

离线验收（`tools\stop-notify-test.ps1`）：

| 用例 | 结果 |
| --- | --- |
| `-Action reply -ReplyIndex 0` | `reason=继续` PASS |
| `-Action ack -ReplyIndex 1` | 无 decision，`notify.log` 有 `ack` PASS |
| `-Action reply -ReplyIndex 2` | `reason=刚才的结果不对…` PASS |
| `-Action open` | 无 decision，`notify.log` 有 `opened` PASS |
| `-Action inline` | `reason=继续，用方案B` PASS |
| 真实协议 `zcode-approval-float://open?open=1&session=…` | `focus.log: focused ok=true`，无残留 action |
| 隐藏窗口（模拟托盘）+ 激活器 `-SelfTestOpen` | 前置前 `vis=false`，前置后 `vis=true` 且为前台，`ok=true` |
| 最小化 + 激活器 `-SelfTestOpen` | 前置前 `min=true fg=false`，前置后 `min=false fg=true`，`ok=true` |
| 提窗口耗时 | 激活器原生实现：热态 **32ms**、含冷启动 **109ms**（此前走 PowerShell，用户能感到延迟） |

踩到的坑：`ConvertFrom-ZafActionUrl` 原来只认 `allow/allow-session/reject/reply` 四个 host，
`open` 直接返回 `$null`，于是正文点击既没被消费、hook 还要等满 `replyWaitMs`；而测试脚本
"stdout 为空即 PASS"会把这种超时判成通过。现在 host 白名单加了 `open`，并且 ack/open 用例
改成必须看到对应的日志事件才算通过（§8.4-23 的同类"假通过"）。

已知边界：ZCode 没有定位到单个会话的深链接（`zcode://` 只支持 `workspace/open?path=`），
所以"跳转到对应会话"实际是**恢复主窗口**（通常就是最后活跃的那个会话），会话 id 只记进
`focus.log`。按会话定位的三条路都堵死：无深链、UIA 被 Chromium 关闭（只有 `Pane`、
没有 `RenderWidgetHostHWND` 子窗口）、只剩模拟 `Ctrl+K` 打字（会抢用户键盘且易碎，未采用）。

---

## 8. 踩过的坑

### 8.1 部署类（会让你误判"功能没生效"）

1. **改源码不同步安装副本**。ZCode 跑的是 cache 副本
   `...\plugins\cache\dev-zcode-approval-float\zcode-approval-float\<已安装版本>\`。
   这条曾让整轮测试白做。**目录市场的快照也不会自动刷新**：`~\.zcode\cli\plugins\marketplaces\dev-zcode-approval-float\`
   是「添加市场那一刻」的拷贝，安装/更新读的是它。快照过期时重装会装出缺文件的副本
   ——2026-12-02 换 0.2.0 前它还是 12-01 的 P0 三文件版。装新版前先把快照刷新
   （更新市场，或把 `plugins\marketplace.json` 与 `plugins\zcode-approval-float\*`
   覆盖进去），装完再用 `diff -r` 对一遍。
2. **`hooks.enabled` 没开**，runner 根本不创建，hook 永远不跑（§2.6）。
3. **配置改动要新会话**。`hooks.json` / `config.json` 在会话启动时读取。
4. **改了协议 handler 要重新注册**：`Test-ZafToastRegistered` 只看 `DisplayName`，
   VBS 内容变了它看不出来。改完跑 `tools\toast-test.ps1 -Action register`。
5. **`yolo`/全自动模式不产生审批**，看起来像"hook 没生效"。
6. **通知的应用名要能区分**：我们注册的 DisplayName 是 `ZCode-Toast`，ZCode 自己的是
   `dev.zcode.app`。关掉 ZCode 设置里的「任务通知」只影响它自己，不影响我们。

### 8.2 编码类

7. **`.ps1` 必须 UTF-8 with BOM**。PowerShell 5.1 对无 BOM 文件按 ANSI 解码，中文注释会
   破坏语法，报错形如"字符串缺少终止符"。写文件后用
   `[IO.File]::WriteAllText($p, $t, (New-Object Text.UTF8Encoding($true)))` 修正。
8. **stdout 只能有 JSON**，且非 ASCII 要用 `\uXXXX` 转义（`stop-notify.ps1` 的
   `ConvertTo-ZafAsciiJson` 就是干这个的）；日志一律写文件。
9. **被 dot-source 的脚本不能带 param 块**。它会绑定到调用方作用域，同名变量被静默覆盖
   （曾因此丢失 `$Tag`）。库文件只放函数。另见 §7.7 撞墙 2：`@()` 里逗号优先级高于加号，
   字符串拼接会被拆成多个元素。

### 8.3 API 类

10. **Toast `Tag` ≤ 16 字符**，超长会被拒或去重异常。
11. **QUNS 枚举不是从 0 开始**（1=NOT_PRESENT…5=ACCEPTS…6=QUIET_TIME）。
12. **`[Convert]::ToString($n, 36)` 抛"无效的基"**，.NET 只支持 2/8/10/16；用 `ToString('x')`。
13. **Windows 会改写协议 URL**：`…://allow?token=x` 传到 handler 变成 `…://allow/?token=x`。
    解析取 host 段 + query，不要按前缀匹配。
14. **`schtasks /tr` 最多 261 字符**，装到 cache 路径就超长。用短路径启动器间接启动。
15. **计划任务动作不要用 `.cmd`**：交互用户下每次触发都闪一个黑框。改用 `wscript.exe` +
    `WshShell.Run(cmd, 0, False)`。
16. **`Add-Type` 空类会警告**"未定义公共方法或属性"，污染输出；用脚本作用域布尔量做标记。
    另见 §7.7 撞墙 1：**托管类不能当 COM LocalServer**——`CoRegisterClassObject` 成功但激活
    调用到不了 `CreateInstance`，必须原生 exe。
16b. **注册了 `CustomActivator` 后，Toast 的所有激活都会送到激活器**，包括点正文（launch）。
   协议 handler 不会执行，所以任何"点通知要做什么"的逻辑都必须同时在激活器里实现一遍，
   否则现象是"点击有反应（动作文件写了）但界面没动"（2026-12-05 实际踩到）。
16c. **隐藏窗口和最小化窗口的前台判定都不可信**：`GetForegroundWindow` 会返回它们，
`SetForegroundWindow` 也报成功。另外 `IsWindowVisible` 对**最小化**窗口返回 true，
所以"不可见才恢复"的写法会漏掉最小化这种情况。判定必须是
"可见 && 非最小化 && 前台"，恢复顺序必须"先看 `IsIconic`，再看可见性"。
16d. **不要为了置顶窗口起 PowerShell**。`powershell.exe` 冷启动 500ms+，用户能感觉到；
能用原生 C++ 就在激活器里直接做（本项目实测 32ms）。

### 8.4 诊断类

17. **先确认日志写在哪**。用 `${ZCODE_PLUGIN_DATA}` 时日志会落到
    `...\plugins\data\zcode-approval-float@dev-zcode-approval-float\probe.log`，不是 `%LOCALAPPDATA%`。
18. **ZCode 侧日志**（`~/.zcode/cli/log/zcode-<date>.jsonl`）有 `tool.permission.resolved`
    （含 `decision` / `reason`）和 `hook.run.*`（含 `durationMs` / `outcome`），查"谁结算的"最快。
19. **判断 hook 是否真被调用**：看 `probe.log` 有没有 `start`。没有就是审批没触发，不是脚本坏了。
20. **"hook 没跑"先查会话权限模式**。`yolo` 不产生审批。模式在
    `~/.zcode/cli/db/db.sqlite` 的 `session.permission`（如 `{"mode":"yolo"}`），
    `select id, permission from session order by time_created desc limit 3` 只读查询即可。
21. **stdin 里的中文会变成 `?`**。`[Console]::In.ReadToEnd()` 按 OEM 代码页（本机 936）解码，
    而 ZCode 写的是 UTF-8 字节。必须显式读：

    ```powershell
    $reader = New-Object IO.StreamReader([Console]::OpenStandardInput(),
                                         (New-Object Text.UTF8Encoding($false)))
    $raw = $reader.ReadToEnd()
    ```

    反向也一样：用 PowerShell 管道喂样例给 hook 时先设
    `$OutputEncoding = New-Object Text.UTF8Encoding($false)`，否则中文变问号。
    两个 hook 都已修；排查看 `notify.log` 的 `body` 有没有 `?`。
22. **Toast 文本框的值拿不到**（两种激活都试过，见 §7.4）。要自由文本就自己弹对话框，
    把结果写成 action 文件。
23. **测试脚手架的"假通过"**：轮询日志找 token 时，必须只扫本次启动之后新增的行，
    否则会匹配到上一轮的 `posted`，拿旧 token 去点，结果看着像通过。`stop-notify-test.ps1`
    现在记录起始行数，别再改回去。

---

## 9. 已知限制与未验证项

**限制**

- **Windows only**；mac 需要另写通知层。
- **双弹窗不可避免**：只要 hook 不立刻返回，原生卡就会同时存在（§2.5）。已用"前台不弹"
  把影响压到"应用被遮住/最小化"这一类场景。
- **hook 超时是硬等待**：超时后不自动放行，也不会有 Toast 决策，按回退原生处理。
- 只对会弹审批的权限模式有效（`yolo` 什么都不触发）。
- 快捷回复的"自由文本"优先在 Toast 内直接输入，这条路需要本机有 MSVC 工具链（注册时编译
  激活器）；没有时自动退回小弹窗（§7.7）。
- `reply` 开启后，每轮结束最多延后 `replyWaitMs` 才算真正结束。点通知正文或「知道了」会
  立刻结束这次等待（§7.8）。
- **正文点击只能回到 ZCode 主窗口（通常就是最后活跃的那个会话），不能定位到某条会话**。
  三条路都试过：`zcode://` 只注册了 `oauth/callback` 与 `workspace/open?path=<目录>`，
  没有会话参数，主程序也不处理 `open-url`/`second-instance`；UI 自动化被 Chromium 关掉
  （`FromHandle` 只给一个 `Pane`，也没有 `RenderWidgetHostHWND` 子窗口）；只剩模拟
  `Ctrl+K` 命令中心再打字，脆弱且会与用户键盘抢输入，未采用。会话 id 目前只记进
  `focus.log`。

**未验证**

1. 30 分钟级别的 UI 表现：会不会显示成卡死、点「停止」按钮会不会杀 hook。
2. 多显示器 / 虚拟桌面下的 `GetForegroundWindow` 行为（提窗口只在本机单屏验证过）。
3. 全屏独占（D3D 全屏游戏 / 全屏视频）下提窗口：已加 `SetWindowPos(HWND_TOP)` 规避被盖住，
   但只在普通窗口 + Edge 全屏视频的观察下确认过，没有系统验证。
4. 系统睡眠/唤醒：计时会被冻结，恢复时 deadline 可能集中触发。
5. 计划任务被组策略禁止时的降级表现（会记 `watcher-task-error`，Toast 可能残留）。
6. `reply` 常开后的体感：60 秒等待是否让人误以为会话卡住（点正文可提前结束）。

---

## 10. 下一步

### 10.1 P3 — 分发

已完成：

- **卸载清理**（§5.4 用法、§7.5 真机验收）：`tools\toast-test.ps1 -Action uninstall|audit`
  覆盖 HKCU 注册表、协议 handler、生成文件、计划任务与运行时目录，真机 `leftovers=0`。
- **图标**（§7.6）：`assets\zcode-toast.ico` 由 `tools\make-icon.ps1` 从 ZCode 图标派生，
  注册走 `IconUri`，旧安装会自动删键重建。
- **市场元数据**：`plugin.json` 与 `marketplace.json` 的 description 已从 "P0 feasibility probe"
  改成实际能力描述（中英各一条）。
- **通知内直接输入**（P3b，§7.7）：`activator\ZafToastActivator.cpp` + 注册时 MSVC 编译，
  离线全自动通过；缺工具链时退回「回复…」弹窗。

还剩：

- **删掉旧 `0.1.0` / `0.2.0` 缓存目录**（各约 170 KB）：已装并启用 `0.2.1`，三处副本一致；
  但仍有会话可能绑着旧目录，等所有旧会话关掉、新会话确认从 `0.2.1` 加载后再删。

- **`reply` 常开的体感观察**（§10.2）：本机已开 `reply:true / replyWaitMs:60000`，
  每轮真结束时间最多延后 60 秒。观察几天再决定默认值；点正文可提前结束等待。

- **会话级跳转**（§9 限制）：目前只能提到主窗口。若将来 ZCode 提供会话深链接，改
  `activator\ZafToastActivator.cpp` 的 `FocusZCodeWindow`（没有激活器时改 `focus-window.ps1`）
  即可，通知侧不用动。

- **激活器必须配 background 激活才能拿到输入值**：Toast 输入框的值要求按钮带
  `activationType="background"` + `hint-inputId`，且 AUMID 的 `CustomActivator` 指向自己的
  CLSID（§7.7 已真机验收）。协议激活永远只回传 URL，「回复…」弹窗就是这条路径（§7.4）。
  §7.4 当年"未打包应用拿不到输入值"的结论已被 §7.7 推翻，别再按它做设计。

### 10.2 待定的产品决策

- **`reply` 要不要默认开**：开了每轮最多多等 60 秒，换来"回来点一下就能继续"。
  当前默认关，建议先手动开几天再定。注意点正文会立刻结束等待（§7.8），不必等满。
- 按钮文案（继续 / 知道了 / 重做）与是否保留「回复…」，都在 `notify.json` 里改。
  中间那个建议保留 `ack` 语义，不要改成会发消息的按钮。

### 10.3 工程项

- `feat/p2a-stop-notify` 是开发分支，含完整历史；`main` 与它同点，下一次继续开发仍在这个分支上。
- `publish` 是**发布快照**：孤儿分支，单提交、无父提交，树与 `feat` 完全一致。
  上传只用它，旧历史（含本机路径）不会离开这台机器。
- 代码 MIT（`LICENSE`）；`assets\zcode-toast.ico` 派生自 ZCode 应用图标，仅作来源标识，
  README 已注明不在 MIT 范围内、收到异议即换图。
- 远程：`https://github.com/cocoupup/ZCode-approval-float`（公开）。远端 `main` = `publish`
  分支的历史（孤儿快照 + 后续提交），推送用 `git push origin publish:main`，**不要重建孤儿
  提交**（否则要 force）。本地 `main` 是带历史的开发指针，别强推它。
- 推送前跑一遍脱敏：密钥格式、`api_key/secret/password`、本机路径、会话 id、私人项目名；
  `.gitignore` 已覆盖 `.env*` / `*.key` / `*.pem` / `secrets.json` 等。
- 本机没有 `gh`。建议开 Issue 跟踪 §9 的未验证项。

---

## 11. 机器当前状态（2026-12-05 14:30）

| 项目 | 状态 |
| --- | --- |
| ZCode | 运行中（`zcode.cjs` 构建 2026-11-30 21:30，即 §2 前提所用运行时） |
| 插件 | `zcode-approval-float@dev-zcode-approval-float` 已安装并启用 |
| 版本 | 已装并启用 `0.2.1`（`installed_plugins.json` 的 `installPath` 指向 `…\0.2.1`）；工程源、市场快照、`0.2.1` 副本三处哈希一致。旧 `0.1.0` / `0.2.0` 目录暂留（各 ~170 KB，当前会话可能仍绑着 `0.2.0`，删了会让该会话的 hook 找不到脚本） |
| `hooks.json` | `PermissionRequest` 1800000 + `Stop` 90000 |
| 探针模式 | `mode.json` = `{"mode":"toast","waitMs":1800000}`（16:43 真机启用；前台仍交还原生卡） |
| 通知 | `notify.json`：`reply:true`、`replyWaitMs:60000`、`replyInput:true`，按钮为**继续 / 知道了(ack) / 重做** + 「回复…」；点正文把 ZCode 前置 |
| 通知应用名 | DisplayName = **ZCode-Toast**（AUMID `zcode-approval-float`） |
| 计划任务 | `ZCodeApprovalFloatWatch` 存在（最近一次审批测试按需重建，属设计行为） |
| 运行时数据 | `pending\`、`actions\` 空；`approval-handler.vbs`（含 `open=1` 分支）、`reply-input.ps1`、`focus-window.ps1`、`watch.vbs`、`zcode-toast.ico`、`ZafToastActivator.exe` 在位 |
| 注册表 | AUMID（含 `IconUri`）与 `zcode-approval-float://` 协议已注册（`toast-test.ps1 -Action status` → `registered True`） |
| 图标 | `IconUri` → `%LOCALAPPDATA%\zcode-approval-float\zcode-toast.ico`，Toast 头部显示 Z（截图确认） |
| 激活器 | `CustomActivator` = `{7C3E1B42-…}`，`CLSID\{…}\LocalServer32` → 数据目录的 `ZafToastActivator.exe`（192 KB）。两份职责：Toast 内输入（§7.7），以及点正文时原生还原+前置窗口（§7.8，实测 32ms）；空转保活 600s |
| 残留 | 无 COM activator 之外的实验项（Echo/对照 CLSID 已删）、无孤立 Toast、无插件 Start 菜单快捷方式、无 `tools\_tmp-*` |
| git | `feat/p2a-stop-notify` 为开发分支；`publish` 与它同树，已推送 GitHub（远端 `main` = `b5ef15d`）。本地 `main` 落后，仅作开发指针 |
| 卸载能力 | `-Action uninstall` / `-Action audit` 已真机验收，`leftovers=0`（含 CLSID、激活器、图标、日志） |

两条值得记住的实机事实：

1. **hook 在真实会话里确实被调用**：`probe.log` 的 `mode=native` 记录是真实放行，
   不是测试注入——§2.6 的 runner 开关在实机生效。
2. **看护任务会长期留存**：`Start-ZafToastWatcher` 用 `schtasks /create … /sc minute /mo 10`
   重建，sweeper 空了就退出，但任务本身不删。真机跑过一次审批后"计划任务：无"就不再成立，
   §10.1 的卸载清理必须覆盖它。

---

## 12. 变更记录

| 时间 | 事项 |
| --- | --- |
| 2026-11-30 | 确认 ZCode hook 能力，立项（无宿主补丁方案） |
| 12-01 20:32 | P0 探针离线自测通过（6 种模式） |
| 12-01 21:04–21:07 | P0 真机三问：allow 放行 / deny 阻断 / 外部结算杀 hook |
| 12-01 21:24 | M1 Toast 引擎、M2 前台判定完成 |
| 12-01 21:31–21:42 | M3 决策回传（token + 动作文件），离线四路径 + 真机闭环 |
| 12-01 21:50 | M4 看护完成：改由任务计划托管，树杀后 2 秒撤窗 |
| 12-01 23:08 | 判定改为"ZCode 在前台且可见就交还原生"，空闲不再参与 |
| 12-01 23:19 | 首次入 git（`90c00a1`） |
| 12-01 23:25 | 新会话交接核验：环境一致、三条命令全通 |
| 12-01 23:55 | **M5 收口**：Toast 挂 330 秒仍可点，300 秒上限消失（§7.3） |
| 12-02 00:05 | P2a 完成通知：`Stop` hook 接入，离线 5 条用例通过 |
| 12-02 00:08–00:10 | P2a 真机：`hookCount=2`，门控双向验证（前台不弹、msedge 前台弹） |
| 12-02 00:23 | P2b 快捷回复：`decision:"block"` → 会话续跑（真机） |
| 12-02 00:24 | 发现协议激活不传 Toast 输入值，改按钮式 |
| 12-02 00:32–00:38 | P3 spike：COM activator 收不到输入值，放弃并注销 |
| 12-02 00:39 | 「回复…」弹窗真机通过：`input=1` → 对话框 → `&reply=hello` |
| 12-02 00:45 | 通知改名 ZCode-Toast、默认带声音；本文档整体重写 |
| 12-02 00:50 | 提交到 `feat/p2a-stop-notify`（`9e5f9e1` 功能、`6ceab90` 文档），工作区干净 |
| 12-02 15:20 | 交接核验：副本一致、`hooks.enabled`、四条命令全通；`main` ff 到 `a53fb55` |
| 12-02 15:30 | P3 卸载清理：`uninstall` / `audit` / `-DryRun` / `-KeepLogs`，真机 `leftovers=0`，重注册后链路复测 PASS |
| 12-02 15:50 | P3 图标：`IconUri` + ZCode 的 Z；发现按 AUMID 缓存，注册时删键重建；截图验收通过 |
| 12-02 15:55 | 市场描述去掉 "P0 feasibility probe"；README 补「第一次使用会发生什么」 |
| 12-02 16:24 | 真人点 Toast「发送」输入「测试」→ `decision:"block"`，内嵌输入真机收口 |
| 12-02 16:25 | P3b 内嵌输入：原生 COM 激活器 + `hint-inputId`；离线全自动 PASS，卸载重建复测通过；更正 §7.4 的错误结论 |
| 12-02 16:32 | 提交 `b2bace7`（内嵌输入 + 图标 + 卸载/审计）+ 本交接文档提交；`main` 已 ff 到分支最新 |
| 12-02 16:34 | 新会话交接核验：`diff -r` 副本无差异、`hooks.enabled`、`hookCount=2`、审批与内嵌输入链路均 PASS、`audit` 15 项预期产物无新增残留；修正 §10.1 关于 activator 的过时结论 |
| 12-02 16:37 | 换版 `0.2.0`：两份清单改版号；发现并刷新市场快照（原为 12-01 P0 三文件版，现为完整 11 文件）；cache 待界面重装 |
| 12-02 16:39 | 界面重装完成：`0.2.0` 副本 11 文件与工程源逐字节一致，离线用例全 PASS |
| 12-02 16:43 | 真机报障排查：审批无声是缺省 `native`（已切 `toast`）；完成通知缺按钮是 `reply` 默认关（已开，三按钮 + 内嵌输入离线 PASS）；修 `stop-notify-test` 的 `-ReplyIndex` 期望值需手填 `-ExpectText` 的误报 |
| 12-02 17:10 | 发布准备：脱敏（用户名/本机路径）、删 `toast-reaper` 死代码、README 补「启用审批浮窗」、加 MIT 许可并注明图标来源；`main` ff 到分支最新，建 `publish` 孤儿单提交 |
| 12-05 13:50 | 0.2.1：通知中间按钮改为「知道了」（`ack`，点了不发消息）；点通知正文恢复并前置 ZCode 窗口，同时释放等待中的 hook。新增 `focus-window.ps1`，handler VBS 加 `open=1` 分支；修 `ConvertFrom-ZafActionUrl` 不认 `open` 导致点击不被消费的 bug，测试脚本加 ack/open 用例并禁止"空 stdout 即通过" |
| 12-05 14:18 | 修提窗口三连坑：正文点击实际进激活器（不是 VBS）、隐藏窗口的假前台、最小化窗口 `IsWindowVisible` 仍为 true；并把提窗口改到激活器里原生实现（32ms，原来起 PowerShell 要 500ms+），保活 120s→600s |
| 12-05 14:25 | 脱敏后推送 GitHub：远端 `main` = `e03b69f`（含 `.gitignore` 密钥防护），`plugin.json` / `marketplace.json` 均为 `0.2.1` |
| 12-05 14:30 | 发现界面重装生成的 `0.2.1` 副本是修复前的旧文件，已同步工程源与市场快照并重新注册（否则新会话会加载旧逻辑）；本交接文档按最终状态整体校准（§0 速览、§3.1 数据流、§6.1 用例、§9 限制、§10 下一步、§11 状态） |
