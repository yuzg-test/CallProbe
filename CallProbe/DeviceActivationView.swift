import SwiftUI

/// 注册码激活页（含扫码激活与失败状态）。
///
/// - 首次启动（无凭证）或凭证被后台判定失效时出现。
/// - 扫码区接入 AVFoundation 相机权限与二维码识别；扫到后归一化填入并自动提交。
/// - 提交期间 `busy` 锁定按钮，防止重复提交到结果不确定的状态。
/// - 失败保留页面与已输入内容，错误就近显示（文案 + 错误代码 + 下一步），按钮文案变为「重新激活」。
/// - 日志与提示只显示状态与错误文案，不打印注册码本身。
struct DeviceActivationView: View {
    @EnvironmentObject private var store: DeviceStore
    @State private var code = ""
    @State private var showScanner = false
    @FocusState private var codeFocused: Bool

    private var failure: DeviceStore.ActivationFailure? { store.activationFailure }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    header
                    scanCard
                    dividerText
                    codeField
                    submitButton
                    Text("二维码只用于填写激活码，激活仍由后台校验。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if let failure {
                        failureBanner(failure)
                        failureDetailCard(failure)
                    } else {
                        infoBanner("首次激活", "激活成功后显示设备编号并进入值守总览。")
                    }
                    NavigationLink {
                        DeviceStatusView()
                    } label: {
                        Text("查看设备状态")
                            .font(.footnote.weight(.medium))
                    }
                    .padding(.top, 2)
                    Text("服务器：\(APIConfig.baseURL.absoluteString) · \(APIConfig.environment == .dev ? "联调（Dev）" : "正式发布（Release）")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 20)
                .padding(.top, 28)
                .padding(.bottom, 32)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("设备激活")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { scanned in
                    handleScanned(scanned)
                }
            }
        }
    }

    // MARK: - 头部

    private var header: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: 56, height: 56)
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
            Text("激活 CallProbe")
                .font(.title2.weight(.semibold))
            Text("扫描管理员提供的二维码，快速绑定设备")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.bottom, 4)
    }

    // MARK: - 扫码区

    private var scanCard: some View {
        Button {
            guard !store.busy else { return }
            codeFocused = false
            showScanner = true
        } label: {
            VStack(spacing: 10) {
                Image(systemName: "qrcode.viewfinder")
                    .font(.system(size: 42, weight: .regular))
                    .foregroundStyle(Color.accentColor)
                Text("扫描激活二维码")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Text("对准二维码后自动识别注册码")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 22)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        Color.accentColor.opacity(0.4),
                        style: StrokeStyle(lineWidth: 1.2, dash: [6, 5])
                    )
            }
        }
        .buttonStyle(.plain)
        .disabled(store.busy)
    }

    private var dividerText: some View {
        HStack(spacing: 12) {
            Rectangle()
                .fill(Color.secondary.opacity(0.25))
                .frame(height: 1)
            Text("或手动输入注册码")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()
            Rectangle()
                .fill(Color.secondary.opacity(0.25))
                .frame(height: 1)
        }
    }

    // MARK: - 注册码输入与提交

    private var codeField: some View {
        TextField("CALL-XXXX-XXXX", text: $code)
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            .font(.system(.body, design: .monospaced).weight(.semibold))
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(fieldBorderColor, lineWidth: codeFocused ? 1.5 : 1)
            }
            .focused($codeFocused)
            .disabled(store.busy)
    }

    private var fieldBorderColor: Color {
        if failure != nil { return Color.red.opacity(0.75) }
        return codeFocused ? Color.accentColor : Color.secondary.opacity(0.5)
    }

    private var submitButton: some View {
        Button {
            codeFocused = false
            submit()
        } label: {
            Group {
                if store.busy {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在激活…")
                    }
                } else {
                    Text(failure == nil ? "激活设备" : "重新激活")
                }
            }
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(store.busy || code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    // MARK: - 失败态与提示

    private func failureBanner(_ failure: DeviceStore.ActivationFailure) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("激活失败")
                .font(.subheadline.weight(.semibold))
            Text(failure.message)
                .font(.footnote)
        }
        .foregroundStyle(Color.red)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.red.opacity(0.1))
        )
    }

    private func failureDetailCard(_ failure: DeviceStore.ActivationFailure) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            detailRow("错误代码", failure.code ?? "—")
            Divider()
            detailRow("下一步", failure.nextStep)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        )
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.footnote)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    private func infoBanner(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline.weight(.semibold))
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.accentColor.opacity(0.08))
        )
    }

    // MARK: - 逻辑

    private func submit() {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return }
        code = trimmed
        Task {
            // 成功后 stage 变为 .active，由 RootView 自动切换页面；失败由 store.activationFailure 展示。
            _ = await store.activate(code: trimmed)
        }
    }

    /// 扫码结果归一化：去空白、转大写，二维码里若混有文字则提取 `CALL-XXXX-XXXX`。
    static func normalizeScannedCode(_ raw: String) -> String {
        let upper = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if let range = upper.range(of: #"CALL-[A-Z0-9]{4}-[A-Z0-9]{4}"#, options: .regularExpression) {
            return String(upper[range])
        }
        return upper
    }

    /// 扫到二维码后填入并直接提交激活（页面在 sheet 关闭后继续显示提交状态/错误）。
    private func handleScanned(_ raw: String) {
        let normalized = Self.normalizeScannedCode(raw)
        guard !normalized.isEmpty else { return }
        code = normalized
        showScanner = false
        submit()
    }
}

#Preview {
    DeviceActivationView().environmentObject(DeviceStore())
}
