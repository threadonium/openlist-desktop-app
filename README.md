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

在「文件」或「存储」选择整个网盘或子目录，都可配置 Finder 挂载。新挂载默认为读写，实际操作遵循 OpenList 的 WebDAV 和文件权限。要切换模式，在「挂载」页打开对应条目的「⋯ → 挂载设置」，选择「只读」或「读写」。已挂载的卷会在保存后重新挂载，待写回的文件上传完成后才能切换。Finder 复制后可在「挂载」查看云端写回状态。

在「设置 → 退出和登录」可选退出方式。默认在退出 App 时卸载 Finder 挂载并停止由 App 管理的 OpenList。也可让服务和挂载继续在后台运行。如果文件仍在写回或 Finder 正在使用挂载，App 会保留服务并提示稍后重试。

在同一处开启「保存登录状态」，然后使用 App 的登录窗口登录一次。文件和高级管理会共用登录状态，重开 App 时从 macOS 钥匙串恢复。双因素账号在令牌到期后需要再次输入验证码。

## 验证

```sh
./Scripts/test.sh
```

## 同步和发布

在已配置 GitHub 写入权限的开发目录运行 `git config --local core.hooksPath .githooks`，之后提交到本地 `main` 时会自动推送到 `origin/main`。推送失败时提交会保存在本地，可用 `git push origin main` 重试。

新版本需要更新 `Packaging/Info.plist` 中的版本后提交，再推送对应的 `vX.Y.Z` 标签。GitHub Actions 会运行测试，构建 Apple Silicon 安装包，并将 ZIP 和 SHA-256 校验文件附到 Release。
