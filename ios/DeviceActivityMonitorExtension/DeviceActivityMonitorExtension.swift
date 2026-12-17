//
//  DeviceActivityMonitorExtension.swift
//  DeviceActivityMonitorExtension
//
//  Monitor for device activity events to handle automatic app blocking at midnight
//

import Foundation
import DeviceActivity
import FamilyControls
import ManagedSettings
import os.log

// Shared constants to ensure consistency between app and extension
extension DeviceActivityName {
    static let workoutSchedule = Self("workoutSchedule")
    static let exerciseSession = Self("exerciseSession")
}

extension ManagedSettingsStore.Name {
    static let exerciseUnlock = Self("exerciseUnlock")
}

// Shield helpers — keep in sync with ScreenTimeManager.swift
extension FamilyActivitySelection {
    // True if the picker returned anything: apps, websites or whole categories
    var hasAnyTokens: Bool {
        !applicationTokens.isEmpty || !categoryTokens.isEmpty || !webDomainTokens.isEmpty
    }
}

extension ManagedSettingsStore {
    // Shield everything in the selection. App shields don't cover Safari:
    // websites picked individually need `webDomains`, and a picked category
    // needs `webDomainCategories` to block its websites as well as its apps.
    func applyShields(for selection: FamilyActivitySelection) {
        shield.applications = selection.applicationTokens.isEmpty ? nil : selection.applicationTokens
        shield.applicationCategories = selection.categoryTokens.isEmpty ? nil : .specific(selection.categoryTokens)
        shield.webDomains = selection.webDomainTokens.isEmpty ? nil : selection.webDomainTokens
        shield.webDomainCategories = selection.categoryTokens.isEmpty ? nil : .specific(selection.categoryTokens)
    }

    func clearShields() {
        shield.applications = nil
        shield.applicationCategories = nil
        shield.webDomains = nil
        shield.webDomainCategories = nil
    }
}


// The DeviceActivityMonitor is called by the system when schedule events occur
public class DeviceActivityMonitorExtension: DeviceActivityMonitor {
    private let logger = Logger(subsystem: "com.maslowcnc.Tides", category: "DeviceActivityMonitor")
    let store = ManagedSettingsStore()
    let exerciseStore = ManagedSettingsStore(named: .exerciseUnlock)

    public override init() {
        super.init()
        logger.log("Extension initialized")
    }

    // Called when the schedule interval starts (midnight)
    public override func intervalDidStart(for activity: DeviceActivityName) {
        super.intervalDidStart(for: activity)

        logger.log("Interval started for activity: \(activity.rawValue, privacy: .public), matches workoutSchedule: \(activity == .workoutSchedule)")

        if activity == .workoutSchedule {
            handleMidnightReset()
        } else if activity == .exerciseSession {
            // Nothing to do — the host app unlocked the apps when exercise began
        } else {
            logger.warning("Ignoring unknown activity: \(activity.rawValue, privacy: .public)")
        }
    }

    // Called when the schedule interval ends (23:00) — also reapply shields as a safety net
    // in case intervalDidStart doesn't fire reliably on the next day
    public override func intervalDidEnd(for activity: DeviceActivityName) {
        super.intervalDidEnd(for: activity)

        logger.log("Interval ended for activity: \(activity.rawValue, privacy: .public)")

        if activity == .workoutSchedule {
            logger.log("Handling interval end as backup trigger")
            handleMidnightReset()
        } else if activity == .exerciseSession {
            handleExerciseSessionEnd()
        } else {
            logger.warning("Ignoring unknown activity: \(activity.rawValue, privacy: .public)")
        }
    }

    // Called when the schedule's warning time is reached (22:55)
    public override func intervalWillEndWarning(for activity: DeviceActivityName) {
        super.intervalWillEndWarning(for: activity)

        logger.log("Interval will end warning for activity: \(activity.rawValue, privacy: .public)")

        if activity == .workoutSchedule {
            handleMidnightReset()
        } else {
            logger.warning("Ignoring unknown activity: \(activity.rawValue, privacy: .public)")
        }
    }

    // An exercise session interval ended. If the host app is still refreshing the
    // lease (user still exercising), roll over to a new interval; otherwise the app
    // was suspended or killed mid-session, so relock the exercise-only apps.
    private func handleExerciseSessionEnd() {
        guard let userDefaults = UserDefaults(suiteName: "group.com.maslowcnc.Tides") else {
            logger.error("Failed to access App Group UserDefaults")
            return
        }

        let leaseExpires = userDefaults.object(forKey: "exerciseLeaseExpires") as? Date ?? .distantPast
        if leaseExpires > Date() {
            logger.log("Exercise lease still valid — extending session")
            let calendar = Calendar.current
            let components: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
            let start = Date()
            let schedule = DeviceActivitySchedule(
                intervalStart: calendar.dateComponents(components, from: start),
                intervalEnd: calendar.dateComponents(components, from: start.addingTimeInterval(15 * 60)),
                repeats: false
            )
            do {
                try DeviceActivityCenter().startMonitoring(.exerciseSession, during: schedule)
                return
            } catch {
                logger.error("Failed to extend exercise session: \(error.localizedDescription, privacy: .public) — relocking")
            }
        }

        logger.log("Exercise lease expired — relocking exercise-only apps")
        reapplyExerciseShields(userDefaults: userDefaults)
    }

