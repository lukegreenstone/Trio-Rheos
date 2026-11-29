import CoreBluetooth
import CoreData
import Foundation
import LibreLoop
import MedtrumKit
import Security
import WatchConnectivity

/// Prepares Handy-frei. It never asks a driver to disconnect and never deletes a key.
enum HandyFreiPhone {
    private static let statusKey = "handyfrei.status"
    private static let logKey = "handyfrei.log"
    private static let reportKey = "handyfrei.report"
    private static let lock = NSLock()
    private static var pending: HandyFrei.Session?
    private static var lastSnapshot: HandyFrei.Snapshot?
    private static var logImported = false

    static var status: String {
        UserDefaults.standard.string(forKey: statusKey) ?? "Handy-frei ist aus."
    }

    static var lastReport: String {
        UserDefaults.standard.string(forKey: reportKey) ?? ""
    }

    static func prepare(fingerprint: HandyFrei.Fingerprint, snapshot: HandyFrei.Snapshot) -> HandyFrei.Session {
        HandyFrei.setEnabled(HandyFrei.isEnabled())
        if let refusal = snapshot.refusal {
            var session = HandyFrei.idle(fingerprint: fingerprint)
            session.enabled = HandyFrei.isEnabled()
            session.step = .failed(refusal)
            session.note = refusal
            session.phoneOwnsRadio = true
            session.watchOwnsRadio = false
            session.phoneLoopPaused = false
            session.keysDeleted = false
            lock.lock()
            pending = session
            logImported = false
            lastSnapshot = nil
            lock.unlock()
            HandyFreiGate.setPhoneLoopPaused(false)
            store(session)
            // The watch is told why, instead of waiting and starting from an old copy without keys.
            send(session, snapshot: nil, kind: "refused")
            return session
        }
        let session = HandyFrei.prepare(enabled: HandyFrei.isEnabled(), fingerprint: fingerprint)
        lock.lock()
        pending = session
        logImported = false
        lastSnapshot = snapshot
        lock.unlock()
        if session.step != .offered {
            HandyFreiGate.setPhoneLoopPaused(false)
        }
        store(session)
        HandyFreiBluetoothWatch.shared.start()
        if session.step == .offered {
            send(session, snapshot: snapshot, kind: "prepare")
        }
        return session
    }

    /// Watch button, phone reachable. Fresh snapshot, loop paused, pairing kept.
    /// Drivers are not asked to unpair, prime, or deactivate.
    static func activateFromWatch(pump: Any?, cgm: Any?, storage: FileStorage?) {
        let document = RheosStore.shared.loadDocument()
        let learned = document.decision?.learnedFactors ?? document.applied?.factors
        let files = loopFiles(storage: storage)
        let snapshot = collectSnapshot(
            pump: pump,
            cgm: cgm,
            iob: 0,
            cob: 0,
            maxBolus: 0,
            maxIOB: 0,
            rheosBasal: learned?.basal ?? [],
            rheosISF: learned?.isf ?? [],
            rheosCarbRatio: learned?.carbRatio ?? [],
            loopFiles: files,
            glucose: nil
        )
        if snapshot.refusal != nil {
            _ = prepare(fingerprint: HandyFrei.Fingerprint(
                pumpPeripheralID: nil, pumpSerial: nil, sensorSerial: nil, sensorPeripheralID: nil
            ), snapshot: snapshot)
            return
        }
        let offered = HandyFrei.prepare(enabled: true, fingerprint: HandyFrei.Fingerprint(
            pumpPeripheralID: nil, pumpSerial: nil, sensorSerial: nil, sensorPeripheralID: nil
        ))
        let session = HandyFrei.watchTakesRadio(offered)
        HandyFreiGate.setPhoneLoopPaused(true)
        // Libre 3 allows one central. Drop the phone's link without deleting the sensor or its keys.
        releaseLibreRadio(cgm)
        lock.lock()
        pending = session
        logImported = false
        lastSnapshot = snapshot
        lock.unlock()
        store(session)
        send(session, snapshot: snapshot, kind: "watch-owns")
    }

    /// Called when iPhone Bluetooth reports poweredOff, or when the watch asks and it really is off.
    static func bluetoothIsOff() {
        lock.lock()
        let current = pending
        let snapshot = lastSnapshot
        lock.unlock()
        guard let current else { return }
        let session = HandyFrei.bluetoothIsOff(current)
        guard session.phoneLoopPaused else {
            store(session)
            return
        }
        HandyFreiGate.setPhoneLoopPaused(true)
        lock.lock()
        pending = session
        lock.unlock()
        store(session)
        send(session, snapshot: snapshot, kind: "watch-owns")
    }

    static func watchSaysPhoneIsOff() {
        guard HandyFreiBluetoothWatch.shared.isPoweredOff else {
            lock.lock()
            var note = pending
            lock.unlock()
            note?.note = "Bluetooth am iPhone ist noch an. Bitte in den Einstellungen ausschalten."
            if let note {
                store(note)
                send(note, snapshot: nil, kind: "prepare")
            }
            return
        }
        bluetoothIsOff()
    }

    /// Stores the watch log. The loop stays paused until `finishImport`, and only when this batch is the hand-back.
    static func importLog(_ entries: [[String: Any]], cgm _: Any? = nil) -> [String] {
        let data = try? JSONSerialization.data(withJSONObject: entries)
        if let data {
            UserDefaults.standard.set(data, forKey: logKey)
        }
        if let text = entries.reversed().compactMap({ $0["text"] as? String }).first(where: { !$0.isEmpty }) {
            UserDefaults.standard.set(text, forKey: reportKey)
        }
        storeDeliveries(entries)
        storeCarbs(entries)
        storeGlucose(entries)
        storeLoopStates(entries)
        storeAdjustments(entries)
        lock.lock()
        logImported = true
        lock.unlock()
        if awaitingImport {
            var session = pending
            session?.note = "Protokoll der Uhr ist da. Pumpenverlauf wird gelesen. Bis dahin kein Insulin."
            if let session {
                lock.lock()
                pending = session
                lock.unlock()
                store(session)
            }
        }
        return entries.compactMap { $0["id"] as? String }
    }

