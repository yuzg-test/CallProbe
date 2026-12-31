import AVFoundation
import AVFAudio
import UIKit
import Combine

/// 通话音频注入共享对象。
///
/// ContentView（手动模块）和 CallTaskStore（自动队列）都引用它。
/// 注入模式：.spokenAudio 时通话双方听到 App 播放的音频。
///
/// 权限链路（与 CallProbe.swift 一致）：
/// 1. 系统设置 → 辅助功能 → 音频与视觉 → 通话中添加音频 → 打开
/// 2. App 内 requestMicrophoneInjectionPermission() 授权
/// 3. 接通后 AVAudioSession 检测到可用通话能力 → setInjection(true) 生效
///
/// 后台保活：
/// - Info.plist 已声明 UIBackgroundModes = audio，这里用 .playback（可混音）+ setActive(true) 配置会话。
/// - 队列运行期间循环播放一段静音音频（startKeepAlive），系统不会挂起本 App：
///   拨号后系统电话界面在前台时，CXCallObserver 仍能持续跟踪、接通后能播放注入音频、挂断后能回传并拨下一个。
/// - 系统电话/通话接管音频时会中断本 App 的音频会话（interruption .began）：此时立即申请后台任务时间并
///   循环尝试重新激活会话、续播保活与注入音频，避免 App 在通话期间被系统挂起（挂起后要等人工切回前台才会恢复）。
@MainActor
final class AudioInjector: ObservableObject {
    static let shared = AudioInjector()

    @Published private(set) var injectionEnabled: Bool = false
    @Published private(set) var callAudioAvailable: Bool = false
    @Published private(set) var permissionLabel: String = "检查中"
    @Published private(set) var playerState: String = "idle"
    /// 当前播放的音频名称：任务音频文件名，或「内置默认」；未播放时为 nil。
    @Published private(set) var playingName: String?

    /// 供外呼队列写入事件日志。
    var eventLogger: ((String) -> Void)?

    private var player: AVAudioPlayer?
    private var playerDelegate: InjectionPlayerDelegate?
    private var keepAlivePlayer: AVAudioPlayer?
    private var capabilitiesObservation: NSObjectProtocol?
    private var interruptionObservation: NSObjectProtocol?
    /// 是否处于「队列运行期间」：为 true 时即使被中断也要恢复静音保活播放。
    private var keepAliveRequested = false
    private var sessionConfigured = false

    // 注入音频「应该正在播放」：被系统中断后自动续播；自然播完由 delegate 清掉。
    private var wantsInjectionPlayback = false
    private var injectionURL: URL?
    private var injectionLabel: String?

    // 中断恢复
    private var recoveryTask: Task<Void, Never>?
    private var recoveryBgTask: UIBackgroundTaskIdentifier = .invalid
    private var recoveryAttempts = 0
    private var recovering = false

    /// 注入音频是否正在播放。
    var isPlaying: Bool { player?.isPlaying == true }

    private init() {
        configureSessionIfNeeded()
        observeCapabilities()
        observeInterruptions()
        refreshPermission()
    }

    private func logEvent(_ text: String) {
        eventLogger?(text)
    }

    // MARK: - 音频会话

