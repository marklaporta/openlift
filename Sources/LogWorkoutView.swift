import SwiftUI
import SwiftData

/// The date an ad hoc workout is saved under.
///
/// The Log tab is built once and lives as long as the app process, so a date
/// captured when the tab was created is stale by the time a workout is saved:
/// a workout logged days later was filed under the day the app was opened.
/// Unless the picker was moved, the date is read when it is used.
struct LogWorkoutDate: Equatable {
    /// Set only when the user moves the date picker.
    private(set) var chosen: Date?

    func resolved(now: Date = .now) -> Date {
        chosen ?? now
    }

    mutating func choose(_ date: Date) {
        chosen = date
    }

    /// Called after a save so the next workout defaults to its own time.
    mutating func reset() {
        chosen = nil
    }
}

private struct LastSessionLookupKey: Equatable {
    let exerciseId: UUID
    let sessionCount: Int
    let setCount: Int
}

/// Display text for the most recent completed effort of one exercise.
struct LogLastSessionSummary: Equatable {
    let title: String
    let detail: String
    let setup: String?
    let hasHistory: Bool

    static func make(
        effort: ExerciseEffort?,
        exerciseId: UUID,
        exerciseName: String,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Self {
        guard let effort, !effort.sets.isEmpty else {
            return Self(
                title: "Last session",
                detail: "Nothing logged for this exercise yet",
                setup: nil,
                hasHistory: false
            )
        }
        let sets = effort.sets
            .sorted { $0.setIndex < $1.setIndex }
            .map {
                GripperLoadPresentation.set($0.weight, reps: $0.reps, exerciseId: exerciseId, name: exerciseName)
            }
            .joined(separator: " · ")
        return Self(
            title: "Last session · \(relativeDay(effort.date, now: now, calendar: calendar))",
            detail: sets,
            setup: effort.resistanceProfile?.displayName,
            hasHistory: true
        )
    }

    static func relativeDay(_ date: Date, now: Date, calendar: Calendar) -> String {
        let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: date),
            to: calendar.startOfDay(for: now)
        ).day ?? 0
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        if let locale = calendar.locale { style.locale = locale }
        let formatted = date.formatted(style)
        switch days {
        case 0: return "Today"
        case 1: return "Yesterday"
        case 2...13: return "\(formatted) · \(days) days ago"
        default: return formatted
        }
    }
}

