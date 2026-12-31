import SwiftUI
import CallKit
import AVFAudio
import AVFoundation
import UIKit

final class CallLog: NSObject, ObservableObject, CXCallObserverDelegate {
    @Published private(set) var entries: [String] = []
    private let observer = CXCallObserver()
    private let defaults = UserDefaults.standard

    override init() {
        super.init()
        entries = defaults.stringArray(forKey: "callLog") ?? []
        observer.setDelegate(self, queue: .main)
        for call in observer.calls { record(call) }
    }
    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) { record(call) }
    func record(_ call: CXCall) {
        let id = String(call.uuid.uuidString.prefix(8))
        add("\(id) outgoing=\(call.isOutgoing) connected=\(call.hasConnected) ended=\(call.hasEnded)")
    }
    func add(_ message: String) {
        entries.insert("\(Date().formatted(date: .abbreviated, time: .standard))  \(message)", at: 0)
        entries = Array(entries.prefix(300))
        defaults.set(entries, forKey: "callLog")
    }
    func clear() {
        entries = []
        defaults.removeObject(forKey: "callLog")
    }
}

struct ContentView: View {
    @StateObject private var log = CallLog()
    @State private var number = ""
    @FocusState private var numberFocused: Bool
    @State private var error = ""
    @State private var permission = "检查中"
    @State private var callAudioAvailable = false
    @State private var injectionEnabled = false
    @State private var player: AVAudioPlayer?
    @State private var isPlaying = false

