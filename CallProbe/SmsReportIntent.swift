import Foundation
import AppIntents

// MARK: - 短信入站上报配置

enum SmsInboundConfig {
    /// 后台短信入站回调令牌（服务端 SMS_WEBHOOK_TOKEN）。
    /// 上报接口：POST {APIConfig.baseURL}/api/v1/sms/inbound，请求头 X-SMS-Token。
    /// 更换服务端令牌后需同步修改此处并重新打包。
    static let webhookToken = "r02vxZ6FDbA0fgeqnz6fZLC3Hj79BzpmFCLmNYXRT5Q"

    /// 上报请求超时（秒）：短超时，失败也不阻塞自动化。
    static let requestTimeout: TimeInterval = 12
}

// MARK: - 上报逻辑

/// 供 App Intent 使用的短信上报实现（不依赖 App 前台，不弹窗）。
/// deviceCode 取本机激活时后台分配并保存的设备编号（devices.device_code，如 IPHONE-001），
/// 注意不是 IDFV（deviceIdentifier）。
enum SmsInboundReporter {
    /// 读取本机设备编号：Keychain 激活记录里的 deviceId 即后台 device_code；回退展示缓存。
    static func deviceCode() -> String? {
        if let record = DeviceKeychain.loadRecord(), !record.deviceId.isEmpty {
            return record.deviceId
        }
        if let display = UserDefaults.standard.string(forKey: "device.displayId"), !display.isEmpty {
            return display
        }
        return nil
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    /// 直接 POST 线上/当前配置的入站接口；任何失败都转成可读字符串返回，不抛出、不阻塞。
    /// receivedAt 为手机侧收到短信的时间（可选；不传时后台按服务器入库时间排序）。
    static func report(phone: String, content: String, receivedAt: Date? = nil) async -> String {
        let trimmedPhone = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPhone.isEmpty else { return "上报失败：号码为空" }
        guard !trimmedContent.isEmpty else { return "上报失败：正文为空" }
        guard let code = deviceCode() else { return "上报失败：设备未激活" }

        var request = URLRequest(url: APIConfig.baseURL.appendingPathComponent("api/v1/sms/inbound"))
        request.httpMethod = "POST"
        request.timeoutInterval = SmsInboundConfig.requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(SmsInboundConfig.webhookToken, forHTTPHeaderField: "X-SMS-Token")
        var body: [String: String] = [
            "phone": trimmedPhone,
            "content": String(trimmedContent.prefix(1000)),
            "deviceCode": code,
        ]
        if let receivedAt {
            body["receivedAt"] = isoFormatter.string(from: receivedAt)
        }
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else {
            return "上报失败：请求体生成失败"
        }
        request.httpBody = payload

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = SmsInboundConfig.requestTimeout
        configuration.timeoutIntervalForResource = SmsInboundConfig.requestTimeout + 3
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return "上报失败：无响应" }
            let text = String(data: data, encoding: .utf8) ?? ""
            if (200..<300).contains(http.statusCode) {
                return text.isEmpty ? "上报成功" : text
            }
            return "上报失败（HTTP \(http.statusCode)）：\(text.prefix(200))"
        } catch {
            return "上报失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - App Intent「短信上报」

/// 在系统「快捷指令」中可搜索到的动作：短信上报（显示名「短信上报」）。
/// 参数：号码、正文、收到时间（均可接入快捷指令变量，收到时间可空）。执行时自动读取本机 deviceCode 一并上报。
struct ReportSMSIntent: AppIntent {
    static var title: LocalizedStringResource = "短信上报"
    static var description = IntentDescription("把收到的短信上报到后台（自动携带本机设备编号）。")
    static var openAppWhenRun: Bool = false

    // 可选类型：系统不会在自动化运行时弹窗索要参数；
    // 若值缺失则在 perform 里返回「上报失败：…」，不阻塞自动化。
    @Parameter(title: "号码")
    var phone: String?

    @Parameter(title: "正文")
    var content: String?

    // 可选：手机收到短信的时间（快捷指令里接「当前日期」变量）；用于会话内按收到时间排序
    @Parameter(title: "收到时间")
    var receivedAt: Date?

    static var parameterSummary: some ParameterSummary {
        Summary("上报短信 \(\.$phone) \(\.$content) 收到时间 \(\.$receivedAt)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let result = await SmsInboundReporter.report(
            phone: phone ?? "",
            content: content ?? "",
            receivedAt: receivedAt
        )
        return .result(value: result)
    }
}

// MARK: - App Intent「获取设备编号」（兜底）

/// 返回本机激活后后台分配的设备编号（String，如 IPHONE-001）。
struct GetDeviceCodeIntent: AppIntent {
    static var title: LocalizedStringResource = "获取设备编号"
    static var description = IntentDescription("返回本机激活后后台分配的设备编号（如 IPHONE-001）。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let code = SmsInboundReporter.deviceCode() ?? ""
        return .result(value: code)
    }
}

// MARK: - App Intent「获取挂断等待秒数」（Dial 快捷指令用）

/// 请求后台 `GET /api/v1/devices/call-tasks/hangup-delay`，取本机当前任务的自动挂断等待秒数。
/// - 任务未开启注入音频 / 没有在拨的任务：后台返回 0（不挂断）。
/// - 未激活：返回 0；请求失败：按兜底 30.5 秒（27.5 + 3），保证仍会尝试断网挂断。
enum HangupDelayFetcher {
    static let fallbackSeconds: Double = 30.5

    static func fetch() async -> Double {
        guard let code = SmsInboundReporter.deviceCode() else { return 0 }
        var components = URLComponents(
            url: APIConfig.baseURL.appendingPathComponent("api/v1/devices/call-tasks/hangup-delay"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [URLQueryItem(name: "deviceCode", value: code)]
        guard let url = components?.url else { return fallbackSeconds }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = SmsInboundConfig.requestTimeout
        request.setValue(SmsInboundConfig.webhookToken, forHTTPHeaderField: "X-SMS-Token")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = SmsInboundConfig.requestTimeout
        configuration.timeoutIntervalForResource = SmsInboundConfig.requestTimeout + 3
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let delay = object["delaySeconds"] as? NSNumber else {
                return fallbackSeconds
            }
            return max(0, delay.doubleValue)
        } catch {
            return fallbackSeconds
        }
    }
}

/// 在系统「快捷指令」中可搜索到的动作：获取挂断等待秒数（输出数字，供「等待」动作使用）。
/// 内置本机设备编号与令牌，Dial 快捷指令里无需再拼 URL / 取词典值。
struct GetHangupDelayIntent: AppIntent {
    static var title: LocalizedStringResource = "获取挂断等待秒数"
    static var description = IntentDescription("返回本机当前任务的自动挂断等待秒数（音频时长 + 3 秒；任务未开启注入音频时为 0）。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ReturnsValue<Double> {
        let delay = await HangupDelayFetcher.fetch()
        return .result(value: delay)
    }
}

// MARK: - 快捷指令动作注册

struct CallProbeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ReportSMSIntent(),
            phrases: [
                "用\(.applicationName)上报短信",
                "让\(.applicationName)短信上报",
            ],
            shortTitle: "短信上报",
            systemImageName: "message.badge"
        )
        AppShortcut(
            intent: GetDeviceCodeIntent(),
            phrases: [
                "用\(.applicationName)获取设备编号",
            ],
            shortTitle: "获取设备编号",
            systemImageName: "iphone"
        )
        AppShortcut(
            intent: GetHangupDelayIntent(),
            phrases: [
                "用\(.applicationName)获取挂断等待秒数",
            ],
            shortTitle: "获取挂断等待秒数",
            systemImageName: "timer"
        )
    }

    static var shortcutTileColor: ShortcutTileColor { .blue }
}
