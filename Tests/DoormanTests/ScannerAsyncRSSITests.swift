import CoreBluetooth
import DoormanCore
import Foundation
import Testing

@testable import Doorman

// MARK: - 3. Scanner 异步 RSSI 请求归属与清理

/// 不创建 CBCentralManager 的 Scanner：连接 / 断连 / 读数都经由与 CoreBluetooth 回调相同的状态转换入口。
@MainActor
private func makeTestScanner(
    bind id: UUID,
    clock: TestClock = TestClock(),
    readTimeout: Duration = RSSIReadTracker.defaultReadTimeout
) -> Doorman.Scanner {
    let scanner = Doorman.Scanner(makeCentral: { _ in nil }, now: { clock.now }, readTimeout: readTimeout)
    scanner.bind(id)
    scanner.start()
    return scanner
}

@Suite("3 · Scanner 异步 RSSI 归属与清理")
@MainActor
struct ScannerAsyncRSSIFixTests {
    @Test("跨 epoch 延迟：在途读取不被新 epoch 覆盖，迟到回调保留原 epoch 且随后可继续新 epoch 读数")
    func crossEpochDelayDoesNotRelabelOldData() {
        let deviceID = UUID()
        let scanner = makeTestScanner(bind: deviceID)
        defer { scanner.stop() }
        var samples: [(rssi: Int, epoch: Int)] = []
        scanner.onSample = { rssi, epoch in samples.append((rssi, epoch)) }
        scanner.epoch = 1

        let p = FakeRSSIPeripheral(id: deviceID)
        #expect(scanner.peripheralDidConnect(p))

        // epoch 1 发起读取
        scanner.readRSSI()
        #expect(p.readRequests == 1)

        // 切到 epoch 2，在途读取尚未返回时再次触发 readRSSI：不得发第二条也不得覆盖 epoch 1
        scanner.epoch = 2
        scanner.readRSSI()
        #expect(p.readRequests == 1)

        // 迟到的 epoch 1 回调到达：只能带原 epoch 1，绝不能标成 epoch 2
        scanner.handleRSSI(from: p, rssi: -55, failed: false)
        #expect(samples.count == 1)
        #expect(samples[0].rssi == -55)
        #expect(samples[0].epoch == 1)

        // 在途已清理，下一拍应能正常发起 epoch 2 读取
        scanner.readRSSI()
        #expect(p.readRequests == 2)
        scanner.handleRSSI(from: p, rssi: -62, failed: false)
        #expect(samples.count == 2)
        #expect(samples[1].rssi == -62)
        #expect(samples[1].epoch == 2)
    }

    @Test("错误回调清理在途请求并允许重试，非当前外设错误不干扰当前在途读取")
    func errorClearsInFlightAndAllowsRetry() {
        let idA = UUID()
        let idB = UUID()
        let scanner = makeTestScanner(bind: idA)
        defer { scanner.stop() }
        var samples: [(rssi: Int, epoch: Int)] = []
        scanner.onSample = { rssi, epoch in samples.append((rssi, epoch)) }
        scanner.epoch = 3

        let pA = FakeRSSIPeripheral(id: idA)
        let pB = FakeRSSIPeripheral(id: idB)
        #expect(scanner.peripheralDidConnect(pA))

        scanner.readRSSI()
        #expect(pA.readRequests == 1)

        // 其他外设的迟到错误不能清掉 pA 的在途读取
        scanner.handleRSSI(from: pB, rssi: nil, failed: true)
        scanner.readRSSI()
        #expect(pA.readRequests == 1)

        // pA 自身错误清理在途，不产出样本，并允许下一次重试
        scanner.handleRSSI(from: pA, rssi: nil, failed: true)
        #expect(samples.isEmpty)

        scanner.readRSSI()
        #expect(pA.readRequests == 2)
        scanner.handleRSSI(from: pA, rssi: -58, failed: false)
        #expect(samples.count == 1)
        #expect(samples[0].rssi == -58)
        #expect(samples[0].epoch == 3)
    }

