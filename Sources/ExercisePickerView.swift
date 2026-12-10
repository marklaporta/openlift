import SwiftUI

/// Progressive-disclosure grouping for the exercise picker: muscle groups
/// (alphabetical), then movements ("Press"), then variants ("Incline DB").
enum ExercisePickerSections {
    enum Group: String, CaseIterable, Identifiable {
        case abs = "Abs"
        case back = "Back"
        case biceps = "Biceps"
        case calves = "Calves"
        case chest = "Chest"
        case forearms = "Forearms"
        case glutes = "Glutes"
        case hamstrings = "Hamstrings"
        case quads = "Quads"
        case shoulders = "Shoulders"
        case triceps = "Triceps"

        var id: String { rawValue }

        init(_ muscle: MuscleGroup) {
            switch muscle {
            case .abs: self = .abs
            case .back: self = .back
            case .biceps: self = .biceps
            case .calves: self = .calves
            case .chest: self = .chest
            case .forearms: self = .forearms
            case .glutes: self = .glutes
            case .hamstrings: self = .hamstrings
            case .quads: self = .quads
            case .sideDelts, .traps: self = .shoulders
            case .triceps: self = .triceps
            }
        }
    }

    struct Movement: Identifiable {
        let name: String
        let exercises: [Exercise]
        var id: String { name.lowercased() }
        /// A one-variant movement is selected directly.
        var single: Exercise? { exercises.count == 1 ? exercises[0] : nil }
    }

    /// Groups that hold at least one active exercise, alphabetically.
    static func groups(_ exercises: [Exercise]) -> [Group] {
        let present = Set(pickable(exercises).map { Group($0.primaryMuscle) })
        return Group.allCases.filter(present.contains)
    }

    static func movements(_ exercises: [Exercise], in group: Group) -> [Movement] {
        let rows = pickable(exercises).filter { Group($0.primaryMuscle) == group }
        let byMovement = Dictionary(grouping: rows) { ExerciseDisplayName.movement($0.name).lowercased() }
        return byMovement.values
            .map { rows in
                let sorted = ExerciseDisplayName.sorted(rows)
                return Movement(name: ExerciseDisplayName.movement(sorted[0].name), exercises: sorted)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Flat search results across every group, by new or old name.
    static func search(_ exercises: [Exercise], query: String) -> [Exercise] {
        ExerciseDisplayName.sorted(pickable(exercises).filter {
            ExerciseDisplayName.matches($0.name, query: query)
        })
    }

    static func pickable(_ exercises: [Exercise]) -> [Exercise] {
        exercises.filter { $0.isActive && !ExerciseDisplayName.isHiddenFromPickers($0.name) }
    }
}

/// A form row that opens the exercise picker.
/// Selection is by exercise id; the stored name is never changed.
struct ExercisePickerRow: View {
    let title: String
    let exercises: [Exercise]
    let selectedId: UUID?
    let onSelect: (UUID) -> Void
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented = true
        } label: {
            LabeledContent(title) {
                Text(exercises.first { $0.id == selectedId }?.displayName ?? "Choose")
                    .multilineTextAlignment(.trailing)
            }
        }
        .foregroundStyle(.primary)
        .sheet(isPresented: $isPresented) {
            NavigationStack {
                ExercisePickerList(exercises: exercises, selectedId: selectedId) { id in
                    onSelect(id)
                    isPresented = false
                }
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { isPresented = false }
                    }
                }
            }
        }
    }
}

struct ExercisePickerList: View {
    let exercises: [Exercise]
    let selectedId: UUID?
    let onSelect: (UUID) -> Void
    @State private var query = ""
    @State private var group: ExercisePickerSections.Group?
    @State private var expanded: Set<String> = []

    private var selected: Exercise? { exercises.first { $0.id == selectedId } }

    private var currentGroup: ExercisePickerSections.Group? {
        let available = ExercisePickerSections.groups(exercises)
        if let group, available.contains(group) { return group }
        if let selected, available.contains(.init(selected.primaryMuscle)) { return .init(selected.primaryMuscle) }
        return available.first
    }

    var body: some View {
        List {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                Section {
                    groupBar
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                if let currentGroup {
                    Section {
                        ForEach(ExercisePickerSections.movements(exercises, in: currentGroup)) { movement in
                            movementRow(movement)
                        }
                    }
                }
            } else {
                let results = ExercisePickerSections.search(exercises, query: query)
                ForEach(results) { exercise in
                    ExerciseOptionButton(exercise: exercise, text: exercise.displayName,
                                         selected: exercise.id == selectedId, onSelect: onSelect)
                }
                if results.isEmpty {
                    Text("No exercises match “\(query)”.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find an exercise")
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .onAppear {
            // Open the selected exercise's movement so its checkmark shows.
            if let selected { expanded.insert(ExerciseDisplayName.movement(selected.name).lowercased()) }
        }
    }

    private var groupBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(ExercisePickerSections.groups(exercises)) { item in
                        let isOn = item == currentGroup
                        Button(item.rawValue) { group = item }
                            .buttonStyle(.bordered)
                            .tint(isOn ? .accentColor : .secondary)
                            .fontWeight(isOn ? .semibold : .regular)
                            .accessibilityIdentifier("exercisePicker.group.\(item.rawValue)")
                            .accessibilityAddTraits(isOn ? .isSelected : [])
                            .id(item)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }
            .onAppear { if let currentGroup { proxy.scrollTo(currentGroup, anchor: .center) } }
        }
    }

    @ViewBuilder
    private func movementRow(_ movement: ExercisePickerSections.Movement) -> some View {
        if let exercise = movement.single {
            ExerciseOptionButton(exercise: exercise, text: exercise.displayName,
                                 selected: exercise.id == selectedId, onSelect: onSelect)
        } else {
            DisclosureGroup(isExpanded: Binding(
                get: { expanded.contains(movement.id) },
                set: { isOpen in
                    if isOpen { expanded.insert(movement.id) } else { expanded.remove(movement.id) }
                }
            )) {
                ForEach(movement.exercises) { exercise in
                    ExerciseOptionButton(exercise: exercise, text: ExerciseDisplayName.variant(exercise.name),
                                         selected: exercise.id == selectedId, onSelect: onSelect)
                        .accessibilityLabel(exercise.displayName)
                }
            } label: {
                LabeledContent(movement.name) {
                    Text("\(movement.exercises.count)")
                }
            }
            .accessibilityIdentifier("exercisePicker.movement.\(movement.name)")
        }
    }
}

private struct ExerciseOptionButton: View {
    let exercise: Exercise
    let text: String
    let selected: Bool
    let onSelect: (UUID) -> Void

    var body: some View {
        Button {
            onSelect(exercise.id)
        } label: {
            HStack {
                Text(text).foregroundStyle(.primary)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityIdentifier("exercisePicker.option.\(exercise.name)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
