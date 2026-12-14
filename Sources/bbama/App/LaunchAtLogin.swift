import Foundation
import ServiceManagement

protocol LoginItemService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {}

/// macOS owns the setting. Remember only whether we've applied the default on this Mac.
struct LaunchAtLogin {
    let service: any LoginItemService
    let defaults: UserDefaults
    private let configuredKey = "didConfigureLaunchAtLogin"

    var status: SMAppService.Status { service.status }

    func applyDefaultIfNeeded() throws {
        guard !defaults.bool(forKey: configuredKey) else { return }
        switch status {
        case .notRegistered:
            try service.register()
        case .enabled, .requiresApproval:
            break // Already registered, including when the user denied approval.
        default:
            return // Unavailable service. Try again on a later launch.
        }
        defaults.set(true, forKey: configuredKey)
    }

    func setEnabled(_ enabled: Bool) throws {
        let current = status
        if enabled {
            if current != .enabled && current != .requiresApproval { try service.register() }
        } else if current == .enabled || current == .requiresApproval {
            try service.unregister()
        }
        defaults.set(true, forKey: configuredKey)
    }
}
