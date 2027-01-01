import Foundation
import UIKit
import CallKit
import AVFoundation
import AVFAudio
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

// MARK: - 本地缓存 / 待上报

/// 待补报的通话结果（离线时暂存，网络恢复后自动补报）。
struct PendingCallReport: Codable, Equatable {
    let itemId: Int
    let result: String
    let durationSeconds: Int
    let note: String?
    let startedAt: Date
}

// MARK: - 外呼队列 Store

/// 自动外呼队列。
///
/// 流程：按任务批量领取号码（缓存到本地）→ 调起系统拨号（tel: 或快捷指令）→ CXCallObserver 跟踪 →
/// 接通时自动注入音频 → 挂断 → 回传结果（失败进待上报队列，网络恢复补报）→ 间隔 dialIntervalSeconds →
/// 缓存里的下一个；缓存用完再领取下一批。
///
/// 待命模式：开启后进入外呼页 / App 回前台自动开始领取并拨号；无任务或网络异常时每 10 秒自动重试。
/// 关闭待命模式则只在手动点「开始自动外呼」后运行。
@MainActor
final class CallTaskStore: ObservableObject {
    @Published private(set) var phase: CallPhase = .idle
    @Published private(set) var currentItem: DeviceTaskItem?
    /// 当前任务号码总数（后台 next 响应返回；旧后台缺省 nil，界面只显示「第 N 个」）。
    @Published private(set) var taskTotal: Int?
    @Published private(set) var lastEvent: String = "就绪"
    @Published private(set) var lastError: String?

    // 待命模式（持久化）
    @Published private(set) var standbyEnabled: Bool = false

    // 本地缓存与待上报计数（供界面展示）
    @Published private(set) var cachedCount: Int = 0
    @Published private(set) var pendingReportCount: Int = 0
    /// 本次会话已成功回传后台的结果条数（含离线待上报补报成功的）。
    @Published private(set) var reportedCount: Int = 0

    // 后台下发的配置
    @Published private(set) var dialIntervalSeconds: Double = 1.2
    @Published private(set) var autoInjectAudio: Bool = false
    @Published private(set) var useShortcutDial: Bool = false
    @Published private(set) var injectionMp3Name: String?
    @Published private(set) var injectionAudioSha256: String?
    /// 本次运行已上报时长的音频（name|sha），避免每通电话重复请求后台
    private var reportedAudioKey: String?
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
    private(set) var isRunning: Bool = false

    /// 用户手动按了「停止队列」：待命模式暂时不再自动拉起，直到重新开始或重新切换待命开关。
    private var pausedByUser = false

    // 本地缓存队列（持久化，App 重启不丢）
    private var cachedItems: [DeviceTaskItem] = []
    // 回传失败的待补报队列（持久化）
    private var pendingReports: [PendingCallReport] = []
    // 防止补报与主循环并发重入
    private var flushingPending = false

    // 参数
    private let maxCallDuration: TimeInterval = 600
    private let trackInterval: TimeInterval = 0.3
    private let dialConfirmTimeout: TimeInterval = 75
    private let standbyRetrySeconds: TimeInterval = 10

    private static let standbyKey = "callTask.standbyEnabled"
    private static let cacheKey = "callTask.cachedItems"
    private static let pendingKey = "callTask.pendingReports"
    private static let cacheSavedAtKey = "callTask.cacheSavedAt"
    /// 冷启动时允许沿用的缓存号码最长时间（后台租约基础 600 秒，留 5 分钟余量）
    private let cacheMaxAge: TimeInterval = 15 * 60
    /// 待上报结果最长保留时间，超过后自动丢弃（租约早已过期，补报也会被后台拒绝）
    private let pendingMaxAge: TimeInterval = 30 * 60

    private var injectedThisCall = false
    /// 接通后播放注入音频的重试任务（不阻塞通话状态跟踪）
    private var injectionTask: Task<Void, Never>?
    private var injectionGeneration = 0
    /// 当前跟踪中的系统通话 UUID（用于回前台时确认通话仍在进行）
    private var activeCallUUID: UUID?

