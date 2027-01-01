import SwiftUI

// MARK: - 底部 Tab 主框架

enum MainTab: Hashable {
    case overview, calls, sms, shortcuts, settings
}

/// 主界面：五个带文字标签的底部 Tab。
/// 总览默认选中；各 Tab 内各自包一层 NavigationStack，互不干扰返回栈。
struct MainTabView: View {
    @State private var selection: MainTab = .overview

    var body: some View {
        TabView(selection: $selection) {
            NavigationStack { DutyOverviewView(selectedTab: $selection) }
                .tabItem { Label("总览", systemImage: "square.grid.2x2") }
                .tag(MainTab.overview)
            NavigationStack { CallTaskView() }
                .tabItem { Label("外呼", systemImage: "phone.arrow.up.right") }
                .tag(MainTab.calls)
            NavigationStack { SmsTaskView() }
                .tabItem { Label("短信", systemImage: "message") }
                .tag(MainTab.sms)
            NavigationStack { ShortcutListView() }
                .tabItem { Label("快捷指令", systemImage: "bolt") }
                .tag(MainTab.shortcuts)
            NavigationStack { SettingsDiagnosticsView() }
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(MainTab.settings)
        }
    }
}

// MARK: - 共用展示组件

/// 状态圆点：颜色之外始终配合文字标签一起出现。
struct StatusDot: View {
    let color: Color

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 9, height: 9)
    }
}

/// 统计格（一屏 3 列的单项）。
struct MetricCell: Identifiable {
    let id: String
    let title: String
    let value: String
    let color: Color

    init(_ title: String, _ value: String, color: Color = .primary) {
        self.id = title
        self.title = title
        self.value = value
        self.color = color
    }
}

/// 本次统计网格（3 列，每行 3 个数字 + 标签）。
struct MetricGrid: View {
    let metrics: [MetricCell]