    /// 配置为可后台播放、可与其他音频混音的播放会话并激活。
    /// 注入（spokenAudio）要求 App 先能正常播放音频，后台则需要 UIBackgroundModes: audio。
    @discardableResult
    func configureSessionIfNeeded() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            sessionConfigured = true
            return true
        } catch {
            sessionConfigured = false
            playerState = "session_error: \(error.localizedDescription)"
            return false
        }
    }

    private func deactivateSession() {
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            // 会话未激活时停用会报错，忽略
        }
        sessionConfigured = false
    }

    // MARK: - 权限

    func refreshPermission() {
        switch AVAudioApplication.shared.microphoneInjectionPermission {
        case .granted: permissionLabel = "已授权"
        case .denied: permissionLabel = "已拒绝，请到系统设置检查"
        case .undetermined: permissionLabel = "尚未授权"
        case .serviceDisabled: permissionLabel = "系统的「通话中添加音频」尚未开启"
        @unknown default: permissionLabel = "状态未知"
        }
    }

    func requestPermission() async {
        if AVAudioApplication.shared.microphoneInjectionPermission == .undetermined {
            _ = await AVAudioApplication.requestMicrophoneInjectionPermission()
        }
        refreshPermission()
    }

    // MARK: - 注入能力观察

    private func observeCapabilities() {
        capabilitiesObservation = NotificationCenter.default.addObserver(
            forName: AVAudioSession.microphoneInjectionCapabilitiesChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let available = notification.userInfo?[AVAudioSessionMicrophoneInjectionIsAvailableKey] as? Bool ?? false
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.callAudioAvailable = available
                if available {
                    // 通话建立 / 能力可用：确保会话、保活与注入音频都处于激活状态
                    if self.keepAliveRequested || self.wantsInjectionPlayback || self.injectionEnabled {
                        self.attemptResumeAudio()
                    }
                    if self.isPlaying {
                        self.playerState = "playing"
                    } else {
                        self.playerState = self.injectionEnabled ? "injection_active" : (self.keepAliveRequested ? "keepalive" : "ready")
                    }
                }
            }
        }
    }

    private func observeInterruptions() {
        interruptionObservation = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch type {
                case .began:
                    // 系统电话/其他音频接管：立刻抢回音频会话，否则 App 会被系统挂起（拨号界面在前台时接通也不会自动播放）
                    self.beginRecovery()
                case .ended:
                    self.recovering = false
                    self.recoveryTask?.cancel()
                    self.recoveryTask = nil
                    self.attemptResumeAudio()
                    self.endRecoveryBackgroundTask()
                @unknown default:
                    break
                }
            }
        }
    }

    // MARK: - 中断恢复

    /// 被系统中断后尝试恢复音频：申请后台任务时间 + 每 0.4 秒重试一次（最多约 60 秒），直到保活/注入音频重新在播。
    private func beginRecovery() {
        guard keepAliveRequested || wantsInjectionPlayback || injectionEnabled else { return }
        guard recoveryTask == nil else { return }
        recovering = true
        recoveryAttempts = 0
        logEvent("音频被系统中断，正在恢复")
        beginRecoveryBackgroundTask()
        recoveryTask = Task { [weak self] in
            await self?.recoveryLoop()
        }
    }

    private func recoveryLoop() async {
        while !Task.isCancelled && recovering && (keepAliveRequested || wantsInjectionPlayback) {
            recoveryAttempts += 1
            if attemptResumeAudio() {
                recovering = false
                logEvent("音频已恢复（第 \(recoveryAttempts) 次尝试）")
                endRecoveryBackgroundTask()
                break
            }
            if recoveryAttempts >= 150 {
                recovering = false
                logEvent("音频恢复未成功：\(playerState)")
                endRecoveryBackgroundTask()
                break
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        recoveryTask = nil
    }

    private func beginRecoveryBackgroundTask() {
        guard recoveryBgTask == .invalid else { return }
        recoveryBgTask = UIApplication.shared.beginBackgroundTask(withName: "CallProbe.AudioRecover") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endRecoveryBackgroundTask()
            }
        }
    }

    private func endRecoveryBackgroundTask() {
        guard recoveryBgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(recoveryBgTask)
        recoveryBgTask = .invalid
    }

    /// 重新激活会话并按需续播保活 / 注入音频。返回是否已有音频在播放。
    @discardableResult
    private func attemptResumeAudio() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            sessionConfigured = true
        } catch {
            sessionConfigured = false
            playerState = "session_error: \(error.localizedDescription)"
            return false
        }
        if injectionEnabled {
            try? session.setPreferredMicrophoneInjectionMode(.spokenAudio)
        }

        var resumed = false
        if keepAliveRequested {
            if keepAlivePlayer == nil { createKeepAlivePlayer() }
            if let keep = keepAlivePlayer {
                if !keep.isPlaying { keep.play() }
                if keep.isPlaying { resumed = true }
            }
        }
        if wantsInjectionPlayback, let url = injectionURL {
            if player?.isPlaying != true {
                startPlayer(at: url, label: injectionLabel ?? "内置默认")
            }
            if player?.isPlaying == true { resumed = true }
        }
        if resumed && !isPlaying && !wantsInjectionPlayback {
            playerState = injectionEnabled ? "injection_active" : (keepAliveRequested ? "keepalive" : "idle")
        }
        return resumed
    }

    /// App 回到前台 / 队列恢复时调用：把被中断的会话、保活与注入音频重新拉起来。
    func resumeIfNeeded() {
        guard keepAliveRequested || wantsInjectionPlayback || injectionEnabled else { return }
        attemptResumeAudio()
    }

    // MARK: - 注入开关

    func setInjection(_ enabled: Bool) {
        if enabled { configureSessionIfNeeded() }
        do {
            try AVAudioSession.sharedInstance().setPreferredMicrophoneInjectionMode(
                enabled ? .spokenAudio : .none
            )
            injectionEnabled = enabled
            if enabled {
                playerState = isPlaying ? "playing" : "injection_active"
            } else {
                playerState = keepAliveRequested ? "keepalive" : "idle"
            }
        } catch {
            injectionEnabled = false
            playerState = "injection_error: \(error.localizedDescription)"
        }
    }

    // MARK: - 后台保活（静音循环播放，防止拨号/通话期间被系统挂起）

    /// 队列运行期间调用：播放一段静音音频让 App 在后台保持运行（系统电话界面在前台时也能继续跟踪与回传）。
    func startKeepAlive() {
        keepAliveRequested = true
        configureSessionIfNeeded()
        createKeepAlivePlayer()
        if let p = keepAlivePlayer, !p.isPlaying {
            p.play()
        }
        if !isPlaying && !injectionEnabled {
            playerState = "keepalive"
        }
    }

    private func createKeepAlivePlayer() {
        guard keepAlivePlayer == nil else { return }
        do {
            let p = try AVAudioPlayer(data: Self.silentWAVData())
            p.numberOfLoops = -1
            p.volume = 1.0
            p.prepareToPlay()
            keepAlivePlayer = p
        } catch {
            playerState = "keepalive_error: \(error.localizedDescription)"
        }
    }

    /// 队列停止时调用：结束静音保活；如注入也关闭则释放音频会话。
    func stopKeepAlive() {
        keepAliveRequested = false
        recovering = false
        recoveryTask?.cancel()
        recoveryTask = nil
        endRecoveryBackgroundTask()
        keepAlivePlayer?.stop()
        keepAlivePlayer = nil
        if !injectionEnabled {
            deactivateSession()
            if !isPlaying { playerState = "idle" }
        }
    }

    /// 生成 0.25 秒 8kHz 单声道 16-bit 静音 WAV。
    private static func silentWAVData(sampleRate: UInt32 = 8000, frames: Int = 2000) -> Data {
        let dataSize = UInt32(frames * 2)
        var data = Data()
        func appendASCII(_ s: String) { data.append(contentsOf: Array(s.utf8)) }
        func appendLE32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        func appendLE16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        appendASCII("RIFF")
        appendLE32(36 + dataSize)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendLE32(16)
        appendLE16(1)                       // PCM
        appendLE16(1)                       // mono
        appendLE32(sampleRate)
        appendLE32(sampleRate * 2)          // byte rate
        appendLE16(2)                       // block align
        appendLE16(16)                      // bits per sample
        appendASCII("data")
        appendLE32(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }

    // MARK: - 播放

    func playBundledAudio() {
        guard injectionEnabled else {
            playerState = "play_blocked: need_injection"
            return
        }
        guard let url = Bundle.main.url(forResource: "Audrey from the Amazon", withExtension: "mp3") else {
            playerState = "mp3_not_found"
            return
        }
        startPlayer(at: url, label: "内置默认")
    }

    /// 播放任务配置的音频文件（由 AudioLibrary 下载缓存到本地）。
    /// 文件不存在或 0 字节 → audio_missing；播放失败按原有 playerState 记录。
    func playAudio(fileURL: URL, label: String) {
        guard injectionEnabled else {
            playerState = "play_blocked: need_injection"
            return
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        guard FileManager.default.fileExists(atPath: fileURL.path), size > 0 else {
            playerState = "audio_missing"
            return
        }
        startPlayer(at: fileURL, label: label)
    }

    private func startPlayer(at url: URL, label: String) {
        configureSessionIfNeeded()
        player?.stop()
        do {
            let audioPlayer = try AVAudioPlayer(contentsOf: url)
            let delegate = InjectionPlayerDelegate()
            delegate.onFinish = { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.player === audioPlayer else { return }
                    self.wantsInjectionPlayback = false
                    self.injectionURL = nil
                    self.injectionLabel = nil
                    self.playingName = nil
                    self.playerState = self.injectionEnabled ? "injection_active" : (self.keepAliveRequested ? "keepalive" : "idle")
                    self.logEvent("注入音频播放结束")
                }
            }
            audioPlayer.delegate = delegate
            playerDelegate = delegate
            audioPlayer.prepareToPlay()
            guard audioPlayer.play() else {
                playerState = "play_failed"
                return
            }
            player = audioPlayer
            wantsInjectionPlayback = true
            injectionURL = url
            injectionLabel = label
            playingName = label
            playerState = "playing"
        } catch {
            playerState = "play_error: \(error.localizedDescription)"
        }
    }

    func stopBundledAudio() {
        player?.stop()
        player = nil
        playerDelegate = nil
        wantsInjectionPlayback = false
        injectionURL = nil
        injectionLabel = nil
        playingName = nil
        playerState = injectionEnabled ? "injection_active" : (keepAliveRequested ? "keepalive" : "idle")
    }

    func reset() {
        stopBundledAudio()
        setInjection(false)
        stopKeepAlive()
    }
}

/// AVAudioPlayer 播完回调（仅用于判断注入音频自然结束，避免被中断恢复逻辑误当成「需要续播」）。
private final class InjectionPlayerDelegate: NSObject, AVAudioPlayerDelegate {
    var onFinish: (() -> Void)?

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish?()
    }
}