    /// Radio is already back. This is the only place that lets the phone dose again after Handy-frei.
    static func finishImport(cgm: Any? = nil) {
        guard awaitingImport || HandyFreiGate.phoneLoopPaused else { return }
        setAwaitingImport(false)
        HandyFreiGate.setPhoneLoopPaused(false)
        resumeLibreRadio(cgm)
        lock.lock()
        let current = pending ?? HandyFrei.idle(fingerprint: HandyFrei.Fingerprint(
            pumpPeripheralID: nil, pumpSerial: nil, sensorSerial: nil, sensorPeripheralID: nil
        ))
        lock.unlock()
        var session = HandyFrei.resumeAfterLog(current, logImported: true)
        session.note = "Handy-frei Protokoll übernommen. Loop auf dem iPhone."
        lock.lock()
        pending = session
        lock.unlock()
        store(session)
    }

    static var shouldReleaseLoopAfterLog: Bool {
        awaitingImport || HandyFreiGate.phoneLoopPaused
    }

    static func stop(fingerprint: HandyFrei.Fingerprint, cgm: Any? = nil) -> HandyFrei.Session {
        let waitingForLog = radioIsHandedOff || HandyFreiGate.phoneLoopPaused
        let (session, _) = HandyFrei.stop(HandyFrei.idle(fingerprint: fingerprint))
        resumeLibreRadio(cgm)
        var waiting = session
        if waitingForLog {
            // The sensor may return. Insulin stays off until the watch log is stored.
            HandyFreiGate.setPhoneLoopPaused(true)
            setAwaitingImport(true)
            waiting.note = "Protokoll der Uhr fehlt noch. Kein Insulin, bis es da ist."
            requestWatchLog()
        } else {
            HandyFreiGate.setPhoneLoopPaused(false)
            setAwaitingImport(false)
        }
        lock.lock()
        pending = waiting
        lock.unlock()
        store(waiting)
        return waiting
    }

    /// The files the watch loop reads. Pump history, carbs and glucose come from the
    /// same Core Data the iPhone loop uses. The JSON copies of those are not kept up to date.
    static func loopFiles(storage: FileStorage?) -> [String: String] {
        let names = [
            "preferences": OpenAPS.Settings.preferences,
            "settings": OpenAPS.Settings.settings,
            "basal": OpenAPS.Settings.basalProfile,
            "targets": OpenAPS.Settings.bgTargets,
            "isf": OpenAPS.Settings.insulinSensitivities,
            "carbRatios": OpenAPS.Settings.carbRatios,
            "autosens": OpenAPS.Settings.autosense,
            "tempTargets": OpenAPS.Settings.tempTargets,
            "profile": OpenAPS.Settings.profile,
            "reservoir": OpenAPS.Monitor.reservoir,
            "trioVariables": OpenAPS.Monitor.trio_custom_oref_variables,
            "trioSettings": OpenAPS.Trio.settings
        ]
        var files: [String: String] = [:]
        for (key, name) in names {
            files[key] = storage?.retrieveRaw(name) ?? ""
        }
        let live = liveAlgorithmInputs(smoothGlucose: files["trioSettings"]?.contains("\"smoothGlucose\" : true") == true
            || files["trioSettings"]?.contains("\"smoothGlucose\":true") == true)
        if !live.pump.isEmpty { files["pumpHistory"] = live.pump }
        if !live.carbs.isEmpty { files["carbHistory"] = live.carbs }
        if !live.glucose.isEmpty { files["glucoseHistory"] = live.glucose }
        files["tddSufficient"] = hasEnoughTDD() ? "true" : "false"
        files["tddSeries"] = tddSeriesJSON()
        let presets = livePresets()
        files["overridePresets"] = presets.overrides
        files["tempTargetPresets"] = presets.targets
        files["glucoseAlerts"] = glucoseAlertsJSON()
        return files
    }

    /// The iPhone's glucose alarm thresholds, one row per type, so the watch can alarm on its own.
    /// Several alarms of one type collapse to the most protective threshold that is switched on.
    private static func glucoseAlertsJSON() -> String {
        var rows: [String: [String: Any]] = [:]
        for alert in GlucoseAlertsStore.shared.alerts {
            let type = alert.type.rawValue
            let threshold = NSDecimalNumber(decimal: alert.thresholdMgDL).doubleValue
            guard threshold > 0 else { continue }
            let lowSide = alert.type == .urgentLow || alert.type == .low || alert.type == .forecastedLow
            if let existing = rows[type], let old = existing["threshold"] as? Double, existing["enabled"] as? Bool == true {
                guard alert.isEnabled else { continue }
                let better = lowSide ? threshold > old : threshold < old
                if !better { continue }
            }
            rows[type] = ["type": type, "threshold": threshold, "enabled": alert.isEnabled]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: Array(rows.values)),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }

    private static var lastStandbyPush = Date.distantPast

    /// Everything the watch needs to loop alone: Medtrum serial and session token, Libre address,
    /// PIN and phase-5 key.
    private static func hasAllKeys(_ snapshot: HandyFrei.Snapshot) -> Bool {
        let keys = [snapshot.pumpSerial, snapshot.sessionToken, snapshot.bleAddress, snapshot.blePIN, snapshot.phase5RawKey]
        return keys.allSatisfy { !($0 ?? "").isEmpty }
    }

