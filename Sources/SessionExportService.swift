import BackgroundTasks
import Foundation
import OSLog
import SwiftData

enum SessionExportService {
    static let backgroundRefreshIdentifier = "com.mark.openlift.export-retry"
    private static let logger = Logger(subsystem: "com.mark.openlift", category: "iCloudExport")

    struct CompletedExportSnapshot: Sendable {
        let data: Data
        let sessionId: UUID
        let filename: String
    }

    static func writeCompletedExport(
        _ snapshot: CompletedExportSnapshot,
        requireICloudMirror: Bool,
        environment: ExportEnvironment
    ) throws -> ExportWriteOutcome {
        environment.enqueueDirectExport(snapshot.data, snapshot.sessionId)
        try replaceExistingWorkoutExportCopies(
            data: snapshot.data, sessionId: snapshot.sessionId, environment: environment
        )
        let filename = existingLocalExportFilename(sessionId: snapshot.sessionId, environment: environment)
            ?? snapshot.filename
        let outcome = try writeExportData(
            data: snapshot.data, relativeSubdirectory: "exports", filename: filename,
            requireICloudMirror: requireICloudMirror, environment: environment
        )
        if outcome.status == .success {
            deleteDraftSnapshot(sessionId: snapshot.sessionId, environment: environment)
        }
        return outcome
    }

    @MainActor private static var requestedDelivery: Set<ObjectIdentifier> = []
    @MainActor private static var deliveryTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    /// App-owned task survives view disappearance. The pending row survives task
    /// cancellation/process death; launch, foreground and background refresh retry it.
    @MainActor
    static func deliverPendingInBackground(modelContainer: ModelContainer) {
        _ = deliveryTask(modelContainer: modelContainer)
    }

    @MainActor
    private static func deliveryTask(modelContainer: ModelContainer) -> Task<Void, Never> {
        let key = ObjectIdentifier(modelContainer)
        requestedDelivery.insert(key)
        if let active = deliveryTasks[key] { return active }
        let task = Task { @MainActor in
            repeat {
                requestedDelivery.remove(key)
                await performBackgroundExportRetry(modelContainer: modelContainer)
            } while requestedDelivery.contains(key)
            deliveryTasks[key] = nil
        }
        deliveryTasks[key] = task
        return task
    }

    struct UbiquityMetadata: Equatable {
        let isUbiquitousItem: Bool?
        let isUploaded: Bool
        let isUploading: Bool
        let uploadingErrorDescription: String?
        var isDownloaded: Bool? = nil
    }

    struct ExportEnvironment {
        let containerIdentifier: String?
        let iCloudContainerURL: URL?
        let localDocumentsURL: URL?
        let coordinatedWrite: (Data, URL) throws -> Void
        let ubiquityMetadata: (URL) throws -> UbiquityMetadata
        // Constructed environments are isolated; live explicitly opts into delivery.
        var enqueueDirectExport: (Data, UUID) -> Void = { _, _ in }

        var exportDirectories: [URL] {
            [
                iCloudContainerURL.map {
                    SessionExportService.exportDirectory(containerURL: $0, relativeSubdirectory: "exports")
                },
                localDocumentsURL?.appendingPathComponent("OpenLift/exports", isDirectory: true)
            ].compactMap { $0 }
        }

        private static let uiTestDocumentsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenLift-UITests-\(UUID().uuidString)", isDirectory: true)

        static func live() -> ExportEnvironment {
            if AppRuntime.isUITesting {
                return ExportEnvironment(
                    containerIdentifier: nil,
                    iCloudContainerURL: nil,
                    localDocumentsURL: uiTestDocumentsURL,
                    coordinatedWrite: { data, url in try data.write(to: url, options: .atomic) },
                    ubiquityMetadata: { _ in UbiquityMetadata(
                        isUbiquitousItem: false, isUploaded: false,
                        isUploading: false, uploadingErrorDescription: nil
                    ) }
                )
            }
            let identifier = configuredContainerIdentifier()
            return ExportEnvironment(
                containerIdentifier: identifier,
                iCloudContainerURL: identifier.flatMap {
                    SessionExportService.cachedUbiquityURL(for: $0)
                },
                localDocumentsURL: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                coordinatedWrite: SessionExportService.coordinatedWrite,
                ubiquityMetadata: SessionExportService.liveUbiquityMetadata,
                enqueueDirectExport: DirectExportService.enqueueAndSchedule
            )
        }
    }

    struct ExportWriteOutcome {
        let status: ExportStatus
        let filename: String
        let containerIdentifier: String?
        let ubiquityContainerURL: URL?
        let iCloudDestinationURL: URL?
        let localMirrorURL: URL?
        let detail: String
    }

    enum ExportWriteError: LocalizedError {
        case noWritableDestination(filename: String, errors: [String])

        var errorDescription: String? {
            switch self {
            case .noWritableDestination(let filename, let errors):
                let detail = errors.isEmpty ? "No destination was available." : errors.joined(separator: "; ")
                return "Could not write export \(filename). \(detail)"
            }
        }
    }

    enum CompletedSessionRetryError: LocalizedError {
        case sessionMissing(UUID)

        var errorDescription: String? {
            switch self {
            case .sessionMissing(let id):
                return "Completed session \(id.uuidString) is missing."
            }
        }
    }

    @MainActor
    @discardableResult
    static func retryPendingCompletedSessionExports(
        modelContext: ModelContext,
        environment: ExportEnvironment = .live()
    ) throws -> Int {
        try reconcileUnverifiedLocalExports(modelContext: modelContext)
        let sessions = try modelContext.fetch(FetchDescriptor<Session>())
        let retryableSessions = sessions
            .filter { $0.status == .completed && $0.exportStatus != .success }
            .sorted { ($0.finishedAt ?? $0.createdAt) < ($1.finishedAt ?? $1.createdAt) }
        let activeCycles = try modelContext.fetch(FetchDescriptor<ActiveCycleInstance>())
        let templates = try modelContext.fetch(FetchDescriptor<CycleTemplate>())
        let exercises = try modelContext.fetch(FetchDescriptor<Exercise>())
        let setEntries = try modelContext.fetch(FetchDescriptor<SetEntry>())
        let adHocFeedback = try modelContext.fetch(FetchDescriptor<AdHocExerciseFeedback>())
        let fixedReadiness = try modelContext.fetch(FetchDescriptor<FixedCycleReadinessObservation>())
        let fixedOverrides = try modelContext.fetch(FetchDescriptor<FixedCycleOccurrenceOverride>())
        let fixedSnapshots = try modelContext.fetch(FetchDescriptor<FixedCycleExerciseSnapshot>())
        let clusterOccurrences = try modelContext.fetch(FetchDescriptor<ClusterOccurrenceRecord>())
        let clusterRotationStates = try modelContext.fetch(FetchDescriptor<ClusterRotationState>())
        let clusterExercisePreferences = try modelContext.fetch(FetchDescriptor<ClusterExercisePreference>())
        let clusterExerciseOverrides = try modelContext.fetch(FetchDescriptor<ClusterExerciseOccurrenceOverride>())
        let resistanceProfiles = try modelContext.fetch(FetchDescriptor<ExerciseResistanceProfile>())

        for session in retryableSessions {
            let cycleName = exportCycleName(
                for: session,
                activeCycles: activeCycles,
                templates: templates
            )
            let fixedMetadata = resolvedFixedCycleMetadata(
                session: session,
                activeCycles: activeCycles,
                templates: templates,
                exercises: exercises,
                setEntries: setEntries,
                readiness: fixedReadiness,
                overrides: fixedOverrides,
                snapshots: fixedSnapshots,
                clusterOccurrences: clusterOccurrences,
                clusterRotationStates: clusterRotationStates,
                clusterExercisePreferences: clusterExercisePreferences,
                clusterExerciseOverrides: clusterExerciseOverrides
            )
            do {
                _ = try exportAndTrack(
                    session: session,
                    cycleName: cycleName,
                    exercises: exercises,
                    setEntries: setEntries.filter { $0.sessionId == session.id && $0.reps > 0 && $0.isLocked },
                    requireICloudMirror: true,
                    adHocFeedback: adHocFeedback.filter { $0.sessionId == session.id },
                    fixedCycleMetadata: fixedMetadata,
                    resistanceProfiles: resistanceProfiles,
                    modelContext: modelContext,
                    environment: environment
                )
            } catch {
                session.exportStatus = .failed
            }
        }

        let adaptiveSuccessCount = try AdaptiveExportService.retryPendingExports(
            modelContext: modelContext,
            environment: environment
        )
        let readinessSuccessCount = try AdaptiveReadinessExportService.retryPendingExports(
            modelContext: modelContext,
            environment: environment
        )
        try modelContext.save()
        if (try? hasPendingCompletedSessionExports(modelContext: modelContext)) == true {
            scheduleBackgroundExportRetry()
        }
        return retryableSessions.filter { $0.exportStatus == .success }.count
            + adaptiveSuccessCount
            + readinessSuccessCount
    }

    @MainActor
    @discardableResult
    static func retryPendingCompletedSessionExportsAsync(
        modelContext: ModelContext,
        environment: ExportEnvironment = .live()
    ) async throws -> Int {
        let presence = await CompletedWorkoutExportWriter.shared.exportPresence()
        try reconcileUnverifiedLocalExports(modelContext: modelContext, presence: presence)
        try modelContext.save()
        let fixedIDs = try modelContext.fetch(FetchDescriptor<Session>())
            .filter { $0.status == .completed && $0.exportStatus != .success }
            .sorted { ($0.finishedAt ?? $0.createdAt) < ($1.finishedAt ?? $1.createdAt) }
            .map(\.id)
        let adaptiveIDs = try modelContext.fetch(FetchDescriptor<AdaptiveWorkoutSession>())
            .filter { $0.status == .completed && $0.exportStatus != .success }
            .map(\.id)
        var successCount = 0
        for (kind, ids) in [(ExportSessionKind.fixed, fixedIDs), (.adaptive, adaptiveIDs)] {
            for id in ids {
                if let outcome = try? await deliverCompletedSession(
                    sessionId: id, kind: kind, modelContainer: modelContext.container,
                    environment: environment
                ), outcome.status == .success { successCount += 1 }
            }
        }
        let readinessContext = ModelContext(modelContext.container)
        successCount += try AdaptiveReadinessExportService.retryPendingExports(
            modelContext: readinessContext, environment: environment
        )
        try readinessContext.save()
        if (try? hasPendingCompletedSessionExports(modelContext: ModelContext(modelContext.container))) == true {
            scheduleBackgroundExportRetry()
        }
        return successCount
    }

    @MainActor
    private static func preparedCompletedSession(sessionId: UUID, modelContext: ModelContext) throws -> CompletedExportSnapshot {
        let sessions = try modelContext.fetch(FetchDescriptor<Session>())
        guard let session = sessions.first(where: {
            $0.id == sessionId && $0.status == .completed
        }) else { throw CompletedSessionRetryError.sessionMissing(sessionId) }
        let activeCycles = try modelContext.fetch(FetchDescriptor<ActiveCycleInstance>())
        let templates = try modelContext.fetch(FetchDescriptor<CycleTemplate>())
        let exercises = try modelContext.fetch(FetchDescriptor<Exercise>())
        let setEntries = try modelContext.fetch(FetchDescriptor<SetEntry>())
        let adHocFeedback = try modelContext.fetch(FetchDescriptor<AdHocExerciseFeedback>())
        let fixedReadiness = try modelContext.fetch(FetchDescriptor<FixedCycleReadinessObservation>())
        let fixedOverrides = try modelContext.fetch(FetchDescriptor<FixedCycleOccurrenceOverride>())
        let fixedSnapshots = try modelContext.fetch(FetchDescriptor<FixedCycleExerciseSnapshot>())
        let clusterOccurrences = try modelContext.fetch(FetchDescriptor<ClusterOccurrenceRecord>())
        let clusterRotationStates = try modelContext.fetch(FetchDescriptor<ClusterRotationState>())
        let clusterExercisePreferences = try modelContext.fetch(FetchDescriptor<ClusterExercisePreference>())
        let clusterExerciseOverrides = try modelContext.fetch(FetchDescriptor<ClusterExerciseOccurrenceOverride>())
        let resistanceProfiles = try modelContext.fetch(FetchDescriptor<ExerciseResistanceProfile>())
        let cycleName = exportCycleName(
            for: session,
            activeCycles: activeCycles,
            templates: templates
        )
        let fixedMetadata = resolvedFixedCycleMetadata(
            session: session,
            activeCycles: activeCycles,
            templates: templates,
            exercises: exercises,
            setEntries: setEntries,
            readiness: fixedReadiness,
            overrides: fixedOverrides,
            snapshots: fixedSnapshots,
            clusterOccurrences: clusterOccurrences,
            clusterRotationStates: clusterRotationStates,
            clusterExercisePreferences: clusterExercisePreferences,
            clusterExerciseOverrides: clusterExerciseOverrides
        )
        return try prepareExport(
            session: session,
            cycleName: cycleName,
            exercises: exercises,
            setEntries: setEntries.filter {
                $0.sessionId == session.id && $0.reps > 0 && $0.isLocked
            },
            adHocFeedback: adHocFeedback.filter { $0.sessionId == session.id },
            fixedCycleMetadata: fixedMetadata,
            resistanceProfiles: resistanceProfiles
        )
    }

    @MainActor
    private static func preparedCompletedSession(
        sessionId: UUID, kind: ExportSessionKind, modelContext: ModelContext
    ) throws -> CompletedExportSnapshot {
        if kind == .adaptive {
            return try AdaptiveExportService.preparedCompletedSession(sessionId: sessionId, modelContext: modelContext)
        }
        return try preparedCompletedSession(sessionId: sessionId, modelContext: modelContext)
    }

    /// Model snapshots are freshly read for each delivery. No context with cached
    /// session/profile state is held across the file-writer suspension.
    @MainActor
    @discardableResult
    static func deliverCompletedSession(
        sessionId: UUID, kind: ExportSessionKind, modelContainer: ModelContainer,
        environment: ExportEnvironment = .live()
    ) async throws -> ExportWriteOutcome {
        do {
            let snapshot = try preparedCompletedSession(
                sessionId: sessionId, kind: kind, modelContext: ModelContext(modelContainer)
            )
            let written = try await CompletedWorkoutExportWriter.shared.write(
                snapshot, requireICloudMirror: !AppRuntime.isUITesting, environment: environment
            )
            let acknowledgment = ModelContext(modelContainer)
            let latest = try preparedCompletedSession(sessionId: sessionId, kind: kind, modelContext: acknowledgment)
            let changed = latest.data != snapshot.data
            let outcome = changed ? ExportWriteOutcome(
                status: .pending, filename: written.filename, containerIdentifier: written.containerIdentifier,
                ubiquityContainerURL: written.ubiquityContainerURL, iCloudDestinationURL: written.iCloudDestinationURL,
                localMirrorURL: written.localMirrorURL, detail: "Workout changed during export; updated export pending."
            ) : written
            try setCompletedExportStatus(outcome.status, sessionId: sessionId, kind: kind, modelContext: acknowledgment)
            try record(outcome, sessionId: sessionId, sessionKind: kind, modelContext: acknowledgment)
            // Commit before another await: a later correction must not be overwritten
            // by a stale success acknowledgment at the end of a multi-session batch.
            try acknowledgment.save()
            if changed {
                let key = ObjectIdentifier(modelContainer)
                if deliveryTasks[key] != nil { requestedDelivery.insert(key) }
            }
            if outcome.status != .success { scheduleBackgroundExportRetry() }
            return outcome
        } catch {
            let failureContext = ModelContext(modelContainer)
            // A deleted session is not resurrected, and cannot gain an orphan diagnostic.
            if (try? setCompletedExportStatus(.failed, sessionId: sessionId, kind: kind, modelContext: failureContext)) != nil {
                try? recordFailure(error, sessionId: sessionId, sessionKind: kind, modelContext: failureContext)
                try? failureContext.save()
            }
            scheduleBackgroundExportRetry()
            throw error
        }
    }

