# OpenList Mac

原生 macOS 客户端，面向 Apple Silicon。文件、存储、服务和 Finder 挂载使用原生界面，高级管理加载 OpenList 自带的完整网页。

## 下载

在 [Releases](../../releases/latest) 下载 Apple Silicon 版 ZIP，解压后把 `OpenList Mac.app` 移到「应用程序」。需要 macOS 14 或更新版本，服务和挂载分别使用你安装的 OpenList 和 rclone。当前安装包使用临时签名，未经 Apple 公证。

## 构建与启动

需要 macOS 14 或更新版本、Swift 命令行工具、OpenList 和 rclone。本机开发包使用临时签名。构建命令为：

```sh
./Scripts/build-app.sh
open "dist/OpenList Mac.app"
```

首次打开会检测现有 OpenList。如果已连接外部实例，可直接登录。在「服务总览」选择「接管服务」后，后台助手会使用原二进制和数据目录重启服务。若 macOS 要求后台权限，在「系统设置 → 通用 → 登录项与扩展」为该 App 开启后台活动。

关闭最后一个窗口后，App 会继续在后台运行并隐藏 Dock 图标。可以从屏幕顶部的菜单栏选择「打开 OpenList Mac」，也可以重新打开 App，主窗口和 Dock 图标会再次出现。

在「文件」或「存储」选择整个网盘或子目录，都可配置 Finder 挂载。新挂载默认为读写，实际操作遵循 OpenList 的 WebDAV 和文件权限。要切换模式，在「挂载」页打开对应条目的「⋯ → 挂载设置」，选择「只读」或「读写」。已挂载的卷会在保存后重新挂载，待写回的文件上传完成后才能切换。Finder 复制后可在「挂载」查看云端写回状态。

文件页支持访达风格的快捷键。用 `⌘C` 和 `⌘V` 复制网盘项目，`⌥⌘V` 移动，`⌥⌘C` 复制路径，`⌘⌫` 确认删除。`⌘[`、`⌘]` 和 `⌘↑` 管理导航。从 Finder 复制本地文件后，可在文件页按 `⌘V` 上传。右键的「移动到…」和「复制到…」可浏览云端目录。

选中一个文件后按空格可使用 macOS 快速查看，单文件最高 512 MiB。超限时可以下载文件。侧栏「传输」显示应用内传输和操作状态，以及 Finder 逐文件写回状态。「设置 → 使用习惯」可以即时切换简体中文和英语，应用内高级管理会同步切换。

在「设置 → 退出和登录」可选退出方式。默认在退出 App 时卸载 Finder 挂载并停止由 App 管理的 OpenList。也可让服务和挂载继续在后台运行。如果文件仍在写回或 Finder 正在使用挂载，App 会保留服务并提示稍后重试。

在同一处开启「保存登录状态」，然后使用 App 的登录窗口登录一次。文件和高级管理会共用登录状态，重开 App 时从本地文件恢复。双因素账号在令牌到期后需要再次输入验证码。

从 v0.1.7 或更早版本升级后，请重新登录，并在每个现有挂载的「挂载设置」补填一次 WebDAV 密码。应用将凭据保存为未加密的文件，目录位于 `~/Library/Application Support/OpenList Mac/Credentials/`，权限为当前 macOS 用户专用。同一账号下的进程可以读取这些文件。

「设置 → App 更新」默认从 GitHub 检查并下载已签名的更新，退出 App 时安装。关闭「自动更新」后，可以用「检查 App 更新」手动检查和安装。首次从 v0.1.2 或更早版本升级，需要在 Releases 下载新版。

安装了 Homebrew 后，「设置 → 依赖管理」会检测 OpenList 和 rclone，提供安装按钮，并在 Homebrew 发现新版本时提供更新按钮。更新会先安全停止受影响的 App 服务或挂载，再尝试恢复它们。

若蓝奏云日志出现 `not find file id` 或文件大小不匹配，可以用 Go 1.27 构建带修复的 OpenList 4.2.10。补丁支持带提取码的新下载页面，并让 WebDAV 在首次下载前提供准确的文件大小。运行 `./Scripts/build-openlist-backend.sh` 后，在 App 设置中将 OpenList 可执行文件设为构建出的 `dist/openlist-patched`。这个后端供所有存储共用。在蓝奏云存储中开启「修复文件信息」。[查看补丁](Patches/openlist-v4.2.10-compatibility.patch)

「设置 → 本机缓存 → 管理缓存」显示缓存占用图和分类详情，可打开目录或分别清理。应用缓存和每个 Finder 挂载都可设置自己的容量上限和保留时间，挂载策略在下次重新挂载后生效。Finder 读取的数据和待上传的内容都可能保存在挂载缓存中。正在使用、待写回或状态无法确认的缓存会保留，磁盘占用可暂时超过目标上限。

在「挂载」页面选择「移除配置」时，如果还有本机缓存，可确认「清除缓存并移除」。缓存里尚未上传的文件会丢失。需要保留这些文件时，请先重新挂载并等待写回完成。

挂载条目的「⋯ → 强制卸载」可断开被占用的卷。「服务总览 → 强制停止」会立即终止由 App 管理的 OpenList，并尝试强制卸载各卷。两项操作都会保留磁盘缓存，正在执行的任务和写入可能中断。

## 验证

```sh
./Scripts/test.sh
```

## 同步和发布

在已配置 GitHub 写入权限的开发目录运行 `git config --local core.hooksPath .githooks`，之后提交到本地 `main` 时会自动推送到 `origin/main`。推送失败时提交会保存在本地，可用 `git push origin main` 重试。

新版本需要更新 `Packaging/Info.plist` 中的版本和构建号码后提交，再推送对应的 `vX.Y.Z` 标签。GitHub Actions 会运行测试，构建 Apple Silicon 安装包，并将 ZIP、SHA-256 文件和已签名的 Sparkle 更新源附到 Release。签名私钥通过仓库的 `OPENLIST_SPARKLE_KEY` Actions Secret 提供。
