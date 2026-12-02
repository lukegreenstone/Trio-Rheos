import Foundation
import SwiftUI
import Trio
import WatchConnectivity

struct WatchHistoryLine: Identifiable, Equatable {
    var id: String
    var date: Date
    var title: String
    var detail: String
    var isFPU: Bool
}

/// WatchState manages the communication between the Watch app and the iPhone app using WatchConnectivity.
/// It handles glucose data synchronization and sending treatment requests (bolus, carbs) to the phone.
@Observable final class WatchState: NSObject, WCSessionDelegate {
    /// One state for the whole app. A background relaunch (workout recovery) has no view yet,
    /// so the app delegate and the main view must share this object.
    static let shared = WatchState()

    // MARK: - Properties

    /// The WatchConnectivity session instance used for communication
    var session: WCSession?
    /// Indicates if the paired iPhone is currently reachable
    var isReachable = false

    var lastWatchStateUpdate: TimeInterval?

    /// main view relevant metrics
    var currentGlucose: String = "--"
    var currentGlucoseColorString: String = "#ffffff"
    var trend: String? = ""
    var delta: String? = "--"
    var glucoseValues: [(date: Date, glucose: Double, color: Color)] = []
    /// The phone's display unit. Watch readings (always mg/dL) are converted to it, so the chart
    /// never mixes mg/dL and mmol/L in one series.
    var displayMmol = UserDefaults.standard.bool(forKey: WatchState.displayMmolKey)
    static let displayMmolKey = "trio.watch.displayMmol"
    var minYAxisValue: Decimal = 39
    var maxYAxisValue: Decimal = 200
    var cob: String? = "--"
    var iob: String? = "--"
    var phoneInsulinHistory: [WatchHistoryLine] = []
    var phoneMealHistory: [WatchHistoryLine] = []
    var lastLoopTime: String? = "--"
    var overridePresets: [OverridePresetWatch] = []
    var tempTargetPresets: [TempTargetPresetWatch] = []

    /// treatments inputs
    /// used to store carbs for combined meal-bolus-treatments
    var carbsAmount: Int = 0
    var fatAmount: Int = 0
    var proteinAmount: Int = 0
    var bolusAmount: Double = 0.0
    var confirmationProgress: Double = 0.0
    /// Last Handy-frei note from the iPhone. The watch does not connect by itself.
    var handyFreiStatus = "Handy-frei ist aus."
    var handyFreiReadyToConfirm = false
    var handyFreiRunning = false
    var handyFreiAlarm = ""
    var handyFreiBleAddress = ""
    var handyFreiSensorPeripheralID = ""
    var handyFreiBlePIN = ""
    var handyFreiPhase5 = ""
    var handyFreiPumpSerial = ""
    var handyFreiSessionToken = ""
    var handyFreiBackupToken = ""
    var handyFreiGlucose: Int?
    var handyFreiGlucoseDate: Date?
    /// When the last key snapshot arrived. A start without the phone uses this copy as-is.
    var handyFreiSnapshotAt: Date?
    /// Set when Handy-frei started from a copy older than 30 minutes: no SMB and no temp above basal until then.
    var handyFreiHoldUntil: Date?
    /// Name of the training running in Trio's workout, empty for the plain keep-alive.
    var handyFreiTraining = ""
    /// Another app's workout ended Handy-frei's session. The user restarts it after that training.
    var handyFreiYielded = false
    /// The iPhone refused the hand-off and said why. The watch then does not start from its old copy.
    var handyFreiActivationRefused = false
    /// Last loop time, determination, and pump result. Sensor packets do not overwrite this.
    var handyFreiLoopLine = ""
    var handyFreiFiles: [String: String] = [:]
    var handyFreiBasal: [Double] = []
    var handyFreiISF: [Double] = []
    var handyFreiCarbRatio: [Double] = []
    var mealPresets: [MealPresetWatch] = []
    var showingMealPresets = false
    var mealNeedsBolus = false
    var pendingMealName = ""
    var fattyMeals = false
    var fattyMealFactor: Decimal = 0.7
    var sweetMeals = false
    var sweetMealFactor: Decimal = 1
    var bolusFraction: Decimal = 0.8
    var useReducedBolus = false
    var useSuperBolus = false

    // Safety limits
    var maxBolus: Decimal = 10
    var maxCarbs: Decimal = 250
    var maxFat: Decimal = 250
    var maxProtein: Decimal = 250

    // Pump specific dosing increment
    var bolusIncrement: Decimal = 0.05
    var confirmBolusFaster: Bool = false

    // Forecast options
    var showForecast: Bool = false
    var isForecastCone: Bool = false
    var forecastStartDate: Date?
    var forecastConeMin: [Double] = []
    var forecastConeMax: [Double] = []
    var forecastLines: [String: [Double]] = [:] // "iob" / "cob" / "uam" / "zt" -> values

    /// Rheos notes pushed by the phone. They never include a bolus amount.
    var rheosMode: String = "aus"
    var rheosSuggestions: [WatchRheosSuggestion] = []
    var rheosChatReply: String = ""
    /// Today's recovery as the phone computed it. Only scores and one line arrive, no Health samples.
    var rheosRecoveryScore: Int?
    var rheosSleepScore: Int?
    var rheosIllness: Bool = false
    var rheosRecoveryLine: String = ""
    var silenceUntil: Date?

