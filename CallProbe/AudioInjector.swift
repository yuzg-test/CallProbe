import AVFoundation
import AVAudioApplication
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
@MainActor
final class AudioInjector: ObservableObject {
    static let shared = AudioInjector()

    @Published private(set) var injectionEnabled: Bool = false
    @Published private(set) var callAudioAvailable: Bool = false
    @Published private(set) var permissionLabel: String = "检查中"
    @Published private(set) var playerState: String = "idle"
    /// 当前播放的音频名称：任务音频文件名，或「内置默认」；未播放时为 nil。
    @Published private(set) var playingName: String?

    private var player: AVAudioPlayer?
    private var capabilitiesObservation: NSObjectProtocol?

    private init() {
        observeCapabilities()
        refreshPermission()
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
                    self.playerState = self.injectionEnabled ? "injection_active" : "ready"
                }
            }
        }
    }

    // MARK: - 注入开关

    func setInjection(_ enabled: Bool) {
        do {
            try AVAudioSession.sharedInstance().setPreferredMicrophoneInjectionMode(
                enabled ? .spokenAudio : .none
            )
            injectionEnabled = enabled
            playerState = enabled ? "injection_active" : "idle"
        } catch {
            injectionEnabled = false
            playerState = "injection_error: \(error.localizedDescription)"
        }
    }

    // MARK: - 播放

    func playBundledAudio() {
        guard callAudioAvailable, injectionEnabled else {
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
        guard callAudioAvailable, injectionEnabled else {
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
        player?.stop()
        do {
            let audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer.prepareToPlay()
            guard audioPlayer.play() else {
                playerState = "play_failed"
                return
            }
            player = audioPlayer
            playingName = label
            playerState = "playing"
        } catch {
            playerState = "play_error: \(error.localizedDescription)"
        }
    }

    func stopBundledAudio() {
        player?.stop()
        player = nil
        playingName = nil
        playerState = injectionEnabled ? "injection_active" : "idle"
    }

    func reset() {
        stopBundledAudio()
        setInjection(false)
    }
}