    @MainActor
    private static func setCompletedExportStatus(
        _ status: ExportStatus, sessionId: UUID, kind: ExportSessionKind, modelContext: ModelContext
    ) throws {
        if kind == .adaptive {
            guard let session = try modelContext.fetch(FetchDescriptor<AdaptiveWorkoutSession>()).first(where: {
                $0.id == sessionId && $0.status == .completed
            }) else { throw CompletedSessionRetryError.sessionMissing(sessionId) }
            session.exportStatus = status
        } else {
            guard let session = try modelContext.fetch(FetchDescriptor<Session>()).first(where: {
                $0.id == sessionId && $0.status == .completed
            }) else { throw CompletedSessionRetryError.sessionMissing(sessionId) }
            session.exportStatus = status
        }
    }

    /// Retries exactly one completed fixed-cycle or ad-hoc session. Historical
    /// repairs use this so unrelated pending exports and diagnostics stay put.
    @MainActor
    @discardableResult
    static func retryCompletedSessionExport(
        sessionId: UUID,
        modelContext: ModelContext,
        environment: ExportEnvironment = .live()
    ) throws -> ExportWriteOutcome {
        let sessions = try modelContext.fetch(FetchDescriptor<Session>())
        guard let session = sessions.first(where: {
            $0.id == sessionId && $0.status == .completed
        }) else { throw CompletedSessionRetryError.sessionMissing(sessionId) }
        let activeCycles = try modelContext.fetch(FetchDescriptor<ActiveCycleInstance>())
        let templates = try modelContext.fetch(FetchDescriptor<CycleTemplate>())
        let exercises = try modelContext.fetch(FetchDescriptor<Exercise>())
        let setEntries = try modelContext.fetch(FetchDescriptor<SetEntry>())
        let adHocFeedback = try modelContext.fetch(FetchDescriptor<AdHocExerciseFeedback>())
        let fixedReadiness = try modelContext.fetch(FetchDescriptor<FixedCycleReadinessObservation>())
        let fixedOverrides = try modelContext.fetch(FetchDescriptor<FixedCycleOccurrenceOverride>())
        let fixedSnapshots = try modelContext.fetch(FetchDescriptor<FixedCycleExerciseSnapshot>())
        let clusterOccurrences = try modelContext.fetch(FetchDescriptor<ClusterOccurrenceRecord>())
        let clusterRotationStates = try modelContext.fetch(FetchDescriptor<ClusterRotationState>())
        let clusterExercisePreferences = try modelContext.fetch(FetchDescriptor<ClusterExercisePreference>())
        let clusterExerciseOverrides = try modelContext.fetch(FetchDescriptor<ClusterExerciseOccurrenceOverride>())
        let resistanceProfiles = try modelContext.fetch(FetchDescriptor<ExerciseResistanceProfile>())
        let cycleName = exportCycleName(
            for: session,
            activeCycles: activeCycles,
            templates: templates
        )
        let fixedMetadata = resolvedFixedCycleMetadata(
            session: session,
            activeCycles: activeCycles,
            templates: templates,
            exercises: exercises,
            setEntries: setEntries,
            readiness: fixedReadiness,
            overrides: fixedOverrides,
            snapshots: fixedSnapshots,
            clusterOccurrences: clusterOccurrences,
            clusterRotationStates: clusterRotationStates,
            clusterExercisePreferences: clusterExercisePreferences,
            clusterExerciseOverrides: clusterExerciseOverrides
        )
        return try exportAndTrack(
            session: session,
            cycleName: cycleName,
            exercises: exercises,
            setEntries: setEntries.filter {
                $0.sessionId == session.id && $0.reps > 0 && $0.isLocked
            },
            requireICloudMirror: true,
            adHocFeedback: adHocFeedback.filter { $0.sessionId == session.id },
            fixedCycleMetadata: fixedMetadata,
            resistanceProfiles: resistanceProfiles,
            modelContext: modelContext,
            environment: environment
        )
    }

    @MainActor
    static func hasPendingCompletedSessionExports(modelContext: ModelContext) throws -> Bool {
        let sessions = try modelContext.fetch(FetchDescriptor<Session>())
        let adaptiveSessions = try modelContext.fetch(FetchDescriptor<AdaptiveWorkoutSession>())
        let diagnostics = try modelContext.fetch(FetchDescriptor<ExportDiagnostic>())
        return sessions.contains { $0.status == .completed && $0.exportStatus != .success }
            || adaptiveSessions.contains { $0.status == .completed && $0.exportStatus != .success }
            || diagnostics.contains { $0.sessionKind == .adaptiveReadiness && $0.status != .success }
    }

    @MainActor
    static func runBackgroundExportRetry(modelContainer: ModelContainer) async {
        await deliveryTask(modelContainer: modelContainer).value
    }

    @MainActor
    private static func performBackgroundExportRetry(modelContainer: ModelContainer) async {
        let modelContext = ModelContext(modelContainer)
        // This task runs on the main actor; build the live environment off-main so a
        // cold iCloud container lookup cannot freeze the UI and still reaches iCloud.
        let environment = await Task.detached(priority: .utility) { ExportEnvironment.live() }.value
        do {
            _ = try await retryPendingCompletedSessionExportsAsync(
                modelContext: modelContext, environment: environment
            )
        } catch {
            logger.error("Background export retry failed: \(error.localizedDescription, privacy: .public)")
        }
        if (try? hasPendingCompletedSessionExports(modelContext: ModelContext(modelContainer))) == true {
            scheduleBackgroundExportRetry()
        }
        if let configuration = DirectExportService.Configuration.resolve(),
           let environment = DirectExportService.Environment.live() {
            let summary = await DirectExportService.retryPending(
                configuration: configuration,
                environment: environment
            )
            if summary.pendingCount > 0 {
                let delay = max(60, summary.nextAttemptAt?.timeIntervalSinceNow ?? 60)
                scheduleBackgroundExportRetry(after: delay)
            }
        }
    }

