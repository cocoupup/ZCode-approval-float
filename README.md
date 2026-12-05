# ZCode 审批浮窗

把 ZCode 的审批请求转到 Windows Toast：ZCode 在前台时交还原生审批卡，
被遮住、最小化或收进托盘时，审批以带按钮的系统通知出现。

主会话结束时还会发一条完成通知（同样只在 ZCode 不在前台时）。

纯插件实现，不需要任何宿主补丁，全部能力通过 ZCode 的 `PermissionRequest`
与 `Stop` 两个 hook 完成。

## 实机效果

审批 Toast、完成通知、通知内直接输入的实际效果，见
[DSH 版审批浮窗的演示](https://github.com/cocoupup/dsh-approval-float)——
同一套交互与通知样式，ZCode 版表现一致。

## 用 AI 安装 / 卸载

把下面的提示词整段发给 ZCode 里的 AI 即可。

**安装**

```text
帮我把 https://github.com/cocoupup/ZCode-approval-float 这个插件装到我的 ZCode 上：
1. 克隆仓库到本地一个固定目录，把路径告诉我；
2. 引导我在 ZCode 的插件市场里添加本地市场，目录选仓库里的 plugins；
3. 安装 ZCode Approval Float（当前 0.2.0）；
4. 确认 %USERPROFILE%\.zcode\cli\config.json 里有 "hooks": { "enabled": true }，
   没有就加上，并告诉我需要重启哪些东西；
5. 运行 tools\toast-test.ps1 -Action register 和 -Action status，确认 registered True；
6. 提醒我新开一个会话，并告诉我如何用 tools\control.ps1 -Mode toast 打开审批浮窗。
```

**卸载**

```text
帮我把 ZCode Approval Float 从这台机器上彻底卸载：
1. 运行 tools\toast-test.ps1 -Action audit，把残留清单列给我；
2. 运行 tools\toast-test.ps1 -Action uninstall -DryRun，先确认删除计划；
3. 我确认后运行 tools\toast-test.ps1 -Action uninstall 真删；
4. 再跑一次 -Action audit，确认每行都是 absent；
5. 告诉我怎么从 ZCode 插件市场移除这个插件。
保留日志就加 -KeepLogs。
```

## 入口

实现细节、真机记录、踩过的坑、后续计划都在 [HANDOVER.md](HANDOVER.md)。
接手先看 §0（一页速览）→ §11（机器状态）→ §12（变更记录）。

## 启用审批浮窗

安装后审批默认是 `native` 模式：插件完全隐形，审批仍走 ZCode 原生卡。要让它在
ZCode 不在前台时弹 Toast，打开一次即可（设置持久化在
`%LOCALAPPDATA%\zcode-approval-float\mode.json`）：

```powershell
powershell -NoProfile -File tools\control.ps1 -Mode toast -WaitMs 1800000
```

判定规则：

- ZCode 在前台、可见、未最小化 → 交还原生审批卡（不弹 Toast，避免同一个问题答两遍）
- 被遮住、最小化、收进托盘、锁屏 → 三按钮 Toast（允许一次 / 本会话允许 / 拒绝）

想恢复隐形：`tools\control.ps1 -Mode native`。

## 快速验证

```powershell
# 离线：Toast 能不能投递
powershell -NoProfile -File tools\toast-test.ps1 -Action show
powershell -NoProfile -File tools\toast-test.ps1 -Action remove

# 离线：前台判定
powershell -NoProfile -File tools\foreground-test.ps1

# 离线：点击 → 决策 的完整链路
powershell -NoProfile -File tools\probe-toast-test.ps1 -Action allow

# 离线：任务完成通知（dry 走门控，show 真弹一条）
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action dry
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action show

# 离线：三个按钮的语义（回复 / 只是关掉 / 点正文回 ZCode）
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action reply -ReplyIndex 0
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action ack   -ReplyIndex 1
powershell -NoProfile -File tools\stop-notify-test.ps1 -Action open

# 切换探针模式（native / allow / deny / control / dialog / toast / hold）
powershell -NoProfile -File tools\control.ps1 -Mode native
```

## 完成通知开关

通知在 Windows 里注册的应用名是 **ZCode-Toast**，与 ZCode 自己的通知（`dev.zcode.app`）
是两条独立通道：关掉 ZCode 的「任务通知」不会影响这里的通知，反之亦然。

`%LOCALAPPDATA%\zcode-approval-float\notify.json`（可选，缺省即开启）：

```json
{
  "enabled": true, "always": false, "silent": false,
  "reply": true, "replyWaitMs": 60000, "replyInput": true,
  "replies": [
    { "label": "继续", "text": "继续" },
    { "label": "知道了", "ack": true },
    { "label": "重做", "text": "刚才的结果不对，换个思路重做" }
  ]
}
```

| 键 | 作用 |
| --- | --- |
| `enabled` | `false` 完全关掉通知 |
| `always` | 跳过前台判定，只用于测试 |
| `silent` | `true` 静音（缺省带声音） |
| `reply` | `true` 时通知带回复按钮（缺省「继续 / 知道了 / 重做」）+ 输入框，点一下或输入后发送就继续跑 |
| `replyWaitMs` | 等点击/输入的时长，超过就只当普通通知 |
| `replies` | 按钮文案与对应的话，缺省「继续 / 知道了 / 重做」 |
| `replies[].ack` | `true` 表示这个按钮只是关掉通知，**不发送任何消息**；「知道了」就是这个类型 |
| `replyInput` | `false` 时不显示输入框 / 「回复…」按钮（只留固定选项） |

回复框优先用 Toast 自己的输入框（点「发送」就把文字送回会话）。这需要注册时用 MSVC 把
`activator\ZafToastActivator.cpp` 编成激活器；机器上没有 VS Build Tools 时自动退回
「回复…」小弹窗，功能不受影响。

**点通知正文**（不是按钮）会把 ZCode 窗口恢复到前台：最小化就还原，被遮住就置顶。
点击同时会让等待中的 hook 立刻结束，不必等满 `replyWaitMs`。ZCode 目前没有可以定位到
单个会话的深链接，所以这里只能恢复主窗口，会话 id 只记进日志。

日志在同一个目录的 `notify.log`；点正文的记录在 `focus.log`。

## 第一次使用会发生什么

第一次真的投递一条 Toast 时（审批或完成通知），插件会在用户级创建这些东西：

- `HKCU\Software\Classes\AppUserModelId\zcode-approval-float`（显示名 + 图标）
- `HKCU\Software\Classes\zcode-approval-float`（按钮点击回传的协议）
- 数据目录里的 `approval-handler.vbs`、`reply-input.ps1`、`zcode-toast.ico`、`watch.vbs`
- 计划任务 `ZCodeApprovalFloatWatch`（看护孤儿 Toast，10 分钟一次，空闲即退出）

全部在 HKCU 与用户目录内，不需要管理员权限。ZCode 在前台时插件不投递任何 Toast，
也不会碰注册表。

通知头部的图标是 ZCode 的 Z 标识（`assets\zcode-toast.ico`）。改图标后要重跑
`tools\toast-test.ps1 -Action register`：Windows 按 AUMID 缓存图标，注册逻辑会删键重建。
重新生成图标用 `tools\make-icon.ps1 -Source '<ZCode 安装目录>\resources\icon_windows.png'`。

## 卸载

从市场移除插件只会停止调用 hook，Windows 侧的注册、计划任务和运行时文件还在，需要手动清一次：

```powershell
powershell -NoProfile -File tools\toast-test.ps1 -Action audit              # 只读：列出残留
powershell -NoProfile -File tools\toast-test.ps1 -Action uninstall -DryRun  # 只读：打印删除计划
powershell -NoProfile -File tools\toast-test.ps1 -Action uninstall          # 真删
powershell -NoProfile -File tools\toast-test.ps1 -Action audit              # 每行都应是 absent
```

清掉的内容：AUMID 与 `zcode-approval-float://` 协议项、生成的 handler / 回复框副本 / 看护启动器、
计划任务 `ZCodeApprovalFloatWatch`、`pending\` `actions\`、设置文件和日志。
加 `-KeepLogs` 可保留日志。只想撤销注册、保留数据用 `-Action unregister`。
下次投递会自动重建一切，删掉设置文件等于回到缺省行为。

## 要求

- Windows 10/11，PowerShell 5.1
- ZCode `~/.zcode/cli/config.json` 中 `"hooks": { "enabled": true }`（详见 HANDOVER §2.6）
- 可选：Visual Studio Build Tools（C++ 工作负载）。有它才能在通知里直接输入下一轮指令；
  没有时回复走「回复…」小弹窗
- 当前模式为 `native` 时插件完全隐形，不影响原有审批

## 许可

代码以 [MIT](LICENSE) 许可发布。

通知图标 `assets\zcode-toast.ico` 由 ZCode 应用图标派生，仅用于让通知显示为
「来自 ZCode」的来源标识；图标不在 MIT 许可范围内，权利归其权利人。若权利人认为
使用不当，请联系我们，我们会立即更换图标。
