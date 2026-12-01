import AppKit

/// 管理界面窗口的可见性与遮挡状态观察者：
/// - 同一窗口重复注册不会累积观察者；
/// - 同一窗口关闭后再次显示（isReleasedWhenClosed = false）仍保持有效；
/// - 窗口释放（重建）或本对象销毁时自动移除通知观察者并回收记录。
@MainActor
final class InterfaceWindowTracker {
    private final class Entry {
        weak var window: NSWindow?
        private let center: NotificationCenter
        private let token: NSObjectProtocol

        init(window: NSWindow, center: NotificationCenter, token: NSObjectProtocol) {
            self.window = window
            self.center = center
            self.token = token
        }

        deinit {
            center.removeObserver(token)
        }
    }

    private let center: NotificationCenter
    private let isVisible: @MainActor (NSWindow) -> Bool
    private var entries: [ObjectIdentifier: Entry] = [:]

    init(
        center: NotificationCenter = .default,
        isVisible: @escaping @MainActor (NSWindow) -> Bool = { $0.isVisible && $0.occlusionState.contains(.visible) }
    ) {
        self.center = center
        self.isVisible = isVisible
    }

    var hasVisibleWindow: Bool {
        prune()
        return entries.values.contains { entry in
            guard let window = entry.window else { return false }
            return isVisible(window)
        }
    }

    var registeredCount: Int {
        prune()
        return entries.count
    }

    func register(_ window: NSWindow, onOcclusionChange: @escaping @MainActor () -> Void) {
        prune()
        let id = ObjectIdentifier(window)
        if let existing = entries[id], existing.window === window {
            return
        }

        let token = center.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { onOcclusionChange() }
        }
        entries[id] = Entry(window: window, center: center, token: token)
    }

    func prune() {
        entries = entries.filter { $0.value.window != nil }
    }
}
