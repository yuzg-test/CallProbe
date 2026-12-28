import Foundation
import UIKit
import CallKit
import AVFoundation
import AVAudioApplication
import Combine

// MARK: - 队列状态

/// 外呼队列阶段
enum CallPhase: Equatable {
    case idle
    case requesting          // 领取中
    case waitingDial         // 已领取，准备拨号
    case dialing             // 拨号中，等系统确认
    case inCall              // 通话中
    case reporting           // 回传结果中
    case cooling             // 间隔等待
    case stopped             // 已停止
}

// MARK: - 外呼队列 Store

/// 自动外呼队列。
///
/// 流程：领取号码 → 调起系统拨号（tel: 或快捷指令）→ CXCallObserver 跟踪 →
/// 接通时自动注入音频 → 挂断 → 回传结果 → 间隔 dialIntervalSeconds → 下一个。
///
/// 配置由后台 /call-tasks/next 响应下发（dialIntervalSeconds / autoInjectAudio /
/// useShortcutDial / injectionMp3Name / injectionAudioSha256），App 侧只读不写。
/// 注入音频：任务指定了音频库文件名时，拨号前下载/校验本地缓存，接通后播放该文件；
/// 未指定时播放内置音频；指定了但未就绪则本通跳过注入（不播内置），拨号与回传不受影响。
@MainActor
final class CallTaskStore: ObservableObject {
    @Published private(set) var phase: CallPhase = .idle
    @Published private(set) var currentItem: DeviceTaskItem?
    @Published private(set) var lastEvent: String = "就绪"
    @Published private(set) var lastError: String?

    // 后台下发的配置
    @Published private(set) var dialIntervalSeconds: Double = 1.2
    @Published private(set) var autoInjectAudio: Bool = false
    @Published private(set) var useShortcutDial: Bool = false
    @Published private(set) var injectionMp3Name: String?
    @Published private(set) var injectionAudioSha256: String?
    /// 注入音频准备状态：default（未指定，用内置）/ downloading / ready / failed
    @Published private(set) var audioStatus: String = "default"

    // 本次会话统计
    private(set) var dialed: Int = 0
    private(set) var connected: Int = 0
    private(set) var unanswered: Int = 0
    private(set) var failed: Int = 0
    private(set) var skipped: Int = 0

    // 事件日志（最多 50 条）
    private(set) var logs: [String] = []

    private let api = DeviceCallTaskAPI()
    private let injector = AudioInjector.shared
    private var callObserver: CXCallObserver?
    private var observerDelegate: CallObserverDelegate?

    private var runTask: Task<Void, Never>?
    private var isRunning: Bool = false

    // 参数
    private let maxReportRetries = 3
    private let maxCallDuration: TimeInterval = 600
    private let trackInterval: TimeInterval = 0.3
    private let dialConfirmTimeout: TimeInterval = 75

    private var injectedThisCall = false

    init() {}

    // MARK: - 对外状态

    var isRunning: Bool { isRunning }

    var counts: (dialed: Int, connected: Int, unanswered: Int, failed: Int, skipped: Int, connectRate: Double) {
        let total = dialed
        let rate = total > 0 ? Double(connected) / Double(total) * 100 : 0
        return (dialed, connected, unanswered, failed, skipped, rate)
    }

    var statusLine: String {
        switch phase {
        case .idle: return "就绪"
        case .requesting: return "领取中…"
        case .waitingDial: return "等待拨号"
        case .dialing: return "拨号中…"
        case .inCall: return "通话中"
        case .reporting: return "回传中…"
        case .cooling: return "间隔 " + String(format: "%.1f", dialIntervalSeconds) + "s"
        case .stopped: return lastEvent
        }
    }

    // MARK: - 控制

    func start() {
        guard !isRunning else { return }
        isRunning = true
        lastError = nil
        addLog("开始自动外呼")
        runTask = Task { await runLoop() }
    }

