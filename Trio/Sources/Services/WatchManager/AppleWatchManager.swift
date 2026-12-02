import Combine
import CoreData
import Foundation
import Swinject
import UIKit
import WatchConnectivity

/// Protocol defining the base functionality for Watch communication
protocol WatchManager {
    func setupWatchState() async -> WatchState
}

/// Main implementation of the Watch communication manager
/// Handles bidirectional communication between iPhone and Apple Watch
final class BaseWatchManager: NSObject, WCSessionDelegate, Injectable, WatchManager {
    private var session: WCSession?

    @Injected() var broadcaster: Broadcaster!
    @Injected() private var apsManager: APSManager!
    @Injected() private var settingsManager: SettingsManager!
    @Injected() private var fileStorage: FileStorage!
    @Injected() private var glucoseStorage: GlucoseStorage!
    @Injected() private var determinationStorage: DeterminationStorage!
    @Injected() private var overrideStorage: OverrideStorage!
    @Injected() private var tempTargetStorage: TempTargetsStorage!
    @Injected() private var adjustmentManager: AdjustmentManager!
    @Injected() private var bolusCalculationManager: BolusCalculationManager!
    @Injected() private var iobService: IOBService!
    @Injected() private var notificationsManager: UserNotificationsManager!
    @Injected() private var rheosCoordinator: RheosCoordinator!
    @Injected() private var deviceDataManager: DeviceDataManager!
    @Injected() private var fetchGlucoseManager: FetchGlucoseManager!
    @Injected() private var carbsStorage: CarbsStorage!

    private var units: GlucoseUnits = .mgdL
    private var glucoseColorScheme: GlucoseColorScheme = .staticColor
    private var lowGlucose: Decimal = 70.0
    private var highGlucose: Decimal = 180.0
    private var currentGlucoseTarget: Decimal = 100.0
    private var activeBolusAmount: Double = 0.0
    private var watchHandoffTimer: Timer?

    // Queue for handling Core Data change notifications
    private let queue = DispatchQueue(label: "BaseWatchManagerManager.queue", qos: .utility)
    private var coreDataPublisher: AnyPublisher<Set<NSManagedObjectID>, Never>?
    private var subscriptions = Set<AnyCancellable>()

    typealias PumpEvent = PumpEventStored.EventType

    let viewContext = CoreDataStack.shared.persistentContainer.viewContext

    init(resolver: Resolver) {
        super.init()
        injectServices(resolver)
        setupWatchSession()

        units = settingsManager.settings.units
        glucoseColorScheme = settingsManager.settings.glucoseColorScheme
        lowGlucose = settingsManager.settings.low
        highGlucose = settingsManager.settings.high
        Task {
            currentGlucoseTarget = await getCurrentGlucoseTarget() ?? Decimal(100)
        }
        broadcaster.register(SettingsObserver.self, observer: self)
        broadcaster.register(PumpSettingsObserver.self, observer: self)

        // Observer for OrefDetermination and adjustments
        coreDataPublisher =
            CoreDataStack.shared.entityChangePublisher
                .receive(on: queue)
                .share()
                .eraseToAnyPublisher()

        // Observer for glucose and manual glucose
        glucoseStorage.updatePublisher
            .receive(on: DispatchQueue.global(qos: .background))
            .sink { [weak self] _ in
                guard let self = self else { return }
                // Skip if no watch is paired or app not installed
                guard let session = self.session, session.isPaired, session.isReachable,
                      session.isWatchAppInstalled else { return }
                Task {
                    let state = await self.setupWatchState()
                    await self.sendDataToWatch(state)
                }
            }
            .store(in: &subscriptions)

        iobService.iobPublisher
            .receive(on: DispatchQueue.global(qos: .background))
            .sink { [weak self] _ in
                guard let self = self else { return }
                Task {
                    let state = await self.setupWatchState()
                    await self.sendDataToWatch(state)
                }
            }
            .store(in: &subscriptions)

        // Libre 3 reads every minute but only about one value in five is stored, so the store
        // publisher above alone leaves the watch bubble up to 4.5 minutes behind the phone's.
        // Push the live sample too. Only while the watch app is reachable, so no backlog of
        // background transfers builds up. Display only; the loop cadence is unchanged.
        fetchGlucoseManager.latestLiveGlucose
            .compactMap { $0?.dateString }
            .removeDuplicates()
            .throttle(for: .seconds(50), scheduler: DispatchQueue.global(qos: .background), latest: true)
            .sink { [weak self] _ in
                guard let self = self,
                      let session = self.session, session.isPaired, session.isReachable,
                      session.isWatchAppInstalled else { return }
                Task {
                    let state = await self.setupWatchState()
                    await self.sendDataToWatch(state)
                }
            }
            .store(in: &subscriptions)

        registerHandlers()
    }

    private func registerHandlers() {
        coreDataPublisher?.filteredByEntityName("OrefDetermination").sink { [weak self] _ in
            guard let self = self else { return }
            // Skip if no watch is paired or app not installed
            guard let session = self.session, session.isPaired, session.isReachable, session.isWatchAppInstalled else { return }
            Task {
                let state = await self.setupWatchState()
                await self.sendDataToWatch(state)
            }
        }.store(in: &subscriptions)

        // Due to the Batch insert this only is used for observing Deletion of Glucose entries
        coreDataPublisher?.filteredByEntityName("GlucoseStored").sink { [weak self] _ in
            guard let self = self else { return }
            // Skip if no watch is paired or app not installed
            guard let session = self.session, session.isPaired, session.isReachable, session.isWatchAppInstalled else { return }
            Task {
                let state = await self.setupWatchState()
                await self.sendDataToWatch(state)
            }
        }.store(in: &subscriptions)

        coreDataPublisher?.filteredByEntityName("PumpEventStored").sink { [weak self] _ in
            guard let self = self else { return }
            Task {
                await self.getActiveBolusAmount()
            }
        }.store(in: &subscriptions)

        coreDataPublisher?.filteredByEntityName("OverrideStored").sink { [weak self] _ in
            guard let self = self else { return }
            // Skip if no watch is paired or app not installed
            guard let session = self.session, session.isPaired, session.isReachable, session.isWatchAppInstalled else { return }
            Task {
                let state = await self.setupWatchState()
                await self.sendDataToWatch(state)
            }
        }.store(in: &subscriptions)

        coreDataPublisher?.filteredByEntityName("TempTargetStored").sink { [weak self] _ in
            guard let self = self else { return }
            // Skip if no watch is paired or app not installed
            guard let session = self.session, session.isPaired, session.isReachable, session.isWatchAppInstalled else { return }
            Task {
                let state = await self.setupWatchState()
                await self.sendDataToWatch(state)
            }
        }.store(in: &subscriptions)
    }

