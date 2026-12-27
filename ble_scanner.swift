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
    var connectTimeout: TimeInterval = 15.0
    var reconnectCooldown: TimeInterval = 15.0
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
    private var connectionTimer: Timer?

    private var inActiveMode = false
    private var lastActiveReadAt: Date = .distantPast
    private var lastPassiveEmitAt: Date = .distantPast
    private var connectCooldownUntil: Date = .distantPast
    private var isShuttingDown = false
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
        guard let central = centralManager, central.state == .poweredOn else { return }
        guard !central.isScanning else { return }
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    private func teardownActiveConnection(cancelLink: Bool, cooldown: Bool, modeReason: String?) {
        let wasActive = inActiveMode
        activePollTimer?.invalidate()
        activePollTimer = nil
        connectionTimer?.invalidate()
        connectionTimer = nil
        inActiveMode = false
        lastPassiveEmitAt = .distantPast

        if cooldown {
            connectCooldownUntil = Date().addingTimeInterval(config.reconnectCooldown)
        }

        if cancelLink, let central = centralManager, let peripheral = monitoredPeripheral {
            if peripheral.state == .connected || peripheral.state == .connecting {
                central.cancelPeripheralConnection(peripheral)
            }
        }

        if config.streamMode, wasActive, let modeReason {
            emitEvent("MODE", "passive \(modeReason)")
        }
    }

    private func attemptActiveConnect(_ peripheral: CBPeripheral) {
        guard config.streamMode, !config.passiveOnly else { return }
        guard let central = centralManager, central.state == .poweredOn else { return }
        guard peripheral.state == .disconnected else { return }
        guard Date() >= connectCooldownUntil else { return }
        guard connectionTimer == nil else { return }

        monitoredPeripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)

        connectionTimer = scheduleTimer(interval: config.connectTimeout, repeats: false) { [weak self] in
            guard let self else { return }
            self.connectionTimer = nil
            if let central = self.centralManager, let current = self.monitoredPeripheral, current.state == .connecting {
                central.cancelPeripheralConnection(current)
                self.connectCooldownUntil = Date().addingTimeInterval(self.config.reconnectCooldown)
                self.startPassiveScan()
            }
        }
    }

    private func startActivePollWatchdog(for peripheral: CBPeripheral) {
        activePollTimer?.invalidate()
        lastActiveReadAt = Date()
        activePollTimer = scheduleTimer(interval: config.activeInterval, repeats: true) { [weak self] in
            guard let self else { return }
            guard let current = self.monitoredPeripheral, current.identifier == peripheral.identifier else {
                self.teardownActiveConnection(cancelLink: false, cooldown: true, modeReason: "peripheral_changed")
                self.startPassiveScan()
                return
            }

            if Date().timeIntervalSince(self.lastActiveReadAt) > self.config.fallbackTimeout {
                self.teardownActiveConnection(cancelLink: true, cooldown: true, modeReason: "fallback_timeout")
                self.startPassiveScan()
                return
            }

            if current.state == .connected {
                current.readRSSI()
            } else {
                self.teardownActiveConnection(cancelLink: false, cooldown: true, modeReason: "link_lost")
                self.startPassiveScan()
            }
        }
    }

    private func shutdown(exitCode: Int32) {
        guard !isShuttingDown else { return }
        isShuttingDown = true

        singleShotTimer?.invalidate()
        tickTimer?.invalidate()
        activePollTimer?.invalidate()
        connectionTimer?.invalidate()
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
        emitEvent("SYSTEM_SLEEP")
        teardownActiveConnection(cancelLink: true, cooldown: false, modeReason: "system_sleep")
        if let central = centralManager, central.state == .poweredOn, central.isScanning {
            central.stopScan()
        }
    }

    @objc private func handleSystemWake() {
        emitEvent("SYSTEM_WAKE")
        connectCooldownUntil = .distantPast
        lastPassiveEmitAt = .distantPast
        if centralManager?.state == .poweredOn {
            startPassiveScan()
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
                emitEvent("BT_ON")
                emitEvent("READY", config.passiveOnly ? "passive" : "active")
                startPassiveScan()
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
                teardownActiveConnection(cancelLink: false, cooldown: false, modeReason: "bt_off")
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
                teardownActiveConnection(cancelLink: false, cooldown: false, modeReason: "bt_resetting")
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
            attemptActiveConnect(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard config.streamMode, peripheral.identifier == config.targetUUID else { return }
        connectionTimer?.invalidate()
        connectionTimer = nil
        connectCooldownUntil = .distantPast

        monitoredPeripheral = peripheral
        peripheral.delegate = self

        // Keep passive scanning active until the first valid readRSSI confirms link telemetry works.
        startActivePollWatchdog(for: peripheral)
        peripheral.readRSSI()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard config.streamMode, peripheral.identifier == config.targetUUID else { return }
        teardownActiveConnection(cancelLink: false, cooldown: true, modeReason: "connect_failed")
        startPassiveScan()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard config.streamMode, peripheral.identifier == config.targetUUID else { return }
        teardownActiveConnection(cancelLink: false, cooldown: true, modeReason: "disconnected")
        startPassiveScan()
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard config.streamMode, peripheral.identifier == config.targetUUID else { return }
        if error != nil {
            if peripheral.state != .connected {
                teardownActiveConnection(cancelLink: false, cooldown: true, modeReason: "read_error")
                startPassiveScan()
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
