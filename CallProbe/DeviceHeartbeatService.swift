import Foundation

/// 前台心跳服务。
///
/// 行为约定（阶段 5）：
/// - App 进入前台（含冷启动到前台）时立即发送一次心跳，然后按 `APIConfig.heartbeatInterval` 定时发送。
/// - 进入后台时只在 `didEnterBackground` 回调里**尝试一次**；进程随时可能被挂起，
///   这一次不保证送达，送达与否只影响「最近心跳时间」，不做常驻运行设计。
/// - 心跳失败只标记连接异常（`lastHeartbeatError`），不改变设备状态、不影响拨号与音频。
///   唯一例外：服务器明确返回 401 / 403 时由调用方（DeviceStore）升级状态。
@MainActor
final class DeviceHeartbeatService {
    private let api: DeviceAPI
    private var timer: Timer?
    private(set) var isRunning = false

    init(api: DeviceAPI) {
        self.api = api
    }

    /// 进入前台：立即一次 + 启动定时器。
    func start() {
        stopTimer()
        isRunning = true
        sendOnce()
        timer = Timer.scheduledTimer(withTimeInterval: APIConfig.heartbeatInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.sendOnce() }
        }
    }

    /// 离开前台（进入后台或仅停止定时）。background = true 时额外补一次尝试。
    func stop(background: Bool) {
        stopTimer()
        isRunning = false
        if background { sendOnce() }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    /// 发送一次心跳并交给回调处理结果。
    /// 回调在 DeviceStore 注入；未注入时结果被丢弃（fire-and-forget）。
    var onResult: ((Result<HeartbeatResponse, APIError>) -> Void)?

    private func sendOnce() {
        Task { [api, onResult] in
            do {
                let response = try await api.sendHeartbeat()
                onResult?(.success(response))
            } catch let error as APIError {
                onResult?(.failure(error))
            } catch {
                onResult?(.failure(.connection))
            }
        }
    }
}