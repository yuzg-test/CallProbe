# CallProbe

单次测试 Apple 公开拨号链接和 CallKit 通话状态观察。仅使用本人控制或获授权的号码。日志存储在本机，最多保留 300 条。App 不执行自动挂断或录音上行。切换应用后系统可能暂停 App，事件可能缺失。

## 云端构建

1. 推送到 `main` 分支（或在 Actions 中手动运行 `Build unsigned iPhone IPA`）。
2. 工作流在 GitHub 托管的 macOS 运行器上执行 `xcodebuild`，无需本机安装 Xcode。
3. 构建完成后：
   - Actions 运行详情页的 Artifacts 可下载 `CallProbe-unsigned`；
   - 同时 `artifact` 分支会收到 `CallProbe-unsigned.ipa`、`SHA256.txt` 与 `COMMIT.txt`。
4. IPA 未签名，需要在 Windows 上用支持个人 Apple 账户签名的工具签名安装。第三方工具会处理账户凭据，请自行评估并使用独立测试账户。

工作流使用标准 macOS 托管运行器，费用取决于 GitHub 仓库类型和账户额度。运行前确认账单设置，避免超额收费。

## 真机测试

打开 App，输入测试号码并请求拨号。确认后由系统处理电话。返回 App 查看 outgoing、connected、ended 日志。也可手动从电话 App 拨打，再返回观察。记录缺失不能直接判定通话失败。

此工程尚未经过实际 macOS 构建或 iPhone 真机测试。
