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
                        .disabled(store.busy)
                }
                Section {
                    Button {
                        submit()
                    } label: {
                        if store.busy {
                            HStack {
                                ProgressView()
                                Text("正在激活…")
                            }
                        } else {
                            Text("激活设备")
                        }
                    }
                    .disabled(store.busy || code.trimmingCharacters(in: .whitespaces).isEmpty)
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
}

#Preview {
    DeviceActivationView().environmentObject(DeviceStore())
}