    private func requestCall() {
        numberFocused = false
        let cleaned = number.filter { !$0.isWhitespace && $0 != "-" && $0 != "(" && $0 != ")" }
        guard cleaned.range(of: #"^\+?[0-9]{3,15}$"#, options: .regularExpression) != nil,
              let url = URL(string: "tel:" + cleaned) else {
            error = "请输入有效的测试号码。"
            return
        }
        error = ""
        log.add("请求打开系统拨号")
        UIApplication.shared.open(url) { success in
            if !success { DispatchQueue.main.async { log.add("无法打开系统拨号") } }
        }
    }

    @MainActor private func refreshPermission() {
        switch AVAudioApplication.shared.microphoneInjectionPermission {
        case .granted: permission = "已授权"
        case .denied: permission = "已拒绝，请到系统设置检查"
        case .undetermined: permission = "尚未授权"
        case .serviceDisabled: permission = "系统的「通话中添加音频」尚未开启"
        @unknown default: permission = "状态未知"
        }
    }

    @MainActor private func requestInjectionPermission() async {
        if AVAudioApplication.shared.microphoneInjectionPermission == .undetermined {
            _ = await AVAudioApplication.requestMicrophoneInjectionPermission()
        }
        refreshPermission()
    }

    @MainActor private func setInjection(_ enabled: Bool) {
        do {
            try AVAudioSession.sharedInstance().setPreferredMicrophoneInjectionMode(enabled ? .spokenAudio : .none)
            injectionEnabled = enabled
            error = ""
            log.add(enabled ? "已请求向通话添加 App 音频" : "已关闭通话音频添加")
        } catch {
            injectionEnabled = false
            self.error = "无法启用通话音频：\(error.localizedDescription)"
        }
    }

    @MainActor private func playBundledAudio() {
        guard injectionEnabled else {
            error = "请先启用「允许 App 音频进入通话」。"
            return
        }
        guard let url = Bundle.main.url(forResource: "Audrey from the Amazon", withExtension: "mp3") else {
            error = "找不到内置 MP3。"
            return
        }
        do {
            let audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer.prepareToPlay()
            guard audioPlayer.play() else {
                error = "音频播放未能启动。"
                return
            }
            player = audioPlayer
            isPlaying = true
            error = ""
            log.add("开始播放内置 MP3")
        } catch {
            self.error = "音频播放失败：\(error.localizedDescription)"
        }
    }

    @MainActor private func stopBundledAudio() {
        player?.stop()
        player = nil
        isPlaying = false
        log.add("停止播放内置 MP3")
    }

    private func observeCallAudioAvailability() async {
        for await notification in NotificationCenter.default.notifications(
            named: AVAudioSession.microphoneInjectionCapabilitiesChangeNotification
        ) {
            let available = notification.userInfo?[AVAudioSessionMicrophoneInjectionIsAvailableKey] as? Bool ?? false
            await MainActor.run { callAudioAvailable = available }
        }
    }

    var body: some View {
        List {
                Section(header: Text("单次测试")) {
                    Text("仅拨打本人控制或已获授权的号码。系统可能要求确认。")
                    TextField("测试号码", text: $number)
                        .keyboardType(.phonePad)
                        .textContentType(.telephoneNumber)
                        .focused($numberFocused)
                    Button("请求系统拨号", action: requestCall)
                }
                Section(header: Text("通话音频测试")) {
                    Text("权限：\(permission)")
                    Text(callAudioAvailable ? "检测到可用通话" : "尚未检测到可用通话")
                    Button("检查并请求通话音频权限") {
                        Task { await requestInjectionPermission() }
                    }
                    Toggle("允许 App 音频进入通话", isOn: Binding(
                        get: { injectionEnabled },
                        set: { setInjection($0) }
                    ))
                    .disabled(AVAudioApplication.shared.microphoneInjectionPermission != .granted)
                    if isPlaying {
                        Button("停止测试音频", action: stopBundledAudio)
                    } else {
                        Button("播放内置 MP3 给通话双方", action: playBundledAudio)
                            .disabled(!injectionEnabled)
                    }
                    Text("先在设置 → 辅助功能 → 音频与视觉 → 通话中添加音频，打开允许开关。接通测试电话后，授权并启用，再播放。")
                        .font(.footnote)
                    if !error.isEmpty { Text(error).foregroundColor(.red) }
                }
                Section(header: Text("事件日志")) {
                    Text("切换应用或锁屏时，iOS 可能暂停本 App，导致事件缺失。").font(.footnote)
                    Button("清空日志", action: log.clear)
                    ForEach(Array(log.entries.enumerated()), id: \.offset) { _, entry in
                        Text(entry).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("通话观察测试")
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    NavigationLink {
                        CallTaskView()
                    } label: {
                        Image(systemName: "phone.arrow.up.right")
                    }
                    NavigationLink {
                        ShortcutListView()
                    } label: {
                        Image(systemName: "link.circle")
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { numberFocused = false }
                }
            }
        .scrollDismissesKeyboard(.interactively)
        .task { await observeCallAudioAvailability() }
        .onAppear { refreshPermission() }
    }
}

// MARK: - 应用入口（阶段 1 接入边界）
//
// 后台模块只在这里接入：RootView 按启动状态选择激活页 / 状态页 / 原主界面。
// ContentView（拨号、通话观察、音频注入）保持原样，仅在工具栏加一个后台入口按钮。
// 后台请求失败时现有通话功能不受影响：DeviceStore 独立于 CallLog / 音频流程。

@main
struct CallProbeApp: App {
    @StateObject private var store = DeviceStore()
    @StateObject private var queue = CallTaskStore()
    @StateObject private var sms = SmsPollingService()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(queue)
                .environmentObject(sms)
                .task { await store.bootstrap() }
                .onChange(of: store.stage) { _, newStage in
                    if newStage == .active {
                        queue.autoStartIfNeeded()
                        sms.start()
                    }
                }
                .onOpenURL { url in
                    queue.handleOpenURL(url)
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                store.sceneDidBecomeActive()
                queue.resumeInjectionIfNeeded()
                queue.autoStartIfNeeded()
                queue.flushPendingIfNeeded()
                sms.start()
            case .inactive:
                store.sceneDidResignActive(background: false)
            default:
                // 注意：拨号后系统电话 App 在前台，本 App 会进入后台并被系统挂起。
                // 不要在这里取消外呼队列，否则通话结束后无法继续跟踪与回传；回到前台后循环会自动续跑。
                sms.stop()
                store.sceneDidResignActive(background: true)
            }
        }
    }
}

/// 启动状态路由：loading → 判定占位；activationRequired → 激活页；其余 → 主界面（带状态入口）。
struct RootView: View {
    @EnvironmentObject private var store: DeviceStore

    var body: some View {
        switch store.stage {
        case .loading:
            NavigationStack {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在判定设备状态…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .navigationTitle("CallProbe")
            }
        case .activationRequired:
            DeviceActivationView()
        case .active, .disabled:
            HomeView()
        }
    }
}

/// 主界面：默认进入「设备状态」页；工具栏提供 自动外呼任务 / 快捷指令 / 通话观察测试 入口。
/// 注意：状态页本身不主动拉起任何队列，避免一打开 App 就执行遗留任务。
struct HomeView: View {
    var body: some View {
        NavigationView {
            DeviceStatusView()
                .toolbar {
                    ToolbarItemGroup(placement: .navigationBarTrailing) {
                        NavigationLink {
                            CallTaskView()
                        } label: {
                            Image(systemName: "phone.arrow.up.right")
                        }
                        NavigationLink {
                            ShortcutListView()
                        } label: {
                            Image(systemName: "link.circle")
                        }
                        NavigationLink {
                            ContentView()
                        } label: {
                            Image(systemName: "waveform")
                        }
                    }
                }
        }
        .navigationViewStyle(.stack)
    }
}