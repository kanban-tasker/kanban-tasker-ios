import Foundation
import Observation
#if os(iOS)
import UIKit
import UserNotifications
#endif

@MainActor
@Observable
final class PushNotificationManager {
    private static let deviceIdDefaultsKey = "PushNotifications.DeviceId"

    var isDueRemindersEnabled = false
    var isWorking = false
    var errorMessage: String?
    var permissionDenied = false
    var needsNotificationPermission = false
    var apnsEnabled = false

    @ObservationIgnored private var api: KanbanAPIProviding?
    @ObservationIgnored private var deviceTokenHex: String?
    @ObservationIgnored private var backendDueRemindersEnabled = false

    var deviceId: String {
        if let existing = UserDefaults.standard.string(forKey: Self.deviceIdDefaultsKey), !existing.isEmpty {
            return existing
        }
        let created = UUID().uuidString
        UserDefaults.standard.set(created, forKey: Self.deviceIdDefaultsKey)
        return created
    }

    func configure(api: KanbanAPIProviding) {
        self.api = api
    }

    func bootstrapIfPossible(isSignedIn: Bool) async {
        guard isSignedIn else {
            clearLocalState()
            return
        }
        guard let api else { return }
        do {
            let preferences = try await api.getNotificationPreferences()
            try Task.checkCancellation()
            let config = try await api.getNotificationPushConfig()
            try Task.checkCancellation()
            backendDueRemindersEnabled = preferences.dueRemindersPushEnabled
            apnsEnabled = config.apnsEnabled
            #if os(iOS)
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            try Task.checkCancellation()
            permissionDenied = settings.authorizationStatus == .denied
            needsNotificationPermission = backendDueRemindersEnabled && apnsEnabled && settings.authorizationStatus == .notDetermined
            let isAuthorized = Self.isAuthorized(settings.authorizationStatus)
            isDueRemindersEnabled = backendDueRemindersEnabled && apnsEnabled && isAuthorized
            if isDueRemindersEnabled {
                UIApplication.shared.registerForRemoteNotifications()
                if let deviceTokenHex {
                    try await registerEndpoint(token: deviceTokenHex)
                }
            }
            #else
            isDueRemindersEnabled = false
            #endif
            try Task.checkCancellation()
            errorMessage = nil
        } catch {
            if !Task.isCancelled, !Self.isQuiet(error) {
                errorMessage = "Notification settings are temporarily unavailable."
            }
        }
    }

    func setDueRemindersEnabled(_ enabled: Bool) async {
        guard let api else { return }
        let previousValue = isDueRemindersEnabled
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }

        do {
            if enabled {
                let config = try await api.getNotificationPushConfig()
                guard config.apnsEnabled else {
                    errorMessage = "Task due reminders are not available from this Kanban API yet."
                    isDueRemindersEnabled = false
                    needsNotificationPermission = false
                    return
                }
                apnsEnabled = true
                #if os(iOS)
                let granted = try await requestPermissionIfNeeded()
                guard granted else {
                    permissionDenied = true
                    isDueRemindersEnabled = false
                    needsNotificationPermission = false
                    return
                }
                needsNotificationPermission = false
                #else
                errorMessage = "Push notifications are only available on iPhone and iPad."
                isDueRemindersEnabled = false
                needsNotificationPermission = false
                return
                #endif
            }

            if enabled {
                #if os(iOS)
                UIApplication.shared.registerForRemoteNotifications()
                #endif
            }

            let preferences = try await api.updateNotificationPreferences(
                UpdateNotificationPreferencesRequest(dueRemindersPushEnabled: enabled)
            )
            backendDueRemindersEnabled = preferences.dueRemindersPushEnabled
            isDueRemindersEnabled = preferences.dueRemindersPushEnabled
            if isDueRemindersEnabled {
                #if os(iOS)
                if let deviceTokenHex {
                    try await registerEndpoint(token: deviceTokenHex)
                }
                #endif
            }

            if !enabled {
                backendDueRemindersEnabled = false
                needsNotificationPermission = false
                await unregisterCurrentDevice()
            }
        } catch {
            isDueRemindersEnabled = previousValue
            errorMessage = APIError.userFacingMessage(for: error)
        }
    }

    func unregisterCurrentDevice() async {
        guard let api else { return }
        do {
            try await api.unregisterNotificationPushEndpoint(
                UnregisterNotificationPushEndpointRequest(provider: "apns", deviceId: deviceId)
            )
        } catch {
            if !Self.isQuiet(error) {
                errorMessage = "This device could not be removed from reminders right now."
            }
        }
    }

    func clearLocalState() {
        isDueRemindersEnabled = false
        isWorking = false
        errorMessage = nil
        permissionDenied = false
        needsNotificationPermission = false
        apnsEnabled = false
        deviceTokenHex = nil
        backendDueRemindersEnabled = false
    }

    nonisolated static func hexToken(from data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func registrationMetadata(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        environment: String = apnsMetadataEnvironment,
        timeZoneIdentifier: String = TimeZone.current.identifier,
        localeIdentifier: String = Locale.current.identifier
    ) -> [String: String] {
        [
            "bundleId": bundleIdentifier ?? "com.johnsontech.kanbantasker",
            "environment": environment,
            "timeZoneIdentifier": timeZoneIdentifier,
            "localeIdentifier": localeIdentifier
        ]
    }

    nonisolated static func resolvedAPNsEnvironment(
        signedEntitlementValue: String?,
        configuredEnvironment: String?,
        fallbackEnvironment: String
    ) -> String {
        if let signedEnvironment = normalizedAPNsEnvironment(signedEntitlementValue) {
            return signedEnvironment
        }
        if let configuredEnvironment = normalizedAPNsEnvironment(configuredEnvironment) {
            return configuredEnvironment
        }
        return normalizedAPNsEnvironment(fallbackEnvironment) ?? "production"
    }

    nonisolated static func apnsEnvironmentFromProvisioningProfile(_ data: Data) -> String? {
        let plistStartMarker = Data("<?xml".utf8)
        let plistEndMarker = Data("</plist>".utf8)
        guard
            let startRange = data.range(of: plistStartMarker),
            let endRange = data.range(of: plistEndMarker, options: [], in: startRange.lowerBound..<data.endIndex)
        else {
            return nil
        }

        let plistData = data.subdata(in: startRange.lowerBound..<endRange.upperBound)
        guard
            let profile = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
            let entitlements = profile["Entitlements"] as? [String: Any]
        else {
            return nil
        }
        return entitlements["aps-environment"] as? String
    }

    nonisolated private static var apnsMetadataEnvironment: String {
        let configuredEnvironment = Bundle.main.object(forInfoDictionaryKey: "APNS_ENVIRONMENT") as? String
        #if DEBUG
        let fallbackEnvironment = "sandbox"
        #else
        let fallbackEnvironment = "production"
        #endif
        return resolvedAPNsEnvironment(
            signedEntitlementValue: signedAPNSEntitlementValue,
            configuredEnvironment: configuredEnvironment,
            fallbackEnvironment: fallbackEnvironment
        )
    }

    nonisolated private static func normalizedAPNsEnvironment(_ value: String?) -> String? {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "development", "sandbox":
            return "sandbox"
        case "production":
            return "production"
        default:
            return nil
        }
    }

    nonisolated private static var signedAPNSEntitlementValue: String? {
        #if os(iOS)
        guard
            let profileURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            let profileData = try? Data(contentsOf: profileURL)
        else {
            return nil
        }
        return apnsEnvironmentFromProvisioningProfile(profileData)
        #else
        return nil
        #endif
    }

    #if os(iOS)
    func didRegisterForRemoteNotifications(deviceToken: Data) async {
        let token = Self.hexToken(from: deviceToken)
        deviceTokenHex = token
        guard isDueRemindersEnabled else { return }
        do {
            try await registerEndpoint(token: token)
            errorMessage = nil
        } catch {
            if !Self.isQuiet(error) {
                errorMessage = "This device could not be registered for reminders."
            }
        }
    }

    func didFailToRegisterForRemoteNotifications(error: any Error) {
        guard !Self.isQuiet(error) else { return }
        errorMessage = "This device could not be registered for reminders."
    }

    func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func requestPermissionIfNeeded() async throws -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            permissionDenied = false
            return true
        case .denied:
            permissionDenied = true
            return false
        case .notDetermined:
            let granted = try await center.requestAuthorization(options: [.alert, .badge, .sound])
            permissionDenied = !granted
            return granted
        @unknown default:
            return false
        }
    }

    private func registerEndpoint(token: String) async throws {
        guard let api else { return }
        _ = try await api.registerNotificationPushEndpoint(
            RegisterNotificationPushEndpointRequest(
                provider: "apns",
                deviceType: "ios",
                deviceId: deviceId,
                token: token,
                subscriptionJson: nil,
                userAgent: nil,
                metadata: Self.registrationMetadata()
            )
        )
    }

    #endif

    private static func isQuiet(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    #if os(iOS)
    private static func isAuthorized(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied, .notDetermined:
            return false
        @unknown default:
            return false
        }
    }
    #endif
}