    /// Sets up the WatchConnectivity session if the device supports it
    private func setupWatchSession() {
        if WCSession.isSupported() {
            let session = WCSession.default
            session.delegate = self
            session.activate()
            self.session = session
            HandyFreiPhone.bindLibre(self.fetchGlucoseManager.cgmManager)
            DispatchQueue.main.async { [weak self] in
                self?.watchHandoffTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                    self?.checkHandyFreiHandoff()
                }
            }

            debug(.watchManager, "📱 Phone session setup - isPaired: \(session.isPaired)")
        } else {
            debug(.watchManager, "📱 WCSession is not supported on this device")
        }
    }

    /// Attempts to reestablish the Watch connection if it becomes unreachable
    private func retryConnection() {
        guard let session = session else { return }

        if !session.isReachable {
            debug(.watchManager, "📱 Attempting to reactivate session...")
            session.activate()
        }
    }

    /// Prepares the current state data to be sent to the Watch
    /// - Returns: WatchState containing current glucose readings and trends and determination infos for displaying cob and iob in the view
    func setupWatchState() async -> WatchState {
        // Check if a watch is paired and reachable before doing expensive calculations
        guard let session = session, session.isPaired, session.isReachable, session.isWatchAppInstalled else {
            debug(.watchManager, "⌚️❌ Skipping setupWatchState - No Watch is paired or app not installed")
            return WatchState(date: Date())
        }

        // Skip if watch session is not activated
        guard session.activationState == .activated else {
            debug(.watchManager, "⌚️❌ Skipping setupWatchState - Watch session not activated")
            return WatchState(date: Date())
        }
        do {
            let context = CoreDataStack.shared.newTaskContext()
            context.name = "setupWatchState"

            // Get NSManagedObjectIDs
            let glucoseIds = try await fetchGlucose()
            let determinationIds = try await determinationStorage.fetchLastDeterminationObjectID(
                predicate: NSPredicate.predicateFor30MinAgoForDetermination
            )
            let overridePresetIds = try await overrideStorage.fetchForOverridePresets()
            let tempTargetPresetIds = try await tempTargetStorage.fetchForTempTargetPresets()

            // Get NSManagedObjects
            let glucoseObjects: [GlucoseStored] = try await CoreDataStack.shared
                .getNSManagedObject(with: glucoseIds, context: context)
            let determinationObjects: [OrefDetermination] = try await CoreDataStack.shared
                .getNSManagedObject(with: determinationIds, context: context)
            let overridePresetObjects: [OverrideStored] = try await CoreDataStack.shared
                .getNSManagedObject(with: overridePresetIds, context: context)
            let tempTargetPresetObjects: [TempTargetStored] = try await CoreDataStack.shared
                .getNSManagedObject(with: tempTargetPresetIds, context: context)
            // Libre 3 reads every minute but Core Data keeps about one value in five. The phone's
            // bubble already shows this live sample; the watch bubble gets the same one. Display only.
            let liveGlucose = fetchGlucoseManager.latestLiveGlucose.value

            return await context.perform {
                var watchState = WatchState(date: Date())

                // Set lastLoopDate
                let lastLoopMinutes = Int((Date().timeIntervalSince(self.apsManager.lastLoopDate) - 30) / 60) + 1
                if lastLoopMinutes > 1440 {
                    watchState.lastLoopTime = "--"
                } else {
                    watchState.lastLoopTime = "\(lastLoopMinutes) min"
                }

                // Set IOB and COB from latest determination
                let iob = self.iobService.currentIOB ?? 0
                watchState.iob = Formatter.decimalFormatterWithTwoFractionDigits.string(from: iob as NSNumber)

                if let latestDetermination = determinationObjects.first {
                    let cob = NSNumber(value: latestDetermination.cob)
                    watchState.cob = Formatter.integerFormatter.string(from: cob)
                }

                // Set override presets with their enabled status
                watchState.overridePresets = overridePresetObjects.map { override in
                    OverridePresetWatch(
                        name: override.name ?? "",
                        isEnabled: override.enabled
                    )
                }

                guard let latestGlucose = glucoseObjects.first else {
                    return watchState
                }

                // Newest reading by sensor time: the live sample when it is newer than the stored one.
                let storedDate = latestGlucose.date ?? .distantPast
                let live: (date: Date, mgdl: Int, direction: String?)? = {
                    guard let reading = liveGlucose,
                          let mgdl = reading.glucose ?? reading.sgv, mgdl > 0,
                          reading.dateString > storedDate,
                          reading.dateString <= Date().addingTimeInterval(60),
                          Date().timeIntervalSince(reading.dateString) < 15 * 60
                    else { return nil }
                    return (date: reading.dateString, mgdl: mgdl, direction: reading.direction?.rawValue)
                }()
                let bubbleMgdl = live?.mgdl ?? Int(latestGlucose.glucose)

                // Assign currentGlucose and its color
                /// Set current glucose with proper formatting
                if self.units == .mgdL {
                    watchState.currentGlucose = "\(bubbleMgdl)"
                } else {
                    watchState.currentGlucose = "\(Decimal(bubbleMgdl).formattedAsMmolL)"
                }

                /// Calculate latest color
                let hardCodedLow = Decimal(55)
                let hardCodedHigh = Decimal(220)
                let isDynamicColorScheme = self.glucoseColorScheme == .dynamicColor

                let highGlucoseValue = isDynamicColorScheme ? hardCodedHigh : self.highGlucose
                let lowGlucoseValue = isDynamicColorScheme ? hardCodedLow : self.lowGlucose
                let highGlucoseColorValue = highGlucoseValue
                let lowGlucoseColorValue = lowGlucoseValue
                let targetGlucose = self.currentGlucoseTarget

                let currentGlucoseColor = Trio.getDynamicGlucoseColor(
                    glucoseValue: Decimal(bubbleMgdl),
                    highGlucoseColorValue: highGlucoseColorValue,
                    lowGlucoseColorValue: lowGlucoseColorValue,
                    targetGlucose: targetGlucose,
                    glucoseColorScheme: self.glucoseColorScheme
                )

                if Decimal(bubbleMgdl) <= self.lowGlucose || Decimal(bubbleMgdl) >= self.highGlucose {
                    watchState.currentGlucoseColorString = currentGlucoseColor.toHexString()
                } else {
                    watchState.currentGlucoseColorString = "#ffffff" // white when in range; colored when out of range
                }

                // Map glucose values
                watchState.glucoseValues = glucoseObjects.compactMap { glucose in
                    let glucoseValue = self.units == .mgdL
                        ? Double(glucose.glucose)
                        : Double(truncating: Decimal(glucose.glucose).asMmolL as NSNumber)

                    let glucoseColor = Trio.getDynamicGlucoseColor(
                        glucoseValue: Decimal(glucose.glucose),
                        highGlucoseColorValue: highGlucoseColorValue,
                        lowGlucoseColorValue: lowGlucoseColorValue,
                        targetGlucose: targetGlucose,
                        glucoseColorScheme: self.glucoseColorScheme
                    )

                    return WatchGlucoseObject(
                        date: glucose.date ?? Date(),
                        glucose: glucoseValue,
                        color: glucoseColor.toHexString()
                    )
                }
                .sorted { $0.date < $1.date }
                if let live {
                    watchState.glucoseValues.append(WatchGlucoseObject(
                        date: live.date,
                        glucose: self.units == .mgdL
                            ? Double(live.mgdl)
                            : Double(truncating: Decimal(live.mgdl).asMmolL as NSNumber),
                        color: currentGlucoseColor.toHexString()
                    ))
                }

                // Set axis domain: min and max Y-axis values
                // Apply unit parsing conditionally, if user uses mmol/L
                let maxGlucoseValue = Decimal(glucoseObjects.map { Int($0.glucose) }.max() ?? 200)
                var maxYValue = Decimal(200)

                if maxGlucoseValue > maxYValue, maxGlucoseValue <= 225 {
                    maxYValue = Decimal(250)
                } else if maxGlucoseValue > 225, maxGlucoseValue <= 275 {
                    maxYValue = Decimal(300)
                } else if maxGlucoseValue > 275, maxGlucoseValue <= 325 {
                    maxYValue = Decimal(350)
                } else if maxGlucoseValue > 325 {
                    maxYValue = Decimal(400)
                }

                if self.units == .mmolL {
                    maxYValue = Double(truncating: maxYValue as NSNumber).asMmolL
                }
                watchState.maxYAxisValue = maxYValue

                if self.units == .mmolL {
                    let minYValue = Double(truncating: watchState.minYAxisValue as NSNumber).asMmolL
                    watchState.minYAxisValue = minYValue
                }

                // Convert direction to trend string
                watchState.trend = live?.direction ?? latestGlucose.direction

                // Calculate delta if we have at least 2 readings. A newer live sample counts as the
                // newest one, the same pair the phone's bubble uses.
                if live != nil || glucoseObjects.count >= 2 {
                    var glucoseLast = Decimal(bubbleMgdl)
                    var glucoseSecondLast = Decimal(glucoseObjects[live != nil ? 0 : 1].glucose)
                    if self.units == .mmolL {
                        glucoseLast = glucoseLast.asMmolL
                        glucoseSecondLast = glucoseSecondLast.asMmolL
                    }

                    let deltaValue = glucoseLast - glucoseSecondLast
                    let formattedDelta = Formatter.glucoseFormatter(for: self.units)
                        .string(from: deltaValue as NSNumber) ?? "0"
                    watchState.delta = deltaValue < 0 ? "\(formattedDelta)" : "+\(formattedDelta)"
                }

                // Set temp target presets with their enabled status
                watchState.tempTargetPresets = tempTargetPresetObjects.map { tempTarget in
                    TempTargetPresetWatch(
                        name: tempTarget.name ?? "",
                        isEnabled: tempTarget.enabled
                    )
                }

                // Set units
                watchState.units = self.units

                // Add limits and pump specific dosing increment settings values
                watchState.maxBolus = self.settingsManager.pumpSettings.maxBolus
                watchState.maxCarbs = self.settingsManager.settings.maxCarbs
                watchState.maxFat = self.settingsManager.settings.maxFat
                watchState.maxProtein = self.settingsManager.settings.maxProtein
                watchState.bolusIncrement = self.settingsManager.preferences.bolusIncrement
                watchState.confirmBolusFaster = self.settingsManager.settings.confirmBolusFaster

                watchState.showForecast = self.settingsManager.settings.showForecastWatch
                watchState.isForecastCone = self.settingsManager.settings.forecastDisplayType == .cone

                // Forecast data comes from OrefDetermination's `forecasts` CoreData
                // relationship (Set<Forecast>), NOT a `.predictions` property.
                if let latestDetermination = determinationObjects.first,
                   let forecastsSet = latestDetermination.forecasts,
                   !forecastsSet.isEmpty
                {
                    let anchorDate = latestDetermination.deliverAt ?? latestDetermination.timestamp ?? Date()
                    watchState.forecastStartDate = anchorDate

                    // Rebuild a [type: [Int]] dictionary from the CoreData relationship.
                    // Strictly cap to 24 points (2 hours of 5-minute forecasts)
                    var rawPredictions: [String: [Int]] = [:]
                    for forecast in forecastsSet {
                        guard let type = forecast.type else { continue }
                        let values = Array(forecast.forecastValuesArray.map { Int($0.value) }.prefix(24))
                        guard !values.isEmpty else { continue }
                        rawPredictions[type] = values
                    }

                    func convert(_ values: [Int]?) -> [Double] {
                        guard let values = values else { return [] }
                        return values.map { raw in
                            self.units == .mgdL ? Double(raw) : Double(truncating: Decimal(raw).asMmolL as NSNumber)
                        }
                    }

                    if watchState.isForecastCone {
                        let allSeries: [[Int]] = [
                            rawPredictions["iob"],
                            rawPredictions["zt"],
                            rawPredictions["cob"],
                            rawPredictions["uam"]
                        ].compactMap { $0 }

                        // Change .max() to .min() so the shortest prediction line cuts off the cone
                        let count = allSeries.map(\.count).min() ?? 0

                        var coneMin: [Double] = []
                        var coneMax: [Double] = []
                        for i in 0 ..< count {
                            let valuesAtIndex = allSeries.compactMap { $0.indices.contains(i) ? $0[i] : nil }
                            guard let minRaw = valuesAtIndex.min(), let maxRaw = valuesAtIndex.max() else { continue }
                            coneMin.append(convert([minRaw])[0])
                            coneMax.append(convert([maxRaw])[0])
                        }
                        watchState.forecastConeMin = coneMin
                        watchState.forecastConeMax = coneMax
                        watchState.forecastLines = [:]
                    } else {
                        var lines: [String: [Double]] = [:]
                        if let iob = rawPredictions["iob"] { lines["iob"] = convert(iob) }
                        if let cob = rawPredictions["cob"] { lines["cob"] = convert(cob) }
                        if let uam = rawPredictions["uam"] { lines["uam"] = convert(uam) }
                        if let zt = rawPredictions["zt"] { lines["zt"] = convert(zt) }
                        watchState.forecastLines = lines
                        watchState.forecastConeMin = []
                        watchState.forecastConeMax = []
                    }
                } else {
                    watchState.forecastStartDate = nil
                    watchState.forecastConeMin = []
                    watchState.forecastConeMax = []
                    watchState.forecastLines = [:]
                }

                debug(
                    .watchManager,

                    "📱 Setup WatchState - currentGlucose: \(watchState.currentGlucose ?? "nil"), trend: \(watchState.trend ?? "nil"), delta: \(watchState.delta ?? "nil"), values: \(watchState.glucoseValues.count)"
                )

                return watchState
            }
        } catch {
            debug(
                .watchManager,
                "\(DebuggingIdentifiers.failed) Error setting up watch state: \(error)"
            )
            // Return empty state in case of error
            return WatchState(date: Date())
        }
    }

    /// Fetches recent glucose readings from CoreData
    /// - Returns: Array of NSManagedObjectIDs for glucose readings
    private func fetchGlucose() async throws -> [NSManagedObjectID] {
        let context = CoreDataStack.shared.newTaskContext()
        context.name = "fetchGlucose"
        let results = try await CoreDataStack.shared.fetchEntitiesAsync(
            ofType: GlucoseStored.self,
            onContext: context,
            predicate: NSPredicate.glucose,
            key: "date",
            ascending: false
        )

        return try await context.perform {
            guard let fetchedResults = results as? [GlucoseStored] else {
                throw CoreDataError.fetchError(function: #function, file: #file)
            }

            return fetchedResults.map(\.objectID)
        }
    }

    /// Fetches last pump event that is a non-external bolus from CoreData
    /// - Returns: NSManagedObjectIDs for last bolus
    func fetchLastBolus() async throws -> NSManagedObjectID? {
        let context = CoreDataStack.shared.newTaskContext()
        context.name = "fetchLastBolus"
        let results = try await CoreDataStack.shared.fetchEntitiesAsync(
            ofType: PumpEventStored.self,
            onContext: context,
            predicate: NSPredicate.lastPumpBolus,
            key: "timestamp",
            ascending: false,
            fetchLimit: 1,
            relationshipKeyPathsForPrefetching: ["bolus"]
        )

        return try await context.perform {
            guard let fetchedResults = results as? [PumpEventStored] else {
                throw CoreDataError.fetchError(function: #function, file: #file)
            }

            return fetchedResults.map(\.objectID).first
        }
    }

    /// Gets the active bolus amount by fetching last (active) bolus.
    @MainActor func getActiveBolusAmount() async {
        do {
            if let lastBolusObjectId = try await fetchLastBolus() {
                let lastBolusObject: [PumpEventStored] = try await CoreDataStack.shared
                    .getNSManagedObject(with: [lastBolusObjectId], context: viewContext)

                activeBolusAmount = lastBolusObject.first?.bolus?.amount?.doubleValue ?? 0.0
            }
        } catch {
            debug(
                .default,
                "\(DebuggingIdentifiers.failed) Error getting active bolus amount: \(error)"
            )
        }
    }

    // MARK: - Send to Watch

    func watchStateToDictionary(from state: WatchState) -> [String: Any] {
        var dictionary: [String: Any] = [
            WatchMessageKeys.date: state.date.timeIntervalSince1970,
            WatchMessageKeys.currentGlucose: state.currentGlucose ?? "--",
            WatchMessageKeys.currentGlucoseColorString: state.currentGlucoseColorString ?? "#ffffff",
            WatchMessageKeys.trend: state.trend ?? "",
            WatchMessageKeys.delta: state.delta ?? "",
            WatchMessageKeys.iob: state.iob ?? "",
            WatchMessageKeys.cob: state.cob ?? "",
            WatchMessageKeys.insulinHistory: recentInsulinRows(),
            WatchMessageKeys.mealHistory: recentMealRows(),
            WatchMessageKeys.lastLoopTime: state.lastLoopTime ?? "",
            WatchMessageKeys.glucoseValues: state.glucoseValues.map { value in
                [
                    "glucose": value.glucose,
                    "date": value.date.timeIntervalSince1970,
                    "color": value.color
                ]
            },
            WatchMessageKeys.minYAxisValue: state.minYAxisValue,
            WatchMessageKeys.maxYAxisValue: state.maxYAxisValue,
            WatchMessageKeys.overridePresets: state.overridePresets.map { preset in
                [
                    "name": preset.name,
                    "isEnabled": preset.isEnabled
                ]
            },
            WatchMessageKeys.tempTargetPresets: state.tempTargetPresets.map { preset in
                [
                    "name": preset.name,
                    "isEnabled": preset.isEnabled
                ]
            },
            WatchMessageKeys.mealPresets: HandyFreiPhone.mealPresets().map { preset in
                [
                    "id": preset.id,
                    "name": preset.name,
                    "carbs": preset.carbs,
                    "fat": preset.fat,
                    "protein": preset.protein
                ]
            },
            WatchMessageKeys.maxBolus: state.maxBolus,
            WatchMessageKeys.maxCarbs: state.maxCarbs,
            WatchMessageKeys.maxFat: state.maxFat,
            WatchMessageKeys.maxProtein: state.maxProtein,
            WatchMessageKeys.bolusIncrement: state.bolusIncrement,
            WatchMessageKeys.confirmBolusFaster: state.confirmBolusFaster,
            "fattyMeals": self.settingsManager.settings.fattyMeals,
            "fattyMealFactor": self.settingsManager.settings.fattyMealFactor,
            "sweetMeals": self.settingsManager.settings.sweetMeals,
            "sweetMealFactor": self.settingsManager.settings.sweetMealFactor,
            "bolusFraction": self.settingsManager.settings.overrideFactor,
            WatchMessageKeys.units: state.units.rawValue,
            WatchMessageKeys.showForecastWatch: state.showForecast,
            WatchMessageKeys.isForecastCone: state.isForecastCone
        ]

        let rheos = rheosCoordinator.watchSnapshot()
        dictionary[WatchMessageKeys.rheosMode] = rheos.mode
        dictionary[WatchMessageKeys.rheosChatReply] = rheos.chatReply
        if let recovery = rheos.recovery {
            dictionary[WatchMessageKeys.rheosRecovery] = recovery.payload
        }
        dictionary[WatchMessageKeys.rheosSuggestions] = rheos.suggestions.map { line in
            [
                "id": line.id,
                "kind": line.kind,
                "title": line.title,
                "note": line.note
            ]
        }

        var forecastData: [String: Any] = [
            WatchMessageKeys.forecastConeMin: state.forecastConeMin,
            WatchMessageKeys.forecastConeMax: state.forecastConeMax,
            WatchMessageKeys.forecastLines: state.forecastLines
        ]

        if let start = state.forecastStartDate?.timeIntervalSince1970 {
            forecastData[WatchMessageKeys.forecastStartDate] = start
        }

        dictionary[WatchMessageKeys.forecastData] = forecastData
        return dictionary
    }

    /// Last day of pump events for the watch insulin list. This does not change dosing.
    private func recentInsulinRows() -> [[String: Any]] {
        let context = CoreDataStack.shared.newTaskContext()
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        var rows: [(date: Date, row: [String: Any])] = []
        context.performAndWait {
            let request = PumpEventStored.fetchRequest()
            request.predicate = NSPredicate(format: "timestamp >= %@", cutoff as NSDate)
            let events = (try? context.fetch(request)) ?? []
            for event in events {
                guard let date = event.timestamp, let type = event.type else { continue }
                let id = event.id ?? "\(date.timeIntervalSince1970)-\(type)"
                switch type {
                case "Bolus", "SMB":
                    let units = event.bolus?.amount?.doubleValue ?? 0
                    guard units >= 0.01 else { continue }
                    let smb = type == "SMB" || event.bolus?.isSMB == true
                    rows.append((date, [
                        "id": id, "date": date.timeIntervalSince1970,
                        "title": smb ? "SMB" : "Bolus",
                        "detail": String(format: "%.2f U", units),
                        "isFPU": false
                    ]))
                case "TempBasal":
                    if event.tempBasal?.isScheduledBasal == true { continue }
                    let rate = event.tempBasal?.rate?.doubleValue ?? 0
                    let minutes = Int(event.tempBasal?.duration ?? 0)
                    rows.append((date, [
                        "id": id, "date": date.timeIntervalSince1970,
                        "title": "Temp",
                        "detail": String(format: "%.2f U/h · %d min", rate, minutes),
                        "isFPU": false
                    ]))
                case "PumpSuspend":
                    rows.append((date, [
                        "id": id, "date": date.timeIntervalSince1970,
                        "title": "Stopp", "detail": "Basal aus", "isFPU": false
                    ]))
                case "PumpResume":
                    rows.append((date, [
                        "id": id, "date": date.timeIntervalSince1970,
                        "title": "Weiter", "detail": "Basal an", "isFPU": false
                    ]))
                default:
                    continue
                }
            }
        }
        return rows.sorted { $0.date > $1.date }.prefix(60).map(\.row)
    }

    /// Last day of meals, including delayed fat-protein rows that are still in the future.
    private func recentMealRows() -> [[String: Any]] {
        let context = CoreDataStack.shared.newTaskContext()
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        var rows: [(date: Date, row: [String: Any])] = []
        context.performAndWait {
            let request = CarbEntryStored.fetchRequest()
            request.predicate = NSPredicate(format: "date >= %@", cutoff as NSDate)
            let entries = (try? context.fetch(request)) ?? []
            for entry in entries {
                guard let date = entry.date else { continue }
                let id = entry.id?.uuidString ?? "\(date.timeIntervalSince1970)"
                if entry.isFPU {
                    rows.append((date, [
                        "id": id, "date": date.timeIntervalSince1970,
                        "title": "FPU",
                        "detail": String(format: "%.0f g KH, verzögert", entry.carbs),
                        "isFPU": true
                    ]))
                } else if entry.carbs > 0 || entry.fat > 0 || entry.protein > 0 {
                    rows.append((date, [
                        "id": id, "date": date.timeIntervalSince1970,
                        "title": "Mahlzeit",
                        "detail": String(format: "%.0f g KH · %.0f g Fett · %.0f g Eiweiß", entry.carbs, entry.fat, entry.protein),
                        "isFPU": false
                    ]))
                }
            }
        }
        return rows.sorted { $0.date > $1.date }.prefix(60).map(\.row)
    }

    /// Sends the state of type WatchState to the connected Watch
    /// - Parameter state: Current WatchState containing glucose data to be sent
    @MainActor func sendDataToWatch(_ state: WatchState) async {
        guard let session = session else { return }

        guard session.isPaired else {
            debug(.watchManager, "⌚️❌ No Watch is paired")
            return
        }

        guard session.isWatchAppInstalled else {
            debug(.watchManager, "⌚️❌ Trio Watch app is")
            return
        }

        guard session.activationState == .activated else {
            let activationStateString = "\(session.activationState)"
            debug(.watchManager, "⌚️ Watch session activationState = \(activationStateString). Reactivating...")
            session.activate()
            return
        }

        // Stamp the snapshot with send time. Each push gets a strictly newer
        // `date` than the previous one, which is what the watch's monotonicity
        // dedup relies on — including watch-requested re-pushes when no CGM
        // tick has bumped the build-time date.
        var state = state
        state.date = Date()

        let message: [String: Any] = watchStateToDictionary(from: state)

        // if session is reachable, it means watch App is in the foreground -> send watchState as message
        // if session is not reachable, it means it's in background -> send watchState as userInfo
        if session.isReachable {
            session.sendMessage([WatchMessageKeys.watchState: message], replyHandler: nil) { error in
                debug(.watchManager, "❌ Error sending watch state: \(error)")
            }
        } else {
            session.transferUserInfo([WatchMessageKeys.watchState: message])
            debug(.watchManager, "📤 Transferred new WatchState snapshot via userInfo")
        }
        WatchStateSnapshot.saveLatestDateToDisk(state.date)
    }

    func sendAcknowledgment(toWatch success: Bool, message: String = "", ackCode: AcknowledgmentCode) {
        guard let session = session, session.isReachable else {
            debug(.watchManager, "⌚️ Watch not reachable for acknowledgment")
            return
        }

        let ackMessage: [String: Any] = [
            WatchMessageKeys.acknowledged: success,
            WatchMessageKeys.message: message,
            WatchMessageKeys.ackCode: ackCode.rawValue
        ]

        session.sendMessage(ackMessage, replyHandler: nil) { error in
            debug(.watchManager, "❌ Error sending acknowledgment: \(error)")
        }
    }

    // MARK: - WCSessionDelegate

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        if let error = error {
            debug(.watchManager, "📱 Phone session activation failed: \(error)")
            return
        }

        debug(.watchManager, "📱 Phone session activated with state: \(activationState.rawValue)")
        debug(.watchManager, "📱 Phone isReachable after activation: \(session.isReachable)")

        // Try to send initial data after activation
        Task {
            let state = await self.setupWatchState()
            await self.sendDataToWatch(state)
        }
    }

    func session(_: WCSession, didReceiveMessage message: [String: Any]) {
        // Handle logs first - doesn't need self, so it can run even during teardown
        if let logs = message["watchLogs"] as? String {
            SimpleLogReporter.appendToWatchLog(logs)
        }

        if message["handyFreiHeartbeat"] != nil || message["handyFreiRunning"] != nil {
            Task { @MainActor [weak self] in
                self?.recordHandyFreiWatch(message, reachable: true)
            }
            if message["handyFreiPhoneOff"] == nil, message["handyFreiActivate"] == nil, message["handyFreiLog"] == nil {
                return
            }
        }
        if message["handyFreiPhoneOff"] as? Bool == true {
            Task { @MainActor in
                HandyFreiPhone.watchSaysPhoneIsOff()
            }
            return
        }
        if message["handyFreiActivate"] as? Bool == true {
            Task { @MainActor [weak self] in
                guard let self else { return }
                HandyFreiPhone.activateFromWatch(
                    pump: self.deviceDataManager.pumpManager,
                    cgm: self.fetchGlucoseManager.cgmManager,
                    storage: self.fileStorage
                )
            }
            return
        }
        if message["handyFreiLog"] != nil {
            Task { @MainActor [weak self] in
                self?.importHandyFreiLog(message)
            }
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }

            if let requestWatchUpdate = message[WatchMessageKeys.requestWatchUpdate] as? String,
               requestWatchUpdate == WatchMessageKeys.watchState
            {
                debug(.watchManager, "📱 Watch requested watch state data update.")
                // Skip if no watch is paired or app not installed
                guard let session = self.session, session.isPaired, session.isReachable,
                      session.isWatchAppInstalled else { return }
                Task {
                    let state = await self.setupWatchState()
                    await self.sendDataToWatch(state)
                }
                return
            }

            if await self.consumeCompanionCommand(message) {
                return
            } else if let bolusAmount = message[WatchMessageKeys.bolus] as? Double,
                      message[WatchMessageKeys.carbs] == nil,
                      message[WatchMessageKeys.date] == nil
            {
                debug(.watchManager, "📱 Received bolus request from watch: \(bolusAmount)U")
                self.handleBolusRequest(Decimal(bolusAmount))
            } else if let carbsAmount = message[WatchMessageKeys.carbs] as? Int,
                      let timestamp = message[WatchMessageKeys.date] as? TimeInterval,
                      message[WatchMessageKeys.bolus] == nil
            {
                let date = Date(timeIntervalSince1970: timestamp)
                debug(.watchManager, "📱 Received carbs request from watch: \(carbsAmount)g at \(date)")
                self.handleCarbsRequest(
                    carbsAmount,
                    date,
                    fat: (message[WatchMessageKeys.fat] as? NSNumber)?.doubleValue ?? 0,
                    protein: (message[WatchMessageKeys.protein] as? NSNumber)?.doubleValue ?? 0,
                    id: message[WatchMessageKeys.carbID] as? String,
                    name: message[WatchMessageKeys.mealName] as? String ?? ""
                )
            } else if let bolusAmount = message[WatchMessageKeys.bolus] as? Double,
                      let carbsAmount = message[WatchMessageKeys.carbs] as? Int,
                      let timestamp = message[WatchMessageKeys.date] as? TimeInterval
            {
                let date = Date(timeIntervalSince1970: timestamp)
                debug(
                    .watchManager,
                    "📱 Received meal bolus combo request from watch: \(bolusAmount)U, \(carbsAmount)g at \(date)"
                )
                self.handleCombinedRequest(bolusAmount: Decimal(bolusAmount), carbsAmount: Decimal(carbsAmount), date: date)
            } else if message[WatchMessageKeys.cancelOverride] == nil,
                      message[WatchMessageKeys.activateOverride] == nil,
                      message[WatchMessageKeys.cancelTempTarget] == nil,
                      message[WatchMessageKeys.activateTempTarget] == nil,
                      message[WatchMessageKeys.requestBolusRecommendation] == nil
            {
                debug(.watchManager, "📱 Invalid or incomplete data received from watch. Received:  \(message)")
                // Acknowledge failure
                self.sendAcknowledgment(
                    toWatch: false,
                    message: "Error! Invalid or incomplete data received from watch.",
                    ackCode: .genericFailure
                )
            }

            if message[WatchMessageKeys.cancelOverride] as? Bool == true {
                debug(.watchManager, "📱 Received cancel override request from watch")
                self.handleCancelOverride()
            }

            if let presetName = message[WatchMessageKeys.activateOverride] as? String {
                debug(.watchManager, "📱 Received activate override request from watch for preset: \(presetName)")
                self.handleActivateOverride(presetName)
            }

            if let presetName = message[WatchMessageKeys.activateTempTarget] as? String {
                debug(.watchManager, "📱 Received activate temp target request from watch for preset: \(presetName)")
                self.handleActivateTempTarget(presetName)
            }

            if message[WatchMessageKeys.cancelTempTarget] as? Bool == true {
                debug(.watchManager, "📱 Received cancel temp target request from watch")
                self.handleCancelTempTarget()
            }

            if message[WatchMessageKeys.requestBolusRecommendation] as? Bool == true {
                let carbs = message[WatchMessageKeys.carbs] as? Int ?? 0

                var minPredBG: Decimal = 54

                Task { [weak self] in
                    guard let self = self else { return }

                    do {
                        let context = CoreDataStack.shared.newTaskContext()
                        context.name = "requestBolusRecommendation"
                        // Fetch determination data
                        let determinationIds = try await determinationStorage.fetchLastDeterminationObjectID(
                            predicate: NSPredicate.predicateFor30MinAgoForDetermination
                        )
                        let determinationObjects: [OrefDetermination] = try await CoreDataStack.shared.getNSManagedObject(
                            with: determinationIds,
                            context: context
                        )

                        await MainActor.run {
                            minPredBG = determinationObjects.first?.minPredBGFromReason ?? 54
                        }

                    } catch let error as CoreDataError {
                        debug(.default, "Core Data error: \(error)")
                    } catch {
                        debug(.default, "Unexpected error: \(error)")
                    }

                    // Get recommendation from BolusCalculationManager
                    let result = await bolusCalculationManager.handleBolusCalculation(
                        carbs: Decimal(carbs),
                        useFattyMealCorrection: message["useFattyMeal"] as? Bool ?? false,
                        useSuperBolus: message["useSuperBolus"] as? Bool ?? false,
                        lastLoopDate: apsManager.lastLoopDate,
                        minPredBG: minPredBG,
                        simulatedCOB: nil,
                        isBackdated: false // we cannot backdate carbs via watch
                    )

                    // Send recommendation back to watch
                    let recommendationMessage: [String: Any] = [
                        WatchMessageKeys.recommendedBolus: NSDecimalNumber(decimal: result.insulinCalculated)
                    ]

                    if let session = self.session, session.isReachable {
                        debug(.watchManager, "📱 Sending recommendedBolus: \(result.insulinCalculated)")
                        session.sendMessage(recommendationMessage, replyHandler: nil)
                    }
                }
                return
            }
        }
    }

    func session(_: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if userInfo["handyFreiLog"] != nil {
            Task { @MainActor [weak self] in
                self?.importHandyFreiLog(userInfo)
            }
        }
        if let logs = userInfo["watchLogs"] as? String {
            SimpleLogReporter.appendToWatchLog(logs)
        }

        Task { @MainActor [weak self] in
            await self?.consumeCompanionCommand(userInfo)
        }
    }

    /// Stores the watch session, then reads the pump's own history before the phone may dose again.
    @MainActor private func importHandyFreiLog(_ message: [String: Any]) {
        guard let log = message["handyFreiLog"] as? [[String: Any]] else { return }
        let final = (message["handyFreiLogFinal"] as? Bool) == true
            || (message["handyFreiLogFinal"] as? NSNumber)?.boolValue == true
        let ids = HandyFreiPhone.importLog(log, cgm: fetchGlucoseManager.cgmManager)
        acknowledgeHandyFreiLog(ids)
        guard final, HandyFreiPhone.shouldReleaseLoopAfterLog else { return }
        let cgm = fetchGlucoseManager.cgmManager
        guard let pump = deviceDataManager.pumpManager else {
            HandyFreiPhone.finishImport(cgm: cgm)
            return
        }
        // The watch closed the patch link just before it sent this log. A few seconds let the
        // patch advertise again, so the first connect from the iPhone does not time out.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            pump.ensureCurrentPumpData { _ in
                Task { @MainActor in
                    HandyFreiPhone.finishImport(cgm: cgm)
                }
            }
        }
    }

    private func acknowledgeHandyFreiLog(_ ids: [String]) {
        guard !ids.isEmpty, let session else { return }
        let message = ["handyFreiLogAck": ids]
        if session.isReachable {
            session.sendMessage(message, replyHandler: nil) { _ in
                session.transferUserInfo(message)
            }
        } else {
            session.transferUserInfo(message)
        }
    }

    /// Snooze and Rheos notes from the watch. Bolus and carb messages are left
    /// for the existing treatment handlers and are never turned into a note.
    @MainActor private func consumeCompanionCommand(_ message: [String: Any]) async -> Bool {
        let fields = RheosWatchFields(
            snoozeMinutes: Self.intValue(message, WatchMessageKeys.snoozeDuration),
            snoozeStyle: message[WatchMessageKeys.snoozeStyle] as? String,
            decision: message[WatchMessageKeys.rheosDecision] as? String,
            kind: message[WatchMessageKeys.rheosKind] as? String,
            note: message[WatchMessageKeys.rheosNote] as? String,
            suggestionID: message[WatchMessageKeys.rheosSuggestionID] as? String,
            chat: message[WatchMessageKeys.rheosChat] as? String,
            containsBolusOrCarbs: message[WatchMessageKeys.bolus] != nil || message[WatchMessageKeys.carbs] != nil
        )
        guard let action = RheosWatchMessages.action(fields) else { return false }
        switch action {
        case let .silence(minutes, style):
            debug(.watchManager, "📱 Watch silence \(minutes) min, style \(style?.rawValue ?? "legacy")")
            if minutes <= 0 {
                AlarmSilenceStore.set(nil)
                await notificationsManager.applySnooze(for: 0)
            } else {
                AlarmSilenceStore.set(style)
                await notificationsManager.applySnooze(for: TimeInterval(minutes * 60))
            }
            sendAcknowledgment(
                toWatch: true,
                message: minutes <= 0 ? "Alarms on" : "Alarms silenced",
                ackCode: .genericSuccess
            )
        case let .confirm(kind, note, suggestionID):
            // A note or a suggestion tap only stores the note. It never starts a preset by itself.
            let text = await rheosCoordinator.confirmKind(
                kind: kind,
                note: note,
                suggestionID: suggestionID,
                startPreset: false
            )
            sendAcknowledgment(toWatch: true, message: text, ackCode: .genericSuccess)
        case let .startPreset(kind, note, suggestionID):
            // Only the watch's explicit „Preset starten“ confirmation lands here.
            let text = await rheosCoordinator.confirmKind(
                kind: kind,
                note: note,
                suggestionID: suggestionID,
                startPreset: true
            )
            sendAcknowledgment(toWatch: true, message: text, ackCode: .genericSuccess)
        case let .reject(kind, note, suggestionID):
            let text = rheosCoordinator.reject(kind: kind, note: note, suggestionID: suggestionID)
            sendAcknowledgment(toWatch: true, message: text, ackCode: .genericSuccess)
        case let .chat(question):
            let reply = await rheosCoordinator.replyFromWatch(question: question)
            sendAcknowledgment(toWatch: true, message: reply, ackCode: .genericSuccess)
        }
        pushRheosSnapshot()
        return true
    }

    private func pushRheosSnapshot() {
        guard let session, session.activationState == .activated else { return }
        let snapshot = rheosCoordinator.watchSnapshot()
        var fields: [String: Any] = [
            WatchMessageKeys.rheosMode: snapshot.mode,
            WatchMessageKeys.rheosChatReply: snapshot.chatReply,
            WatchMessageKeys.rheosSuggestions: snapshot.suggestions.map { line in
                [
                    "id": line.id,
                    "kind": line.kind,
                    "title": line.title,
                    "note": line.note
                ]
            }
        ]
        if let recovery = snapshot.recovery {
            fields[WatchMessageKeys.rheosRecovery] = recovery.payload
        }
        let message = fields
        if session.isReachable {
            session.sendMessage(message, replyHandler: nil) { _ in
                session.transferUserInfo(message)
            }
        } else {
            session.transferUserInfo(message)
        }
    }

    private static func intValue(_ message: [String: Any], _ key: String) -> Int? {
        if let value = message[key] as? Int { return value }
        if let value = message[key] as? NSNumber { return value.intValue }
        return nil
    }

    #if os(iOS)
        func sessionDidBecomeInactive(_: WCSession) {}
        func sessionDidDeactivate(_ session: WCSession) {
            session.activate()
        }
    #endif

    func sessionReachabilityDidChange(_ session: WCSession) {
        debug(.watchManager, "📱 Phone reachability changed: \(session.isReachable)")

        checkHandyFreiHandoff()
        if session.isReachable {
            // Try to send data when connection is established
            Task {
                let state = await self.setupWatchState()
                await self.sendDataToWatch(state)
            }
        } else {
            // Try to reconnect after a short delay
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.retryConnection()
            }
        }
    }

    /// Asks a reachable watch whether Handy-frei is still running. A reply, or a pushed heartbeat, can return the sensor.
    private var lastHandyFreiStatusRequest = Date.distantPast

    private func checkHandyFreiHandoff() {
        let cgm = fetchGlucoseManager.cgmManager
        HandyFreiPhone.bindLibre(cgm)
        // Reachability callbacks arrive on a WatchConnectivity queue. The copy reads the pump
        // manager like the hand-off does, on the main thread.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            HandyFreiPhone.pushStandbySnapshot(
                pump: self.deviceDataManager.pumpManager,
                cgm: self.fetchGlucoseManager.cgmManager,
                storage: self.fileStorage
            )
        }
        guard HandyFreiPhone.radioIsHandedOff, let session, session.activationState == .activated else { return }
        guard session.isReachable else {
            HandyFreiPhone.noteWatch(reachable: false, running: nil, heartbeat: nil, cgm: cgm)
            return
        }
        // Every 5 minutes is enough for a 15-minute silence limit; a request every minute woke the
        // watch's radio each time while it loops alone.
        guard Date().timeIntervalSince(lastHandyFreiStatusRequest) >= 5 * 60 else { return }
        lastHandyFreiStatusRequest = Date()
        session.sendMessage(["handyFreiStatusRequest": true], replyHandler: { [weak self] reply in
            let running = reply["handyFreiRunning"] as? Bool
            let beat = (reply["handyFreiHeartbeat"] as? NSNumber)?.doubleValue
            HandyFreiPhone.noteWatch(reachable: true, running: running, heartbeat: beat, cgm: self?.fetchGlucoseManager.cgmManager)
        }, errorHandler: { [weak self] _ in
            HandyFreiPhone.noteWatch(reachable: false, running: nil, heartbeat: nil, cgm: self?.fetchGlucoseManager.cgmManager)
        })
    }

    private func recordHandyFreiWatch(_ message: [String: Any], reachable: Bool) {
        let running = message["handyFreiRunning"] as? Bool
        let beat = (message["handyFreiHeartbeat"] as? NSNumber)?.doubleValue
            ?? (message["handyFreiHeartbeat"] as? TimeInterval)
        HandyFreiPhone.noteWatch(
            reachable: reachable,
            running: running,
            heartbeat: beat,
            cgm: fetchGlucoseManager.cgmManager
        )
    }

    /// Processes bolus requests received from the Watch
    /// - Parameter amount: The requested bolus amount in units
    private func handleBolusRequest(_ amount: Decimal) {
        Task {
            await apsManager.enactBolus(amount: Double(amount), isSMB: false) { success, message in
                // Acknowledge success or error of bolus
                self.sendAcknowledgment(
                    toWatch: success,
                    message: message,
                    ackCode: success == true ? .genericSuccess : .genericFailure
                )
            }
            debug(.watchManager, "📱 Enacted bolus via APS Manager: \(amount)U")
        }
    }

    /// Handles carbs entry requests received from the Watch
    /// - Parameters:
    ///   - amount: The carbs amount in grams
    ///   - date: Timestamp for the carbs entry
    private func handleCarbsRequest(
        _ amount: Int,
        _ date: Date,
        fat: Double = 0,
        protein: Double = 0,
        id: String? = nil,
        name: String = ""
    ) {
        Task {
            let uuid = UUID(uuidString: id ?? "") ?? UUID()
            let entry = CarbsEntry(
                id: uuid.uuidString,
                createdAt: date,
                actualDate: date,
                carbs: NSDecimalNumber(value: amount).decimalValue,
                fat: NSDecimalNumber(value: fat).decimalValue,
                protein: NSDecimalNumber(value: protein).decimalValue,
                note: name.isEmpty ? "Via Watch" : name,
                enteredBy: CarbsEntry.local,
                isFPU: false,
                fpuID: fat > 0 || protein > 0 ? uuid.uuidString : nil
            )
            do {
                try await carbsStorage.storeCarbs([entry], areFetchedFromRemote: false)
                debug(.watchManager, "📱 Saved carbs from watch: \(amount)g at \(date)")
                self.sendAcknowledgment(
                    toWatch: true,
                    message: String(
                        localized: "Carbs logged successfully.",
                        comment: "Success message sent to watch when carbs are logged successfully"
                    ),
                    ackCode: .carbsLogged
                )
            } catch {
                debug(.watchManager, "❌ Error saving carbs: \(error)")
                self.sendAcknowledgment(toWatch: false, message: "Error logging carbs", ackCode: .genericFailure)
            }
        }
    }

    /// Handles combined bolus and carbs entry requests received from the Watch.
    /// - Parameters:
    ///   - bolusAmount: The bolus amount in units
    ///   - carbsAmount: The carbs amount in grams
    ///   - date: Timestamp for the carbs entry
    private func handleCombinedRequest(bolusAmount: Decimal, carbsAmount: Decimal, date: Date) {
        Task {
            let context = CoreDataStack.shared.newTaskContext()

            do {
                // Notify Watch: "Saving carbs..."
                self.sendAcknowledgment(
                    toWatch: true,
                    message: String(
                        localized: "Saving Carbs...",
                        comment: "Successful message sent to watch when saving carbs"
                    ),
                    ackCode: .savingCarbs
                )

                // Save carbs entry in Core Data
                try await context.perform {
                    let carbEntry = CarbEntryStored(context: context)
                    carbEntry.id = UUID()
                    carbEntry.carbs = NSDecimalNumber(decimal: carbsAmount).doubleValue
                    carbEntry.date = date
                    carbEntry.note = String(localized: "Via Watch", comment: "Note added to carb entry when entered via watch")
                    carbEntry.isFPU = false // set this to false to ensure watch-entered carbs are displayed in main chart
                    carbEntry.isUploadedToNS = false
                    carbEntry.isUploadedToHealth = false
                    carbEntry.isUploadedToTidepool = false

                    guard context.hasChanges else {
                        // Acknowledge failure
                        self.sendAcknowledgment(
                            toWatch: false,
                            message: "Error! Something went wrong when processing your request.",
                            ackCode: .genericFailure
                        )
                        return
                    }
                    try context.save()
                    debug(.watchManager, "📱 Saved carbs from watch: \(carbsAmount) g at \(date)")
                }

                // Notify Watch: "Enacting bolus..."
                sendAcknowledgment(
                    toWatch: true,
                    message: String(
                        localized: "Enacting bolus...",
                        comment: "Successful message sent to watch when enacting bolus"
                    ),
                    ackCode: .enactingBolus
                )

                // Enact bolus via APS Manager
                let bolusDouble = NSDecimalNumber(decimal: bolusAmount).doubleValue
                await apsManager.enactBolus(amount: bolusDouble, isSMB: false) { success, message in
                    // Acknowledge success or error of bolus
                    self.sendAcknowledgment(
                        toWatch: success,
                        message: message,
                        ackCode: success == true ? .genericSuccess : .genericFailure
                    )
                }
                debug(.watchManager, "📱 Enacted bolus from watch via APS Manager: \(bolusDouble) U")
                // Notify Watch: "Carbs and bolus logged successfully"
                sendAcknowledgment(
                    toWatch: true,
                    message: String(
                        localized: "Carbs and Bolus logged successfully.",
                        comment: "Successful message sent to watch when logging carbs and bolus"
                    ),
                    ackCode: .comboComplete
                )

            } catch {
                debug(.watchManager, "❌ Error processing combined request: \(error)")
                sendAcknowledgment(toWatch: false, message: "Failed to log carbs and bolus", ackCode: .genericFailure)
            }
        }
    }

    private func handleCancelOverride() {
        Task {
            do {
                let outcome = try await adjustmentManager.cancelOverride(source: .watch)
                debug(.watchManager, "📱 Successfully stopped override \"\(outcome.ended.first?.name ?? "Custom Override")\"")

                self.sendAcknowledgment(
                    toWatch: true,
                    message: String(
                        localized: "Stopped Override successfully.",
                        comment: "Stopped Override successfully"
                    ),
                    ackCode: .overrideStopped
                )
            } catch {
                debug(.watchManager, "❌ Error cancelling override: \(error)")
                self.sendAcknowledgment(
                    toWatch: false,
                    message: (error as? AdjustmentError)?.errorDescription ?? "Error stopping Override.",
                    ackCode: .genericFailure
                )
            }
        }
    }

    private func handleActivateOverride(_ presetName: String) {
        guard !RheosCoordinator.handyFreiRunning else {
            sendAcknowledgment(toWatch: false, message: RheosCoordinator.handyFreiRefusal, ackCode: .genericFailure)
            return
        }
        Task {
            do {
                let outcome = try await adjustmentManager.activateOverride(.presetName(presetName), source: .watch)
                debug(.watchManager, "📱 Successfully activated override: \(presetName)")
                if let ended = outcome.ended.first {
                    debug(.watchManager, "📱 Recorded run for replaced override \"\(ended.name ?? "Custom Override")\"")
                }

                self.sendAcknowledgment(
                    toWatch: true,
                    message: String(
                        localized: "Started Override \"\(presetName)\" successfully.",
                        comment: "Start override with override name"
                    ),
                    ackCode: .overrideStarted
                )
            } catch {
                debug(.watchManager, "❌ Error activating override: \(error)")
                self.sendAcknowledgment(
                    toWatch: false,
                    message: (error as? AdjustmentError)?.errorDescription ?? "Error activating Override \"\(presetName)\".",
                    ackCode: .genericFailure
                )
            }
        }
    }

    private func handleActivateTempTarget(_ presetName: String) {
        guard !RheosCoordinator.handyFreiRunning else {
            sendAcknowledgment(toWatch: false, message: RheosCoordinator.handyFreiRefusal, ackCode: .genericFailure)
            return
        }
        Task {
            do {
                let outcome = try await adjustmentManager.activateTempTarget(.presetName(presetName), source: .watch)
                debug(.watchManager, "📱 Successfully activated temp target: \(presetName)")
                if let ended = outcome.ended.first {
                    debug(.watchManager, "📱 Recorded run for replaced temp target \"\(ended.name ?? "Temp Target")\"")
                }

                self.sendAcknowledgment(
                    toWatch: true,
                    message: String(
                        localized: "Started Temp Target \"\(presetName)\" successfully.",
                        comment: "Started Temp Target successfully."
                    ),
                    ackCode: .tempTargetStarted
                )
            } catch {
                debug(.watchManager, "❌ Error activating temp target: \(error)")
                self.sendAcknowledgment(
                    toWatch: false,
                    message: (error as? AdjustmentError)?.errorDescription ?? "Error activating Temp Target \"\(presetName)\".",
                    ackCode: .genericFailure
                )
            }
        }
    }

    private func handleCancelTempTarget() {
        Task {
            do {
                let outcome = try await adjustmentManager.cancelTempTarget(source: .watch)
                debug(.watchManager, "📱 Successfully cancelled temp target \"\(outcome.ended.first?.name ?? "Temp Target")\"")

                self.sendAcknowledgment(
                    toWatch: true,
                    message: String(
                        localized: "Stopped Temp Target successfully.",
                        comment: "Stopped Temp Target successfully."
                    ),
                    ackCode: .tempTargetStopped
                )
            } catch {
                debug(.watchManager, "❌ Error stopping temp target: \(error)")
                self.sendAcknowledgment(
                    toWatch: false,
                    message: (error as? AdjustmentError)?.errorDescription ?? "Error stopping Temp Target.",
                    ackCode: .genericFailure
                )
            }
        }
    }
}

