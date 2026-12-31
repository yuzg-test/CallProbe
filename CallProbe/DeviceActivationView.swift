import SwiftUI

/// 注册码激活页（阶段 2）。
///
/// - 首次启动（无凭证）或凭证被后台判定失效时出现。
/// - 提交期间 `busy` 锁定按钮，防止重复提交到结果不确定的状态。
/// - 失败保留页面与错误提示；错误可能是超时（结果不确定），由用户决定是否重发。
/// - 日志与提示只显示状态与错误文案，不打印注册码本身。
struct DeviceActivationView: View {
    @EnvironmentObject private var store: DeviceStore
    @State private var code = ""
    @State private var localError: String?
    @State private var showStatus = false
    @State private var showScanner = false
    @FocusState private var codeFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(hintText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section(header: Text("注册码")) {
                    TextField("例如 CALL-XXXX-XXXX", text: $code)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced).weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(uiColor: .systemBackground))
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(
                                    codeFocused ? Color.accentColor : Color.secondary.opacity(0.5),
                                    lineWidth: codeFocused ? 1.5 : 1
                                )
                        }
                        .focused($codeFocused)
                        .disabled(store.busy)
                        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                        .listRowBackground(Color.clear)
                    Button {
                        showScanner = true
                    } label: {
                        Label("扫码激活", systemImage: "qrcode.viewfinder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(store.busy)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                Section {
                    Button {
                        submit()
                    } label: {
                        Group {
                            if store.busy {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("正在激活…")
                                }
                            } else {
                                Text("激活设备")
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(store.busy || code.trimmingCharacters(in: .whitespaces).isEmpty)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                if let error = localError ?? store.lastActionError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    NavigationLink {
                        DeviceStatusView()
                    } label: {
                        Label("查看设备状态", systemImage: "server.rack")
                    }
                    Text("服务器：\(APIConfig.baseURL.absoluteString)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text("环境：\(APIConfig.environment == .dev ? "联调（Dev）" : "正式发布（Release）")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设备激活")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { scanned in
                    handleScanned(scanned)
                }
            }
        }
    }

    /// 首次激活与凭证失效的提示不同：失效时说明原因（store 已清除旧凭证）。
    private var hintText: String {
        if localError != nil || store.lastActionError != nil {
            return "输入后台分配的注册码完成设备激活。激活成功后展示设备编号。若上次提交超时，结果可能已生效，请先在设备状态页确认，避免重复激活。"
        }
        return "输入后台分配的注册码完成设备激活。激活成功后展示后台分配的设备编号。"
    }

    private func submit() {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        localError = nil
        Task {
            if let error = await store.activate(code: trimmed) {
                localError = error
            }
            // 成功后 stage 变为 .active，由 RootView 自动切换页面。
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