    static func scheduleBackgroundExportRetry(after interval: TimeInterval = 15 * 60) {
        guard !AppRuntime.isUITesting else { return }
        let request = BGAppRefreshTaskRequest(identifier: backgroundRefreshIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: interval)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            logger.error("Could not schedule export retry: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static let iso8601Formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        return formatter
    }()

    private static let fractionalISO8601Formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func parseExportDate(_ value: String) -> Date? {
        iso8601Formatter.date(from: value) ?? fractionalISO8601Formatter.date(from: value)
    }

    struct ExportSet: Codable, Sendable {
        let set_index: Int
        let numericWeight: Double
        let gripper_model: String?
        let load_encoding: String?
        let reps: Int
        let locked_at: String?
        /// Transient adapter; JSON contains numericWeight (zero for semantic models), never this ordinal.
        var weight: Double { gripper_model.flatMap(GripperLoadPresentation.legacyValue) ?? numericWeight }
        enum CodingKeys: String, CodingKey {
            case set_index, numericWeight = "weight", gripper_model, load_encoding, reps, locked_at
        }
        init(set_index: Int, weight: Double, reps: Int, locked_at: String? = nil, gripperModel: String? = nil) {
            self.set_index = set_index
            self.numericWeight = gripperModel == nil ? weight : 0
            self.gripper_model = gripperModel
            self.load_encoding = gripperModel == nil ? nil : GripperLoadPresentation.semanticEncoding
            self.reps = reps
            self.locked_at = locked_at
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            set_index = try c.decode(Int.self, forKey: .set_index)
            numericWeight = try c.decode(Double.self, forKey: .numericWeight)
            gripper_model = try c.decodeIfPresent(String.self, forKey: .gripper_model)
            load_encoding = try c.decodeIfPresent(String.self, forKey: .load_encoding)
            reps = try c.decode(Int.self, forKey: .reps)
            locked_at = try c.decodeIfPresent(String.self, forKey: .locked_at)
            try GripperLoadPresentation.validatePayload(model: gripper_model, encoding: load_encoding, numericWeight: numericWeight)
        }
    }

    struct ExportExercise: Codable, Sendable {
        let exercise_id: String?
        let exercise_name: String
        let muscle: String
        let sets: [ExportSet]
        let volume_feedback: String?
        let resistance_profile: ResistanceProfilePayload?
        /// Optional for old exports; identifies semantic models or unresolved legacy ordinals.
        let weight_encoding: String?

        init(
            exercise_id: String? = nil,
            exercise_name: String,
            muscle: String,
            sets: [ExportSet],
            volume_feedback: String? = nil,
            resistance_profile: ResistanceProfilePayload? = nil
        ) {
            self.exercise_id = exercise_id
            self.exercise_name = exercise_name
            self.muscle = muscle
            let isGripper = GripperLoadPresentation.applies(exerciseId: exercise_id.flatMap(UUID.init(uuidString:)), name: exercise_name)
            self.sets = isGripper ? sets.map {
                ExportSet(set_index: $0.set_index, weight: $0.weight, reps: $0.reps, locked_at: $0.locked_at,
                    gripperModel: $0.gripper_model ?? GripperLoadPresentation.modelLabel($0.weight))
            } : sets
            self.volume_feedback = volume_feedback
            self.resistance_profile = resistance_profile
            self.weight_encoding = GripperLoadPresentation.applies(
                exerciseId: exercise_id.flatMap(UUID.init(uuidString:)), name: exercise_name
            ) ? (self.sets.contains { $0.gripper_model != nil } ? GripperLoadPresentation.semanticEncoding : GripperLoadPresentation.exportEncoding) : nil
        }
    }

    struct FixedReadinessResponsePayload: Codable, Equatable, Sendable {
        let muscle: String
        let soreness: String
        let connective_tissue_pain: String
        let eagerness: String?
    }

    struct FixedReadinessPayload: Codable, Equatable, Sendable {
        let observation_id: String
        let local_date_key: String
        let time_zone_identifier: String
        let revision: Int
        let created_at: String
        let systemic_eagerness: String?
        let responses: [FixedReadinessResponsePayload]
    }

    struct FixedOccurrencePayload: Codable, Equatable, Sendable {
        let position: Int
        let exercise_id: String
        let exercise_name: String
        let muscle: String
        let status: String
        let skip_reason: String?
        let progression_key: String?
    }

    struct FixedSkipPayload: Codable, Equatable, Sendable {
        let override_id: String
        let kind: String
        let slot_position: Int?
        let exercise_id: String?
        let muscle: String?
        let reason: String
        let created_at: String
    }

    struct ClusterExerciseOccurrencePayload: Codable, Equatable, Sendable {
        let position: Int
        let exercise_id: String
        let exercise_name: String
        let muscle: String
        let prescribed_set_count: Int
        let progression_key: String
        let resistance_profile: ResistanceProfilePayload?
        let completion_status: String
    }

    struct ClusterOccurrencePayload: Codable, Equatable, Sendable {
        let occurrence_id: String
        let program_version_id: String
        let cluster_id: String
        let position_index: Int
        let template_day_position: Int?
        let day_label: String?
        let completed_at: String
        let exercises: [ClusterExerciseOccurrencePayload]
    }

    struct ClusterRotationStatePayload: Codable, Equatable, Sendable {
        let program_version_id: String
        let cluster_id: String
        let position_index: Int
        let updated_at: String
        let last_completed_occurrence_id: String?
        let is_derived: Bool
    }

    struct ClusterExercisePreferencePayload: Codable, Equatable, Sendable {
        let program_version_id: String
        let template_day_position: Int
        let slot_position: Int
        let exercise_id: String
        let exercise_name: String
        let muscle: String
        let exercise_type: String
        let equipment: String
        let updated_at: String
    }

    struct ClusterExerciseOverridePayload: Codable, Equatable, Sendable {
        let override_id: String
        let session_id: String
        let program_version_id: String
        let template_day_position: Int
        let slot_position: Int
        let exercise_id: String
        let exercise_name: String
        let muscle: String
        let exercise_type: String
        let equipment: String
        let created_at: String
    }

    struct ProgramCatalogEntry: Codable, Equatable, Sendable {
        let id: UUID
        let name: String
        let notes: String
        let muscle: String
        let type: String
        let equipment: String
    }

    struct FixedCycleMetadata: Codable, Equatable, Sendable {
        let schema_version: Int
        let template_id: String
        let cycle_instance_id: String?
        let day_label: String
        let ordered_exercises: [FixedOccurrencePayload]
        let readiness: [FixedReadinessPayload]
        let skips: [FixedSkipPayload]
        let program_identifier: String?
        let program_version: Int?
        let cluster_key: String?
        let absolute_cluster_step: Int?
        let cluster_occurrences: [ClusterOccurrencePayload]?
        let cluster_rotation_states: [ClusterRotationStatePayload]?
        let cluster_exercise_preferences: [ClusterExercisePreferencePayload]?
        let cluster_exercise_overrides: [ClusterExerciseOverridePayload]?
        let program_definition: String?
        let program_catalog: [ProgramCatalogEntry]?

        init(
            schema_version: Int,
            template_id: String,
            cycle_instance_id: String?,
            day_label: String,
            ordered_exercises: [FixedOccurrencePayload],
            readiness: [FixedReadinessPayload],
            skips: [FixedSkipPayload],
            program_identifier: String?,
            program_version: Int?,
            cluster_key: String?,
            absolute_cluster_step: Int?,
            cluster_occurrences: [ClusterOccurrencePayload]?,
            cluster_rotation_states: [ClusterRotationStatePayload]?,
            cluster_exercise_preferences: [ClusterExercisePreferencePayload]? = nil,
            cluster_exercise_overrides: [ClusterExerciseOverridePayload]? = nil,
            program_definition: String? = nil,
            program_catalog: [ProgramCatalogEntry]? = nil
        ) {
            self.schema_version = schema_version
            self.template_id = template_id
            self.cycle_instance_id = cycle_instance_id
            self.day_label = day_label
            self.ordered_exercises = ordered_exercises
            self.readiness = readiness
            self.skips = skips
            self.program_identifier = program_identifier
            self.program_version = program_version
            self.cluster_key = cluster_key
            self.absolute_cluster_step = absolute_cluster_step
            self.cluster_occurrences = cluster_occurrences
            self.cluster_rotation_states = cluster_rotation_states
            self.cluster_exercise_preferences = cluster_exercise_preferences
            self.cluster_exercise_overrides = cluster_exercise_overrides
            self.program_definition = program_definition
            self.program_catalog = program_catalog
        }
    }

    struct ExportPayload: Codable {
        let session_id: String
        let cycle_name: String
        let cycle_day_index: Int
        let date: String
        let exercises: [ExportExercise]
        let workout_kind: String?
        let fixed_cycle: FixedCycleMetadata?

        init(
            session_id: String,
            cycle_name: String,
            cycle_day_index: Int,
            date: String,
            exercises: [ExportExercise],
            workout_kind: String? = nil,
            fixed_cycle: FixedCycleMetadata? = nil
        ) {
            self.session_id = session_id
            self.cycle_name = cycle_name
            self.cycle_day_index = cycle_day_index
            self.date = date
            self.exercises = exercises
            self.workout_kind = workout_kind
            self.fixed_cycle = fixed_cycle
        }
    }

    struct OffScheduleImportSet: Codable {
        let set_index: Int?
        let weight: Double
        let reps: Int
    }

    struct OffScheduleImportExercise: Codable {
        let exercise_name: String?
        let name: String?
        let muscle: String?
        let sets: [OffScheduleImportSet]
    }

    struct OffScheduleImportPayload: Codable {
        let session_id: String?
        let cycle_name: String?
        let cycle_day_index: Int?
        let date: String
        let exercises: [OffScheduleImportExercise]
    }

    static func decodeExportPayload(data: Data, fileURL: URL? = nil) -> ExportPayload? {
        let decoder = JSONDecoder()
        if let payload = try? decoder.decode(ExportPayload.self, from: data) {
            return payload
        }

        // A malformed tagged set must not downgrade through the permissive legacy import.
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let exercises = object["exercises"] as? [[String: Any]],
           exercises.contains(where: { exercise in
               (exercise["sets"] as? [[String: Any]])?.contains {
                   $0.keys.contains("gripper_model") || $0.keys.contains("load_encoding")
               } == true
           }) { return nil }
        guard let importPayload = try? decoder.decode(OffScheduleImportPayload.self, from: data) else {
            return nil
        }

        let normalizedExercises: [ExportExercise] = importPayload.exercises.compactMap { exercise in
            let name = (exercise.exercise_name ?? exercise.name ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let sets = exercise.sets.enumerated().compactMap { index, set -> ExportSet? in
                guard set.reps > 0, set.weight >= 0 else { return nil }
                return ExportSet(set_index: set.set_index ?? index + 1, weight: set.weight, reps: set.reps)
            }
            guard !sets.isEmpty else { return nil }
            return ExportExercise(
                exercise_name: name,
                muscle: exercise.muscle ?? "unknown",
                sets: sets
            )
        }

        guard !normalizedExercises.isEmpty else { return nil }

        let seed = fileURL?.lastPathComponent ?? importPayload.date + normalizedExercises.map(\.exercise_name).joined(separator: "|")
        return ExportPayload(
            session_id: importPayload.session_id ?? deterministicUUIDString(seed: seed),
            cycle_name: importPayload.cycle_name ?? "Off-Schedule",
            cycle_day_index: max(importPayload.cycle_day_index ?? 0, 0),
            date: importPayload.date,
            exercises: normalizedExercises,
            workout_kind: "ad_hoc"
        )
    }

    private static func deterministicUUIDString(seed: String) -> String {
        var bytes = Array<UInt8>(repeating: 0, count: 16)
        for (index, byte) in seed.utf8.enumerated() {
            bytes[index % 16] = bytes[index % 16] &* 31 &+ byte
        }
        bytes[6] = (bytes[6] & 0x0f) | 0x40
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let hex = bytes.map { String(format: "%02X", $0) }.joined()
        return "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20).prefix(12))"
    }

    struct ExerciseSnapshot: Sendable {
        let id: UUID
        let name: String
        let muscle: String
    }

    struct SetEntrySnapshot: Sendable {
        let exerciseId: UUID
        let setIndex: Int
        let weight: Double
        let reps: Int
    }

    struct DraftSnapshot: Sendable {
        let sessionId: UUID
        let cycleName: String
        let cycleDayIndex: Int
        let date: Date
        let exercises: [ExerciseSnapshot]
        let entries: [SetEntrySnapshot]
        let fixedCycleMetadata: FixedCycleMetadata?
    }

    static func fixedCycleMetadata(
        session: Session,
        template: CycleTemplate,
        day: CycleDay,
        exercises: [Exercise],
        setEntries: [SetEntry],
        readiness: [FixedCycleReadinessObservation],
        overrides: [FixedCycleOccurrenceOverride],
        snapshots: [FixedCycleExerciseSnapshot] = [],
        clusterOccurrences: [ClusterOccurrenceRecord] = [],
        clusterRotationStates: [ClusterRotationState] = [],
        clusterExercisePreferences: [ClusterExercisePreference] = [],
        clusterExerciseOverrides: [ClusterExerciseOccurrenceOverride] = []
    ) -> FixedCycleMetadata {
        let exerciseById = Dictionary(uniqueKeysWithValues: exercises.map { ($0.id, $0) })
        // V7 captures effective carried selections, including untouched future
        // slots. Recovery must not reconstruct them from older defaults.
        var exportedClusterPreferences = clusterExercisePreferences
        if [FixedCycleClusterProgramService.balancedVersionID, FixedCycleClusterProgramService.syncedArmsVersionID].contains(FixedCycleClusterProgramService.versionID(for: template)) || ClusterProgramDefinition.embedded(in: template) != nil {
            let version = FixedCycleClusterProgramService.versionID(for: template)
            for day in template.days { for slot in day.slots {
                let key = ClusterExercisePreference.key(programVersionID: version, templateDayPosition: day.position, slotPosition: slot.position)
                if !exportedClusterPreferences.contains(where: { $0.key == key }) {
                    exportedClusterPreferences.append(ClusterExercisePreference(programVersionID: version, templateDayPosition: day.position,
                        slotPosition: slot.position, exerciseId: slot.exerciseId, updatedAt: session.finishedAt ?? session.createdAt))
                }
            } }
        }
        let sessionOverrides = overrides.filter { $0.sessionId == session.id }
        let skippedMuscles = Set(sessionOverrides.filter {
            $0.kind == .skipMuscle
        }.compactMap(\.muscle))
        let skippedSlots = Dictionary(
            uniqueKeysWithValues: sessionOverrides.compactMap { item -> (Int, String)? in
                guard item.kind == .skipExercise, let position = item.slotPosition else { return nil }
                return (position, item.reasonCode)
            }
        )
        let muscleReasons = Dictionary(
            uniqueKeysWithValues: sessionOverrides.compactMap { item -> (MuscleGroup, String)? in
                guard item.kind == .skipMuscle, let muscle = item.muscle else { return nil }
                return (muscle, item.reasonCode)
            }
        )
        let sessionSnapshots = snapshots.filter { $0.sessionId == session.id }
        let sessionClusterOccurrences = clusterOccurrences
            .filter { $0.sessionId == session.id }
            .sorted {
                let left = FixedCycleClusterProgramService.Cluster(rawValue: $0.clusterID)
                    .flatMap { FixedCycleClusterProgramService.Cluster.allCases.firstIndex(of: $0) } ?? Int.max
                let right = FixedCycleClusterProgramService.Cluster(rawValue: $1.clusterID)
                    .flatMap { FixedCycleClusterProgramService.Cluster.allCases.firstIndex(of: $0) } ?? Int.max
                return left == right ? $0.completedAt < $1.completedAt : left < right
            }
        let sortedSnapshots = sessionSnapshots.sorted {
            if $0.position != $1.position { return $0.position < $1.position }
            return $0.id.uuidString < $1.id.uuidString
        }
        let payloadForSnapshot: (FixedCycleExerciseSnapshot) -> FixedOccurrencePayload = { snapshot in
            let reason = skippedSlots[snapshot.position] ?? muscleReasons[snapshot.muscle]
            let completed = setEntries.contains { entry in
                entry.sessionId == session.id
                    && entry.exerciseId == snapshot.exerciseId
                    && entry.isLocked
                    && entry.reps > 0
            }
            let status = snapshot.statusRawValue == "planned"
                ? (reason != nil ? "skipped" : (completed ? "completed" : "zero_set"))
                : snapshot.statusRawValue
            return FixedOccurrencePayload(
                position: snapshot.position,
                exercise_id: snapshot.exerciseId.uuidString,
                exercise_name: snapshot.exerciseName,
                muscle: snapshot.muscle.rawValue,
                status: status,
                skip_reason: snapshot.skipReason ?? reason,
                progression_key: nil
            )
        }
        let payloadForSlot: (CycleSlot) -> FixedOccurrencePayload? = { slot in
            guard let exercise = exerciseById[slot.exerciseId] else { return nil }
            let reason = skippedSlots[slot.position] ?? muscleReasons[slot.muscle]
            let completed = setEntries.contains {
                $0.sessionId == session.id
                    && $0.exerciseId == slot.exerciseId
                    && $0.isLocked
                    && $0.reps > 0
            }
            return FixedOccurrencePayload(
                position: slot.position,
                exercise_id: exercise.id.uuidString,
                exercise_name: exercise.name,
                muscle: slot.muscle.rawValue,
                status: reason != nil || skippedMuscles.contains(slot.muscle)
                    ? "skipped"
                    : (completed ? "completed" : "zero_set"),
                skip_reason: reason,
                progression_key: nil
            )
        }
        let ordered: [FixedOccurrencePayload]
        if !sessionClusterOccurrences.isEmpty {
            ordered = sessionClusterOccurrences.enumerated().flatMap { clusterIndex, occurrence in
                occurrence.exerciseSnapshots
                    .filter { $0.completionStatus == .performed }
                    .map { snapshot in
                        FixedOccurrencePayload(
                            position: clusterIndex * 10 + snapshot.position,
                            exercise_id: snapshot.exerciseId.uuidString,
                            exercise_name: snapshot.exerciseName,
                            muscle: snapshot.muscle.rawValue,
                            status: "completed",
                            skip_reason: nil,
                            progression_key: snapshot.progressionKey
                        )
                    }
            }
        } else if !sessionSnapshots.isEmpty
            && !sessionSnapshots.contains(where: { $0.statusRawValue == "planned" }) {
            // A completed occurrence owns an immutable final snapshot. Export
            // retries must not consult a template that may have changed later.
            ordered = sortedSnapshots.map(payloadForSnapshot)
        } else if !sessionSnapshots.isEmpty {
            // Draft-time snapshots are staged only to retain performed work
            // across a persistent removal. Merge that evidence with the
            // current day so later additions or replacements in the same
            // draft are not lost when the final snapshot is published.
            let current = CycleOrdering.sortedSlots(day.slots).compactMap(payloadForSlot)
            let currentExerciseIds = Set(day.slots.map(\.exerciseId))
            let retainedPerformed = sortedSnapshots.filter { snapshot in
                !currentExerciseIds.contains(snapshot.exerciseId)
                    && setEntries.contains { entry in
                        entry.sessionId == session.id
                            && entry.exerciseId == snapshot.exerciseId
                            && entry.isLocked
                            && entry.reps > 0
                    }
            }.map(payloadForSnapshot)
            ordered = (current + retainedPerformed).sorted {
                if $0.position != $1.position { return $0.position < $1.position }
                return $0.exercise_id < $1.exercise_id
            }
        } else {
            ordered = CycleOrdering.sortedSlots(day.slots).compactMap(payloadForSlot)
        }
        let iso = ISO8601DateFormatter()
        let clusterPayloads = sessionClusterOccurrences.map { occurrence in
            ClusterOccurrencePayload(
                occurrence_id: occurrence.id.uuidString,
                program_version_id: occurrence.programVersionID,
                cluster_id: occurrence.clusterID,
                position_index: occurrence.positionIndex,
                template_day_position: occurrence.templateDayPosition,
                day_label: occurrence.dayLabel,
                completed_at: iso.string(from: occurrence.completedAt),
                exercises: occurrence.exerciseSnapshots
                    .map { snapshot in
                        ClusterExerciseOccurrencePayload(
                            position: snapshot.position,
                            exercise_id: snapshot.exerciseId.uuidString,
                            exercise_name: snapshot.exerciseName,
                            muscle: snapshot.muscle.rawValue,
                            prescribed_set_count: snapshot.prescribedSetCount,
                            progression_key: snapshot.progressionKey,
                            resistance_profile: snapshot.resistanceProfile.map(ResistanceProfilePayload.init),
                            completion_status: snapshot.completionStatus.rawValue
                        )
                    }
            )
        }
        let occurrenceProgramVersionID = sessionClusterOccurrences.first?.programVersionID
        let statePayloads = clusterRotationStates
            .filter {
                $0.cycleInstanceId == session.cycleInstanceId
                    && $0.programVersionID == (
                    occurrenceProgramVersionID
                        ?? FixedCycleClusterProgramService.versionID(for: template)
                )
            }
            .sorted { $0.clusterID < $1.clusterID }
            .map { state in
                ClusterRotationStatePayload(
                    program_version_id: state.programVersionID,
                    cluster_id: state.clusterID,
                    position_index: state.positionIndex,
                    updated_at: iso.string(from: state.updatedAt),
                    last_completed_occurrence_id: state.lastCompletedOccurrenceID?.uuidString,
                    is_derived: state.isDerived
                )
            }
        // A completed occurrence is the authoritative structural signal. This
        // keeps retries stable if the live template is later renamed, edited,
        // or replaced by a newer program version.
        let isClustered = !sessionClusterOccurrences.isEmpty
            || FixedCycleClusterProgramService.isProgramTemplate(template)
        let programVersion = occurrenceProgramVersionID.flatMap(clusteredProgramVersion)
        return FixedCycleMetadata(
            schema_version: isClustered ? 4 : 3,
            template_id: (sessionClusterOccurrences.first?.templateId ?? template.id).uuidString,
            cycle_instance_id: (sessionClusterOccurrences.first?.cycleInstanceId
                ?? session.cycleInstanceId).uuidString,
            day_label: isClustered ? (session.dayLabelSnapshot ?? "Clustered Workout") : day.label,
            ordered_exercises: ordered,
            readiness: readiness
                .filter { $0.sessionId == session.id }
                .sorted {
                    if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                    return $0.revision < $1.revision
                }
                .map { observation in
                    FixedReadinessPayload(
                        observation_id: observation.id.uuidString,
                        local_date_key: observation.localDateKey,
                        time_zone_identifier: observation.timeZoneIdentifier,
                        revision: observation.revision,
                        created_at: iso.string(from: observation.createdAt),
                        systemic_eagerness: observation.systemicEagerness?.rawValue,
                        responses: observation.responses
                            .sorted { $0.muscle.rawValue < $1.muscle.rawValue }
                            .map {
                                FixedReadinessResponsePayload(
                                    muscle: $0.muscle.rawValue,
                                    soreness: $0.soreness.rawValue,
                                    connective_tissue_pain: $0.connectiveTissuePain.rawValue,
                                    eagerness: $0.eagerness?.rawValue
                                )
                            }
                    )
                },
            skips: sessionOverrides.sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString < $1.id.uuidString
            }.map {
                FixedSkipPayload(
                    override_id: $0.id.uuidString,
                    kind: $0.kind.rawValue,
                    slot_position: $0.slotPosition,
                    exercise_id: $0.exerciseId?.uuidString,
                    muscle: $0.muscle?.rawValue,
                    reason: $0.reasonCode,
                    created_at: iso.string(from: $0.createdAt)
                )
            },
            program_identifier: isClustered
                ? (programVersion?.identifier
                    ?? FixedCycleClusterProgramService.programIdentifier)
                : nil,
            program_version: isClustered
                ? (programVersion?.version
                    ?? FixedCycleClusterProgramService.versionNumber(for: template))
                : nil,
            cluster_key: nil,
            absolute_cluster_step: nil,
            cluster_occurrences: isClustered ? clusterPayloads : nil,
            cluster_rotation_states: isClustered ? statePayloads : nil,
            cluster_exercise_preferences: isClustered ? exportedClusterPreferences
                .filter { $0.programVersionID == (occurrenceProgramVersionID ?? FixedCycleClusterProgramService.versionID(for: template)) }
                .sorted { $0.key < $1.key }
                .compactMap {
                    guard let exercise = exerciseById[$0.exerciseId] else { return nil }
                    return ClusterExercisePreferencePayload(
                        program_version_id: $0.programVersionID,
                        template_day_position: $0.templateDayPosition,
                        slot_position: $0.slotPosition,
                        exercise_id: $0.exerciseId.uuidString,
                        exercise_name: exercise.name,
                        muscle: exercise.primaryMuscle.rawValue,
                        exercise_type: exercise.type.rawValue,
                        equipment: exercise.equipment.rawValue,
                        updated_at: iso.string(from: $0.updatedAt)
                    )
                } : nil,
            cluster_exercise_overrides: isClustered ? clusterExerciseOverrides
                .filter { $0.sessionId == session.id }
                .sorted { $0.key < $1.key }
                .compactMap {
                    guard let exercise = exerciseById[$0.exerciseId] else { return nil }
                    return ClusterExerciseOverridePayload(
                        override_id: $0.id.uuidString,
                        session_id: $0.sessionId.uuidString,
                        program_version_id: $0.programVersionID,
                        template_day_position: $0.templateDayPosition,
                        slot_position: $0.slotPosition,
                        exercise_id: $0.exerciseId.uuidString,
                        exercise_name: exercise.name,
                        muscle: exercise.primaryMuscle.rawValue,
                        exercise_type: exercise.type.rawValue,
                        equipment: exercise.equipment.rawValue,
                        created_at: iso.string(from: $0.createdAt)
                    )
                } : nil,
            program_definition: ClusterProgramDefinition.embedded(in: template).flatMap { try? $0.embeddedKey() },
            program_catalog: ClusterProgramDefinition.embedded(in: template).map { definition in
                let referenced = Set(definition.exercises.values.compactMap { $0.resolve(in: exercises)?.id })
                return exercises.filter { referenced.contains($0.id) }.sorted { $0.id.uuidString < $1.id.uuidString }.map {
                    ProgramCatalogEntry(id: $0.id, name: $0.name, notes: $0.notes, muscle: $0.primaryMuscle.rawValue, type: $0.type.rawValue, equipment: $0.equipment.rawValue)
                }
            }
        )
    }

    /// Resolves export metadata without re-deriving a completed clustered
    /// workout from a mutable template. The ActiveCycleInstance supplies the
    /// original template UUID; the occurrence supplies every workout detail.
    static func resolvedFixedCycleMetadata(
        session: Session,
        activeCycles: [ActiveCycleInstance],
        templates: [CycleTemplate],
        exercises: [Exercise],
        setEntries: [SetEntry],
        readiness: [FixedCycleReadinessObservation],
        overrides: [FixedCycleOccurrenceOverride],
        snapshots: [FixedCycleExerciseSnapshot],
        clusterOccurrences: [ClusterOccurrenceRecord],
        clusterRotationStates: [ClusterRotationState],
        clusterExercisePreferences: [ClusterExercisePreference] = [],
        clusterExerciseOverrides: [ClusterExerciseOccurrenceOverride] = []
    ) -> FixedCycleMetadata? {
        guard session.dayLabelSnapshot != "Off-Schedule" else { return nil }
        let cycle = activeCycles.first { $0.id == session.cycleInstanceId }
        let template = cycle.flatMap { activeCycle in
            templates.first { $0.id == activeCycle.templateId }
        } ?? templates.first {
            $0.name.caseInsensitiveCompare(session.cycleNameSnapshot ?? "") == .orderedSame
        }
        let sessionOccurrences = clusterOccurrences.filter { $0.sessionId == session.id }
        if !sessionOccurrences.isEmpty {
            guard let frozenOccurrence = sessionOccurrences.sorted(by: {
                $0.clusterID < $1.clusterID
            }).first else { return nil }
            let templateID = frozenOccurrence.templateId
            let frozenTemplate = templates.first { $0.id == templateID } ?? CycleTemplate(
                id: templateID,
                name: FixedCycleClusterProgramService.templateName,
                days: []
            )
            let frozenDay = CycleDay(
                label: frozenOccurrence.dayLabel,
                slots: [],
                position: frozenOccurrence.templateDayPosition
            )
            return fixedCycleMetadata(
                session: session,
                template: frozenTemplate,
                day: frozenDay,
                exercises: exercises,
                setEntries: setEntries,
                readiness: readiness,
                overrides: overrides,
                snapshots: snapshots,
                clusterOccurrences: sessionOccurrences,
                clusterRotationStates: clusterRotationStates,
                clusterExercisePreferences: clusterExercisePreferences,
                clusterExerciseOverrides: clusterExerciseOverrides
            )
        }
        guard let template else { return nil }
        let days = CycleOrdering.sortedDays(template.days)
        guard days.indices.contains(session.cycleDayIndex) else { return nil }
        return fixedCycleMetadata(
            session: session,
            template: template,
            day: days[session.cycleDayIndex],
            exercises: exercises,
            setEntries: setEntries,
            readiness: readiness,
            overrides: overrides,
            snapshots: snapshots,
            clusterOccurrences: [],
            clusterRotationStates: clusterRotationStates,
            clusterExercisePreferences: clusterExercisePreferences,
            clusterExerciseOverrides: clusterExerciseOverrides
        )
    }

    private static func clusteredProgramVersion(
        _ programVersionID: String
    ) -> (identifier: String, version: Int)? {
        guard let marker = programVersionID.range(of: ".v", options: .backwards),
              let version = Int(programVersionID[marker.upperBound...]) else { return nil }
        return (String(programVersionID[..<marker.lowerBound]), version)
    }

    static func exportableSetEntries(
        _ setEntries: [SetEntry],
        fixedCycleMetadata: FixedCycleMetadata?
    ) -> [SetEntry] {
        let completedClusterExerciseIds: Set<UUID>?
        if let metadata = fixedCycleMetadata, metadata.schema_version >= 4 {
            completedClusterExerciseIds = Set(
                (metadata.cluster_occurrences ?? [])
                    .flatMap(\.exercises)
                    .filter {
                        $0.completion_status == ClusterExerciseCompletionStatus.performed.rawValue
                    }
                    .compactMap { UUID(uuidString: $0.exercise_id) }
            )
        } else {
            completedClusterExerciseIds = nil
        }
        return setEntries.filter { entry in
            guard entry.reps > 0 else { return false }
            guard let completedClusterExerciseIds else { return true }
            return entry.isLocked && completedClusterExerciseIds.contains(entry.exerciseId)
        }
    }

    @discardableResult
    static func export(
        session: Session,
        cycleName: String,
        exercises: [Exercise],
        setEntries: [SetEntry],
        requireICloudMirror: Bool = false,
        adHocFeedback: [AdHocExerciseFeedback] = [],
        fixedCycleMetadata: FixedCycleMetadata? = nil,
        resistanceProfiles: [ExerciseResistanceProfile] = [],
        environment: ExportEnvironment = .live()
    ) throws -> ExportWriteOutcome {
        let snapshot = try prepareExport(
            session: session, cycleName: cycleName, exercises: exercises,
            setEntries: setEntries, adHocFeedback: adHocFeedback,
            fixedCycleMetadata: fixedCycleMetadata, resistanceProfiles: resistanceProfiles
        )
        return try writeCompletedExport(snapshot, requireICloudMirror: requireICloudMirror, environment: environment)
    }

    static func validateImportedDefinitionEvidence(_ metadata: FixedCycleMetadata?) throws {
        guard let metadata, (metadata.program_version ?? 0) >= 9 else { return }
        guard metadata.program_identifier == FixedCycleClusterProgramService.programIdentifier,
              let marker = metadata.program_definition, let catalog = metadata.program_catalog,
              !catalog.isEmpty else { throw ProgramImportService.Failure.invalid("Imported program recovery evidence is missing; export remains pending.") }
        guard let definition = ClusterProgramDefinition.decodeMarker(marker), definition.versionNumber == metadata.program_version,
              Set(catalog.map(\.id)).count == catalog.count,
              definition.referencedExerciseIDs.isSubset(of: Set(catalog.map(\.id))) else {
            throw ProgramImportService.Failure.invalid("Imported program recovery evidence is invalid; export remains pending.")
        }
    }

    @discardableResult
    static func prepareExport(
        session: Session,
        cycleName: String,
        exercises: [Exercise],
        setEntries: [SetEntry],
        adHocFeedback: [AdHocExerciseFeedback] = [],
        fixedCycleMetadata: FixedCycleMetadata? = nil,
        resistanceProfiles: [ExerciseResistanceProfile] = []
    ) throws -> CompletedExportSnapshot {
        try validateImportedDefinitionEvidence(fixedCycleMetadata)
        let loggedEntries = exportableSetEntries(
            setEntries,
            fixedCycleMetadata: fixedCycleMetadata
        )
        let grouped = Dictionary(grouping: loggedEntries, by: { $0.exerciseId })

        let orderedPositions = Dictionary(
            fixedCycleMetadata?.ordered_exercises.compactMap { item in
                UUID(uuidString: item.exercise_id).map { ($0, item.position) }
            } ?? [],
            uniquingKeysWith: min
        )
        let frozenExercises = Dictionary(
            (fixedCycleMetadata?.cluster_occurrences ?? [])
                .flatMap(\.exercises)
                .filter { $0.completion_status == ClusterExerciseCompletionStatus.performed.rawValue }
                .compactMap { snapshot in
                    UUID(uuidString: snapshot.exercise_id).map { ($0, snapshot) }
                },
            uniquingKeysWith: { first, _ in first }
        )
        let exportExercises: [ExportExercise] = grouped.compactMap { exerciseId, entries in
            let frozen = frozenExercises[exerciseId]
            let live = exercises.first(where: { $0.id == exerciseId })
            guard let name = frozen?.exercise_name ?? live?.name,
                  let muscle = frozen?.muscle ?? live?.primaryMuscle.rawValue else { return nil }
            let profile: ResistanceProfilePayload?
            if let frozen {
                // Unknown is frozen evidence too; never fill it from a later live profile.
                profile = frozen.resistance_profile
            } else {
                profile = (try? ResistanceProfileService.profile(
                    workoutKind: session.dayLabelSnapshot == "Off-Schedule" ? .adHoc : .fixed,
                    sessionId: session.id,
                    exerciseId: exerciseId,
                    occurrenceId: nil,
                    in: resistanceProfiles
                )).flatMap(ResistanceProfileService.value).map(ResistanceProfilePayload.init)
            }
            let sets = entries
                .sorted { $0.setIndex < $1.setIndex }
                .map {
                    ExportSet(
                        set_index: $0.setIndex,
                        weight: $0.weight,
                        reps: $0.reps,
                        locked_at: $0.lockedAt.map(iso8601Formatter.string), gripperModel: $0.gripperModel
                    )
                }
            return ExportExercise(
                exercise_id: exerciseId.uuidString,
                exercise_name: name,
                muscle: muscle,
                sets: sets,
                volume_feedback: adHocFeedback
                    .filter { $0.sessionId == session.id && $0.exerciseId == exerciseId }
                    .max(by: { $0.createdAt < $1.createdAt })?
                    .rating.rawValue,
                resistance_profile: profile
            )
        }
        .sorted {
            let left = $0.exercise_id.flatMap(UUID.init(uuidString:))
                .flatMap { orderedPositions[$0] } ?? Int.max
            let right = $1.exercise_id.flatMap(UUID.init(uuidString:))
                .flatMap { orderedPositions[$0] } ?? Int.max
            if left != right { return left < right }
            return $0.exercise_name < $1.exercise_name
        }

        let payload = ExportPayload(
            session_id: session.id.uuidString,
            cycle_name: cycleName,
            cycle_day_index: session.cycleDayIndex,
            date: ISO8601DateFormatter().string(from: session.finishedAt ?? .now),
            exercises: exportExercises,
            workout_kind: session.dayLabelSnapshot == "Off-Schedule" ? "ad_hoc" : "rotation",
            fixed_cycle: fixedCycleMetadata
        )

        let data = try JSONEncoder.pretty.encode(payload)
        return CompletedExportSnapshot(
            data: data, sessionId: session.id,
            filename: "workout-\(filenameDateFormatter.string(from: session.finishedAt ?? .now))-\(session.id.uuidString).json"
        )
    }

    /// Replaces every valid local/iCloud workout export carrying the same
    /// session identity before the canonical write. This prevents recovery
    /// from selecting a stale same-session copy after an occurrence-wide
    /// resistance-profile correction or reviewed historical repair.
    static func replaceExistingWorkoutExportCopies(
        data: Data,
        sessionId: UUID,
        environment: ExportEnvironment
    ) throws {
        var destinations: [(directory: URL, coordinated: Bool)] = []
        if let iCloud = environment.iCloudContainerURL {
            destinations.append((exportDirectory(containerURL: iCloud, relativeSubdirectory: "exports"), true))
        }
        if let documents = environment.localDocumentsURL {
            destinations.append((
                documents.appendingPathComponent("OpenLift/exports", isDirectory: true),
                false
            ))
        }
        var visited = Set<String>()
        for destination in destinations {
            let directory = destination.directory.standardizedFileURL
            guard visited.insert(directory.path).inserted,
                  let files = try? FileManager.default.contentsOfDirectory(
                      at: directory,
                      includingPropertiesForKeys: nil,
                      options: [.skipsHiddenFiles]
                  ) else { continue }
            for file in files where file.pathExtension == "json"
                && file.lastPathComponent.hasPrefix("workout-") {
                guard let oldData = try? Data(contentsOf: file) else { continue }
                let fixedId = decodeExportPayload(data: oldData, fileURL: file)?.session_id
                let adaptiveId = AdaptiveExportService.decode(oldData)?.session_id
                guard (fixedId ?? adaptiveId) == sessionId.uuidString, oldData != data else { continue }
                if destination.coordinated {
                    try environment.coordinatedWrite(data, file)
                } else {
                    try data.write(to: file, options: [.atomic])
                }
                guard (try? Data(contentsOf: file)) == data else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        }
    }

    @MainActor
    @discardableResult
    static func exportAndTrack(
        session: Session,
        cycleName: String,
        exercises: [Exercise],
        setEntries: [SetEntry],
        requireICloudMirror: Bool,
        adHocFeedback: [AdHocExerciseFeedback] = [],
        fixedCycleMetadata: FixedCycleMetadata? = nil,
        resistanceProfiles: [ExerciseResistanceProfile] = [],
        modelContext: ModelContext,
        environment: ExportEnvironment = .live()
    ) throws -> ExportWriteOutcome {
        do {
            let outcome = try export(
                session: session,
                cycleName: cycleName,
                exercises: exercises,
                setEntries: setEntries,
                requireICloudMirror: requireICloudMirror,
                adHocFeedback: adHocFeedback,
                fixedCycleMetadata: fixedCycleMetadata,
                resistanceProfiles: resistanceProfiles,
                environment: environment
            )
            session.exportStatus = outcome.status
            try record(
                outcome,
                sessionId: session.id,
                sessionKind: .fixed,
                modelContext: modelContext
            )
            if outcome.status != .success { scheduleBackgroundExportRetry() }
            return outcome
        } catch {
            session.exportStatus = .failed
            try recordFailure(
                error,
                sessionId: session.id,
                sessionKind: .fixed,
                modelContext: modelContext
            )
            scheduleBackgroundExportRetry()
            throw error
        }
    }



    @MainActor
    static func record(
        _ outcome: ExportWriteOutcome,
        sessionId: UUID,
        sessionKind: ExportSessionKind,
        modelContext: ModelContext
    ) throws {
        let diagnostic = try diagnostic(
            sessionId: sessionId,
            sessionKind: sessionKind,
            modelContext: modelContext
        ) ?? ExportDiagnostic(
            sessionId: sessionId,
            sessionKind: sessionKind,
            status: outcome.status,
            filename: outcome.filename,
            detail: outcome.detail
        )
        if diagnostic.modelContext == nil { modelContext.insert(diagnostic) }
        diagnostic.status = outcome.status
        diagnostic.filename = outcome.filename
        diagnostic.containerIdentifier = outcome.containerIdentifier
        diagnostic.ubiquityContainerPath = outcome.ubiquityContainerURL?.path
        diagnostic.iCloudDestinationPath = outcome.iCloudDestinationURL?.path
        diagnostic.localMirrorPath = outcome.localMirrorURL?.path
        diagnostic.detail = outcome.detail
        diagnostic.updatedAt = .now
    }

    @MainActor
    static func recordFailure(
        _ error: Error,
        sessionId: UUID,
        sessionKind: ExportSessionKind,
        modelContext: ModelContext
    ) throws {
        let existing = try diagnostic(
            sessionId: sessionId,
            sessionKind: sessionKind,
            modelContext: modelContext
        )
        let diagnostic = existing ?? ExportDiagnostic(
            sessionId: sessionId,
            sessionKind: sessionKind,
            status: .failed,
            filename: existing?.filename ?? "unknown",
            detail: error.localizedDescription
        )
        if diagnostic.modelContext == nil { modelContext.insert(diagnostic) }
        diagnostic.status = .failed
        diagnostic.detail = error.localizedDescription
        diagnostic.updatedAt = .now
    }

    @MainActor
    static func recordPending(
        sessionId: UUID,
        sessionKind: ExportSessionKind,
        filename: String,
        detail: String,
        modelContext: ModelContext
    ) throws {
        let existing = try diagnostic(
            sessionId: sessionId,
            sessionKind: sessionKind,
            modelContext: modelContext
        )
        let diagnostic = existing ?? ExportDiagnostic(
            sessionId: sessionId,
            sessionKind: sessionKind,
            status: .pending,
            filename: filename,
            detail: detail
        )
        if diagnostic.modelContext == nil { modelContext.insert(diagnostic) }
        diagnostic.status = .pending
        diagnostic.filename = filename
        diagnostic.detail = detail
        diagnostic.updatedAt = .now
    }

    @MainActor
    private static func diagnostic(
        sessionId: UUID,
        sessionKind: ExportSessionKind,
        modelContext: ModelContext
    ) throws -> ExportDiagnostic? {
        try modelContext.fetch(FetchDescriptor<ExportDiagnostic>()).first {
            $0.sessionId == sessionId && $0.sessionKind == sessionKind
        }
    }

    @MainActor
    private static func reconcileUnverifiedLocalExports(
        modelContext: ModelContext,
        presence suppliedPresence: (local: Set<UUID>, iCloud: Set<UUID>?)? = nil
    ) throws {
        let diagnostics = try modelContext.fetch(FetchDescriptor<ExportDiagnostic>())
        let diagnosed = Set(diagnostics.filter { $0.sessionKind == .fixed }.map(\.sessionId))
        let presence = suppliedPresence ?? exportPresenceBySessionID()
        guard let iCloudPresence = presence.iCloud else { return }
        for session in try modelContext.fetch(FetchDescriptor<Session>())
        where session.status == .completed
            && session.exportStatus == .success
            && !diagnosed.contains(session.id)
            && presence.local.contains(session.id)
            && !iCloudPresence.contains(session.id) {
            session.exportStatus = .pending
        }
    }

    fileprivate static func exportPresenceBySessionID() -> (local: Set<UUID>, iCloud: Set<UUID>?) {
        func sessionIDs(in directory: URL?) -> Set<UUID>? {
            guard let directory,
                  let files = try? FileManager.default.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                  ) else { return nil }
            return Set(files.compactMap { file -> UUID? in
                guard file.pathExtension == "json",
                      file.lastPathComponent.hasPrefix("workout-"),
                      let data = try? Data(contentsOf: file),
                      let payload = decodeExportPayload(data: data, fileURL: file) else { return nil }
                return UUID(uuidString: payload.session_id)
            })
        }

        let environment = ExportEnvironment.live()
        let iCloudDirectory = environment.iCloudContainerURL.map {
            exportDirectory(containerURL: $0, relativeSubdirectory: "exports")
        }
        let localDirectory = environment.localDocumentsURL?
            .appendingPathComponent("OpenLift/exports", isDirectory: true)
        return (sessionIDs(in: localDirectory) ?? [], sessionIDs(in: iCloudDirectory))
    }

    private static func existingLocalExportFilename(
        sessionId: UUID,
        environment: ExportEnvironment
    ) -> String? {
        let directory = environment.localDocumentsURL?
            .appendingPathComponent("OpenLift/exports", isDirectory: true)
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
              ) else { return nil }
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }.first { file in
            guard file.pathExtension == "json",
                  file.lastPathComponent.hasPrefix("workout-"),
                  let data = try? Data(contentsOf: file),
                  let payload = decodeExportPayload(data: data, fileURL: file) else { return false }
            return payload.session_id.caseInsensitiveCompare(sessionId.uuidString) == .orderedSame
        }?.lastPathComponent
    }

    static func deleteDraftSnapshot(sessionId: UUID, environment: ExportEnvironment = .live()) {
        let filename = "draft-\(sessionId.uuidString).json"
        let candidates = environment.exportDirectories.map {
            $0.appendingPathComponent("drafts/\(filename)")
        }
        for url in candidates {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func exportDraftSnapshot(snapshot: DraftSnapshot) throws {
        try validateImportedDefinitionEvidence(snapshot.fixedCycleMetadata)
        let exerciseById = Dictionary(uniqueKeysWithValues: snapshot.exercises.map { ($0.id, $0) })
        let grouped = Dictionary(grouping: snapshot.entries, by: \.exerciseId)

        let exportExercises: [ExportExercise] = grouped.compactMap { exerciseId, entries in
            guard let exercise = exerciseById[exerciseId] else { return nil }
            let sets = entries
                .sorted { $0.setIndex < $1.setIndex }
                .map { ExportSet(set_index: $0.setIndex, weight: $0.weight, reps: $0.reps) }
            return ExportExercise(
                exercise_id: exercise.id.uuidString,
                exercise_name: exercise.name,
                muscle: exercise.muscle,
                sets: sets
            )
        }
        .sorted { $0.exercise_name < $1.exercise_name }

        let payload = ExportPayload(
            session_id: snapshot.sessionId.uuidString,
            cycle_name: snapshot.cycleName,
            cycle_day_index: snapshot.cycleDayIndex,
            date: ISO8601DateFormatter().string(from: snapshot.date),
            exercises: exportExercises,
            workout_kind: "rotation",
            fixed_cycle: snapshot.fixedCycleMetadata
        )

        let data = try JSONEncoder.pretty.encode(payload)
        let filename = "draft-\(snapshot.sessionId.uuidString).json"
        _ = try writeExportData(
            data: data,
            relativeSubdirectory: "exports/drafts",
            filename: filename,
            requireICloudMirror: false
        )
    }

    @discardableResult
    static func writeExportData(
        data: Data,
        relativeSubdirectory: String,
        filename: String,
        requireICloudMirror: Bool,
        environment: ExportEnvironment = .live()
    ) throws -> ExportWriteOutcome {
        var writeErrors: [String] = []
        var didWriteLocal = false
        var iCloudDestination: URL?
        var localDestination: URL?
        var metadata: UbiquityMetadata?

        if let iCloudURL = environment.iCloudContainerURL {
            do {
                let exportDir = exportDirectory(
                    containerURL: iCloudURL,
                    relativeSubdirectory: relativeSubdirectory
                )
                try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
                let destination = exportDir.appendingPathComponent(filename)
                iCloudDestination = destination
                if !fileContentsMatch(data, at: destination) {
                    try environment.coordinatedWrite(data, destination)
                }
                guard FileManager.default.fileExists(atPath: destination.path),
                      (try? Data(contentsOf: destination)) == data else {
                    throw CocoaError(.fileNoSuchFile)
                }
                metadata = try environment.ubiquityMetadata(destination)
            } catch {
                writeErrors.append("iCloud: \(error.localizedDescription)")
            }
        } else {
            writeErrors.append("iCloud: container unavailable")
        }

        if let docs = environment.localDocumentsURL {
            let localDocumentsDir = docs
                .appendingPathComponent("OpenLift", isDirectory: true)
                .appendingPathComponent(relativeSubdirectory, isDirectory: true)

            do {
                try FileManager.default.createDirectory(at: localDocumentsDir, withIntermediateDirectories: true)
                let destination = localDocumentsDir.appendingPathComponent(filename)
                localDestination = destination
                if !fileContentsMatch(data, at: destination) {
                    try data.write(to: destination, options: [.atomic])
                }
                guard FileManager.default.fileExists(atPath: destination.path),
                      (try? Data(contentsOf: destination)) == data else {
                    throw CocoaError(.fileNoSuchFile)
                }
                didWriteLocal = true
            } catch {
                writeErrors.append("local documents: \(error.localizedDescription)")
            }
        }

        let outcome: ExportWriteOutcome
        if let metadata, metadata.isUbiquitousItem == true, metadata.isUploaded, metadata.uploadingErrorDescription == nil {
            outcome = ExportWriteOutcome(
                status: .success,
                filename: filename,
                containerIdentifier: environment.containerIdentifier,
                ubiquityContainerURL: environment.iCloudContainerURL,
                iCloudDestinationURL: iCloudDestination,
                localMirrorURL: localDestination,
                detail: "Uploaded to iCloud Drive."
            )
        } else if let metadata, let uploadingError = metadata.uploadingErrorDescription {
            outcome = ExportWriteOutcome(
                status: .failed,
                filename: filename,
                containerIdentifier: environment.containerIdentifier,
                ubiquityContainerURL: environment.iCloudContainerURL,
                iCloudDestinationURL: iCloudDestination,
                localMirrorURL: localDestination,
                detail: "iCloud upload failed: \(uploadingError)"
            )
        } else if let metadata, metadata.isUbiquitousItem == false {
            outcome = ExportWriteOutcome(
                status: .failed,
                filename: filename,
                containerIdentifier: environment.containerIdentifier,
                ubiquityContainerURL: environment.iCloudContainerURL,
                iCloudDestinationURL: iCloudDestination,
                localMirrorURL: localDestination,
                detail: "The destination exists but is not an iCloud ubiquitous item. Check the app container configuration."
            )
        } else if metadata != nil {
            outcome = ExportWriteOutcome(
                status: .pending,
                filename: filename,
                containerIdentifier: environment.containerIdentifier,
                ubiquityContainerURL: environment.iCloudContainerURL,
                iCloudDestinationURL: iCloudDestination,
                localMirrorURL: localDestination,
                detail: metadata?.isUploading == true
                    ? "Uploading to iCloud Drive."
                    : "Queued for iCloud Drive upload."
            )
        } else {
            let detail = writeErrors.isEmpty
                ? "The configured iCloud container is unavailable; the local recovery mirror is pending retry."
                : writeErrors.joined(separator: "; ")
            outcome = ExportWriteOutcome(
                status: .pending,
                filename: filename,
                containerIdentifier: environment.containerIdentifier,
                ubiquityContainerURL: environment.iCloudContainerURL,
                iCloudDestinationURL: iCloudDestination,
                localMirrorURL: localDestination,
                detail: detail
            )
        }

        if metadata == nil && !didWriteLocal {
            throw ExportWriteError.noWritableDestination(filename: filename, errors: writeErrors)
        }
        return outcome
    }

    static func configuredContainerIdentifier(
        infoDictionary: [String: Any] = Bundle.main.infoDictionary ?? [:]
    ) -> String? {
        guard let identifier = infoDictionary["OpenLiftICloudContainerIdentifier"] as? String,
              !identifier.isEmpty,
              !identifier.contains("$(") else { return nil }
        return identifier
    }

    static func exportDirectory(containerURL: URL, relativeSubdirectory: String) -> URL {
        containerURL
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("OpenLift", isDirectory: true)
            .appendingPathComponent(relativeSubdirectory, isDirectory: true)
    }

    private static let containerURLLock = NSLock()
    private static var cachedContainerURL: URL?
    private static var isWarmingContainerURL = false

    /// `url(forUbiquityContainerIdentifier:)` is documented as expensive and explicitly
    /// not for the main thread, and it returns nil until iCloud finishes coming up. The
    /// Cycle tab called this on a repeating timer from the main actor, so a cold
    /// container read as "unavailable" and raised an alert.
    ///
    /// This sits inside `ExportEnvironment.live()` rather than wrapping one accessor, so
    /// the export write path gets it too. Only a successful lookup is cached, so a nil
    /// keeps retrying until iCloud is ready and is then never paid for again.
    ///
    /// The main thread never performs the lookup, and never waits on another thread's
    /// lookup: when iCloud was slow to answer at launch, the blocked main thread left the
    /// app on a black screen until the lookup returned. A main-thread caller gets the
    /// cached URL, or nil while a background lookup warms the cache. Main-thread export
    /// writes then fall back to the local mirror and stay pending for the next retry.
    static func cachedUbiquityURL(
        for identifier: String,
        isMainThread: Bool = Thread.isMainThread,
        resolve: @escaping (String) -> URL? = { FileManager.default.url(forUbiquityContainerIdentifier: $0) }
    ) -> URL? {
        if let cached = readCachedContainerURL() { return cached }
        if isMainThread {
            warmUbiquityURL(for: identifier, resolve: resolve)
            return nil
        }
        let resolved = resolve(identifier)
        if let resolved { storeCachedContainerURL(resolved) }
        return resolved
    }

    /// Starts one background lookup at a time. Safe to call from any thread.
    static func warmUbiquityURL(
        for identifier: String? = configuredContainerIdentifier(),
        resolve: @escaping (String) -> URL? = { FileManager.default.url(forUbiquityContainerIdentifier: $0) }
    ) {
        guard let identifier, !AppRuntime.isUITesting else { return }
        containerURLLock.lock()
        let shouldStart = cachedContainerURL == nil && !isWarmingContainerURL
        if shouldStart { isWarmingContainerURL = true }
        containerURLLock.unlock()
        guard shouldStart else { return }
        DispatchQueue.global(qos: .utility).async {
            let resolved = resolve(identifier)
            containerURLLock.lock()
            if let resolved, cachedContainerURL == nil { cachedContainerURL = resolved }
            isWarmingContainerURL = false
            containerURLLock.unlock()
        }
    }

    private static func readCachedContainerURL() -> URL? {
        containerURLLock.lock()
        defer { containerURLLock.unlock() }
        return cachedContainerURL
    }

    private static func storeCachedContainerURL(_ url: URL) {
        containerURLLock.lock()
        if cachedContainerURL == nil { cachedContainerURL = url }
        containerURLLock.unlock()
    }

    #if DEBUG
    static func resetCachedUbiquityURLForTesting() {
        containerURLLock.lock()
        cachedContainerURL = nil
        isWarmingContainerURL = false
        containerURLLock.unlock()
    }
    #endif

    static func iCloudContainerURL() -> URL? {
        ExportEnvironment.live().iCloudContainerURL
    }

    private static func fileContentsMatch(_ data: Data, at url: URL) -> Bool {
        (try? Data(contentsOf: url)) == data
    }

    private static func liveUbiquityMetadata(at url: URL) throws -> UbiquityMetadata {
        let values = try url.resourceValues(forKeys: [
            .isUbiquitousItemKey,
            .ubiquitousItemIsUploadedKey,
            .ubiquitousItemIsUploadingKey,
            .ubiquitousItemUploadingErrorKey,
            .ubiquitousItemDownloadingStatusKey
        ])
        return UbiquityMetadata(
            isUbiquitousItem: values.isUbiquitousItem,
            isUploaded: values.ubiquitousItemIsUploaded == true,
            isUploading: values.ubiquitousItemIsUploading == true,
            uploadingErrorDescription: values.ubiquitousItemUploadingError?.localizedDescription,
            isDownloaded: values.ubiquitousItemDownloadingStatus.map { $0 != .notDownloaded }
        )
    }

    private static func coordinatedWrite(data: Data, to destination: URL) throws {
        var coordinatorError: NSError?
        var writeError: Error?
        let options: NSFileCoordinator.WritingOptions = FileManager.default.fileExists(atPath: destination.path)
            ? .forReplacing
            : []
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: destination, options: options, error: &coordinatorError) { coordinatedURL in
            do {
                try data.write(to: coordinatedURL, options: [.atomic])
            } catch {
                writeError = error
            }
        }

        if let writeError {
            throw writeError
        }
        if let coordinatorError {
            throw coordinatorError
        }
    }

    private static func exportCycleName(
        for session: Session,
        activeCycles: [ActiveCycleInstance],
        templates: [CycleTemplate]
    ) -> String {
        if let snapshot = session.cycleNameSnapshot?.trimmingCharacters(in: .whitespacesAndNewlines),
           !snapshot.isEmpty {
            return snapshot
        }
        if let cycle = activeCycles.first(where: { $0.id == session.cycleInstanceId }),
           let template = templates.first(where: { $0.id == cycle.templateId }) {
            return template.name
        }
        return "OpenLift"
    }

    private static let filenameDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()
}

