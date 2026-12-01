import DoormanCore
import Foundation
import Testing

@testable import Doorman

// MARK: - 2. restartMonitoring 按当前蓝牙状态重建监控

@Suite("2 · restartMonitoring 蓝牙状态重建")
@MainActor
struct RestartMonitoringFixTests {
    @Test("蓝牙关闭、未授权、不支持经恢复/唤醒/切回/换绑并超时后，仍显示正确原因、作废旧 epoch 且不重复发通知")
    func unavailableBluetoothPreservedAcrossAllRestarts() {
        let cases: [(BluetoothAvailability, MonitorIssue, ProductState.NotReadyReason)] = [
            (.poweredOff, .bluetoothOff, .bluetoothOff),
            (.unauthorized, .bluetoothUnauthorized, .bluetoothUnauthorized),
            (.unsupported, .bluetoothUnsupported, .bluetoothUnsupported),
        ]

        for (availability, expectedIssue, expectedReason) in cases {
            let h = TestHarness()
            h.scanner.emitAvailability(availability)
            #expect(h.model.presence == .unavailable(expectedIssue))
            #expect(h.model.productState == .notReady(expectedReason))
            #expect(h.notifier.count(id: "not-ready") == 1)
            let initialMonitorNotReadyLogs = h.model.log.entries.filter { $0.kind == .monitorNotReady }.count
            #expect(initialMonitorNotReadyLogs == 1)

            // 1) 暂停 -> 恢复
            let e1 = h.model.monitoringEpoch
            h.model.pause(minutes: nil)
            h.model.resume()
            #expect(h.model.monitoringEpoch > e1)
            #expect(h.scanner.epoch == h.model.monitoringEpoch)
            #expect(h.model.presence == .unavailable(expectedIssue))

            // 2) 睡眠 -> 唤醒
            let e2 = h.model.monitoringEpoch
            h.session.triggerWillSleep()
            h.session.triggerDidWake()
            #expect(h.model.monitoringEpoch > e2)
            #expect(h.model.presence == .unavailable(expectedIssue))

            // 3) 切出会话 -> 切回会话
            let e3 = h.model.monitoringEpoch
            h.session.triggerResignActive()
            h.session.triggerBecomeActive()
            #expect(h.model.monitoringEpoch > e3)
            #expect(h.model.presence == .unavailable(expectedIssue))

            // 4) 换绑新设备
            let e4 = h.model.monitoringEpoch
            let other = DiscoveredDevice(
                id: UUID(), name: "Other Watch", hasName: true, rssi: -55,
                firstSeen: h.clock.date, lastSeen: h.clock.date)
            h.model.bind(other)
            #expect(h.model.monitoringEpoch > e4)
            #expect(h.model.presence == .unavailable(expectedIssue))

            // 经过超过 resampleTimeout（15s）的 tick：不得误报 .notFoundAfterWake
            h.step(seconds: 20, idle: 20)
            #expect(h.model.presence == .unavailable(expectedIssue))
            #expect(h.model.productState == .notReady(expectedReason))

            // 单纯恢复不重复发故障通知，也不重复记 monitorNotReady 日志
            #expect(h.notifier.count(id: "not-ready") == 1)
            #expect(h.model.log.entries.filter { $0.kind == .monitorNotReady }.count == 1)

            // 蓝牙恢复后才进入重新采样并能正常收到新 epoch 样本
            let epochBeforeRestore = h.model.monitoringEpoch
            h.scanner.emitAvailability(.poweredOn)
            #expect(h.model.monitoringEpoch > epochBeforeRestore)
            if case .resampling = h.model.presence {
                // ok
            } else {
                Issue.record("蓝牙恢复后应进入重新采样，实际 \(h.model.presence)")
            }
            // 旧 epoch 样本必须被丢弃
            h.scanner.emitSample(-50, epoch: e1)
            if case .resampling = h.model.presence {
                // ok
            } else {
                Issue.record("旧 epoch 样本不应改变状态，实际 \(h.model.presence)")
            }
            // 新 epoch 强信号回到在场
            h.scanner.emitSample(-50, epoch: h.model.monitoringEpoch)
            #expect(h.model.presence == .near)
        }
    }
}
