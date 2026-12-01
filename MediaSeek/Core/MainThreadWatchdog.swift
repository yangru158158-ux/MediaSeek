import Foundation

/// 主线程卡顿看门狗(批209)。用户 2026-12-01 两次报「打开 app 搜索页加载完模型,切换到资料库会卡」,
/// 批205 把查库搬到后台后他说还卡——代码里找不到主线程上的重活,得量:
/// 后台每 200 毫秒往主线程发一个空跳,往返超过 300 毫秒就记一行 diag(时刻 + 卡了多少毫秒),
/// 与「资料库页: 打开」那一行对照,就知道卡在谁身上、卡了多久
enum MainThreadWatchdog {
    private static var started = false

    /// 在主线程调一次(bootstrap());重复调无效
    static func start() {
        guard !started else { return }
        started = true
        Task.detached(priority: .utility) {
            while true {
                let t = Date()
                await MainActor.run {}
                let dt = Date().timeIntervalSince(t)
                if dt > 0.3 {
                    IndexingCoordinator.DiagLog.shared.event(String(format: "主线程卡顿 %.0f 毫秒", dt * 1000))
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }
}
