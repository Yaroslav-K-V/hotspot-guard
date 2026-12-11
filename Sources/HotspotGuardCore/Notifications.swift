import Foundation
import UserNotifications
import os

/// Abstracting UNUserNotificationCenter for testability.
public protocol UserNotificationCenterProtocol: Sendable {
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool
    func add(_ request: UNNotificationRequest) async throws
}

/// A wrapper for the system UNUserNotificationCenter.
public struct UserNotificationCenterWrapper: UserNotificationCenterProtocol, @unchecked Sendable {
    // UNUserNotificationCenter is documented as safe for simultaneous use;
    // the SDK does not yet declare it Sendable. Resolve the default lazily
    // because .current() raises an exception in unbundled executables.
    private let suppliedCenter: UNUserNotificationCenter?
    public init(center: UNUserNotificationCenter? = nil) {
        suppliedCenter = center
    }

    public func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        try await (suppliedCenter ?? .current()).requestAuthorization(options: options)
    }

    public func add(_ request: UNNotificationRequest) async throws {
        try await (suppliedCenter ?? .current()).add(request)
    }
}

/// Delivers user-visible alerts.
///
/// Abstracted so tests can assert that a notification was raised without
/// actually posting one.
public protocol NotificationPresenter: Sendable {
    func requestAuthorization() async
    func present(title: String, body: String) async
}

/// `UNUserNotificationCenter`-backed implementation.
public final class UserNotificationPresenter: NotificationPresenter {
    private let center: UserNotificationCenterProtocol
    private let checkIsAvailable: @Sendable () -> Bool

    public init(
        center: UserNotificationCenterProtocol = UserNotificationCenterWrapper(),
        isAvailable: @escaping @Sendable () -> Bool = { Bundle.main.bundleIdentifier != nil }
    ) {
        self.center = center
        self.checkIsAvailable = isAvailable
    }

    /// `UNUserNotificationCenter.current()` raises an Objective-C exception —
    /// not a catchable Swift error — when the process has no bundle identifier.
    ///
    /// That is exactly the case under `swift run`, so guard rather than crash.
    private var isAvailable: Bool {
        checkIsAvailable()
    }

    public func requestAuthorization() async {
        guard isAvailable else { return }
        do {
            _ = try await center.requestAuthorization(options: [.alert, .sound])
        } catch {
            // A denied or failed request is not fatal: the app keeps working,
            // it just cannot raise alerts. The event log still records failures.
            Logger(subsystem: "HotspotGuard", category: "Notifications").error(
                "notification authorization failed — \(error.localizedDescription)")
        }
    }

    public func present(title: String, body: String) async {
        guard isAvailable else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil // deliver immediately
        )

        do {
            try await center.add(request)
        } catch {
            Logger(subsystem: "HotspotGuard", category: "Notifications").error(
                "could not post notification — \(error.localizedDescription)")
        }
    }
}