    @Test("停止、断连、重连与换绑后的迟到回调均不污染新数据，新连接可继续读数")
    func stopDisconnectReconnectAndRebindIsolation() {
        let idA = UUID()
        let idB = UUID()
        let scanner = makeTestScanner(bind: idA)
        defer { scanner.stop() }
        var samples: [(rssi: Int, epoch: Int)] = []
        scanner.onSample = { rssi, epoch in samples.append((rssi, epoch)) }
        scanner.epoch = 1

        // 1) 停止后迟到回调被丢弃；停止期间到达的连接回调被拒绝
        let p1 = FakeRSSIPeripheral(id: idA)
        #expect(scanner.peripheralDidConnect(p1))
        scanner.readRSSI()
        scanner.stop()
        scanner.handleRSSI(from: p1, rssi: -50, failed: false)
        #expect(samples.isEmpty)
        #expect(!scanner.peripheralDidConnect(p1))

        // 2) 断连后重连（同 UUID 新外设实例）：旧实例迟到回调既不产出样本，也不清理新连接的在途读取
        scanner.start()
        scanner.epoch = 2
        let pOld = FakeRSSIPeripheral(id: idA)
        #expect(scanner.peripheralDidConnect(pOld))
        scanner.readRSSI()
        #expect(pOld.readRequests == 1)

        #expect(scanner.peripheralDidDisconnect(pOld))
        scanner.epoch = 3
        let pNew = FakeRSSIPeripheral(id: idA)
        #expect(scanner.peripheralDidConnect(pNew))
        // 新连接尚未发起读取前，旧回调被丢弃
        scanner.handleRSSI(from: pOld, rssi: -45, failed: false)
        #expect(samples.isEmpty)

        // 新连接发起读取后，旧实例迟到回调（成功或断开）仍被丢弃且不破坏新连接在途状态
        scanner.readRSSI()
        #expect(pNew.readRequests == 1)
        scanner.handleRSSI(from: pOld, rssi: -46, failed: false)
        #expect(!scanner.peripheralDidDisconnect(pOld))
        #expect(samples.isEmpty)
        scanner.handleRSSI(from: pNew, rssi: -68, failed: false)
        #expect(samples.count == 1)
        #expect(samples[0].rssi == -68)
        #expect(samples[0].epoch == 3)

        // 3) 换绑到 B 后，A 的迟到成功/错误/断开回调均被隔离，B 正常读数
        scanner.readRSSI()
        #expect(pNew.readRequests == 2)
        scanner.bind(idB)
        scanner.epoch = 4
        #expect(!scanner.peripheralDidConnect(pNew))
        let pB = FakeRSSIPeripheral(id: idB)
        #expect(scanner.peripheralDidConnect(pB))
        scanner.readRSSI()
        #expect(pB.readRequests == 1)

        scanner.handleRSSI(from: pNew, rssi: -40, failed: false)
        scanner.handleRSSI(from: pNew, rssi: nil, failed: true)
        #expect(!scanner.peripheralDidDisconnect(pNew))
        #expect(samples.count == 1)

        scanner.handleRSSI(from: pB, rssi: -61, failed: false)
        #expect(samples.count == 2)
        #expect(samples[1].rssi == -61)
        #expect(samples[1].epoch == 4)

        // 4) 同实例断连重连：断连后、新连接尚未读数前的迟到回调被丢弃，新连接可继续读数
        scanner.readRSSI()
        #expect(pB.readRequests == 2)
        #expect(scanner.peripheralDidDisconnect(pB))
        scanner.epoch = 5
        #expect(scanner.peripheralDidConnect(pB))
        scanner.handleRSSI(from: pB, rssi: -35, failed: false)
        #expect(samples.count == 2)
        scanner.readRSSI()
        #expect(pB.readRequests == 3)
        scanner.handleRSSI(from: pB, rssi: -63, failed: false)
        #expect(samples.count == 3)
        #expect(samples[2].rssi == -63)
        #expect(samples[2].epoch == 5)
    }

