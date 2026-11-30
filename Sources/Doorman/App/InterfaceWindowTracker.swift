import AppKit
import ObjectiveC
import os

/// 管理界面窗口的可见性与遮挡状态观察者：
/// - 同一窗口重复注册不会累积观察者；
/// - 同一窗口关闭后再次显示（isReleasedWhenClosed = false）仍保持有效；
/// - 窗口释放（重建）或本对象销毁时自动移除通知观察者并回收记录。
@MainActor
final class InterfaceWindowTracker {
    private struct TokenState: @unchecked Sendable {
        var token: NSObjectProtocol?
    }

    private final class TokenBox: @unchecked Sendable {
        private let center: NotificationCenter
        private let state: OSAllocatedUnfairLock<TokenState>

        init(center: NotificationCenter, token: NSObjectProtocol) {
            self.center = center
            self.state = OSAllocatedUnfairLock(initialState: TokenState(token: token))
        }

        func invalidate() {
            let removed = state.withLock { current -> TokenState in
                let existing = current
                current.token = nil
                return existing
            }
            if let token = removed.token {
                center.removeObserver(token)
            }
        }

        deinit {
            invalidate()
        }
    }

    private final class Entry {
        weak var window: NSWindow?
        let tokenBox: TokenBox

        init(window: NSWindow, tokenBox: TokenBox) {
            self.window = window
            self.tokenBox = tokenBox
        }

        deinit {
            tokenBox.invalidate()
        }
    }

    private final class DeallocHook {
        private let onDealloc: @Sendable () -> Void

        init(onDealloc: @escaping @Sendable () -> Void) {
            self.onDealloc = onDealloc
        }

        deinit {
            onDealloc()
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

        let tokenBox = TokenBox(center: center, token: token)
        let entry = Entry(window: window, tokenBox: tokenBox)
        let hook = DeallocHook { tokenBox.invalidate() }
        let key = Unmanaged.passUnretained(entry).toOpaque()
        objc_setAssociatedObject(window, key, hook, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        entries[id] = entry
    }

    func prune() {
        entries = entries.filter { $0.value.window != nil }
    }
}
