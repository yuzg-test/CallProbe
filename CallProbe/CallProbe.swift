import SwiftUI
import CallKit

final class CallLog: NSObject, ObservableObject, CXCallObserverDelegate {
    @Published private(set) var entries: [String] = []
    private let observer = CXCallObserver()
    private let defaults = UserDefaults.standard

    override init() {
        super.init()
        entries = defaults.stringArray(forKey: "callLog") ?? []
        observer.setDelegate(self, queue: .main)
        for call in observer.calls { record(call) }
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        record(call)
    }

    func record(_ call: CXCall) {
        let id = String(call.uuid.uuidString.prefix(8))
        add("\(id) outgoing=\(call.isOutgoing) connected=\(call.hasConnected) ended=\(call.hasEnded)")
    }

    func add(_ message: String) {
        entries.insert("\(Date().formatted(date: .abbreviated, time: .standard))  \(message)", at: 0)
        entries = Array(entries.prefix(300))
        defaults.set(entries, forKey: "callLog")
    }

    func clear() {
        entries = []
        defaults.removeObject(forKey: "callLog")
    }
}

struct ContentView: View {
    @StateObject private var log = CallLog()
    @State private var number = ""
    @State private var error = ""

    private func requestCall() {
        let cleaned = number.filter { !$0.isWhitespace && $0 != "-" && $0 != "(" && $0 != ")" }
        let pattern = #"^\+?[0-9]{3,15}$"#
        guard cleaned.range(of: pattern, options: .regularExpression) != nil,
              let url = URL(string: "tel:" + cleaned) else {
            error = "请输入有效的测试号码。"
            return
        }
        error = ""
        log.add("请求打开系统拨号")
        UIApplication.shared.open(url) { success in
            if !success { DispatchQueue.main.async { log.add("无法打开系统拨号") } }
        }
    }

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("单次测试")) {
                    Text("仅拨打本人控制或已获授权的号码。系统可能要求确认。")
                    TextField("测试号码", text: $number)
                        .keyboardType(.phonePad)
                        .textContentType(.telephoneNumber)
                    Button("请求系统拨号", action: requestCall)
                    if !error.isEmpty { Text(error).foregroundColor(.red) }
                }
                Section(header: Text("事件日志")) {
                    Text("切换应用或锁屏时，iOS 可能暂停本 App，导致事件缺失。")
                        .font(.footnote)
                    Button("清空日志", action: log.clear)
                    ForEach(Array(log.entries.enumerated()), id: \.offset) { _, entry in
                        Text(entry).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }.navigationTitle("通话观察测试")
        }
    }
}

@main struct CallProbeApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
