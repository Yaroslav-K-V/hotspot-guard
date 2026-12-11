import Foundation
import HotspotGuardCore

@MainActor
func main() async {
    let args = Array(CommandLine.arguments.dropFirst())
    let positional = args.filter { $0 != "--json" }
    let valid =
        positional == ["status"] || positional == ["check"] || positional == ["reconnect"]
        || positional == ["networks"] || positional == ["networks", "list"] || positional == ["help"]
        || positional.isEmpty
    guard valid, args.filter({ $0 == "--json" }).count <= 1,
        !(args.contains("--json") && (positional.isEmpty || positional == ["help"]))
    else {
        fputs("Invalid arguments. Run 'hotspotguard-cli help' for usage.\n", stderr)
        exit(2)
    }
    let command = positional.first ?? "help"
    let isJSON = args.contains("--json")

    #if DEBUG
        let testMode = ProcessInfo.processInfo.environment["HOTSPOTGUARD_CLI_TEST_MODE"]
        let defaults = testMode == nil ? UserDefaults.standard : UserDefaults(suiteName: UUID().uuidString)!
        let probe: any ConnectivityProbe =
            testMode == nil ? TCPConnectivityProbe() : CLITestProbe(mode: testMode ?? "")
        let wifi: any WiFiController = testMode == nil ? CoreWLANController() : CLITestWiFi()
    #else
        let defaults = UserDefaults.standard
        let probe: any ConnectivityProbe = TCPConnectivityProbe()
        let wifi: any WiFiController = CoreWLANController()
    #endif
    let settings = AppSettings(defaults: defaults)
    let log = EventLog(capacity: Defaults.eventLogCapacity)

    let manager = ConnectionManager(
        settings: settings,
        log: log,
        probe: probe,
        wifi: wifi,
        notifier: TerminalNotifier(),
        pathObserver: nil, // CLI doesn't need path observation for one-shot
        sleepObserver: nil,
        probeTimeout: Defaults.probeTimeout,
        postAssociationDelay: Defaults.postAssociationDelay,
        passwordProvider: { ssid in
            #if DEBUG
                if ProcessInfo.processInfo.environment["HOTSPOTGUARD_DEV_MOCK_KEYCHAIN"] == "1" {
                    return "mock_password"
                }
            #endif
            return try? KeychainHelper.password(account: ssid)
        }
    )

    switch command {
    case "status":
        let ssid = await wifi.currentSSID()
        let result = await probe.check(timeout: Defaults.probeTimeout)
        let state: ConnectionManager.State
        switch result.status {
        case .online: state = .connected
        case .offline: state = .disconnected
        case .captivePortal: state = .captivePortal
        }
        printStatus(state: state, ssid: ssid, latency: result.latencyMilliseconds, isJSON: isJSON)
        if result.status != .online { exit(1) }
    case "check":
        await manager.tick()
        await runStatus(manager: manager, isJSON: isJSON)
        if manager.state != .connected { exit(1) }
    case "reconnect":
        await manager.reconnectNow()
        await runStatus(manager: manager, isJSON: isJSON)
        if manager.state != .connected { exit(1) }
    case "networks":
        runNetworksList(settings: settings, isJSON: isJSON)
    default:
        printUsage()
    }
}

@MainActor
func runStatus(manager: ConnectionManager, isJSON: Bool) async {
    printStatus(
        state: manager.state, ssid: manager.currentSSID,
        latency: manager.lastLatencyMilliseconds, isJSON: isJSON)
}

func printStatus(state: ConnectionManager.State, ssid: String?, latency: Int?, isJSON: Bool) {
    let stateString: String
    switch state {
    case .idle: stateString = "idle"
    case .connected: stateString = "connected"
    case .reconnecting: stateString = "reconnecting"
    case .disconnected: stateString = "disconnected"
    case .captivePortal: stateString = "captivePortal"
    }

    if isJSON {
        let statusDict: [String: Any] = [
            "state": stateString,
            "currentSSID": ssid ?? NSNull(),
            "lastLatency": latency ?? NSNull(),
        ]
        if let data = try? JSONSerialization.data(withJSONObject: statusDict, options: .prettyPrinted),
            let string = String(data: data, encoding: .utf8)
        {
            print(string)
        }
    } else {
        print("State: \(stateString)")
        if let ssid {
            print("Current SSID: \(ssid)")
        } else {
            print("Current SSID: None")
        }
        if let latency {
            print("Latency: \(latency)ms")
        }
    }
}

@MainActor
func runNetworksList(settings: AppSettings, isJSON: Bool) {
    let networks = settings.networks.map { $0.ssid }
    if isJSON {
        if let data = try? JSONSerialization.data(withJSONObject: networks, options: .prettyPrinted),
            let string = String(data: data, encoding: .utf8)
        {
            print(string)
        }
    } else {
        if networks.isEmpty {
            print("No networks configured.")
        } else {
            print("Configured Networks:")
            for (index, network) in networks.enumerated() {
                print("\(index + 1). \(network)")
            }
        }
    }
}

func printUsage() {
    print(
        """
        Usage: hotspotguard-cli <command> [--json]

        Commands:
          status          Checks connectivity without reconnecting
          check           Forces a single tick/check of the connection
          reconnect       Forces a reconnect attempt
          networks list   Lists the currently configured network SSIDs
        """)
}

struct TerminalNotifier: NotificationPresenter {
    func requestAuthorization() async {}
    func present(title: String, body: String) async {
        fputs("[NOTIFICATION] \(title)\n\(body)\n", stderr)
    }
}

#if DEBUG
    private struct CLITestProbe: ConnectivityProbe {
        let mode: String
        func check(timeout: TimeInterval) async -> ConnectivityResult {
            if mode == "portal" {
                return ConnectivityResult(status: .captivePortal, latency: .milliseconds(5), respondingHost: nil)
            }
            return mode == "online"
                ? ConnectivityResult(status: .online, latency: .milliseconds(5), respondingHost: nil) : .offline
        }
    }

    private struct CLITestWiFi: WiFiController {
        func currentSSID() async -> String? { nil }
        func isPoweredOn() async -> Bool { true }
        func associate(ssid: String, password: String) async throws { throw CancellationError() }
    }
#endif

await main()
