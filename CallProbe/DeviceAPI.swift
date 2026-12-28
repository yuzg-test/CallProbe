import Foundation
import UIKit

/// 三个后台接口的封装：激活、设备信息、心跳。
///
/// 契约（https://link.lstart.cc/docs，2026-12-27 实测确认）：
/// - POST /api/v1/devices/activate   Bearer 不需要；body.code 必填（1–128 字符，后台原样匹配）。
/// - GET  /api/v1/devices/me         Bearer dt_...；返回 deviceId/status/authStatus 等。
/// - POST /api/v1/devices/heartbeat  Bearer dt_...；body 可空，App 附带 deviceId/appVersion 便于排查。
/// 错误统一为 {"error":{"code","message"}}，422 另带 details 数组。
struct DeviceAPI {
    var client: APIClient = APIClient()

    private var bearer: String? {
        DeviceKeychain.loadRecord()?.deviceToken
    }

    // MARK: - 设备信息 / 心跳（需要 Bearer 凭证）

    /// GET /api/v1/devices/me
    func fetchDeviceInfo() async throws -> DeviceInfoResponse {
        try await client.send(DeviceInfoResponse.self, method: .get, path: "api/v1/devices/me", bearer: bearer)
    }

    /// POST /api/v1/devices/heartbeat
    func sendHeartbeat() async throws -> HeartbeatResponse {
        guard let record = DeviceKeychain.loadRecord() else { throw APIError.connection }
        let body = HeartbeatRequest(deviceId: record.deviceId, appVersion: Self.appVersion)
        return try await client.send(HeartbeatResponse.self,
                                     method: .post,
                                     path: "api/v1/devices/heartbeat",
                                     body: body,
                                     bearer: record.deviceToken)
    }

    // MARK: - 激活

    /// POST /api/v1/devices/activate
    /// code 只做首尾去空白，不改变大小写（后台原样匹配，避免误判）。
    func activate(code: String) async throws -> ActivationResponse {
        let body = ActivationRequest(
            code: code.trimmingCharacters(in: .whitespacesAndNewlines),
            deviceIdentifier: Self.deviceIdentifier,
            deviceModel: Self.deviceModel,
            osVersion: Self.osVersion,
            appVersion: Self.appVersion
        )
        return try await client.send(ActivationResponse.self, method: .post, path: "api/v1/devices/activate", body: body)
    }

    // MARK: - 设备元数据

    /// 稳定设备标识：优先 identifierForVendor，取不到时退回持久化随机 UUID。
    /// 不含凭证，可安全用于日志与界面。
    static var deviceIdentifier: String {
        if let idfv = UIDevice.current.identifierForVendor?.uuidString {
            return idfv
        }
        let key = "device.fallbackIdentifier"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: key)
        return fresh
    }

    /// 机型描述，如 "iPhone"（UIDevice.model；12 mini 也返回 "iPhone"）。
    static var deviceModel: String {
        let model = UIDevice.current.model
        return model.isEmpty ? "iPhone" : model
    }

    static var osVersion: String { UIDevice.current.systemVersion }

    /// "1.0.0 (1)" 形式，满足后台 appVersion 字段 32 字符上限。
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }
}