    @Test("被动模式不保留连接：连接回调被拒绝，不建立在途读取")
    func passiveModeRejectsConnection() {
        let id = UUID()
        let scanner = makeTestScanner(bind: id)
        defer { scanner.stop() }
        scanner.mode = .passive

        let p = FakeRSSIPeripheral(id: id)
        #expect(!scanner.peripheralDidConnect(p))
        scanner.readRSSI()
        #expect(p.readRequests == 0)
        #expect(scanner.readTracker.activeConnectionID == nil)
    }

    @Test("在途读取超时未回调：不在原连接重发，回收连接；迟到回调被丢弃，重连后以当前 epoch 恢复读数")
    func stalledReadRecyclesConnection() {
        let id = UUID()
        let clock = TestClock()
        let scanner = makeTestScanner(bind: id, clock: clock, readTimeout: .seconds(5))
        defer { scanner.stop() }
        var samples: [(rssi: Int, epoch: Int)] = []
        scanner.onSample = { rssi, epoch in samples.append((rssi, epoch)) }
        scanner.epoch = 1

        let p = FakeRSSIPeripheral(id: id)
        #expect(scanner.peripheralDidConnect(p))
        scanner.readRSSI()
        #expect(p.readRequests == 1)

        // 未到超时：仍视为在途，不重发
        clock.advance(seconds: 4)
        scanner.readRSSI()
        #expect(p.readRequests == 1)
        #expect(scanner.readTracker.activeConnectionID != nil)

        // 到达超时：回收整条连接，不在原连接上重发（避免新旧回调无法区分）
        clock.advance(seconds: 1)
        scanner.readRSSI()
        #expect(p.readRequests == 1)
        #expect(scanner.readTracker.activeConnectionID == nil)
        #expect(scanner.readTracker.inFlight == nil)

        // 卡住的请求迟到回调：连接代际已作废，丢弃
        scanner.handleRSSI(from: p, rssi: -50, failed: false)
        #expect(samples.isEmpty)
        scanner.readRSSI()
        #expect(p.readRequests == 1)

        // 重连（同实例或新实例均可）：新代际正常读数，带当前 epoch
        scanner.epoch = 2
        #expect(scanner.peripheralDidConnect(p))
        scanner.readRSSI()
        #expect(p.readRequests == 2)
        scanner.handleRSSI(from: p, rssi: -57, failed: false)
        #expect(samples.count == 1)
        #expect(samples[0].rssi == -57)
        #expect(samples[0].epoch == 2)
    }

    @Test("RSSIReadTracker：超时边界与非活跃连接")
    func trackerTimeoutBoundaries() {
        let t0 = ContinuousClock.now
        let peripheralID = UUID()
        let owner = FakeRSSIPeripheral(id: peripheralID)
        let instance = ObjectIdentifier(owner)
        var tracker = RSSIReadTracker(readTimeout: .seconds(5))

        #expect(tracker.beginRead(peripheralID: peripheralID, instanceID: instance, epoch: 1, at: t0) == .notConnected)

        tracker.activateConnection(peripheralID: peripheralID, instanceID: instance)
        guard case .started(let req) = tracker.beginRead(peripheralID: peripheralID, instanceID: instance, epoch: 1, at: t0)
        else {
            Issue.record("首次读取应登记在途请求")
            return
        }
        #expect(req.epoch == 1)
        #expect(
            tracker.beginRead(peripheralID: peripheralID, instanceID: instance, epoch: 2, at: t0 + .milliseconds(4_999))
                == .busy)
        #expect(
            tracker.beginRead(peripheralID: peripheralID, instanceID: instance, epoch: 2, at: t0 + .seconds(5))
                == .timedOut(req))
    }

    @Test("CoreBluetooth resetting 与 poweredOff 严格区分")
    func resettingDistinctFromPoweredOff() {
        let scanner = Doorman.Scanner(makeCentral: { _ in nil })
        var events: [BluetoothAvailability] = []
        scanner.onAvailability = { events.append($0) }

        scanner.handleState(.resetting)
        scanner.handleState(.poweredOff)
        scanner.handleState(.poweredOn)

        #expect(events == [.resetting, .poweredOff, .poweredOn])
    }
}
