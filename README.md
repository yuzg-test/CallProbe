# CallProbe

单次测试 Apple 公开拨号链接、CallKit 通话状态观察，以及 iOS 18.2+ 官方「通话中添加音频」能力。内置 MP3 由用户提供。日志存储在本机，最多保留 300 条。

## 云端构建

1. 推送到 `main` 分支（或在 Actions 中手动运行 `Build unsigned iPhone IPA`）。
2. 工作流在 GitHub 托管的 macOS 运行器上执行 `xcodebuild`，无需本机安装 Xcode。
3. 构建结束后，运行详情的 Artifacts 可下载 `CallProbe-unsigned`；同时 `artifact` 分支会收到 `CallProbe-unsigned.ipa`、`SHA256.txt` 与 `COMMIT.txt`。
4. IPA 未签名，需要在 Windows 上用支持个人 Apple 账户签名的工具签名安装。第三方工具会处理账户凭据，请自行评估并使用独立测试账户。

工作流使用标准 macOS 托管运行器，费用取决于 GitHub 仓库类型和账户额度。运行前确认 GitHub Actions 用量政策。

## 真机测试

先在 iPhone 设置 → 辅助功能 → 音频与视觉 → 通话中添加音频中打开「允许 App 添加通话音频」。打开 App 后，拨打本人控制或获授权的测试号码。电话接通后，在 App 中请求权限、启用「允许 App 音频进入通话」，再按播放按钮。Apple 说明启用时 App 音频会在本机和通话对端播放。

通话音频权限由系统和用户控制。先接通电话再播放。结束后关闭 App 内开关。测试记录包括连接/结束状态和播放动作，不记录通话音频本身。

此工程尚未经过实际 macOS 构建或 iPhone 真机测试。若 GitHub 工作流报编译错误，把错误日志发来即可修正。
