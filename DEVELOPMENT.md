# Doorman 开发说明

面向参与开发的人。使用说明见 [README](README.zh-CN.md)。

## 构建与测试

只需要 Xcode Command Line Tools（Swift 6），不需要 Xcode。

```sh
swift build                 # 编译
scripts/test.sh             # 核心逻辑单测（swift-testing）
scripts/lint.sh             # 静态检查：Swift 格式、shellcheck、actionlint、plist、翻译表（CI 跑的就是它）
scripts/format.sh           # 按 .swift-format 就地格式化 Swift 源码
scripts/check-l10n.sh       # 检查英文、日文翻译是否齐全、占位符是否一致（lint.sh 已包含）
scripts/build-app.sh        # 打包 dist/Doorman.app（ad-hoc 签名）
scripts/make-dmg.sh         # 把 dist/Doorman.app 打成 Doorman.dmg + SHA-256
scripts/smoke-test.sh       # 启动打包好的 App，确认 10 秒内不崩溃（CI、发布前都会跑）
scripts/install-local.sh    # 从源码打包并安装到 /Applications，然后启动
scripts/make-icon.sh        # 重新生成 App 图标
```

蓝牙、通知、登录项都需要以 `.app` 形式运行；直接 `swift run` 只适合看日志。

### 提交和推送前的检查

格式化用工具链自带的 `swift format`（配置在 `.swift-format`），不需要另外安装。`scripts/lint.sh` 里的 shellcheck、actionlint 本机没装时会跳过，CI 上缺了会失败。想在本地自动跑一遍（提交前跑 `scripts/lint.sh`；推送前在改到代码、`install.sh` 或 `scripts/` 时跑 `scripts/test.sh`，因为单测会读 `install.sh`、执行 `scripts/make-appcast.sh`）：

```sh
brew install pre-commit shellcheck actionlint
pre-commit install   # 提交前、推送前两个钩子都会装上；以前只装过提交前钩子的，再跑一次补上推送前钩子
```

手动全量运行用 `pre-commit run --all-files`，加 `--hook-stage pre-push` 跑推送前的检查；临时跳过用 `--no-verify`，CI 照样会跑。

和 CI 的差别：本地 Swift 格式是严格模式（CI 暂时只提示）；release 构建、启动冒烟测试、打 DMG 只在 CI 跑；只删文件的提交不会触发单测。另外提交前还会跑 CI 不查的几项：行尾空白和文件末尾换行（会直接改文件，`git add` 后重新提交）、YAML 语法、合并冲突标记、大文件、私钥。

## CI

- `.github/workflows/ci.yml`：`lint`（`scripts/lint.sh`）和 `build-and-test`（单测、Apple 芯片 arm64 构建、启动冒烟测试、打 DMG）两个任务，推送到 `main` 和每个 PR 都会跑；两者都是 `main` 的必需检查，改名前先改分支保护。
- `.github/workflows/rerun-starved.yml`：GitHub 托管的 macOS arm64 runner 有时容量不足，任务排约 15 分钟拿不到 runner 就会被取消（注释为 "The job was not acquired by Runner of type hosted"）。CI 或 Release 只因为这个失败时，自动重跑失败的任务，最多 3 次；真失败或因其他原因取消的不动。
- `.github/workflows/release.yml`：推送 `v*.*.*` 标签时发布，见下一节。
- 工作流里的 Action 按提交 SHA 固定，`.github/dependabot.yml` 每周检查 Action 和 Sparkle 的更新。
- 依赖只用 `Package.resolved` 锁定的版本（`swift package resolve --force-resolved-versions`）。

## 发布

用户安装走两条路：根目录的 `install.sh`（`curl … | bash`），或 GitHub Release 里的 `Doorman.dmg`。两者都来自 `.github/workflows/release.yml`：

1. 在 `CHANGELOG.md` 顶部加一节 `## [x.y.z] - 日期`，写清这一版的变化（会成为 Release 说明）。
2. 打标签并推送：

   ```sh
   git tag v0.2.0
   git push origin v0.2.0
   ```

3. 工作流会跑测试和翻译检查，构建 Apple 芯片（arm64）App，写入版本号，打 DMG 和 SHA-256，生成构建来源证明，然后发布 Release。appcast 新条目带 `<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>`，合并时保留的旧条目里 0.3.3 是最后一个 Universal 版本，Intel Mac 会停在它上面；`install.sh` 在 Intel Mac 上也会装 0.3.3（`LAST_INTEL_VERSION`）。

发布后可以验证 DMG 确实出自本仓库的这次构建：

```sh
gh attestation verify Doorman.dmg --repo hodgekou/doorman
```

发布的文件名固定为 `Doorman.dmg` / `Doorman.dmg.sha256`，`releases/latest/download/Doorman.dmg` 始终指向最新版，`install.sh` 依赖这一点，不要改名。

`install.sh` 会校验 SHA-256、代码签名和 Bundle ID，只替换 Bundle ID 为 `dev.doorman.Doorman` 的旧版本。目前是 ad-hoc 签名、未公证：用 `install.sh` 安装不会带隔离属性，可以直接打开；从浏览器下载 DMG 安装，首次打开需要在「隐私与安全性」里点「仍要打开」。要彻底去掉这一步，需要 Apple Developer 账号做 Developer ID 签名和公证。

