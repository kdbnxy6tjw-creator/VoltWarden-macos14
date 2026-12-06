# VoltWarden v1.6 → macOS 14.8.x 适配说明

这一版是在 v1.6 源码基础上改出的**源码分支**，目标是让 App 在 macOS 14.8.9 上真正执行充电上限与电池校准，同时去掉液态玻璃、优化状态栏弹出时的帧率。

> 交付物是改好的源码与补丁，**不是已签名、已公证的 `.app`**。沙盒环境没有 macOS / Xcode，无法编译，也没有在真机上验证硬件行为。编译和实机验证步骤见下文。
>
> **不想在本地装 Xcode？** 仓库已带 GitHub Actions 工作流，云端直接出包：见 [GitHub 云编译指南](GITHUB-CLOUD-BUILD.md)。自己一台机器用可以不配证书，走「自用免证书版」（放宽校验 + 一次 `sudo` 装守护进程），但不能分发。

---

## 一、为什么会"不生效"

v1.6 是围绕 **macOS 27 + PowerUI** 设计的。把它的 arm64 包直接装到 14.8.9 上，App 能打开、界面能显示，但充电控制链路基本是断的：

| 现象 | 根因（对应源码） |
| --- | --- |
| 充电上限只是个数字 | `NativeChargeLimitBackend.isAvailable` 全程被 `#available(macOS 26.0, *)` 守卫，14 上恒为 `false` → `ChargeManager` 退回 legacy SMC 路径。`SMCBattery.probe()` 只认 `CHTE` / `CH0B+CH0C`，探测不到时 helper 直接回 `Charging control is not supported on this device`，上限从未写进硬件。 |
| 电池校准点了没反应 | `startCalibration()` 和 `triggerMonthlyCalibrationIfDue()` 都硬要求 `deviceCapabilities.adapterControl`（CHIE / CH0I 主动放电）。14 上这两个键很多机型没有，guard 直接 return，连 `calibrationPhase` 都不会被设置。即使侥幸进入校准，`evaluateCalibration()` 在放电阶段下发 `adapter: false`，而 `flushControlCommands()` 遇到不支持的 adapter 命令会写入 `blockedControlRevision` 并终止队列，阶段永远卡住。 |
| 液态玻璃 | `GlassStyle.swift` 的 `Glass.regular` / `.glassEffect`、`MenuViews.swift` 的 `GlassEffectContainer`、`SettingsComponents.swift` 的 `.glass` 按钮样式，全是 macOS 26 的 Liquid Glass API。 |
| 点开状态栏严重掉帧 | 菜单打开时 `enableFastPolling()` 把 SMC 采样拉到 **500 ms** 一次；`PowerSankeyView` 同时以 **30 fps** 的 `TimelineView` 重绘 `Canvas`；每个 `FlowNode` 再各自套一层材质 + 描边 + 阴影；`NSPopover.animates = true` 又和首帧布局抢帧。四件事叠在一起，老机型必掉帧。 |

