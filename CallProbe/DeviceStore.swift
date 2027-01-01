import Foundation
import Security

// MARK: - 凭证存储

/// 设备凭证（deviceId + deviceToken）的 Keychain 存取。
///
/// 安全约定（阶段 2）：
/// - 凭证只存 Keychain（kSecClassGenericPassword, kSecAttrAccessibleAfterFirstUnlock），不进 UserDefaults、不进日志。
/// - UserDefaults 只存非敏感展示数据（设备编号、名称、分组、最近心跳时间）。
/// - 未设置 kSecAttrAccessGroup：依赖签名一致性；换 Team 重签后旧凭证读不出来，
///   App 回到激活页重新激活，这是预期行为。凭证相关实现按组织安全规范审查。
enum DeviceKeychain {
    private static let service = "org.example.callprobe.device"
    private static let account = "device-record"

    static func saveRecord(_ record: DeviceRecord) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func loadRecord() -> DeviceRecord? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(DeviceRecord.self, from: data)
    }

    static func deleteRecord() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - App 后台状态机

/// App 启动状态：
/// - `.loading`：冷启动，正在判定（读凭证 / 拉设备信息）
/// - `.activationRequired`：无凭证或凭证被后台判定失效 → 激活页
/// - `.active`：已激活且凭证有效
/// - `.disabled`：后台确认设备停用 → 状态页展示停用，停止后台请求
enum AppStageState: Equatable {
    case loading
    case activationRequired
    case active
    case disabled
}

/// 后台模块的单一状态源。DeviceStore 只管后台，不接触拨号与音频。
@MainActor
final class DeviceStore: ObservableObject {
    @Published private(set) var stage: AppStageState = .loading
    @Published private(set) var record: DeviceRecord?
    @Published private(set) var info: DeviceInfoResponse?

    /// 最近一次成功心跳时间（优先取服务端返回值，回退本地时间；持久化跨启动可展示）。
    @Published private(set) var lastHeartbeatAt: Date?
    /// 服务端返回的最近心跳原文（/me 或心跳响应，未解析成功时直接展示字符串）。
    @Published private(set) var serverHeartbeatText: String?
    /// 最近一次后台请求的连接异常（仅展示，不影响拨号 / 音频 / 状态页本身）。
    @Published private(set) var lastHeartbeatError: APIError?
    /// 最近一次任意后台请求完成时间，状态页展示「最近更新时间」。
    @Published private(set) var lastUpdatedAt: Date?
    /// 激活 / 手动刷新的忙碌标记与错误。
    @Published private(set) var busy = false
    @Published var lastActionError: String?
    /// 最近一次激活失败的结构化信息（错误码 + 文案 + 下一步）；成功后清空。
    @Published private(set) var activationFailure: ActivationFailure?

    private let api: DeviceAPI
    let heartbeat: DeviceHeartbeatService

    private static let lastHeartbeatKey = "device.lastHeartbeatAt"

    init(api: DeviceAPI = DeviceAPI()) {
        self.api = api
        self.heartbeat = DeviceHeartbeatService(api: api)
        self.heartbeat.onResult = { [weak self] result in
            Task { @MainActor [weak self] in self?.applyHeartbeat(result) }
        }
    }

    // MARK: - 启动状态判定（阶段 3）

    /// App 启动时调用一次：有凭证 → 拉设备信息定状态；无凭证 → 激活页。
    func bootstrap() async {
        guard stage == .loading else { return }
        if let stored = DeviceKeychain.loadRecord() {
            record = stored
            restoreLastHeartbeat()
            await refreshDeviceInfo(silent: true)
            // scenePhase 可能在 bootstrap 完成前就已 .active，这里补启心跳。
            if stage == .active { heartbeat.start() }
        } else {
            stage = .activationRequired
        }
    }

    // MARK: - 激活（阶段 2）

    /// 激活失败的展示信息：错误码（后台返回码，本地错误为 nil）、标题、可读文案与下一步建议。
    struct ActivationFailure: Equatable {
        let code: String?
        let title: String
        let message: String
        let nextStep: String
    }

