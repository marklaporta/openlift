import SwiftUI
import SwiftData
import BackgroundTasks

@main
struct OpenLiftApp: App {
    private static let schema = Schema(versionedSchema: OpenLiftSchemaV16.self)

    private static let startup: OpenLiftContainerStartup = {
        AppRuntime.prepareForUITesting()

        if AppRuntime.isUITesting {
            let container: ModelContainer
            if AppRuntime.isSeatedShrugActivationUITesting || AppRuntime.isSideDeltActivationUITesting {
                let token = AppRuntime.isSideDeltActivationUITesting
                    ? (ProcessInfo.processInfo.environment["OPENLIFT_SIDE_DELT_UI_ID"].flatMap(UUID.init(uuidString:)) ?? UUID()).uuidString
                    : UUID().uuidString
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("OpenLift-RevisionUI-\(token)")
                do {
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    container = try ModelContainer(for: schema, migrationPlan: OpenLiftSchemaMigrationPlan.self,
                        configurations: [ModelConfiguration("ShrugUI", schema: schema,
                            url: root.appendingPathComponent("default.store"), cloudKitDatabase: .none)])
                } catch { fatalError("Unable to create the isolated shrug UI fixture: \(error)") }
            } else {
                container = OpenLiftModelContainerFactory.makeInMemory(schema: schema)
            }
            let hasSideDeltFixture = AppRuntime.isSideDeltActivationUITesting
                && ((try? ModelContext(container).fetchCount(FetchDescriptor<ActiveCycleInstance>())) ?? 0) > 0
            if AppRuntime.shouldPrepareClusteredProgramRollout && !hasSideDeltFixture {
                let modelContext = ModelContext(container)
                _ = try? BootstrapDataService.prepareClusteredProgramRollout(
                    modelContext: modelContext,
                    clusteredDraftBackupConfirmed: true
                )
                if AppRuntime.shouldPrepareSeatedShrugClusterRevision || AppRuntime.isSeatedShrugActivationUITesting || AppRuntime.isSideDeltActivationUITesting {
                    _ = try? BootstrapDataService.prepareSeptember2026ClusterRevision(modelContext: modelContext, backupConfirmed: true)
                }
                if AppRuntime.shouldPrepareSeatedShrugClusterRevision || AppRuntime.isSideDeltActivationUITesting {
                    _ = try? BootstrapDataService.prepareSeatedShrugClusterRevision(modelContext: modelContext, backupConfirmed: true)
                }
                if AppRuntime.isSideDeltActivationUITesting,
                   (ProcessInfo.processInfo.environment["OPENLIFT_SIDE_DELT_UI_ROWS"] == "1"
                    || ProcessInfo.processInfo.environment["OPENLIFT_SIDE_DELT_UI_ORDER"] == "1"
                    || ProcessInfo.processInfo.environment["OPENLIFT_CHEST_BACK_UI"] == "1") {
                    _ = try? BootstrapDataService.prepareSideDeltClusterRevision(modelContext: modelContext, backupConfirmed: true)
                    if ProcessInfo.processInfo.environment["OPENLIFT_CHEST_BACK_UI"] == "1" {
                        for (index, item) in FixedCycleClusterProgramService.recoveryMovements.enumerated() {
                            let exercise = Exercise(name: item.1, primaryMuscle: index % 2 == 0 ? .chest : .back,
                                type: index % 2 == 0 ? .isolation : .compound,
                                equipment: index < 2 ? .cable : .dumbbell)
                            exercise.id = item.0
                            modelContext.insert(exercise)
                        }
                        if ProcessInfo.processInfo.environment["OPENLIFT_CS_DB_ROW_UI"] == "1" {
                            let catalog = (try? modelContext.fetch(FetchDescriptor<Exercise>())) ?? []
                            for (name, targetID) in [("Helms Row", "45F7D9A2-52D5-4172-ACE7-78AEB5BF2C6F"), ("Chest Supported Row", "7C799565-C77C-4332-B5C8-F70EC9BC6B49")] {
                                guard let exercise = CompactExerciseName.resolve(name, in: catalog) else { continue }
                                let oldID = exercise.id
                                exercise.id = UUID(uuidString: targetID)!
                                for slot in (try? modelContext.fetch(FetchDescriptor<CycleSlot>())) ?? [] where slot.exerciseId == oldID { slot.exerciseId = exercise.id }
                                for entry in (try? modelContext.fetch(FetchDescriptor<RotationPoolEntry>())) ?? [] where entry.exerciseId == oldID { entry.exerciseId = exercise.id }
                            }
                        }
                        try? modelContext.save()
                        if ProcessInfo.processInfo.environment["OPENLIFT_ROW_PAIRING_UI"] == "1" {
                            let cable = Exercise(name: "SA CS Cable Row", primaryMuscle: .back, type: .compound, equipment: .cable)
                            cable.id = FixedCycleClusterProgramService.pairedCableRowID
                            modelContext.insert(cable)
                            try? modelContext.save()
                            _ = try? BootstrapDataService.prepareChestBackRevision(modelContext: modelContext, backupConfirmed: true)
                            modelContext.insert(ClusterExercisePreference(programVersionID: FixedCycleClusterProgramService.chestBackVersionID,
                                templateDayPosition: 1, slotPosition: 1, exerciseId: cable.id))
                            try? modelContext.save()
                            if ProcessInfo.processInfo.environment["OPENLIFT_BALANCED_UI"] == "1" {
                                _ = try? BootstrapDataService.applyChestBackRowPairingWithFreshBackup(modelContext: modelContext)
                                if ProcessInfo.processInfo.environment["OPENLIFT_QUAD_PHASE_UI"] == "1" {
                                    _ = try? BootstrapDataService.ensureExerciseCatalog(modelContext: modelContext)
                                    _ = try? BootstrapDataService.prepareBalancedRevision(modelContext: modelContext, backupConfirmed: true)
                                    let current = (try? modelContext.fetch(FetchDescriptor<ClusterRotationState>())) ?? []
                                    for state in current where state.programVersionID == FixedCycleClusterProgramService.balancedVersionID {
                                        state.positionIndex = state.clusterID == "cluster-3" ? 25 : 26
                                    }
                                    let catalog = (try? modelContext.fetch(FetchDescriptor<Exercise>())) ?? []
                                    if let leg = CompactExerciseName.resolve("Leg Extension", in: catalog) {
                                        modelContext.insert(ClusterExercisePreference(programVersionID: FixedCycleClusterProgramService.balancedVersionID,
                                            templateDayPosition: 5, slotPosition: 0, exerciseId: leg.id))
                                    }
                                    try? modelContext.save()
                                    if ProcessInfo.processInfo.environment["OPENLIFT_SYNCED_ARMS_UI"] == "1" {
                                        _ = try? BootstrapDataService.applyQuadPhaseWithFreshBackup(modelContext: modelContext)
                                        let overhead = Exercise(id: FixedCycleClusterProgramService.singleArmOverheadID, name: "Overhead SA Cable Extension", primaryMuscle: .triceps, type: .isolation, equipment: .cable)
                                        modelContext.insert(overhead)
                                        // The activation UI fixture has no fabricated prior occurrences.
                                        // Start its first completed upper cluster at zero so cold recovery
                                        // can verify an uninterrupted history. The real-store test owns 26/26/25.
                                        current.first { $0.programVersionID == FixedCycleClusterProgramService.balancedVersionID && $0.clusterID == "cluster-1" }?.positionIndex = 0
                                        try? modelContext.save()
                                        if ProcessInfo.processInfo.environment["OPENLIFT_SYNCED_ARMS_ROWS_UI"] == "1" {
                                            current.first { $0.programVersionID == FixedCycleClusterProgramService.balancedVersionID && $0.clusterID == "cluster-1" }?.positionIndex = 27
                                            try? modelContext.save()
                                            _ = try? BootstrapDataService.applySyncedArmsRevisionWithFreshBackup(modelContext: modelContext)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    let states = try? modelContext.fetch(FetchDescriptor<ClusterRotationState>())
                    states?.first { $0.programVersionID == FixedCycleClusterProgramService.sideDeltVersionID && $0.clusterID == "cluster-3" }?.positionIndex = (ProcessInfo.processInfo.environment["OPENLIFT_SIDE_DELT_UI_ORDER"] == "1"
                        || ProcessInfo.processInfo.environment["OPENLIFT_CHEST_BACK_UI"] == "1") ? 0 : 1
                    try? modelContext.save()
                    if ProcessInfo.processInfo.environment["OPENLIFT_SIDE_DELT_UI_ORDER"] == "1",
                       ProcessInfo.processInfo.environment["OPENLIFT_SIDE_DELT_UI_ROWS"] == "1" {
                        _ = try? BootstrapDataService.prepareSideDeltOrderRevision(modelContext: modelContext, backupConfirmed: true)
                    }
                }
            }
            if ProcessInfo.processInfo.environment["OPENLIFT_PROGRAM_IMPORT_UI"] == "1", !hasSideDeltFixture {
                let context = ModelContext(container)
                do {
                    _ = try BootstrapDataService.prepareSyncedArmsRevision(modelContext: context, backupConfirmed: true)
                    for state in try context.fetch(FetchDescriptor<ClusterRotationState>()) { state.positionIndex = 0 }
                    try context.save()
                    let package = try ProgramImportService.revisionStarter(context: context)
                    let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    try JSONEncoder().encode(package).write(to: directory.appendingPathComponent("OpenLift-Test-Revision.json"), options: .atomic)
                } catch { fatalError("Program import UI fixture failed: \(error)") }
            }
            #if DEBUG
            if ProcessInfo.processInfo.environment["OPENLIFT_MOVEMENT_HISTORY_UI"] == "1" {
                do { try MovementHistoryUITestFixture.seed(in: ModelContext(container)) }
                catch { fatalError("History UI fixture failed: \(error)") }
            }
            #endif
            if ProcessInfo.processInfo.environment["OPENLIFT_INPUT_HISTORY_UI"] == "1" {
                do { try WorkoutInputUITestFixture.seed(in: ModelContext(container)) }
                catch { fatalError("Input UI fixture failed: \(error)") }
            }
            return OpenLiftContainerStartup(
                container: container,
                issue: nil
            )
        }

        let configuration = ModelConfiguration(
            schema: schema,
            cloudKitDatabase: .none
        )
        let startup = OpenLiftModelContainerFactory.makePersistent(
            schema: schema,
            migrationPlan: OpenLiftSchemaMigrationPlan.self,
            configuration: configuration
        )
        if startup.issue == nil, AppRuntime.shouldPreparePushPullRollout {
            let modelContext = ModelContext(startup.container)
            do {
                let result = try BootstrapDataService.preparePushPullABRollout(
                    modelContext: modelContext,
                    archivedDraftsConfirmed: AppRuntime.archivedPushPullDraftsAreConfirmed
                )
                print(
                    "OPENLIFT_PUSH_PULL_ROLLOUT_RESULT applied=\(result.didApply) template=\(result.templateId) cycle=\(result.cycleId)"
                )
            } catch {
                print("OPENLIFT_PUSH_PULL_ROLLOUT_FAILED \(error.localizedDescription)")
            }
        }
        if startup.issue == nil, AppRuntime.shouldPrepareClusteredProgramRollout {
            let modelContext = ModelContext(startup.container)
            do {
                let result = try BootstrapDataService.prepareClusteredProgramRollout(
                    modelContext: modelContext,
                    clusteredDraftBackupConfirmed: AppRuntime.clusteredDraftBackupIsConfirmed
                )
                print(
                    "OPENLIFT_CLUSTERED_PROGRAM_ROLLOUT_RESULT applied=\(result.didApply) template=\(result.templateId) cycle=\(result.cycleId)"
                )
            } catch {
                print("OPENLIFT_CLUSTERED_PROGRAM_ROLLOUT_FAILED \(error.localizedDescription)")
            }
        }
        if startup.issue == nil, AppRuntime.shouldPrepareSeptember2026ClusterRevision {
            let context = ModelContext(startup.container)
            do {
                let result = try BootstrapDataService.prepareSeptember2026ClusterRevision(
                    modelContext: context,
                    backupConfirmed: AppRuntime.september2026ClusterRevisionBackupIsConfirmed
                )
                print("OPENLIFT_CLUSTERED_REVISION_RESULT applied=\(result.didApply) template=\(result.templateId) cycle=\(result.cycleId)")
                if try context.fetch(FetchDescriptor<Session>()).contains(where: { $0.id == BootstrapDataService.september5SafetyBarSessionID }) {
                    let export = try SessionExportService.retryCompletedSessionExport(sessionId: BootstrapDataService.september5SafetyBarSessionID, modelContext: context)
                    print("OPENLIFT_SAFETY_BAR_RENAME_EXPORT_RESULT status=\(export.status.rawValue) file=\(export.filename)")
                }
            } catch {
                print("OPENLIFT_CLUSTERED_REVISION_FAILED \(error.localizedDescription)")
            }
        }
        if startup.issue == nil, AppRuntime.shouldPrepareSeatedShrugClusterRevision {
            let context = ModelContext(startup.container)
            do {
                let result = try BootstrapDataService.prepareSeatedShrugClusterRevision(
                    modelContext: context, backupConfirmed: AppRuntime.seatedShrugRevisionBackupIsConfirmed)
                print("OPENLIFT_CLUSTERED_SHRUGS_RESULT applied=\(result.didApply) template=\(result.templateId) cycle=\(result.cycleId)")
                print("OPENLIFT_CLUSTERED_SHRUGS_AUDIT \(try BootstrapDataService.seatedShrugRevisionAudit(modelContext: context))")
            } catch {
                print("OPENLIFT_CLUSTERED_SHRUGS_FAILED \(error.localizedDescription)")
            }
        } else if startup.issue == nil, AppRuntime.shouldAuditSeatedShrugRevision {
            do {
                print("OPENLIFT_CLUSTERED_SHRUGS_AUDIT \(try BootstrapDataService.seatedShrugRevisionAudit(modelContext: ModelContext(startup.container)))")
            } catch {
                print("OPENLIFT_CLUSTERED_SHRUGS_AUDIT_FAILED \(error.localizedDescription)")
            }
        }
        if startup.issue == nil, AppRuntime.shouldMigrateGripperModels {
            do {
                let result = try GripperModelStorage.migrate(modelContext: ModelContext(startup.container))
                print("OPENLIFT_GRIPPER_MODELS applied=\(result.didApply) converted=\(result.converted) unknown=\(result.unknown) backup=\(result.backupURL?.lastPathComponent ?? "none")")
            } catch { print("OPENLIFT_GRIPPER_MODELS_FAILED \(error.localizedDescription)") }
        }
        if startup.issue == nil, AppRuntime.shouldConsolidateCSDBRow {
            do {
                let result = try BootstrapDataService.consolidateCSDBRow(modelContext: ModelContext(startup.container))
                print("OPENLIFT_CS_DB_ROW_CONSOLIDATION applied=\(result.didApply) backup=\(result.backupURL?.lastPathComponent ?? "none")")
            } catch { print("OPENLIFT_CS_DB_ROW_CONSOLIDATION_FAILED \(error.localizedDescription)") }
        }
        if startup.issue == nil, AppRuntime.shouldMergeDuplicateExercises {
            do {
                let result = try BootstrapDataService.consolidateDuplicateExercises(modelContext: ModelContext(startup.container))
                print("OPENLIFT_DUPLICATE_EXERCISE_MERGE applied=\(result.appliedMarkers.joined(separator: ",")) backup=\(result.backupURL?.lastPathComponent ?? "none")")
            } catch { print("OPENLIFT_DUPLICATE_EXERCISE_MERGE_FAILED \(error.localizedDescription)") }
        }
        if startup.issue == nil, AppRuntime.shouldRepairCSDBRowRecovery {
            do {
                let result = try BootstrapDataService.repairCSDBRowRecoveryDuplicates(modelContext: ModelContext(startup.container))
                print("OPENLIFT_CS_DB_ROW_RECOVERY_REPAIR applied=\(result.didApply) backup=\(result.backupURL?.lastPathComponent ?? "none")")
            } catch { print("OPENLIFT_CS_DB_ROW_RECOVERY_REPAIR_FAILED \(error.localizedDescription)") }
        }
        if startup.issue == nil, ProcessInfo.processInfo.arguments.contains("OPENLIFT_APPLY_BALANCED_ROTATION_2026_09_18") {
            do {
                let result = try BootstrapDataService.applyBalancedRevisionWithFreshBackup(modelContext: ModelContext(startup.container))
                print("OPENLIFT_BALANCED_REVISION applied=\(result.revision.didApply) backup=\(result.backupURL?.lastPathComponent ?? "none")")
            } catch { print("OPENLIFT_BALANCED_REVISION_FAILED \(error.localizedDescription)") }
        }
        if startup.issue == nil, ProcessInfo.processInfo.arguments.contains("OPENLIFT_APPLY_SYNCED_ARMS_2026_09_19") {
            do {
                let result = try BootstrapDataService.applySyncedArmsRevisionWithFreshBackup(modelContext: ModelContext(startup.container))
                print("OPENLIFT_SYNCED_ARMS applied=\(result.revision.didApply) backup=\(result.backupURL?.lastPathComponent ?? "none")")
            } catch { print("OPENLIFT_SYNCED_ARMS_FAILED \(error.localizedDescription)") }
        }
        if startup.issue == nil, ProcessInfo.processInfo.arguments.contains("OPENLIFT_APPLY_QUAD_PHASE_2026_09_19") {
            do {
                let result = try BootstrapDataService.applyQuadPhaseWithFreshBackup(modelContext: ModelContext(startup.container))
                print("OPENLIFT_QUAD_PHASE applied=\(result.didApply) backup=\(result.backupURL?.lastPathComponent ?? "none")")
            } catch { print("OPENLIFT_QUAD_PHASE_FAILED \(error.localizedDescription)") }
        }
        if startup.issue == nil, AppRuntime.shouldSwapChestBackRows {
            do {
                let result = try BootstrapDataService.applyChestBackRowPairingWithFreshBackup(modelContext: ModelContext(startup.container))
                print("OPENLIFT_CHEST_BACK_ROW_PAIRING applied=\(result.didApply) backup=\(result.backupURL?.lastPathComponent ?? "none")")
            } catch { print("OPENLIFT_CHEST_BACK_ROW_PAIRING_FAILED \(error.localizedDescription)") }
        }
        if startup.issue == nil, AppRuntime.shouldReviseChestBack {
            do {
                let result = try BootstrapDataService.applyChestBackRevisionWithFreshBackup(modelContext: ModelContext(startup.container))
                print("OPENLIFT_CHEST_BACK_REVISION applied=\(result.revision.didApply) backup=\(result.backupURL?.lastPathComponent ?? "none")")
            } catch { print("OPENLIFT_CHEST_BACK_REVISION_FAILED \(error.localizedDescription)") }
        }
        if startup.issue == nil, AppRuntime.shouldAddClusteredSideDelt || AppRuntime.shouldReorderClusteredSideDelts || AppRuntime.shouldAuditSideDeltRevision {
            do {
                let context = ModelContext(startup.container)
                if AppRuntime.shouldAddClusteredSideDelt {
                    let result = try BootstrapDataService.applySideDeltRevisionWithFreshBackup(modelContext: context)
                    print("OPENLIFT_CLUSTERED_SIDE_DELT_RESULT applied=\(result.revision.didApply)")
                }
                if AppRuntime.shouldReorderClusteredSideDelts {
                    let result = try BootstrapDataService.applySideDeltOrderWithFreshBackup(modelContext: context)
                    print("OPENLIFT_CLUSTERED_SIDE_DELT_ORDER_RESULT applied=\(result.revision.didApply)")
                }
                print("OPENLIFT_CLUSTERED_SIDE_DELT_AUDIT \(try BootstrapDataService.sideDeltRevisionAudit(modelContext: context))")
            } catch { print("OPENLIFT_CLUSTERED_SIDE_DELT_FAILED \(error.localizedDescription)") }
        }
        if startup.issue == nil, AppRuntime.shouldSwapClusterSquats || AppRuntime.shouldAuditClusterSquatSwap {
            let context = ModelContext(startup.container)
            do {
                if AppRuntime.shouldSwapClusterSquats {
                    let result = try BootstrapDataService.applyClusterSquatSwapWithFreshBackup(modelContext: context)
                    print("OPENLIFT_CLUSTERED_SQUAT_SWAP_RESULT applied=\(result.didApply)")
                }
                print("OPENLIFT_CLUSTERED_SQUAT_SWAP_AUDIT \(try BootstrapDataService.clusterSquatSwapAudit(modelContext: context))")
            } catch {
                print("OPENLIFT_CLUSTERED_SQUAT_SWAP_FAILED \(error.localizedDescription)")
            }
        }
        if startup.issue == nil, AppRuntime.shouldRepairJuly27AdaptiveInclineCurl {
            let modelContext = ModelContext(startup.container)
            do {
                let result = try BootstrapDataService.repairJuly27AdaptiveInclineCurl(
                    modelContext: modelContext,
                    backupConfirmed: AppRuntime.july27AdaptiveInclineCurlBackupIsConfirmed
                )
                let exportOutcome = try AdaptiveExportService.retryCompletedSessionExport(
                    sessionId: result.sessionId,
                    modelContext: modelContext
                )
                print(
                    "OPENLIFT_JULY_27_INCLINE_CURL_REPAIR_RESULT applied=\(result.didApply) session=\(result.sessionId) export=\(exportOutcome.status.rawValue) file=\(exportOutcome.filename)"
                )
            } catch {
                print(
                    "OPENLIFT_JULY_27_INCLINE_CURL_REPAIR_FAILED \(error.localizedDescription)"
                )
            }
        }
        if startup.issue == nil, !AppRuntime.isUITesting {
            let modelContext = ModelContext(startup.container)
            do {
                let result = try BootstrapDataService.repairAugust16PullACompletionDate(
                    modelContext: modelContext
                )
                if result.didApply {
                    let exportOutcome = try SessionExportService.retryCompletedSessionExport(
                        sessionId: result.sessionId,
                        modelContext: modelContext
                    )
                    print(
                        "OPENLIFT_AUGUST_16_PULL_A_DATE_REPAIR_RESULT applied=true session=\(result.sessionId) export=\(exportOutcome.status.rawValue) file=\(exportOutcome.filename)"
                    )
                }
            } catch BootstrapDataService.August16PullACompletionRepairError.targetSessionNotFound {
                // Expected for clean installs and stores that predate this
                // exact reviewed session. This build is safe for every tester.
            } catch {
                print(
                    "OPENLIFT_AUGUST_16_PULL_A_DATE_REPAIR_FAILED \(error.localizedDescription)"
                )
            }
        }
        if startup.issue == nil, !AppRuntime.isUITesting {
            let modelContext = ModelContext(startup.container)
            do {
                let result = try HistoricalResistanceProfileMigration.runAtStartup(
                    modelContext: modelContext
                )
                print(
                    "OPENLIFT_VOLTRA_BACKFILL_RESULT status=\(result.status.rawValue) candidates=\(result.auditedCandidateCount) created=\(result.createdProfileCount) corrected=\(result.correctedProfileCount) sessions=\(result.repairedSessionCount)"
                )
                if result.status == .applied {
                    let adaptiveIds = Set(
                        try modelContext.fetch(FetchDescriptor<AdaptiveWorkoutSession>()).map(\.id)
                    )
                    var successes = 0
                    var hadFailure = false
                    for sessionId in result.repairedSessionIds {
                        do {
                            if adaptiveIds.contains(sessionId) {
                                _ = try AdaptiveExportService.retryCompletedSessionExport(
                                    sessionId: sessionId,
                                    modelContext: modelContext
                                )
                            } else {
                                _ = try SessionExportService.retryCompletedSessionExport(
                                    sessionId: sessionId,
                                    modelContext: modelContext
                                )
                            }
                            successes += 1
                        } catch {
                            hadFailure = true
                            print(
                                "OPENLIFT_VOLTRA_BACKFILL_EXPORT_FAILED session=\(sessionId.uuidString) \(error.localizedDescription)"
                            )
                        }
                    }
                    if hadFailure {
                        SessionExportService.scheduleBackgroundExportRetry()
                    }
                    print("OPENLIFT_VOLTRA_BACKFILL_EXPORT_RESULT successes=\(successes)")
                }
            } catch {
                print("OPENLIFT_VOLTRA_BACKFILL_FAILED \(error.localizedDescription)")
            }
        }
        if startup.issue == nil, !AppRuntime.isUITesting {
            do {
                let result = try ExerciseSetupNotesMigration.runAtStartup(
                    modelContext: ModelContext(startup.container)
                )
                print("OPENLIFT_EXERCISE_SETUP_NOTES_RESULT status=\(result.status.rawValue) updated=\(result.updatedCount)")
            } catch {
                print("OPENLIFT_EXERCISE_SETUP_NOTES_FAILED \(error.localizedDescription)")
            }
        }
        if startup.issue == nil {
            try? ProgramAgentBridge.restoreCommittedSelectionCache(context: ModelContext(startup.container))
        }
        return startup
    }()

    private static var sharedModelContainer: ModelContainer {
        startup.container
    }

    init() {
        guard !AppRuntime.isUITesting else { return }
        // Resolve the iCloud container off-main before any view asks for it; main-thread
        // callers only ever read this cache and never block on the lookup.
        SessionExportService.warmUbiquityURL()
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: SessionExportService.backgroundRefreshIdentifier,
            using: nil
        ) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let operation = Task {
                let startup = Self.startup
                guard startup.issue == nil else {
                    refreshTask.setTaskCompleted(success: false)
                    return
                }
                await SessionExportService.runBackgroundExportRetry(
                    modelContainer: startup.container
                )
                refreshTask.setTaskCompleted(success: !Task.isCancelled)
            }
            refreshTask.expirationHandler = {
                operation.cancel()
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            if let issue = Self.startup.issue {
                StoreStartupFailureView(issue: issue)
            } else {
                RootTabView()
            }
        }
        .modelContainer(Self.sharedModelContainer)
    }
}

private struct StoreStartupFailureView: View {
    let issue: OpenLiftStoreStartupIssue

    var body: some View {
        ContentUnavailableView {
            Label("Workout Database Unavailable", systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            Text(issue.userMessage)
                .textSelection(.enabled)
        } actions: {
            Text("No workout data was moved, deleted, or replaced.")
                .font(.headline)
                .accessibilityLabel("No workout data was moved, deleted, or replaced")
        }
        .padding()
    }
}
