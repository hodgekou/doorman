import AppKit
import CoreBluetooth
import DoormanCore
import Foundation
import Testing

@testable import Doorman

// MARK: - 测试替身与可控时钟

@MainActor
private final class TestClock {
    var now: Instant
    var date: Date

    init(now: Instant = .now, date: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.now = now
        self.date = date
    }

    func advance(seconds: Int) {
        now += .seconds(seconds)
        date = date.addingTimeInterval(TimeInterval(seconds))
    }
}

@MainActor
private final class FakeScanner: ScannerControlling {
    var onSample: (@MainActor (_ rssi: Int, _ epoch: Int) -> Void)?
    var onAvailability: (@MainActor (BluetoothAvailability) -> Void)?
    var onDiscoveredChange: (@MainActor ([DiscoveredDevice]) -> Void)?
    var epoch = 0
    var mode: SamplingMode = .active

    private(set) var startCalls = 0
    private(set) var stopCalls = 0
    private(set) var isRunning = false
    private(set) var boundID: UUID?
    private(set) var discoveryEnabled = false

    func start() {
        startCalls += 1
        isRunning = true
    }

    func stop() {
        stopCalls += 1
        isRunning = false
    }

    func bind(_ id: UUID?) {
        boundID = id
    }

    func setDiscovery(_ enabled: Bool) {
        discoveryEnabled = enabled
    }

    func emitAvailability(_ availability: BluetoothAvailability) {
        onAvailability?(availability)
    }

    func emitSample(_ rssi: Int, epoch: Int? = nil) {
        onSample?(rssi, epoch ?? self.epoch)
    }
}

@MainActor
private final class FakeSessionObserver: SessionObserving {
    var onStateChange: (@MainActor (SessionState) -> Void)?
    var onWillSleep: (@MainActor () -> Void)?
    var onDidWake: (@MainActor () -> Void)?
    var onSessionResignActive: (@MainActor () -> Void)?
    var onSessionBecomeActive: (@MainActor () -> Void)?

    var state: SessionState = .unlocked
    var pollStates: [SessionState] = []
    private(set) var pollCalls = 0

    func poll() {
        pollCalls += 1
        if !pollStates.isEmpty {
            let next = pollStates.removeFirst()
            setState(next)
        }
    }

    func setState(_ newState: SessionState) {
        guard newState != state else { return }
        state = newState
        onStateChange?(newState)
    }

    func triggerWillSleep() {
        onWillSleep?()
    }

    func triggerDidWake() {
        onDidWake?()
    }

    func triggerResignActive() {
        onSessionResignActive?()
    }

    func triggerBecomeActive() {
        onSessionBecomeActive?()
    }
}

@MainActor
private final class FakeOverlay: WarningPresenting {
    private(set) var isShowing = false
    private(set) var showCalls = 0
    private(set) var hideCalls = 0

    func show(until: Instant, total: Int, deviceName: String) {
        showCalls += 1
        isShowing = true
    }

    func update(now: Instant) {}

    func hide() {
        hideCalls += 1
        isShowing = false
    }
}

@MainActor
private final class FakeNotifier: Notifying {
    struct Posted: Equatable {
        let id: String
        let title: String
        let body: String
    }

    private(set) var posted: [Posted] = []

    func requestAuthorization(_ completion: (@MainActor @Sendable () -> Void)?) {
        completion?()
    }

    func fetchPermission(_ completion: @escaping @MainActor @Sendable (PermissionStatus) -> Void) {
        completion(.granted)
    }

    func post(id: String, title: String, body: String) {
        posted.append(Posted(id: id, title: title, body: body))
    }

    func count(id: String) -> Int {
        posted.filter { $0.id == id }.count
    }
}

@MainActor
private final class FakeLockMethod: LockMethod {
    let kind: LockMethodKind
    var canLock: Bool
    var lockResult = true
    private(set) var lockCalls = 0

    init(kind: LockMethodKind = .privateSAC, canLock: Bool = true) {
        self.kind = kind
        self.canLock = canLock
    }

    func lock() -> Bool {
        lockCalls += 1
        return lockResult
    }
}

@MainActor
private final class FakeRSSIPeripheral: RSSIPeripheral {
    let peripheralID: UUID
    var isConnected: Bool
    private(set) var readRequests = 0

    init(id: UUID, isConnected: Bool = true) {
        self.peripheralID = id
        self.isConnected = isConnected
    }

    func requestRSSI() {
        readRequests += 1
    }
}

@MainActor
private final class TestHarness {
    let clock = TestClock()
    let scanner = FakeScanner()
    let session = FakeSessionObserver()
    let overlay = FakeOverlay()
    let notifier = FakeNotifier()
    let lockMethod = FakeLockMethod()
    let notificationCenter = NotificationCenter()

    var idleSeconds: Double? = 0
    var visibleWindows = Set<ObjectIdentifier>()
    private(set) var saveSettingsCalls = 0
    private(set) var saveLogCalls = 0
    private(set) var idleReadsForLivePublish = 0

