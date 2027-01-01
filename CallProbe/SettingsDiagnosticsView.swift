import SwiftUI
import Network
import UIKit

/// 设置与调试：设备与连接信息、后台值守（映射待命模式）、通话音频测试、最近错误与事件、
/// Dev 联调地址覆盖与诊断信息；通话观察测试与完整事件日志为二级页。
struct SettingsDiagnosticsView: View {
    @EnvironmentObject private var store: DeviceStore
    @EnvironmentObject private var queue: CallTaskStore
    @EnvironmentObject private var audioTest: CallAudioTestModel
    @State private var devAddress = ""
    @State private var networkType = "检测中…"
    @State private var pathMonitor: NWPathMonitor?
    @State private var batteryLevel = "—"

    var body: some View {
        List {
            Section("设备与连接") {
                InfoRow(title: "设备编号", value: deviceId, mono: true)
                InfoRow(title: "设备名称 / 分组", value: nameAndGroup)
                InfoRow(title: "设备状态", value: statusLabel, valueColor: statusColor)
                InfoRow(title: "认证状态", value: store.authLabel, valueColor: authColor)
                InfoRow(title: "网络 / 电量", value: "\(networkType) · \(batteryLevel)")
                InfoRow(title: "App / iOS", value: "\(DeviceAPI.appVersion) / \(DeviceAPI.osVersion)")
            }

            Section {
                Toggle(isOn: Binding(
                    get: { queue.standbyEnabled },
                    set: { queue.setStandbyEnabled($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("后台值守")
                        Text("外呼队列运行时保持后台音频 · 随待命模式启停 · 系统可能中断")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("后台值守")
            } footer: {
                Text("开启后：进入总览 / 外呼页或 App 回前台会自动开始续跑队列，运行期间保持后台音频以跟踪通话、播放注入音频；关闭后只在手动点「开始自动外呼」后运行。iOS 不保证无限期后台运行：停止队列、音频被系统中断、系统资源压力或强制退出 App 时可能停止，回到前台会自动恢复。")
            }

            Section {
                InfoRow(
                    title: "注入权限",
                    value: audioTest.permission,
                    valueColor: audioTest.isPermissionGranted ? .green : .orange
                )
                InfoRow(
                    title: "通话可用",
                    value: audioTest.callAudioAvailable ? "检测到可用通话" : "尚未检测到可用通话",
                    valueColor: audioTest.callAudioAvailable ? .green : .secondary
                )
                Toggle("允许 App 音频进入通话", isOn: Binding(
                    get: { audioTest.injectionEnabled },
                    set: { audioTest.setInjection($0) }
                ))
                .disabled(!audioTest.isPermissionGranted)
                Button("检查并请求权限") {
                    Task { await audioTest.requestInjectionPermission() }
                }
                if audioTest.isPlaying {
                    Button("停止测试音频") { audioTest.stopBundledAudio() }
                } else {
                    Button("播放测试音频") { audioTest.playBundledAudio() }
                        .disabled(!audioTest.injectionEnabled)
                }
                if !audioTest.error.isEmpty {
                    Text(audioTest.error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                NavigationLink {
                    CallAudioTestView()
                } label: {
                    Label("通话观察与测试号码", systemImage: "waveform")
                }
            } header: {
                Text("通话音频测试")
            } footer: {
                Text("先在 设置 → 辅助功能 → 音频与视觉 → 通话中添加音频 打开允许开关；接通测试电话后授权并启用再播放。单次拨号测试与通话观察日志在二级页。")
            }

            Section("最近错误与事件") {
                if hasErrors {
                    if let heartbeat = store.lastHeartbeatError {
                        Text("心跳：\(heartbeat.title) — \(heartbeat.message)")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    if let action = store.lastActionError {
                        Text(action)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    if let queueError = queue.lastError {
                        Text("外呼：\(queueError)")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                } else if queue.logs.isEmpty {
                    Text("暂无错误与事件").foregroundStyle(.secondary)
                } else {
                    Text("暂无错误").font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(Array(queue.logs.prefix(3).enumerated()), id: \.offset) { _, entry in
                    Text(entry)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                NavigationLink {
                    EventLogView()
                } label: {
                    Label("查看完整事件日志", systemImage: "list.bullet.rectangle")
                }
            }

            if APIConfig.environment == .dev {
                Section("联调设置（Dev）") {
                    TextField("服务器地址，如 http://192.168.1.50:8000", text: $devAddress)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                    HStack {
                        Button("应用并保存") {
                            if let url = URL(string: devAddress), url.scheme != nil, url.host != nil {
                                APIConfig.devBaseURLOverride = url
                            }
                        }
                        .disabled(devAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                        Button("恢复默认") {
                            APIConfig.devBaseURLOverride = nil
                            devAddress = APIConfig.devBaseURL.absoluteString
                        }
                    }
                }
            }

            Section {
                DisclosureGroup("诊断信息") {
                    InfoRow(title: "注册时间", value: registeredAt)
                    InfoRow(title: "在线", value: onlineLabel)
                    InfoRow(title: "最近心跳", value: store.displayHeartbeat)
                    InfoRow(title: "最近更新", value: store.lastUpdatedAt?.formatted(date: .abbreviated, time: .standard) ?? "暂无")
                    InfoRow(title: "后台地址", value: APIConfig.baseURL.absoluteString)
                    InfoRow(title: "服务器心跳", value: store.info?.displayLastHeartbeat ?? "—")
                }
            } header: {
                Text("诊断信息")
            } footer: {
                Text("状态来源：后台 /me 与心跳响应，回退本地凭证 + 上次已知状态。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("设置与调试")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await store.retry() }
                } label: {
                    if store.busy {
                        ProgressView()
                    } else {
                        Text("刷新")
                    }
                }
                .disabled(store.busy || store.stage == .disabled)
            }
        }
        .onAppear {
            audioTest.refreshPermission()
            devAddress = APIConfig.devBaseURLOverride?.absoluteString ?? APIConfig.devBaseURL.absoluteString
            UIDevice.current.isBatteryMonitoringEnabled = true
            refreshBattery()
            startNetworkMonitoring()
            Task { await store.refreshDeviceInfo() }
        }
        .onDisappear {
            UIDevice.current.isBatteryMonitoringEnabled = false
            pathMonitor?.cancel()
            pathMonitor = nil
        }
    }

    // MARK: - 展示辅助

    private var deviceId: String {
        store.record?.deviceId ?? store.info?.deviceId ?? "—"
    }

    private var nameAndGroup: String {
        let name = store.info?.deviceName ?? store.record?.deviceName ?? "—"
        let group = store.info?.group ?? store.record?.group ?? "—"
        return "\(name) · \(group)"
    }

    private var statusLabel: String {
        switch store.stage {
        case .disabled:
            return "设备停用"
        case .active:
            return store.lastHeartbeatError == nil ? "已激活 · \(onlineLabel)" : "已激活 · 连接异常"
        case .activationRequired:
            return "需要激活"
        case .loading:
            return "判定中"
        }
    }

    private var statusColor: Color {
        switch store.stage {
        case .disabled:
            return .red
        case .active:
            return store.lastHeartbeatError == nil ? .green : .orange
        default:
            return .orange
        }
    }

    private var authColor: Color {
        if store.stage == .disabled { return .red }
        return store.authLabel == "有效" ? .green : .orange
    }

    private var onlineLabel: String {
        guard let online = store.info?.online else { return "—" }
        return online ? "在线" : "离线"
    }

    private var registeredAt: String {
        if let date = store.info?.registeredAtDate {
            return date.formatted(date: .abbreviated, time: .standard)
        }
        if let raw = store.info?.registeredAt { return raw }
        if let date = store.record?.activatedAt {
            return date.formatted(date: .abbreviated, time: .standard)
        }
        return "—"
    }

    private var hasErrors: Bool {
        store.lastHeartbeatError != nil || store.lastActionError != nil || queue.lastError != nil
    }

    // MARK: - 电量与网络类型

    private func refreshBattery() {
        let level = UIDevice.current.batteryLevel
        batteryLevel = level >= 0 ? "\(Int((level * 100).rounded()))%" : "未知"
    }

    private func startNetworkMonitoring() {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let description: String
            switch path.availableInterfaces.first?.type {
            case .wifi: description = "Wi-Fi"
            case .cellular: description = "蜂窝网络"
            default: description = path.status == .satisfied ? "其他网络" : "无网络"
            }
            DispatchQueue.main.async { networkType = description }
        }
        monitor.start(queue: DispatchQueue(label: "device.network.monitor"))
        pathMonitor = monitor
    }
}

#Preview {
    NavigationStack {
        SettingsDiagnosticsView()
            .environmentObject(DeviceStore())
            .environmentObject(CallTaskStore())
            .environmentObject(SmsPollingService())
            .environmentObject(CallAudioTestModel())
    }
}
