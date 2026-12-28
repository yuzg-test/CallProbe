import SwiftUI
import Network

/// 设备状态页（阶段 4）。
///
/// 展示：设备编号、名称、分组、App 版本、认证状态、服务器连接状态、
/// 最近心跳时间、最近更新时间、电量和网络类型。
/// 能区分：已激活 / 连接异常 / 认证失效（回激活页）/ 设备停用。
///
/// 页面来源约定：状态由后台响应 + 本地凭证推导，`stateSourceLabel` 与
/// 「最近更新」时间标明来源，满足「状态来源和最近更新时间可辨认」。
struct DeviceStatusView: View {
    @EnvironmentObject private var store: DeviceStore
    @State private var devAddress = ""
    @State private var networkType = "检测中…"
    @State private var pathMonitor: NWPathMonitor?

    var body: some View {
        List {
            Section {
                stateRow
            } header: { Text("当前状态") }

            Section(header: Text("设备")) {
                infoRow("设备编号", store.record?.deviceId ?? "—")
                infoRow("设备名称", store.info?.deviceName ?? store.record?.deviceName ?? "—")
                infoRow("分组", store.info?.group ?? store.record?.group ?? "—")
                infoRow("注册时间", store.info?.registeredAtDate.map { $0.formatted(date: .abbreviated, time: .standard) } ?? store.info?.registeredAt ?? "—")
                infoRow("在线", onlineLabel)
            }

            Section(header: Text("App 与后台")) {
                infoRow("App 版本", DeviceAPI.appVersion)
                infoRow("系统版本", "iOS \(DeviceAPI.osVersion)")
                infoRow("认证状态", store.authLabel)
                infoRow("连接状态", store.connectionLabel)
                infoRow("最近心跳", store.displayHeartbeat)
                infoRow("最近更新", store.lastUpdatedAt?.formatted(date: .abbreviated, time: .standard) ?? "暂无")
                infoRow("后台地址", APIConfig.baseURL.absoluteString)
            }

            Section(header: Text("本机")) {
                infoRow("电量", batteryLabel)
                infoRow("网络类型", networkType)
            }

            if let error = store.lastHeartbeatError {
                Section(header: Text("连接异常详情")) {
                    Label("\(error.title)：\(error.message)", systemImage: "wifi.exclamationmark")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            if let actionError = store.lastActionError, actionError != store.lastHeartbeatError?.message {
                Section(header: Text("最近操作错误")) {
                    Text(actionError).font(.footnote).foregroundStyle(.red)
                }
            }

            Section {
                Button {
                    Task { await store.retry() }
                } label: {
                    if store.busy {
                        HStack { ProgressView(); Text("刷新中…") }
                    } else {
                        Text("刷新设备信息")
                    }
                }
                .disabled(store.busy || store.stage == .disabled)
            }

            Section {
                NavigationLink {
                    Text("返回上一级即为通话观察测试主界面。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } label: {
                    Label("返回通话观察测试", systemImage: "phone")
                }
                if store.stage == .disabled {
                    Text("设备已被后台停用：信息请求与心跳已停止，拨号与音频测试不受影响。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text("心跳仅在前台运行：进入前台立即一次，前台期间每 \(Int(APIConfig.heartbeatInterval)) 秒一次；进入后台只尝试一次，不保证送达。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // 仅 Dev 环境：联调地址覆盖，换 Windows 主机 IP 不用改代码重编。
            if APIConfig.environment == .dev {
                Section(header: Text("联调设置（Dev）")) {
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
        }
        .navigationTitle("设备状态")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            devAddress = APIConfig.devBaseURLOverride?.absoluteString ?? APIConfig.devBaseURL.absoluteString
            UIDevice.current.isBatteryMonitoringEnabled = true
            startNetworkMonitoring()
            Task { await store.refreshDeviceInfo() }
        }
        .onDisappear {
            UIDevice.current.isBatteryMonitoringEnabled = false
            pathMonitor?.cancel()
            pathMonitor = nil
        }
    }

    // MARK: - 子视图

    @ViewBuilder
    private var stateRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(stateColor)
                    .frame(width: 10, height: 10)
                Text(store.stateSummary)
                    .font(.headline)
            }
            Text("状态来源：\(stateSourceLabel)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private var stateColor: Color {
        switch store.stage {
        case .loading: return .gray
        case .activationRequired: return .orange
        case .active: return store.lastHeartbeatError == nil ? .green : .orange
        case .disabled: return .red
        }
    }

    private var stateSourceLabel: String {
        if store.stage == .disabled { return "后台 /me 或心跳响应（status=disabled）" }
        if store.lastUpdatedAt != nil { return "最近一次后台请求响应" }
        return "本地凭证 + 上次已知状态"
    }

    private var onlineLabel: String {
        guard let online = store.info?.online else { return "—" }
        return online ? "在线" : "离线"
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .textSelection(.enabled)
                .multilineTextAlignment(.trailing)
        }
    }

    private var batteryLabel: String {
        let level = UIDevice.current.batteryLevel
        guard level >= 0 else { return "未知" }
        return "\(Int((level * 100).rounded()))%"
    }

    // MARK: - 网络类型

    private func startNetworkMonitoring() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let description: String
            switch path.availableInterfaces.first?.interfaceType {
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
    NavigationStack { DeviceStatusView().environmentObject(DeviceStore()) }
}