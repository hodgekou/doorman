import DoormanCore
import Foundation
import Testing

@testable import Doorman

// MARK: - 1. 已锁屏禁止推进 LockGate，保留会话确认与解锁恢复

@Suite("1 · 已锁屏会话与 LockGate 隔离")
@MainActor
struct LockedSessionFixTests {
    @Test("手动锁屏后离开与锁屏输入不启动轮次、不误取消，且保留待确认追踪；解锁后正常检测")
    func manualLockAndInputWhileLocked() {
        let h = TestHarness()
        h.bringNear()
        #expect(h.model.presence == .near)

        // 手动锁屏：保留 manualLock 路径和会话确认
        h.model.lockNow()
        #expect(h.lockMethod.lockCalls == 1)
        #expect(h.model.autoLockCalls == 0)

        h.session.setState(.locked)
        h.step(seconds: 1, idle: 30)
        guard case .observedLocked(let round, _) = h.model.attempt else {
            Issue.record("手动锁屏应得到会话确认，实际 \(h.model.attempt)")
            return
        }
        #expect(round.reason == .manual)

        // 锁屏期间设备离开且持续空闲：不得开启新 LockGate 轮次，也不得显示预警
        h.walkAway(idle: 30)
        #expect(h.model.presence == .away)
        #expect(h.model.gatePhase == .closed)
        #expect(!h.overlay.isShowing)
        #expect(h.model.autoLockCalls == 0)

        // 锁屏界面上敲密码/动鼠标：不得产生误取消或信号不稳定通知
        h.step(seconds: 2, idle: 0)
        #expect(h.model.gatePhase == .closed)
        #expect(h.notifier.count(id: "signal-unstable") == 0)
        #expect(!h.model.log.entries.contains { $0.kind == .warningCancelled })

        // 设备回到身边并解锁后，再次离开应正常预警并锁屏
        h.scanner.emitSample(-55)
        h.session.setState(.unlocked)
        h.step(seconds: 1, idle: 0)
        #expect(h.model.presence == .near)
        #expect(h.model.gatePhase == .closed)

        h.walkAway(idle: 20)
        // 空闲已满足门槛，应进入预警并在 5 秒后执行自动锁屏
        var sawWarning = h.model.gatePhase != .closed
        for _ in 0..<8 {
            h.step(seconds: 1, idle: 25)
            if case .warning = h.model.gatePhase { sawWarning = true }
        }
        #expect(sawWarning)
        #expect(h.model.autoLockCalls == 1)
    }

    @Test("预警中途锁屏：立即撤销轮次并收起浮层，锁屏后输入不触发误取消和信号不稳定通知")
    func lockMidWarningRevokesAndPreventsFalseCancel() {
        let h = TestHarness()
        h.bringNear()

        // 进入预警阶段（不要走过 5 秒执行点）
        h.idleSeconds = 20
        for _ in 0..<5 {
            h.clock.advance(seconds: 1)
            h.scanner.emitSample(-90)
            h.model.tick()
        }
        for _ in 0..<5 {
            h.clock.advance(seconds: 1)
            h.scanner.emitSample(-90)
            h.model.tick()
            if case .warning = h.model.gatePhase { break }
        }
        // 如果刚好在 .away + .holding，再推进 1 秒进入 .warning
        if case .holding = h.model.gatePhase {
            h.step(seconds: 1, idle: 20)
        }
        guard case .warning = h.model.gatePhase else {
            Issue.record("预期处于预警阶段，实际 \(h.model.gatePhase)")
            return
        }
        #expect(h.overlay.isShowing)

        // 预警中途用户手动锁屏（会话变为已锁）
        h.session.setState(.locked)
        #expect(h.model.gatePhase == .closed)
        #expect(!h.overlay.isShowing)

        // 锁屏后有键盘输入（例如输密码）：绝不能误取消或发「信号不稳定」通知
        h.step(seconds: 3, idle: 0)
        #expect(h.model.gatePhase == .closed)
        #expect(h.notifier.count(id: "signal-unstable") == 0)
        #expect(!h.model.log.entries.contains { $0.kind == .warningCancelled })
        #expect(h.model.autoLockCalls == 0)
    }

    @Test("执行前复核仍然生效：放行瞬间会话已锁时跳过锁屏，0 次锁屏调用；正常放行后保留确认追踪")
    func preExecutionCheckAndConfirmation() {
        // 1) 放行瞬间在 executeLock 的第二次 poll 读到会话已锁：应跳过锁屏，0 次调用
        do {
            let h = TestHarness()
            h.bringNear()

            h.idleSeconds = 20
            for _ in 0..<12 {
                h.clock.advance(seconds: 1)
                h.scanner.emitSample(-90)
                h.model.tick()
                if case .warning = h.model.gatePhase { break }
            }
            guard case .warning = h.model.gatePhase else {
                Issue.record("预期进入预警，实际 \(h.model.gatePhase)")
                return
            }
            h.step(seconds: 4, idle: 24)
            // 下一拍：tick 顶部第一次 poll 仍为 unlocked，executeLock 内第二次 poll 变为 locked
            h.session.pollStates = [.unlocked, .locked]
            h.step(seconds: 1, idle: 25)
            #expect(h.model.autoLockCalls == 0)
            #expect(h.lockMethod.lockCalls == 0)
            if case .skippedAlreadyLocked(let round) = h.model.attempt {
                #expect(round.reason == .away)
            } else {
                Issue.record("放行前会话已锁应记为 skippedAlreadyLocked，实际 \(h.model.attempt)")
            }
        }

        // 2) 正常自动锁屏发出后进入 pending，会话变锁应得到确认
        do {
            let h = TestHarness()
            h.bringNear()

            h.idleSeconds = 20
            for _ in 0..<12 {
                h.clock.advance(seconds: 1)
                h.scanner.emitSample(-90)
                h.model.tick()
                if case .warning = h.model.gatePhase { break }
            }
            h.step(seconds: 5, idle: 25)
            #expect(h.model.autoLockCalls == 1)

            h.session.setState(.locked)
            h.step(seconds: 1, idle: 26)
            if case .observedLocked(let round, _) = h.model.attempt {
                #expect(round.reason == .away)
            } else {
                Issue.record("自动锁屏应得到会话确认，实际 \(h.model.attempt)")
            }
        }
    }
}