    // Acknowlegement handling
    var showCommsAnimation: Bool = false
    var showAcknowledgmentBanner: Bool = false
    var acknowledgementStatus: AcknowledgementStatus = .pending
    var acknowledgmentMessage: String = ""
    var shouldNavigateToRoot: Bool = true

    // Bolus calculation progress
    var showBolusCalculationProgress: Bool = false

    // Meal bolus-specific properties
    var mealBolusStep: MealBolusStep = .savingCarbs
    var isMealBolusCombo: Bool = false

    var recommendedBolus: Decimal = 0

    /// Snapshots older than this are dropped at the top of the WC delegate
    /// methods. Single source of truth for both `didReceiveMessage` and
    /// `didReceiveUserInfo`.
    private static let maxAcceptableMessageAgeInMinutes: TimeInterval = 15 * 60

    // MARK: - Debouncing and batch processing helpers

    /// Temporary storage for new data arriving via WatchConnectivity.
    private var pendingData: [String: Any] = [:]

    /// Work item to schedule finalizing the pending data.
    private var finalizeWorkItem: DispatchWorkItem?

    /// A flag to tell the UI we’re still updating.
    var showSyncingAnimation: Bool = false

    var deviceType = WatchSize.current

    override init() {
        super.init()
        setupSession()
    }

    /// Configures the WatchConnectivity session if supported on the device
    private func setupSession() {
        if WCSession.isSupported() {
            let session = WCSession.default
            session.delegate = self
            session.activate()
            self.session = session
            Task {
                await WatchLogger.shared.log("⌚️ WCSession setup complete.")
            }
        } else {
            Task {
                await WatchLogger.shared.log("⌚️ WCSession is not supported on this device")
            }
        }
    }

    // MARK: – Handle Acknowledgement Messages FROM Phone