    init() {
        injector.eventLogger = { [weak self] text in
            self?.addLog(text)
        }
        standbyEnabled = UserDefaults.standard.bool(forKey: Self.standbyKey)
        let now = Date()
        // 冷启动不执行上一次会话遗留的旧任务：超过有效期的缓存号码与待上报结果直接丢弃
        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           let items = try? JSONDecoder().decode([DeviceTaskItem].self, from: data), !items.isEmpty {
            let savedAt = UserDefaults.standard.object(forKey: Self.cacheSavedAtKey) as? Date ?? .distantPast
            if savedAt != .distantPast && now.timeIntervalSince(savedAt) <= cacheMaxAge {
                cachedItems = items
            } else {
                UserDefaults.standard.removeObject(forKey: Self.cacheKey)
                UserDefaults.standard.removeObject(forKey: Self.cacheSavedAtKey)
                addLog("已自动清除遗留的旧缓存号码 \(items.count) 条")
            }
        }
        if let data = UserDefaults.standard.data(forKey: Self.pendingKey),
           let reports = try? JSONDecoder().decode([PendingCallReport].self, from: data), !reports.isEmpty {
            let kept = reports.filter { now.timeIntervalSince($0.startedAt) <= pendingMaxAge }
            pendingReports = kept
            if kept.count != reports.count {
                addLog("已自动清除过期待上报结果 \(reports.count - kept.count) 条")
                if kept.isEmpty {
                    UserDefaults.standard.removeObject(forKey: Self.pendingKey)
                } else if let encoded = try? JSONEncoder().encode(kept) {
                    UserDefaults.standard.set(encoded, forKey: Self.pendingKey)
                }
            }
        }
        cachedCount = cachedItems.count
        pendingReportCount = pendingReports.count
    }

    // MARK: - 对外状态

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

    // MARK: - 待命模式

