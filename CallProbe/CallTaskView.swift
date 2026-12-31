import SwiftUI
import Foundation
import UIKit

/// 自动外呼任务页（App 侧）。
///
/// 待命模式 / 手动开始、批量缓存队列、离线待上报、展示当前状态与事件日志。
/// 队列对象由 App 持有（CallTaskStore），离开页面后在待命模式下仍可继续运行。
struct CallTaskView: View {
    @EnvironmentObject private var store: DeviceStore
    @EnvironmentObject private var queue: CallTaskStore
    @State private var showClearConfirm = false

    var body: some View {
        List {
            Section {
                Toggle("待命模式（自动拉取号码并拨号）", isOn: Binding(
                    get: { queue.standbyEnabled },
                    set: { queue.setStandbyEnabled($0) }
                ))
                Text(queue.standbyEnabled
                     ? "已开启：进入本页 / App 回到前台自动开始；关闭后只在点「开始自动外呼」后运行。队列运行中暂无号码或网络异常时每 10 秒自动重试，直到手动点「停止队列」。"
                     : "已关闭：只在点「开始自动外呼」后运行；运行中暂无号码或网络异常时同样每 10 秒自动重试，直到手动点「停止队列」。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("运行方式")
            }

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
                infoRow("本地缓存号码", "\(queue.cachedCount) 条")
                infoRow("待上报结果", "\(queue.pendingReportCount) 条")
                infoRow("已上报", "\(queue.reportedCount) 条")
                if let error = queue.lastError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            } header: {
                Text("当前进度")
            }

            Section {
                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Label("清理本地缓存与待上报", systemImage: "trash")
                }
                .disabled(queue.cachedCount == 0 && queue.pendingReportCount == 0 && !queue.isRunning)
                Text("清空本地缓存的号码与待上报结果并停止队列。App 冷启动时也会自动丢弃超过 15 分钟的旧缓存号码和超过 30 分钟的待上报结果，不会自动执行上次遗留的任务。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("清理")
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
                Text("配置由后台任务级下发，每次领取时更新；一次领取多少条由后台任务配置决定（默认 1，可设 3/5/7/10）。注入音频取后台音频库中的文件；未指定时播放内置默认音频。")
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
                Text("统计为本次运行的本地计数；回传失败的会暂存待上报，网络恢复后自动补报。完整统计与明细请在管理后台查看。")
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
                Text("开启「快捷指令拨号」后，App 通过 shortcuts://x-callback-url/run-shortcut 调起系统拨号，可能不弹确认框（需先安装名为「Dial」的快捷指令，可在「快捷指令」页从后台拉取安装）；快捷指令执行完会自动回到本 App，不会停留在「快捷指令」界面。")
                Text("开启「自动注入音频」后，通话接通时自动开启注入模式并播放音频：任务指定了后台音频库文件则播放该文件，未指定时播放内置 MP3。指定了文件但下载失败时，本通跳过注入、不播内置音频，拨号与回传照常继续。")
                Text("若 75 秒内未检测到新拨出的通话（通常是在系统确认框点了取消），该号码会按「跳过」回传（不消耗尝试次数）。")
                Text("批量领取的号码缓存在本地，网络不好时仍可继续拨打缓存里的号码，结果先存本地、网络恢复后自动补报。拨号后系统电话界面在前台，本 App 通过后台音频保活保持运行：持续跟踪通话状态、接通时播放注入音频，挂断后自动回传并拨下一个。通话接管音频导致会话被系统中断时，App 会自动重新激活会话并续播注入音频，无需切回前台。")
                Text("接通/未接通由系统的 CXCallObserver 判断：通话连通（hasConnected）记为已接通并统计通话时长，未接通即结束记为未接通。")
            } header: {
                Text("使用说明")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .navigationTitle("自动外呼任务")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("清理本地缓存？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清理", role: .destructive) { queue.clearLocalCache() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空 \(queue.cachedCount) 条缓存号码和 \(queue.pendingReportCount) 条待上报结果，并停止队列。")
        }
        .onAppear { queue.autoStartIfNeeded() }
        .onChange(of: store.stage) { _, newStage in
            if newStage == .active { queue.autoStartIfNeeded() }
        }
        .onDisappear {
            // 待命模式下离开页面不停止队列；手动模式保持原行为（离开即停）
            if !queue.standbyEnabled { queue.stop() }
        }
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
                if queue.standbyEnabled {
                    Text("待命模式开启中：手动停止后不会自动重启；重新打开待命开关或点下方按钮可恢复。").font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Button {
                    queue.start()
                } label: {
                    Label("开始自动外呼", systemImage: "phone.arrow.up.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.stage != .active)
                Text("开始后按后台任务配置批量领取号码缓存到本地 → 调起系统拨号 → 观察通话 → 回传结果 → 缓存用完再领取下一批。")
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

// MARK: - 快捷指令页（后台发布 → App 拉取 → 文件下载导入 / iCloud 链接导入）

struct ShortcutListView: View {
    @EnvironmentObject private var store: DeviceStore
    @EnvironmentObject private var sms: SmsPollingService
    @State private var items: [DeviceShortcutItem] = []
    @State private var loading = false
    @State private var errorText: String?
    @State private var notice: String?
    @State private var exportingFile: ShortcutExportFile?
    @State private var pastedLink: String = ""

    private let api = DeviceShortcutAPI()

    /// 快捷指令「自动挂断」取等待秒数的地址（本机设备编号 + 回调令牌，令牌与短信上报相同）
    private var hangupDelayURL: String {
        let base = APIConfig.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let code = store.record?.deviceId ?? "<本机设备编号>"
        return "\(base)/api/v1/devices/call-tasks/hangup-delay?deviceCode=\(code)&token=\(SmsInboundConfig.webhookToken)"
    }

    struct ShortcutExportFile: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        List {
            Section {
                infoRow("本机设备编号", store.record?.deviceId ?? "—")
                Text("本 App 已提供原生动作「短信上报」，无需再在快捷指令里拼接 URL、Token 或设备编号（上报时自动携带本机设备编号）：")
                Text("1. 打开系统「快捷指令」App → 自动化 → + → 选「信息」（收到信息时）。\n2. 运行方式选「立即运行」；iOS 26 在自动化详情里打开「锁屏时允许运行」。\n3. 添加动作：搜索「短信上报」（CallProbe）→ 「号码」选快捷指令输入的「发件人」，「正文」选快捷指令输入的「内容」，「收到时间」选「当前日期」（保证会话内按实际收到时间排序）。\n4. 保存。收到短信后 App 会在后台直接上报，不需要打开本 App。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("收短信自动上报（推荐用 App 动作「短信上报」）")
            }

            Section {
                Text("Dial 快捷指令改成「播完音频自动挂断」：在「致电」后加等待与断网动作（Wi‑Fi 通话断开 Wi‑Fi 即挂断）：")
                Text("1. 致电 → 快捷指令输入（号码）\n2. 获取 URL 内容：下方「挂断等待地址」（GET，返回 JSON）\n3. 获取词典值：键填 delaySeconds\n4. 如果 delaySeconds 大于 0：\n   · 等待 delaySeconds 秒\n   · 设定飞行模式 → 打开\n   · 设定无线局域网 → 关闭\n   · 等待 2 秒\n   · 设定无线局域网 → 打开\n   · 设定飞行模式 → 关闭\n5. 结束（快捷指令完成后自动回到本 App）")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("挂断等待地址")
                    .font(.footnote.weight(.medium))
                Text(hangupDelayURL)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } header: {
                Text("自动挂断（Dial 快捷指令）")
            } footer: {
                Text("地址返回「音频时长 + 3 秒」（音频时长由 App 下载缓存后上报后台）；任务未开启注入音频或没在拨号时会返回 0，此时不执行断网。断网瞬间网络会断 2 秒左右，回传自动重试补报。")
            }

            Section {
                if loading && items.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在从后台拉取快捷指令…").foregroundStyle(.secondary)
                    }
                } else if let errorText, items.isEmpty {
                    Text(errorText).foregroundStyle(.red)
                } else if items.isEmpty {
                    Text("后台还没有发布快捷指令。请先在管理后台「快捷指令」页添加并发布 Dial / SendSMS。")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(items) { item in
                        shortcutRow(item)
                    }
                }
                if let notice {
                    Text(notice).font(.footnote).foregroundStyle(.green)
                }
            } header: {
                Text("后台已发布的快捷指令")
            } footer: {
                Text("「从服务器下载并导入」：下载 .shortcut 文件后选择用「快捷指令」打开并点「添加」；「iCloud 链接」：直接跳转快捷指令 App 的添加页。装好 Dial 后外呼可少一次系统确认；装好 SendSMS 后 App 才能自动发出后台回复与问候。")
            }

            Section {
                Toggle("自动发送待发短信", isOn: Binding(
                    get: { sms.autoSendEnabled },
                    set: { sms.setAutoSendEnabled($0) }
                ))
                infoRow("短信发送轮询", sms.lastEvent)
                infoRow("本次已发出", "\(sms.totalSent) 条")
            } header: {
                Text("短信发送（每 5 秒领取 1 条待发短信，经 SendSMS 快捷指令发出）")
            } footer: {
                Text("后台人工回复与自动问候进入待发队列后，由本页轮询通过 SendSMS 快捷指令发出；每次只领 1 条，发出后立即回执，不会重复下发。关闭上面的开关可暂停自动发送。收短信建议直接用上方 App 动作「短信上报」。")
            }

            Section {
                TextField("粘贴 iCloud 链接（https://www.icloud.com/shortcuts/...）", text: $pastedLink)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    openPastedLink()
                } label: {
                    Label("用 iCloud 链接导入", systemImage: "link")
                }
                .disabled(pastedLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("手动粘贴 iCloud 链接导入")
            } footer: {
                Text("在 iPhone「快捷指令」App 里打开某个快捷指令 → 分享 → 拷贝 iCloud 链接，把链接粘贴到这里即可跳转到添加页。")
            }

            Section {
                Button {
                    Task { await load() }
                } label: {
                    Label("刷新列表", systemImage: "arrow.clockwise")
                }
                .disabled(loading)
            } footer: {
                Text("若导入后点开提示「没有找到快捷指令」，请回到本页确认 Dial / SendSMS 已安装且名称一致。")
            }
        }
        .navigationTitle("快捷指令")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .sheet(item: $exportingFile) { file in
            ShareSheet(items: [file.url])
        }
    }

    @ViewBuilder
    private func shortcutRow(_ item: DeviceShortcutItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.title).font(.headline)
                Spacer()
                Text("v\(item.version)").font(.caption).foregroundStyle(.secondary)
            }
            Text(item.name)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
            if let desc = item.description, !desc.isEmpty {
                Text(desc).font(.footnote).foregroundStyle(.secondary)
            }
            if item.hasFile {
                Button {
                    Task { await downloadAndImport(item) }
                } label: {
                    Label("从服务器下载并导入（\(item.fileName ?? "\(item.name).shortcut")）", systemImage: "arrow.down.doc")
                }
                .buttonStyle(.bordered)
            }
            if let link = item.icloudUrl, !link.isEmpty, let url = URL(string: link) {
                Button {
                    UIApplication.shared.open(url)
                } label: {
                    Label("打开 iCloud 链接安装", systemImage: "link")
                }
                .buttonStyle(.bordered)
            }
            if !item.hasFile && (item.icloudUrl ?? "").isEmpty {
                Text("后台尚未提供文件或 iCloud 链接").font(.footnote).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
    }

    private func load() async {
        loading = true
        errorText = nil
        defer { loading = false }
        do {
            items = try await api.list()
        } catch {
            errorText = (error as? APIError)?.message ?? error.localizedDescription
        }
    }

    private func openPastedLink() {
        let raw = pastedLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            notice = nil
            errorText = "链接格式不正确，需以 https:// 开头"
            return
        }
        errorText = nil
        UIApplication.shared.open(url)
    }

    private func downloadAndImport(_ item: DeviceShortcutItem) async {
        notice = nil
        errorText = nil
        do {
            let data = try await api.downloadFile(id: item.id)
            let rawName = item.fileName?.isEmpty == false ? item.fileName! : "\(item.name).shortcut"
            let safeName = rawName.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\\", with: "_")
            let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(item.id)-\(safeName)")
            try data.write(to: fileURL, options: .atomic)
            exportingFile = ShortcutExportFile(url: fileURL)
            notice = "已下载 \(safeName)（\(data.count) 字节），在分享面板选择「快捷指令」并点添加。"
        } catch {
            errorText = (error as? APIError)?.message ?? error.localizedDescription
        }
    }
}

/// UIKit 分享/打开方式面板：用于把下载的 .shortcut 文件交给「快捷指令」App 导入。
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

#Preview {
    NavigationStack {
        CallTaskView()
            .environmentObject(DeviceStore())
            .environmentObject(CallTaskStore())
    }
}
