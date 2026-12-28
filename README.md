# CallProbe

单次测试 Apple 公开拨号链接、CallKit 通话状态观察，以及 iOS 18.2+ 官方「通话中添加音频」能力。内置 MP3 由用户提供。日志存储在本机，最多保留 300 条。

在原有拨号/通话观察基础上，接入了后台设备管理模块：**注册码激活、设备信息加载、前台心跳**，后台服务见 [https://link.lstart.cc/docs](https://link.lstart.cc/docs)（OpenAPI 文档：`https://link.lstart.cc/openapi.json`）。

## 后台接入（V1）

### 文件结构

```text
CallProbe/
├── CallProbe.xcodeproj/project.pbxproj   ← 10 个 Swift 进 Sources，MP3 进 Resources，显式 Info.plist
├── .github/workflows/build.yml
├── README.md
└── CallProbe/
    ├── CallProbe.swift              ← 入口：RootView 按启动状态路由；ContentView 原样保留
    ├── APIConfig.swift              ← 环境/地址/超时/心跳间隔
    ├── APIError.swift               ← 统一错误（含 422 校验错误解析）
    ├── APIClient.swift              ← 极简 JSON 客户端（脱敏日志）
    ├── DeviceAPI.swift              ← 三接口封装 + 设备元数据
    ├── DeviceInfo.swift             ← DTO：激活/设备信息/心跳 + 日期解析
    ├── DeviceStore.swift            ← 状态机 + DeviceKeychain 凭证存储
    ├── DeviceHeartbeatService.swift ← 前台心跳（前台即发 + 60s 定时 + 后台单次尝试）
    ├── DeviceActivationView.swift   ← 激活页
    ├── DeviceStatusView.swift       ← 设备状态页（含 Dev 地址覆盖）
    ├── Info.plist                   ← 显式 plist：ATS + 音频注入权限描述
    └── Audrey from the Amazon.mp3
```

### 接口契约（2026-12-27 实测确认）

| 接口 | 方法 / 路径 | 认证 | 请求 | 响应 |
|---|---|---|---|---|
| 激活 | `POST /api/v1/devices/activate` | 无 | `{"code":"…","deviceIdentifier":"…","deviceModel":"…","osVersion":"…","appVersion":"…"}`（仅 code 必填，1–128 字符） | `{"deviceId":"…","deviceToken":"dt_…","deviceName":null,"group":null,"activatedAt":null}` |
| 设备信息 | `GET /api/v1/devices/me` | `Bearer dt_…` | — | `{"deviceId","deviceName","group","status","appVersion","authStatus","registeredAt","lastHeartbeatAt","online"}`（deviceId/status/authStatus 必填） |
| 心跳 | `POST /api/v1/devices/heartbeat` | `Bearer dt_…` | `{"deviceId":"…","appVersion":"…"}`（均可选） | `{"lastHeartbeatAt":null,"status":"active"}`（status 必填） |

错误信封（实测）：

```json
{"error":{"code":"UNAUTHORIZED","message":"设备凭证无效"}}
{"error":{"code":"INVALID_CODE","message":"注册码无效"}}
{"error":{"code":"VALIDATION_ERROR","message":"请求参数校验失败","details":[{"loc":["body","code"],"msg":"Field required","type":"missing"}]}}
```

| 状态码 | code | 含义 | App 行为 |
|---|---|---|---|
| 400 | `INVALID_CODE` | 注册码无效 | 激活页显示错误，保留输入 |
| 401 | `UNAUTHORIZED` | 缺凭证 / 凭证无效或被吊销 | 清 Keychain 凭证，回激活页 |
| 403 | `DEVICE_DISABLED` | 设备停用 | 停用态，停止后台请求（拨号不受影响） |
| 422 | `VALIDATION_ERROR` | 参数校验失败 | 激活页显示 details 第一条 |
| 200 + `status:"disabled"` | — | /me 或心跳返回停用 | 同上停用态 |

约定：

- **Dev 地址**：默认与正式发布同址 `https://link.lstart.cc`；局域网调试时在状态页「联调设置」覆盖为 Windows 主机地址（真机不能用 127.0.0.1），覆盖值仅 Dev 生效。
- **凭证**：只存 Keychain（`kSecClassGenericPassword` / `AfterFirstUnlock`）；UserDefaults 只存非敏感展示数据；日志只打方法/路径/状态码/耗时。
- **激活 code**：App 只去首尾空白，不改变大小写（后台原样匹配）。
- **超时 15s**：超时 = 结果不确定，激活页不自动重发。
- **ATS**：`NSAllowsArbitraryLoads` 允许联调 HTTP 明文；正式发布可收紧为域名例外。
- 管理侧接口（登录/分组/设备/注册码/审计）仅供后台管理使用，App 不接触。

### 状态机

```text
冷启动 → loading → 有凭证？─否→ activationRequired → 激活页
                      │是
                      └→ 拉 /me → active（正常）/ disabled（停用）/ 401 → 回激活页 / 连接异常 → active + 异常标记
激活成功 → active → 前台：立即心跳 + 每 60s 一次；进后台：单次尝试（不保证送达）
心跳失败 → 只记连接异常，不改拨号结果；401/403 → 升级状态
```

### 联调步骤

1. 后台管理侧创建注册码（`POST /api/v1/admin/reg-codes`，明文只返回一次）。
2. GitHub Actions 构建 → 签名安装 IPA → 首次启动进激活页 → 输入注册码。
3. 激活成功后进主界面，工具栏服务器图标进状态页：核对设备编号、分组、认证状态、心跳时间。
4. 无网络/恢复、后台禁用设备/恢复、吊销 token 后重进 App，逐项验证。

### 测试记录（阶段 6）

| 测试项 | 结果 | 备注 |
|---|---|---|
| 首次启动进入激活页 | 通过 / 失败 | |
| 激活成功并展示设备编号 | 通过 / 失败 | |
| App 重启后恢复设备状态 | 通过 / 失败 | |
| 获取设备信息 | 通过 / 失败 | |
| 前台心跳及状态更新时间 | 通过 / 失败 | 后台单次尝试不保证送达，属预期 |
| 无网络时错误提示与恢复 | 通过 / 失败 | 恢复用状态页「刷新设备信息」 |
| 现有拨号、接通观察和挂断观察 | 通过 / 失败 | |
| 现有通话音频测试 | 通过 / 失败 | |

## 云端构建

1. 把本目录内的全部文件上传到 GitHub 仓库根目录，包括隐藏的 .github 目录。
2. 打开仓库 Actions，选择 Build unsigned iPhone IPA，点击 Run workflow。
3. 构建结束后，在运行详情的 Artifacts 下载 CallProbe-unsigned，解压得到 IPA。
4. IPA 未签名，需要在 Windows 上用支持个人 Apple 账户签名的工具签名安装。第三方工具会处理账户凭据，请自行评估并使用独立测试账户。

工作流使用标准 macOS 托管运行器，费用取决于 GitHub 仓库类型和账户额度。运行前确认 GitHub Actions 用量政策。

## 真机测试

先在 iPhone 设置 → 辅助功能 → 音频与视觉 → 通话中添加音频中打开「允许 App 添加通话音频」。打开 App 后，拨打本人控制或获授权的测试号码。电话接通后，在 App 中请求权限、启用「允许 App 音频进入通话」，再按播放按钮。Apple 说明启用时 App 音频会在本机和通话对端播放。

通话音频权限由系统和用户控制。先接通电话再播放。结束后关闭 App 内开关。测试记录包括连接/结束状态和播放动作，不记录通话音频本身。

## 已知事项

- 未签名 IPA 无 Keychain access group，换 Team 重签会丢凭证回激活页（预期行为）。
- 心跳只在前台运行；进入后台只尝试一次，不保证送达，UI 不宣称后台心跳实时持续。
- 工程尚未经过实际 macOS 构建或 iPhone 真机测试。若 GitHub 工作流报编译错误，把错误日志发来即可修正。