    /// 切换待命模式。开启时若当前未运行且设备已激活，会立即自动开始。
    func setStandbyEnabled(_ enabled: Bool) {
        guard standbyEnabled != enabled else { return }
        standbyEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.standbyKey)
        if enabled {
            pausedByUser = false
            addLog("待命模式已开启")
            autoStartIfNeeded()
        } else {
            addLog("待命模式已关闭（改为手动开始）")
        }
    }

    /// 待命模式下由页面出现 / App 回前台调用：满足条件就自动开始。
    func autoStartIfNeeded() {
        guard standbyEnabled, !isRunning, !pausedByUser else { return }
        guard let token = DeviceKeychain.loadRecord()?.deviceToken, !token.isEmpty else { return }
        startInternal(manual: false)
    }

    /// App 进入后台时暂停当前循环（缓存与待上报保留，回前台自动续跑）。
    func suspendForBackground() {
        guard isRunning else { return }
        addLog("App 进入后台，暂停队列")
        runTask?.cancel()
        runTask = nil
        isRunning = false
        phase = .stopped
        lastEvent = standbyEnabled ? "已暂停（回前台自动继续）" : "已暂停"
    }

    // MARK: - 控制

    /// 手动点「开始自动外呼」。
    func start() {
        guard !isRunning else { return }
        pausedByUser = false
        startInternal(manual: true)
    }

    private func startInternal(manual: Bool) {
        guard !isRunning else { return }
        isRunning = true
        lastError = nil
        addLog(manual ? "开始自动外呼" : "待命模式：自动开始")
        // 开启后台保活：队列运行期间保持 App 在后台存活，拨号后（系统电话界面在前台）也能继续跟踪通话、播放注入音频、回传结果
        injector.startKeepAlive()
        runTask = Task { await runLoop() }
    }

    func stop() {
        guard isRunning else { return }
        pausedByUser = true
        addLog("手动停止")
        runTask?.cancel()
        runTask = nil
        isRunning = false
        phase = .stopped
        currentItem = nil
        audioStatus = "default"
        cancelInjection()
        injectedThisCall = false
        injector.stopBundledAudio()
        injector.setInjection(false)
        injector.stopKeepAlive()
    }

    /// 手动清理：停止队列并清空本地缓存号码与待上报结果（不撤回已上报数据；服务端未完成的号码租约到期后会重新分配）。
    func clearLocalCache() {
        if isRunning { stop() }
        let cached = cachedItems.count
        let pending = pendingReports.count
        cachedItems.removeAll()
        pendingReports.removeAll()
        persistCache()
        persistPending()
        lastError = nil
        lastEvent = "已清理本地缓存"
        addLog("手动清理：缓存号码 \(cached) 条、待上报结果 \(pending) 条")
    }

    // MARK: - 主循环

    private func runLoop() async {
        phase = .requesting
        defer {
            // 队列真正退出（非手动停止路径，例如认证失败/无任务自动停止）时释放音频与保活
            if !isRunning {
                cancelInjection()
                injector.stopBundledAudio()
                injector.setInjection(false)
                injector.stopKeepAlive()
                audioStatus = "default"
            }
        }

        while !Task.isCancelled {
            // 0. 先补报离线期间攒下的结果（失败不阻塞，继续用缓存拨号）
            await flushPendingReports()

            // 1. 缓存为空则领取下一批
            if cachedItems.isEmpty {
                phase = .requesting
                let ok = await refillCache()
                if !ok {
                    if Task.isCancelled { break }
                    // 认证失效 / 设备停用：refillCache 已置 pausedByUser，停止队列
                    if pausedByUser {
                        phase = .stopped
                        isRunning = false
                        return
                    }
                    // 无论待命还是手动开始，运行中都持续等待新任务（每 10 秒重试一次），直到用户手动停止
                    lastEvent = "等待新任务：暂无号码或网络异常，\(Int(standbyRetrySeconds)) 秒后重试"
                    try? await Task.sleep(nanoseconds: UInt64(standbyRetrySeconds * 1_000_000_000))
                    continue
                }
            }

            guard let item = cachedItems.first else { continue }
            cachedItems.removeFirst()
            persistCache()
            currentItem = item
            phase = .waitingDial
            lastEvent = "已领取 #\(item.seq) \(item.phone)"
            addLog("#\(item.seq) 开始：\(item.phone)（第 \(item.attempt) 次，缓存剩 \(cachedItems.count) 条）")

            // 拨号前准备注入音频（下载失败不阻塞拨号）
            await prepareAudio()

            // 拨号前先建好通话观察器并拍基线：必须在 openDial 之前拍，
            // 否则系统已创建的新呼叫会被当成基线，导致整通漏检。
            let observer = CXCallObserver()
            let delegate = CallObserverDelegate()
            callObserver = observer
            observerDelegate = delegate
            let baseline = Set(observer.calls.map { $0.uuid })

            // 拨号前先开启注入偏好（会话已由 keepAlive 激活）；接通时会再确认一次
            if autoInjectAudio {
                injector.setInjection(true)
                addLog("#\(item.seq) 注入模式已开启，等待接通")
            }

            // 2. 拨号
            let opened = await openDial(phone: item.phone)
            if opened {
                phase = .dialing
                lastEvent = "拨号中，等待系统确认"
                addLog("#\(item.seq) 调起拨号\(useShortcutDial ? "（快捷指令）" : "")")
            } else {
                // 号码无效等：该条记 failed 并回传，继续下一条
                callObserver = nil
                observerDelegate = nil
                if autoInjectAudio { injector.setInjection(false) }
                lastError = "无法打开系统拨号"
                addLog("#\(item.seq) 拨号调起失败，记失败")
                let outcome = TrackOutcome(result: .failed, detail: "dial_open_failed", duration: 0)
                let cont = await submitOrQueueReport(item: item, outcome: outcome)
                recordCounts(result: .failed)
                if !cont {
                    phase = .stopped
                    isRunning = false
                    return
                }
                continue
            }

            // 3. 跟踪通话
            let outcome = await trackCall(itemId: item.id, phone: item.phone, observer: observer, baseline: baseline)

            // 3.1 回到本 App 由快捷指令 x-success 完成（callprobe://shortcut-return），
            // 这里不再自开 URL scheme，否则系统会弹「在 CallProbe 中打开？」确认框。

            // 4. 停止注入（保活继续，保持 App 存活直到回传与下一次拨号）
            if injectedThisCall || autoInjectAudio {
                injector.stopBundledAudio()
                injector.setInjection(false)
                if injectedThisCall {
                    injectedThisCall = false
                    addLog("#\(item.seq) 注入停止")
                }
            }

            // 用户手动停止：不回传该通（避免把进行中的通话误报为 skipped），直接退出
            if Task.isCancelled { break }

            // 5. 回传结果（失败则进待上报队列，不阻塞继续拨缓存里的号码）
            phase = .reporting
            lastEvent = "回传结果：\(outcome.result.rawValue)"
            let shouldContinue = await submitOrQueueReport(item: item, outcome: outcome)

            // 6. 统计
            recordCounts(result: outcome.result)

            if !shouldContinue {
                phase = .stopped
                isRunning = false
                return
            }

            // 7. 间隔
            if Task.isCancelled { break }
            phase = .cooling
            lastEvent = "间隔 " + String(format: "%.1f", dialIntervalSeconds) + " 秒"
            let ns = UInt64(max(0, dialIntervalSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
        }
    }

    private func recordCounts(result: DeviceCallResult) {
        dialed += 1
        switch result {
        case .connected: connected += 1
        case .unanswered: unanswered += 1
        case .failed: failed += 1
        case .skipped: skipped += 1
        }
    }

    /// 领取下一批并写入缓存。成功（含空队列）返回 true，网络/接口错误返回 false。
    private func refillCache() async -> Bool {
        do {
            let response = try await api.nextTask()
            if let cfg = response.config {
                applyConfig(cfg)
            }
            let items = response.claimedItems
            if items.isEmpty {
                let reason = response.reason ?? "unknown"
                let label = DeviceNextTaskResponse.reasonLabel(reason)
                lastEvent = "队列停止：\(label)"
                addLog("领取为空：\(label)")
                return false
            }
            cachedItems = items
            if let total = response.total, total > 0 {
                taskTotal = total
            }
            persistCache()
            addLog("领取 \(items.count) 条：\(items.first?.phone ?? "") 起（任务 \(items.first?.taskName ?? "")）")
            return true
        } catch {
            lastError = (error as? APIError)?.message ?? error.localizedDescription
            addLog("领取失败：\(lastError ?? "")")
            // 认证/停用类错误：待命也不再自动重试
            if let apiError = error as? APIError, apiError.isAuthFailure || apiError.isDeviceDisabled {
                pausedByUser = true
            }
            return false
        }
    }

    private func applyConfig(_ cfg: DeviceTaskConfig) {
        dialIntervalSeconds = cfg.interval
        autoInjectAudio = cfg.inject
        useShortcutDial = cfg.shortcut
        injectionMp3Name = cfg.injectionMp3Name
        injectionAudioSha256 = cfg.injectionAudioSha256
        addLog("配置：间隔 " + String(format: "%.1f", dialIntervalSeconds) + "s，注入 \(autoInjectAudio ? "开" : "关")，快捷指令 \(useShortcutDial ? "开" : "关")，音频 \(cfg.injectionMp3Name ?? "内置")")
    }

    // MARK: - 缓存与待上报持久化

    private func persistCache() {
        cachedCount = cachedItems.count
        if cachedItems.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.cacheKey)
            UserDefaults.standard.removeObject(forKey: Self.cacheSavedAtKey)
        } else if let data = try? JSONEncoder().encode(cachedItems) {
            UserDefaults.standard.set(data, forKey: Self.cacheKey)
            UserDefaults.standard.set(Date(), forKey: Self.cacheSavedAtKey)
        }
    }

    private func persistPending() {
        pendingReportCount = pendingReports.count
        if pendingReports.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        } else if let data = try? JSONEncoder().encode(pendingReports) {
            UserDefaults.standard.set(data, forKey: Self.pendingKey)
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
        if let cached = AudioLibrary.shared.cachedURL(name: name, sha256: injectionAudioSha256) {
            audioStatus = "ready"
            addLog("音频已缓存：\(name)")
            await reportAudioDurationIfNeeded(name: name, url: cached)
            return
        }
        audioStatus = "downloading"
        addLog("开始下载音频：\(name)")
        let localURL = await AudioLibrary.shared.ensure(name: name, sha256: injectionAudioSha256)
        if let localURL {
            audioStatus = "ready"
            addLog("音频就绪：\(name)")
            await reportAudioDurationIfNeeded(name: name, url: localURL)
        } else {
            audioStatus = "failed"
            addLog("音频下载失败：\(name)")
        }
    }

    /// 读取本地音频时长并上报后台（本次运行同一音频只报一次），供快捷指令取自动挂断等待秒数。
    private func reportAudioDurationIfNeeded(name: String, url: URL) async {
        let key = name + "|" + (injectionAudioSha256 ?? "")
        if reportedAudioKey == key { return }
        guard let seconds = await AudioLibrary.durationSeconds(of: url) else {
            addLog("音频时长读取失败：\(name)")
            return
        }
        reportedAudioKey = key
        let rounded = (seconds * 100).rounded() / 100
        await AudioLibrary.shared.reportDuration(name: name, durationSeconds: rounded)
        addLog("音频时长已上报：\(String(format: "%.1f", seconds)) 秒（自动挂断等待 \(String(format: "%.1f", seconds + 3)) 秒）")
    }

    /// 通话接通后播放注入音频（后台重试，不阻塞通话状态跟踪）。
    private func beginInjection(itemId: Int) {
        guard autoInjectAudio, injectionTask == nil else { return }
        if !injector.injectionEnabled { injector.setInjection(true) }
        injectionGeneration += 1
        let gen = injectionGeneration
        injectionTask = Task { [weak self] in
            await self?.startInjectionIfNeeded(itemId: itemId)
            guard let self, self.injectionGeneration == gen else { return }
            self.injectionTask = nil
        }
    }

    private func cancelInjection() {
        injectionGeneration += 1
        injectionTask?.cancel()
        injectionTask = nil
    }

    /// App 回到前台时调用：恢复被系统中断的音频会话/保活；若正在通话且注入音频还没播起来，再试一次。
    func resumeInjectionIfNeeded() {
        injector.resumeIfNeeded()
        guard phase == .inCall, autoInjectAudio, !injectedThisCall, injectionTask == nil else { return }
        // 确认该通电话确实还在接通中（App 被挂起期间挂断的情况不要误播）
        guard let uuid = activeCallUUID,
              let call = callObserver?.calls.first(where: { $0.uuid == uuid }),
              call.hasConnected, !call.hasEnded else { return }
        let itemId = currentItem?.id ?? 0
        addLog("回到前台，重试播放注入音频")
        beginInjection(itemId: itemId)
    }

    /// 播放注入音频：
    /// - 指定了音频文件：播放本地缓存文件；未就绪则跳过注入（不播内置，避免播错内容）。
    /// - 未指定：播放内置默认音频。
    /// 接通瞬间系统可能还在切换音频路由/会话被中断，最多重试约 6 秒（每 0.5 秒一次）。
    private func startInjectionIfNeeded(itemId: Int) async {
        let maxAttempts = 12
        for attempt in 0..<maxAttempts {
            if Task.isCancelled { return }
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { return }
            }
            injector.setInjection(true)
            if let name = injectionMp3Name, !name.isEmpty {
                guard let url = AudioLibrary.shared.cachedURL(name: name, sha256: injectionAudioSha256) else {
                    addLog("#\(itemId) 音频未就绪，跳过注入")
                    return
                }
                injector.playAudio(fileURL: url, label: name)
            } else {
                injector.playBundledAudio()
            }
            if injector.isPlaying {
                injectedThisCall = true
                let label = (injectionMp3Name?.isEmpty == false) ? (injectionMp3Name ?? "") : "内置音频"
                addLog("#\(itemId) 自动注入：播放 \(label)" + (attempt > 0 ? "（第 \(attempt + 1) 次尝试成功）" : ""))
                return
            }
        }
        addLog("#\(itemId) 注入播放未开始：\(injector.playerState)")
    }

    // MARK: - 拨号

    private func openDial(phone: String) async -> Bool {
        guard let url = Self.dialURL(for: phone, useShortcut: useShortcutDial) else { return false }
        return await UIApplication.shared.open(url)
    }

    /// 快捷指令 x-success / 自定义 URL 回到 App 时调用（仅记录日志；前台恢复由 scenePhase 处理）。
    func handleOpenURL(_ url: URL) {
        guard url.scheme?.lowercased() == "callprobe" else { return }
        switch url.host?.lowercased() ?? "" {
        case "shortcut-return": addLog("快捷指令已返回本 App")
        case "shortcut-cancel": addLog("快捷指令被取消，已返回本 App")
        case "shortcut-error": addLog("快捷指令执行失败，已返回本 App")
        default: break
        }
    }

    /// 生成拨号 URL：tel: 或 shortcuts://x-callback-url/run-shortcut
    ///
    /// 快捷指令拨号带 x-success=callprobe://shortcut-return：
    /// Dial 执行完（拨号/通话结束）后系统会自动打开本 App，不再停留在「快捷指令」界面。
    private static func dialURL(for phone: String, useShortcut: Bool) -> URL? {
        let cleaned = phone.filter { $0.isNumber || $0 == "+" }
        guard cleaned.range(of: #"^\+?[0-9]{3,15}$"#, options: .regularExpression) != nil else {
            return nil
        }
        if useShortcut {
            var components = URLComponents()
            components.scheme = "shortcuts"
            components.host = "x-callback-url"
            components.path = "/run-shortcut"
            components.queryItems = [
                URLQueryItem(name: "name", value: "Dial"),
                URLQueryItem(name: "input", value: cleaned),
                URLQueryItem(name: "x-success", value: "callprobe://shortcut-return"),
                URLQueryItem(name: "x-cancel", value: "callprobe://shortcut-cancel"),
                URLQueryItem(name: "x-error", value: "callprobe://shortcut-error")
            ]
            return components.url
        }
        return URL(string: "tel:" + cleaned)
    }

    // MARK: - 通话跟踪

    private func trackCall(itemId: Int, phone: String, observer: CXCallObserver, baseline: Set<UUID>) async -> TrackOutcome {
        let startTime = Date()
        var connectedAt: Date?
        var endedAt: Date?
        var finalResult: DeviceCallResult?
        var trackedId: UUID?

        func finish(_ result: DeviceCallResult, reason: String) {
            endedAt = Date()
            finalResult = result
            let dur = Int(endedAt!.timeIntervalSince(connectedAt ?? startTime))
            lastEvent = "\(reason)，\(dur) 秒"
            addLog("#\(itemId) \(reason)：\(result.rawValue) \(dur)s")
        }

        while !Task.isCancelled {
            // 锁定新通话（基线是拨号前拍的，新出现的任何呼叫都算本次拨出）
            if trackedId == nil {
                if let call = Self.callSignal(observer, baseline: baseline) {
                    trackedId = call.uuid
                    activeCallUUID = call.uuid
                    if call.hasConnected {
                        connectedAt = Date()
                        phase = .inCall
                        lastEvent = "已接通"
                        addLog("#\(itemId) 已接通")
                        if autoInjectAudio {
                            beginInjection(itemId: itemId)
                        }
                    } else if call.hasEnded {
                        finish(.unanswered, reason: "通话结束（未接通）")
                        break
                    } else {
                        phase = .dialing
                        lastEvent = "检测到新通话，等待接通"
                        addLog("#\(itemId) 检测到新通话")
                    }
                }
            } else if let call = observer.calls.first(where: { $0.uuid == trackedId }) {
                // 跟踪已锁定的通话
                if call.hasConnected && connectedAt == nil {
                    connectedAt = Date()
                    phase = .inCall
                    lastEvent = "已接通"
                    addLog("#\(itemId) 已接通")
                    if autoInjectAudio {
                        beginInjection(itemId: itemId)
                    }
                }
                if call.hasEnded {
                    finish(connectedAt != nil ? .connected : .unanswered,
                           reason: connectedAt != nil ? "通话结束" : "通话未接通即结束")
                    break
                }
            } else {
                // 已锁定的通话已从系统通话列表移除（挂断后系统会很快清掉）→ 视为已结束，
                // 否则会一直停在「通话中」直到最长通话时长。
                finish(connectedAt != nil ? .connected : .unanswered, reason: "通话已结束")
                break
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

        cancelInjection()
        activeCallUUID = nil
        callObserver = nil
        observerDelegate = nil

        let duration = endedAt.map { $0.timeIntervalSince(connectedAt ?? startTime) }
        return TrackOutcome(
            result: finalResult ?? .skipped,
            detail: finalResult == .skipped ? "dial_not_confirmed" : nil,
            duration: duration
        )
    }

    // MARK: - 回传（失败入待上报队列）

    /// 单次回传请求：申请后台执行时间，保证系统电话界面在前台时请求也能完成。
    private func reportWithBackgroundTime(itemId: Int, result: DeviceCallResult, durationSeconds: Int, note: String?, startedAt: Date) async throws {
        let app = UIApplication.shared
        let bg = app.beginBackgroundTask(withName: "CallProbe.CallReport") {}
        defer {
            if bg != .invalid { app.endBackgroundTask(bg) }
        }
        _ = try await api.report(
            itemId: itemId,
            result: result,
            durationSeconds: durationSeconds,
            note: note,
            startedAt: startedAt
        )
    }

    /// 回传一条结果：成功直接返回；网络/服务器临时失败先重试 2 次，仍失败则存入待上报队列（不阻塞继续拨号）。
    /// 返回 false 表示认证失效/设备停用等需要停止队列的情况。
    private func submitOrQueueReport(item: DeviceTaskItem, outcome: TrackOutcome) async -> Bool {
        let durationSec = Int(outcome.duration ?? 0)
        let startedAt = Date()
        var failureText: String?

        for attempt in 1...3 {
            do {
                try await reportWithBackgroundTime(
                    itemId: item.id,
                    result: outcome.result,
                    durationSeconds: durationSec,
                    note: outcome.detail,
                    startedAt: startedAt
                )
                reportedCount += 1
                addLog("#\(item.seq) 结果已回传：\(outcome.result.rawValue)" + (attempt > 1 ? "（第 \(attempt) 次尝试）" : ""))
                lastError = nil
                return true
            } catch {
                if let apiError = error as? APIError {
                    if apiError.isAuthFailure || apiError.isDeviceDisabled {
                        lastError = apiError.message
                        addLog("#\(item.seq) 回传失败（\(apiError.title)），队列停止")
                        return false
                    }
                    if case .server(let status, _, _) = apiError, status == 404 || status == 409 {
                        // 号码已被回收 / 不属于当前设备：不可恢复，丢弃
                        lastError = apiError.message
                        addLog("#\(item.seq) 回传被拒（\(status)），已丢弃该结果")
                        return true
                    }
                    failureText = apiError.message
                } else {
                    failureText = error.localizedDescription
                }
                if Task.isCancelled { break }
                if attempt < 3 {
                    let delay = 1.5 * Double(attempt)
                    addLog("#\(item.seq) 回传失败（\(failureText ?? "")），\(delay) 秒后重试（\(attempt)/3）")
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    if Task.isCancelled { break }
                }
            }
        }

        let report = PendingCallReport(
            itemId: item.id,
            result: outcome.result.rawValue,
            durationSeconds: durationSec,
            note: outcome.detail,
            startedAt: startedAt
        )
        pendingReports.append(report)
        persistPending()
        lastError = failureText
        addLog("#\(item.seq) 回传失败，已存待上报（共 \(pendingReports.count) 条），继续拨号")
        return true
    }

    /// 供 App 回到前台等场景调用：队列未运行时也尝试补报待上报结果。
    func flushPendingIfNeeded() {
        guard !pendingReports.isEmpty, !flushingPending else { return }
        Task { await flushPendingReports() }
    }

    /// 补报所有待上报结果；网络不通时保留，下次循环/回前台再试。
    private func flushPendingReports() async {
        guard !flushingPending, !pendingReports.isEmpty, !Task.isCancelled else { return }
        flushingPending = true
        defer { flushingPending = false }

        var remaining: [PendingCallReport] = []
        var index = 0
        while index < pendingReports.count {
            if Task.isCancelled {
                remaining.append(contentsOf: pendingReports[index...])
                break
            }
            let report = pendingReports[index]
            index += 1
            do {
                try await reportWithBackgroundTime(
                    itemId: report.itemId,
                    result: DeviceCallResult(rawValue: report.result) ?? .failed,
                    durationSeconds: report.durationSeconds,
                    note: report.note,
                    startedAt: report.startedAt
                )
                reportedCount += 1
                addLog("待上报已补报：\(report.itemId)")
            } catch {
                if let apiError = error as? APIError {
                    if apiError.isAuthFailure || apiError.isDeviceDisabled {
                        lastError = apiError.message
                        remaining.append(report)
                        remaining.append(contentsOf: pendingReports[index...])
                        index = pendingReports.count
                        break
                    }
                    if case .server(let status, _, _) = apiError, status == 404 || status == 409 {
                        addLog("待上报被拒（\(status)），丢弃：\(report.itemId)")
                        continue
                    }
                }
                // 网络仍不通：保留本条及之后所有记录，下一轮再试
                remaining.append(report)
                remaining.append(contentsOf: pendingReports[index...])
                index = pendingReports.count
                break
            }
        }
        pendingReports = remaining
        persistPending()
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
    /// 从 observer 里找 baseline 之外的新通话（不要求已接通：拨出瞬间即锁定，后续再等接通/挂断）。
    static func callSignal(_ observer: CXCallObserver, baseline: Set<UUID>) -> CXCall? {
        observer.calls.first(where: { !baseline.contains($0.uuid) })
    }
}

// MARK: - 短信发送轮询（claim → SendSMS 快捷指令 → 回执）

/// 本机最近一条短信发送记录（仅展示用，最多保留 5 条，存 UserDefaults）。
struct RecentSmsSend: Codable, Identifiable, Equatable {
    let id: String
    let phone: String
    let content: String
    let sentAt: Date
    let ok: Bool
    let note: String?

    /// 脱敏号码：保留前 3 后 4 位（不足 7 位原样返回）。
    var maskedPhone: String {
        let digits = phone.filter(\.isNumber)
        guard digits.count >= 7 else { return phone }
        return "\(digits.prefix(3))****\(digits.suffix(4))"
    }
}

/// 前台轮询设备待发短信队列：每 5 秒 claim 一次，逐条调起 SendSMS 快捷指令发出并回执。
/// 收短信由快捷指令自动化（收到信息 → POST /api/v1/sms/inbound）完成，不经过本服务。
@MainActor
final class SmsPollingService: ObservableObject {
    /// 本机最多保留的最近发送记录条数
    static let recentLimit = 5
    @Published private(set) var lastEvent: String = "未启动"
    @Published private(set) var totalSent: Int = 0
    /// 是否自动领取并发送后台待发短信（默认开启，可在「短信」页关闭）。
    @Published private(set) var autoSendEnabled: Bool = true
    /// 轮询循环当前是否在运行（前台且已开启自动发送）。
    @Published private(set) var isActive: Bool = false
    /// 本机最近发送记录（成功与失败，最多 recentLimit 条）。
    @Published private(set) var recentSends: [RecentSmsSend] = []

    private let api = DeviceSmsAPI()
    private var loopTask: Task<Void, Never>?
    private let interval: TimeInterval = 5
    private static let autoSendKey = "sms.autoSendEnabled"
    private static let recentKey = "sms.recentSends"
    /// 每次只领 1 条：调起 SendSMS 快捷指令会切到别的 App，多领的会积压在租约里，下次打开 App 又重复发。
    private let claimLimit = 1

    init() {
        if UserDefaults.standard.object(forKey: Self.autoSendKey) != nil {
            autoSendEnabled = UserDefaults.standard.bool(forKey: Self.autoSendKey)
        }
        if let data = UserDefaults.standard.data(forKey: Self.recentKey),
           let saved = try? JSONDecoder().decode([RecentSmsSend].self, from: data) {
            recentSends = Array(saved.prefix(Self.recentLimit))
        }
    }

    private func recordSend(_ item: DeviceSmsItem, ok: Bool, note: String?) {
        let entry = RecentSmsSend(
            id: "\(item.id)-\(Date().timeIntervalSince1970)",
            phone: item.phone,
            content: item.content,
            sentAt: Date(),
            ok: ok,
            note: note
        )
        recentSends.insert(entry, at: 0)
        if recentSends.count > Self.recentLimit {
            recentSends = Array(recentSends.prefix(Self.recentLimit))
        }
        if let data = try? JSONEncoder().encode(recentSends) {
            UserDefaults.standard.set(data, forKey: Self.recentKey)
        }
    }

    func setAutoSendEnabled(_ enabled: Bool) {
        guard autoSendEnabled != enabled else { return }
        autoSendEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.autoSendKey)
        if enabled {
            start()
        } else {
            stop()
            lastEvent = "已关闭自动发送（可在本页重新开启）"
        }
    }

    func start() {
        guard loopTask == nil else { return }
        guard autoSendEnabled else {
            lastEvent = "已关闭自动发送（可在本页重新开启）"
            return
        }
        guard DeviceKeychain.loadRecord()?.deviceToken != nil else {
            lastEvent = "设备未激活"
            return
        }
        isActive = true
        lastEvent = "短信发送轮询已启动"
        loopTask = Task { [weak self] in
            await self?.loop()
        }
    }

    func stop() {
        isActive = false
        loopTask?.cancel()
        loopTask = nil
        lastEvent = "已暂停（App 在后台）"
    }

    private func loop() async {
        while !Task.isCancelled && isActive {
            await pollOnce()
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
    }

    private func pollOnce() async {
        do {
            let resp = try await api.claim(limit: claimLimit)
            if resp.items.isEmpty { return }
            lastEvent = "领取到 \(resp.items.count) 条待发短信"
            for item in resp.items {
                if Task.isCancelled || !isActive { break }
                await send(item)
            }
        } catch {
            if let apiError = error as? APIError {
                lastEvent = "轮询失败：\(apiError.message)"
            } else {
                lastEvent = "轮询失败：\(error.localizedDescription)"
            }
        }
    }

    /// 待发短信超过该时长仍未发出则直接回执 failed，避免一打开 App 就把昨天遗留的旧消息全部发出。
    private let staleSmsSeconds: TimeInterval = 30 * 60

    private func send(_ item: DeviceSmsItem) async {
        // 过期旧消息自动放弃（后台 createdAt 为 UTC "yyyy-MM-dd HH:mm:ss"）
        if let raw = item.createdAt, let created = ServerDates.parse(raw),
           Date().timeIntervalSince(created) > staleSmsSeconds {
            await report(item: item, status: "failed", error: "超过 30 分钟未发送，已自动放弃")
            lastEvent = "自动放弃过期短信 → \(item.phone)"
            recordSend(item, ok: false, note: "超过 30 分钟未发送，已自动放弃")
            return
        }
        let payload = ["phone": item.phone, "content": item.content]
        let jsonData = (try? JSONEncoder().encode(payload)) ?? Data()
        let json = String(data: jsonData, encoding: .utf8) ?? "{}"
        var comps = URLComponents()
        comps.scheme = "shortcuts"
        comps.host = "run-shortcut"
        comps.queryItems = [
            URLQueryItem(name: "name", value: "SendSMS"),
            URLQueryItem(name: "input", value: json)
        ]
        guard let url = comps.url else {
            await report(item: item, status: "failed", error: "无法生成 SendSMS 链接")
            recordSend(item, ok: false, note: "无法生成 SendSMS 链接")
            return
        }
        // 调起 SendSMS 会切到快捷指令 App，本 App 随即进入后台；
        // 申请后台执行时间，确保回执能发出去（否则消息停在 queued，下次打开 App 又会重发）。
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "CallProbe.SendSMS") {}
        let opened = await UIApplication.shared.open(url)
        if opened {
            await report(item: item, status: "sent", error: nil)
            totalSent += 1
            lastEvent = "已调起 SendSMS 发送给 \(item.phone)"
            recordSend(item, ok: true, note: nil)
        } else {
            await report(item: item, status: "failed", error: "无法打开 SendSMS 快捷指令")
            recordSend(item, ok: false, note: "无法打开 SendSMS 快捷指令")
        }
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
        }
    }

    /// 回执放到 detached task：即使轮询循环因进入后台被取消，回执请求也能发完，避免同一消息被反复下发。
    private func report(item: DeviceSmsItem, status: String, error: String?) async {
        let api = self.api
        let id = item.id
        let failure: String? = await Task.detached(priority: .utility) { () -> String? in
            do {
                _ = try await api.report(id: id, status: status, error: error)
                return nil
            } catch {
                if let apiError = error as? APIError { return apiError.message }
                return error.localizedDescription
            }
        }.value
        if let failure {
            lastEvent = "短信回执失败：\(failure)"
        }
    }
}
