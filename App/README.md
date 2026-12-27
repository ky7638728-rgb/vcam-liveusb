# LiveUSB App 侧 · USB 音画接收器

本目录基于用户提供的 LiveUSB 0.1 源码，保留原 USB 接收、音画同步播放和电脑联调脚本，并新增：

- 把同一份 H.264 Annex B 码流镜像到本机 `127.0.0.1:6299`，供 `Tweak/` 中的系统虚拟摄像头使用；
- 系统虚拟摄像头开关（界面按钮）；
- 切到其他 App 后继续接收的能力，见下节；
- XcodeGen 工程的 `UIBackgroundModes = audio` 配置。

USB 配对和播放协议没有改动；电脑仍连接设备的 6193 端口。完整架构、三端构建和已知限制见项目根目录的 `README.md`。没有 Mac 时见根目录的 `Docs/NoMacBuild.md`，用 GitHub Actions 云端构建。

## 后台接收

App 的“系统虚拟摄像头”默认开启。开始接收后，即使切到相机或其他 App，也尽量保持 USB 接收和 `6299` 桥接在线，具体分两级：

1. **RunningBoard 常驻（推荐）**：向 RunningBoard 申请 `FinishTaskUnbounded`（reason 10004、flags 1）断言。需要应用签名包含 `com.apple.multitasking.unlimitedassertions`，`Example/Jailbreak.entitlements` 已提供。普通 Xcode 开发签名不会包含它。
2. **音频保活（回退）**：用 `AVAudioPlayer` 循环播放一秒数字静音，并依赖 `Info.plist` 的 `audio` 后台模式和 `AVAudioSession`。如果前景 App 独占音频路由，这个方式可能失效。

界面会显示 `后台保活：RunningBoard`、`后台保活：音频` 或 `后台保活不可用`。RunningBoard 路径使用私有接口，尚未在 iOS 16/17 实机验证；失败时会自动回退到音频方式，不会让接收直接失败。

虚拟摄像头开启时，如果音频缓冲或音频会话出问题，播放器会丢弃音频数据而不是终止 USB 会话，优先保证视频和桥接连续。虚拟摄像头关闭时，行为尽量保持原版（离开前台、音频中断会停止接收）。

## 构建

在有 iOS SDK 的 Mac 上使用 Xcode 15 或更新版本：

```sh
cd Example
xcodegen generate
open USBPlayer.xcodeproj
```

在 Xcode 中选择自己的开发团队和唯一 Bundle ID。工程使用 `Info.plist`（不是自动生成的 Info.plist），其中已声明 `UIBackgroundModes = audio`。

可选：给已构建的 `USBPlayer.app` 加上 RunningBoard entitlement：

```sh
# 仍在 Example 目录；需要 Mac 上安装 ldid。
# 脚本会保留原签名已有 entitlement 并追加新项
sh sign-jailbreak.sh /path/to/USBPlayer.app
```

之后需用能保留 ad-hoc 签名和自定义 entitlement 的越狱安装方式安装（例如 TrollStore；其他环境使用 AppSync Unified 等工具）。只重签名、不重新安装不会生效。普通 Xcode 签名安装时会自动走音频回退。

不传 `CODE_SIGN_ENTITLEMENTS`，避免 Xcode 自动签名因 provisioning profile 不支持该私有 entitlement 而失败。

## 电脑联调

准备 Node.js 22+、带 libx264 的 FFmpeg，以及 Windows 的 Apple Mobile Device Service。在 `App` 目录运行：

```powershell
node Desktop/check.mjs
```

按提示选择手机并输入 App 上显示的六位配对码。测试会发送约 10 秒竖屏 H.264 测试图和提示音。详细回执、手势和协议说明与原版本一致。

App 不调用摄像头或麦克风。虚拟摄像头只把 USB 视频镜像给系统相机路径；USB 音频仍在手机本机播放。

## 文件速览

| 文件 | 作用 |
| --- | --- |
| `Sources/LiveUSB/include/VCamUSBProtocol.h` | App 与 tweak 共用的 6299 回环协议 |
| `Sources/LiveUSB/LMVCamBridge.m` | 回环 TCP 服务、参数集缓存、帧转发 |
| `Sources/LiveUSB/LMSuspensionAssertion.m` | 可选的 RunningBoard 无限期后台断言 |
| `Sources/LiveUSB/LMBackgroundAudioKeepAlive.m` | 音频后台保活回退 |
| `Sources/LiveUSB/Player.m` | 原播放器；增加桥接发布、后台跳过预览、音频容错 |
| `Sources/LiveUSB/Controller.m` | 原控制面板；增加虚拟摄像头开关和后台策略 |
| `Example/Info.plist`、`Example/project.yml` | XcodeGen 工程和后台模式 |

## 测试状态

原 LiveUSB 0.1 的交接说明称，Windows 开发机已通过其模拟测试；本整合工程没有在 Xcode/iOS 上编译或实机验证。原测试命令仍可运行：

```powershell
node --test Tests/check.test.mjs
```

原测试需要 FFmpeg（`FFMPEG` 环境变量或 `PATH`）。整合过程中已在 Node 24 + FFmpeg 9.0（libx264）下运行 `Tests/check.test.mjs`，3 项原协议模拟测试通过；这一结果只覆盖电脑端发送器和模拟服务器，不代表新增 iOS 桥接/虚拟摄像头已经过编译或实机验证。当前环境没有 Xcode 或 Theos，iOS 构建和实机验收仍待完成。
