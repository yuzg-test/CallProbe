import Foundation

// MARK: - 日期解析

/// 后台时间字段为字符串，格式未在 OpenAPI 中固定。
/// 常见为 "yyyy-MM-dd HH:mm:ss" 或 ISO 8601（带/不带时区），按顺序尝试解析。
enum ServerDates {
    static func parse(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        for formatter in isoFormatters {
            if let date = formatter.date(from: raw) { return date }
        }
        return plainFormatter.date(from: raw)
    }

    static func format(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private static let isoFormatters: [ISO8601DateFormatter] = {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        return [iso, isoPlain]
    }()

    private static let plainFormatter: DateFormatter = {
        let plain = DateFormatter()
        plain.dateFormat = "yyyy-MM-dd HH:mm:ss"
        plain.locale = Locale(identifier: "en_US_POSIX")
        plain.timeZone = TimeZone(secondsFromGMT: 0)
        return plain
    }()
}

// MARK: - 状态

/// 设备状态（后台 status 字段）。
enum DeviceStatus: String, Codable, Equatable {
    case active
    case disabled

    var label: String {
        switch self {
        case .active: return "已激活"
        case .disabled: return "已停用"
        }
    }

    static func from(_ raw: String?) -> DeviceStatus {
        raw?.lowercased() == "disabled" ? .disabled : .active
    }
}

// MARK: - 持久化记录

/// 激活成功后后台返回并持久化的设备信息（阶段 2 保存，阶段 3/4 展示）。
/// 整体以 JSON 编码存进 Keychain（见 DeviceStore.swift 的 DeviceKeychain）。
struct DeviceRecord: Codable, Equatable {
    let deviceId: String
    let deviceToken: String
    let deviceName: String?
    let group: String?
    let activatedAt: Date?

    init(deviceId: String, deviceToken: String, deviceName: String?, group: String?, activatedAt: Date?) {
        self.deviceId = deviceId
        self.deviceToken = deviceToken
        self.deviceName = deviceName
        self.group = group
        self.activatedAt = activatedAt
    }
}

// MARK: - 激活

/// POST /api/v1/devices/activate 请求体。
/// 后台只要求 code（1–128 字符）；其余字段为可选元数据（均有长度上限，App 侧不会超出）。
struct ActivationRequest: Encodable {
    let code: String
    let deviceIdentifier: String
    let deviceModel: String
    let osVersion: String
    let appVersion: String
}

/// POST /api/v1/devices/activate 响应体。
/// 必填 deviceId + deviceToken；deviceName / group / activatedAt 可空。
struct ActivationResponse: Decodable {
    let deviceId: String
    let deviceToken: String
    let deviceName: String?
    let group: String?
    let activatedAt: String?

    /// 转成可持久化的设备记录；编号或凭证为空视为响应不完整。
    var record: DeviceRecord? {
        guard !deviceId.isEmpty, !deviceToken.isEmpty else { return nil }
        return DeviceRecord(deviceId: deviceId,
                            deviceToken: deviceToken,
                            deviceName: deviceName,
                            group: group,
                            activatedAt: ServerDates.parse(activatedAt))
    }
}

// MARK: - 设备信息

/// GET /api/v1/devices/me 响应体（DeviceMeResponse）。
/// 必填 deviceId / status / authStatus；其余可空或带默认值。
struct DeviceInfoResponse: Decodable {
    let deviceId: String
    let deviceName: String?
    let group: String?
    let status: String?          // "active" / "disabled"
    let appVersion: String?
    let authStatus: String?      // "valid" / "revoked" 等，仅展示
    let registeredAt: String?
    let lastHeartbeatAt: String?
    let online: Bool?

    var deviceStatus: DeviceStatus { DeviceStatus.from(status) }

    var registeredAtDate: Date? { ServerDates.parse(registeredAt) }
    var lastHeartbeatAtDate: Date? { ServerDates.parse(lastHeartbeatAt) }

    /// 展示用：服务端最近心跳时间（优先解析后的本地化时间，其次原文）。
    var displayLastHeartbeat: String? {
        if let date = lastHeartbeatAtDate {
            return date.formatted(date: .abbreviated, time: .standard)
        }
        return lastHeartbeatAt
    }

    var authStatusLabel: String {
        switch authStatus?.lowercased() {
        case "valid": return "有效"
        case "revoked": return "已吊销"
        case nil: return "—"
        default: return authStatus ?? "—"
        }
    }
}

// MARK: - 心跳

/// POST /api/v1/devices/heartbeat 请求体。
/// 后台只要求 Bearer 凭证；deviceId / appVersion 均可选，App 仍附带便于后台排查。
struct HeartbeatRequest: Encodable {
    let deviceId: String
    let appVersion: String
}

/// POST /api/v1/devices/heartbeat 响应体。status 必填，lastHeartbeatAt 可空。
struct HeartbeatResponse: Decodable {
    let lastHeartbeatAt: String?
    let status: String?

    var deviceStatus: DeviceStatus { DeviceStatus.from(status) }
    var lastHeartbeatAtDate: Date? { ServerDates.parse(lastHeartbeatAt) }

    /// 展示用：解析后的本地化时间优先，其次原文。
    var displayText: String? {
        if let date = lastHeartbeatAtDate {
            return date.formatted(date: .abbreviated, time: .standard)
        }
        return lastHeartbeatAt
    }
}