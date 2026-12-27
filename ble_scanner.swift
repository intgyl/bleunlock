import Foundation
import CoreBluetooth
import AppKit

struct ScannerConfig {
    var targetUUID: UUID
    var streamMode: Bool = false
    var passiveOnly: Bool = false
    var singleShotTimeout: TimeInterval = 5.0
    var activeInterval: TimeInterval = 2.0
    var fallbackTimeout: TimeInterval = 10.0
    var tickInterval: TimeInterval = 2.0
    var fastReconnectDelay: TimeInterval = 0.5
    var healthyLinkDuration: TimeInterval = 10.0
    var staleConnectRefreshSec: TimeInterval = 15.0
}

func printUsage() {
    let usage = """
    Usage:
      ble_scanner_tool <UUID> [--timeout <sec>]
      ble_scanner_tool --stream <UUID> [--passive] [--active-interval <sec>] [--fallback-timeout <sec>] [--tick-interval <sec>]
    """
    fputs(usage + "\n", stderr)
}

func parsePositiveDouble(_ value: String, minVal: Double, flag: String) -> Double {
    guard let parsed = Double(value), parsed.isFinite, parsed >= minVal else {
        fputs("ERROR: Invalid value for \(flag): \(value) (must be >= \(minVal))\n", stderr)
        exit(1)
    }
    return parsed
}

func parseArgs() -> ScannerConfig {
    let args = Array(CommandLine.arguments.dropFirst())
    if args.isEmpty {
        printUsage()
        exit(1)
    }

    var streamMode = false
    var passiveOnly = false
    var singleShotTimeout: TimeInterval = 5.0
    var activeInterval: TimeInterval = 2.0
    var fallbackTimeout: TimeInterval = 10.0
    var tickInterval: TimeInterval = 2.0
    var uuidString: String?

    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            printUsage()
            exit(0)
        case "--stream":
            streamMode = true
        case "--passive":
            passiveOnly = true
        case "--timeout":
            i += 1
            guard i < args.count else {
                fputs("ERROR: Missing value for --timeout\n", stderr)
                exit(1)
            }
            singleShotTimeout = parsePositiveDouble(args[i], minVal: 0.5, flag: "--timeout")
        case "--active-interval":
            i += 1
            guard i < args.count else {
                fputs("ERROR: Missing value for --active-interval\n", stderr)
                exit(1)
            }
            activeInterval = parsePositiveDouble(args[i], minVal: 0.5, flag: "--active-interval")
        case "--fallback-timeout":
            i += 1
            guard i < args.count else {
                fputs("ERROR: Missing value for --fallback-timeout\n", stderr)
                exit(1)
            }
            fallbackTimeout = parsePositiveDouble(args[i], minVal: 3.0, flag: "--fallback-timeout")
        case "--tick-interval":
            i += 1
            guard i < args.count else {
                fputs("ERROR: Missing value for --tick-interval\n", stderr)
                exit(1)
            }
            tickInterval = parsePositiveDouble(args[i], minVal: 0.5, flag: "--tick-interval")
        default:
            if arg.hasPrefix("-") {
                fputs("ERROR: Unknown option: \(arg)\n", stderr)
                printUsage()
                exit(1)
            }
            if uuidString != nil {
                fputs("ERROR: Unexpected positional argument: \(arg)\n", stderr)
                printUsage()
                exit(1)
            }
            uuidString = arg
        }
        i += 1
    }

    guard let rawUUID = uuidString, let parsedUUID = UUID(uuidString: rawUUID) else {
        fputs("ERROR: A valid target device UUID is required.\n", stderr)
        printUsage()
        exit(1)
    }

    // Ensure fallback timeout leaves room for at least two active poll cycles.
    let safeFallback = max(fallbackTimeout, activeInterval * 2.0 + 1.0)
    return ScannerConfig(
        targetUUID: parsedUUID,
        streamMode: streamMode,
        passiveOnly: passiveOnly,
        singleShotTimeout: singleShotTimeout,
        activeInterval: activeInterval,
        fallbackTimeout: safeFallback,
        tickInterval: tickInterval
    )
}

func isValidRSSI(_ rssi: Int) -> Bool {
    // CoreBluetooth reports 127 (0x7F) when RSSI is unavailable, and <= -127 or >= 0 are non-physical for BLE.
    return rssi < 0 && rssi > -127
}

func unixTimestamp() -> Int {
    return Int(Date().timeIntervalSince1970)
}

