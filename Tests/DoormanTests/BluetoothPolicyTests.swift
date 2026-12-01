import DoormanCore
import Foundation
import Testing

@testable import Doorman

// MARK: - 5. 停用期抑制蓝牙策略副作用、区分 resetting 与仅 poweredOff 触发策略

@Suite("5 · 停用期蓝牙策略抑制与 poweredOff 精确触发")
@MainActor
struct BluetoothPolicyFixTests {
    @Test("暂停期间关蓝牙保留真实可用性但无通知/日志/锁屏，恢复后也不补锁")
    func bluetoothOffWhilePausedDoesNotNotifyOrLock() {
        let h = TestHarness { $0.sensorPolicy = .lock }
        h.bringNear()

        h.model.pause(minutes: nil)
        let logCountBefore = h.model.log.entries.count
        h.scanner.emitAvailability(.poweredOff)

        #expect(h.model.bluetooth == .poweredOff)
        #expect(h.notifier.posted.isEmpty)
        #expect(h.model.log.entries.count == logCountBefore)
        #expect(h.model.gatePhase == .closed)

        h.step(seconds: 15, idle: 30)
        #expect(h.model.autoLockCalls == 0)

        // 恢复后进入蓝牙关闭不可用状态：补发一次「蓝牙已关闭」提示，但不补锁；再次暂停恢复不重复通知
        h.model.resume()
        #expect(h.model.presence == .unavailable(.bluetoothOff))
        #expect(h.model.gatePhase == .closed)
        #expect(h.notifier.count(id: "not-ready") == 1)
        h.step(seconds: 20, idle: 40)
        #expect(h.model.autoLockCalls == 0)

        h.model.pause(minutes: nil)
        h.model.resume()
        #expect(h.notifier.count(id: "not-ready") == 1)
    }

    @Test("手动暂停期间关蓝牙后经历睡眠唤醒：唤醒时仍无通知，恢复后补发一次，再次暂停恢复不重复")
    func wakeWhilePausedDoesNotSuppressResumeBluetoothAlert() {
        let h = TestHarness { $0.sensorPolicy = .lock }
        h.bringNear()

        h.model.pause(minutes: nil)
        h.scanner.emitAvailability(.poweredOff)
        h.session.triggerWillSleep()
        h.session.triggerDidWake()

        // 唤醒时仍处于手动暂停：记录不可用状态，但不发通知、不补锁
        #expect(h.model.paused)
        #expect(h.model.presence == .unavailable(.bluetoothOff))
        #expect(h.notifier.posted.isEmpty)
        #expect(h.model.autoLockCalls == 0)

        // 恢复后补发一次提示通知，不补锁
        h.model.resume()
        #expect(h.model.presence == .unavailable(.bluetoothOff))
        #expect(h.notifier.count(id: "not-ready") == 1)
        #expect(h.model.autoLockCalls == 0)

        // 再次暂停再恢复不重复通知
        h.model.pause(minutes: nil)
        h.model.resume()
        #expect(h.notifier.count(id: "not-ready") == 1)
    }

    @Test("切出会话期间关蓝牙无副作用，切回后不补锁")
    func bluetoothOffWhileSessionInactiveDoesNotNotifyOrLock() {
        let h = TestHarness { $0.sensorPolicy = .lock }
        h.bringNear()

        h.session.triggerResignActive()
        let logCountBefore = h.model.log.entries.count
        h.scanner.emitAvailability(.poweredOff)

        #expect(h.model.bluetooth == .poweredOff)
        #expect(h.notifier.posted.isEmpty)
        #expect(h.model.log.entries.count == logCountBefore)
        #expect(h.model.gatePhase == .closed)

        h.session.triggerBecomeActive()
        #expect(h.model.presence == .unavailable(.bluetoothOff))
        #expect(h.model.gatePhase == .closed)
        #expect(h.notifier.count(id: "not-ready") == 1)
        h.step(seconds: 20, idle: 40)
        #expect(h.model.autoLockCalls == 0)

        h.session.triggerResignActive()
        h.session.triggerBecomeActive()
        #expect(h.notifier.count(id: "not-ready") == 1)
    }

    @Test("仅真正 poweredOff 触发关蓝牙锁屏策略；unauthorized、unsupported 与 resetting 均不触发")
    func onlyPoweredOffTriggersSensorLockPolicy() {
        // 1) resetting 不发 bluetoothOff 通知，也不触发锁屏策略
        do {
            let h = TestHarness { $0.sensorPolicy = .lock }
            h.bringNear()
            h.scanner.emitAvailability(.resetting)
            #expect(h.model.bluetooth == .resetting)
            #expect(h.model.gatePhase == .closed)
            #expect(h.notifier.posted.isEmpty)
            h.step(seconds: 15, idle: 30)
            #expect(h.model.autoLockCalls == 0)
        }

        // 2) unauthorized 和 unsupported 不触发关蓝牙锁屏策略
        for availability in [BluetoothAvailability.unauthorized, .unsupported] {
            let h = TestHarness { $0.sensorPolicy = .lock }
            h.bringNear()
            h.scanner.emitAvailability(availability)
            #expect(h.model.gatePhase == .closed)
            h.step(seconds: 20, idle: 30)
            #expect(h.model.autoLockCalls == 0)
        }

        // 3) 正常监控下真正 poweredOff 且策略为 .lock：走活动守卫并触发锁屏
        do {
            let h = TestHarness { $0.sensorPolicy = .lock }
            h.bringNear()
            h.scanner.emitAvailability(.poweredOff)
            #expect(h.model.presence == .unavailable(.bluetoothOff))
            #expect(h.notifier.count(id: "not-ready") == 1)
            guard case .holding(let round, _) = h.model.gatePhase else {
                Issue.record("正常监控下关蓝牙应进入活动守卫，实际 \(h.model.gatePhase)")
                return
            }
            #expect(round.reason == .sensorUnavailable)

            h.step(seconds: 8, idle: 20)
            #expect(h.model.autoLockCalls == 1)
        }
    }

    @Test("蓝牙 resetting 持续超过重采样超时也不误报唤醒后未找到设备，恢复 poweredOn 后重新计时")
    func resettingDoesNotTimeoutIntoNotFoundAfterWake() {
        let h = TestHarness()
        h.bringNear()

        h.scanner.emitAvailability(.resetting)
        // 超过默认 resampleTimeout(15s) 仍处于 resetting：不得进入 notFoundAfterWake，也不得发通知
        h.step(seconds: 25, idle: 30)
        if case .resampling = h.model.presence {
            // ok
        } else {
            Issue.record("蓝牙重置期间不应超时为其他状态，实际 \(h.model.presence)")
        }
        #expect(h.notifier.posted.isEmpty)
        #expect(h.model.autoLockCalls == 0)

        // 蓝牙恢复 poweredOn 后重新开始 15s 重采样窗口
        h.scanner.emitAvailability(.poweredOn)
        h.step(seconds: 10, idle: 10)
        if case .resampling = h.model.presence {
            // ok
        } else {
            Issue.record("poweredOn 后 10s 内仍在重采样窗口，实际 \(h.model.presence)")
        }
        #expect(h.notifier.posted.isEmpty)

        // 收到新样本立即恢复在场
        h.scanner.emitSample(-55, epoch: h.model.monitoringEpoch)
        #expect(h.model.presence == .near)
    }
}
