import Foundation

/// 后台接口统一错误。
///
/// 错误响应体约定（已在 link.lstart.cc 实测确认）：
/// ```json
/// { "error": { "code": "UNAUTHORIZED", "message": "设备凭证无效" } }
/// { "error": { "code": "VALIDATION_ERROR", "message": "请求参数校验失败",
///              "details": [{ "loc": ["body","code"], "msg": "Field required", "type": "missing" }] } }
/// ```
/// 已见错误码：UNAUTHORIZED(401) / INVALID_CODE(400) / VALIDATION_ERROR(422)；
/// 403 DEVICE_DISABLED 与 409/410 类错误码以后台实现为准，App 按状态码 + code 兜底。
enum APIError: Error, Equatable {
    /// 服务器返回非 2xx，带状态码与错误体。
    case server(status: Int, code: String?, message: String?)
    /// 422 参数校验失败，额外带第一条 details 的可读描述。
    case validation(code: String?, message: String?, detail: String?)
    /// 无网络 / DNS 失败 / 连接被拒。
    case connection
    /// 请求被系统取消或中断（App 切后台/被挂起等），可重试。
    case cancelled
    /// 15 秒超时。
    case timeout
    /// 响应不是合法 JSON 或缺少字段。
    case decoding

    var title: String {
        switch self {
        case .server: return "服务器错误"
        case .validation: return "请求参数错误"
        case .connection: return "连接失败"
        case .cancelled: return "请求被中断"
        case .timeout: return "请求超时"
        case .decoding: return "响应解析失败"
        }
    }

    /// 面向用户的可读描述。
    var message: String {
        switch self {
        case .server(_, let code, let message):
            var text = "HTTP 错误"
            if let code { text += "（\(code)）" }
            if let message, !message.isEmpty { text += "：\(message)" }
            return text
        case .validation(_, let message, let detail):
            var text = "请求参数校验失败"
            if let message, !message.isEmpty { text += "：\(message)" }
            if let detail, !detail.isEmpty { text += "（\(detail)）" }
            return text
        case .connection: return "无法连接服务器，请检查网络与服务器地址。"
        case .cancelled: return "请求被系统中断（切到后台或被挂起），稍后自动重试。"
        case .timeout: return "服务器 \(Int(APIConfig.timeout)) 秒未响应。"
        case .decoding: return "服务器响应无法解析。"
        }
    }

    private var code: String? {
        switch self {
        case .server(_, let code, _): return code
        case .validation(let code, _, _): return code
        default: return nil
        }
    }

    /// 后台返回的错误码（如 INVALID_CODE / UNAUTHORIZED / DEVICE_DISABLED）；本地网络类错误为 nil。
    var errorCode: String? { code }

    /// 认证失效（token 不存在 / 被吊销），App 应停止后续后台请求并回激活页。
    var isAuthFailure: Bool {
        if case .server(401, _, _) = self { return true }
        if code == "UNAUTHORIZED" { return true }
        return false
    }

    /// 设备被停用。
    var isDeviceDisabled: Bool {
        if case .server(403, _, _) = self { return true }
        if code == "DEVICE_DISABLED" { return true }
        return false
    }
}

/// 解码错误响应体。details 为 FastAPI 校验错误的原始数组，取第一条做可读提示。
struct APIErrorResponse: Decodable {
    struct Body: Decodable {
        let code: String?
        let message: String?
        let details: [Detail]?
    }
    struct Detail: Decodable {
        let loc: [String]?
        let msg: String?
        let type: String?
    }
    let error: Body?
}

enum APIErrorParsing {
    /// 从 Data 中尽力解析出 APIError；解析失败时退化为只带状态码。
    static func parse(status: Int, data: Data) -> APIError {
        if let decoded = try? JSONDecoder().decode(APIErrorResponse.self, from: data),
           let error = decoded.error {
            if status == 422 {
                let detail = error.details?.first.map { first in
                    let field = first.loc?.last ?? "?"
                    return "\(field)：\(first.msg ?? first.type ?? "参数错误")"
                }
                return .validation(code: error.code, message: error.message, detail: detail)
            }
            return .server(status: status, code: error.code, message: error.message)
        }
        let body = String(data: data, encoding: .utf8)
        return .server(status: status,
                       code: nil,
                       message: body == nil || body!.isEmpty ? nil : String(body!.prefix(200)))
    }
}