struct LogWorkoutView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Query private var exercises: [Exercise]
    @Query private var activeCycles: [ActiveCycleInstance]
    @Query private var templates: [CycleTemplate]
    @Query(sort: \Session.createdAt, order: .reverse) private var sessions: [Session]
    @Query private var setEntries: [SetEntry]
    @Query private var adaptiveSessions: [AdaptiveWorkoutSession]
    @Query private var adaptiveSetEntries: [AdaptiveSetEntry]
    @Query private var resistanceProfiles: [ExerciseResistanceProfile]

    @State private var name = "Off-Schedule"
    @State private var workoutDate = LogWorkoutDate()
    /// What the picker shows while no date has been chosen; refreshed whenever
    /// the tab appears or the app returns to the foreground.
    @State private var displayedNow = Date()
    @State private var exerciseDrafts: [LogExerciseDraft] = []
    @State private var errorMessage: String?
    @State private var savedMessage: String?
    @State private var historyContext: ExerciseHistoryContext?
    @State private var newExerciseRequest: NewExerciseRequest?
    @FocusState private var focusedField: LogEntryField?
    /// Most recent completed effort per selected exercise. Looked up when a row
    /// appears or its exercise changes, never on every keystroke, because the
    /// lookup also reads recovery exports.
    @State private var latestEfforts: [UUID: LogLastSessionSummary] = [:]

    private var sortedExercises: [Exercise] {
        ExerciseDisplayName.sorted(exercises.filter(\.isActive))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Workout") {
                    TextField("Name", text: $name)
                    DatePicker(
                        "Date",
                        selection: Binding(
                            get: { workoutDate.resolved(now: displayedNow) },
                            set: { workoutDate.choose($0) }
                        )
                    )
                    .accessibilityIdentifier("log.datePicker")
                }

                ForEach($exerciseDrafts) { $exerciseDraft in
                    Section {
                        ExercisePickerRow(
                            title: "Exercise",
                            exercises: sortedExercises,
                            selectedId: exerciseDraft.exerciseId
                        ) { newExerciseId in
                            applyExerciseSelection(
                                draftId: exerciseDraft.id,
                                exerciseId: newExerciseId
                            )
                        }
                        .accessibilityIdentifier("log.exercisePicker")

                        if let exercise = exercises.first(where: { $0.id == exerciseDraft.exerciseId }) {
                            ExerciseNotesControl(exercise: exercise)
                                .id(exercise.id)
                        }

                        lastSessionRow(for: exerciseDraft.exerciseId)

                        Button("Create New Exercise…") {
                            newExerciseRequest = NewExerciseRequest(draftId: exerciseDraft.id)
                        }

                        if exercises.first(where: { $0.id == exerciseDraft.exerciseId })?
                            .equipment.supportsResistanceProfile == true {
                            CableResistanceProfileDraftControl(
                                value: $exerciseDraft.resistanceProfile,
                                baseWeights: exerciseDraft.sets.map(\.weight)
                            )
                        }

                        ForEach($exerciseDraft.sets) { $set in
                            HStack {
                                Text("\(setNumber(for: set.id, in: exerciseDraft.id))")
                                    .numericStyle(.subheadline.weight(.bold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 22, alignment: .leading)
                                    .accessibilityLabel("Set \(setNumber(for: set.id, in: exerciseDraft.id))")

                                if GripperLoadPresentation.applies(exerciseId: exerciseDraft.exerciseId, name: exercises.first(where: { $0.id == exerciseDraft.exerciseId })?.name) {
                                    Text("Model").font(.caption2).foregroundStyle(.secondary)
                                    GripperModelPicker(value: Binding(get: { set.weight }, set: { value in applyWeightEdit(exerciseId: exerciseDraft.id, setId: set.id, newWeight: value) }))
                                        .accessibilityIdentifier("log.model.\(setNumber(for: set.id, in: exerciseDraft.id))")
                                } else {
                                    RawNumberField.weight(
                                        "Weight",
                                        value: WorkoutEntryEditing.displayWeight(set.weight)
                                    ) { newWeight in
                                        applyWeightEdit(
                                            exerciseId: exerciseDraft.id,
                                            setId: set.id,
                                            newWeight: newWeight
                                        )
                                    }
                                        .themeNumberField()
                                        .keyboardType(.decimalPad)
                                        .multilineTextAlignment(.trailing)
                                        .frame(minWidth: 86)
                                        .focused($focusedField, equals: .weight(set.id))

                                }

                                Image(systemName: "multiply")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                                RawNumberField.reps(
                                    "Reps",
                                    value: WorkoutEntryEditing.displayReps(set.reps)
                                ) { newReps in
                                    applyRepsEdit(
                                        exerciseId: exerciseDraft.id,
                                        setId: set.id,
                                        newReps: newReps
                                    )
                                }
                                    .themeNumberField()
                                    .keyboardType(.numberPad)
                                    .multilineTextAlignment(.trailing)
                                    .frame(minWidth: 62)
                                    .focused($focusedField, equals: .reps(set.id))

                                Button {
                                    focusedField = nil
                                    removeSet(set.id, from: exerciseDraft.id)
                                } label: {
                                    Image(systemName: "minus.circle")
                                        .foregroundStyle(.secondary)
                                        .frame(width: 36, height: 36)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove set \(setNumber(for: set.id, in: exerciseDraft.id))")
                            }
                        }
                        .onDelete { offsets in
                            exerciseDraft.sets.remove(atOffsets: offsets)
                        }

                        Button("Add Set") {
                            addSet(to: exerciseDraft.id)
                        }

                        Picker("Volume adequacy", selection: $exerciseDraft.feedback) {
                            Text("Not recorded").tag(Optional<ComplexFeedbackRating>.none)
                            ForEach(ComplexFeedbackRating.allCases, id: \.self) { rating in
                                Text(rating.displayName).tag(Optional(rating))
                            }
                        }
                    } header: {
                        HStack(spacing: 8) {
                            Text(ExerciseDisplayName.label(exerciseName(for: exerciseDraft.exerciseId)))
                            Spacer()
                            Button {
                                let exerciseName = exerciseName(for: exerciseDraft.exerciseId)
                                historyContext = ExerciseHistoryContext(
                                    exerciseId: exerciseDraft.exerciseId,
                                    exerciseName: exerciseName
                                )
                            } label: {
                                Image(systemName: "calendar")
                                    .frame(width: 26, height: 26)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityLabel("Show \(ExerciseDisplayName.label(exerciseName(for: exerciseDraft.exerciseId))) history")
                        }
                    }
                }
                .onDelete { offsets in
                    exerciseDrafts.remove(atOffsets: offsets)
                }

                Section {
                    Button("Add Existing Exercise") {
                        addExercise()
                    }
                    .disabled(sortedExercises.isEmpty)

                    Button("Create New Exercise") {
                        newExerciseRequest = NewExerciseRequest(draftId: nil)
                    }

                    Button {
                        saveWorkout()
                    } label: {
                        Text("Save to History")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(exerciseDrafts.isEmpty)
                }

                if let savedMessage {
                    Section {
                        Text(savedMessage)
                            .foregroundStyle(Theme.done)
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle("Log Workout")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        focusedField = nil
                    }
                }
            }
            .onAppear {
                displayedNow = Date()
                if exerciseDrafts.isEmpty {
                    addExercise()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { displayedNow = Date() }
            }
            .alert("Cannot Save Workout", isPresented: .constant(errorMessage != nil), actions: {
                Button("OK") { errorMessage = nil }
            }, message: {
                Text(errorMessage ?? "Unknown error")
            })
        }
        .sheet(item: $historyContext) { context in
            ExerciseHistorySheet(
                exerciseName: context.exerciseName,
                showsResistanceProfile: exercises.first(where: { $0.id == context.exerciseId })?
                    .equipment.supportsResistanceProfile == true,
                efforts: recentEfforts(exerciseId: context.exerciseId, exerciseName: context.exerciseName)
            )
        }
        .sheet(item: $newExerciseRequest) { request in
            NewExerciseSheet(existingExercises: exercises) { exercise in
                applyCreatedExercise(exercise, to: request.draftId)
            }
        }
    }

    /// What was accomplished the last time this exercise was trained, shown
    /// right under the exercise picker. Tapping opens the full history.
    @ViewBuilder
    private func lastSessionRow(for exerciseId: UUID) -> some View {
        let summary = latestEfforts[exerciseId]
        Button {
            historyContext = ExerciseHistoryContext(
                exerciseId: exerciseId,
                exerciseName: exerciseName(for: exerciseId)
            )
        } label: {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(summary?.title ?? "Last session")
                        .eyebrowStyle()
                    Text(summary?.detail ?? "Looking up your last session…")
                        .numericStyle(.subheadline.weight(.medium))
                        .foregroundStyle(summary?.hasHistory == true ? Color.primary : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                    if let setup = summary?.setup {
                        Text(setup)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if summary?.hasHistory == true {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(summary?.hasHistory != true)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows earlier sessions for this exercise")
        .accessibilityIdentifier("log.lastSession")
        // Re-run when the exercise changes and whenever history grows, so a
        // workout saved a moment ago is what "last session" shows.
        .task(id: LastSessionLookupKey(exerciseId: exerciseId, sessionCount: sessions.count, setCount: setEntries.count)) {
            let name = exerciseName(for: exerciseId)
            latestEfforts[exerciseId] = LogLastSessionSummary.make(
                effort: recentEfforts(exerciseId: exerciseId, exerciseName: name).first,
                exerciseId: exerciseId,
                exerciseName: name
            )
        }
    }

    private func addExercise() {
        // The default for a new row keeps its stored-name order.
        guard let exerciseId = exercises.filter(\.isActive)
            .min(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending })?.id else { return }
        exerciseDrafts.append(
            LogExerciseDraft(
                exerciseId: exerciseId,
                resistanceProfile: defaultResistanceProfile(for: exerciseId),
                sets: prefilledSets(for: exerciseId)
            )
        )
    }

    private func applyCreatedExercise(_ exercise: Exercise, to draftId: UUID?) {
        let blankSets = [LogSetDraft(), LogSetDraft(), LogSetDraft()]
        if let draftId,
           let index = exerciseDrafts.firstIndex(where: { $0.id == draftId }) {
            exerciseDrafts[index].exerciseId = exercise.id
            exerciseDrafts[index].resistanceProfile = defaultResistanceProfile(for: exercise.id)
            exerciseDrafts[index].sets = blankSets
        } else {
            exerciseDrafts.append(
                LogExerciseDraft(
                    exerciseId: exercise.id,
                    resistanceProfile: defaultResistanceProfile(for: exercise.id),
                    sets: blankSets
                )
            )
        }
        savedMessage = "Created \(exercise.name)."
    }

    private func addSet(to exerciseId: UUID) {
        guard let exerciseIndex = exerciseDrafts.firstIndex(where: { $0.id == exerciseId }) else { return }
        let exerciseId = exerciseDrafts[exerciseIndex].exerciseId
        let newSetIndex = exerciseDrafts[exerciseIndex].sets.count + 1
        let prefill = prefilledSet(for: exerciseId, setIndex: newSetIndex)
        exerciseDrafts[exerciseIndex].sets.append(prefill)
    }

    private func removeSet(_ setId: UUID, from exerciseId: UUID) {
        guard let exerciseIndex = exerciseDrafts.firstIndex(where: { $0.id == exerciseId }) else { return }
        exerciseDrafts[exerciseIndex].sets.removeAll { $0.id == setId }
    }

    private func setNumber(for setId: UUID, in exerciseId: UUID) -> Int {
        guard let exercise = exerciseDrafts.first(where: { $0.id == exerciseId }),
              let index = exercise.sets.firstIndex(where: { $0.id == setId }) else {
            return 1
        }
        return index + 1
    }

    private func applyWeightEdit(exerciseId: UUID, setId: UUID, newWeight: Double?) {
        guard let exerciseIndex = exerciseDrafts.firstIndex(where: { $0.id == exerciseId }),
              let setIndex = exerciseDrafts[exerciseIndex].sets.firstIndex(where: { $0.id == setId }) else {
            return
        }

        var states = exerciseDrafts[exerciseIndex].sets.enumerated().map { index, set in
            WorkoutEntryEditing.EntryState(
                setIndex: index + 1,
                weight: set.weight,
                reps: set.reps,
                isLocked: false
            )
        }
        WorkoutEntryEditing.applyWeightEdit(to: &states, setIndex: setIndex + 1, newWeight: newWeight)

        for index in exerciseDrafts[exerciseIndex].sets.indices {
            exerciseDrafts[exerciseIndex].sets[index].weight = states[index].weight
            exerciseDrafts[exerciseIndex].sets[index].reps = states[index].reps
        }
    }

    private func applyRepsEdit(exerciseId: UUID, setId: UUID, newReps: Int?) {
        guard let exerciseIndex = exerciseDrafts.firstIndex(where: { $0.id == exerciseId }),
              let setIndex = exerciseDrafts[exerciseIndex].sets.firstIndex(where: { $0.id == setId }) else {
            return
        }
        var states = exerciseDrafts[exerciseIndex].sets.enumerated().map { index, set in
            WorkoutEntryEditing.EntryState(
                setIndex: index + 1,
                weight: set.weight,
                reps: set.reps,
                isLocked: false
            )
        }
        WorkoutEntryEditing.applyRepsEdit(to: &states, setIndex: setIndex + 1, newReps: newReps)

        for index in exerciseDrafts[exerciseIndex].sets.indices {
            exerciseDrafts[exerciseIndex].sets[index].weight = states[index].weight
            exerciseDrafts[exerciseIndex].sets[index].reps = states[index].reps
        }
    }

    private func applyExerciseSelection(draftId: UUID, exerciseId: UUID) {
        guard let index = exerciseDrafts.firstIndex(where: { $0.id == draftId }) else { return }
        exerciseDrafts[index].exerciseId = exerciseId
        exerciseDrafts[index].resistanceProfile = defaultResistanceProfile(for: exerciseId)
        exerciseDrafts[index].sets = prefilledSets(for: exerciseId)
    }

    private func saveWorkout() {
        let date = workoutDate.resolved()
        do {
            guard let cycle = activeCycles.first else {
                throw LogWorkoutError.noActiveCycle
            }

            let cleanedExercises = exerciseDrafts.compactMap { draft -> LogExerciseInput? in
                let cleanedSets = draft.sets.filter { $0.weight >= 0 && $0.reps > 0 }
                guard !cleanedSets.isEmpty else { return nil }
                return LogExerciseInput(
                    exerciseId: draft.exerciseId,
                    feedback: draft.feedback,
                    resistanceProfile: draft.resistanceProfile,
                    sets: cleanedSets.map { LogSetInput(weight: $0.weight, reps: $0.reps) }
                )
            }
            guard !cleanedExercises.isEmpty else {
                throw LogWorkoutError.noLoggedSets
            }

            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let cycleName = trimmedName.isEmpty ? "Off-Schedule" : trimmedName
            let session = Session(
                cycleInstanceId: cycle.id,
                cycleDayIndex: cycle.currentDayIndex,
                cycleNameSnapshot: cycleName,
                dayLabelSnapshot: "Off-Schedule",
                createdAt: date.addingTimeInterval(-60),
                finishedAt: date,
                status: .completed,
                exportStatus: .pending
            )
            try session.validate()
            modelContext.insert(session)

            for exerciseInput in cleanedExercises {
                if exercises.first(where: { $0.id == exerciseInput.exerciseId })?
                    .equipment.supportsResistanceProfile == true {
                    guard let value = exerciseInput.resistanceProfile, value.isComplete else {
                        throw LogWorkoutError.resistanceProfileRequired
                    }
                    let profile = ExerciseResistanceProfile(
                        workoutKind: .adHoc,
                        sessionId: session.id,
                        exerciseId: exerciseInput.exerciseId,
                        resistanceSource: value.resistanceSource,
                        chainType: value.chainType,
                        chainPercent: value.chainPercent,
                        eccentricPercent: value.eccentricPercent,
                        chainPounds: value.chainPounds,
                        eccentricPounds: value.eccentricPounds,
                        frozenAt: date,
                        createdAt: date,
                        updatedAt: date
                    )
                    modelContext.insert(profile)
                }
                for (index, set) in exerciseInput.sets.enumerated() {
                    let entry = SetEntry(
                        sessionId: session.id,
                        exerciseId: exerciseInput.exerciseId,
                        setIndex: index + 1,
                        weight: set.weight,
                        reps: set.reps,
                        isLocked: true,
                        loadExerciseName: exercises.first(where: { $0.id == exerciseInput.exerciseId })?.name
                    )
                    try entry.validate()
                    modelContext.insert(entry)
                }
                if let rating = exerciseInput.feedback {
                    let feedback = AdHocExerciseFeedback(
                        sessionId: session.id,
                        exerciseId: exerciseInput.exerciseId,
                        rating: rating,
                        createdAt: date
                    )
                    modelContext.insert(feedback)
                }
            }

            try modelContext.save()
            SessionExportService.deliverPendingInBackground(modelContainer: modelContext.container)
            savedMessage = "Saved to History."
            workoutDate.reset()
            displayedNow = Date()
            exerciseDrafts = []
            addExercise()
        } catch {
            modelContext.processPendingChanges()
            modelContext.rollback()
            errorMessage = error.localizedDescription
        }
    }

    private func exerciseName(for id: UUID) -> String {
        sortedExercises.first(where: { $0.id == id })?.name ?? "Exercise"
    }

    private func prefilledSets(for exerciseId: UUID) -> [LogSetDraft] {
        let exerciseName = exerciseName(for: exerciseId)
        if let latest = recentComparableEfforts(
            exerciseId: exerciseId,
            exerciseName: exerciseName
        ).first {
            return latest.sets
                .sorted { $0.setIndex < $1.setIndex }
                .map { LogSetDraft(weight: $0.weight, reps: $0.reps) }
        }
        return [LogSetDraft(), LogSetDraft(), LogSetDraft()]
    }

    private func defaultResistanceProfile(for exerciseId: UUID) -> ResistanceProfileValue? {
        guard exercises.first(where: { $0.id == exerciseId })?
            .equipment.supportsResistanceProfile == true else { return nil }
        return ResistanceProfileService.lastUsedValue(
            exerciseId: exerciseId,
            profiles: resistanceProfiles
        )
    }

    private func prefilledSet(for exerciseId: UUID, setIndex: Int) -> LogSetDraft {
        let exerciseName = exerciseName(for: exerciseId)
        guard let latest = recentComparableEfforts(
            exerciseId: exerciseId,
            exerciseName: exerciseName
        ).first else {
            let previousWeight = exerciseDrafts
                .first(where: { $0.exerciseId == exerciseId })?
                .sets
                .last?
                .weight ?? 0
            return LogSetDraft(weight: previousWeight)
        }

        let sortedSets = latest.sets.sorted { $0.setIndex < $1.setIndex }
        if let matching = sortedSets.first(where: { $0.setIndex == setIndex }) {
            return LogSetDraft(weight: matching.weight, reps: matching.reps)
        }
        if let fallback = sortedSets.last {
            return LogSetDraft(weight: fallback.weight, reps: fallback.reps)
        }
        return LogSetDraft()
    }

    private func recentEfforts(exerciseId: UUID, exerciseName: String) -> [ExerciseEffort] {
        if let group = ExerciseConsolidation.group(containing: exerciseId),
           var merged = ExerciseConsolidation.historyEfforts(for: exerciseId, exercises: exercises,
            sessions: sessions, entries: setEntries, adaptiveSessions: adaptiveSessions,
            adaptiveEntries: adaptiveSetEntries, profiles: resistanceProfiles) {
            let localSessions = Set(merged.compactMap { $0.id.split(separator: "|").first.map { String($0).lowercased() } })
            var exportIDs = Set<String>()
            for name in group.names {
                for item in exportedEfforts(exerciseName: name) where !localSessions.contains(item.id.lowercased()) {
                    let identity = "\(item.id.lowercased())|\(name)"
                    if exportIDs.insert(identity).inserted {
                        merged.append(ExerciseEffort(id: identity, date: item.date, cycleName: item.cycleName,
                            dayLabel: item.dayLabel, resistanceProfile: item.resistanceProfile, sets: item.sets))
                    }
                }
            }
            return merged.sorted { $0.date > $1.date }
        }
        var efforts: [ExerciseEffort] = []

        let completed = sessions
            .filter { $0.status == .completed || $0.finishedAt != nil || $0.exportStatus == .success }
            .sorted { ($0.finishedAt ?? $0.createdAt) > ($1.finishedAt ?? $1.createdAt) }

        // One pass over stored sets instead of one full scan per session.
        let rowsBySession = Dictionary(grouping: setEntries.filter {
            $0.exerciseId == exerciseId && $0.reps > 0 && $0.isLocked
        }, by: \.sessionId)

        for session in completed {
            let sets = (rowsBySession[session.id] ?? [])
                .sorted { $0.setIndex < $1.setIndex }
                .map { ExerciseEffortSet(setIndex: $0.setIndex, weight: $0.weight, reps: $0.reps) }
            guard !sets.isEmpty else { continue }

            efforts.append(
                ExerciseEffort(
                    id: session.id.uuidString,
                    date: session.finishedAt ?? session.createdAt,
                    cycleName: cycleName(for: session),
                    dayLabel: dayLabel(for: session),
                    resistanceProfile: resistanceProfiles.first(where: {
                        $0.sessionId == session.id && $0.exerciseId == exerciseId
                    }).flatMap(ResistanceProfileService.value),
                    sets: sets
                )
            )
        }

        let existingIds = Set(efforts.map(\.id))
        for exported in exportedEfforts(exerciseName: exerciseName) where !existingIds.contains(exported.id) {
            efforts.append(exported)
        }

        return efforts
            .sorted { $0.date > $1.date }
            .prefix(8)
            .map { $0 }
    }

    private func recentComparableEfforts(
        exerciseId: UUID,
        exerciseName: String
    ) -> [ExerciseEffort] {
        guard exercises.first(where: { $0.id == exerciseId })?
            .equipment.supportsResistanceProfile == true else {
            let efforts = recentEfforts(exerciseId: exerciseId, exerciseName: exerciseName)
            let group = ExerciseConsolidation.group(containing: exerciseId)
            return group?.profilesCarryOver != false
                || ExerciseConsolidation.resolve(id: exerciseId, name: nil, exercises: exercises) == nil
                ? efforts : efforts.filter { $0.resistanceProfile == nil }
        }
        guard let current = defaultResistanceProfile(for: exerciseId) else { return [] }
        if ExerciseConsolidation.resolve(id: exerciseId, name: nil, exercises: exercises) != nil {
            // Consolidated history keys efforts by session and original row;
            // each effort already carries its own frozen profile.
            return recentEfforts(exerciseId: exerciseId, exerciseName: exerciseName).filter {
                ResistanceProfileComparison.compare(current: current, historical: $0.resistanceProfile) == .exact
            }
        }
        return recentEfforts(exerciseId: exerciseId, exerciseName: exerciseName).filter { effort in
            guard let sessionId = UUID(uuidString: effort.id),
                  let profile = resistanceProfiles.first(where: {
                      $0.sessionId == sessionId && $0.exerciseId == exerciseId
                  }) else { return false }
            return ResistanceProfileComparison.compare(
                current: current,
                historical: ResistanceProfileService.value(profile)
            ) == .exact
        }
    }

    private func cycleName(for session: Session) -> String {
        OpenLiftStateResolver.cycleName(
            for: session,
            activeCycles: activeCycles,
            templates: templates
        )
    }

    private func dayLabel(for session: Session) -> String {
        OpenLiftStateResolver.dayLabel(
            for: session,
            activeCycles: activeCycles,
            templates: templates
        )
    }

    private func exportedEfforts(exerciseName: String) -> [ExerciseEffort] {
        let directories = SessionExportService.ExportEnvironment.live().exportDirectories

        var efforts: [ExerciseEffort] = []
        let targetName = exerciseName.lowercased()

        for payload in SessionExportService.exportPayloadCache.values(in: directories) {
            guard let date = SessionExportService.parseExportDate(payload.date),
                  let exercise = payload.exercises.first(where: { $0.exercise_name.lowercased() == targetName }) else {
                continue
            }

            efforts.append(
                ExerciseEffort(
                    id: payload.session_id,
                    date: date,
                    cycleName: payload.cycle_name,
                    dayLabel: "Day \(payload.cycle_day_index + 1)",
                    resistanceProfile: exercise.resistance_profile?.value,
                    sets: exercise.sets.map {
                        ExerciseEffortSet(setIndex: $0.set_index, weight: $0.weight, reps: $0.reps)
                    }
                )
            )
        }

        let deduped = Dictionary(grouping: efforts, by: \.id).compactMap { _, grouped in
            grouped.max(by: { $0.date < $1.date })
        }
        return deduped.sorted { $0.date > $1.date }
    }
}

private enum LogEntryField: Hashable {
    case weight(UUID), reps(UUID)
}

private struct NewExerciseRequest: Identifiable {
    let id = UUID()
    let draftId: UUID?
}

struct NewExerciseSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    let existingExercises: [Exercise]
    let onCreated: (Exercise) -> Void
    let purposeText: String

    @State private var name = ""
    @State private var primaryMuscle: MuscleGroup = .chest
    @State private var type: ExerciseType = .compound
    @State private var equipment: EquipmentType = .machine
    @State private var errorMessage: String?

    init(
        existingExercises: [Exercise],
        purposeText: String = "The exercise is added to OpenLift’s shared catalog and selected for this workout.",
        onCreated: @escaping (Exercise) -> Void
    ) {
        self.existingExercises = existingExercises
        self.purposeText = purposeText
        self.onCreated = onCreated
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Exercise") {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.words)
                        .accessibilityIdentifier("newExercise.name")

                    Picker("Primary Muscle", selection: $primaryMuscle) {
                        ForEach(MuscleGroup.allCases, id: \.self) { muscle in
                            Text(muscle.displayName).tag(muscle)
                        }
                    }

                    Picker("Type", selection: $type) {
                        ForEach(ExerciseType.allCases, id: \.self) { exerciseType in
                            Text(exerciseType.rawValue.capitalized).tag(exerciseType)
                        }
                    }

                    Picker("Equipment", selection: $equipment) {
                        ForEach(EquipmentType.allCases, id: \.self) { equipmentType in
                            Text(equipmentType.rawValue.capitalized).tag(equipmentType)
                        }
                    }
                }

                Section {
                    Text(purposeText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("New Exercise")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { createExercise() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("newExercise.create")
                }
            }
            .alert(
                "Cannot Create Exercise",
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                )
            ) {
                Button("OK") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "Unknown error")
            }
        }
    }

    private func createExercise() {
        do {
            let exercise = try ExerciseCatalogService.makeExercise(
                name: name,
                primaryMuscle: primaryMuscle,
                type: type,
                equipment: equipment,
                existingExercises: existingExercises
            )
            modelContext.insert(exercise)
            do {
                try modelContext.save()
            } catch {
                modelContext.delete(exercise)
                throw error
            }
            onCreated(exercise)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct LogExerciseInput {
    let exerciseId: UUID
    let feedback: ComplexFeedbackRating?
    let resistanceProfile: ResistanceProfileValue?
    let sets: [LogSetInput]
}

private struct LogSetInput {
    let weight: Double
    let reps: Int
}

private struct LogExerciseDraft: Identifiable {
    let id = UUID()
    var exerciseId: UUID
    var resistanceProfile: ResistanceProfileValue? = nil
    var feedback: ComplexFeedbackRating? = nil
    var sets: [LogSetDraft] = [LogSetDraft(), LogSetDraft(), LogSetDraft()]
}

private struct LogSetDraft: Identifiable {
    let id = UUID()
    var weight: Double = 0
    var reps: Int = 0
}

private enum LogWorkoutError: LocalizedError {
    case noActiveCycle
    case noLoggedSets
    case resistanceProfileRequired

    var errorDescription: String? {
        switch self {
        case .noActiveCycle:
            return "Activate a cycle before logging an off-schedule workout."
        case .noLoggedSets:
            return "Enter at least one set with reps > 0."
        case .resistanceProfileRequired:
            return "Choose Weight Stack or a complete VOLTRA profile for every cable exercise."
        }
    }
}

#Preview {
    LogWorkoutView()
}
