//
//  ScreenTimeManager.swift
//  esp32Connect
//
//  Manager for Screen Time API integration to block apps until workout is completed
//

import Foundation
import FamilyControls
import ManagedSettings
import DeviceActivity
import SwiftUI
import os.log

// Shared constants to ensure consistency between app and extension
extension DeviceActivityName {
    static let workoutSchedule = Self("workoutSchedule")
    static let exerciseSession = Self("exerciseSession")
}

extension ManagedSettingsStore.Name {
    // Separate store for apps that are blocked at all times except while exercising.
    // Shields from multiple stores combine, so this never interferes with the
    // daily "block until workout" shields held in the default store.
    static let exerciseUnlock = Self("exerciseUnlock")
}

// Shield helpers — keep in sync with DeviceActivityMonitorExtension.swift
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


@MainActor
class ScreenTimeManager: ObservableObject {
    static let shared = ScreenTimeManager()

    private let logger = Logger(subsystem: "com.maslowcnc.Tides", category: "ScreenTimeManager")

    @Published var isAuthorized = false
    @Published var selectedApps: FamilyActivitySelection = FamilyActivitySelection() {
        didSet {
            // Save the fact that we have a selection
            let hasSelection = selectedApps.hasAnyTokens
            userDefaults.set(hasSelection, forKey: "hasAppSelection")

            // Persist the selection for app restarts
            saveSelection()
        }
    }

    // Apps blocked at all times EXCEPT while exercising (sensor connected and streaming)
    @Published var exerciseUnlockApps: FamilyActivitySelection = FamilyActivitySelection() {
        didSet {
            let hasSelection = exerciseUnlockApps.hasAnyTokens
            userDefaults.set(hasSelection, forKey: "hasExerciseUnlockSelection")
            saveExerciseUnlockSelection()
        }
    }

    // True while exercise-only apps are currently unshielded
    @Published private(set) var isExerciseUnlocked = false

    private let store = ManagedSettingsStore()
    private let exerciseStore = ManagedSettingsStore(named: .exerciseUnlock)
    private let center = AuthorizationCenter.shared
    private let activityCenter = DeviceActivityCenter()

    private let scheduleId = DeviceActivityName.workoutSchedule
    private let exerciseSessionId = DeviceActivityName.exerciseSession

    // How long exercise-only apps stay unlocked after the sensor last reported
    // ACTIVE. Gives a short grace period for brief pauses (e.g. adjusting the
    // treadmill) before the apps relock.
    private let exerciseLeaseDuration: TimeInterval = 30
    private var lastLeaseWrite: Date = .distantPast
    private var exerciseLeaseExpires: Date = .distantPast
    private var exerciseLeaseTimer: Timer?

    // Use App Group UserDefaults for sharing data with extension
    private let userDefaults: UserDefaults = {
        guard let defaults = UserDefaults(suiteName: "group.com.maslowcnc.Tides") else {
            return UserDefaults.standard
        }
        return defaults
    }()

    private init() {
        logger.log("Initializing ScreenTimeManager...")

        // Check initial authorization status
        Task {
            await checkAuthorizationStatus()
        }

        // Load persisted selection
        loadSelection()
        loadExerciseUnlockSelection()

        // The app was just launched, so we can't be mid-exercise yet — make sure
        // exercise-only apps are shielded. Sensor data will unlock them again.
        if hasExerciseUnlockAppsSelected {
            applyExerciseShields()
            activityCenter.stopMonitoring([exerciseSessionId])
        }

        logger.log("After loadSelection, tokens count: apps=\(self.selectedApps.applicationTokens.count), categories=\(self.selectedApps.categoryTokens.count), webDomains=\(self.selectedApps.webDomainTokens.count)")

        // If we have a saved selection, ensure monitoring is active and shields are applied
        if hasAppsSelected {
            logger.log("Has app selection flag is true")
            if selectedApps.hasAnyTokens {
                logger.log("Tokens are available, checking monitoring state")

                // Only start monitoring if it isn't already running. Every call to
                // setupDailyMonitoring() issues stopMonitoring + startMonitoring.
                // Doing that mid-interval (e.g. whenever the user opens the app during
                // the day) disrupts iOS Screen Time's internal accounting and causes
                // "time's up" banners to appear even with zero actual app usage.
                // The same guard exists in enableAppBlocking() for the same reason.
                if !activityCenter.activities.contains(scheduleId) {
                    logger.log("Monitoring not active — starting daily monitoring")
                    setupDailyMonitoring()
                } else {
                    logger.log("Monitoring already active — skipping setupDailyMonitoring()")
                }

                // Proactively apply shields on init if workout not completed today.
                // This is critical because the DeviceActivityMonitor extension callbacks
                // (intervalDidStart, intervalDidEnd) are unreliable and may not fire.
                // By applying shields here, we ensure blocking is active whenever the app
                // process starts (app launch, foreground, or system restart).
                if !isWorkoutCompletedToday() {
                    logger.log("Workout not completed today — applying shields proactively on init")
                    store.applyShields(for: selectedApps)
                } else {
                    logger.log("Workout already completed today — leaving shields off")
                }
            } else {
                logger.warning("hasAppSelection is true but no tokens loaded")
            }
        }
    }

