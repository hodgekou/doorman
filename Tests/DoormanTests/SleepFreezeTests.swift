import DoormanCore
import Foundation
import Testing

@testable import Doorman

// MARK: - 4. 睡眠冻结检测与采样，唤醒按状态恢复

@Suite("4 · 睡眠冻结与唤醒恢复")
@MainActor
struct SleepFreezeFixTests {
    @Test("睡眠后先到的 tick、样本和关蓝牙事件均不触发预警或锁屏，唤醒后从新 epoch 恢复")
    func sleepFreezesDetectionSamplingAndBluetoothPolicy() {
        let h = TestHarness { $0.sensorPolicy = .lock }
        h.bringNear()
        let epochBeforeSleep = h.model.monitoringEpoch
        let stopBefore = h.scanner.stopCalls

        h.session.triggerWillSleep()
        #expect(h.scanner.stopCalls == stopBefore + 1)
        #expect(!h.scanner.isRunning)

        // 睡眠中：远超 signalTimeout(60s) 的先到 tick、弱样本、关蓝牙事件都不得触发预警、通知或锁屏
        h.clock.advance(seconds: 120)
        h.idleSeconds = 120
        h.scanner.emitSample(-95, epoch: epochBeforeSleep)
        h.model.tick()
        h.model.tick()
        h.scanner.emitAvailability(.poweredOff)
        h.step(seconds: 10, idle: 130)

        #expect(h.model.bluetooth == .poweredOff)
        #expect(h.model.gatePhase == .closed)
        #expect(!h.overlay.isShowing)
        #expect(h.model.autoLockCalls == 0)
        #expect(h.notifier.posted.isEmpty)

        // 唤醒时蓝牙仍关闭：新 epoch + 不可用状态，不补锁
        h.session.triggerDidWake()
        let epochAfterWake1 = h.model.monitoringEpoch
        #expect(epochAfterWake1 > epochBeforeSleep)
        #expect(h.model.presence == .unavailable(.bluetoothOff))
        #expect(h.model.gatePhase == .closed)
        #expect(h.model.autoLockCalls == 0)

        // 再模拟一次正常蓝牙开启下的睡眠 -> 唤醒：新 epoch，旧 epoch 样本被丢弃
        h.scanner.emitAvailability(.poweredOn)
        h.scanner.emitSample(-55, epoch: h.model.monitoringEpoch)
        #expect(h.model.presence == .near)
        let preSleepEpoch2 = h.model.monitoringEpoch

        h.session.triggerWillSleep()
        h.clock.advance(seconds: 90)
        h.step(seconds: 5, idle: 90)
        #expect(h.model.gatePhase == .closed)
        #expect(h.model.autoLockCalls == 0)

        h.session.triggerDidWake()
        #expect(h.model.monitoringEpoch > preSleepEpoch2)
        #expect(h.scanner.isRunning)
        if case .resampling = h.model.presence {
            // ok
        } else {
            Issue.record("蓝牙可用时唤醒应进入重新采样，实际 \(h.model.presence)")
        }
        // 睡前旧 epoch 样本在唤醒后被丢弃
        h.scanner.emitSample(-55, epoch: preSleepEpoch2)
        if case .resampling = h.model.presence {
            // ok
        } else {
            Issue.record("睡前 epoch 样本不应污染唤醒后采样，实际 \(h.model.presence)")
        }
    }

    @Test("暂停或会话切出状态下唤醒：不启动扫描，不补锁")
    func wakeRespectsPausedAndInactiveSession() {
        let h = TestHarness()
        h.bringNear()

        // 暂停 + 睡眠 -> 唤醒仍保持暂停，不启动 scanner
        h.model.pause(minutes: nil)
        let startCountWhilePaused = h.scanner.startCalls
        h.session.triggerWillSleep()
        h.session.triggerDidWake()
        #expect(h.model.paused)
        #expect(h.scanner.startCalls == startCountWhilePaused)
        #expect(!h.scanner.isRunning)

        // 恢复后再切出会话 + 睡眠 -> 唤醒时仍在其他会话，不启动 scanner
        h.model.resume()
        h.session.triggerResignActive()
        let startCountWhileInactive = h.scanner.startCalls
        h.session.triggerWillSleep()
        h.session.triggerDidWake()
        #expect(h.scanner.startCalls == startCountWhileInactive)
        #expect(!h.scanner.isRunning)
    }

    @Test("定时暂停在睡眠期间到期：唤醒前 tick 不提前恢复，唤醒后才解除暂停并启动扫描")
    func timedPauseExpiresOnWakeNotBefore() {
        let h = TestHarness()
        h.bringNear()

        h.model.pause(minutes: 15)
        h.session.triggerWillSleep()
        let startBeforeWake = h.scanner.startCalls

        // 睡了 20 分钟且唤醒通知尚未到达：先到 tick 不得提前恢复或启动扫描
        h.clock.advance(seconds: 20 * 60)
        h.model.tick()
        #expect(h.model.paused)
        #expect(h.scanner.startCalls == startBeforeWake)
        #expect(!h.scanner.isRunning)

        // 唤醒后才解除到期暂停并重新采样
        h.session.triggerDidWake()
        #expect(!h.model.paused)
        #expect(h.scanner.isRunning)
    }
}
