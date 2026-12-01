import AppKit
import CoreBluetooth
import DoormanCore
import Foundation
import Testing

@testable import Doorman

// MARK: - 测试替身与可控时钟

@MainActor
final class TestClock {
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
final class FakeScanner: ScannerControlling {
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
final class FakeSessionObserver: SessionObserving {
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
final class FakeOverlay: WarningPresenting {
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
final class FakeNotifier: Notifying {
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
final class FakeLockMethod: LockMethod {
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
final class FakeRSSIPeripheral: RSSIPeripheral {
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
final class TestHarness {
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
            loginItemEnabled: { false },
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