    func stop() {
        guard isRunning else { return }
        addLog("手动停止")
        runTask?.cancel()
        runTask = nil
        isRunning = false
        phase = .stopped
        currentItem = nil
        audioStatus = "default"
    }

    // MARK: - 主循环

    private func runLoop() async {
        phase = .requesting
        defer {
            if !isRunning { audioStatus = "default" }
        }

        while !Task.isCancelled {
            // 1. 领取
            let response: DeviceNextTaskResponse
            do {
                response = try await api.nextTask()
            } catch {
                lastError = error.localizedDescription
                addLog("领取失败：\(error.localizedDescription)")
                phase = .stopped
                isRunning = false
                return
            }

            guard let item = response.item else {
                let reason = response.reason ?? "unknown"
                let label = DeviceNextTaskResponse.reasonLabel(reason)
                lastEvent = "队列停止：\(label)"
                phase = .stopped
                isRunning = false
                addLog("队列停止：\(label)")
                return
            }

            // 2. 更新配置（后台下发，覆盖默认值）
            if let cfg = response.config {
                dialIntervalSeconds = cfg.interval
                autoInjectAudio = cfg.inject
                useShortcutDial = cfg.shortcut
                injectionMp3Name = cfg.injectionMp3Name
                injectionAudioSha256 = cfg.injectionAudioSha256
                addLog("配置：间隔 " + String(format: "%.1f", dialIntervalSeconds) + "s，注入 \(autoInjectAudio ? "开" : "关")，快捷指令 \(useShortcutDial ? "开" : "关")，音频 \(cfg.injectionMp3Name ?? "内置")")
            }

            currentItem = item
            phase = .waitingDial
            lastEvent = "已领取 #\(item.seq) \(item.phone)"
            addLog("#\(item.seq) 领取：\(item.phone)（第 \(item.attempt) 次）")

            // 拨号前准备注入音频（下载失败不阻塞拨号）
            await prepareAudio()

            // 3. 拨号
            let opened = openDial(phone: item.phone)
            if opened {
                phase = .dialing
                lastEvent = "拨号中，等待系统确认"
                addLog("#\(item.seq) 调起拨号\(useShortcutDial ? "（快捷指令）" : "")")
            } else {
                phase = .stopped
                lastEvent = "拨号调起失败"
                lastError = "无法打开系统拨号"
                isRunning = false
                addLog("#\(item.seq) 拨号调起失败")
                return
            }

            // 4. 跟踪通话
            let outcome = await trackCall(itemId: item.id, phone: item.phone)

            // 5. 停止注入
            if injectedThisCall {
                injector.stopBundledAudio()
                injector.setInjection(false)
                injectedThisCall = false
                addLog("#\(item.seq) 注入停止")
            } else if autoInjectAudio {
                // 开启了注入但本通未播放（音频未就绪/未接通），仍要关闭注入模式
                injector.setInjection(false)
            }

            // 6. 回传结果（最多重试 3 次）
            phase = .reporting
            lastEvent = "回传结果：\(outcome.result.rawValue)"
            let reportOK = await reportWithRetry(itemId: item.id, outcome: outcome)

            // 7. 统计
            dialed += 1
            switch outcome.result {
            case .connected: connected += 1
            case .unanswered: unanswered += 1
            case .failed: failed += 1
            case .skipped: skipped += 1
            }

            if !reportOK {
                phase = .stopped
                lastEvent = "回传失败（\(maxReportRetries) 次），队列停止"
                isRunning = false
                addLog("回传失败，队列停止")
                return
            }

            addLog("#\(item.seq) 结果已回传：\(outcome.result.rawValue)")

            // 8. 间隔
            if Task.isCancelled { break }
            if case .stopped = phase { break }

            phase = .cooling
            lastEvent = "间隔 " + String(format: "%.1f", dialIntervalSeconds) + " 秒"
            let ns = UInt64(max(0, dialIntervalSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
        }
    }

    // MARK: - 注入音频

    /// 拨号前把任务配置的音频准备到本地缓存。
    /// 未开启注入或未指定音频：audioStatus = default（用内置）；下载/校验失败只记日志，不阻塞拨号。
    private func prepareAudio() async {
        guard autoInjectAudio, let name = injectionMp3Name, !name.isEmpty else {
            audioStatus = "default"
            return
        }
        if AudioLibrary.shared.cachedURL(name: name, sha256: injectionAudioSha256) != nil {
            audioStatus = "ready"
            addLog("音频已缓存：\(name)")
            return
        }
        audioStatus = "downloading"
        addLog("开始下载音频：\(name)")
        let localURL = await AudioLibrary.shared.ensure(name: name, sha256: injectionAudioSha256)
        if localURL != nil {
            audioStatus = "ready"
            addLog("音频就绪：\(name)")
        } else {
            audioStatus = "failed"
            addLog("音频下载失败：\(name)")
        }
    }

    /// 通话接通后播放注入音频：
    /// - 指定了音频文件：播放本地缓存文件；未就绪则跳过注入（不播内置，避免播错内容）。
    /// - 未指定：播放内置默认音频。
    private func startInjectionIfNeeded(itemId: Int) {
        if let name = injectionMp3Name, !name.isEmpty {
            if let url = AudioLibrary.shared.cachedURL(name: name, sha256: injectionAudioSha256) {
                injector.playAudio(fileURL: url, label: name)
                injectedThisCall = true
                addLog("#\(itemId) 自动注入：播放 \(name)")
            } else {
                addLog("#\(itemId) 音频未就绪，跳过注入")
            }
        } else {
            injector.playBundledAudio()
            injectedThisCall = true
            addLog("#\(itemId) 自动注入：内置音频")
        }
    }

    // MARK: - 拨号

    private func openDial(phone: String) -> Bool {
        guard let url = Self.dialURL(for: phone, useShortcut: useShortcutDial) else { return false }
        return UIApplication.shared.open(url)
    }

    /// 生成拨号 URL：tel: 或 shortcuts://run-shortcut
    private static func dialURL(for phone: String, useShortcut: Bool) -> URL? {
        let cleaned = phone.filter { $0.isNumber || $0 == "+" }
        guard cleaned.range(of: #"^\+?[0-9]{3,15}$"#, options: .regularExpression) != nil else {
            return nil
        }
        if useShortcut {
            var components = URLComponents()
            components.scheme = "shortcuts"
            components.host = "run-shortcut"
            components.queryItems = [
                URLQueryItem(name: "name", value: "Dial"),
                URLQueryItem(name: "input", value: cleaned)
            ]
            return components.url
        }
        return URL(string: "tel:" + cleaned)
    }

    // MARK: - 通话跟踪

    private func trackCall(itemId: Int, phone: String) async -> TrackOutcome {
        let observer = CXCallObserver()
        let delegate = CallObserverDelegate()
        callObserver = observer
        observerDelegate = delegate

        let startTime = Date()
        var connectedAt: Date?
        var endedAt: Date?
        var finalResult: DeviceCallResult?
        var trackedId: UUID?

        // 拨号前拍快照
        let baseline = Set(observer.calls.map { $0.uuid })

        // 自动注入：接通前等能力就绪
        if autoInjectAudio {
            try? await Task.sleep(nanoseconds: 500_000_000)
            injector.setInjection(true)
            addLog("#\(itemId) 注入模式已开启，等待接通")
        }

        while !Task.isCancelled {
            // 锁定新通话
            if trackedId == nil {
                if let call = Self.callSignal(observer, baseline: baseline) {
                    trackedId = call.uuid
                    if call.hasConnected {
                        connectedAt = Date()
                        phase = .inCall
                        lastEvent = "已接通"
                        addLog("#\(itemId) 已接通")
                        if autoInjectAudio {
                            startInjectionIfNeeded(itemId: itemId)
                        }
                    } else {
                        phase = .dialing
                        lastEvent = "检测到新通话，等待接通"
                        addLog("#\(itemId) 检测到新通话")
                    }
                }
            } else {
                // 跟踪已锁定的通话
                if let call = observer.calls.first(where: { $0.uuid == trackedId }) {
                    if call.hasConnected && connectedAt == nil {
                        connectedAt = Date()
                        phase = .inCall
                        lastEvent = "已接通"
                        addLog("#\(itemId) 已接通")
                        if autoInjectAudio {
                            startInjectionIfNeeded(itemId: itemId)
                        }
                    }
                    if call.hasEnded {
                        endedAt = Date()
                        let dur = endedAt!.timeIntervalSince(connectedAt ?? startTime)
                        finalResult = connectedAt != nil ? .connected : .unanswered
                        lastEvent = "通话结束，\(Int(dur)) 秒"
                        addLog("#\(itemId) 通话结束：\(finalResult!.rawValue) \(Int(dur))s")
                        break
                    }
                }
            }

            // 75 秒未确认 → skipped
            if Date().timeIntervalSince(startTime) > dialConfirmTimeout && connectedAt == nil && finalResult == nil {
                finalResult = .skipped
                lastEvent = "75 秒未确认拨号，跳过"
                addLog("#\(itemId) 跳过：75 秒未确认")
                break
            }

            // 最大通话时长
            if let start = connectedAt, Date().timeIntervalSince(start) > maxCallDuration {
                finalResult = .connected
                endedAt = Date()
                lastEvent = "超过最大通话时长"
                addLog("#\(itemId) 超过最大通话时长，强制结束")
                break
            }

            try? await Task.sleep(nanoseconds: UInt64(trackInterval * 1_000_000_000))
        }

        callObserver = nil
        observerDelegate = nil

        let duration = endedAt.map { $0.timeIntervalSince(connectedAt ?? startTime) }
        return TrackOutcome(
            result: finalResult ?? .skipped,
            detail: finalResult == .skipped ? "dial_not_confirmed" : nil,
            duration: duration
        )
    }

    // MARK: - 回传（带重试）

    private func reportWithRetry(itemId: Int, outcome: TrackOutcome) async -> Bool {
        for attempt in 1...maxReportRetries {
            do {
                let durationSec = Int(outcome.duration ?? 0)
                _ = try await api.report(
                    itemId: itemId,
                    result: outcome.result,
                    durationSeconds: durationSec,
                    note: outcome.detail,
                    startedAt: Date()
                )
                return true
            } catch {
                // 401/403 直接停止，不重试
                if let apiError = error as? APIError,
                   apiError.isAuthFailure || apiError.isDeviceDisabled {
                    lastError = apiError.message
                    addLog("#\(itemId) 回传失败（\(apiError.title)），队列停止")
                    return false
                }
                if attempt < maxReportRetries {
                    addLog("#\(itemId) 回传重试 \(attempt)/\(maxReportRetries)")
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                } else {
                    lastError = error.localizedDescription
                    addLog("#\(itemId) 回传失败（\(maxReportRetries) 次）")
                }
            }
        }
        return false
    }

    // MARK: - 日志

    private func addLog(_ text: String) {
        let stamp = Date().formatted(date: .omitted, time: .standard)
        logs.insert("\(stamp)  \(text)", at: 0)
        if logs.count > 50 { logs.removeLast() }
    }
}

// MARK: - 通话跟踪结果

struct TrackOutcome {
    let result: DeviceCallResult
    let detail: String?
    let duration: TimeInterval?
}

// MARK: - 通话观察辅助

private final class CallObserverDelegate: NSObject, CXCallObserverDelegate {
    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {}
}

extension CallTaskStore {
    /// 加固版：从 observer 里找 baseline 之外的新通话。
    /// 不再要求 count == 1，多通电话时也能锁定目标。
    static func callSignal(_ observer: CXCallObserver, baseline: Set<UUID>) -> CXCall? {
        let calls = observer.calls
        let newCall = calls.first(where: { !baseline.contains($0.uuid) })
        guard let call = newCall,
              (call.hasConnected || call.hasEnded) else { return nil }
        return call
    }
}