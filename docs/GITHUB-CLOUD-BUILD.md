# 用 GitHub Actions 云编译 macOS 14.8.x 版

仓库里新增了 `.github/workflows/build-macos14.yml`，推上去就能在云端产出 `VoltWarden.app` 的 ZIP + SHA-256，无需本地 Mac / Xcode。

---

## 一、为什么是 macOS 26 的 runner，却能编出给 14.8.9 用的包

这是最容易误解的一点。**runner 的系统版本 ≠ App 的最低系统版本**。

| | 值 |
| --- | --- |
| GitHub runner | `macos-26`（Apple Silicon arm64），Xcode 26.x |
| 编译时链接的 macOS SDK | 26.x（`xcrun --sdk macosx --show-sdk-version`） |
| **App 部署目标** | **14.8**（`Package.swift` 的 `-platform_version macos 14.8 <SDK>`、`platforms: [.macOS("14.8")]`、Info.plist 的 `LSMinimumSystemVersion`） |

`Package.swift` 显式用 linker flag 把 platform version 钉在 14.8，所以二进制在 Sonoma 14.8.9 上能装能跑。之所以**必须**用 macOS 26 runner：

- `Packaging/AppIcon.icon` 是 Xcode 26 的 **Icon Composer** 格式，`actool --compile` 只有 Xcode 26+ 才认；Xcode 16 会直接失败。
- `Package.swift` 是 `swift-tools-version: 6.2`，需要 Swift 6.2+ 工具链。
- GitHub 的 **macOS 14 runner 镜像已于 2026-11-02 退役**，不能再写 `runs-on: macos-14`。`macos-26` 自 2026-02-26 起 GA，标签有 `macos-26`（arm64）、`macos-26-intel`（x64）等。

workflow 会先列出并选中版本号最高的 `/Applications/Xcode_26*.app`，打印 `sw_vers` / `xcodebuild -version` / `swift --version` / SDK 版本，Xcode 主版本 < 26 直接 fail fast。打包后用 `xcrun vtool -show-build` 和 `PlistBuddy` 复核链接的 SDK 与最低系统版本。

> Intel Mac：在 workflow_dispatch 里把 `runner` 填成 `macos-26-intel`。`scripts/package-app.sh` 已经去掉了原来的 `uname -m = arm64` 硬限制。

---

## 二、签名：这一步决定产物能不能分发给别人

**只自己用，可以完全不要证书**（见「二·补」）；要正常分发、走系统标准的后台助手注册与公证，才需要证书。

`ChargingHelper/main.swift` 原本会用 helper 自身签名里的 `kSecCodeInfoTeamIdentifier` 把客户端钉死在同一 Team ID；本仓库的 macOS 14 适配版已让 ad-hoc 签名回退到「只认主程序 identifier」的宽松校验。`SMAppService.daemon` 注册在 ad-hoc 下也不保证成功，所以附带了一次性 `sudo` 安装脚本。

因此 workflow 自动分两种模式：

| 模式 | 触发条件 | 能做什么 | 不能做什么 |
| --- | --- | --- | --- |
| `adhoc` | 未配置证书 secrets | 编译、打包、**自己用**：界面 + 充电上限 / 校准 / SMC 读数 | 不能分发给别人（校验被放宽）；后台守护进程要手动 `sudo` 装一次 |
| `certificate` | 配置了 `MACOS_CERTIFICATE_P12` + `MACOS_CERTIFICATE_PASSWORD` | 完整功能，走系统正常的后台助手注册与批准 | — |

`adhoc` 模式现在**能用充电控制**，做法是放宽 helper 的客户端签名校验 + 手动装一次 LaunchDaemon，详见下面的「自用免证书版」。日志里有 `::warning::`，artifact 名字带 `-adhoc-`，`BUILD_INFO.txt` 也写明，**不要分发**。

证书可以是：**Apple Development**（免费的个人/团队开发证书，有 Team ID 即可）或 **Developer ID Application**（付费账号，额外支持公证）。三层签名（XPC helper → LaunchDaemon → App）使用同一个证书，Team ID 一致才能通过校验。

### 导出 .p12（在你自己的 Mac 上）

```bash
security find-identity -v -p codesigning     # 确认证书在钥匙串里
```

打开「钥匙串访问」→ 找到 `Apple Development: 你的名字 (TEAMID)` → 右键「导出」→ 存为 `.p12`，设一个密码（私钥随证书一起导出）。然后：

```bash
base64 -i VoltWarden.p12 | pbcopy     # 得到单行 base64
```

在 GitHub 仓库 → Settings → Secrets and variables → Actions → New repository secret：

