# 没有 Mac：用 GitHub 云端打包并安装

这份说明对应 **iPhone 11 / iOS 16.3.1 / Dopamine rootless** 这台已越狱手机。不需要买 Mac，也不需要本地安装 Xcode/Theos；GitHub 的云端苹果电脑会代替 Mac 完成编译。

最终会得到两个文件：

- `VCamUSB.ipa`：新的 iPhone App，名称是 **VCam LiveUSB**。
- `com.vcam.liveusb_0.1.0_iphoneos-arm64.deb`：系统摄像头 tweak，必须安装。

> 先确认名称：要安装的是 **VCam LiveUSB**。旧项目的「直播工作台」和「直连预览」都不是这次要测试的 App。

## 准备

- 一个 GitHub 账号（你已经有了）。
- 这台 Windows 电脑和浏览器。
- 已越狱的 iPhone，需有 **Sileo** 和 **TrollStore**。
- 手机数据线（后面发送测试画面时使用）。

## 一、在 GitHub 新建仓库

1. 电脑浏览器打开 [github.com](https://github.com) 并登录。
2. 点右上角 **+** → **New repository**。
3. Repository name 填例如 `vcam-liveusb`。
4. 选择 **Public**（公开仓库下载最方便；Private 也能构建，但手机下载 Release 时要登录 GitHub）。
5. 不要勾选 “Add a README file”“Add .gitignore”“Choose a license”。
6. 点 **Create repository**。

## 二、上传工程

1. 在 Windows 上解压最新的 `VCamUSB-0.1-integrated.zip`。
2. 打开解压出来的 `VCamUSB` 文件夹。
3. 在新仓库的快速开始页面，点蓝色链接 **uploading an existing file**；如果已经离开该页面，可点 **Add file → Upload files**。
4. 在 `VCamUSB` 文件夹里按 `Ctrl+A` 选中 **文件夹里面的全部内容**（包括 `.github`、`App`、`Tweak`、`Docs`、`README.md`），拖进浏览器上传区域。
5. 等文件列表上传完，页面底部选择 **Commit directly to the main branch**，点 **Commit changes**。

上传完成后，仓库首页的最外层应该直接看到 `.github`、`App`、`Tweak`，而不是又多套了一层 `VCamUSB` 文件夹。`.github` 没上传的话，Actions 不会自动开始。

> 如果 Windows 看不到以点开头的文件/文件夹，打开文件资源管理器的 **查看 → 显示 → 隐藏的项目**。

如果仓库首页没有 `.github` 文件夹，可以手工补上工作流文件：

1. 在仓库里点 **Add file → Create new file**。
2. 文件名填 `.github/workflows/build.yml`。
3. 用记事本打开电脑上 `VCamUSB/.github/workflows/build.yml`，全选复制，粘贴到网页编辑框。
4. 点 **Commit changes**。提交后 Actions 会自动开始。

## 三、等待云端构建

上传并提交后，打开仓库顶部的 **Actions**。

- 应该会自动运行名为 **Build VCamUSB** 的工作流。
- 如果没有自动运行，点 **Build VCamUSB**，再点右侧 **Run workflow**。
- 第一次要下载 Theos、iPhoneOS 16.5 SDK 和 XcodeGen，通常需要 5～10 分钟。
- 两个构建任务都变绿后，最后会自动创建一个 GitHub Release。

如果某个步骤变红，点进失败的任务，把错误步骤的红色日志截图或复制几行发给我，我再按日志修正。

## 四、下载两个文件

仓库首页右侧点 **Releases**，打开最上面的一条 `VCamUSB build #...`，下载：

- `VCamUSB.ipa`
- `com.vcam.liveusb_0.1.0_iphoneos-arm64.deb`

没有看到 Release 时，可以进入一次成功的 Actions 运行，在页面底部下载两个 Artifacts（分别叫 `VCamUSB-app` 和 `VCamUSB-tweak`），里面就是这两个文件。

## 五、安装 tweak

推荐直接在手机上操作：用 Safari 打开这个 GitHub Release 页面，下载 `.deb`。

1. 打开 iPhone 的 **文件** App → **下载项**。
2. 点 `.deb` 文件 → 点分享按钮 → 选择 **在 Sileo 中打开**（或 Sileo 提供的打开方式）。
3. 在 Sileo 中确认安装，包名是 `com.vcam.liveusb`。
4. 安装脚本会自动重启 mediaserverd。如果之后系统相机仍完全没变化，重启手机并重新打开 Dopamine 越狱一次，让 tweak 重新加载。

如果 Sileo 没有出现在打开方式里，可从 Sileo 安装一个文件管理器（如 Filza），在 Filza 中打开下载的 `.deb`，再点 Install。

**不要同时安装上游 vcam-ios**，否则两个 tweak 会同时 hook 同一个相机输出。

## 六、安装 App

1. 在 iPhone 的 **文件** App 里找到下载好的 `VCamUSB.ipa`。
2. 点它 → 分享 → **在 TrollStore 中打开**；也可以打开 TrollStore，选择用 TrollStore 安装这个 IPA。
3. 安装完成后，桌面会出现名为 **VCam LiveUSB** 的 App。

请用 **TrollStore** 安装这个 IPA。它有预置的 RunningBoard 后台 entitlement，TrollStore 会保留它；用全能签或普通签名工具重新签名可能把该 entitlement 去掉，只能退回音频保活。

如果 TrollStore 里的 App 突然都点不开（闪一下），先打开 TrollStore 设置检查它的持久化/重新注册功能；这不是本次 App 独有的问题。

## 七、安装完成后

手机桌面应出现 **VCam LiveUSB**。打开它，应该能看到标题“直播大师 / USB 音画 · 系统虚拟摄像头”和“开始接收”按钮。

先不要切到别的 App。等我带你用电脑发送测试画面：

1. 打开 App，点“开始接收”，界面应出现六位配对码。
2. 电脑端运行测试发送器。
3. App 状态里出现 `注入端 1`，说明 tweak 已接上。
4. 再切到系统相机 App，检查是否显示 USB 测试图。

如果 App 打开后还是闪一下，先确认图标名字确实是 **VCam LiveUSB**，然后把失败情况和 Actions 的日志发给我。