enum AdaptiveReadinessExportService {
    struct ResponsePayload: Codable, Equatable {
        let muscle: String
        let soreness: String
        let connective_tissue_pain: String
        let eagerness: String?
    }

    struct Payload: Codable, Equatable {
        let schema_version: Int
        let record_kind: String
        let check_id: String
        let revision: Int
        let local_date_key: String
        let time_zone_identifier: String
        let created_at: String
        let adaptive_program_id: String
        let adaptive_program_version: Int
        let systemic_eagerness: String?
        let responses: [ResponsePayload]
    }

    static func makePayload(check: DailyReadinessCheck) -> Payload {
        let iso = ISO8601DateFormatter()
        return Payload(
            schema_version: 2,
            record_kind: "adaptive_readiness",
            check_id: check.id.uuidString,
            revision: check.revision,
            local_date_key: check.localDateKey,
            time_zone_identifier: check.timeZoneIdentifier,
            created_at: iso.string(from: check.createdAt),
            adaptive_program_id: check.adaptiveProgramId.uuidString,
            adaptive_program_version: check.adaptiveProgramVersion,
            systemic_eagerness: check.systemicEagerness?.rawValue,
            responses: check.responses.sorted { $0.muscle.rawValue < $1.muscle.rawValue }.map {
                ResponsePayload(
                    muscle: $0.muscle.rawValue,
                    soreness: $0.soreness.rawValue,
                    connective_tissue_pain: $0.connectiveTissuePain.rawValue,
                    eagerness: $0.eagerness?.rawValue
                )
            }
        )
    }