final class BLEScanner: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let config: ScannerConfig
    private var centralManager: CBCentralManager?
    private var monitoredPeripheral: CBPeripheral?

    private var singleShotTimer: Timer?
    private var tickTimer: Timer?
    private var activePollTimer: Timer?
    private var reconnectTimer: Timer?

    private var inActiveMode = false
    private var connectedAt: Date?
    private var connectingStartedAt: Date?
    private var lastActiveReadAt: Date = .distantPast
    private var lastPassiveEmitAt: Date = .distantPast
    private var rapidDisconnectCount = 0
    private var isShuttingDown = false
    private var isSystemSleeping = false
    private var ignoreNextDisconnectCallback = false
    private var sigIntSource: DispatchSourceSignal?
    private var sigTermSource: DispatchSourceSignal?

    init(config: ScannerConfig) {
        self.config = config
        super.init()
        signal(SIGPIPE, SIG_IGN)
        setupSignalHandlers()
        if config.streamMode {
            setupSystemObservers()
            startTickTimer()
        }
        centralManager = CBCentralManager(
            delegate: self,
            queue: nil,
            options: [CBCentralManagerOptionShowPowerAlertKey: !config.streamMode]
        )
    }

    private func setupSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSource.setEventHandler { [weak self] in
            self?.shutdown(exitCode: 0)
        }
        intSource.resume()
        sigIntSource = intSource

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource.setEventHandler { [weak self] in
            self?.shutdown(exitCode: 0)
        }
        termSource.resume()
        sigTermSource = termSource
    }

    private func setupSystemObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(
            self,
            selector: #selector(handleSystemSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        wsCenter.addObserver(
            self,
            selector: #selector(handleSystemWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            self,
            selector: #selector(handleScreenLocked),
            name: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil
        )
        dnc.addObserver(
            self,
            selector: #selector(handleScreenUnlocked),
            name: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )
    }

    private func emitLine(_ line: String) {
        let output = line + "\n"
        if fputs(output, stdout) == EOF || fflush(stdout) != 0 {
            // Downstream reader closed the pipe; terminate cleanly instead of lingering.
            shutdown(exitCode: 0)
        }
    }

    private func emitEvent(_ name: String, _ details: String? = nil) {
        if let details, !details.isEmpty {
            emitLine("\(name) \(unixTimestamp()) \(details)")
        } else {
            emitLine("\(name) \(unixTimestamp())")
        }
    }

    private func scheduleTimer(interval: TimeInterval, repeats: Bool, block: @escaping () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in
            block()
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func startTickTimer() {
        tickTimer?.invalidate()
        tickTimer = scheduleTimer(interval: config.tickInterval, repeats: true) { [weak self] in
            self?.emitEvent("TICK")
        }
    }

    private func startPassiveScan() {
        guard !isSystemSleeping else { return }
        guard let central = centralManager, central.state == .poweredOn else { return }
        guard !central.isScanning else { return }
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    private func nextReconnectDelay(healthyDisconnect: Bool) -> TimeInterval {
        if healthyDisconnect {
            rapidDisconnectCount = 0
            return config.fastReconnectDelay
        }
        rapidDisconnectCount = min(rapidDisconnectCount + 1, 6)
        return min(60.0, pow(2.0, Double(rapidDisconnectCount)))
    }

    private func teardownActiveConnection(cancelLink: Bool, modeReason: String?) {
        let wasActive = inActiveMode
        activePollTimer?.invalidate()
        activePollTimer = nil
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        inActiveMode = false
        connectedAt = nil
        connectingStartedAt = nil
        lastPassiveEmitAt = .distantPast

        if cancelLink, let central = centralManager, let peripheral = monitoredPeripheral {
            if peripheral.state == .connected || peripheral.state == .connecting {
                ignoreNextDisconnectCallback = true
                central.cancelPeripheralConnection(peripheral)
            }
        }

        if config.streamMode, wasActive, let modeReason {
            emitEvent("MODE", "passive \(modeReason)")
        }
    }

    // Direct CoreBluetooth connect() registers the known peripheral in the hardware Filter Accept List,
    // enabling sub-second recovery after peer-initiated idle disconnects even when background passive scans miss sparse ads.
    private func initiateDirectConnect(_ peripheral: CBPeripheral) {
        guard config.streamMode, !config.passiveOnly, !isSystemSleeping else { return }
        guard let central = centralManager, central.state == .poweredOn else { return }
        guard peripheral.state == .disconnected else { return }

        reconnectTimer?.invalidate()
        reconnectTimer = nil
        monitoredPeripheral = peripheral
        peripheral.delegate = self
        connectingStartedAt = Date()
        central.connect(peripheral, options: nil)
    }

    private func scheduleDirectReconnect(_ peripheral: CBPeripheral, delay: TimeInterval) {
        guard config.streamMode, !config.passiveOnly, !isSystemSleeping else { return }
        guard centralManager?.state == .poweredOn else { return }

        monitoredPeripheral = peripheral
        reconnectTimer?.invalidate()
        reconnectTimer = scheduleTimer(interval: delay, repeats: false) { [weak self] in
            guard let self else { return }
            self.reconnectTimer = nil
            guard let current = self.monitoredPeripheral else { return }
            self.initiateDirectConnect(current)
        }
    }

    private func retrieveAndConnectKnownPeripheral() {
        guard config.streamMode, !config.passiveOnly, !isSystemSleeping else { return }
        guard let central = centralManager, central.state == .poweredOn else { return }

        if let existing = monitoredPeripheral, existing.identifier == config.targetUUID {
            initiateDirectConnect(existing)
            return
        }
        if let retrieved = central.retrievePeripherals(withIdentifiers: [config.targetUUID]).first {
            monitoredPeripheral = retrieved
            initiateDirectConnect(retrieved)
        }
    }

    private func startActivePollWatchdog(for peripheral: CBPeripheral) {
        activePollTimer?.invalidate()
        lastActiveReadAt = Date()
        activePollTimer = scheduleTimer(interval: config.activeInterval, repeats: true) { [weak self] in
            guard let self else { return }
            guard let current = self.monitoredPeripheral, current.identifier == peripheral.identifier else {
                self.teardownActiveConnection(cancelLink: false, modeReason: "peripheral_changed")
                self.startPassiveScan()
                return
            }

            if Date().timeIntervalSince(self.lastActiveReadAt) > self.config.fallbackTimeout {
                let delay = self.nextReconnectDelay(healthyDisconnect: false)
                self.teardownActiveConnection(cancelLink: true, modeReason: "fallback_timeout")
                self.startPassiveScan()
                self.scheduleDirectReconnect(current, delay: delay)
                return
            }

            if current.state == .connected {
                current.readRSSI()
            } else {
                let delay = self.nextReconnectDelay(healthyDisconnect: false)
                self.teardownActiveConnection(cancelLink: false, modeReason: "link_lost")
                self.startPassiveScan()
                self.scheduleDirectReconnect(current, delay: delay)
            }
        }
    }

    private func shutdown(exitCode: Int32) {
        guard !isShuttingDown else { return }
        isShuttingDown = true

        singleShotTimer?.invalidate()
        tickTimer?.invalidate()
        activePollTimer?.invalidate()
        reconnectTimer?.invalidate()
        sigIntSource?.cancel()
        sigTermSource?.cancel()

        if let central = centralManager, central.state == .poweredOn {
            if let peripheral = monitoredPeripheral,
               (peripheral.state == .connected || peripheral.state == .connecting) {
                central.cancelPeripheralConnection(peripheral)
            }
            if central.isScanning {
                central.stopScan()
            }
        }

        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        fflush(stdout)
        exit(exitCode)
    }

    @objc private func handleSystemSleep() {
        isSystemSleeping = true
        emitEvent("SYSTEM_SLEEP")
        teardownActiveConnection(cancelLink: true, modeReason: "system_sleep")
        if let central = centralManager, central.state == .poweredOn, central.isScanning {
            central.stopScan()
        }
    }

    @objc private func handleSystemWake() {
        isSystemSleeping = false
        ignoreNextDisconnectCallback = false
        rapidDisconnectCount = 0
        lastPassiveEmitAt = .distantPast
        emitEvent("SYSTEM_WAKE")
        if centralManager?.state == .poweredOn {
            startPassiveScan()
            retrieveAndConnectKnownPeripheral()
        }
    }

    @objc private func handleScreenLocked() {
        emitEvent("LOCKED")
    }

    @objc private func handleScreenUnlocked() {
        emitEvent("UNLOCKED")
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if config.streamMode {
                ignoreNextDisconnectCallback = false
                rapidDisconnectCount = 0
                emitEvent("BT_ON")
                emitEvent("READY", config.passiveOnly ? "passive" : "active")
                startPassiveScan()
                retrieveAndConnectKnownPeripheral()
            } else {
                startPassiveScan()
                singleShotTimer?.invalidate()
                singleShotTimer = scheduleTimer(interval: config.singleShotTimeout, repeats: false) { [weak self] in
                    self?.emitLine("NONE")
                    self?.shutdown(exitCode: 0)
                }
            }
        case .poweredOff:
            if config.streamMode {
                teardownActiveConnection(cancelLink: false, modeReason: "bt_off")
                monitoredPeripheral = nil
                emitEvent("BT_OFF")
            } else {
                emitLine("ERROR: Bluetooth is powered off.")
                shutdown(exitCode: 1)
            }
        case .unauthorized, .unsupported:
            let msg = "Bluetooth unavailable (state=\(central.state.rawValue))"
            if config.streamMode {
                emitEvent("ERROR", msg)
            } else {
                emitLine("ERROR: \(msg)")
            }
            shutdown(exitCode: 1)
        case .resetting:
            if config.streamMode {
                teardownActiveConnection(cancelLink: false, modeReason: "bt_resetting")
                monitoredPeripheral = nil
                emitEvent("BT_OFF")
            }
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard peripheral.identifier == config.targetUUID else { return }
        let rssiValue = RSSI.intValue
        guard isValidRSSI(rssiValue) else { return }

        if !config.streamMode {
            emitLine("\(rssiValue)")
            shutdown(exitCode: 0)
            return
        }

        monitoredPeripheral = peripheral
        if !inActiveMode {
            let now = Date()
            // Deduplicate multi-channel advertising bursts arriving within the same sub-second window.
            if now.timeIntervalSince(lastPassiveEmitAt) >= 0.8 {
                lastPassiveEmitAt = now
                emitEvent("RSSI", "\(rssiValue) passive")
            }

            if !config.passiveOnly {
                if peripheral.state == .disconnected && reconnectTimer == nil {
                    initiateDirectConnect(peripheral)
                } else if peripheral.state == .connecting,
                          let started = connectingStartedAt,
                          now.timeIntervalSince(started) >= config.staleConnectRefreshSec {
                    // Refresh a stale pending connect attempt so bluetoothd re-engages fast connection scan.
                    ignoreNextDisconnectCallback = true
                    central.cancelPeripheralConnection(peripheral)
                    connectingStartedAt = nil
                    scheduleDirectReconnect(peripheral, delay: config.fastReconnectDelay)
                }
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard config.streamMode, peripheral.identifier == config.targetUUID else { return }
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        ignoreNextDisconnectCallback = false
        connectingStartedAt = nil
        connectedAt = Date()

        monitoredPeripheral = peripheral
        peripheral.delegate = self

        // Keep passive scanning active until the first valid readRSSI confirms link telemetry works.
        startActivePollWatchdog(for: peripheral)
        peripheral.readRSSI()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard config.streamMode, peripheral.identifier == config.targetUUID else { return }
        guard !isSystemSleeping else { return }
        if ignoreNextDisconnectCallback {
            ignoreNextDisconnectCallback = false
            return
        }
        let delay = nextReconnectDelay(healthyDisconnect: false)
        teardownActiveConnection(cancelLink: false, modeReason: "connect_failed")
        startPassiveScan()
        scheduleDirectReconnect(peripheral, delay: delay)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard config.streamMode, peripheral.identifier == config.targetUUID else { return }
        guard !isSystemSleeping else { return }
        if ignoreNextDisconnectCallback {
            ignoreNextDisconnectCallback = false
            return
        }
        let wasHealthy = connectedAt.map { Date().timeIntervalSince($0) >= config.healthyLinkDuration } ?? false
        let delay = nextReconnectDelay(healthyDisconnect: wasHealthy)
        teardownActiveConnection(cancelLink: false, modeReason: "disconnected")
        startPassiveScan()
        scheduleDirectReconnect(peripheral, delay: delay)
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard config.streamMode, peripheral.identifier == config.targetUUID else { return }
        if error != nil {
            if peripheral.state != .connected {
                let delay = nextReconnectDelay(healthyDisconnect: false)
                teardownActiveConnection(cancelLink: false, modeReason: "read_error")
                startPassiveScan()
                scheduleDirectReconnect(peripheral, delay: delay)
            }
            return
        }

        let rssiValue = RSSI.intValue
        guard isValidRSSI(rssiValue) else { return }

        lastActiveReadAt = Date()
        if !inActiveMode {
            inActiveMode = true
            if let central = centralManager, central.isScanning {
                central.stopScan()
            }
            emitEvent("MODE", "active connected")
        }
        emitEvent("RSSI", "\(rssiValue) active")
    }
}

let config = parseArgs()
let scanner = BLEScanner(config: config)
_ = scanner
RunLoop.main.run()