本机打 DMG：

```sh
VERSION=v0.2.0 scripts/build-app.sh release
scripts/make-dmg.sh
```

新系统上 `hdiutil create` 已弃用（还可能报 Resource busy），`make-dmg.sh` 优先用 `diskutil image create from`，没有时回退到 `hdiutil`。

## 代码结构

```
Sources/DoormanCore/   纯逻辑，不依赖 AppKit / CoreBluetooth，可单测、可回放轨迹
  Config.swift           可调参数（初定值，待真机标定）
  MedianFilter.swift     中值滤波 + 样本最大年龄
  PresenceMachine.swift  设备在场状态机
  LockGate.swift         活动守卫：键鼠空闲 + 锁前倒计时，轮次号
  LockExecution.swift    执行前复核、锁屏尝试追踪、会话证据
  ProductState.swift     自动锁屏可用 / 仅提醒 / 监控未就绪
  LockLog.swift          诊断记录（本地、30 天、500 条）
Sources/Doorman/       菜单栏 App
  App/                   AppModel：把三层状态接到系统上
  Bluetooth/             CoreBluetooth 采样
  System/                键鼠空闲、会话观察、锁屏方式、通知、登录项
  UI/                    菜单栏弹出窗口、设置窗口、首次引导、锁前倒计时
  Localization/          英文、日文翻译表
  Support/               设置、诊断记录存储、本地化入口、项目目录（GitHub 链接与兄弟项目）
Tests/DoormanCoreTests/ 单测，以及「用着电脑时不会锁」的轨迹回放
Support/               Info.plist、entitlements、图标、InfoPlist.strings
docs/                  GitHub Pages 网站
```

## 工作原理

```
蓝牙 RSSI ─▶ 中值滤波 ─▶ 在场状态：在场 / 离开中 / 已离开 / 失联
                                │ 想要锁屏
                                ▼
            活动守卫：键鼠空闲 ≥ 10 秒？
              否 → 拦截，继续观察
              是 → 5 秒倒计时（任何操作都会取消这一轮）
                                │
                                ▼
        执行前复核：现读空闲时长、核对轮次号和会话状态
                                │
                                ▼
                锁屏 ─▶ 通过会话信号确认已锁
```

- 两个阈值之间留有间隔（默认 −60 / −80 dBm），避免在临界距离来回切换。
- 信号完全消失时等待 60 秒（可调）才判定失联；睡眠唤醒后先重新采样，15 秒内找不到设备显示「监控未就绪」，不锁屏。
- 执行前复核在 `AppModel.executeLock` 里，和系统锁屏调用在同一个同步函数中，中间不 `await`。

## 安全相关的实现细节

- 默认锁屏方式调用私有函数 `SACLockScreenImmediate`，不能上架 Mac App Store，未来系统可能失效；「诊断与实验」里可以切换其他方式。
- 键鼠空闲时长通过 `CGEventSource.secondsSinceLastEventType` 读取，只读时间戳。
- 设备通过 CoreBluetooth 标识在本机重连，不读取系统私有蓝牙数据库。
- 只锁屏、不解锁；不保存、不代输登录密码。

## 本地化

界面支持简体中文、英文、日文，可在运行时切换。所有面向用户的文案都写成 `L("中文原文")`（带参数时用 `L("…%@…", value)`，需要调换顺序用 `%1$@`），并在 `Sources/Doorman/Localization/Strings.en.swift`、`Strings.ja.swift` 中补上翻译，然后运行 `scripts/check-l10n.sh`。

系统蓝牙授权弹窗的文案通过 `Support/Localization/*.lproj/InfoPlist.strings` 本地化，跟随系统语言。

## 界面截图

用示例数据把各界面按三种语言渲染成 PNG（不启动蓝牙，不写入用户设置）：

```sh
scripts/build-app.sh debug
DOORMAN_SNAPSHOT_DIR=/tmp/doorman-snap dist/Doorman.app/Contents/MacOS/Doorman
```

深色模式截图受离屏渲染限制，背景可能缺失，以真机为准。

## 构建环境注意事项

- 只装 Command Line Tools 时，SwiftUI 的 `@State` 宏不可用（没有 SwiftUIMacros 插件），界面局部状态统一用 `ObservableObject` + `@StateObject`。
- `swift test` 偶尔找不到 swift-testing 的宏插件，`scripts/test.sh` 会显式传入插件目录。

## 应用内更新

Sparkle 每天读取最新 GitHub Release 的 `appcast.xml`。用户确认后，Sparkle 下载该版本的 DMG，并用应用内置的 Ed25519 公钥验证。应用本身仍采用 ad-hoc 签名。

发布工作流使用仓库 secret `SPARKLE_PRIVATE_KEY`，对应本机钥匙串里的 `dev.doorman.Doorman`。请保留同一密钥，以便旧版验证后续更新。发布前可在本机执行 `scripts/make-dmg.sh` 和 `scripts/make-appcast.sh` 验证 DMG 签名与内置公钥匹配。Feed 使用发布工作流的运行序号与应用的 CFBundleVersion 比较。