    /// Keeps the watch copy current while the iPhone loops, so a later start without the iPhone
    /// begins from recent pump history and does not need the four-hour hold. Sent every 30 minutes,
    /// only to a reachable watch, and never while Handy-frei runs. The watch ignores it while running.
    static func pushStandbySnapshot(pump: Any?, cgm: Any?, storage: FileStorage?) {
        guard HandyFrei.isEnabled(), !radioIsHandedOff, !HandyFreiGate.phoneLoopPaused, !awaitingImport else { return }
        // Without a Medtrum pump and a LibreLoop sensor there are no keys to copy. Checked first,
        // so the heavy copy below is not built every minute for nothing.
        guard pump is MedtrumPumpManager, cgm is LibreLoopCGMManager else { return }
        guard Date().timeIntervalSince(lastStandbyPush) >= 30 * 60, WCSession.isSupported() else { return }
        let link = WCSession.default
        guard link.activationState == .activated, link.isReachable, link.isWatchAppInstalled else { return }
        lastStandbyPush = Date()
        let document = RheosStore.shared.loadDocument()
        let learned = document.decision?.learnedFactors ?? document.applied?.factors
        let snapshot = collectSnapshot(
            pump: pump,
            cgm: cgm,
            iob: 0,
            cob: 0,
            maxBolus: 0,
            maxIOB: 0,
            rheosBasal: learned?.basal ?? [],
            rheosISF: learned?.isf ?? [],
            rheosCarbRatio: learned?.carbRatio ?? [],
            loopFiles: loopFiles(storage: storage),
            glucose: nil
        )
        // Right after a launch the pump or the Libre manager may not be loaded yet. Such a copy
        // has no keys and is not sent; the next timer tick tries again.
        guard snapshot.refusal == nil, hasAllKeys(snapshot) else {
            // Try again in 5 minutes, not at the next one-minute tick.
            lastStandbyPush = Date().addingTimeInterval(-25 * 60)
            return
        }
        if sendCopyFile(
            payload: ["kind": "standby", "note": "", "ownsRadio": false],
            snapshot: snapshot.plist,
            kind: "standby",
            link: link
        ) { return }
        let payload: [String: Any] = ["kind": "standby", "note": "", "ownsRadio": false, "snapshot": snapshot.plist]
        let message: [String: Any] = ["handyFrei": payload]
        link.sendMessage(message, replyHandler: nil) { _ in
            // Too large for a message: queue it, replacing an older standby copy that is still waiting.
            for transfer in link.outstandingUserInfoTransfers {
                if let queued = transfer.userInfo["handyFrei"] as? [String: Any], queued["kind"] as? String == "standby" {
                    transfer.cancel()
                }
            }
            link.transferUserInfo(message)
        }
    }

    private static func livePresets() -> (overrides: String, targets: String) {
        let context = CoreDataStack.shared.newTaskContext()
        var overrides = "[]"
        var targets = "[]"
        context.performAndWait {
            let overrideRequest = OverrideStored.fetchRequest()
            overrideRequest.predicate = NSPredicate(format: "isPreset == YES")
            let overrideRows = (try? context.fetch(overrideRequest)) ?? []
            overrides = encodeJSON(overrideRows.map { row in
                OverridePresetCopy(
                    name: row.name ?? "Override",
                    percentage: row.percentage,
                    duration: row.duration?.doubleValue ?? 0,
                    indefinite: row.indefinite,
                    target: row.target?.doubleValue ?? 0,
                    smbIsOff: row.smbIsOff,
                    isf: row.isf,
                    cr: row.cr,
                    isfAndCr: row.isfAndCr,
                    advancedSettings: row.advancedSettings,
                    smbMinutes: row.smbMinutes?.doubleValue ?? 0,
                    uamMinutes: row.uamMinutes?.doubleValue ?? 0,
                    start: row.start?.doubleValue ?? 0,
                    end: row.end?.doubleValue ?? 0,
                    smbIsScheduledOff: row.smbIsScheduledOff
                )
            })
            let targetRequest = TempTargetStored.fetchRequest()
            targetRequest.predicate = NSPredicate(format: "isPreset == YES")
            let targetRows = (try? context.fetch(targetRequest)) ?? []
            targets = encodeJSON(targetRows.map { row in
                TempTargetPresetCopy(
                    name: row.name ?? "Temp-Ziel",
                    target: row.target?.doubleValue ?? 0,
                    duration: row.duration?.doubleValue ?? 0,
                    halfBasalTarget: row.halfBasalTarget?.doubleValue ?? 160
                )
            })
        }
        return (overrides, targets)
    }

    private static func liveAlgorithmInputs(smoothGlucose: Bool) -> (pump: String, carbs: String, glucose: String) {
        let context = CoreDataStack.shared.newTaskContext()
        var pump = ""
        var carbs = ""
        var glucose = ""
        context.performAndWait {
            let pumpRequest = PumpEventStored.fetchRequest()
            pumpRequest.predicate = NSPredicate.pumpHistoryLast1440Minutes
            let pumpRows = (try? context.fetch(pumpRequest)) ?? []
            let orphaned = orphanedResumeIDs(in: context)
            let events = OpenAPS.nativePumpHistory(
                pumpRows.map(\.objectID),
                orphanedResumes: orphaned,
                from: context
            )
            pump = encodeJSON(events)

            let carbRequest = CarbEntryStored.fetchRequest()
            carbRequest.predicate = NSPredicate.predicateForOneDayAgo
            let carbRows = (try? context.fetch(carbRequest)) ?? []
            carbs = encodeJSON(carbRows.map { BaseCarbsStorage.mapToCarbsEntry($0) })

            let cutoff = Date().addingTimeInterval(-24 * 3600)
            let glucoseRequest = GlucoseStored.fetchRequest()
            glucoseRequest.predicate = NSPredicate(format: "date >= %@", cutoff as NSDate)
            let glucoseRows = (try? context.fetch(glucoseRequest)) ?? []
            let rounding = NSDecimalNumberHandler(
                roundingMode: .plain, scale: 0, raiseOnExactness: false,
                raiseOnOverflow: false, raiseOnUnderflow: false, raiseOnDivideByZero: false
            )
            glucose = encodeJSON(glucoseRows.map {
                BaseGlucoseStorage.mapToBloodGlucose($0, shouldSmoothGlucose: smoothGlucose, roundingBehavior: rounding)
            })
        }
        return (pump, carbs, glucose)
    }

    /// Ten days of 5-minute TDD points, the series the iPhone averages for dynamic ISF.
    private static func tddSeriesJSON() -> String {
        let context = CoreDataStack.shared.newTaskContext()
        var rows: [[String: Any]] = []
        context.performAndWait {
            let request = TDDStored.fetchRequest()
            let cutoff = Date().addingTimeInterval(-10 * 24 * 3600)
            request.predicate = NSPredicate(format: "date >= %@ AND total != nil", cutoff as NSDate)
            let found = (try? context.fetch(request)) ?? []
            rows = found.compactMap { item in
                guard let date = item.date, let total = item.total else { return nil }
                return ["date": date.timeIntervalSince1970, "total": total.doubleValue]
            }.sorted { (($0["date"] as? Double) ?? 0) < (($1["date"] as? Double) ?? 0) }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rows),
              let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }

    /// Same 7-day, 75-percent rule the iPhone uses before it allows the dynamic ISF formula.
    private static func hasEnoughTDD() -> Bool {
        let context = CoreDataStack.shared.newTaskContext()
        var enough = false
        context.performAndWait {
            let request = NSFetchRequest<NSFetchRequestResult>(entityName: "TDDStored")
            request.predicate = NSPredicate(
                format: "date > %@ AND total > 0",
                Date().addingTimeInterval(-86400 * 7) as NSDate
            )
            request.resultType = .countResultType
            let count = (try? context.count(for: request)) ?? 0
            enough = count >= Int(Double(7 * 288) * 0.75)
        }
        return enough
    }

    private static func orphanedResumeIDs(in context: NSManagedObjectContext) -> [NSManagedObjectID] {
        let request = PumpEventStored.fetchRequest()
        request.predicate = NSPredicate.pumpHistoryLast48h
        request.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: true)]
        let rows = ((try? context.fetch(request)) ?? []).filter {
            $0.type == PumpEventStored.EventType.pumpSuspend.rawValue
                || $0.type == PumpEventStored.EventType.pumpResume.rawValue
        }
        var orphaned: [PumpEventStored] = []
        if rows.first?.type == PumpEventStored.EventType.pumpResume.rawValue, let first = rows.first {
            orphaned.append(first)
        }
        for pair in zip(rows, rows.dropFirst()) {
            guard let previous = pair.0.timestamp, let current = pair.1.timestamp else { continue }
            let gap = current.timeIntervalSince(previous)
            if pair.1.type == PumpEventStored.EventType.pumpResume.rawValue,
               pair.0.type != PumpEventStored.EventType.pumpSuspend.rawValue || gap > 24 * 3600
            {
                orphaned.append(pair.1)
            }
        }
        return orphaned.map(\.objectID)
    }

    private struct OverridePresetCopy: Encodable {
        var name: String
        var percentage: Double
        var duration: Double
        var indefinite: Bool
        var target: Double
        var smbIsOff: Bool
        var isf: Bool
        var cr: Bool
        var isfAndCr: Bool
        var advancedSettings: Bool
        var smbMinutes: Double
        var uamMinutes: Double
        var start: Double
        var end: Double
        var smbIsScheduledOff: Bool
    }

    private struct TempTargetPresetCopy: Encodable {
        var name: String
        var target: Double
        var duration: Double
        var halfBasalTarget: Double
    }

    private static func encodeJSON<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .customISO8601
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }

    static func collectSnapshot(
        pump: Any?,
        cgm: Any?,
        iob: Double,
        cob: Double,
        maxBolus: Double,
        maxIOB: Double,
        rheosBasal: [Double],
        rheosISF: [Double],
        rheosCarbRatio: [Double],
        loopFiles: [String: String],
        glucose: Double?
    ) -> HandyFrei.Snapshot {
        var snapshot = HandyFrei.Snapshot(
            iob: iob, cob: cob, maxBolus: maxBolus, maxIOB: maxIOB,
            rheosBasal: rheosBasal, rheosISF: rheosISF, rheosCarbRatio: rheosCarbRatio,
            loopFiles: loopFiles, glucose: glucose
        )
        snapshot.mealPresets = mealPresets()
        if let medtrum = pump as? MedtrumPumpManager {
            let state = medtrum.state
            snapshot.loopFiles["supportedBasalRates"] = encodeJSON(medtrum.supportedBasalRates)
            snapshot.pumpSerial = state.pumpSN.base64EncodedString()
            snapshot.sessionToken = state.sessionToken.base64EncodedString()
            snapshot.backupSessionToken = state.backupSessionToken.base64EncodedString()
            snapshot.patchId = state.patchId.base64EncodedString()
            snapshot.patchActivatedAt = state.patchActivatedAt
            snapshot.patchExpiresAt = state.patchExpiresAt
        }
        if let libre = cgm as? LibreLoopCGMManager {
            let state = libre.state
            snapshot.sensorSerial = state.sensorSerial
            snapshot.bleAddress = state.bleAddress
            snapshot.sensorPeripheralID = state.peripheralID?.uuidString
            snapshot.blePIN = state.blePIN?.base64EncodedString()
            snapshot.sensorActivatedAt = state.activatedAt
            snapshot.wearDurationMinutes = state.wearDurationMinutes
            snapshot.warmupDurationMinutes = state.warmupDurationMinutes
            if let serial = state.sensorSerial, !serial.isEmpty,
               let keys = HandyFreiKeyCopy.read(serial: serial),
               let phase5 = keys.phase5, !phase5.isEmpty
            {
                snapshot.kEnc = keys.kEnc.base64EncodedString()
                snapshot.ivEnc = keys.ivEnc.base64EncodedString()
                snapshot.phase5RawKey = phase5.base64EncodedString()
                if let receiver = keys.receiverID {
                    snapshot.receiverID = String(receiver)
                }
            } else {
                snapshot.refusal = "Phase-5-Schlüssel fehlt. Handy-frei startet nicht. Die Kopplung bleibt auf dem iPhone."
            }
        }
        if snapshot.refusal == nil {
            snapshot.refusal = missingOnPhone(pump: pump, cgm: cgm, snapshot: snapshot)
        }
        return snapshot
    }

    /// What the iPhone itself lacks for a usable copy, in words the user can act on.
    private static func missingOnPhone(pump: Any?, cgm: Any?, snapshot: HandyFrei.Snapshot) -> String? {
        func name(_ value: Any?) -> String {
            guard let value else { return "keins" }
            return String(describing: type(of: value))
        }
        guard pump is MedtrumPumpManager else {
            return "Im iPhone-Trio ist keine Medtrum-Pumpe verbunden (\(name(pump))). Handy-frei braucht die Medtrum-Kopplung aus Trio."
        }
        guard cgm is LibreLoopCGMManager else {
            return "Im iPhone-Trio ist kein Libre über LibreLoop aktiv (\(name(cgm))). Handy-frei braucht den Libre 3 über LibreLoop."
        }
        if (snapshot.pumpSerial ?? "").isEmpty || (snapshot.sessionToken ?? "").isEmpty {
            return "Die Medtrum-Sitzung fehlt auf dem iPhone. Trio einmal mit der Pumpe verbinden lassen, dann erneut."
        }
        if (snapshot.bleAddress ?? "").isEmpty || (snapshot.blePIN ?? "").isEmpty {
            return "Adresse oder PIN des Libre fehlt auf dem iPhone. Trio einmal mit dem Sensor verbinden lassen, dann erneut."
        }
        return nil
    }

    static func mealPresets() -> [HandyFrei.MealPreset] {
        let context = CoreDataStack.shared.newTaskContext()
        var presets: [HandyFrei.MealPreset] = []
        context.performAndWait {
            let request = MealPresetStored.fetchRequest()
            let found = (try? context.fetch(request)) ?? []
            presets = found.map { item in
                HandyFrei.MealPreset(
                    id: item.objectID.uriRepresentation().absoluteString,
                    name: item.dish ?? "Mahlzeit",
                    carbs: item.carbs?.doubleValue ?? 0,
                    fat: item.fat?.doubleValue ?? 0,
                    protein: item.protein?.doubleValue ?? 0
                )
            }
        }
        return presets
    }

    private static func storeCarbs(_ entries: [[String: Any]]) {
        let context = CoreDataStack.shared.newTaskContext()
        context.performAndWait {
            for entry in entries where (entry["kind"] as? String) == "carb" || (entry["kind"] as? String) == "fpu" {
                let grams = number(entry["grams"]) ?? number(entry["units"]) ?? 0
                let fat = number(entry["fat"]) ?? 0
                let protein = number(entry["protein"]) ?? 0
                guard grams > 0 || fat > 0 || protein > 0 else { continue }
                let date = Date(timeIntervalSince1970: number(entry["date"]) ?? Date().timeIntervalSince1970)
                let isFPU = (entry["kind"] as? String) == "fpu"
                let idString = entry["id"] as? String ?? ""
                let uuid = UUID(uuidString: idString) ?? UUID()
                let byID = CarbEntryStored.fetchRequest()
                byID.predicate = NSPredicate(format: "id == %@", uuid as CVarArg)
                if let found = try? context.fetch(byID), !found.isEmpty { continue }
                // A plain carb and an FPU row are different even when the grams match.
                // Two FPU rows are the same only when they are the same dose a few seconds apart,
                // not when the next delayed row happens to have the same grams.
                let window: TimeInterval = isFPU ? 45 : 180
                let windowStart = date.addingTimeInterval(-window)
                let windowEnd = date.addingTimeInterval(window)
                let near = CarbEntryStored.fetchRequest()
                near.predicate = NSPredicate(format: "date >= %@ AND date <= %@ AND isFPU == %@", windowStart as NSDate, windowEnd as NSDate, NSNumber(value: isFPU))
                let sameMeal = (try? context.fetch(near))?.contains { row in
                    guard abs(row.carbs - grams) < 0.1 else { return false }
                    if isFPU { return true }
                    return abs(row.fat - fat) < 0.1 && abs(row.protein - protein) < 0.1
                } ?? false
                if sameMeal { continue }
                let row = CarbEntryStored(context: context)
                row.id = uuid
                row.carbs = grams
                row.fat = isFPU ? 0 : fat
                row.protein = isFPU ? 0 : protein
                row.date = date
                row.note = isFPU ? nil : ((entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Via Watch")
                row.isFPU = isFPU
                if let parent = entry["fpuID"] as? String, let fpu = UUID(uuidString: parent) {
                    row.fpuID = fpu
                }
                row.isUploadedToNS = false
                // Trio uploads the parent meal to Health and Tidepool, and the delayed FPU rows only to Nightscout.
                row.isUploadedToHealth = isFPU
                row.isUploadedToTidepool = isFPU
            }
            try? context.save()
        }
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String { return Double(text) }
        return nil
    }

    private static func storeGlucose(_ entries: [[String: Any]]) {
        let context = CoreDataStack.shared.newTaskContext()
        context.performAndWait {
            for entry in entries where (entry["kind"] as? String) == "glucose" {
                let mgdl = Int(number(entry["mgdl"]) ?? 0)
                guard mgdl > 0 else { continue }
                let date = Date(timeIntervalSince1970: number(entry["date"]) ?? 0)
                guard date.timeIntervalSince1970 > 1 else { continue }
                let near = GlucoseStored.fetchRequest()
                near.predicate = NSPredicate(
                    format: "date >= %@ AND date <= %@",
                    date.addingTimeInterval(-3.5 * 60) as NSDate,
                    date.addingTimeInterval(3.5 * 60) as NSDate
                )
                if let found = try? context.fetch(near), !found.isEmpty { continue }
                let row = GlucoseStored(context: context)
                row.id = UUID()
                row.date = date
                row.glucose = Int16(mgdl)
                row.direction = entry["direction"] as? String
                row.isManual = false
                row.isUploadedToNS = false
                row.isUploadedToHealth = false
                row.isUploadedToTidepool = false
            }
            try? context.save()
        }
    }

    private static func storeLoopStates(_ entries: [[String: Any]]) {
        let context = CoreDataStack.shared.newTaskContext()
        context.performAndWait {
            for entry in entries where (entry["kind"] as? String) == "determination" {
                guard let iob = entry["iob"] as? NSNumber, let cob = entry["cob"] as? NSNumber else { continue }
                let date = Date(timeIntervalSince1970: (entry["date"] as? NSNumber)?.doubleValue ?? 0)
                let existing = OrefDetermination.fetchRequest()
                existing.predicate = NSPredicate(format: "deliverAt == %@", date as NSDate)
                if let found = try? context.fetch(existing), !found.isEmpty { continue }
                let row = OrefDetermination(context: context)
                row.id = UUID()
                row.deliverAt = date
                row.timestamp = date
                row.iob = NSDecimalNumber(value: iob.doubleValue)
                row.cob = Int16(min(max(cob.intValue, 0), Int(Int16.max)))
                row.glucose = NSDecimalNumber(value: (entry["mgdl"] as? NSNumber)?.intValue ?? 0)
                row.reason = entry["text"] as? String
                row.enacted = true
                row.received = true
                row.isUploadedToNS = false
            }
            try? context.save()
        }
    }

    private static func storeAdjustments(_ entries: [[String: Any]]) {
        let context = CoreDataStack.shared.newTaskContext()
        context.performAndWait {
            for entry in entries {
                let kind = entry["kind"] as? String ?? ""
                let date = Date(timeIntervalSince1970: (entry["date"] as? NSNumber)?.doubleValue ?? 0)
                guard date.timeIntervalSince1970 > 1 else { continue }
                if kind == "override" {
                    let name = entry["name"] as? String ?? "Override"
                    let existing = OverrideStored.fetchRequest()
                    existing.predicate = NSPredicate(format: "name == %@ AND date >= %@ AND date <= %@", name, date.addingTimeInterval(-120) as NSDate, date.addingTimeInterval(120) as NSDate)
                    if let found = try? context.fetch(existing), !found.isEmpty { continue }
                    // The preset's own flags (ISF, CR, both, SMB off, target, schedule) come with the
                    // log entry. An older watch build sent none; then they come from the saved
                    // preset of that name, so the phone records what actually ran.
                    let presetRequest = OverrideStored.fetchRequest()
                    presetRequest.predicate = NSPredicate(format: "isPreset == YES")
                    presetRequest.sortDescriptors = [NSSortDescriptor(key: "orderPosition", ascending: true)]
                    let preset = RheosPresetMeaning.best(
                        in: (try? context.fetch(presetRequest)) ?? [],
                        name: name,
                        key: { $0.name }
                    )
                    func flag(_ key: String, _ fallback: Bool?) -> Bool {
                        if let value = entry[key] as? Bool { return value }
                        if let value = entry[key] as? NSNumber { return value.boolValue }
                        return fallback ?? false
                    }
                    func value(_ key: String, _ fallback: NSDecimalNumber?) -> NSDecimalNumber? {
                        if let number = entry[key] as? NSNumber { return NSDecimalNumber(value: number.doubleValue) }
                        return fallback
                    }
                    let row = OverrideStored(context: context)
                    row.id = UUID().uuidString
                    row.name = name
                    row.date = date
                    row.percentage = (entry["percentage"] as? NSNumber)?.doubleValue ?? preset?.percentage ?? 100
                    row.duration = NSDecimalNumber(value: (entry["minutes"] as? NSNumber)?.doubleValue ?? 0)
                    row.indefinite = flag("indefinite", row.duration?.doubleValue == 0)
                    row.enabled = true
                    row.isPreset = false
                    row.isUploadedToNS = false
                    row.smbIsOff = flag("smbIsOff", preset?.smbIsOff)
                    row.isf = flag("isf", preset?.isf)
                    row.cr = flag("cr", preset?.cr)
                    row.isfAndCr = flag("isfAndCr", preset?.isfAndCr)
                    row.advancedSettings = flag("advancedSettings", preset?.advancedSettings)
                    row.smbIsScheduledOff = flag("smbIsScheduledOff", preset?.smbIsScheduledOff)
                    row.target = value("target", preset?.target)
                    row.smbMinutes = value("smbMinutes", preset?.smbMinutes)
                    row.uamMinutes = value("uamMinutes", preset?.uamMinutes)
                    row.start = value("start", preset?.start)
                    row.end = value("end", preset?.end)
                } else if kind == "overrideStop" {
                    let recent = OverrideStored.fetchRequest()
                    recent.predicate = NSPredicate(format: "isPreset == NO AND enabled == YES")
                    recent.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
                    recent.fetchLimit = 1
                    if let row = (try? context.fetch(recent))?.first {
                        row.enabled = false
                    }
                } else if kind == "tempTarget" {
                    let name = entry["name"] as? String ?? "Temp-Ziel"
                    let existing = TempTargetStored.fetchRequest()
                    existing.predicate = NSPredicate(format: "name == %@ AND date >= %@ AND date <= %@", name, date.addingTimeInterval(-120) as NSDate, date.addingTimeInterval(120) as NSDate)
                    if let found = try? context.fetch(existing), !found.isEmpty { continue }
                    let row = TempTargetStored(context: context)
                    row.id = UUID()
                    row.name = name
                    row.date = date
                    row.target = NSDecimalNumber(value: (entry["target"] as? NSNumber)?.doubleValue ?? 0)
                    row.duration = NSDecimalNumber(value: (entry["minutes"] as? NSNumber)?.doubleValue ?? 0)
                    row.halfBasalTarget = 160
                    row.enabled = true
                    row.isPreset = false
                    row.isUploadedToNS = false
                    row.enteredBy = "watch"
                } else if kind == "tempTargetStop" {
                    let row = TempTargetStored(context: context)
                    row.id = UUID()
                    row.name = "Cancel"
                    row.date = date
                    row.duration = 0
                    row.target = 0
                    row.enabled = true
                    row.isPreset = false
                    row.isUploadedToNS = false
                    row.enteredBy = "watch"
                }
            }
            try? context.save()
        }
    }

    private static func storeDeliveries(_ entries: [[String: Any]]) {
        let context = CoreDataStack.shared.newTaskContext()
        context.performAndWait {
            for entry in entries {
                let kind = entry["kind"] as? String ?? ""
                guard kind == "temp" || kind == "bolus" else { continue }
                let date = Date(timeIntervalSince1970: number(entry["date"]) ?? Date().timeIntervalSince1970)
                let units = number(entry["units"]) ?? 0
                let minutes = Int(number(entry["minutes"]) ?? 0)
                if kind == "bolus", units < 0.01 { continue }
                let sync = (entry["id"] as? String) ?? "handyfrei-\(Int(date.timeIntervalSince1970))-\(kind)"
                let request = PumpEventStored.fetchRequest()
                request.predicate = NSPredicate(format: "syncIdentifier == %@", sync)
                if let found = try? context.fetch(request), !found.isEmpty { continue }
                let windowStart = date.addingTimeInterval(-90)
                let windowEnd = date.addingTimeInterval(90)
                if kind == "temp" {
                    let near = PumpEventStored.fetchRequest()
                    near.predicate = NSPredicate(
                        format: "type == %@ AND timestamp >= %@ AND timestamp <= %@",
                        PumpEventStored.EventType.tempBasal.rawValue,
                        windowStart as NSDate,
                        windowEnd as NSDate
                    )
                    let sameRate = (try? context.fetch(near))?.contains { row in
                        abs((row.tempBasal?.rate?.doubleValue ?? -999) - units) < 0.051
                    } ?? false
                    if sameRate { continue }
                } else {
                    let near = PumpEventStored.fetchRequest()
                    near.predicate = NSPredicate(
                        format: "(type == %@ OR type == %@) AND timestamp >= %@ AND timestamp <= %@",
                        PumpEventStored.EventType.bolus.rawValue,
                        PumpEventStored.EventType.smb.rawValue,
                        windowStart as NSDate,
                        windowEnd as NSDate
                    )
                    let sameAmount = (try? context.fetch(near))?.contains { row in
                        abs((row.bolus?.amount?.doubleValue ?? -999) - units) < 0.051
                    } ?? false
                    if sameAmount { continue }
                }
                let row = PumpEventStored(context: context)
                row.id = UUID().uuidString
                row.timestamp = date
                row.syncIdentifier = sync
                row.isMutable = false
                row.isUploadedToNS = false
                row.isUploadedToHealth = false
                row.isUploadedToTidepool = false
                if kind == "bolus" {
                    let label = entry["label"] as? String ?? ""
                    let smb = (entry["smb"] as? Bool) == true
                        || (entry["smb"] as? NSNumber)?.boolValue == true
                        || label == "SMB"
                    row.type = smb ? PumpEventStored.EventType.smb.rawValue : PumpEventStored.EventType.bolus.rawValue
                    let bolus = BolusStored(context: context)
                    bolus.pumpEvent = row
                    bolus.amount = NSDecimalNumber(value: units)
                    bolus.programmedAmount = NSDecimalNumber(value: units)
                    bolus.isSMB = smb
                    bolus.isExternal = false
                } else {
                    row.type = PumpEventStored.EventType.tempBasal.rawValue
                    let temp = TempBasalStored(context: context)
                    temp.pumpEvent = row
                    temp.rate = NSDecimalNumber(value: units)
                    temp.duration = Int16(min(max(minutes, 0), Int(Int16.max)))
                    temp.startDate = date
                    temp.endDate = date.addingTimeInterval(TimeInterval(minutes * 60))
                    temp.tempType = TempType.absolute.rawValue
                    temp.isScheduledBasal = false
                }
            }
            try? context.save()
        }
    }

    private static func store(_ session: HandyFrei.Session) {
        UserDefaults.standard.set(session.note, forKey: statusKey)
    }

    private static weak var handedLibre: LibreLoopCGMManager?
    private static let handoffKey = "org.loopkit.LibreLoop.radioHandedToWatch"
    private static let heartbeatKey = "handyfrei.watchHeartbeat"
    private static let runningKey = "handyfrei.watchRunning"
    private static let unreachableSinceKey = "handyfrei.watchUnreachableSince"
    private static let awaitingKey = "handyfrei.awaitingWatchLog"
    /// A missing or stale heartbeat, and a watch that stays unreachable, both give the sensor back.
    private static let silenceLimit: TimeInterval = 15 * 60

    static var radioIsHandedOff: Bool {
        UserDefaults.standard.bool(forKey: handoffKey)
    }

    /// Stops the phone connecting. The sensor session, serial, and keychain item stay.
    /// The hand-off is stored, so a relaunch does not connect again while the watch is alive.
    private static func releaseLibreRadio(_ cgm: Any?) {
        guard let libre = cgm as? LibreLoopCGMManager else { return }
        handedLibre = libre
        libre.releaseRadioKeepingPairing()
        let now = Date().timeIntervalSince1970
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: handoffKey)
        defaults.set(now, forKey: heartbeatKey)
        defaults.set(true, forKey: runningKey)
        defaults.removeObject(forKey: unreachableSinceKey)
    }

    private static func resumeLibreRadio(_ cgm: Any? = nil) {
        let libre = (cgm as? LibreLoopCGMManager) ?? handedLibre
        libre?.resumeRadioAfterHandoff()
        handedLibre = nil
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: handoffKey)
        defaults.set(false, forKey: runningKey)
        defaults.removeObject(forKey: unreachableSinceKey)
    }

    /// Remembers the live manager after a relaunch, when the weak reference is gone.
    static func bindLibre(_ cgm: Any?) {
        if let libre = cgm as? LibreLoopCGMManager {
            handedLibre = libre
        }
    }

    /// Gives the sensor and the loop back when the watch is not actually running.
    /// A reachable watch that says Handy-frei is off, or whose heartbeat is older than 15 minutes, returns immediately.
    /// An unreachable watch returns only after 15 minutes with no heartbeat, so a phone relaunch does not steal a live session.
    static func noteWatch(reachable: Bool, running: Bool?, heartbeat: TimeInterval?, cgm: Any?) {
        bindLibre(cgm)
        guard radioIsHandedOff else { return }
        let now = Date().timeIntervalSince1970
        let defaults = UserDefaults.standard
        if let heartbeat, heartbeat > 0 {
            defaults.set(heartbeat, forKey: heartbeatKey)
        }
        if let running {
            defaults.set(running, forKey: runningKey)
        }
        let beat = defaults.double(forKey: heartbeatKey)
        let beatAge = beat > 0 ? now - beat : silenceLimit + 1
        if reachable {
            defaults.removeObject(forKey: unreachableSinceKey)
            let reportedOff = defaults.object(forKey: runningKey) != nil && !defaults.bool(forKey: runningKey)
            if reportedOff || beatAge > silenceLimit {
                reclaimRadio(cgm, reason: reportedOff
                    ? "Die Uhr meldet kein laufendes Handy-frei."
                    : "Kein Herzschlag von der Uhr seit 15 Minuten.")
            }
            return
        }
        if defaults.double(forKey: unreachableSinceKey) == 0 {
            defaults.set(now, forKey: unreachableSinceKey)
        }
        let away = now - defaults.double(forKey: unreachableSinceKey)
        if away > silenceLimit, beatAge > silenceLimit {
            reclaimRadio(cgm, reason: "Die Uhr ist seit 15 Minuten nicht erreichbar und ohne Herzschlag.")
        }
    }

    private static func reclaimRadio(_ cgm: Any?, reason: String) {
        guard radioIsHandedOff else { return }
        _ = stop(fingerprint: HandyFrei.Fingerprint(
            pumpPeripheralID: nil, pumpSerial: nil, sensorSerial: nil, sensorPeripheralID: nil
        ), cgm: cgm)
        var session = pending
        session?.note = reason + " Kein Insulin, bis das Protokoll der Uhr gespeichert ist."
        if let session {
            store(session)
        }
    }

    static var awaitingImport: Bool {
        UserDefaults.standard.bool(forKey: awaitingKey)
    }

    private static func setAwaitingImport(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: awaitingKey)
    }

    /// Queued, so it arrives after the watch has been out of range.
    private static func requestWatchLog() {
        guard WCSession.isSupported() else { return }
        let link = WCSession.default
        guard link.activationState == .activated else { return }
        let message = ["handyFreiSendLog": true]
        if link.isReachable {
            link.sendMessage(message, replyHandler: nil) { _ in
                link.transferUserInfo(message)
            }
        } else {
            link.transferUserInfo(message)
        }
    }

    private static func send(_ session: HandyFrei.Session, snapshot: HandyFrei.Snapshot?, kind: String) {
        guard WCSession.isSupported() else { return }
        let link = WCSession.default
        guard link.activationState == .activated else { return }
        var payload: [String: Any] = [
            "kind": kind,
            "note": session.note,
            "ownsRadio": session.watchOwnsRadio
        ]
        if let snapshot {
            payload["shadow"] = HandyFrei.shadowLine(glucose: snapshot.glucose, iob: snapshot.iob)
            if sendCopyFile(payload: payload, snapshot: snapshot.plist, kind: kind, link: link) { return }
            payload["snapshot"] = snapshot.plist
        }
        let message = ["handyFrei": payload]
        if link.isReachable {
            link.sendMessage(message, replyHandler: nil) { _ in
                link.transferUserInfo(message)
            }
        } else {
            link.transferUserInfo(message)
        }
    }

    /// The copy holds 24 h of pump history, glucose and carbs plus 10 days of TDD points, several
    /// hundred KB. A WatchConnectivity message or user-info transfer is meant for about 64 KB and
    /// fails above that (payloadTooLarge), so the copy goes as a file. An older copy of the same
    /// kind still waiting in the queue is replaced. Returns false if the file could not be written.
    static func sendCopyFile(payload: [String: Any], snapshot: [String: Any], kind: String, link: WCSession) -> Bool {
        var full = payload
        full["snapshot"] = snapshot
        guard let plist = try? PropertyListSerialization.data(
            fromPropertyList: ["handyFrei": full],
            format: .binary,
            options: 0
        ) else { return false }
        // The copy is mostly JSON text and shrinks several times with LZFSE, so the transfer is
        // faster and costs both batteries less.
        let compressed = try? (plist as NSData).compressed(using: .lzfse) as Data
        let data = compressed ?? plist
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HandyFreiCopies", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Copies older than a day have been delivered or replaced.
        let dayAgo = Date().addingTimeInterval(-24 * 3600)
        let old = (try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for url in old {
            let changed = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if changed < dayAgo { try? FileManager.default.removeItem(at: url) }
        }
        let url = folder.appendingPathComponent("copy-\(kind)-\(UUID().uuidString).plist")
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            return false
        }
        for transfer in link.outstandingFileTransfers where (transfer.file.metadata?["handyFreiCopy"] as? String) == kind {
            transfer.cancel()
        }
        var metadata: [String: Any] = ["handyFreiCopy": kind]
        if compressed != nil { metadata["compression"] = "lzfse" }
        link.transferFile(url, metadata: metadata)
        return true
    }
}

