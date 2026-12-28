import Foundation

/// 后台环境与地址配置。
///
/// 服务端文档：https://link.lstart.cc/docs（FastAPI，OpenAPI 3.1）。
///
/// - `.dev`：联调环境。默认与正式发布同址（link.lstart.cc），也可在「设备状态」页
///   覆盖为 Windows 主机局域网地址（iPhone 与 Windows 同一 Wi‑Fi，不能用 127.0.0.1）。
///   覆盖值持久化到 UserDefaults，仅 .dev 生效。
/// - `.release`：正式发布环境，HTTPS 地址。
///
/// Dev / Release 切换靠编译配置（App 用 Release 构建时自动使用 .release）。
/// 正式发布前检查 `current` 不会被 dev 覆盖值误带出去：
/// 发布配置下 dev 覆盖值不生效，状态页只在 .dev 显示覆盖入口。
enum APIConfig {
    enum Environment: String {
        case dev
        case release
    }

    /// 编译期默认环境：Debug 构建走联调，Release 构建走正式发布。
    static var defaultEnvironment: Environment {
        #if DEBUG
        return .dev
        #else
        return .release
        #endif
    }

    /// 正式发布基地址（HTTPS）。
    static var releaseBaseURL = URL(string: "https://link.lstart.cc")!

    /// 联调基地址默认值：与正式发布同址；局域网调试时在状态页覆盖。
    static var devBaseURL = URL(string: "https://link.lstart.cc")!

    private static let overrideKey = "api.devBaseURLOverride"

    static var environment: Environment {
        get { Environment(rawValue: UserDefaults.standard.string(forKey: "api.environment") ?? "") ?? defaultEnvironment }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "api.environment") }
    }

    /// 联调地址覆盖值（仅 .dev 环境生效），nil 表示使用 devBaseURL 默认值。
    static var devBaseURLOverride: URL? {
        get {
            guard let raw = UserDefaults.standard.string(forKey: overrideKey), !raw.isEmpty else { return nil }
            return URL(string: raw)
        }
        set {
            if let newValue { UserDefaults.standard.set(newValue.absoluteString, forKey: overrideKey) }
            else { UserDefaults.standard.removeObject(forKey: overrideKey) }
        }
    }

    /// 当前生效的基地址。
    static var baseURL: URL {
        switch environment {
        case .dev: return devBaseURLOverride ?? devBaseURL
        case .release: return releaseBaseURL
        }
    }

    /// 请求超时（秒）。联调与正式发布一致。
    static var timeout: TimeInterval { 15 }

    /// 前台心跳间隔（秒），阶段 5 联调时可临时调小。
    static var heartbeatInterval: TimeInterval { 60 }
}