    /// 提交注册码。返回 nil 表示成功；否则返回结构化失败信息，页面保留输入与错误提示。
    /// 调用方依赖 `busy` 防止重复提交（结果不确定时不自动重发，由用户决定）。
    @discardableResult
    func activate(code: String) async -> ActivationFailure? {
        busy = true
        lastActionError = nil
        activationFailure = nil
        defer { busy = false }
        do {
            let response = try await api.activate(code: code)
            guard let newRecord = response.record else {
                let failure = ActivationFailure(
                    code: nil,
                    title: "激活响应异常",
                    message: "激活响应缺少设备编号或凭证。",
                    nextStep: "稍后重试；仍失败请联系管理员确认设备是否已创建。"
                )
                activationFailure = failure
                lastActionError = "\(failure.title)：\(failure.message)"
                return failure
            }
            DeviceKeychain.saveRecord(newRecord)
            record = newRecord
            persistDisplayData()
            lastUpdatedAt = Date()
            stage = .active
            return nil
        } catch let error as APIError {
            let failure = Self.activationFailure(from: error)
            activationFailure = failure
            lastActionError = "\(failure.title)：\(failure.message)"
            return failure
        } catch {
            let failure = ActivationFailure(
                code: nil,
                title: "激活失败",
                message: error.localizedDescription,
                nextStep: "稍后重试；仍失败请联系管理员。"
            )
            activationFailure = failure
            lastActionError = "\(failure.title)：\(failure.message)"
            return failure
        }
    }

    /// 按错误类型映射错误码与「下一步」提示（超时、无效注册码等使用后台实际返回文案）。
    private static func activationFailure(from error: APIError) -> ActivationFailure {
        var code = error.errorCode
        var message = error.message
        let nextStep: String
        switch error {
        case .server(let status, let serverCode, let serverMessage):
            if let serverMessage, !serverMessage.isEmpty {
                message = serverMessage
            } else {
                message = "服务器返回错误（HTTP \(status)）"
            }
            if serverCode == "INVALID_CODE" || serverCode == "CODE_INVALID" || serverCode == "REG_CODE_INVALID" || status == 400 {
                nextStep = "核对注册码是否完整，或联系管理员获取新的注册码。"
            } else if serverCode == "DEVICE_DISABLED" || status == 403 {
                nextStep = "联系管理员在后台启用该设备后再试。"
            } else if status == 429 {
                nextStep = "操作过于频繁，请稍等几分钟后重试。"
            } else if status >= 500 {
                nextStep = "服务器暂时异常，稍后重试；仍失败请联系管理员。"
            } else {
                nextStep = "稍后重试；仍失败请联系管理员。"
            }
        case .validation(let vCode, let vMessage, let detail):
            code = vCode
            if let vMessage, !vMessage.isEmpty { message = vMessage }
            if let detail, !detail.isEmpty { message += "（\(detail)）" }
            nextStep = "检查注册码格式（CALL-XXXX-XXXX）后重试。"
        case .connection:
            nextStep = "检查网络连接后重试。"
        case .timeout:
            nextStep = "网络较慢或服务器未响应，稍后重试。"
        case .cancelled:
            nextStep = "请求被系统中断，请重试。"
        case .decoding:
            nextStep = "稍后重试；仍失败请联系管理员。"
        }
        return ActivationFailure(code: code, title: error.title, message: message, nextStep: nextStep)
    }

    // MARK: - 设备信息（阶段 3/4）

    /// 拉取设备信息。silent = 启动自动刷新；false = 用户手动刷新。
    /// 401 → 凭证失效，清凭证回激活页；403 → 设备停用；连接异常只记 lastHeartbeatError。
    func refreshDeviceInfo(silent: Bool = false) async {
        guard record != nil else { return }
        if !silent { busy = true }
        defer { if !silent { busy = false } }
        do {
            let info = try await api.fetchDeviceInfo()
            self.info = info
            lastUpdatedAt = Date()
            lastHeartbeatError = nil
            lastActionError = nil
            if let date = info.lastHeartbeatAtDate {
                lastHeartbeatAt = date
                persistLastHeartbeat()
            }
            serverHeartbeatText = info.displayLastHeartbeat
            switch info.deviceStatus {
            case .disabled:
                stage = .disabled
            case .active:
                if stage != .active { stage = .active }
            }
        } catch let error as APIError {
            lastUpdatedAt = Date()
            if !silent { lastActionError = "\(error.title)：\(error.message)" }
            if error.isAuthFailure || error.isDeviceDisabled {
                applyTerminalAuthState(error)
            } else if silent {
                lastHeartbeatError = error
            }
        } catch {
            lastUpdatedAt = Date()
            if !silent { lastActionError = error.localizedDescription } else { lastHeartbeatError = .connection }
        }
    }

