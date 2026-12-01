import AppKit
import DoormanCore
import Foundation
import Testing

@testable import Doorman

// MARK: - 7. registerInterfaceWindow 观察者生命周期

@Suite("7 · registerInterfaceWindow 生命周期")
@MainActor
struct InterfaceWindowLifecycleFixTests {
    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    @Test("多次注册、关闭重开和重建窗口均不累积回调，可见时仍能刷新读数")
    func repeatedRegistrationCloseReopenAndRebuild() {
        let h = TestHarness()
        h.scanner.emitAvailability(.poweredOn)

        let reusable = makeWindow()
        h.visibleWindows.insert(ObjectIdentifier(reusable))

        // 1) 同一窗口多次注册不累积回调
        h.model.registerInterfaceWindow(reusable)
        h.model.registerInterfaceWindow(reusable)
        h.model.registerInterfaceWindow(reusable)
        #expect(h.model.registeredInterfaceWindowCount == 1)

        let readsBefore = h.idleReadsForLivePublish
        h.notificationCenter.post(name: NSWindow.didChangeOcclusionStateNotification, object: reusable)
        #expect(h.idleReadsForLivePublish - readsBefore == 1)

        // 2) 关闭再重开同一窗口：保持有效、不累积回调，并能在可见时刷新新读数
        reusable.close()
        h.visibleWindows.remove(ObjectIdentifier(reusable))
        h.scanner.emitSample(-52)
        h.idleSeconds = 7
        #expect(h.model.lastRaw == nil)

        h.visibleWindows.insert(ObjectIdentifier(reusable))
        let readsBeforeReopen = h.idleReadsForLivePublish
        h.notificationCenter.post(name: NSWindow.didChangeOcclusionStateNotification, object: reusable)
        #expect(h.idleReadsForLivePublish - readsBeforeReopen == 1)
        #expect(h.model.lastRaw == -52)
        #expect(h.model.estimate == -52)
        #expect(h.model.idleSeconds == 7)

        // 3) 销毁并重建窗口：旧窗口释放后自动注销观察者，不累积注册项或回调
        h.visibleWindows.removeAll()
        for i in 0..<5 {
            autoreleasepool {
                let rebuilt = makeWindow()
                h.model.registerInterfaceWindow(rebuilt)
                h.visibleWindows = [ObjectIdentifier(rebuilt)]
                h.scanner.emitSample(-54 - i)

                let readsBeforeNotify = h.idleReadsForLivePublish
                h.notificationCenter.post(name: NSWindow.didChangeOcclusionStateNotification, object: rebuilt)
                #expect(h.idleReadsForLivePublish - readsBeforeNotify == 1)
                #expect(h.model.lastRaw == -54 - i)
                rebuilt.close()
                h.visibleWindows.removeAll()
            }
        }

        // reusable 仍存活，5 个临时重建窗口均已释放并自动回收
        #expect(h.model.registeredInterfaceWindowCount == 1)
    }

    @Test("观察者宿主销毁后自动注销通知观察者，不再触发回调")
    func trackerDeinitRemovesObservers() {
        let center = NotificationCenter()
        let window = makeWindow()
        var callbacks = 0

        do {
            let tracker = InterfaceWindowTracker(center: center, isVisible: { _ in true })
            tracker.register(window) { callbacks += 1 }
            center.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            #expect(callbacks == 1)
        }

        // tracker 已释放，旧观察者应已被移除
        center.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        #expect(callbacks == 1)
    }
}
