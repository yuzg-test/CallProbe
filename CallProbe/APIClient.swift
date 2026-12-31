import Foundation

/// 极简 JSON 客户端，只服务于后台模块（激活 / 设备信息 / 心跳），
/// 不进入拨号与音频播放流程。
struct APIClient {
    var baseURL: URL = APIConfig.baseURL
    var timeout: TimeInterval = APIConfig.timeout

    enum Method: String { case get = "GET", post = "POST" }

    /// 发起请求。bearer 为设备凭证时附加 Authorization: Bearer 头。
    ///
    /// 日志约定：只记录方法、路径、状态码与耗时，不记录请求体与响应体，
    /// 避免注册码和凭证落入普通日志。
    func send<T: Decodable>(
        _ type: T.Type,
        method: Method,
        path: String,
        body: Encodable? = nil,
        bearer: String? = nil,
        query: [URLQueryItem] = []
    ) async throws -> T {
        var url = baseURL.appendingPathComponent(path)
        if !query.isEmpty, var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            comps.queryItems = query
            if let built = comps.url { url = built }
        }
        var request = URLRequest(url: url)
        request.httpMethod = method.rawValue
        request.timeoutInterval = timeout
        if let bearer, !bearer.isEmpty {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let start = Date()
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            log(method, path, status: "timeout", start: start)
            throw APIError.timeout
        } catch let error as URLError where error.code == .cancelled {
            log(method, path, status: "cancelled", start: start)
            throw APIError.cancelled
        } catch {
            log(method, path, status: "connection(\(error.localizedDescription))", start: start)
            throw APIError.connection
        }

        guard let http = response as? HTTPURLResponse else {
            log(method, path, status: "no-http", start: start)
            throw APIError.connection
        }

        guard (200..<300).contains(http.statusCode) else {
            log(method, path, status: String(http.statusCode), start: start)
            throw APIErrorParsing.parse(status: http.statusCode, data: data)
        }

        do {
            let value = try JSONDecoder().decode(T.self, from: data)
            log(method, path, status: String(http.statusCode), start: start)
            return value
        } catch {
            log(method, path, status: "decode-failed", start: start)
            throw APIError.decoding
        }
    }

    /// 脱敏日志：方法 + 路径 + 状态 + 毫秒。
    private func log(_ method: Method, _ path: String, status: String, start: Date) {
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        print("[API] \(method.rawValue) \(path) -> \(status) (\(ms) ms)")
    }
}