    let model: AppModel
    let deviceID = UUID()

    init(configure: ((inout AppSettings) -> Void)? = nil) {
        var settings = AppSettings()
        settings.onboardingCompleted = true
        settings.boundDeviceID = deviceID
        settings.boundDeviceName = "Test Watch"
        settings.autoLockEnabled = true
        configure?(&settings)

        let clock = self.clock
        let scanner = self.scanner
        let session = self.session
        let overlay = self.overlay
        let notifier = self.notifier
        let lockMethod = self.lockMethod
        let notificationCenter = self.notificationCenter

        var harnessBox: TestHarness?
        let deps = AppModel.Dependencies(
            scanner: scanner,
            sessionObserver: session,
            overlay: overlay,
            notifier: notifier,
            makeLockMethod: { _ in lockMethod },
            now: { clock.now },
            date: { clock.date },
            lastInputAt: { now in
                guard let idle = harnessBox?.idleSeconds else { return nil }
                return now - .seconds(idle)
            },
            secondsSinceLastInput: {
                harnessBox?.idleReadsForLivePublish += 1
                return harnessBox?.idleSeconds
            },
            bluetoothPermission: { .granted },
            accessibilityTrusted: { true },
            saveSettings: { _ in harnessBox?.saveSettingsCalls += 1 },
            saveLog: { _ in harnessBox?.saveLogCalls += 1 },
            notificationCenter: notificationCenter,
            isWindowVisible: { window in
                harnessBox?.visibleWindows.contains(ObjectIdentifier(window)) ?? false
            }
        )

        self.model = AppModel(initialSettings: settings, dependencies: deps, autoStart: false)
        harnessBox = self
    }

    /// 让设备建立在场状态（蓝牙打开 + 收到一次强信号）。
    func bringNear() {
        scanner.emitAvailability(.poweredOn)
        scanner.emitSample(-55)
        model.tick()
    }

    /// 让设备平滑值跌破离开阈值并熬过 leaveDelay，进入 .away。
    func walkAway(idle: Double = 20) {
        idleSeconds = idle
        for _ in 0..<5 {
            clock.advance(seconds: 1)
            scanner.emitSample(-90)
            model.tick()
        }
        // leaveDelay 默认 5 秒，多走几秒确保离开倒计时完成
        for _ in 0..<6 {
            clock.advance(seconds: 1)
            scanner.emitSample(-90)
            model.tick()
        }
    }

    func step(seconds: Int = 1, idle: Double? = nil) {
        if let idle { idleSeconds = idle }
        for _ in 0..<seconds {
            clock.advance(seconds: 1)
            model.tick()
        }
    }
}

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

        // 恢复后进入蓝牙关闭不可用状态，不补锁
        h.model.resume()
        #expect(h.model.presence == .unavailable(.bluetoothOff))
        #expect(h.model.gatePhase == .closed)
        h.step(seconds: 20, idle: 40)
        #expect(h.model.autoLockCalls == 0)
        #expect(h.notifier.posted.isEmpty)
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
        h.step(seconds: 20, idle: 40)
        #expect(h.model.autoLockCalls == 0)
        #expect(h.notifier.posted.isEmpty)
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
}

// MARK: - 6. @Published settings 归一化不重入

@Suite("6 · settings 归一化去重入")
@MainActor
struct SettingsNormalizationFixTests {
    @Test("归一化后有变化、归一化后无变化、合法值直接修改的副作用次数分别为 1、0、1")
    func settingsDidSetSideEffectCounts() {
        let h = TestHarness()
        let baseApply = h.model.applySettingsCount
        let baseSave = h.saveSettingsCalls

        // 1) 归一化后有变化：-60 -> -10 被夹到 -40，最终值相对原值有变化 => 1 次
        h.model.settings.presentRSSI = -10
        #expect(h.model.settings.presentRSSI == -40)
        #expect(h.model.applySettingsCount - baseApply == 1)
        #expect(h.saveSettingsCalls - baseSave == 1)

        // 2) 归一化后无变化：当前已是 -40，再设为 -10 夹回 -40 => 0 次
        let applyBeforeNoop = h.model.applySettingsCount
        let saveBeforeNoop = h.saveSettingsCalls
        h.model.settings.presentRSSI = -10
        #expect(h.model.settings.presentRSSI == -40)
        #expect(h.model.applySettingsCount - applyBeforeNoop == 0)
        #expect(h.saveSettingsCalls - saveBeforeNoop == 0)

        // 3) 合法值直接修改：-40 -> -55 => 1 次
        let applyBeforeValid = h.model.applySettingsCount
        let saveBeforeValid = h.saveSettingsCalls
        h.model.settings.presentRSSI = -55
        #expect(h.model.settings.presentRSSI == -55)
        #expect(h.model.applySettingsCount - applyBeforeValid == 1)
        #expect(h.saveSettingsCalls - saveBeforeValid == 1)
    }
}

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
