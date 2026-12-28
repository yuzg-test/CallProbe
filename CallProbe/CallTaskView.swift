import SwiftUI
import Foundation

/// 自动外呼任务页（App 侧）。
///
/// 开始/停止队列、展示当前任务与通话状态、展示配置（后台下发）、展示统计与事件日志。
/// 不修改 ContentView 的拨号与音频注入流程；本页只通过设备 Bearer 调用外呼队列接口。
struct CallTaskView: View {
    @EnvironmentObject private var store: DeviceStore
    @StateObject private var queue = CallTaskStore()

    var body: some View {
        List {
            Section {
                queueControl
            } header: {
                Text("自动外呼队列")
            }

            Section {
                if let item = queue.currentItem {
                    infoRow("当前任务", item.taskName)
                    infoRow("序号", "#\(item.seq) · 第 \(item.attempt) 次")
                    infoRow("当前号码", item.phone)
                } else {
                    Text("当前没有正在处理的号码。").foregroundStyle(.secondary)
                }
                infoRow("队列状态", queue.statusLine)
                if let error = queue.lastError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            } header: {
                Text("当前进度")
            }

            Section {
                infoRow("号码间隔", String(format: "%.1f 秒", queue.dialIntervalSeconds))
                infoRow("自动注入音频", queue.autoInjectAudio ? "开启" : "关闭")
                infoRow("注入音频", injectionAudioLabel)
                if queue.autoInjectAudio {
                    infoRow("音频状态", audioStatusLabel(queue.audioStatus))
                }
                infoRow("快捷指令拨号", queue.useShortcutDial ? "开启" : "关闭")
            } header: {
                Text("任务配置")
            } footer: {
                Text("配置由后台任务级下发，每次领取号码时更新。注入音频取后台音频库中的文件；未指定时播放内置默认音频。")
            }

            Section {
                HStack(spacing: 0) {
                    statCell("已拨", "\(queue.counts.dialed)")
                    statCell("已接通", "\(queue.counts.connected)", color: .green)
                    statCell("未接通", "\(queue.counts.unanswered)", color: .orange)
                }
                HStack(spacing: 0) {
                    statCell("失败", "\(queue.counts.failed)", color: .red)
                    statCell("跳过", "\(queue.counts.skipped)", color: .secondary)
                    statCell("接通率", String(format: "%.0f%%", queue.counts.connectRate))
                }
            } header: {
                Text("本次统计")
            } footer: {
                Text("统计为本次队列会话的本地计数，以服务器回传成功为准；完整任务统计与明细请在管理后台查看。")
            }

            Section {
                if queue.logs.isEmpty {
                    Text("暂无记录").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(queue.logs.enumerated()), id: \.offset) { _, entry in
                        Text(entry)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            } header: {
                Text("事件日志")
            }

            Section {
                Text("点击「开始」后，App 会自动领取号码并调起系统拨号。iOS 不允许第三方 App 直接拨打电话或跳过系统确认：每通电话都会弹出系统确认框，需要点一次「呼叫」，本 App 不会也无法绕过该限制。")
                Text("开启「快捷指令拨号」后，App 通过 shortcuts://run-shortcut 调起系统拨号，可能不弹确认框（需先在快捷指令 App 中创建名为「Dial」的快捷指令，动作为「电话」）。")
                Text("开启「自动注入音频」后，通话接通时自动开启注入模式并播放音频：任务指定了后台音频库文件则播放该文件，未指定时播放内置 MP3。指定了文件但下载失败时，本通跳过注入、不播内置音频，拨号与回传照常继续。")
                Text("若 75 秒内未检测到新拨出的通话（通常是在系统确认框点了取消），该号码会按「跳过」回传（不消耗尝试次数）并暂停队列。")
                Text("拨号后系统电话界面在前台，本 App 可能在后台被挂起；通话结束回到本 App 后，会自动回传该通结果并领取下一个号码。请保持本 App 在前台运行。")
                Text("接通/未接通由系统的 CXCallObserver 判断：通话连通（hasConnected）记为已接通并统计通话时长，未接通即结束记为未接通。")
            } header: {
                Text("使用说明")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .navigationTitle("自动外呼任务")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { queue.stop() }
    }

    // MARK: - 子视图

    private var queueControl: some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.stage == .disabled {
                Label("设备已被后台停用，无法领取外呼任务。", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            if queue.isRunning {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(queue.statusLine).font(.subheadline)
                }
                Button(role: .destructive) {
                    queue.stop()
                } label: {
                    Label("停止队列", systemImage: "stop.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            } else {
                Button {
                    queue.start()
                } label: {
                    Label("开始自动外呼", systemImage: "phone.arrow.up.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.stage != .active)
                Text("开始后自动领取号码 → 调起系统拨号 → 观察通话 → 回传结果 → 领取下一个。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 展示辅助

    private var injectionAudioLabel: String {
        guard let name = queue.injectionMp3Name, !name.isEmpty else { return "内置默认" }
        return name
    }

    private func audioStatusLabel(_ raw: String) -> String {
        switch raw {
        case "downloading": return "下载中…"
        case "ready": return "已就绪"
        case "failed": return "下载失败（本通跳过注入）"
        case "default": return "内置默认"
        default: return raw
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    private func statCell(_ title: String, _ value: String, color: Color = .primary) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.title3.monospacedDigit().weight(.semibold))
                .foregroundStyle(color)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

#Preview {
    NavigationStack {
        CallTaskView().environmentObject(DeviceStore())
    }
}