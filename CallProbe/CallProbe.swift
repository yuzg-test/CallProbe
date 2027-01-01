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

// MARK: - 通话观察与音频测试（诊断）

/// 通话音频测试状态：从原「通话观察测试」页抽出来，供「设置与调试」页与二级页共享
/// （权限状态、通话可用性、注入开关、播放状态）。
@MainActor
final class CallAudioTestModel: ObservableObject {
    @Published var permission: String = "检查中"
    @Published var callAudioAvailable = false
    @Published var injectionEnabled = false
    @Published var isPlaying = false
    @Published var error = ""

    private var player: AVAudioPlayer?
    private var availabilityTask: Task<Void, Never>?
    /// 操作日志输出（由通话观察页的 CallLog 接管写入；未设置时丢弃）。
    var logSink: ((String) -> Void)?

    /// 系统「通话中添加音频」权限是否已授权（注入开关可用的前提）。
    var isPermissionGranted: Bool {
        AVAudioApplication.shared.microphoneInjectionPermission == .granted
    }

    func refreshPermission() {
        switch AVAudioApplication.shared.microphoneInjectionPermission {
        case .granted: permission = "已授权"
        case .denied: permission = "已拒绝，请到系统设置检查"
        case .undetermined: permission = "尚未授权"
        case .serviceDisabled: permission = "系统的「通话中添加音频」尚未开启"
        @unknown default: permission = "状态未知"
        }
    }

    func requestInjectionPermission() async {
        if AVAudioApplication.shared.microphoneInjectionPermission == .undetermined {
            _ = await AVAudioApplication.requestMicrophoneInjectionPermission()
        }
        refreshPermission()
    }

    func setInjection(_ enabled: Bool) {
        do {
            try AVAudioSession.sharedInstance().setPreferredMicrophoneInjectionMode(enabled ? .spokenAudio : .none)
            injectionEnabled = enabled
            error = ""
            logSink?(enabled ? "已请求向通话添加 App 音频" : "已关闭通话音频添加")
        } catch {
            injectionEnabled = false
            self.error = "无法启用通话音频：\(error.localizedDescription)"
        }
    }

    func playBundledAudio() {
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
            logSink?("开始播放内置 MP3")
        } catch {
            self.error = "音频播放失败：\(error.localizedDescription)"
        }
    }

    func stopBundledAudio() {
        player?.stop()
        player = nil
        isPlaying = false
        logSink?("停止播放内置 MP3")
    }

    /// 观察系统「通话中添加音频」能力通知（可用通话出现/消失）。
    func startObservingAvailability() {
        guard availabilityTask == nil else { return }
        availabilityTask = Task { [weak self] in
            for await notification in NotificationCenter.default.notifications(
                named: AVAudioSession.microphoneInjectionCapabilitiesChangeNotification
            ) {
                let available = notification.userInfo?[AVAudioSessionMicrophoneInjectionIsAvailableKey] as? Bool ?? false
                await MainActor.run { self?.callAudioAvailable = available }
            }
        }
    }
}

/// 通话观察与音频测试（二级诊断页，由「设置与调试」进入）：
/// 单次测试拨号、通话音频注入开关与内置 MP3 播放、CXCallObserver 通话事件日志。
struct CallAudioTestView: View {
    @EnvironmentObject private var model: CallAudioTestModel
    @StateObject private var log = CallLog()
    @State private var number = ""
    @FocusState private var numberFocused: Bool

    private func requestCall() {
        numberFocused = false
        let cleaned = number.filter { !$0.isWhitespace && $0 != "-" && $0 != "(" && $0 != ")" }
        guard cleaned.range(of: #"^\+?[0-9]{3,15}$"#, options: .regularExpression) != nil,
              let url = URL(string: "tel:" + cleaned) else {
            model.error = "请输入有效的测试号码。"
            return
        }
        model.error = ""
        log.add("请求打开系统拨号")
        UIApplication.shared.open(url) { success in
            if !success { DispatchQueue.main.async { log.add("无法打开系统拨号") } }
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
                Text("权限：\(model.permission)")
                Text(model.callAudioAvailable ? "检测到可用通话" : "尚未检测到可用通话")
                Button("检查并请求通话音频权限") {
                    Task { await model.requestInjectionPermission() }
                }
                Toggle("允许 App 音频进入通话", isOn: Binding(
                    get: { model.injectionEnabled },
                    set: { model.setInjection($0) }
                ))
                .disabled(!model.isPermissionGranted)
                if model.isPlaying {
                    Button("停止测试音频", action: model.stopBundledAudio)
                } else {
                    Button("播放内置 MP3 给通话双方", action: model.playBundledAudio)
                        .disabled(!model.injectionEnabled)
                }
                Text("先在设置 → 辅助功能 → 音频与视觉 → 通话中添加音频，打开允许开关。接通测试电话后，授权并启用，再播放。")
                    .font(.footnote)
                if !model.error.isEmpty { Text(model.error).foregroundStyle(.red) }
            }
            Section(header: Text("通话观察日志")) {
                Text("切换应用或锁屏时，iOS 可能暂停本 App，导致事件缺失。").font(.footnote)
                Button("清空日志", action: log.clear)
                if log.entries.isEmpty {
                    Text("暂无记录").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(log.entries.enumerated()), id: \.offset) { _, entry in
                        Text(entry)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .navigationTitle("通话观察与音频测试")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { numberFocused = false }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .task {
            model.startObservingAvailability()
            let sink = log
            model.logSink = { [weak sink] text in sink?.add(text) }
        }
        .onAppear { model.refreshPermission() }
    }
}

// MARK: - 应用入口（阶段 1 接入边界）
//
// 后台模块只在这里接入：RootView 按启动状态选择激活页 / 主 Tab 界面。
// 「通话观察测试」收进「设置与调试」的二级诊断页，不再和主业务 Tab 平级。
// 后台请求失败时现有通话功能不受影响：DeviceStore 独立于 CallLog / 音频流程。

@main
struct CallProbeApp: App {
    @StateObject private var store = DeviceStore()
    @StateObject private var queue = CallTaskStore()
    @StateObject private var sms = SmsPollingService()
    @StateObject private var audioTest = CallAudioTestModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(queue)
                .environmentObject(sms)
                .environmentObject(audioTest)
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

/// 启动状态路由：loading → 判定占位；activationRequired → 激活页；其余 → 主 Tab（总览/外呼/短信/快捷指令/设置）。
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
            MainTabView()
        }
    }
}