    private func reapplyExerciseShields(userDefaults: UserDefaults) {
        guard userDefaults.bool(forKey: "hasExerciseUnlockSelection"),
              let data = userDefaults.data(forKey: "savedExerciseUnlockSelection") else {
            return
        }

        do {
            let selection = try JSONDecoder().decode(FamilyActivitySelection.self, from: data)
            exerciseStore.applyShields(for: selection)
            logger.log("Reapplied exercise-only shields for \(selection.applicationTokens.count) apps, \(selection.categoryTokens.count) categories, \(selection.webDomainTokens.count) websites")
        } catch {
            logger.error("Failed to decode exercise-only selection: \(error.localizedDescription, privacy: .public)")
        }
    }

    // Handle the midnight reset - re-enable app blocking for the new day
    private func handleMidnightReset() {
        logger.log("Midnight reset triggered - checking if shields should be reapplied")

        // Use App Group UserDefaults
        guard let userDefaults = UserDefaults(suiteName: "group.com.maslowcnc.Tides") else {
            logger.error("Failed to access App Group UserDefaults with suite 'group.com.maslowcnc.Tides'")
            return
        }

        logger.log("Successfully accessed App Group UserDefaults")

        // Safety net: relock exercise-only apps unless an exercise session is live
        let leaseExpires = userDefaults.object(forKey: "exerciseLeaseExpires") as? Date ?? .distantPast
        if leaseExpires < Date() {
            reapplyExerciseShields(userDefaults: userDefaults)
        }

        // Log UserDefaults state for debugging
        let hasAppSelectionFlag = userDefaults.bool(forKey: "hasAppSelection")
        let savedSelectionData = userDefaults.data(forKey: "savedAppSelection")
        let lastCompletionDate = userDefaults.object(forKey: "lastWorkoutCompletion") as? Date

        logger.log("UserDefaults state: hasAppSelection=\(hasAppSelectionFlag), savedAppSelection=\(savedSelectionData?.count ?? 0) bytes, lastWorkoutCompletion=\(lastCompletionDate?.description ?? "nil", privacy: .public)")

        // Check if workout was completed today
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())

        logger.log("Today is: \(today.description, privacy: .public)")

        if let lastCompletionDate = lastCompletionDate {
            let lastCompletionDay = calendar.startOfDay(for: lastCompletionDate)
            logger.log("Last completion day was: \(lastCompletionDay.description, privacy: .public)")

            if !calendar.isDate(lastCompletionDay, inSameDayAs: today) {
                logger.log("Workout not completed today yet - reapplying shields")
                reapplyShields(userDefaults: userDefaults)
            } else {
                // Workout already completed today — clear shields. The default
                // ManagedSettingsStore() is shared across all processes in the
                // same app group (WWDC 2021 "Meet the Screen Time API"), so the
                // host app clearing its store already cleared these. Clearing
                // again here is a no-op safety net in case this callback fires
                // before the host app has had a chance to run.
                logger.log("Workout already completed today - clearing shields")
                store.clearShields()
            }
        } else {
            // No workout completion recorded, reapply shields
            logger.log("No workout completion found - reapplying shields")
            reapplyShields(userDefaults: userDefaults)
        }
    }

    // Reapply shields from the shared app group storage
    private func reapplyShields(userDefaults: UserDefaults) {
        logger.log("reapplyShields() called")

        // Check if we have apps selected
        guard userDefaults.bool(forKey: "hasAppSelection") else {
            logger.log("No apps selected, skipping shield application")
            return
        }

        // Try to load the saved selection
        guard let data = userDefaults.data(forKey: "savedAppSelection") else {
            logger.log("No saved selection data found in UserDefaults")
            return
        }

        logger.log("Found selection data: \(data.count) bytes")

        do {
            let decoder = JSONDecoder()
            let selection = try decoder.decode(FamilyActivitySelection.self, from: data)

            logger.log("Decoded selection: \(selection.applicationTokens.count) apps, \(selection.categoryTokens.count) categories, \(selection.webDomainTokens.count) web domains")

            guard selection.hasAnyTokens else {
                logger.warning("Selection decoded but contains no tokens")
                return
            }

            // Apply shields to apps, websites and categories
            store.applyShields(for: selection)
            logger.log("Reapplied shields for \(selection.applicationTokens.count) apps, \(selection.categoryTokens.count) categories, \(selection.webDomainTokens.count) websites")

        } catch {
            logger.error("Failed to decode selection: \(error.localizedDescription, privacy: .public)")
        }
    }
}
