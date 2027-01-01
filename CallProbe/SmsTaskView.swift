import SwiftUI

/// 短信任务页：下行（后台待发短信自动发送）与上行（收到短信自动上报）分开呈现。
struct SmsTaskView: View {
    @EnvironmentObject private var sms: SmsPollingService
    @State private var showHelp = false

    var body: some View {
        List {
            Section {
                Toggle("自动发送待发短信", isOn: Binding(
                    get: { sms.autoSendEnabled },
                    set: { sms.setAutoSendEnabled($0) }
                ))
                InfoRow(title: "轮询状态", value: pollingLabel, valueColor: pollingColor)
                InfoRow(title: "本次已发送", value: "\(sms.totalSent) 条", valueColor: sms.totalSent > 0 ? .green : .primary)
                InfoRow(title: "发送方式", value: "SendSMS 快捷指令")
                InfoRow(title: "最近状态", value: sms.lastEvent)
            } header: {
                Text("发出短信")
            } footer: {
                Text("每 5 秒向后台领取 1 条待发短信，经「SendSMS」快捷指令发出并回执；超过 30 分钟未发出的旧消息会自动放弃，避免重复打扰。App 只在前台轮询。")
            }

            Section {
                if sms.recentSends.isEmpty {
                    Text("暂无发送记录").foregroundStyle(.secondary)
                } else {
                    ForEach(sms.recentSends) { item in
                        recentSendRow(item)
                    }
                }
            } header: {
                Text("最近发送")
            } footer: {
                Text("仅在本机保留最近 \(SmsPollingService.recentLimit) 条（号码已脱敏），完整记录见管理后台。")
            }

            Section {
                stepRow(1, "在「快捷指令」创建「收到信息」自动化")
                stepRow(2, "添加 CallProbe「短信上报」动作")
                stepRow(3, "选发件人或内容条件并保存")
                DisclosureGroup("详细设置步骤（含「收到时间」）") {
                    Text(detailedSteps)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } header: {
                Text("收到短信 · 自动上报")
            } footer: {
                Text("短信由系统快捷指令收发，CallProbe 管理队列和回执，不直接读取短信。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("短信任务")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("说明") { showHelp = true }
            }
        }
        .sheet(isPresented: $showHelp) {
            SmsHelpSheet()
        }
    }

    // MARK: - 子视图

    private var pollingLabel: String {
        if !sms.autoSendEnabled { return "已关闭" }
        return sms.isActive ? "运行中" : "已暂停"
    }

    private var pollingColor: Color {
        if !sms.autoSendEnabled { return .secondary }
        return sms.isActive ? .green : .orange
    }

    private var detailedSteps: String {
        "1. 打开系统「快捷指令」App → 自动化 → + → 选「信息」（收到信息时）。\n2. 运行方式选「立即运行」；iOS 26 在自动化详情里打开「锁屏时允许运行」。\n3. 添加动作：搜索「短信上报」（CallProbe）→「号码」选快捷指令输入的「发件人」，「正文」选快捷指令输入的「内容」，「收到时间」选「当前日期」（保证会话内按实际收到时间排序）。\n4. 保存。收到短信后 App 会在后台直接上报，不需要打开本 App。"
    }

    private func recentSendRow(_ item: RecentSmsSend) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.content)
                    .font(.subheadline)
                    .lineLimit(1)
                Text("\(item.maskedPhone) · \(item.sentAt.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if item.ok {
                Text("已发送 ✓")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
            } else {
                Text(item.note.map { "失败：\($0)" } ?? "失败")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.trailing)
            }
        }
        .padding(.vertical, 2)
    }

    private func stepRow(_ index: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(index)")
                .font(.caption.weight(.bold))
                .foregroundStyle(Color.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.accentColor))
            Text(text)
                .font(.subheadline)
        }
    }
}

/// 短信任务说明（「说明」按钮弹出的完整说明页）。
private struct SmsHelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("职责边界") {
                    Text("App 不直接读取短信内容，也不直接发送短信：\n• 发出：后台人工回复与自动问候进入待发队列 → App 领取后用「SendSMS」快捷指令发出并回执；\n• 收到：系统「收到信息」自动化触发 CallProbe「短信上报」动作，后台直接入库。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("自动发送规则") {
                    Text("• 每 5 秒领取 1 条（每次只领 1 条，避免切到快捷指令 App 时积压）；\n• 发出后立即回执；无法打开 SendSMS 时回执失败；\n• 超过 30 分钟未发出的旧消息自动放弃并回执失败，避免重复打扰；\n• 只在前台轮询，App 进入后台会暂停。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("收到短信上报步骤") {
                    Text("1. 打开系统「快捷指令」App → 自动化 → + → 选「信息」（收到信息时）。\n2. 运行方式选「立即运行」；iOS 26 在自动化详情里打开「锁屏时允许运行」。\n3. 添加动作：搜索「短信上报」（CallProbe）→「号码」选快捷指令输入的「发件人」，「正文」选快捷指令输入的「内容」，「收到时间」选「当前日期」。\n4. 保存。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("注意") {
                    Text("若自动化里找不到 CallProbe 的「短信上报」动作，请先打开一次 App 让其刷新快捷指令；App 未激活时无法上报（会返回「设备未激活」）。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("短信任务说明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

#Preview {
    NavigationStack {
        SmsTaskView()
            .environmentObject(SmsPollingService())
    }
}