| Secret | 内容 |
| --- | --- |
| `MACOS_CERTIFICATE_P12` | 上面那串 base64（必需） |
| `MACOS_CERTIFICATE_PASSWORD` | .p12 的密码（必需） |
| `APPLE_ID` | Apple ID（仅公证时需要） |
| `APPLE_APP_PASSWORD` | App 专用密码（仅公证时需要） |
| `APPLE_TEAM_ID` | Team ID（仅公证时需要） |

> 私钥只进 GitHub Secrets，不要提交进仓库。workflow 会把证书导入一个临时钥匙串，job 结束无论成败都删除。

---

## 二·补、自用免证书版（就自己机器上用）

**能。** 前提是你愿意接受两点代价，其余和正常包一样。

源码里 helper 拒绝连接的真正原因不是「没有证书 macOS 不让跑」，而是 `ChargingHelper/main.swift` 主动读了自身签名里的 Team ID，读不到就 `return false`。所以改两处即可：

1. **放宽校验**：有 Team ID 时仍按 `anchor apple generic` + 同 Team ID 严格校验；ad-hoc 签名没有 Team ID，就只匹配主程序的 signing identifier `com.srimanachanta.stasis`。helper 是 root 守护进程，这意味着**本机任何进程都能冒充主程序给它发指令**——自己单机用可接受，所以这个包绝对不要发给别人。
2. **绕开 SMAppService**：ad-hoc 签名下 `service.register()` 不保证成功（可能报 `Operation not permitted`），App 里会因状态不是 `.installed` 而不打开充电开关。因此 App 现在会检测 `/Library/LaunchDaemons/com.srimanachanta.stasis.charging-helper.native.plist`：存在就视作已安装并跳过注册。附带的脚本用一次 `sudo` 把守护进程装成普通 LaunchDaemon。

### 操作步骤

```bash
# 1. 下载 adhoc artifact，解压，把 VoltWarden.app 拖进 /Applications
# 2. 终端里执行一次（脚本会清掉下载带来的 quarantine 属性）
cd /path/to/VoltWarden-macos14
sudo bash scripts/install-adhoc-helper.sh /Applications/VoltWarden.app --install
# 3. 打开 App → 设置 → 打开「管理充电」
```

脚本做的事：把 plist 写到 `/Library/LaunchDaemons/`（`Program` 指向 App 内的 helper 二进制，绝对路径）、`chown root:wheel`、`launchctl bootstrap`。`BundleProgram` 那种相对路径只有 SMAppService 认识，手动 launchd 必须用绝对路径，所以脚本会重新生成 plist。

> 首次打开 App 仍可能要「系统设置 → 隐私与安全性 → 仍要打开」；脚本已清掉 quarantine，本地 build 的包连这一步都没有。
>
> 不用这个脚本、直接靠 App 内的注册按钮也**可能**成功（取决于系统对 ad-hoc 签名的态度），没在真机验证过；注册失败就用脚本，别反复点。

卸载：先在 App 里关掉「管理充电」并退出，再
`sudo bash scripts/install-adhoc-helper.sh /Applications/VoltWarden.app --uninstall`，然后才能删 App。

### 诚实边界

- 这套改动是在 Linux 沙盒里写的，**没在 macOS 上编译过，也没实机验证** `launchctl bootstrap` 和 SMC 写入。第一次云端编译和你在自己 Mac 上的第一次运行才是验证。
- 放宽后的校验只认 identifier，是**安全降级**；仅适用于你自己一台机器。
- 想要能正常分发、能公证、走系统标准后台助手流程，还是得回到 `certificate` 模式。

---

## 三、最快路径

> **没装 Homebrew 也能推**：`brew: command not found` 不用管，直接用一键脚本，它会从 GitHub 官方 release 下载 `gh` 二进制（不碰 Homebrew），然后自动建仓库 / 提交 / 推送。
>
> ```bash
> cd ~/Downloads && unzip -oq VoltWarden-macos14.zip && bash VoltWarden-macos14/scripts/push-to-github.sh 你的GitHub用户名 VoltWarden-macos14
> ```
>
> 中途只有一次浏览器 OAuth 授权（按回车 → 粘贴一次性 code）。网络拉不动 gh 时，去 https://github.com/cli/cli/releases/latest 手动下 `gh_*_macOS_arm64.tar.gz` 到「下载」目录，再重跑同一条命令。
>
> 下面是等价的手工步骤，想自己控制每一步就用它。

1. 解压交付的 `VoltWarden-macos14.zip`，进入 `VoltWarden-macos14/`。
2. 在 GitHub 建一个**新的空仓库**（不要勾自动添加 README）。公开仓库的 macOS runner 免费；私有仓库按 10× 分钟数计费。
3. 推源码：

   ```bash
   cd VoltWarden-macos14
   git init -b main
   git add .
   git commit -m "VoltWarden v1.6 macOS 14.8 adaptation"
   git remote add origin https://github.com/<你的用户名>/<仓库名>.git
   git push -u origin main
   ```