    private var rows: [[MetricCell]] {
        stride(from: 0, to: metrics.count, by: 3).map { start in
            Array(metrics[start..<min(start + 3, metrics.count)])
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 8) {
                    ForEach(row) { m in cell(m) }
                    if row.count < 3 {
                        ForEach(0..<(3 - row.count), id: \.self) { _ in
                            Color.clear.frame(maxWidth: .infinity)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func cell(_ m: MetricCell) -> some View {
        VStack(spacing: 4) {
            Text(m.value)
                .font(.title3.monospacedDigit().weight(.semibold))
                .foregroundStyle(m.color)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(m.title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

/// 左右两列的信息行（键 — 值）。
struct InfoRow: View {
    let title: String
    let value: String
    var valueColor: Color = .primary
    var mono: Bool = false

    init(title: String, value: String, valueColor: Color = .primary, mono: Bool = false) {
        self.title = title
        self.value = value
        self.valueColor = valueColor
        self.mono = mono
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
                .font(mono ? .system(.body, design: .monospaced) : .body)
                .textSelection(.enabled)
        }
    }
}

// MARK: - 队列阶段展示

extension CallPhase {
    /// 阶段文字标签（总览 / 外呼页共用）。
    var title: String {
        switch self {
        case .idle: return "空闲"
        case .requesting: return "领取中"
        case .waitingDial: return "准备拨号"
        case .dialing: return "拨号中"
        case .inCall: return "通话中"
        case .reporting: return "回传中"
        case .cooling: return "间隔等待"
        case .stopped: return "已停止"
        }
    }

    /// 阶段语义色：橙色等待/进行中、蓝色操作、红色停止、灰色空闲。
    var tint: Color {
        switch self {
        case .idle: return .secondary
        case .stopped: return .red
        case .inCall: return .orange
        case .requesting, .waitingDial, .dialing, .reporting, .cooling: return .blue
        }
    }
}

// MARK: - 格式化辅助

/// 手机号分组显示：11 位手机号显示为 3-4-4。
func prettyPhone(_ raw: String) -> String {
    let digits = raw.filter(\.isNumber)
    guard digits.count == 11 else { return raw }
    return "\(digits.prefix(3)) \(digits.dropFirst(3).prefix(4)) \(digits.dropFirst(7))"
}

/// 号码脱敏：保留前 3 后 4 位（不足 7 位原样返回）。
func maskedPhone(_ raw: String) -> String {
    let digits = raw.filter(\.isNumber)
    guard digits.count >= 7 else { return raw }
    return "\(digits.prefix(3))****\(digits.suffix(4))"
}

// MARK: - 状态总览（默认首页）

/// 值守总览：设备状态摘要、外呼队列与统计、队列摘要与最近事件。
/// 诊断信息与长日志不放在首屏（收在「设置与调试」）。
struct DutyOverviewView: View {
    @EnvironmentObject private var store: DeviceStore
    @EnvironmentObject private var queue: CallTaskStore
    @EnvironmentObject private var sms: SmsPollingService
    @Binding var selectedTab: MainTab

    var body: some View {
        List {
            Section {
                Button {
                    selectedTab = .settings
                } label: {
                    HStack(spacing: 8) {
                        StatusDot(color: deviceColor)
                        Text(deviceTitle)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                InfoRow(title: "最近心跳", value: store.displayHeartbeat)
            }

            Section("自动外呼队列") {
                queueCard
            }

            Section("本次统计") {
                MetricGrid(metrics: metrics)
            }

            Section("任务队列") {
                InfoRow(title: "本地缓存号码", value: "\(queue.cachedCount) 条")
                InfoRow(
                    title: "待上报 / 已上报",
                    value: "\(queue.pendingReportCount) 条 / \(queue.reportedCount) 条",
                    valueColor: queue.pendingReportCount > 0 ? .orange : .primary
                )
                InfoRow(title: "短信发送", value: smsSummary, valueColor: smsSummaryColor)
            }

            Section("最近事件") {
                if queue.logs.isEmpty {
                    Text("暂无事件记录").foregroundStyle(.secondary)
                } else {
                    Text(queue.logs[0])
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("值守总览")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("设备") { selectedTab = .settings }
            }
        }
    }

    // MARK: 队列卡片

    @ViewBuilder
    private var queueCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                StatusDot(color: queue.phase.tint)
                Text(queue.phase.title)
                    .font(.headline)
                    .foregroundStyle(queue.phase.tint)
                Spacer()
                Text(queue.isRunning ? "运行中" : "未运行")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let item = queue.currentItem {
                Text(taskLine(item))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(prettyPhone(item.phone))
                    .font(.title2.monospacedDigit().weight(.semibold))
                if let total = queue.taskTotal, total > 0 {
                    ProgressView(value: progressFraction(seq: item.seq, total: total))
                        .tint(queue.phase.tint)
                    Text(String(format: "任务进度 %.0f%%", progressFraction(seq: item.seq, total: total) * 100))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(queue.isRunning ? queue.statusLine : "队列未运行，点下方按钮开始。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let error = queue.lastError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            if queue.isRunning {
                Button(role: .destructive) {
                    queue.stop()
                } label: {
                    Label("停止队列", systemImage: "stop.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            } else {
                Button {
                    queue.start()
                } label: {
                    Label("开始自动外呼", systemImage: "phone.arrow.up.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(store.stage != .active)
            }
        }
        .padding(.vertical, 4)
    }

    private func taskLine(_ item: DeviceTaskItem) -> String {
        if let total = queue.taskTotal, total > 0 {
            return "\(item.taskName) · 第 \(item.seq) / \(total) 个"
        }
        return "\(item.taskName) · 第 \(item.seq) 个"
    }

    private func progressFraction(seq: Int, total: Int) -> Double {
        guard total > 0 else { return 0 }
        return min(max(Double(seq) / Double(total), 0), 1)
    }

    // MARK: 设备状态

    private var deviceTitle: String {
        let id = store.record?.deviceId ?? store.info?.deviceId ?? "—"
        switch store.stage {
        case .disabled:
            return "设备停用 · \(id)"
        case .active:
            return store.lastHeartbeatError == nil ? "设备在线 · \(id)" : "连接异常 · \(id)"
        default:
            return "未激活 · \(id)"
        }
    }

    private var deviceColor: Color {
        switch store.stage {
        case .disabled:
            return .red
        case .active:
            return store.lastHeartbeatError == nil ? .green : .orange
        default:
            return .orange
        }
    }

    // MARK: 统计与摘要

    private var metrics: [MetricCell] {
        let c = queue.counts
        return [
            MetricCell("已拨", "\(c.dialed)"),
            MetricCell("已接通", "\(c.connected)", color: .green),
            MetricCell("未接通", "\(c.unanswered)", color: .orange),
            MetricCell("失败", "\(c.failed)", color: .red),
            MetricCell("跳过", "\(c.skipped)", color: .secondary),
            MetricCell("接通率", String(format: "%.0f%%", c.connectRate))
        ]
    }

    private var smsSummary: String {
        if !sms.autoSendEnabled { return "自动发送已关闭" }
        let running = sms.isActive ? "轮询中" : "已暂停"
        return "\(running) · 本次已发送 \(sms.totalSent) 条"
    }

    private var smsSummaryColor: Color {
        if !sms.autoSendEnabled { return .secondary }
        return sms.isActive ? .green : .orange
    }
}

// MARK: - 事件日志（二级页）

/// 完整事件日志：外呼队列、通话跟踪、音频注入与本机操作事件（最近 50 条，最新在前）。
struct EventLogView: View {
    @EnvironmentObject private var queue: CallTaskStore

    var body: some View {
        List {
            if let error = queue.lastError {
                Section("最近错误") {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
            Section {
                if queue.logs.isEmpty {
                    Text("暂无事件记录").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(queue.logs.enumerated()), id: \.offset) { _, entry in
                        Text(entry)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            } header: {
                Text("事件日志（最近 \(queue.logs.count) 条）")
            } footer: {
                Text("记录外呼队列、通话跟踪、音频注入与本机操作事件，最多保留最近 50 条；完整统计与历史请在管理后台查看。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("事件日志")
        .navigationBarTitleDisplayMode(.inline)
    }
}
