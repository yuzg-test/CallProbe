import Foundation

// MARK: - 设备外呼队列 DTO
//
// 契约（2026-12-27 线上实测）：
// - POST /api/v1/devices/call-tasks/next           Bearer dt_...，无请求体；返回 item 或 reason。
// - POST /api/v1/devices/call-tasks/{item_id}/result Bearer dt_...，body 见 DeviceResultRequest。
// - 错误信封统一 {"error":{"code","message"}}，由 APIErrorParsing 解析。
//
// 2026-12-28 扩展：
// - next 响应新增 config 字段（任务级配置）：dialIntervalSeconds / autoInjectAudio /
//   useShortcutDial / injectionMp3Name / injectionAudioSha256。后台未下发时 App 使用默认值。

/// 领取到的单个待拨号码。
struct DeviceTaskItem: Codable, Equatable {
    let id: Int
    let taskId: Int
    let taskName: String
    let phone: String
    let seq: Int
    let attempt: Int
    let leaseExpiresAt: String?
}

/// 通话结果枚举，rawValue 即后台接受的结果字符串。
enum DeviceCallResult: String {
    case connected
    case unanswered
    case failed
    case skipped

    var label: String {
        switch self {
        case .connected: return "已接通"
        case .unanswered: return "未接通"
        case .failed: return "失败"
        case .skipped: return "已跳过"
        }
    }
}

/// 后台下发的任务级配置（next 响应可选字段）。
struct DeviceTaskConfig: Codable {
    let dialIntervalSeconds: Double?
    let autoInjectAudio: Bool?
    let useShortcutDial: Bool?
    let injectionMp3Name: String?
    /// 音频库同名文件的 SHA-256（64 位小写 hex）。可选：旧后端缺省按 nil 处理。
    let injectionAudioSha256: String?

    var interval: Double { max(0, dialIntervalSeconds ?? 1.2) }
    var inject: Bool { autoInjectAudio ?? false }
    var shortcut: Bool { useShortcutDial ?? false }
}

/// POST /api/v1/devices/call-tasks/next 响应体。
/// 新版后台按任务 batchSize 一次返回多条（items）；旧版只返回 item，这里做兼容。
struct DeviceNextTaskResponse: Decodable {
    let item: DeviceTaskItem?
    let items: [DeviceTaskItem]?
    let reason: String?
    let config: DeviceTaskConfig?
    /// 当前任务号码总数（新版后台返回；旧版缺省 nil）
    let total: Int?

    /// 本次领取到的全部号码（优先 items，其次兼容旧版单条 item）。
    var claimedItems: [DeviceTaskItem] {
        if let items, !items.isEmpty { return items }
        if let item { return [item] }
        return []
    }

    /// 停止原因的中文说明。
    static func reasonLabel(_ reason: String?) -> String {
        switch reason {
        case "no_group": return "设备未分配分组，请先在管理后台把设备加入分组"
        case "device_offline": return "设备心跳离线，请稍后重试"
        case "no_task": return "分组内没有进行中的外呼任务"
        case "outside_call_window": return "当前不在任务允许的呼叫时段内"
        case "no_pending_numbers": return "任务已没有待拨号码（可能已完成或已暂停）"
        case nil: return "没有可领取的号码"
        default: return "没有可领取的号码（\(reason ?? "")）"
        }
    }
}

/// POST /api/v1/devices/call-tasks/{item_id}/result 请求体。
/// durationSeconds 0–14400；note ≤64 字符；startedAt 为 ISO 8601 UTC 字符串（可空）。
struct DeviceResultRequest: Encodable {
    let result: String
    let durationSeconds: Int
    let note: String?
    let startedAt: String?
}

/// POST /api/v1/devices/call-tasks/{item_id}/result 响应体。
struct DeviceResultResponse: Decodable {
    let ok: Bool
    let itemId: Int
    let status: String
    let requeued: Bool
    let taskStatus: String?
}

// MARK: - 外呼队列接口封装

struct DeviceCallTaskAPI {
    var client: APIClient = APIClient()

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    private func deviceToken() throws -> String {
        guard let token = DeviceKeychain.loadRecord()?.deviceToken, !token.isEmpty else {
            throw APIError.connection
        }
        return token
    }