    static func filename(checkId: UUID, revision: Int) -> String {
        "readiness-\(checkId.uuidString)-r\(revision).json"
    }

    static func encode(_ payload: Payload) throws -> Data {
        try JSONEncoder.pretty.encode(payload)
    }

    @discardableResult
    static func export(
        check: DailyReadinessCheck,
        environment: SessionExportService.ExportEnvironment = .live()
    ) throws -> SessionExportService.ExportWriteOutcome {
        try export(
            data: encode(makePayload(check: check)),
            checkId: check.id,
            revision: check.revision,
            environment: environment
        )
    }

    @discardableResult
    static func export(
        data: Data,
        checkId: UUID,
        revision: Int,
        environment: SessionExportService.ExportEnvironment = .live()
    ) throws -> SessionExportService.ExportWriteOutcome {
        try SessionExportService.writeExportData(
            data: data,
            relativeSubdirectory: "exports/readiness",
            filename: filename(checkId: checkId, revision: revision),
            requireICloudMirror: true,
            environment: environment
        )
    }

    /// Records the durable pending state synchronously, then yields navigation
    /// before any coordinated file or iCloud metadata work begins.
    @MainActor
    @discardableResult
    static func enqueueMirror(
        check: DailyReadinessCheck,
        modelContext: ModelContext,
        environment: SessionExportService.ExportEnvironment = .live()
    ) throws -> Task<Void, Never> {
        let checkId = check.id
        let revision = check.revision
        let data = try encode(makePayload(check: check))
        try SessionExportService.recordPending(
            sessionId: checkId,
            sessionKind: .adaptiveReadiness,
            filename: filename(checkId: checkId, revision: revision),
            detail: "Queued for iCloud Drive upload.",
            modelContext: modelContext
        )
        try modelContext.save()
        SessionExportService.scheduleBackgroundExportRetry()

        return Task { @MainActor in
            await Task.yield()
            let result = await Task.detached(priority: .utility) {
                Result {
                    try export(
                        data: data,
                        checkId: checkId,
                        revision: revision,
                        environment: environment
                    )
                }
            }.value
            do {
                switch result {
                case .success(let outcome):
                    try SessionExportService.record(
                        outcome,
                        sessionId: checkId,
                        sessionKind: .adaptiveReadiness,
                        modelContext: modelContext
                    )
                case .failure(let error):
                    try SessionExportService.recordFailure(
                        error,
                        sessionId: checkId,
                        sessionKind: .adaptiveReadiness,
                        modelContext: modelContext
                    )
                }
                try modelContext.save()
            } catch {
                SessionExportService.scheduleBackgroundExportRetry()
            }
        }
    }

