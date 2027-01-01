import SwiftUI
import Foundation
import UIKit

/// 自动外呼任务页（App 侧，底部 Tab「外呼」）。
///
/// 待命模式 / 手动开始、批量缓存队列、离线待上报、展示当前状态与统计。
/// 队列对象由 App 持有（CallTaskStore），离开页面后在待命模式下仍可继续运行。
/// 完整事件日志在右上「日志」二级页；任务配置与使用说明折叠展示。
struct CallTaskView: View {
    @EnvironmentObject private var store: DeviceStore
    @EnvironmentObject private var queue: CallTaskStore
    @State private var showClearConfirm = false

    var body: some View {
        List {
            Section {
                queueCard
            } header: {
                Text("队列运行")
            }

            Section {
                Toggle(isOn: Binding(
                    get: { queue.standbyEnabled },
                    set: { queue.setStandbyEnabled($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("待命模式")
                        Text(queue.standbyEnabled
                             ? "开启：进入本页 / App 回前台自动开始；没有新号码时每 10 秒重试。"
                             : "关闭：只在点「开始自动外呼」后运行；运行中无号码时每 10 秒重试。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("运行方式")
            } footer: {
                Text("队列运行期间保持后台音频以跟踪通话（随待命模式启停）。待命关闭时，离开页面即停止队列。")
            }

            Section("进度与数据") {
                InfoRow(title: "任务进度", value: progressText)
                InfoRow(title: "本地缓存", value: "\(queue.cachedCount) 条号码")
                InfoRow(
                    title: "待上报结果",
                    value: "\(queue.pendingReportCount) 条",
                    valueColor: queue.pendingReportCount > 0 ? .orange : .primary
                )
                InfoRow(title: "已上报结果", value: "\(queue.reportedCount) 条")
            }

            Section("本次统计") {
                MetricGrid(metrics: metrics)
            }

            Section {
                InfoRow(title: "号码间隔", value: String(format: "%.1f 秒", queue.dialIntervalSeconds))
                InfoRow(title: "自动注入音频", value: queue.autoInjectAudio ? "开启" : "关闭")
                InfoRow(title: "注入音频", value: injectionAudioLabel)
                if queue.autoInjectAudio {
                    InfoRow(title: "音频状态", value: audioStatusLabel(queue.audioStatus))
                }
                InfoRow(title: "拨号方式", value: queue.useShortcutDial ? "快捷指令（Dial）" : "系统电话")
            } header: {
                Text("任务配置")
            } footer: {
                Text("配置由后台任务级下发，每次领取时更新；一次领取多少条由后台任务配置决定（默认 1，可设 3/5/7/10）。注入音频取后台音频库中的文件；未指定时播放内置默认音频。")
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
                DisclosureGroup("使用说明") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("• 点击「开始」后，App 会自动领取号码并调起系统拨号。iOS 不允许第三方 App 直接拨打电话或跳过系统确认：系统电话方式每通会弹确认框，需要点一次「呼叫」，本 App 不会也无法绕过该限制。")
                        Text("• 开启「快捷指令拨号」后，App 通过 shortcuts://x-callback-url/run-shortcut 调起名为「Dial」的快捷指令拨号，可能不弹确认框（需先在「快捷指令」页安装 Dial）；快捷指令执行完会自动回到本 App。")
                        Text("• 开启「自动注入音频」后，通话接通时自动开启注入模式并播放音频：任务指定了后台音频库文件则播放该文件，未指定时播放内置 MP3。指定了文件但下载失败时，本通跳过注入、不播内置音频，拨号与回传照常继续。")
                        Text("• 若 75 秒内未检测到新拨出的通话（通常是在系统确认框点了取消），该号码会按「跳过」回传（不消耗尝试次数）。")
                        Text("• 批量领取的号码缓存在本地，网络不好时仍可继续拨打缓存里的号码，结果先存本地、网络恢复后自动补报。拨号后系统电话界面在前台，本 App 通过后台音频保活保持运行：持续跟踪通话状态、接通时播放注入音频、挂断后自动回传并拨下一个。")
                        Text("• 接通/未接通由系统 CXCallObserver 判断：通话连通（hasConnected）记为已接通并统计通话时长，未接通即结束记为未接通。")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("外呼任务")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    EventLogView()
                } label: {
                    Text("日志")
                }
            }
        }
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

    // MARK: - 队列卡片

    @ViewBuilder
    private var queueCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.stage == .disabled {
                Label("设备已被后台停用，无法领取外呼任务。", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            HStack(spacing: 8) {
                StatusDot(color: queue.phase.tint)
                Text(queue.phase.title)
                    .font(.headline)
                    .foregroundStyle(queue.phase.tint)
                Spacer()
                Text(queue.isRunning ? queue.statusLine : "未运行")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            if let item = queue.currentItem {
                Text(item.taskName)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let total = queue.taskTotal, total > 0 {
                    Text("第 \(item.seq) 个 · 共 \(total) 个")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(prettyPhone(item.phone))
                    .font(.title2.monospacedDigit().weight(.semibold))
                InfoRow(title: "当前阶段", value: queue.statusLine, valueColor: queue.phase.tint)
            } else {
                Text(queue.isRunning ? "等待下一个号码…" : "当前没有正在处理的号码。")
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
                if queue.standbyEnabled {
                    Text("待命模式开启中：手动停止后不会自动重启；重新打开待命开关或点上方按钮可恢复。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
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
                Text("开始后按后台任务配置批量领取号码缓存到本地 → 调起系统拨号 → 观察通话 → 回传结果 → 缓存用完再领取下一批。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - 展示辅助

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

    private var progressText: String {
        guard let item = queue.currentItem else { return "—" }
        if let total = queue.taskTotal, total > 0 {
            return "\(item.seq) / \(total)"
        }
        return "第 \(item.seq) 个"
    }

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
}

// MARK: - 快捷指令页（设备所需 / 后台发布 / 手动安装）

/// 快捷指令页（底部 Tab「快捷指令」）：
/// 先呈现设备依赖的 Dial / SendSMS 状态，再展示后台发布列表与手动 iCloud 链接导入入口；
/// 「自动挂断（Dial 快捷指令）」步骤折叠收在页面底部（含本机挂断等待地址）。
struct ShortcutListView: View {
    @EnvironmentObject private var store: DeviceStore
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
                requiredShortcutLink(name: "Dial", subtitle: "外呼任务快捷指令拨号", systemImage: "phone.arrow.up.right", tint: .blue)
                requiredShortcutLink(name: "SendSMS", subtitle: "发送后台待发短信", systemImage: "envelope", tint: .green)
            } header: {
                Text("设备所需快捷指令")
            } footer: {
                Text("App 按名称调用快捷指令：Dial 用于外呼拨号，SendSMS 用于发送后台待发短信。名称必须与后台发布的一致。")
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
                Text("后台发布")
            } footer: {
                Text("「从服务器下载并导入」：下载 .shortcut 文件后选择用「快捷指令」打开并点「添加」；「iCloud 链接」：直接跳转快捷指令 App 的添加页。导入时系统会显示分享面板，不可自定义。")
            }

            Section {
                TextField("粘贴 iCloud 快捷指令链接", text: $pastedLink)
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
                Text("手动安装")
            } footer: {
                Text("在 iPhone「快捷指令」App 里打开某个快捷指令 → 分享 → 拷贝 iCloud 链接，把链接粘贴到这里即可跳转到添加页。若导入后点开提示「没有找到快捷指令」，请回到本页确认 Dial / SendSMS 已安装且名称一致。")
            }

            Section {
                DisclosureGroup("自动挂断（Dial 快捷指令步骤）") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Dial 快捷指令改成「播完音频自动挂断」（Wi‑Fi 通话断开 Wi‑Fi 即挂断）：\n1. 获取挂断等待秒数：在动作搜索里选 CallProbe →「获取挂断等待秒数」（无需参数，自动带本机设备编号与令牌）\n2. 致电 → 快捷指令输入（号码）\n3. 如果「挂断等待秒数」大于 0：\n   · 等待「挂断等待秒数」秒\n   · 设定飞行模式 → 打开\n   · 设定无线局域网 → 关闭\n   · 等待 2 秒\n   · 设定无线局域网 → 打开\n   · 设定飞行模式 → 关闭\n4. 结束（快捷指令完成后自动回到本 App）")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text("备选：旧方式手动获取（升级 App 后直接用上面的动作即可）")
                            .font(.footnote.weight(.medium))
                        Text(hangupDelayURL)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(.top, 4)
                }
            } header: {
                Text("自动挂断说明")
            } footer: {
                Text("「获取挂断等待秒数」返回「音频时长 + 3 秒」（音频时长在后台上传音频时解析，设备下载后也会上报校正）；任务未开启注入音频或没在拨号时返回 0，此时不执行断网。断网瞬间网络会断 2 秒左右，回传自动重试补报。旧版 App 或动作未出现时，可用下方地址配「获取 URL 内容 → 获取词典值 delaySeconds」。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("快捷指令")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await load() }
                } label: {
                    if loading {
                        ProgressView()
                    } else {
                        Text("刷新")
                    }
                }
                .disabled(loading)
            }
        }
        .task { await load() }
        .sheet(item: $exportingFile) { file in
            ShareSheet(items: [file.url])
        }
    }

    // MARK: - 子视图

    private func requiredShortcutLink(name: String, subtitle: String, systemImage: String, tint: Color) -> some View {
        NavigationLink {
            ShortcutInstallView(name: name, subtitle: subtitle, systemImage: systemImage, tint: tint)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
                    .frame(width: 32, height: 32)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.subheadline.weight(.semibold))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if loading && items.isEmpty {
                    Text("检查中").font(.caption).foregroundStyle(.secondary)
                } else if published(name) == nil {
                    Text("后台未发布").font(.caption).foregroundStyle(.orange)
                } else {
                    Text("后台已发布").font(.caption).foregroundStyle(.green)
                }
            }
        }
    }

    private func published(_ name: String) -> DeviceShortcutItem? {
        items.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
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
            if let updated = ServerDates.parse(item.updatedAt) {
                Text("最近更新 \(updated.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let desc = item.description, !desc.isEmpty {
                Text(desc).font(.footnote).foregroundStyle(.secondary)
            }
            if item.hasFile {
                Button {
                    Task { await downloadAndImport(item) }
                } label: {
                    Label("从服务器下载并导入（\(item.fileName ?? "\(item.name).shortcut")）", systemImage: "arrow.down.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            if let link = item.icloudUrl, !link.isEmpty, let url = URL(string: link) {
                Button {
                    UIApplication.shared.open(url)
                } label: {
                    Label("打开 iCloud 链接安装", systemImage: "link")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            if !item.hasFile && (item.icloudUrl ?? "").isEmpty {
                Text("后台尚未提供文件或 iCloud 链接").font(.footnote).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 数据与操作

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

/// 设备所需快捷指令的安装页：只显示后台发布列表中同名的条目及导入按钮。
private struct ShortcutInstallView: View {
    let name: String
    let subtitle: String
    let systemImage: String
    let tint: Color

    @State private var items: [DeviceShortcutItem] = []
    @State private var loading = false
    @State private var errorText: String?
    @State private var notice: String?
    @State private var exportingFile: ShortcutListView.ShortcutExportFile?

    private let api = DeviceShortcutAPI()

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: systemImage)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(tint)
                        .frame(width: 36, height: 36)
                        .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.headline)
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }

            Section {
                if loading && items.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在从后台拉取…").foregroundStyle(.secondary)
                    }
                } else if let errorText, items.isEmpty {
                    Text(errorText).foregroundStyle(.red)
                } else if let item = items.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                    detail(item)
                } else {
                    Text("后台尚未发布名为「\(name)」的快捷指令。请联系管理员在管理后台「快捷指令」页发布。")
                        .foregroundStyle(.secondary)
                }
                if let notice {
                    Text(notice).font(.footnote).foregroundStyle(.green)
                }
            } header: {
                Text("后台发布")
            } footer: {
                Text("导入 .shortcut 文件时系统会显示分享面板，选择「快捷指令」并点添加；名称必须为 \(name)。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .sheet(item: $exportingFile) { file in
            ShareSheet(items: [file.url])
        }
    }

    @ViewBuilder
    private func detail(_ item: DeviceShortcutItem) -> some View {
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
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            if let link = item.icloudUrl, !link.isEmpty, let url = URL(string: link) {
                Button {
                    UIApplication.shared.open(url)
                } label: {
                    Label("打开 iCloud 链接安装", systemImage: "link")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            if !item.hasFile && (item.icloudUrl ?? "").isEmpty {
                Text("后台尚未提供文件或 iCloud 链接").font(.footnote).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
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

    private func downloadAndImport(_ item: DeviceShortcutItem) async {
        notice = nil
        errorText = nil
        do {
            let data = try await api.downloadFile(id: item.id)
            let rawName = item.fileName?.isEmpty == false ? item.fileName! : "\(item.name).shortcut"
            let safeName = rawName.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\\", with: "_")
            let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(item.id)-\(safeName)")
            try data.write(to: fileURL, options: .atomic)
            exportingFile = ShortcutListView.ShortcutExportFile(url: fileURL)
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