/// Reads the Libre session item. It never deletes it.
enum HandyFreiKeyCopy {
    static let service = "org.loopkit.LibreLoop.sessionKeys"

    struct Keys {
        var kEnc: Data
        var ivEnc: Data
        var phase5: Data?
        var receiverID: UInt32?
    }

    static func read(serial: String) -> Keys? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: serial,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return parse(data)
    }

    static func parse(_ data: Data) -> Keys? {
        if data.count >= 45, data.first == 0x03 || data.first == 0x04 {
            let receiver = UInt32(data[41])
                | (UInt32(data[42]) << 8)
                | (UInt32(data[43]) << 16)
                | (UInt32(data[44]) << 24)
            return Keys(
                kEnc: data.subdata(in: 1 ..< 17),
                ivEnc: data.subdata(in: 17 ..< 25),
                phase5: data.subdata(in: 25 ..< 41),
                receiverID: receiver
            )
        }
        if data.count == 41, data.first == 0x02 {
            return Keys(
                kEnc: data.subdata(in: 1 ..< 17),
                ivEnc: data.subdata(in: 17 ..< 25),
                phase5: data.subdata(in: 25 ..< 41),
                receiverID: nil
            )
        }
        return nil
    }
}

final class HandyFreiBluetoothWatch: NSObject, CBCentralManagerDelegate {
    static let shared = HandyFreiBluetoothWatch()
    private var central: CBCentralManager?

    func start() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: nil, options: [
                CBCentralManagerOptionShowPowerAlertKey: false
            ])
        }
    }

    var isPoweredOff: Bool { central?.state == .poweredOff }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOff {
            HandyFreiPhone.bluetoothIsOff()
        }
    }
}