    /// 领取下一个待拨号码。没有号码时 item 为 nil，reason 说明原因。
    func nextTask() async throws -> DeviceNextTaskResponse {
        try await client.send(
            DeviceNextTaskResponse.self,
            method: .post,
            path: "api/v1/devices/call-tasks/next",
            bearer: try deviceToken()
        )
    }

    /// 回传单个号码的通话结果。
    func report(
        itemId: Int,
        result: DeviceCallResult,
        durationSeconds: Int,
        note: String?,
        startedAt: Date?
    ) async throws -> DeviceResultResponse {
        let body = DeviceResultRequest(
            result: result.rawValue,
            durationSeconds: max(0, min(14400, durationSeconds)),
            note: note.map { String($0.prefix(64)) },
            startedAt: startedAt.map { Self.isoFormatter.string(from: $0) }
        )
        return try await client.send(
            DeviceResultResponse.self,
            method: .post,
            path: "api/v1/devices/call-tasks/\(itemId)/result",
            body: body,
            bearer: try deviceToken()
        )
    }
}

// MARK: - 设备短信队列 DTO（App 轮询发短信：claim → SendSMS 快捷指令 → result）

struct DeviceSmsItem: Decodable, Identifiable {
    let id: Int
    let phone: String
    let content: String
    let createdAt: String?
}

struct DeviceSmsClaimResponse: Decodable {
    let items: [DeviceSmsItem]
    let count: Int
}

struct DeviceSmsResultRequest: Encodable {
    let status: String
    let error: String?
}

struct DeviceSmsResultResponse: Decodable {
    let ok: Bool
    let id: Int
    let status: String
    let error: String?
}

struct DeviceSmsAPI {
    var client: APIClient = APIClient()

    private func deviceToken() throws -> String {
        guard let token = DeviceKeychain.loadRecord()?.deviceToken, !token.isEmpty else {
            throw APIError.connection
        }
        return token
    }

    /// 领取本设备待发短信（设备通道未启用时返回空列表）。
    func claim(limit: Int = 1) async throws -> DeviceSmsClaimResponse {
        try await client.send(
            DeviceSmsClaimResponse.self,
            method: .post,
            path: "api/v1/devices/sms/claim",
            bearer: try deviceToken(),
            query: [URLQueryItem(name: "limit", value: String(max(1, min(50, limit))))]
        )
    }

    func report(id: Int, status: String, error: String?) async throws -> DeviceSmsResultResponse {
        try await client.send(
            DeviceSmsResultResponse.self,
            method: .post,
            path: "api/v1/devices/sms/\(id)/result",
            body: DeviceSmsResultRequest(status: status, error: error),
            bearer: try deviceToken()
        )
    }
}

// MARK: - 快捷指令 DTO（后台发布的 Dial / SendSMS 等）

struct DeviceShortcutItem: Decodable, Identifiable, Equatable {
    let id: Int
    let name: String
    let title: String
    let description: String?
    let icloudUrl: String?
    let hasFile: Bool
    let fileName: String?
    let fileSize: Int
    let sha256: String?
    let version: Int
    let updatedAt: String?
}

struct DeviceShortcutListResponse: Decodable {
    let items: [DeviceShortcutItem]
    let total: Int
}

struct DeviceShortcutAPI {
    var client: APIClient = APIClient()

    private func deviceToken() throws -> String {
        guard let token = DeviceKeychain.loadRecord()?.deviceToken, !token.isEmpty else {
            throw APIError.connection
        }
        return token
    }

    func list() async throws -> [DeviceShortcutItem] {
        let resp: DeviceShortcutListResponse = try await client.send(
            DeviceShortcutListResponse.self,
            method: .get,
            path: "api/v1/devices/shortcuts",
            bearer: try deviceToken()
        )
        return resp.items
    }

    /// 下载 .shortcut 文件内容（设备 Token）。
    func downloadFile(id: Int) async throws -> Data {
        let url = APIConfig.baseURL.appendingPathComponent("api/v1/devices/shortcuts/\(id)/file")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = APIConfig.timeout
        request.setValue("Bearer \(try deviceToken())", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw APIError.connection
            }
            return data
        } catch let error as URLError where error.code == .timedOut {
            throw APIError.timeout
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.connection
        }
    }
}