    // Check if workout was completed today (shared logic for init and extension)
    private func isWorkoutCompletedToday() -> Bool {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())

        if let lastCompletionDate = userDefaults.object(forKey: "lastWorkoutCompletion") as? Date {
            let lastCompletionDay = calendar.startOfDay(for: lastCompletionDate)
            return calendar.isDate(lastCompletionDay, inSameDayAs: today)
        }
        return false
    }

    // Save the selection to UserDefaults
    private func saveSelection() {
        let encoder = JSONEncoder()
        let data = try? encoder.encode(selectedApps)
        if let data = data {
            userDefaults.set(data, forKey: "savedAppSelection")
            logger.log("Selection saved successfully to App Group")
        } else {
            logger.error("Failed to encode selection")
        }
    }

    // Load the selection from UserDefaults
    private func loadSelection() {
        guard let data = userDefaults.data(forKey: "savedAppSelection") else {
            logger.log("No saved selection found in UserDefaults")
            return
        }

        logger.log("Found saved selection data (\(data.count) bytes), attempting to decode...")

        do {
            let decoder = JSONDecoder()
            selectedApps = try decoder.decode(FamilyActivitySelection.self, from: data)
            logger.log("Selection loaded: \(self.selectedApps.applicationTokens.count) apps, \(self.selectedApps.categoryTokens.count) categories, \(self.selectedApps.webDomainTokens.count) web domains")
        } catch {
            logger.error("Failed to decode selection: \(error.localizedDescription, privacy: .public)")
        }
    }

    // Request authorization from the user
    func requestAuthorization() async {
        do {
            try await center.requestAuthorization(for: .individual)
            await checkAuthorizationStatus()
        } catch {
            logger.error("Authorization failed: \(error.localizedDescription, privacy: .public)")
            isAuthorized = false
        }
    }

    // Check current authorization status
    private func checkAuthorizationStatus() async {
        let status = center.authorizationStatus
        isAuthorized = (status == .approved)
        logger.log("Authorization status: \(String(describing: status), privacy: .public)")
    }

    // Enable app blocking from midnight until workout is completed
    func enableAppBlocking() {
        guard isAuthorized else {
            logger.log("Not authorized to enable app blocking")
            return
        }

        // Check if we have apps selected (persisted flag)
        guard hasAppsSelected else {
            logger.log("No apps have been selected for blocking")
            return
        }

        // Try to reload selection if tokens are empty
        if !selectedApps.hasAnyTokens {
            logger.log("Tokens are empty, attempting to reload selection...")
            loadSelection()

            // If still empty after reload, the tokens have expired
            if !selectedApps.hasAnyTokens {
                logger.warning("Tokens could not be restored from storage — user may need to reselect apps")
                return
            }
        }

        // Set shields if we have selection tokens in memory
        if selectedApps.hasAnyTokens {
            // Set shields for selected apps, websites and categories
            store.applyShields(for: selectedApps)

            // Only start monitoring if it isn't already running. Calling
            // stopMonitoring + startMonitoring mid-interval (e.g. on every
            // foreground event) disrupts iOS Screen Time's internal accounting
            // and causes "time's up" banners to appear on apps that have
            // built-in App Limits, even with zero actual usage. The monitoring
            // schedule handles its own daily reset via intervalDidStart.
            if !activityCenter.activities.contains(scheduleId) {
                setupDailyMonitoring()
            }

            logger.log("App blocking enabled with \(self.selectedApps.applicationTokens.count) apps, \(self.selectedApps.categoryTokens.count) categories and \(self.selectedApps.webDomainTokens.count) websites")
        }
    }

    // Set up daily monitoring schedule to automatically re-enable blocking at midnight
    private func setupDailyMonitoring() {
        // Schedule from 00:00 to 23:00 with a 1-hour gap before the next day.
        // This ensures the system recognizes a distinct interval boundary each day
        // and reliably fires intervalDidStart at midnight.
        //
        // warningTime fires intervalWillEndWarning 5 minutes before intervalEnd (at 22:55),
        // giving us a 4th callback opportunity to reapply shields.
        let schedule = DeviceActivitySchedule(
            intervalStart: DateComponents(hour: 0, minute: 0),
            intervalEnd: DateComponents(hour: 23, minute: 0),
            repeats: true,
            warningTime: DateComponents(minute: 5)
        )

        do {
            // Stop any existing monitoring first to ensure clean state
            activityCenter.stopMonitoring([scheduleId])
            logger.log("Stopped existing monitoring")

            // Start monitoring with interval callbacks only (no threshold events).
            // DeviceActivityEvent thresholds share iOS Screen Time's usage-limit
            // accounting layer; registering a 1-minute threshold for an app that
            // the user also has a built-in App Limit on causes the "time's up"
            // banner to appear after just 1 minute of use, even after Pavloff
            // removes its own ManagedSettings shield. Interval callbacks
            // (intervalDidStart, intervalDidEnd, intervalWillEndWarning) are
            // sufficient — proactive shield application in the main app covers
            // any gap at midnight.
            try activityCenter.startMonitoring(
                scheduleId,
                during: schedule
            )
            logger.log("Daily monitoring schedule established (00:00-23:00, warningTime=5min, repeats=true)")
        } catch {
            logger.error("Failed to start monitoring: \(error.localizedDescription, privacy: .public)")
        }
    }

    // Stop daily monitoring schedule
    private func stopDailyMonitoring() {
        activityCenter.stopMonitoring([scheduleId])
        logger.log("Daily monitoring stopped")
    }

    // Disable app blocking when workout is completed
    func disableAppBlocking() {
        // NOTE: Do NOT guard on isAuthorized here. isAuthorized is an in-memory cache
        // set by an async task in init(), so it can be stale/false even when the
        // FamilyControls framework is fully authorized (e.g. granted in a prior session).
        // Shields are applied in init() without this check for the same reason.
        // Clearing shields is always safe and should never be blocked by a stale flag.

        // Clear the shared ManagedSettingsStore. Per Apple WWDC 2021 "Meet the
        // Screen Time API", the default ManagedSettingsStore() is shared across
        // all processes in the same app group — so clearing it here also clears
        // any shields the DeviceActivityMonitor extension applied.
        //
        // Do NOT call setupDailyMonitoring() here. Stopping and restarting
        // monitoring mid-interval (after each workout) disrupts iOS Screen Time's
        // internal accounting and causes "time's up" banners to appear on apps
        // that have built-in App Limits, even when those apps have 0 actual usage.
        // The already-running monitoring schedule will fire intervalDidStart at
        // midnight to re-enable blocking for the next day.
        store.clearShields()

        logger.log("App blocking disabled — workout completed!")
    }

    // Check if blocking is currently active
    var isBlockingEnabled: Bool {
        let shield = store.shield
        return shield.applications != nil || shield.applicationCategories != nil
            || shield.webDomains != nil || shield.webDomainCategories != nil
    }

    // Check if we have apps selected
    var hasAppsSelected: Bool {
        return userDefaults.bool(forKey: "hasAppSelection")
    }

    // MARK: - Exercise-only apps (blocked except while exercising)

    var hasExerciseUnlockAppsSelected: Bool {
        return userDefaults.bool(forKey: "hasExerciseUnlockSelection")
    }

    private func saveExerciseUnlockSelection() {
        if let data = try? JSONEncoder().encode(exerciseUnlockApps) {
            userDefaults.set(data, forKey: "savedExerciseUnlockSelection")
            logger.log("Exercise-only selection saved to App Group")
        } else {
            logger.error("Failed to encode exercise-only selection")
        }
    }

    private func loadExerciseUnlockSelection() {
        guard let data = userDefaults.data(forKey: "savedExerciseUnlockSelection") else { return }
        do {
            exerciseUnlockApps = try JSONDecoder().decode(FamilyActivitySelection.self, from: data)
            logger.log("Exercise-only selection loaded: \(self.exerciseUnlockApps.applicationTokens.count) apps, \(self.exerciseUnlockApps.categoryTokens.count) categories, \(self.exerciseUnlockApps.webDomainTokens.count) websites")
        } catch {
            logger.error("Failed to decode exercise-only selection: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func applyExerciseShields() {
        exerciseStore.applyShields(for: exerciseUnlockApps)
        isExerciseUnlocked = false
    }

    // Call after the exercise-only picker is dismissed
    func exerciseUnlockSelectionChanged() {
        guard hasExerciseUnlockAppsSelected else { return }
        if isExerciseUnlocked {
            // Already exercising — keep the new selection unlocked, but remember the
            // tokens so the extension can reapply them if the session lapses
            return
        }
        applyExerciseShields()
        logger.log("Exercise-only shields applied for new selection")
    }

    // Called on every duration packet from the sensor. `isActive` is the sensor's
    // vibration-based ACTIVE/IDLE state (the same signal used for duration exercises).
    // ACTIVE unlocks exercise-only apps and extends the lease; once the sensor has
    // been IDLE longer than the lease, the apps relock.
    func exerciseStateReceived(isActive: Bool) {
        guard hasExerciseUnlockAppsSelected else { return }

        let now = Date()
        guard isActive else {
            if isExerciseUnlocked && exerciseLeaseExpires < now {
                logger.log("Sensor idle past grace period — relocking")
                exerciseEnded()
            }
            return
        }

        // Packets arrive twice a second; only do the work periodically
        guard !isExerciseUnlocked || now.timeIntervalSince(lastLeaseWrite) > 10 else { return }

        exerciseLeaseExpires = now.addingTimeInterval(exerciseLeaseDuration)
        userDefaults.set(exerciseLeaseExpires, forKey: "exerciseLeaseExpires")
        lastLeaseWrite = now

        // Safety net in case this app is suspended or killed mid-session: the
        // monitor extension relocks the apps when this interval ends unless the
        // lease is still being refreshed. If the session is gone, the extension
        // may have relocked while we were suspended, so unlock again.
        let sessionActive = activityCenter.activities.contains(exerciseSessionId)
        if !sessionActive {
            startExerciseSessionMonitoring()
        }

        if !isExerciseUnlocked || !sessionActive {
            exerciseStore.clearShields()
            isExerciseUnlocked = true
            logger.log("Exercise detected — exercise-only apps unlocked")
            startExerciseLeaseTimer()
        }
    }

    // Called when the sensor disconnects or Bluetooth turns off
    func exerciseEnded() {
        exerciseLeaseTimer?.invalidate()
        exerciseLeaseTimer = nil
        exerciseLeaseExpires = .distantPast
        lastLeaseWrite = .distantPast
        userDefaults.removeObject(forKey: "exerciseLeaseExpires")
        activityCenter.stopMonitoring([exerciseSessionId])

        guard hasExerciseUnlockAppsSelected, isExerciseUnlocked else { return }
        applyExerciseShields()
        logger.log("Exercise ended — exercise-only apps locked")
    }

    // Relock if packets stop arriving without a disconnect callback (while the app is running)
    private func startExerciseLeaseTimer() {
        exerciseLeaseTimer?.invalidate()
        exerciseLeaseTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.exerciseLeaseExpires < Date() {
                    self.logger.log("Exercise lease expired — relocking")
                    self.exerciseEnded()
                }
            }
        }
    }

    private func startExerciseSessionMonitoring() {
        // DeviceActivity requires intervals of at least 15 minutes
        let calendar = Calendar.current
        let components: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
        let start = Date()
        let end = start.addingTimeInterval(15 * 60)
        let schedule = DeviceActivitySchedule(
            intervalStart: calendar.dateComponents(components, from: start),
            intervalEnd: calendar.dateComponents(components, from: end),
            repeats: false
        )
        do {
            try activityCenter.startMonitoring(exerciseSessionId, during: schedule)
            logger.log("Exercise session monitoring started (15 min)")
        } catch {
            logger.error("Failed to start exercise session monitoring: \(error.localizedDescription, privacy: .public)")
        }
    }

    // Clear the exercise-only selection
    func clearExerciseUnlockSelection() {
        exerciseUnlockApps = FamilyActivitySelection()
        exerciseEnded()
        exerciseStore.clearShields()
        isExerciseUnlocked = false
        userDefaults.set(false, forKey: "hasExerciseUnlockSelection")
        userDefaults.removeObject(forKey: "savedExerciseUnlockSelection")
        logger.log("Exercise-only selection cleared")
    }

    // Clear all selected apps
    func clearSelection() {
        selectedApps = FamilyActivitySelection()
        disableAppBlocking()
        stopDailyMonitoring()
        userDefaults.set(false, forKey: "hasAppSelection")
        userDefaults.removeObject(forKey: "savedAppSelection")
        logger.log("Selection cleared")
    }
}
