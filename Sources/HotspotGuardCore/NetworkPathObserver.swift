import Foundation
import Network

/// Reports when the system's network route changes.
///
/// Complements polling rather than replacing it: `NWPathMonitor` knows whether
/// a route *exists*, not whether the internet is reachable through it — a
/// captive portal looks perfectly satisfied. So the path event is used as a
/// trigger to check now, and the probe still decides the answer.
public protocol NetworkPathObserver: AnyObject, Sendable {
    /// Starts delivering changes. `isSatisfied` is `true` when a usable route
    /// exists. Called on an arbitrary queue.
    func start(onChange: @escaping @Sendable (Bool) -> Void)
    func stop()
}

/// `NWPathMonitor`-backed implementation.
public final class SystemNetworkPathObserver: NetworkPathObserver, @unchecked Sendable {
    private final class LastPath: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool?
        func changed(to newValue: Bool) -> Bool {
            lock.withLock {
                guard value != newValue else { return false }
                value = newValue
                return true
            }
        }
    }
    // NWPathMonitor is not Sendable and must not be restarted after cancel, so
    // a fresh monitor is created per start() and all access is serialised on
    // `queue` — which is what makes the @unchecked conformance sound.
    private let queue = DispatchQueue(label: "com.yaroslavkv.hotspotguard.path", qos: .utility)
    private var monitor: NWPathMonitor?

    public init() {}

    public func start(onChange: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard monitor == nil else { return }

            let monitor = NWPathMonitor()
            self.monitor = monitor

            let lastSatisfied = LastPath()
            monitor.pathUpdateHandler = { path in
                let isSatisfied = (path.status == .satisfied)
                // NWPathMonitor fires on any path attribute change (interface
                // ordering, DNS, constrained-ness). Only forward transitions of
                // the thing we actually care about.
                guard lastSatisfied.changed(to: isSatisfied) else { return }
                onChange(isSatisfied)
            }
            monitor.start(queue: queue)
        }
    }

    public func stop() {
        queue.async { [self] in
            monitor?.cancel()
            monitor = nil
        }
    }
}