补充一点背景：Apple 官方的「充电上限」是 macOS Tahoe 26.4 才提供的功能 [Apple 支持文档](https://support.apple.com/zh-cn/102338)，因此 Sonoma 上第三方工具只能走 SMC 键（Battery Toolkit 一类方案用的就是 `CHTE` / `CH0C` / `CHIE` 等键）。反过来，macOS 27 开始有开发者报告这些 SMC 键被系统锁定，这正是 v1.6 改用 PowerUI 的原因。**14 和 27 需要两套不同的后端**，不能共用一条路径。

---

## 二、这一版改了什么

### 1. 充电上限：给 Sonoma 接回 SMC 后端

- `SMCPower/SMCBattery.swift`
  - 探测时额外识别 `BCLM` / `CH0J` / `CHWA`，用可选探测避免某个键读失败就拖垮整次 probe。
  - 新增 `applyChargeLimit(_:)`：把 50–100 的目标写入 `BCLM`，按 key 声明的字节数选择 `UInt8` / `UInt16`，**写完必须回读校验**。
  - `detectedChargeKeys` 供诊断使用；`CH0J` / `CHWA` 只探测、不写入，因为不同机型语义不一致。
- `ChargingHelper/*`、`Stasis/Services/XPCProtocols.swift`、`BatteryService.swift`
  - 新增 XPC 方法 `applyLegacyChargeLimit(limit:)`，由 privileged helper 执行写键。
  - `getControlStatus` 现在回报 `smcBackend`、`smcKeys`、`systemVersion`。
- `Stasis/Services/ChargeManager.swift`
  - 新增 `usesLegacyChargeControl`（= 原生 MCL 不可用），在 `evaluate()` 里把保存的目标下发给 SMC helper；Top Up / 临时充满写成 100；关闭充电管理时恢复 100。
  - 新增 `chargeControlBackendStatus`，设置页「充电管理」里显示**当前真正在执行的后端**：`SMC BCLM` / `SMC 充电门控` / `本机不支持硬件限充` / `检测中`。不再出现「界面写着 75%，硬件什么都没做」却毫无提示的情况。
  - BCLM 写入失败时按目标做 30 秒退避，避免每次采样都重试 XPC。
- 后端优先级：`BCLM` 持久上限 → 若机型没有 BCLM，退回原有的 `CHTE` / `CH0B+CH0C` 充电门控闭环（达到目标停充、低于目标恢复）→ 都不可用则明确报错。

### 2. 电池校准：拆掉 CHIE 门槛

- 去掉 `startCalibration()` 与 `triggerMonthlyCalibrationIfDue()` 里的 `adapterControl` 硬门槛，只要「开启充电管理 + 接着电源」就能启动。
- `evaluateCalibration()` 在没有 CHIE / CH0I 时保持 `desiredAdapter = true`，让机器**停止充电、自然放电**，而不是下发一个永远失败、还会阻塞控制队列的适配器命令。校准阶段会把 SMC 上限临时设为 100，`returningToLimit` 时写回原上限。
- 校准状态机（充至 100% → 放至 10% → 再充满 → 保持一小时 → 恢复上限）和 30 秒心跳保持不变。

> 注意：没有主动放电能力的机型，放电阶段会明显变慢；如果机器一直轻负载，电量可能长时间不下降。这是硬件限制，不是软件卡死。有 CHIE / CH0I 的机型仍走原来的硬放电流程。

### 3. 液态玻璃 → 毛玻璃

- `Stasis/Views/GlassStyle.swift` 整体重写：删除 `Glass` / `.glassEffect` 及其渐变、高光描边、阴影叠加，改为单个 layer-backed `NSVisualEffectView`（`.popover` 材质、`behindWindow` 混合），外面只留一层 0.6pt 描边。
- `MenuViews.swift` 删除 `GlassEffectContainer`；`SettingsComponents.swift` 删除 `.glass` / `.glassProminent` 按钮样式，统一 `.bordered` / `.borderedProminent`。
- 现在源码里**不再静态引用任何 macOS 26-only 的 UI API**；仅 `NativeChargeLimitBackend.swift` 保留了 5 处运行时 `#available(macOS 26.0, *)` 守卫（PowerUI 是动态 `NSClassFromString` 调用），在 14 上这些守卫直接返回，不会加载私有框架。

### 4. 状态栏掉帧优化

| 位置 | 改动 |
| --- | --- |
| `BatteryService.PowerPollingCadence` | 菜单打开时的采样间隔 500 ms → **1500 ms** |
| `BatteryService.pollSMCOnce()` | `powerSampleDate` 只在指标真的变化（或距上次 ≥1 s）时更新，不再每次采样都触发整个菜单重算 |
| `PowerSankeyView` | 30 fps → **24 fps**；去掉 `Canvas(rendersAsynchronously: true)` 的异步排队；菜单隐藏时本来就不刷新 |
| `PowerSankeyView.FlowNode` | 4 个节点不再各自创建材质层，改成静态半透明填充 + 细描边 |
| `MenuViews.MetricCard` | 移除绑定高频数值字符串的隐式 `.animation` |
| `MenuViewModel.menuWillOpen()` | 快速采样延后 350 ms 启动，避开弹出动画和首帧 Canvas |
| `StatusBarManager` | `popover.animates = false`；hosting controller 只创建一次 |
| 材质层 | 每张卡片一个 `NSVisualEffectView`，不再叠加多层模糊/渐变/阴影 |

### 5. 其它

- `AppDelegate`：开启充电管理但后台 daemon 未注册时主动 `install()`。原逻辑只在**拔掉电源**时刷新注册，长期插电的机器会一直对着一个不存在的 helper 发命令。
- `scripts/package-app.sh`：去掉 `uname -m = arm64` 的硬性拒绝，Intel Mac 也能打包（v1.6 的二进制发布是 arm64-only，但源码和 SMC 路径本身不挑架构）。
- `Package.swift` 的 deployment target 仍为 **14.8**，`LSMinimumSystemVersion` 也是 14.8，14.8.9 满足要求。

---

## 三、怎么编译

> 云端方案：见 [GitHub 云编译指南](GITHUB-CLOUD-BUILD.md)，用 `macos-26` runner + Xcode 26 自动产出 ZIP 和 SHA-256。下面是本地方案。

需要一台 Mac + **Xcode 26 工具链**（`Package.swift` 是 `swift-tools-version: 6.2`，用到 Swift 6 的 `defaultIsolation`、`Observation`、`@Observable`）。UI 已经不依赖 26 SDK 的静态 API，但图标资源 `Packaging/AppIcon.icon` 是 Icon Composer 格式，`actool` 仍由新版 Xcode 提供。

```bash
cd VoltWarden
SIGN_IDENTITY="Apple Development: 你的团队 (XXXXXXXXXX)" \
  bash scripts/package-app.sh /tmp/VoltWardenBuild /绝对路径/VoltWarden.app
```

- 输出路径必须是**绝对路径且尚不存在**。
- 打包脚本会 `codesign --options runtime` 三层签名（XPC helper → LaunchDaemon → App），并 `codesign --verify --deep --strict`。
- 未公证的 Apple Development 包在 Sonoma 上首次打开需要「系统设置 → 隐私与安全性 → 仍要打开」。
- 把 `VoltWarden.app` 放进 **/Applications** 再打开；替换旧版前先从菜单栏退出。

### 后台助手授权（最容易漏的一步）

「设置 → 充电管理」打开开关后，到「系统设置 → 通用 → 登录项与扩展 → 允许在后台运行」里批准 `VoltWarden` / 充电助手，必要时退出并重新打开 App。设置页的「当前控制后端」如果长期停在「检测中」或显示「本机不支持硬件限充」，先查这里。

诊断信息在 `ControlDiagnostics` 日志里，关键词：`HELPER_INSTALL`、`LEGACY_LIMIT`、`BACKEND`、`SAMPLE`、`NATIVE_*`。

---

## 四、实机验证清单

1. **确认后端**：设置 → 充电管理 → 「当前控制后端」应为 `SMC BCLM` 或 `SMC 充电门控`。
2. **确认上限真的写入**：把上限设为 75%，插着电源观察电量和系统充电状态；到 75% 后应显示「已插入电源，未充电」。若仍继续冲过 75%，拔掉电源，检查后台助手是否获准运行，再看诊断日志里的 `LEGACY_LIMIT` / `BACKEND`。
3. **确认 Top Up**：点「本次充至 100%」，上限临时放开；取消或拔电后回到 75%。
4. **确认校准**：点「开始校准」，状态应从「正在充至 100%」逐阶段推进，而不是停在原地。没有 CHIE 的机器在放电阶段会慢一些。
5. **确认帧率**：连续点开/关闭状态栏菜单，观察功率流动画是否顺滑；「系统设置 → 辅助功能 → 显示 → 减弱动态效果」打开时应完全静止。
6. **确认外观**：卡片是均匀的磨砂玻璃，没有 26 上那种高光折射/液态边缘。

---

## 五、必须说清楚的限制

- **不保证每台 Mac 的限充都生效**。BCLM、`CHTE`、`CH0B+CH0C`、`CHIE` 是否存在以及是否可写，取决于机型与固件；Apple 从未公开这些键的契约。适配版做的是「探测 → 写入 → 回读 → 显示实际后端」，把原来静默失败的行为变成可诊断的行为，但不能凭空造出硬件能力。若显示「本机不支持硬件限充」，说明这台机器上 Sonoma 没有可用的第三方限充通道。
- **校准的放电阶段是软放电**（无 CHIE 时），耗时可能远长于原版。
- **未在真机验证**：本环境是 Linux，没有 Xcode / IOKit / SMC，无法编译，更无法读写 SMC。所有改动经过源码级静态检查（括号/括号平衡、残留高版本 API 扫描、符号引用核对），但没有 `swift build` 与运行时验证。
- **签名与公证**：改动不改变代码签名模型，仍需自己的签名身份；未公证包在 14 上会被 Gatekeeper 拦一次。
- **不要混用两个版本**：v1.6 的 arm64 二进制和这一版源码编出的 App 使用同一组偏好键与 LaunchDaemon 标签，替换时请先从菜单栏退出旧版。
