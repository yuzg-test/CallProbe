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

    /// 提交注册码。返回 nil 表示成功；否则返回可读错误，页面保留输入与错误提示。
    /// 调用方依赖 `busy` 防止重复提交（结果不确定时不自动重发，由用户决定）。
    @discardableResult
    func activate(code: String) async -> String? {
        busy = true
        lastActionError = nil
        defer { busy = false }
        do {
            let response = try await api.activate(code: code)
            guard let newRecord = response.record else {
                lastActionError = "激活响应缺少设备编号或凭证。"
                return lastActionError
            }
            DeviceKeychain.saveRecord(newRecord)
            record = newRecord
            persistDisplayData()
            lastUpdatedAt = Date()
            stage = .active
            return nil
        } catch let error as APIError {
            lastActionError = "\(error.title)：\(error.message)"
            return lastActionError
        } catch {
            lastActionError = error.localizedDescription
            return lastActionError
        }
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