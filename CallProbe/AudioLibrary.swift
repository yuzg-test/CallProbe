import Foundation
import CryptoKit
import AVFoundation

/// 任务注入音频的本地缓存与下载（App 侧）。
///
/// 后台任务配置下发 `injectionMp3Name` 与可选的 `injectionAudioSha256`：
/// - 缓存目录：`Application Support/InjectedAudios/`（按文件名存放）。
/// - 下载接口：`GET {APIConfig.baseURL}/api/v1/devices/audios/{name}`，需带设备 Token。
/// - 本地缓存命中条件：文件存在且（未给 sha256 或本地内容 SHA-256 与之一致）。
/// - 同名并发请求复用同一个下载任务，避免队列连拨时重复下载。
final class AudioLibrary {
    static let shared = AudioLibrary()

    private let cacheDirectory: URL
    private let stateQueue = DispatchQueue(label: "org.example.callprobe.audiolibrary")
    private var inflight: [String: Task<URL?, Never>] = [:]

    private init() {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        cacheDirectory = base.appendingPathComponent("InjectedAudios", isDirectory: true)
        try? fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    // MARK: - 本地缓存

    /// 返回已缓存的本地文件 URL；未缓存、文件为空或 sha256 不一致时返回 nil。
    func cachedURL(name: String, sha256: String?) -> URL? {
        guard let cleaned = safeName(name) else { return nil }
        let url = localURL(for: cleaned)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        if let expected = normalizedSHA(sha256), Self.sha256Hex(data) != expected { return nil }
        return url
    }

    /// 确保音频已缓存且为最新版本：命中直接返回本地 URL，否则下载。
    /// 任何失败（非法文件名、无凭证、网络错误、非 200、空内容、sha 不一致）都返回 nil，不抛错。
    func ensure(name: String, sha256: String?) async -> URL? {
        guard let cleaned = safeName(name) else { return nil }
        if let hit = cachedURL(name: cleaned, sha256: sha256) { return hit }

        let task: Task<URL?, Never> = stateQueue.sync { () -> Task<URL?, Never> in
            if let running = inflight[cleaned] { return running }
            let created = Task<URL?, Never> { [weak self] in
                guard let self else { return nil }
                let result = await self.download(name: cleaned, sha256: sha256)
                self.stateQueue.async { self.inflight[cleaned] = nil }
                return result
            }
            inflight[cleaned] = created
            return created
        }
        return await task.value
    }

    // MARK: - 下载

    private func download(name: String, sha256: String?) async -> URL? {
        guard let token = DeviceKeychain.loadRecord()?.deviceToken, !token.isEmpty else {
            print("[AudioLibrary] 无设备凭证，跳过下载：\(name)")
            return nil
        }
        guard let url = Self.audioURL(name: name) else {
            print("[AudioLibrary] 下载地址无效：\(name)")
            return nil
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                print("[AudioLibrary] 无 HTTP 响应：\(name)")
                return nil
            }
            guard http.statusCode == 200 else {
                print("[AudioLibrary] 下载失败 \(name)：HTTP \(http.statusCode)")
                return nil
            }
            guard !data.isEmpty else {
                print("[AudioLibrary] 下载内容为空：\(name)")
                return nil
            }
            if let expected = normalizedSHA(sha256), Self.sha256Hex(data) != expected {
                print("[AudioLibrary] sha256 不一致，丢弃：\(name)")
                return nil
            }
            let destination = localURL(for: name)
            try data.write(to: destination, options: .atomic)
            print("[AudioLibrary] 已缓存：\(name)（\(data.count) 字节）")
            return destination
        } catch {
            print("[AudioLibrary] 下载异常 \(name)：\(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - 音频时长（供快捷指令自动挂断计算等待秒数）

    /// 读取本地音频文件时长（秒）；失败返回 nil。
    static func durationSeconds(of url: URL) async -> Double? {
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration)
            let seconds = CMTimeGetSeconds(duration)
            guard seconds.isFinite, seconds > 0.1 else { return nil }
            return seconds
        } catch {
            return nil
        }
    }

    /// 把音频时长上报给后台（POST /api/v1/devices/audios/{name}/duration，设备 Token）。
    /// 失败静默忽略（下次准备音频时会再报），不阻塞拨号。
    func reportDuration(name: String, durationSeconds: Double) async {
        guard let token = DeviceKeychain.loadRecord()?.deviceToken, !token.isEmpty else { return }
        guard let base = Self.audioURL(name: name)?.appendingPathComponent("duration") else { return }
        var request = URLRequest(url: base)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["durationSeconds": durationSeconds])
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                print("[AudioLibrary] 上报音频时长失败 \(name)：HTTP \(http.statusCode)")
            }
        } catch {
            print("[AudioLibrary] 上报音频时长异常 \(name)：\(error.localizedDescription)")
        }
    }

    // MARK: - 辅助

    /// 清洗并校验文件名（后台已校验，这里再兜底一层）：空、过长、含路径分隔符或 `..`、含控制字符均拒绝。
    private func safeName(_ name: String) -> String? {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 128 else { return nil }
        guard !cleaned.contains("/"), !cleaned.contains("\\"), !cleaned.contains("..") else { return nil }
        guard cleaned.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return cleaned
    }

    private func localURL(for name: String) -> URL {
        cacheDirectory.appendingPathComponent(name)
    }

    private func normalizedSHA(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.isEmpty ? nil : value
    }

    /// 下载地址：对文件名做路径段编码（中文、空格等），保留 `/api/v1/devices/audios/` 前缀。
    private static let pathSegmentAllowed: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove(charactersIn: "/?#%")
        return set
    }()

    private static func audioURL(name: String) -> URL? {
        guard let encoded = name.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) else { return nil }
        let base = APIConfig.baseURL.absoluteString
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        return URL(string: trimmed + "/api/v1/devices/audios/" + encoded)
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