    @MainActor
    static func retryPendingExports(
        modelContext: ModelContext,
        environment: SessionExportService.ExportEnvironment = .live()
    ) throws -> Int {
        let diagnostics = try modelContext.fetch(FetchDescriptor<ExportDiagnostic>()).filter {
            $0.sessionKind == .adaptiveReadiness && $0.status != .success
        }
        guard !diagnostics.isEmpty else { return 0 }
        let checks = try modelContext.fetch(FetchDescriptor<DailyReadinessCheck>())
        var successes = 0
        for diagnostic in diagnostics {
            guard let check = checks.first(where: { $0.id == diagnostic.sessionId }) else {
                diagnostic.status = .failed
                diagnostic.detail = "The local readiness check no longer exists."
                continue
            }
            do {
                let outcome = try export(check: check, environment: environment)
                try SessionExportService.record(
                    outcome,
                    sessionId: check.id,
                    sessionKind: .adaptiveReadiness,
                    modelContext: modelContext
                )
                if outcome.status == .success { successes += 1 }
            } catch {
                try SessionExportService.recordFailure(
                    error,
                    sessionId: check.id,
                    sessionKind: .adaptiveReadiness,
                    modelContext: modelContext
                )
            }
        }
        try modelContext.save()
        return successes
    }
}

enum AdaptiveExportService {
    enum HydrationError: LocalizedError {
        case pendingModelChanges

        var errorDescription: String? {
            "Save pending changes before recovering Adaptive workouts."
        }
    }

    enum CompletedSessionRetryError: LocalizedError {
        case sessionMissing(UUID)
        case planMissing(UUID)
        case readinessMissing(UUID)

        var errorDescription: String? {
            switch self {
            case .sessionMissing(let id):
                return "Completed Adaptive session \(id.uuidString) is missing."
            case .planMissing(let id):
                return "Generated plan \(id.uuidString) is missing."
            case .readinessMissing(let id):
                return "Readiness check \(id.uuidString) is missing."
            }
        }
    }

    struct ReadinessResponseV2: Codable, Equatable {
        let muscle: String
        let soreness: String
        let connective_tissue_pain: String
        let eagerness: String?
    }

    struct ReadinessV2: Codable, Equatable {
        let check_id: String
        let local_date_key: String
        let time_zone_identifier: String
        let revision: Int
        let created_at: String
        let adaptive_program_id: String
        let adaptive_program_version: Int
        let systemic_eagerness: String?
        let responses: [ReadinessResponseV2]
    }

    struct SetV2: Codable, Equatable {
        let set_entry_id: String
        let set_index: Int
        let exercise_id: String
        let exercise_name: String
        let muscle: String
        let exercise_type: String
        let equipment: String
        let numericWeight: Double
        let gripper_model: String?
        let load_encoding: String?
        let reps: Int
        let is_locked: Bool
        let locked_at: String?
        var weight: Double { gripper_model.flatMap(GripperLoadPresentation.legacyValue) ?? numericWeight }
        enum CodingKeys: String, CodingKey {
            case set_entry_id, set_index, exercise_id, exercise_name, muscle, exercise_type, equipment
            case numericWeight = "weight", gripper_model, load_encoding, reps, is_locked, locked_at
        }
        init(set_entry_id: String, set_index: Int, exercise_id: String, exercise_name: String,
             muscle: String, exercise_type: String, equipment: String, weight: Double, reps: Int,
             is_locked: Bool, locked_at: String?, gripperModel: String? = nil) {
            self.set_entry_id = set_entry_id; self.set_index = set_index; self.exercise_id = exercise_id
            self.exercise_name = exercise_name; self.muscle = muscle; self.exercise_type = exercise_type
            self.equipment = equipment; self.reps = reps; self.is_locked = is_locked; self.locked_at = locked_at
            let token = gripperModel ?? (GripperLoadPresentation.applies(exerciseId: UUID(uuidString: exercise_id), name: exercise_name)
                ? GripperLoadPresentation.modelLabel(weight) : nil)
            self.gripper_model = token; self.numericWeight = token == nil ? weight : 0
            self.load_encoding = token == nil ? nil : GripperLoadPresentation.semanticEncoding
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            set_entry_id = try c.decode(String.self, forKey: .set_entry_id)
            set_index = try c.decode(Int.self, forKey: .set_index)
            exercise_id = try c.decode(String.self, forKey: .exercise_id)
            exercise_name = try c.decode(String.self, forKey: .exercise_name)
            muscle = try c.decode(String.self, forKey: .muscle)
            exercise_type = try c.decode(String.self, forKey: .exercise_type)
            equipment = try c.decode(String.self, forKey: .equipment)
            numericWeight = try c.decode(Double.self, forKey: .numericWeight)
            gripper_model = try c.decodeIfPresent(String.self, forKey: .gripper_model)
            load_encoding = try c.decodeIfPresent(String.self, forKey: .load_encoding)
            reps = try c.decode(Int.self, forKey: .reps)
            is_locked = try c.decode(Bool.self, forKey: .is_locked)
            locked_at = try c.decodeIfPresent(String.self, forKey: .locked_at)
            try GripperLoadPresentation.validatePayload(model: gripper_model, encoding: load_encoding, numericWeight: numericWeight)
        }
    }

    struct ExerciseV2: Codable, Equatable {
        let snapshot_id: String
        let occurrence_id: String
        let position: Int
        let exercise_id: String
        let exercise_name: String
        let primary_muscle: String
        let secondary_muscle: String?
        let difficulty: String
        let prescribed_set_count: Int
        let resistance_profile: ResistanceProfilePayload?
        let sets: [SetV2]
    }

    struct ComplexV2: Codable, Equatable {
        let snapshot_id: String
        let definition_id: String
        let version: Int
        let position: Int
        let name: String
        let primary_muscle: String
        let reason_codes: [String]
        let exercises: [ExerciseV2]
    }

    struct PlanV2: Codable, Equatable {
        let plan_id: String
        let local_date_key: String
        let time_zone_identifier: String
        let created_at: String
        let frozen_at: String?
        let adaptive_program_id: String
        let adaptive_program_version: Int
        let readiness_check_id: String
        let planner_version: Int
        let reason_codes: [String]
        let complexes: [ComplexV2]
    }

