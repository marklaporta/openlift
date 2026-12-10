import SwiftUI
import UIKit

/// Presentation-only design tokens and small shared components. Nothing here
/// reads or writes workout state; views pass in already-derived values.
enum Theme {
    private static func dynamic(light: UInt32, dark: UInt32) -> UIColor {
        UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        }
    }

    static let accentUIColor = dynamic(light: 0x5546F0, dark: 0x7D70FF)
    static let doneUIColor = dynamic(light: 0x178A41, dark: 0x30D158)

    /// Iris: tint, primary actions, focus and progress.
    static let accent = Color(uiColor: accentUIColor)
    /// A logged set or a completed cluster.
    static let done = Color(uiColor: doneUIColor)
    /// Readiness caution, missing setup, export retry.
    static let caution = Color(uiColor: dynamic(light: 0xB25E00, dark: 0xFF9F0A))
    /// Reserved for beating a previous performance.
    static let gold = Color(uiColor: dynamic(light: 0x9A6200, dark: 0xFFD60A))

    static let cardRadius: CGFloat = 16
    static let chipRadius: CGFloat = 10

    static var lockedRowBackground: Color { done.opacity(0.12) }
    static var heroBackground: Color { accent.opacity(0.13) }

    static let ringSpring = Animation.spring(response: 0.45, dampingFraction: 0.8)
    static let snappy = Animation.snappy(duration: 0.25)
}

extension View {
    /// Small uppercase label that introduces a block of content.
    func eyebrowStyle() -> some View {
        font(.caption.weight(.semibold))
            .textCase(.uppercase)
            .kerning(0.6)
            .foregroundStyle(.secondary)
    }

    /// SwiftUI number entry that matches the workout tab's input wells.
    func themeNumberField() -> some View {
        textFieldStyle(.plain)
            .multilineTextAlignment(.center)
            .font(.title3.weight(.semibold))
            .fontDesign(.rounded)
            .monospacedDigit()
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
            .background(
                Color(uiColor: .tertiarySystemFill),
                in: RoundedRectangle(cornerRadius: Theme.chipRadius, style: .continuous)
            )
    }

    /// Rounded numerals that do not shift width as digits change.
    func numericStyle(_ font: Font) -> some View {
        self.font(font).fontDesign(.rounded).monospacedDigit()
    }
}

/// Capsule tag used for short contextual hints.
struct ThemeChip: View {
    let text: String
    var systemImage: String? = nil
    var color: Color = Theme.accent

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
            }
            Text(text)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.14), in: Capsule())
    }
}

/// Circular progress that turns into a checkmark when complete.
struct ProgressRing: View {
    let fraction: Double
    var isComplete: Bool = false
    var size: CGFloat = 36
    var lineWidth: CGFloat = 4

    private var clamped: Double { min(max(fraction, 0), 1) }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.2), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: isComplete ? 1 : clamped)
                .stroke(
                    isComplete ? Theme.done : Theme.accent,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
            if isComplete {
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.4, weight: .bold))
                    .foregroundStyle(Theme.done)
            }
        }
        .frame(width: size, height: size)
        .animation(Theme.ringSpring, value: clamped)
        .animation(Theme.ringSpring, value: isComplete)
        .accessibilityHidden(true)
    }
}

/// One large number with a caption, used on the completion screen.
struct StatTile: View {
    let value: String
    let label: String
    var color: Color = .primary
    var systemImage: String? = nil

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.headline)
                }
                Text(value)
                    .numericStyle(.title.bold())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .foregroundStyle(color)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
        )
        .accessibilityElement(children: .combine)
    }
}

/// Training consistency derived from completed workout dates. Weeks, not days,
/// carry the streak so planned rest days never break it.
struct TrainingConsistency: Equatable {
    struct Day: Equatable, Identifiable {
        let id: Int
        let letter: String
        let trained: Bool
        let isToday: Bool
    }

    let week: [Day]
    let weekStreak: Int
    let sessionsThisWeek: Int

    static func make(
        completedDates: [Date],
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Self {
        let trainedDays = Set(completedDates.map { calendar.startOfDay(for: $0) })
        let today = calendar.startOfDay(for: now)
        let weekStart = calendar.dateInterval(of: .weekOfYear, for: today)?.start ?? today
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        var days: [Day] = []
        for offset in 0..<7 {
            guard let date = calendar.date(byAdding: .day, value: offset, to: weekStart) else { continue }
            let weekday = calendar.component(.weekday, from: date)
            days.append(Day(
                id: offset,
                letter: symbols.indices.contains(weekday - 1) ? symbols[weekday - 1] : "",
                trained: trainedDays.contains(date),
                isToday: date == today
            ))
        }

        let trainedWeeks = Set(trainedDays.compactMap {
            calendar.dateInterval(of: .weekOfYear, for: $0)?.start
        })
        var streak = 0
        var cursor = weekStart
        // An untrained current week is still in progress, so it neither counts
        // nor breaks the run that ended last week.
        if !trainedWeeks.contains(cursor),
           let previous = calendar.date(byAdding: .weekOfYear, value: -1, to: cursor) {
            cursor = previous
        }
        while trainedWeeks.contains(cursor) {
            streak += 1
            guard let previous = calendar.date(byAdding: .weekOfYear, value: -1, to: cursor) else { break }
            cursor = previous
        }
        return Self(
            week: days,
            weekStreak: streak,
            sessionsThisWeek: days.filter(\.trained).count
        )
    }
}

struct WeekStrip: View {
    let consistency: TrainingConsistency

    var body: some View {
        HStack(spacing: 6) {
            ForEach(consistency.week) { day in
                VStack(spacing: 3) {
                    Text(day.letter)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(day.isToday ? Theme.accent : .secondary)
                    ZStack {
                        Circle()
                            .fill(day.trained ? Theme.accent : Color.secondary.opacity(0.18))
                        if day.isToday && !day.trained {
                            Circle().strokeBorder(Theme.accent, lineWidth: 2)
                        }
                        if day.trained {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9, weight: .heavy))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 20, height: 20)
                }
            }
            Spacer(minLength: 8)
            if consistency.weekStreak > 1 {
                Label("\(consistency.weekStreak)-week streak", systemImage: "flame.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.caution)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(consistency.sessionsThisWeek) workout\(consistency.sessionsThisWeek == 1 ? "" : "s") this week"
                + (consistency.weekStreak > 1 ? ", \(consistency.weekStreak)-week streak" : "")
        )
    }
}

/// How a just-logged set compares with the same set last time. Only called
/// for comparable history; assistance and categorical loads are excluded by
/// the caller because "more" is not better there.
enum SetImprovement: Equatable {
    case weight(Double)
    case reps(Int)

    static func evaluate(
        weight: Double,
        reps: Int,
        previousWeight: Double,
        previousReps: Int
    ) -> Self? {
        guard reps > 0, previousReps > 0, previousWeight > 0 else { return nil }
        if weight > previousWeight, reps >= previousReps {
            return .weight(weight - previousWeight)
        }
        if weight == previousWeight, reps > previousReps {
            return .reps(reps - previousReps)
        }
        return nil
    }

    var label: String {
        switch self {
        case .weight(let delta):
            return "+\(delta.formatted(.number.precision(.fractionLength(0...2))))"
        case .reps(let delta):
            return "+\(delta) rep\(delta == 1 ? "" : "s")"
        }
    }
}