    /// 401/403 统一落地：停用保留凭证展示状态；失效清凭证回激活页。
    private func applyTerminalAuthState(_ error: APIError) {
        if error.isDeviceDisabled {
            stage = .disabled
        } else {
            DeviceKeychain.deleteRecord()
            record = nil
            info = nil
            stage = .activationRequired
        }
    }

    // MARK: - 心跳结果（阶段 5）

    private func applyHeartbeat(_ result: Result<HeartbeatResponse, APIError>) {
        lastUpdatedAt = Date()
        switch result {
        case .success(let response):
            lastHeartbeatError = nil
            // 优先使用服务端时间；解析失败时保留原文展示，兜底本地时间。
            if let date = response.lastHeartbeatAtDate {
                lastHeartbeatAt = date
                persistLastHeartbeat()
            } else if response.lastHeartbeatAt == nil {
                lastHeartbeatAt = Date()
                persistLastHeartbeat()
            }
            serverHeartbeatText = response.displayText
            if response.deviceStatus == .disabled { stage = .disabled }
        case .failure(let error):
            // 心跳失败只记连接异常，不改变拨号结果；401/403 才升级状态。
            lastHeartbeatError = error
            if error.isAuthFailure || error.isDeviceDisabled {
                applyTerminalAuthState(error)
            }
        }
    }

    // MARK: - 前台 / 后台生命周期（阶段 5）

    func sceneDidBecomeActive() {
        guard stage == .active else { return }
        heartbeat.start()
    }

    func sceneDidResignActive(background: Bool) {
        heartbeat.stop(background: background)
    }

    /// 状态页手动重试：无网络恢复后用。
    func retry() async {
        await refreshDeviceInfo()
        if stage == .active { heartbeat.start() }
    }

    // MARK: - 展示辅助

    /// 状态页「最近心跳」展示值：服务端原文优先，其次本地解析时间，再次持久化值。
    var displayHeartbeat: String {
        if let text = serverHeartbeatText { return text }
        if let date = lastHeartbeatAt { return date.formatted(date: .abbreviated, time: .standard) }
        return "暂无"
    }

    var connectionLabel: String {
        if lastHeartbeatError != nil { return "连接异常" }
        if lastHeartbeatAt != nil { return "已连接" }
        return "未确认"
    }

    var authLabel: String {
        switch stage {
        case .loading: return "判定中"
        case .activationRequired: return "未激活 / 已失效"
        case .active: return info?.authStatusLabel ?? "有效"
        case .disabled: return "设备停用"
        }
    }

    /// 状态页顶部汇总文案。
    var stateSummary: String {
        switch stage {
        case .loading: return "正在判定设备状态…"
        case .activationRequired: return "需要激活"
        case .active:
            return lastHeartbeatError == nil ? "已激活，连接正常" : "已激活，\(lastHeartbeatError?.title ?? "连接异常")"
        case .disabled: return "设备已被停用"
        }
    }

    // MARK: - 非敏感持久化

    private func persistLastHeartbeat() {
        UserDefaults.standard.set(lastHeartbeatAt?.timeIntervalSince1970, forKey: Self.lastHeartbeatKey)
    }

    private func restoreLastHeartbeat() {
        let ts = UserDefaults.standard.double(forKey: Self.lastHeartbeatKey)
        lastHeartbeatAt = ts > 0 ? Date(timeIntervalSince1970: ts) : nil
    }

    private func persistDisplayData() {
        guard let record else { return }
        let defaults = UserDefaults.standard
        defaults.set(record.deviceId, forKey: "device.displayId")
        defaults.set(record.deviceName ?? "", forKey: "device.displayName")
        defaults.set(record.group ?? "", forKey: "device.displayGroup")
    }
}