    func handleAcknowledgment(success: Bool, message: String, isFinal: Bool = true) {
        Task {
            await WatchLogger.shared.log("Handling acknowledgment: \(message), success: \(success), isFinal: \(isFinal)")
        }

        if success {
            Task {
                await WatchLogger.shared.log("⌚️ Acknowledgment received: \(message)")
            }
            acknowledgementStatus = .success
            acknowledgmentMessage = message

            // Hide progress animation
            DispatchQueue.main.async {
                self.showCommsAnimation = false
            }
        } else {
            Task {
                await WatchLogger.shared.log("⌚️ Acknowledgment failed: \(message)")
            }

            // Hide progress animation
            DispatchQueue.main.async {
                self.showCommsAnimation = false
            }
            acknowledgementStatus = .failure
            acknowledgmentMessage = "\(message)"
        }

        if isFinal {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                self.showAcknowledgmentBanner = true
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                self.showAcknowledgmentBanner = false
                self.showSyncingAnimation = false // Just ensure this is 100% set to false
                Task {
                    await WatchLogger.shared.log("Cleared ack banner and syncing animation")
                }
            }
        }
    }

    // MARK: - WCSessionDelegate

    /// Called when the session has completed activation
    /// Updates the reachability status and logs the activation state
    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        DispatchQueue.main.async {
            if let error = error {
                Task {
                    await WatchLogger.shared.log("⌚️ Watch session activation failed: \(error)", force: true)
                    await WatchLogger.shared.log("⌚️ Saving logs to disk as fallback!")
                    await WatchLogger.shared.persistLogsLocally()
                }
                return
            }

            if activationState == .activated {
                Task {
                    await WatchLogger.shared.log("⌚️ Watch session activated with state: \(activationState.rawValue)")
                }

                self.forceConditionalWatchStateUpdate()

                self.isReachable = session.isReachable

                Task {
                    await WatchLogger.shared.log("⌚️ Watch isReachable after activation: \(session.isReachable)")
                }
            }
        }
    }

    /// Handles incoming messages from the paired iPhone when Phone is in the foreground
    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        if message["handyFreiStatusRequest"] as? Bool == true {
            replyHandler([
                "handyFreiRunning": handyFreiRunning,
                "handyFreiHeartbeat": Date().timeIntervalSince1970
            ])
            return
        }
        replyHandler([:])
        self.session(session, didReceiveMessage: message)
    }

    /// True when the heartbeat went out; an unreachable iPhone gets the next one on the next try.
    @discardableResult func reportHandyFreiHeartbeat() -> Bool {
        guard let session, session.activationState == .activated, session.isReachable else { return false }
        session.sendMessage([
            "handyFreiHeartbeat": Date().timeIntervalSince1970,
            "handyFreiRunning": handyFreiRunning
        ], replyHandler: nil) { _ in }
        return true
    }

    func session(_: WCSession, didReceiveMessage message: [String: Any]) {
        if (message["handyFreiSendLog"] as? Bool) == true || (message["handyFreiSendLog"] as? NSNumber)?.boolValue == true {
            handBackToPhone()
            return
        }
        if let ack = message["handyFreiLogAck"] as? [String] {
            HandyFreiSession.shared.noteAck(ack)
            return
        }
        if let ack = message["handyFreiLogAck"] as? [Any] {
            HandyFreiSession.shared.noteAck(ack.compactMap { $0 as? String })
            return
        }
        if message["handyFrei"] != nil {
            Task { await WatchLogger.shared.log("⌚️ Watch received Handy-frei") }
            absorbHandyFrei(message)
            return
        }

        Task {
            await WatchLogger.shared.log("⌚️ Watch received data: \(message)")
        }

        // Ack at top level — no `watchState` wrapper, no staleness check.
        if let acknowledged = message[WatchMessageKeys.acknowledged] as? Bool,
           let ackMessage = message[WatchMessageKeys.message] as? String,
           let ackCodeRaw = message[WatchMessageKeys.ackCode] as? String
        {
            Task {
                await WatchLogger.shared
                    .log("⌚️ Handling ack with message: \(ackMessage), success: \(acknowledged), ackCode: \(ackCodeRaw)")
            }
            DispatchQueue.main.async {
                self.showSyncingAnimation = false
            }
            processWatchMessage(message)
            return
        }

        // Recommended bolus is also not part of the WatchState message.
        if let recommendedBolus = message[WatchMessageKeys.recommendedBolus] as? NSNumber {
            Task {
                await WatchLogger.shared.log("⌚️ Received recommended bolus: \(recommendedBolus)")
            }
            DispatchQueue.main.async {
                self.recommendedBolus = recommendedBolus.decimalValue
                self.showBolusCalculationProgress = false
            }
            return
        }

        if absorbRheosUpdate(message) { return }

        handleIncomingWatchStatePayload(message)
    }

    func session(_: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if (userInfo["handyFreiSendLog"] as? Bool) == true || (userInfo["handyFreiSendLog"] as? NSNumber)?.boolValue == true {
            handBackToPhone()
            return
        }
        if let ack = userInfo["handyFreiLogAck"] as? [String] {
            HandyFreiSession.shared.noteAck(ack)
            return
        }
        if let ack = userInfo["handyFreiLogAck"] as? [Any] {
            HandyFreiSession.shared.noteAck(ack.compactMap { $0 as? String })
            return
        }
        if userInfo["handyFrei"] != nil {
            absorbHandyFrei(userInfo)
            return
        }
        if absorbRheosUpdate(userInfo) { return }
        handleIncomingWatchStatePayload(userInfo)
    }

    /// The iPhone took sensor and loop back and asks for the log. A stretch that is still running
    /// ends here, so the watch lets go of the patch before the iPhone connects to it.
    private func handBackToPhone() {
        DispatchQueue.main.async {
            if self.handyFreiRunning {
                self.stopHandyFrei()
            } else {
                HandyFreiSession.shared.flushOutbox(final: true)
            }
        }
    }

    /// The iPhone sends its copy as a file: it is far larger than a message may be.
    /// The file is deleted when this returns, so it is read here.
    func session(_: WCSession, didReceive file: WCSessionFile) {
        guard file.metadata?["handyFreiCopy"] != nil,
              let raw = try? Data(contentsOf: file.fileURL)
        else { return }
        var data = raw
        if (file.metadata?["compression"] as? String) == "lzfse" {
            guard let unpacked = try? (raw as NSData).decompressed(using: .lzfse) as Data else { return }
            data = unpacked
        }
        guard let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              object["handyFrei"] != nil
        else { return }
        absorbHandyFrei(object)
    }

    /// The incoming key when it has a value, otherwise the one already stored.
    private static func keep(_ current: String, _ incoming: Any?) -> String {
        guard let value = incoming as? String, !value.isEmpty else { return current }
        return value
    }

    /// Snapshot from the iPhone. Secrets stay in memory for the reconnect and are not written to the log.
    private func absorbHandyFrei(_ message: [String: Any]) {
        guard let handyFrei = message["handyFrei"] as? [String: Any] else { return }
        let note = handyFrei["note"] as? String ?? "Handy-frei."
        let shadow = handyFrei["shadow"] as? String ?? ""
        let kind = handyFrei["kind"] as? String
        let standby = kind == "standby"
        DispatchQueue.main.async {
            // A standby copy only keeps the files current while Handy-frei is off.
            // A running stretch keeps its own doses, autosens and adjustments.
            if standby, self.handyFreiRunning { return }
            if !standby {
                self.handyFreiStatus = [note, shadow].filter { !$0.isEmpty }.joined(separator: " ")
            }
            if let snapshot = handyFrei["snapshot"] as? [String: Any] {
                if !standby { self.handyFreiReadyToConfirm = true }
                self.handyFreiSnapshotAt = Date()
                // A copy without a key (the iPhone had not loaded the sensor or pump yet) must not
                // blank the key the watch already has. A new sensor or patch brings new values.
                self.handyFreiBleAddress = Self.keep(self.handyFreiBleAddress, snapshot["bleAddress"])
                self.handyFreiSensorPeripheralID = Self.keep(self.handyFreiSensorPeripheralID, snapshot["sensorPeripheralID"])
                self.handyFreiBlePIN = Self.keep(self.handyFreiBlePIN, snapshot["blePIN"])
                self.handyFreiPhase5 = Self.keep(self.handyFreiPhase5, snapshot["phase5RawKey"])
                self.handyFreiPumpSerial = Self.keep(self.handyFreiPumpSerial, snapshot["pumpSerial"])
                self.handyFreiSessionToken = Self.keep(self.handyFreiSessionToken, snapshot["sessionToken"])
                self.handyFreiBackupToken = Self.keep(self.handyFreiBackupToken, snapshot["backupSessionToken"])
                let files = Self.stringMap(snapshot["loopFiles"])
                if !files.isEmpty { self.handyFreiFiles = files }
                let basal = Self.doubles(snapshot["rheosBasal"])
                let isf = Self.doubles(snapshot["rheosISF"])
                let carbRatio = Self.doubles(snapshot["rheosCarbRatio"])
                if !basal.isEmpty { self.handyFreiBasal = basal }
                if !isf.isEmpty { self.handyFreiISF = isf }
                if !carbRatio.isEmpty { self.handyFreiCarbRatio = carbRatio }
                let presets = Self.mealPresets(from: snapshot["mealPresets"])
                if !presets.isEmpty { self.mealPresets = presets }
                if let maxBolus = snapshot["maxBolus"] as? NSNumber, maxBolus.doubleValue > 0 {
                    self.maxBolus = maxBolus.decimalValue
                }
                let meal = HandyFreiLoop.mealSettings(self.handyFreiFiles)
                self.fattyMeals = meal.fatty
                self.fattyMealFactor = meal.fattyFactor
                self.sweetMeals = meal.sweet
                self.sweetMealFactor = meal.sweetFactor
                self.bolusFraction = meal.fraction
                HandyFreiSession.HandyFreiDisk.saveSnapshot(self)
            }
            if kind == "refused" {
                self.handyFreiActivationRefused = true
                self.handyFreiAlarm = "iPhone: \(note)"
                self.handyFreiStatus = "Handy-frei nicht gestartet. Grund steht unten."
            }
            if kind == "watch-owns" {
                HandyFreiSession.shared.freshCopyArrived(self)
                if self.handyFreiRunning {
                    self.restartHandyFreiFromCache()
                } else {
                    self.startHandyFrei()
                }
            }
        }
    }

    /// A Rheos snapshot sent on its own, without the glucose `watchState` wrapper.
    /// Bolus and carb payloads are never treated as Rheos updates.
    private func absorbRheosUpdate(_ message: [String: Any]) -> Bool {
        let hasRheos = message[WatchMessageKeys.rheosMode] != nil
            || message[WatchMessageKeys.rheosChatReply] != nil
            || message[WatchMessageKeys.rheosSuggestions] != nil
            || message[WatchMessageKeys.rheosRecovery] != nil
        guard hasRheos,
              message[WatchMessageKeys.watchState] == nil,
              message[WatchMessageKeys.bolus] == nil,
              message[WatchMessageKeys.carbs] == nil
        else { return false }
        DispatchQueue.main.async {
            self.applyRheosFields(message)
            self.publishWatchFace()
            self.showSyncingAnimation = false
        }
        return true
    }

    /// Shared path for watch-state payloads from either delegate method.
    /// Enforces the freshness contract in one place so the two delivery paths
    /// can't drift.
    private func handleIncomingWatchStatePayload(_ dictionary: [String: Any]) {
        guard let payload = dictionary[WatchMessageKeys.watchState] as? [String: Any],
              let timestamp = payload[WatchMessageKeys.date] as? TimeInterval
        else {
            Task { await WatchLogger.shared.log("⌚️ Faulty watch state payload — skipping", force: true) }
            DispatchQueue.main.async { self.showSyncingAnimation = false }
            return
        }
        let date = Date(timeIntervalSince1970: timestamp)

        // Wall-clock staleness gate. Drops the queued backlog cheaply when
        // the watch app wakes after long disuse; without it, every payload
        // schedules merge + UI work.
        guard date >= Date().addingTimeInterval(-Self.maxAcceptableMessageAgeInMinutes) else {
            Task { await WatchLogger.shared.log("⌚️ Skipping stale watch state (\(date))") }
            DispatchQueue.main.async { self.showSyncingAnimation = false }
            return
        }

        // Monotonicity dedup.
        let lastProcessed = WatchStateSnapshot.loadLatestDateFromDisk()
        guard date > lastProcessed else {
            Task { await WatchLogger.shared.log("⌚️ Skipping duplicate watch state (\(date))") }
            return
        }

        WatchStateSnapshot.saveLatestDateToDisk(date)
        DispatchQueue.main.async {
            self.scheduleUIUpdate(with: payload)
        }
    }

    func session(_: WCSession, didFinish _: WCSessionUserInfoTransfer, error: (any Error)?) {
        if let error = error {
            Task {
                await WatchLogger.shared.log("⌚️ transferUserInfo failed with error: \(error)")
                await WatchLogger.shared.log("⌚️ Saving logs to disk as fallback!")
                await WatchLogger.shared.persistLogsLocally()
            }
        }
    }

    /// Called when the reachability status of the paired iPhone changes
    /// Updates the local reachability status
    func sessionReachabilityDidChange(_ session: WCSession) {
        DispatchQueue.main.async {
            Task {
                await WatchLogger.shared.log("⌚️ Watch reachability changed: \(session.isReachable)")
            }

            if session.isReachable {
                self.reportHandyFreiHeartbeat()
                self.forceConditionalWatchStateUpdate()

                // reset input amounts
                self.bolusAmount = 0
                self.carbsAmount = 0

                // reset auth progress
                self.confirmationProgress = 0
            }
        }
    }

    /// Conditionally triggers a watch state update if the last known update was too long ago or has never occurred.
    ///
    /// This method checks the `lastWatchStateUpdate` timestamp to determine how many seconds
    /// have elapsed since the last update under the following conditions
    ///  - If `lastWatchStateUpdate` is `nil` (meaning there has never been an update), or
    ///  - If more than 15 seconds have passed,
    ///
    /// it will show a syncing animation and request a new watch state update from the iPhone app.
    private func forceConditionalWatchStateUpdate() {
        guard let lastUpdateTimestamp = lastWatchStateUpdate else {
            Task {
                await WatchLogger.shared.log("Forcing initial WatchState update")
            }

            // If there's no recorded timestamp, we must force a fresh update immediately.
            showSyncingAnimation = true
            requestWatchStateUpdate()
            return
        }

        let now = Date().timeIntervalSince1970
        let secondsSinceUpdate = now - lastUpdateTimestamp
        Task {
            await WatchLogger.shared.log("Time since last update: \(secondsSinceUpdate) seconds")
        }

        // If more than 15 seconds have elapsed since the last update, force an(other) update.
        if secondsSinceUpdate > 15 {
            showSyncingAnimation = true
            requestWatchStateUpdate()
            return
        }
    }

    /// Handles incoming messages that either contain an acknowledgement or fresh watchState data  (<15 min)
    private func processWatchMessage(_ message: [String: Any]) {
        DispatchQueue.main.async {
            // 1) Acknowledgment logic
            if let acknowledged = message[WatchMessageKeys.acknowledged] as? Bool,
               let ackMessage = message[WatchMessageKeys.message] as? String,
               let ackCodeRaw = message[WatchMessageKeys.ackCode] as? String,
               let ackCode = AcknowledgmentCode(rawValue: ackCodeRaw)
            {
                DispatchQueue.main.async {
                    self.showSyncingAnimation = false
                }

                Task {
                    await WatchLogger.shared.log("⌚️ Received acknowledgment: \(ackMessage), success: \(acknowledged)")
                }

                switch ackCode {
                case .savingCarbs:
                    self.isMealBolusCombo = true
                    self.mealBolusStep = .savingCarbs
                    self.showCommsAnimation = true
                    self.handleAcknowledgment(success: acknowledged, message: ackMessage, isFinal: false)
                case .enactingBolus:
                    self.isMealBolusCombo = true
                    self.mealBolusStep = .enactingBolus
                    self.showCommsAnimation = true
                    self.handleAcknowledgment(success: acknowledged, message: ackMessage, isFinal: false)
                case .comboComplete:
                    self.isMealBolusCombo = false
                    self.handleAcknowledgment(success: acknowledged, message: ackMessage, isFinal: true)
                default:
                    self.isMealBolusCombo = false
                    self.handleAcknowledgment(success: acknowledged, message: ackMessage, isFinal: true)
                }
            }

            // 2) Raw watchState data
            if let watchStateData = message[WatchMessageKeys.watchState] as? [String: Any] {
                self.scheduleUIUpdate(with: watchStateData)
            }
        }
    }

    /// Accumulate new data, set isSyncing, and debounce final update
    private func scheduleUIUpdate(with newData: [String: Any]) {
        if let incomingTimestamp = newData[WatchMessageKeys.date] as? TimeInterval,
           let lastTimestamp = lastWatchStateUpdate,
           incomingTimestamp <= lastTimestamp
        {
            Task {
                await WatchLogger.shared.log("Skipping UI update — outdated WatchState (\(incomingTimestamp))")
            }
            return
        }

        // 1) Mark as syncing
        DispatchQueue.main.async {
            self.showSyncingAnimation = true
        }

        Task {
            await WatchLogger.shared.log("Merging new WatchState data with keys: \(newData.keys.joined(separator: ", "))")
        }

        // 2) Merge data into our pendingData
        pendingData.merge(newData) { _, newVal in newVal }

        // 3) Cancel any previous finalization
        finalizeWorkItem?.cancel()

        // 4) Create and schedule a new finalization
        let workItem = DispatchWorkItem { [self] in
            Task {
                await WatchLogger.shared.log("⏳ Debounced update fired")
            }
            self.finalizePendingData()
        }
        finalizeWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: workItem)
    }

    /// Applies all pending data to the watch state in one shot
    private func finalizePendingData() {
        guard !pendingData.isEmpty else {
            Task {
                await WatchLogger.shared.log("⚠️ finalizePendingData called with empty data")
            }

            // If we have no actual data, just end syncing
            DispatchQueue.main.async {
                self.showSyncingAnimation = false
            }
            return
        }

        Task {
            await WatchLogger.shared.log("⌚️ Finalizing pending data")
        }

        // Actually set your main UI properties here
        processRawDataForWatchState(pendingData)

        // Clear
        pendingData.removeAll()

        // Done - hide sync animation
        DispatchQueue.main.async {
            self.showSyncingAnimation = false
        }

        Task {
            await WatchLogger.shared.log("✅ Watch UI update complete")
        }
    }

    /// Updates the UI properties
    private func processRawDataForWatchState(_ message: [String: Any]) {
        Task {
            await WatchLogger.shared.log("Processing raw WatchState data with keys: \(message.keys.joined(separator: ", "))")
        }

        if let timestamp = message[WatchMessageKeys.date] as? TimeInterval {
            lastWatchStateUpdate = timestamp
            Task {
                await WatchLogger.shared.log("Updated lastWatchStateUpdate: \(timestamp)")
            }
        }

        if let units = message[WatchMessageKeys.units] as? String {
            displayMmol = units == "mmol/L"
            UserDefaults.standard.set(displayMmol, forKey: Self.displayMmolKey)
        }

        // During Handy-frei the watch reads the sensor itself. A phone push still carries the
        // phone's last reading, which is older, and must not replace the watch's bubble.
        let phoneNewest = (message[WatchMessageKeys.glucoseValues] as? [[String: Any]])?
            .compactMap { $0["date"] as? TimeInterval }
            .max()
            .map { Date(timeIntervalSince1970: $0) }
        let phoneBubbleIsNewest = !handyFreiRunning
            || (phoneNewest ?? .distantPast) > (handyFreiGlucoseDate ?? .distantPast)

        if phoneBubbleIsNewest {
            if let currentGlucose = message[WatchMessageKeys.currentGlucose] as? String {
                self.currentGlucose = currentGlucose
            }

            if let currentGlucoseColorString = message[WatchMessageKeys.currentGlucoseColorString] as? String {
                self.currentGlucoseColorString = currentGlucoseColorString
            }

            if let trend = message[WatchMessageKeys.trend] as? String {
                self.trend = trend
            }

            if let delta = message[WatchMessageKeys.delta] as? String {
                self.delta = delta
            }
        }

        if let iob = message[WatchMessageKeys.iob] as? String {
            self.iob = iob
        }

        if let cob = message[WatchMessageKeys.cob] as? String {
            self.cob = cob
        }

        if let insulin = message[WatchMessageKeys.insulinHistory] as? [[String: Any]] {
            phoneInsulinHistory = Self.historyLines(insulin)
        }
        if let meals = message[WatchMessageKeys.mealHistory] as? [[String: Any]] {
            phoneMealHistory = Self.historyLines(meals)
        }

        if let lastLoopTime = message[WatchMessageKeys.lastLoopTime] as? String {
            self.lastLoopTime = lastLoopTime
        }

        if let glucoseData = message[WatchMessageKeys.glucoseValues] as? [[String: Any]] {
            let phonePoints: [(date: Date, glucose: Double, color: Color)] = glucoseData.compactMap { data in
                guard let glucose = data["glucose"] as? Double,
                      let timestamp = data["date"] as? TimeInterval,
                      let colorString = data["color"] as? String
                else { return nil }

                return (
                    Date(timeIntervalSince1970: timestamp),
                    glucose,
                    colorString.toColor() // Convert colorString to Color
                )
            }
            // Handy-frei keeps the watch's own readings and adds the phone's; otherwise the phone's
            // series is the chart.
            glucoseValues = Self.chartSeries(handyFreiRunning ? glucoseValues + phonePoints : phonePoints)
        }

        if let minYAxisValue = message[WatchMessageKeys.minYAxisValue] {
            if let decimalValue = (minYAxisValue as? NSNumber)?.decimalValue {
                self.minYAxisValue = decimalValue
            }
        }

        if let maxYAxisValue = message[WatchMessageKeys.maxYAxisValue] {
            if let decimalValue = (maxYAxisValue as? NSNumber)?.decimalValue {
                self.maxYAxisValue = decimalValue
            }
        }

        if let overrideData = message[WatchMessageKeys.overridePresets] as? [[String: Any]] {
            overridePresets = overrideData.compactMap { data in
                guard let name = data["name"] as? String,
                      let isEnabled = data["isEnabled"] as? Bool
                else { return nil }
                return OverridePresetWatch(name: name, isEnabled: isEnabled)
            }
        }

        if let mealData = message[WatchMessageKeys.mealPresets] as? [[String: Any]] {
            let parsed = Self.mealPresets(from: mealData)
            if !parsed.isEmpty {
                mealPresets = parsed
                HandyFreiSession.HandyFreiDisk.saveSnapshot(self)
            }
        }

        if let tempTargetData = message[WatchMessageKeys.tempTargetPresets] as? [[String: Any]] {
            tempTargetPresets = tempTargetData.compactMap { data in
                guard let name = data["name"] as? String,
                      let isEnabled = data["isEnabled"] as? Bool
                else { return nil }
                return TempTargetPresetWatch(name: name, isEnabled: isEnabled)
            }
        }

        if let fatty = message["fattyMeals"] as? Bool { fattyMeals = fatty }
        if let factor = message["fattyMealFactor"] as? NSNumber { fattyMealFactor = factor.decimalValue }
        if let sweet = message["sweetMeals"] as? Bool { sweetMeals = sweet }
        if let factor = message["sweetMealFactor"] as? NSNumber { sweetMealFactor = factor.decimalValue }
        if let fraction = message["bolusFraction"] as? NSNumber { bolusFraction = fraction.decimalValue }

        if let maxBolusValue = message[WatchMessageKeys.maxBolus] {
            if let decimalValue = (maxBolusValue as? NSNumber)?.decimalValue {
                maxBolus = decimalValue
            }
        }

        if let maxCarbsValue = message[WatchMessageKeys.maxCarbs] {
            if let decimalValue = (maxCarbsValue as? NSNumber)?.decimalValue {
                maxCarbs = decimalValue
            }
        }

        if let maxFatValue = message[WatchMessageKeys.maxFat] {
            if let decimalValue = (maxFatValue as? NSNumber)?.decimalValue {
                maxFat = decimalValue
            }
        }

        if let maxProteinValue = message[WatchMessageKeys.maxProtein] {
            if let decimalValue = (maxProteinValue as? NSNumber)?.decimalValue {
                maxProtein = decimalValue
            }
        }

        if let bolusIncrement = message[WatchMessageKeys.bolusIncrement] {
            if let decimalValue = (bolusIncrement as? NSNumber)?.decimalValue {
                // limit minimum to 0.05 to avoid dealing with 0.025 increments
                self.bolusIncrement = max(decimalValue, 0.05)
            }
        }

        if let confirmBolusFaster = message[WatchMessageKeys.confirmBolusFaster] {
            if let booleanValue = confirmBolusFaster as? Bool {
                self.confirmBolusFaster = booleanValue
            }
        }

        if let showForecast = message[WatchMessageKeys.showForecastWatch] as? Bool {
            self.showForecast = showForecast
        }

        if let isForecastCone = message[WatchMessageKeys.isForecastCone] as? Bool {
            self.isForecastCone = isForecastCone
        }

        if let forecastPayload = message[WatchMessageKeys.forecastData] as? [String: Any] {
            if let startTimestamp = forecastPayload[WatchMessageKeys.forecastStartDate] as? TimeInterval {
                forecastStartDate = Date(timeIntervalSince1970: startTimestamp)
            }
            forecastConeMin = forecastPayload[WatchMessageKeys.forecastConeMin] as? [Double] ?? []
            forecastConeMax = forecastPayload[WatchMessageKeys.forecastConeMax] as? [Double] ?? []
            forecastLines = forecastPayload[WatchMessageKeys.forecastLines] as? [String: [Double]] ?? [:]
        }

        applyRheosFields(message)
        publishWatchFace()
    }

    func stageMeal(_ preset: MealPresetWatch) {
        let carbCap = max(0, NSDecimalNumber(decimal: maxCarbs).intValue)
        let fatCap = max(0, NSDecimalNumber(decimal: maxFat).intValue)
        let proteinCap = max(0, NSDecimalNumber(decimal: maxProtein).intValue)
        carbsAmount = min(carbCap, Int(preset.carbs.rounded()))
        fatAmount = min(fatCap, Int(preset.fat.rounded()))
        proteinAmount = min(proteinCap, Int(preset.protein.rounded()))
        pendingMealName = preset.name
        bolusAmount = 0
    }

    private static func historyLines(_ rows: [[String: Any]]) -> [WatchHistoryLine] {
        rows.compactMap { row in
            guard let title = row["title"] as? String else { return nil }
            let stamp = (row["date"] as? NSNumber)?.doubleValue ?? 0
            guard stamp > 0 else { return nil }
            return WatchHistoryLine(
                id: row["id"] as? String ?? "\(stamp)-\(title)",
                date: Date(timeIntervalSince1970: stamp),
                title: title,
                detail: row["detail"] as? String ?? "",
                isFPU: (row["isFPU"] as? NSNumber)?.boolValue ?? (row["isFPU"] as? Bool ?? false)
            )
        }
    }

    private static func doubles(_ value: Any?) -> [Double] {
        if let numbers = value as? [NSNumber] { return numbers.map(\.doubleValue) }
        if let numbers = value as? [Double] { return numbers }
        return []
    }

    static func stringMap(_ value: Any?) -> [String: String] {
        if let map = value as? [String: String] { return map }
        guard let any = value as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (key, item) in any {
            if let text = item as? String {
                out[key] = text
            }
        }
        return out
    }

    static func mealPresets(from value: Any?) -> [MealPresetWatch] {
        guard let rows = value as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            let name = row["name"] as? String ?? ""
            let carbs = (row["carbs"] as? NSNumber)?.doubleValue ?? 0
            guard !name.isEmpty || carbs > 0 else { return nil }
            return MealPresetWatch(
                id: row["id"] as? String ?? name,
                name: name.isEmpty ? "Mahlzeit" : name,
                carbs: carbs,
                fat: (row["fat"] as? NSNumber)?.doubleValue ?? 0,
                protein: (row["protein"] as? NSNumber)?.doubleValue ?? 0
            )
        }
    }

    /// The main bubble reads these fields. During Handy-frei they come from the watch, not the phone.
    /// `history` is the loop's own glucose list (mg/dL, reading time, kept for a day). The chart is
    /// rebuilt from it each time, so a relaunch or a phone push cannot leave only a few minutes on it.
    func applyHandyFreiDisplay(
        mgdl: Int,
        iob: Double,
        cob: Double,
        loopLine: String,
        loopAgeMinutes: Int,
        history: [(date: Date, mgdl: Int)] = []
    ) {
        let now = Date()
        handyFreiGlucose = mgdl
        handyFreiGlucoseDate = now
        handyFreiLoopLine = loopLine
        currentGlucose = displayText(mgdl)
        let value = displayValue(mgdl)
        // The newest point from before this reading, not a copy of this reading from `history`.
        if let previous = glucoseValues.last(where: { $0.date < now.addingTimeInterval(-30) }) {
            let minutes = max(now.timeIntervalSince(previous.date) / 60, 0.1)
            let deltaValue = value - previous.glucose
            let perFiveMgdl = (displayMmol ? deltaValue / Self.mmolPerMgdl : deltaValue) / minutes * 5
            delta = String(format: displayMmol ? "%+.1f" : "%+.0f", deltaValue)
            trend = Self.handyFreiTrend(perFiveMgdl)
        }
        let color = currentGlucoseColorString.toColor()
        var points = glucoseValues
        points.append(contentsOf: history.map { (date: $0.date, glucose: displayValue($0.mgdl), color: color) })
        points.append((date: now, glucose: value, color: color))
        glucoseValues = Self.chartSeries(points, now: now)
        self.iob = String(format: "%.1f", iob)
        self.cob = String(format: "%.0f", cob)
        lastLoopTime = "\(max(0, loopAgeMinutes)) min"
        lastWatchStateUpdate = now.timeIntervalSince1970
        publishWatchFace()
    }

    /// Same factor the phone uses (`GlucoseUnits.exchangeRate`).
    private static let mmolPerMgdl = 0.0555

    private static let mmolFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale.current
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 1
        formatter.maximumFractionDigits = 1
        return formatter
    }()

    /// A watch reading in the phone's display unit, rounded like the phone rounds it.
    private func displayValue(_ mgdl: Int) -> Double {
        guard displayMmol else { return Double(mgdl) }
        return (Double(mgdl) * Self.mmolPerMgdl * 10).rounded() / 10
    }

    private func displayText(_ mgdl: Int) -> String {
        guard displayMmol else { return "\(mgdl)" }
        let value = displayValue(mgdl)
        return Self.mmolFormatter.string(from: NSNumber(value: value)) ?? String(format: "%.1f", value)
    }

    /// One chart series: real values only, sorted by reading time, one point per 30 s (a later copy
    /// of the same reading replaces the earlier one), and only the last 24 hours, the longest window.
    static func chartSeries(
        _ points: [(date: Date, glucose: Double, color: Color)],
        now: Date = Date()
    ) -> [(date: Date, glucose: Double, color: Color)] {
        let oldest = now.addingTimeInterval(-24 * 3600)
        let newest = now.addingTimeInterval(5 * 60)
        let sorted = points
            .filter { $0.glucose.isFinite && $0.glucose > 0 && $0.date >= oldest && $0.date <= newest }
            .sorted { $0.date < $1.date }
        var series: [(date: Date, glucose: Double, color: Color)] = []
        series.reserveCapacity(sorted.count)
        for point in sorted {
            if let last = series.last, point.date.timeIntervalSince(last.date) < 30 {
                series[series.count - 1] = point
            } else {
                series.append(point)
            }
        }
        return series
    }

    private static func handyFreiTrend(_ perFive: Double) -> String {
        switch perFive {
        case 15...: return "DoubleUp"
        case 10 ..< 15: return "SingleUp"
        case 5 ..< 10: return "FortyFiveUp"
        case -5 ..< 5: return "Flat"
        case -10 ..< -5: return "FortyFiveDown"
        case -15 ..< -10: return "SingleDown"
        default: return "DoubleDown"
        }
    }

    private func publishWatchFace() {
        let readingDate = glucoseValues.max(by: { $0.date < $1.date })?.date
            ?? lastWatchStateUpdate.map { Date(timeIntervalSince1970: $0) }
            ?? Date()
        WatchFacePublisher.publish(
            glucose: currentGlucose,
            trend: trend ?? "",
            readingDate: readingDate,
            rheosMode: rheosMode
        )
    }

    func applyRheosFields(_ message: [String: Any]) {
        if let mode = message[WatchMessageKeys.rheosMode] as? String, !mode.isEmpty {
            rheosMode = mode
        }
        if let reply = message[WatchMessageKeys.rheosChatReply] as? String {
            rheosChatReply = reply
        }
        if let recovery = message[WatchMessageKeys.rheosRecovery] as? [String: Any] {
            rheosRecoveryScore = (recovery["score"] as? NSNumber)?.intValue
            rheosSleepScore = (recovery["sleep"] as? NSNumber)?.intValue
            rheosIllness = (recovery["illness"] as? Bool) ?? false
            rheosRecoveryLine = String(((recovery["line"] as? String) ?? "").prefix(120))
        }
        if let rows = message[WatchMessageKeys.rheosSuggestions] as? [[String: Any]] {
            rheosSuggestions = rows.compactMap { row in
                guard let id = row["id"] as? String, let kind = row["kind"] as? String else { return nil }
                return WatchRheosSuggestion(
                    id: id,
                    kind: kind,
                    title: row["title"] as? String ?? kind,
                    note: row["note"] as? String ?? ""
                )
            }
        }
    }
}

struct WatchRheosSuggestion: Identifiable, Equatable {
    var id: String
    var kind: String
    var title: String
    var note: String
}

struct MealPresetWatch: Identifiable, Equatable, Codable {
    var id: String
    var name: String
    var carbs: Double
    var fat: Double
    var protein: Double

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case carbs
        case fat
        case protein
    }

    init(id: String, name: String, carbs: Double, fat: Double, protein: Double) {
        self.id = id
        self.name = name
        self.carbs = carbs
        self.fat = fat
        self.protein = protein
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "Mahlzeit"
        carbs = try container.decodeIfPresent(Double.self, forKey: .carbs) ?? 0
        fat = try container.decodeIfPresent(Double.self, forKey: .fat) ?? 0
        protein = try container.decodeIfPresent(Double.self, forKey: .protein) ?? 0
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(carbs, forKey: .carbs)
        try container.encode(fat, forKey: .fat)
        try container.encode(protein, forKey: .protein)
    }
}