    struct OverrideV2: Codable, Equatable {
        let override_id: String
        let planned_complex_id: String?
        let occurrence_id: String?
        let kind: String
        let muscle: String?
        let original_exercise_id: String?
        let replacement_exercise_id: String?
        let reason_code: String
        let created_at: String
    }

    struct FeedbackV2: Codable, Equatable {
        let feedback_id: String
        let planned_complex_id: String
        let rating: String
        let created_at: String
    }

    struct PayloadV2: Codable, Equatable {
        let schema_version: Int?
        let workout_kind: String?
        let session_id: String
        let date: String
        let readiness: ReadinessV2
        let plan: PlanV2
        let overrides: [OverrideV2]
        let feedback: [FeedbackV2]
    }

    static func makePayload(
        plan: GeneratedWorkoutPlan,
        session: AdaptiveWorkoutSession,
        readiness: DailyReadinessCheck,
        setEntries: [AdaptiveSetEntry],
        exercises: [Exercise],
        overrides: [AdaptiveOverrideEvent],
        feedback: [ComplexFeedback],
        resistanceProfiles: [ExerciseResistanceProfile] = []
    ) -> PayloadV2 {
        let exerciseById = Dictionary(uniqueKeysWithValues: exercises.map { ($0.id, $0) })
        let iso = ISO8601DateFormatter()
        let complexes = plan.complexes.sorted { $0.position < $1.position }.map { complex in
            ComplexV2(
                snapshot_id: complex.id.uuidString,
                definition_id: complex.sourceDefinitionId.uuidString,
                version: complex.sourceVersion,
                position: complex.position,
                name: complex.name,
                primary_muscle: complex.primaryMuscle.rawValue,
                reason_codes: complex.reasonCodes,
                exercises: complex.exercises.sorted { $0.position < $1.position }.map { snapshot in
                    let rows = setEntries
                        .filter {
                            $0.adaptiveSessionId == session.id
                                && $0.occurrenceId == snapshot.occurrenceId
                                && $0.isLocked
                                && $0.reps > 0
                        }
                        .sorted { $0.setIndex < $1.setIndex }
                        .map { row -> SetV2 in
                            let actual = exerciseById[row.exerciseId]
                            return SetV2(
                                set_entry_id: row.id.uuidString,
                                set_index: row.setIndex,
                                exercise_id: row.exerciseId.uuidString,
                                exercise_name: actual?.name ?? snapshot.exerciseName,
                                muscle: (actual?.primaryMuscle ?? snapshot.primaryMuscle).rawValue,
                                exercise_type: (actual?.type ?? .isolation).rawValue,
                                equipment: (actual?.equipment ?? .cable).rawValue,
                                weight: row.weight,
                                reps: row.reps,
                                is_locked: row.isLocked,
                                locked_at: row.lockedAt.map(iso.string), gripperModel: row.gripperModel
                            )
                        }
                    return ExerciseV2(
                        snapshot_id: snapshot.id.uuidString,
                        occurrence_id: snapshot.occurrenceId.uuidString,
                        position: snapshot.position,
                        exercise_id: snapshot.exerciseId.uuidString,
                        exercise_name: snapshot.exerciseName,
                        primary_muscle: snapshot.primaryMuscle.rawValue,
                        secondary_muscle: snapshot.secondaryMuscle?.rawValue,
                        difficulty: snapshot.difficulty.rawValue,
                        prescribed_set_count: snapshot.prescribedSetCount,
                        resistance_profile: (try? ResistanceProfileService.profile(
                            workoutKind: .adaptive,
                            sessionId: session.id,
                            exerciseId: rows.first.flatMap { UUID(uuidString: $0.exercise_id) }
                                ?? snapshot.exerciseId,
                            occurrenceId: snapshot.occurrenceId,
                            in: resistanceProfiles
                        )).flatMap(ResistanceProfileService.value).map(ResistanceProfilePayload.init),
                        sets: rows
                    )
                }
            )
        }
        return PayloadV2(
            schema_version: 4,
            workout_kind: "adaptive",
            session_id: session.id.uuidString,
            date: iso.string(from: session.finishedAt ?? .now),
            readiness: ReadinessV2(
                check_id: readiness.id.uuidString,
                local_date_key: readiness.localDateKey,
                time_zone_identifier: readiness.timeZoneIdentifier,
                revision: readiness.revision,
                created_at: iso.string(from: readiness.createdAt),
                adaptive_program_id: readiness.adaptiveProgramId.uuidString,
                adaptive_program_version: readiness.adaptiveProgramVersion,
                systemic_eagerness: readiness.systemicEagerness?.rawValue,
                responses: readiness.responses.sorted { $0.muscle.rawValue < $1.muscle.rawValue }.map {
                    ReadinessResponseV2(
                        muscle: $0.muscle.rawValue,
                        soreness: $0.soreness.rawValue,
                        connective_tissue_pain: $0.connectiveTissuePain.rawValue,
                        eagerness: $0.eagerness?.rawValue
                    )
                }
            ),
            plan: PlanV2(
                plan_id: plan.id.uuidString,
                local_date_key: plan.localDateKey,
                time_zone_identifier: plan.timeZoneIdentifier,
                created_at: iso.string(from: plan.createdAt),
                frozen_at: plan.frozenAt.map(iso.string),
                adaptive_program_id: plan.adaptiveProgramId.uuidString,
                adaptive_program_version: plan.adaptiveProgramVersion,
                readiness_check_id: plan.readinessCheckId.uuidString,
                planner_version: plan.plannerVersion,
                reason_codes: plan.reasonCodes,
                complexes: complexes
            ),
            overrides: overrides.filter { $0.generatedPlanId == plan.id }.map {
                OverrideV2(
                    override_id: $0.id.uuidString,
                    planned_complex_id: $0.plannedComplexId?.uuidString,
                    occurrence_id: $0.occurrenceId?.uuidString,
                    kind: $0.kind.rawValue,
                    muscle: $0.muscle?.rawValue,
                    original_exercise_id: $0.originalExerciseId?.uuidString,
                    replacement_exercise_id: $0.replacementExerciseId?.uuidString,
                    reason_code: $0.reasonCode,
                    created_at: iso.string(from: $0.createdAt)
                )
            },
            feedback: feedback.filter { $0.generatedPlanId == plan.id }.map {
                FeedbackV2(
                    feedback_id: $0.id.uuidString,
                    planned_complex_id: $0.plannedComplexId.uuidString,
                    rating: $0.rating.rawValue,
                    created_at: iso.string(from: $0.createdAt)
                )
            }
        )
    }

    static func encode(_ payload: PayloadV2) throws -> Data {
        try JSONEncoder.pretty.encode(payload)
    }

    static func decode(_ data: Data) -> PayloadV2? {
        guard let payload = try? JSONDecoder().decode(PayloadV2.self, from: data),
              [2, 3, 4].contains(payload.schema_version),
              payload.workout_kind == "adaptive" else { return nil }
        return payload
    }

    @discardableResult
    static func export(
        plan: GeneratedWorkoutPlan,
        session: AdaptiveWorkoutSession,
        readiness: DailyReadinessCheck,
        setEntries: [AdaptiveSetEntry],
        exercises: [Exercise],
        overrides: [AdaptiveOverrideEvent],
        feedback: [ComplexFeedback],
        resistanceProfiles: [ExerciseResistanceProfile] = [],
        requireICloudMirror: Bool = false,
        environment: SessionExportService.ExportEnvironment = .live()
    ) throws -> SessionExportService.ExportWriteOutcome {
        let snapshot = try prepareExport(
            plan: plan, session: session, readiness: readiness, setEntries: setEntries,
            exercises: exercises, overrides: overrides, feedback: feedback,
            resistanceProfiles: resistanceProfiles
        )
        return try SessionExportService.writeCompletedExport(
            snapshot, requireICloudMirror: requireICloudMirror, environment: environment
        )
    }

    @discardableResult
    static func prepareExport(
        plan: GeneratedWorkoutPlan,
        session: AdaptiveWorkoutSession,
        readiness: DailyReadinessCheck,
        setEntries: [AdaptiveSetEntry],
        exercises: [Exercise],
        overrides: [AdaptiveOverrideEvent],
        feedback: [ComplexFeedback],
        resistanceProfiles: [ExerciseResistanceProfile] = []
    ) throws -> SessionExportService.CompletedExportSnapshot {
        let payload = makePayload(
            plan: plan,
            session: session,
            readiness: readiness,
            setEntries: setEntries,
            exercises: exercises,
            overrides: overrides,
            feedback: feedback,
            resistanceProfiles: resistanceProfiles
        )
        let data = try encode(payload)
        let stamp = exportFilenameDateFormatter.string(from: session.finishedAt ?? .now)
        return SessionExportService.CompletedExportSnapshot(
            data: data, sessionId: session.id, filename: "workout-\(stamp)-\(session.id.uuidString).json"
        )
    }

    @MainActor
    @discardableResult
    static func exportAndTrack(
        plan: GeneratedWorkoutPlan,
        session: AdaptiveWorkoutSession,
        readiness: DailyReadinessCheck,
        setEntries: [AdaptiveSetEntry],
        exercises: [Exercise],
        overrides: [AdaptiveOverrideEvent],
        feedback: [ComplexFeedback],
        resistanceProfiles: [ExerciseResistanceProfile] = [],
        requireICloudMirror: Bool,
        modelContext: ModelContext,
        environment: SessionExportService.ExportEnvironment = .live()
    ) throws -> SessionExportService.ExportWriteOutcome {
        do {
            let outcome = try export(
                plan: plan,
                session: session,
                readiness: readiness,
                setEntries: setEntries,
                exercises: exercises,
                overrides: overrides,
                feedback: feedback,
                resistanceProfiles: resistanceProfiles,
                requireICloudMirror: requireICloudMirror,
                environment: environment
            )
            session.exportStatus = outcome.status
            try SessionExportService.record(
                outcome,
                sessionId: session.id,
                sessionKind: .adaptive,
                modelContext: modelContext
            )
            if outcome.status != .success { SessionExportService.scheduleBackgroundExportRetry() }
            return outcome
        } catch {
            session.exportStatus = .failed
            try SessionExportService.recordFailure(
                error,
                sessionId: session.id,
                sessionKind: .adaptive,
                modelContext: modelContext
            )
            SessionExportService.scheduleBackgroundExportRetry()
            throw error
        }
    }



    @MainActor
    static func retryPendingExports(
        modelContext: ModelContext,
        environment: SessionExportService.ExportEnvironment = .live()
    ) throws -> Int {
        let sessions = try modelContext.fetch(FetchDescriptor<AdaptiveWorkoutSession>())
            .filter { $0.status == .completed && $0.exportStatus != .success }
        guard !sessions.isEmpty else { return 0 }
        let plans = try modelContext.fetch(FetchDescriptor<GeneratedWorkoutPlan>())
        let checks = try modelContext.fetch(FetchDescriptor<DailyReadinessCheck>())
        let entries = try modelContext.fetch(FetchDescriptor<AdaptiveSetEntry>())
        let exercises = try modelContext.fetch(FetchDescriptor<Exercise>())
        let overrides = try modelContext.fetch(FetchDescriptor<AdaptiveOverrideEvent>())
        let feedback = try modelContext.fetch(FetchDescriptor<ComplexFeedback>())
        let resistanceProfiles = try modelContext.fetch(FetchDescriptor<ExerciseResistanceProfile>())
        for session in sessions {
            guard let plan = plans.first(where: { $0.id == session.generatedPlanId }),
                  let check = checks.first(where: { $0.id == plan.readinessCheckId }) else {
                session.exportStatus = .failed
                continue
            }
            do {
                _ = try exportAndTrack(
                    plan: plan,
                    session: session,
                    readiness: check,
                    setEntries: entries,
                    exercises: exercises,
                    overrides: overrides,
                    feedback: feedback,
                    resistanceProfiles: resistanceProfiles,
                    requireICloudMirror: true,
                    modelContext: modelContext,
                    environment: environment
                )
            } catch {
                session.exportStatus = .failed
            }
        }
        return sessions.filter { $0.exportStatus == .success }.count
    }

    @MainActor
    fileprivate static func preparedCompletedSession(
        sessionId: UUID, modelContext: ModelContext
    ) throws -> SessionExportService.CompletedExportSnapshot {
        let sessions = try modelContext.fetch(FetchDescriptor<AdaptiveWorkoutSession>())
        guard let session = sessions.first(where: {
            $0.id == sessionId && $0.status == .completed
        }) else {
            throw CompletedSessionRetryError.sessionMissing(sessionId)
        }
        let plans = try modelContext.fetch(FetchDescriptor<GeneratedWorkoutPlan>())
        guard let plan = plans.first(where: { $0.id == session.generatedPlanId }) else {
            throw CompletedSessionRetryError.planMissing(session.generatedPlanId)
        }
        let checks = try modelContext.fetch(FetchDescriptor<DailyReadinessCheck>())
        guard let readiness = checks.first(where: { $0.id == plan.readinessCheckId }) else {
            throw CompletedSessionRetryError.readinessMissing(plan.readinessCheckId)
        }
        let entries = try modelContext.fetch(FetchDescriptor<AdaptiveSetEntry>())
        let exercises = try modelContext.fetch(FetchDescriptor<Exercise>())
        let overrides = try modelContext.fetch(FetchDescriptor<AdaptiveOverrideEvent>())
        let feedback = try modelContext.fetch(FetchDescriptor<ComplexFeedback>())
        let resistanceProfiles = try modelContext.fetch(FetchDescriptor<ExerciseResistanceProfile>())
        return try prepareExport(
            plan: plan, session: session, readiness: readiness,
            setEntries: entries, exercises: exercises, overrides: overrides,
            feedback: feedback, resistanceProfiles: resistanceProfiles
        )
    }