4. 打开仓库 **Actions** 页。push 会自动触发 `Build VoltWarden (macOS 14.8)`。第一次没配证书 → adhoc 模式，主要用来确认**编译能不能过**。看 `Build, assemble and sign VoltWarden.app` 的日志和 `build-logs-*` artifact。
5. 编译通过后，按第二节配好两个证书 secrets。
6. Actions → 该 workflow → **Run workflow**：
   - `runner`: `macos-26`（Intel 用 `macos-26-intel`）
   - `run_tests`: 开
   - `notarize`: 只有 Developer ID + 三个公证 secrets 齐了才开（自用免证书版不用管）
   - `create_release`: 想直接生成 Release 就开，`release_tag` 默认 `v1.6-macos14`
7. 跑完在 run 页面底部的 **Artifacts** 下载 `VoltWarden-macos14-certificate-ARM64-<run number>`，里面有：
   - `VoltWarden-macos14-arm64.zip`
   - `…zip.sha256`
   - `BUILD_INFO.txt`（Xcode / Swift / SDK / 部署目标 / 签名模式 / commit）

---

## 四、下载之后怎么装

1. 校验：`shasum -a 256 -c VoltWarden-macos14-arm64.zip.sha256`
2. 解压，把 `VoltWarden.app` 拖进 **/Applications**（不要在下载目录或 ZIP 里直接双击）。替换旧版前先从菜单栏退出。
3. 首次打开：Apple Development 签名、未公证的包需要「系统设置 → 隐私与安全性 → 仍要打开」。**不要**让用户全局关 Gatekeeper，也别把 `xattr -cr` 当常规步骤。
4. 「设置 → 充电管理」打开开关 → 系统提示允许后台运行时，到「系统设置 → 通用 → 登录项与扩展 → 允许在后台运行」批准 VoltWarden / 充电助手 → 回来点「重新检查」，必要时退出重开 App。
5. 同一页的「当前控制后端」应显示 `SMC BCLM` 或 `SMC 充电门控`。一直停在「检测中」就是助手没批准；显示「本机不支持硬件限充」说明这台机器的 Sonoma 没有可用的 SMC 通道。

编译和签名都不等于实机验证。按 `docs/macOS14-ADAPTATION.md` 的验证清单，在**另一台干净的 Mac** 上确认 75% 真的停充、校准阶段能推进、帧率顺滑。

---

## 五、常见失败与排查

| 日志里的现象 | 原因 / 处理 |
| --- | --- |
| `Incorrect linked SDK: … expected …` | `Package.swift` 的 `-platform_version` 用 `xcrun --show-sdk-version` 取 SDK，脚本又用 `vtool` 复核；换 Xcode 版本后出现不一致时，确认 `xcode-select -p` 指向的 Xcode 和 `xcrun` 用的是同一套（`sudo xcode-select -s /Applications/Xcode_26.x.app`）。 |
| `Icon Composer asset compilation did not produce the expected files` | 选到 Xcode 16 了。workflow 已强制 Xcode ≥ 26；手动跑时用 `macos-26` runner 并确认 `xcodebuild -version`。 |
| `Swift 6.2 required` / `defaultIsolation` 报错 | 工具链太老。同理换 Xcode 26。 |
| `No usable codesigning identity in the .p12` | 导出时没带私钥，或密码不对，或导出的不是 codesigning 证书。重新导出。 |
| helper 连不上、设置页「检测中」 | adhoc 包要先跑 `install-adhoc-helper.sh`；certificate 包检查 App / helper 是否同一 Team ID。看 `BUILD_INFO.txt` 的 `Signing mode`。 |
| 公证失败 | 只有 `Developer ID Application` 能公证；Apple Development 不行。检查 `--timestamp`、网络、以及 Apple ID / App 专用密码 / Team ID。公证脚本还会跑 `spctl --assess`。 |
| `swift test` 挂了但 `swift build` 过了 | 测试 target 依赖 `StasisExecutable`，会连带编译整个 App；看 `swift-test.log` 的具体编译错误。可临时关掉 `run_tests` 先出包。 |

---

## 六、诚实的边界

- 云端只能保证「**编译 + 打包 + 签名**」，不能保证 SMC 键在你的机型上可写、后台助手能首次注册、或 75% 真的停充。这些必须在真机上验收。
- 免费路线（adhoc / Apple Development 未公证）产出的包只能标为**实验性预览 / 自用**，不要写成「下载即用」。项目自带的 `docs/RELEASING.zh-CN.md` 也明确写了这一点。adhoc 版还额外放宽了 helper 的客户端校验，只许自己一台机器用。
- 本仓库的 workflow 文件是在 Linux 沙盒里写出来的，**没有在 GitHub runner 上实际跑过**。第一次 push 的那次编译就是真正的验证；如果失败，把 `build-logs-*` artifact 里的报错拿出来对照上表。