// TODO: - is there a better approach than setting up the watch state every time a setting has changed?
extension BaseWatchManager: SettingsObserver, PumpSettingsObserver {
    // to update maxBolus
    func pumpSettingsDidChange(_: PumpSettings) {
        // Skip if no watch is paired or app not installed
        guard let session = self.session, session.isPaired, session.isReachable, session.isWatchAppInstalled else { return }
        Task {
            let state = await self.setupWatchState()
            await self.sendDataToWatch(state)
        }
    }

    // to update the rest
    func settingsDidChange(_: TrioSettings) {
        units = settingsManager.settings.units
        glucoseColorScheme = settingsManager.settings.glucoseColorScheme
        lowGlucose = settingsManager.settings.low
        highGlucose = settingsManager.settings.high

        // Skip if no watch is paired or app not installed
        guard let session = self.session, session.isPaired, session.isReachable, session.isWatchAppInstalled else { return }

        Task {
            let state = await self.setupWatchState()
            await self.sendDataToWatch(state)
        }
    }
}

extension BaseWatchManager {
    /// Retrieves the current glucose target based on the time of day.
    private func getCurrentGlucoseTarget() async -> Decimal? {
        let now = Date()
        let calendar = Calendar.current

        let bgTargets = await fileStorage.retrieveAsync(OpenAPS.Settings.bgTargets, as: BGTargets.self)
            ?? BGTargets(from: OpenAPS.defaults(for: OpenAPS.Settings.bgTargets))
            ?? BGTargets(units: .mgdL, userPreferredUnits: .mgdL, targets: [])
        let entries: [(start: String, value: Decimal)] = bgTargets.targets.map { ($0.start, $0.low) }

        for (index, entry) in entries.enumerated() {
            guard let entryTime = TherapySettingsUtil.parseTime(entry.start) else {
                debug(.default, "Invalid entry start time: \(entry.start)")
                continue
            }

            let entryComponents = calendar.dateComponents([.hour, .minute, .second], from: entryTime)
            let entryStartTime = calendar.date(
                bySettingHour: entryComponents.hour!,
                minute: entryComponents.minute!,
                second: entryComponents.second!,
                of: now
            )!

            let entryEndTime: Date
            if index < entries.count - 1,
               let nextEntryTime = TherapySettingsUtil.parseTime(entries[index + 1].start)
            {
                let nextEntryComponents = calendar.dateComponents([.hour, .minute, .second], from: nextEntryTime)
                entryEndTime = calendar.date(
                    bySettingHour: nextEntryComponents.hour!,
                    minute: nextEntryComponents.minute!,
                    second: nextEntryComponents.second!,
                    of: now
                )!
            } else {
                entryEndTime = calendar.date(byAdding: .day, value: 1, to: entryStartTime)!
            }

            if now >= entryStartTime, now < entryEndTime {
                return entry.value
            }
        }

        return nil
    }
}

extension BaseWatchManager {
    enum AcknowledgmentCode: String, Codable {
        case savingCarbs = "saving_carbs"
        case enactingBolus = "enacting_bolus"
        case comboComplete = "combo_complete"
        case carbsLogged = "carbs_logged"
        case overrideStarted = "override_started"
        case overrideStopped = "override_stopped"
        case tempTargetStarted = "temp_target_started"
        case tempTargetStopped = "temp_target_stopped"
        case genericSuccess = "success"
        case genericFailure = "failure"
    }
}