    /// Retries exactly one completed Adaptive session. Explicit live-data
    /// repairs use this instead of the broad background retry so unrelated
    /// pending export rows and diagnostics remain untouched.
    @MainActor
    @discardableResult
    static func retryCompletedSessionExport(
        sessionId: UUID,
        modelContext: ModelContext,
        environment: SessionExportService.ExportEnvironment = .live()
    ) throws -> SessionExportService.ExportWriteOutcome {
        let sessions = try modelContext.fetch(FetchDescriptor<AdaptiveWorkoutSession>())
        guard let session = sessions.first(where: {
            $0.id == sessionId && $0.status == .completed
        }) else {
            throw CompletedSessionRetryError.sessionMissing(sessionId)
        }
        let plans = try modelContext.fetch(FetchDescriptor<GeneratedWorkoutPlan>())
        guard let plan = plans.first(where: { $0.id == session.generatedPlanId }) else {
            throw CompletedSessionRetryError.planMissing(session.generatedPlanId)
        }
        let checks = try modelContext.fetch(FetchDescriptor<DailyReadinessCheck>())
        guard let readiness = checks.first(where: { $0.id == plan.readinessCheckId }) else {
            throw CompletedSessionRetryError.readinessMissing(plan.readinessCheckId)
        }
        let entries = try modelContext.fetch(FetchDescriptor<AdaptiveSetEntry>())
        let exercises = try modelContext.fetch(FetchDescriptor<Exercise>())
        let overrides = try modelContext.fetch(FetchDescriptor<AdaptiveOverrideEvent>())
        let feedback = try modelContext.fetch(FetchDescriptor<ComplexFeedback>())
        let resistanceProfiles = try modelContext.fetch(FetchDescriptor<ExerciseResistanceProfile>())
        do {
            let payloadData = try encode(
                makePayload(
                    plan: plan,
                    session: session,
                    readiness: readiness,
                    setEntries: entries,
                    exercises: exercises,
                    overrides: overrides,
                    feedback: feedback,
                    resistanceProfiles: resistanceProfiles
                )
            )
            try SessionExportService.replaceExistingWorkoutExportCopies(
                data: payloadData,
                sessionId: sessionId,
                environment: environment
            )
            let outcome = try exportAndTrack(
                plan: plan,
                session: session,
                readiness: readiness,
                setEntries: entries,
                exercises: exercises,
                overrides: overrides,
                feedback: feedback,
                resistanceProfiles: resistanceProfiles,
                requireICloudMirror: true,
                modelContext: modelContext,
                environment: environment
            )
            try modelContext.save()
            return outcome
        } catch {
            try? modelContext.save()
            throw error
        }
    }

    static let payloadFileCache = ExportFileDecodeCache<PayloadV2> { data, _ in decode(data) }

    static func loadPayloads(environment: SessionExportService.ExportEnvironment = .live()) -> [PayloadV2] {
        let found = payloadFileCache.values(in: environment.exportDirectories)
        return Dictionary(grouping: found, by: \.session_id).compactMap { _, copies in copies.first }
    }

    @MainActor
    @discardableResult
    static func hydrateAvailableExports(modelContext: ModelContext) throws -> Int {
        var count = 0
        for payload in loadPayloads() {
            if try hydrate(payload, modelContext: modelContext) { count += 1 }
        }
        return count
    }

    @MainActor
    @discardableResult
    static func hydrate(
        _ payload: PayloadV2,
        modelContext: ModelContext
    ) throws -> Bool {
        guard !modelContext.hasChanges else { throw HydrationError.pendingModelChanges }
        do {
            let recovered = try hydrateInCleanContext(payload, modelContext: modelContext)
            if !recovered { modelContext.rollback() }
            return recovered
        } catch {
            modelContext.processPendingChanges()
            modelContext.rollback()
            throw error
        }
    }

    @MainActor
    private static func hydrateInCleanContext(
        _ payload: PayloadV2,
        modelContext: ModelContext
    ) throws -> Bool {
        guard let sessionId = UUID(uuidString: payload.session_id),
              let planId = UUID(uuidString: payload.plan.plan_id),
              let checkId = UUID(uuidString: payload.readiness.check_id),
              let programId = UUID(uuidString: payload.plan.adaptive_program_id),
              let finishedAt = SessionExportService.parseExportDate(payload.date) else { return false }
        let existing = try modelContext.fetch(FetchDescriptor<AdaptiveWorkoutSession>())
        guard !existing.contains(where: { $0.id == sessionId }) else { return false }

        let currentExercises = try modelContext.fetch(FetchDescriptor<Exercise>())
        var exerciseById = Dictionary(uniqueKeysWithValues: currentExercises.map { ($0.id, $0) })
        func resolvedExercise(_ set: SetV2) -> Exercise? {
            guard let exportedId = UUID(uuidString: set.exercise_id),
                  let muscle = MuscleGroup(rawValue: set.muscle) else { return nil }
            if let found = exerciseById[exportedId] { return found }
            if let found = CompactExerciseName.resolve(set.exercise_name, in: Array(exerciseById.values)) { return found }
            guard !exerciseById.values.contains(where: { CompactExerciseName.key($0.name) == CompactExerciseName.key(set.exercise_name) }) else { return nil }
            let created = Exercise(
                id: exportedId,
                name: CompactExerciseName.display(set.exercise_name),
                primaryMuscle: muscle,
                type: ExerciseType(rawValue: set.exercise_type) ?? .isolation,
                equipment: EquipmentType(rawValue: set.equipment) ?? .cable
            )
            modelContext.insert(created)
            exerciseById[created.id] = created
            return created
        }

        let systemicEagerness = payload.readiness.systemic_eagerness.flatMap(EagernessLevel.init(rawValue:))
        guard payload.readiness.systemic_eagerness == nil || systemicEagerness != nil else { return false }
        let responses = payload.readiness.responses.compactMap { response -> AdaptiveReadinessResponse? in
            guard let muscle = MuscleGroup(rawValue: response.muscle),
                  let soreness = SorenessLevel.decodeStoredOrExportedValue(response.soreness),
                  let pain = ConnectiveTissuePainLevel(rawValue: response.connective_tissue_pain) else {
                return nil
            }
            let eagerness = response.eagerness.flatMap(EagernessLevel.init(rawValue:))
            guard response.eagerness == nil || eagerness != nil else { return nil }
            return AdaptiveReadinessResponse(
                muscle: muscle,
                soreness: soreness,
                connectiveTissuePain: pain,
                eagerness: eagerness
            )
        }
        guard responses.count == payload.readiness.responses.count else { return false }
        let check = DailyReadinessCheck(
            id: checkId,
            localDateKey: payload.readiness.local_date_key,
            timeZoneIdentifier: payload.readiness.time_zone_identifier,
            revision: payload.readiness.revision,
            createdAt: SessionExportService.parseExportDate(payload.readiness.created_at) ?? finishedAt,
            adaptiveProgramId: UUID(uuidString: payload.readiness.adaptive_program_id) ?? programId,
            adaptiveProgramVersion: payload.readiness.adaptive_program_version,
            systemicEagerness: systemicEagerness,
            responses: responses
        )
        modelContext.insert(check)

        var recoveredEntries: [AdaptiveSetEntry] = []
        var recoveredProfiles: [ExerciseResistanceProfile] = []
        let complexes = payload.plan.complexes.sorted { $0.position < $1.position }.compactMap { item -> PlannedComplexSnapshot? in
            guard let snapshotId = UUID(uuidString: item.snapshot_id),
                  let definitionId = UUID(uuidString: item.definition_id),
                  let muscle = MuscleGroup(rawValue: item.primary_muscle) else { return nil }
            let exerciseSnapshots = item.exercises.sorted { $0.position < $1.position }.compactMap { exercise -> PlannedExerciseSnapshot? in
                guard let snapshotId = UUID(uuidString: exercise.snapshot_id),
                      let occurrenceId = UUID(uuidString: exercise.occurrence_id),
                      let exportedExerciseId = UUID(uuidString: exercise.exercise_id),
                      let primary = MuscleGroup(rawValue: exercise.primary_muscle),
                      let difficulty = MovementDifficulty(rawValue: exercise.difficulty) else { return nil }
                var localExerciseId = exerciseById[exportedExerciseId]?.id
                for row in exercise.sets {
                    guard let actual = resolvedExercise(row),
                          let rowId = UUID(uuidString: row.set_entry_id) else { return nil }
                    localExerciseId = localExerciseId ?? actual.id
                    recoveredEntries.append(
                        AdaptiveSetEntry(
                            id: rowId,
                            adaptiveSessionId: sessionId,
                            occurrenceId: occurrenceId,
                            exerciseId: actual.id,
                            setIndex: row.set_index,
                            weight: row.weight,
                            reps: row.reps,
                            isLocked: row.is_locked,
                            lockedAt: row.locked_at.flatMap(SessionExportService.parseExportDate),
                            loadExerciseName: actual.name, gripperModel: row.gripper_model
                        )
                    )
                }
                if let value = exercise.resistance_profile?.value {
                    recoveredProfiles.append(
                        ExerciseResistanceProfile(
                            workoutKind: .adaptive,
                            sessionId: sessionId,
                            exerciseId: localExerciseId ?? exportedExerciseId,
                            occurrenceId: occurrenceId,
                            resistanceSource: value.resistanceSource,
                            chainType: value.chainType,
                            chainPercent: value.chainPercent,
                            eccentricPercent: value.eccentricPercent,
                            chainPounds: value.chainPounds,
                            eccentricPounds: value.eccentricPounds,
                            frozenAt: finishedAt,
                            createdAt: finishedAt,
                            updatedAt: finishedAt
                        )
                    )
                }
                return PlannedExerciseSnapshot(
                    id: snapshotId,
                    occurrenceId: occurrenceId,
                    position: exercise.position,
                    exerciseId: localExerciseId ?? exportedExerciseId,
                    exerciseName: exercise.exercise_name,
                    primaryMuscle: primary,
                    secondaryMuscle: exercise.secondary_muscle.flatMap(MuscleGroup.init(rawValue:)),
                    difficulty: difficulty,
                    prescribedSetCount: exercise.prescribed_set_count
                )
            }
            guard exerciseSnapshots.count == item.exercises.count else { return nil }
            return PlannedComplexSnapshot(
                id: snapshotId,
                sourceDefinitionId: definitionId,
                sourceVersion: item.version,
                position: item.position,
                name: item.name,
                primaryMuscle: muscle,
                reasonCodes: item.reason_codes,
                exercises: exerciseSnapshots
            )
        }
        guard complexes.count == payload.plan.complexes.count else { return false }
        let plan = GeneratedWorkoutPlan(
            id: planId,
            localDateKey: payload.plan.local_date_key,
            timeZoneIdentifier: payload.plan.time_zone_identifier,
            createdAt: SessionExportService.parseExportDate(payload.plan.created_at) ?? finishedAt,
            frozenAt: payload.plan.frozen_at.flatMap(SessionExportService.parseExportDate),
            status: .completed,
            adaptiveProgramId: programId,
            adaptiveProgramVersion: payload.plan.adaptive_program_version,
            readinessCheckId: checkId,
            plannerVersion: payload.plan.planner_version,
            reasonCodes: payload.plan.reason_codes,
            sessionId: sessionId,
            complexes: complexes
        )
        modelContext.insert(plan)
        modelContext.insert(
            AdaptiveWorkoutSession(
                id: sessionId,
                generatedPlanId: planId,
                createdAt: SessionExportService.parseExportDate(payload.plan.created_at) ?? finishedAt,
                finishedAt: finishedAt,
                status: .completed,
                exportStatus: .pending
            )
        )
        recoveredEntries.forEach(modelContext.insert)
        recoveredProfiles.forEach(modelContext.insert)
        for item in payload.overrides {
            guard let id = UUID(uuidString: item.override_id),
                  let kind = AdaptiveOverrideKind(rawValue: item.kind) else { continue }
            modelContext.insert(
                AdaptiveOverrideEvent(
                    id: id,
                    generatedPlanId: planId,
                    plannedComplexId: item.planned_complex_id.flatMap(UUID.init(uuidString:)),
                    occurrenceId: item.occurrence_id.flatMap(UUID.init(uuidString:)),
                    kind: kind,
                    muscle: item.muscle.flatMap(MuscleGroup.init(rawValue:)),
                    originalExerciseId: item.original_exercise_id.flatMap(UUID.init(uuidString:)),
                    replacementExerciseId: item.replacement_exercise_id.flatMap(UUID.init(uuidString:)),
                    reasonCode: item.reason_code,
                    createdAt: SessionExportService.parseExportDate(item.created_at) ?? finishedAt
                )
            )
        }
        for item in payload.feedback {
            guard let id = UUID(uuidString: item.feedback_id),
                  let complexId = UUID(uuidString: item.planned_complex_id),
                  let rating = ComplexFeedbackRating(rawValue: item.rating) else { continue }
            modelContext.insert(
                ComplexFeedback(
                    id: id,
                    generatedPlanId: planId,
                    plannedComplexId: complexId,
                    rating: rating,
                    createdAt: SessionExportService.parseExportDate(item.created_at) ?? finishedAt
                )
            )
        }
        try modelContext.save()
        return true
    }

    private static let exportFilenameDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()
}

private extension JSONEncoder {
    static let pretty: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}

/// Serial file writer; only immutable value payloads leave the model actor.
private actor CompletedWorkoutExportWriter {
    static let shared = CompletedWorkoutExportWriter()

    func exportPresence() -> (local: Set<UUID>, iCloud: Set<UUID>?) {
        SessionExportService.exportPresenceBySessionID()
    }

    func write(
        _ snapshot: SessionExportService.CompletedExportSnapshot,
        requireICloudMirror: Bool,
        environment: SessionExportService.ExportEnvironment
    ) throws -> SessionExportService.ExportWriteOutcome {
        try SessionExportService.writeCompletedExport(
            snapshot, requireICloudMirror: requireICloudMirror, environment: environment
        )
    }
}

/// Workout export files are immutable once written, but several screens used
/// to re-read and re-decode every one of them on the main thread each time
/// they needed exported history (for example on every added set). This keeps
/// each file's decoded value until its size or modification date changes, so
/// a rewritten or newly downloaded file is always decoded afresh.
final class ExportFileDecodeCache<Value>: @unchecked Sendable {
    private struct Stamp: Equatable {
        let modifiedAt: Date
        let size: Int
    }

    private let lock = NSLock()
    private var storage: [URL: (stamp: Stamp, value: Value?)] = [:]
    private let decode: (Data, URL) -> Value?

    init(decode: @escaping (Data, URL) -> Value?) {
        self.decode = decode
    }

    /// Decoded `workout-*.json` files in directory order. Unreadable or
    /// undecodable files are skipped, exactly as an uncached read would.
    func values(in directories: [URL]) -> [Value] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        var results: [Value] = []
        for directory in directories {
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for fileURL in urls where fileURL.pathExtension == "json" && fileURL.lastPathComponent.hasPrefix("workout-") {
                if let value = value(for: fileURL, keys: Set(keys)) {
                    results.append(value)
                }
            }
        }
        return results
    }

    func removeAll() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }

    private func value(for fileURL: URL, keys: Set<URLResourceKey>) -> Value? {
        let resource = try? fileURL.resourceValues(forKeys: keys)
        let stamp = resource.flatMap { values -> Stamp? in
            guard let modifiedAt = values.contentModificationDate,
                  let size = values.fileSize else { return nil }
            return Stamp(modifiedAt: modifiedAt, size: size)
        }
        if let stamp {
            lock.lock()
            let cached = storage[fileURL]
            lock.unlock()
            if let cached, cached.stamp == stamp {
                return cached.value
            }
        }
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoded = decode(data, fileURL)
        if let stamp {
            lock.lock()
            storage[fileURL] = (stamp, decoded)
            lock.unlock()
        }
        return decoded
    }
}

extension SessionExportService {
    static let exportPayloadCache = ExportFileDecodeCache<ExportPayload> { data, fileURL in
        decodeExportPayload(data: data, fileURL: fileURL)
    }
}
