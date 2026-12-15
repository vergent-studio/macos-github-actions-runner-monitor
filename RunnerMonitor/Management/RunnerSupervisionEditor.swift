import Foundation

struct RunnerSupervisionEditor {
    static func apply(_ settings: RunnerSupervisionSettings, context: RunnerManagementContext) async -> RunnerManagementResult {
        guard (1...300).contains(settings.throttleInterval) else {
            return .init(outcome: .failed, message: "Choose a restart throttle between 1 and 300 seconds.")
        }
        guard let candidate = context.candidate, let config = candidate.serviceConfig,
              let plist = context.lifecycle.validatedPlist(for: candidate, config: config),
              let controller = context.launchdReader as? any LaunchdServiceControlling else {
            return .init(outcome: .failed, message: "Install or repair this runner’s LaunchAgent through Service Supervision Setup first.")
        }
        var completed: [String] = []
        var original: Data?
        var didBootout = false
        var wasRunning = false
        do {
            let service = context.launchdReader.readStatus(for: config.serviceName)
            guard service.querySucceeded else {
                return .init(outcome: .skipped, message: "Unable to verify the current LaunchAgent state.")
            }
            wasRunning = service.isRunning
            let disabled = try controller.isDisabled(serviceName: config.serviceName)
            let samePolicy = settings.runAtLoad == config.runAtLoad && settings.keepAlive == config.keepAlive &&
                settings.throttleInterval == config.throttleInterval && config.keepAliveIsConditional != true
            let existingPlist = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), options: [], format: nil) as? [String: Any]
            let needsEnable = settings.shouldBeRunning && existingPlist?["Disabled"] as? Bool == true
            if samePolicy && settings.shouldBeRunning == service.isRunning && !disabled && !needsEnable {
                return .init(outcome: .succeeded, message: "No changes required.")
            }
            let attempt = context.lifecycle.captureAttempt(for: candidate, service: service)
            if let refusal = context.lifecycle.refusalToInterrupt(service: service, logs: attempt.previousLogs) {
                return .init(outcome: .skipped, message: refusal.message)
            }
            if let refusal = context.lifecycle.refusalIfServiceChanged(since: service) {
                return .init(outcome: .skipped, message: refusal.message)
            }
            await context.reportProgress("Backing up LaunchAgent configuration…")
            let originalData = try Data(contentsOf: plist)
            original = originalData
            guard var dictionary = try PropertyListSerialization.propertyList(from: originalData, options: [], format: nil) as? [String: Any] else {
                return .init(outcome: .failed, message: "The LaunchAgent plist could not be read.")
            }
            let backup = context.backupRootURL.appendingPathComponent(config.serviceName).appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            try originalData.write(to: backup.appendingPathComponent(plist.lastPathComponent), options: .atomic)
            let serviceFile = candidate.directoryURL.appendingPathComponent(".service")
            try FileManager.default.copyItem(at: serviceFile, to: backup.appendingPathComponent(".service.bak"))
            completed.append("Backed up LaunchAgent and service reference")
            dictionary["RunAtLoad"] = settings.runAtLoad
            dictionary["KeepAlive"] = settings.keepAlive
            dictionary["ThrottleInterval"] = settings.throttleInterval
            let disabledOnDisk = dictionary["Disabled"] as? Bool == true
            if settings.shouldBeRunning { dictionary["Disabled"] = false }
            let updated = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
            await context.reportProgress("Applying the LaunchAgent policy…")
            // Recheck after backup I/O and immediately before interrupting the live service.
            let currentLogs = context.logReader.readSnapshot(for: candidate)
            if let refusal = context.lifecycle.refusalToInterrupt(service: service, logs: currentLogs) {
                return .init(outcome: .skipped, message: refusal.message, completedSteps: completed)
            }
            if let refusal = context.lifecycle.refusalIfServiceChanged(since: service) {
                return .init(outcome: .skipped, message: refusal.message, completedSteps: completed)
            }
            if service.isLoaded {
                try controller.bootout(serviceName: config.serviceName)
                didBootout = true
                completed.append("Unloaded the prior service configuration")
            }
            try updated.write(to: plist, options: .atomic)
            completed.append("Saved the reviewed supervision policy")
            if !settings.shouldBeRunning {
                let stopped = context.launchdReader.readStatus(for: config.serviceName)
                guard stopped.querySucceeded && !stopped.isRunning && !stopped.isLoaded else {
                    return .init(outcome: .failed, message: "The policy was saved, but the stopped service state could not be verified.", completedSteps: completed, recoveryInstructions: "Refresh runner status and inspect Service Supervision Setup.")
                }
                return .init(outcome: .succeeded, message: "Supervision settings saved. The service is stopped.", completedSteps: completed, recoveryInstructions: "To start it with these settings, enable Run the service after applying in this editor and apply again.")
            }
            if disabled || disabledOnDisk { try controller.enable(serviceName: config.serviceName) }
            await context.reportProgress("Starting the service and checking a fresh listener…")
            let activation = try await context.lifecycle.activate(candidate: candidate, attempt: attempt) {
                try controller.bootstrap(plistURL: plist)
                if !settings.runAtLoad && !settings.keepAlive {
                    try controller.kickstart(serviceName: config.serviceName, replacingRunningProcess: false)
                }
            }
            if activation == .recovered {
                completed.append("Verified a fresh, ready listener")
                return .init(outcome: .succeeded, message: "Supervision settings saved. Listener is ready.", completedSteps: completed)
            }
            return .init(outcome: .failed, message: activation.message, completedSteps: completed, recoveryInstructions: "The reviewed policy is saved. Inspect diagnostics, then enable Run the service after applying in this editor and apply again to preserve these values.")
        } catch {
            if let original {
                do {
                    try original.write(to: plist, options: .atomic)
                    completed.append("Restored the original LaunchAgent policy")
                    if didBootout && wasRunning { try controller.bootstrap(plistURL: plist) }
                } catch {
                    return .init(outcome: .failed, message: error.localizedDescription, completedSteps: completed, recoveryInstructions: "Restore the saved LaunchAgent backup, then inspect Service Supervision Setup.")
                }
            }
            return .init(outcome: .failed, message: error.localizedDescription, completedSteps: completed, recoveryInstructions: "The original configuration was retained or restored. Review current service state before retrying.")
        }
    }
}
