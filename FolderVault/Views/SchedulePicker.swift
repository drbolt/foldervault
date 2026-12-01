import SwiftUI
import FolderVaultCore

/// Picks manual, every few hours, daily, or weekly, with the matching time controls.
struct SchedulePicker: View {
    @Binding var schedule: BackupSchedule

    private enum Kind: String, CaseIterable, Identifiable {
        case manual, interval, daily, weekly
        #if DEBUG
        case debugFiveMinutes
        #endif

        var id: Self { self }

        var title: String {
            switch self {
            case .manual: "Manually"
            case .interval: "Every Few Hours"
            case .daily: "Daily"
            case .weekly: "Weekly"
            #if DEBUG
            case .debugFiveMinutes: "Every 5 Minutes (Debug)"
            #endif
            }
        }
    }

    private static let hourChoices = [1, 2, 3, 4, 6, 8, 12]

    var body: some View {
        Picker("Back up", selection: kind) {
            ForEach(Kind.allCases) { Text($0.title).tag($0) }
        }

        switch schedule {
        case .interval(let minutes):
            #if DEBUG
            if minutes >= 60 {
                Picker("Every", selection: hours) {
                    ForEach(Self.hourChoices, id: \.self) { Text($0 == 1 ? "1 hour" : "\($0) hours").tag($0) }
                }
            }
            #else
            Picker("Every", selection: hours) {
                if minutes < 60 {
                    Text("\(minutes) minutes").tag(0)
                }
                ForEach(Self.hourChoices, id: \.self) { Text($0 == 1 ? "1 hour" : "\($0) hours").tag($0) }
            }
            #endif
        case .daily:
            DatePicker("At", selection: time, displayedComponents: .hourAndMinute)
        case .weekly:
            Picker("On", selection: weekday) {
                ForEach(Array(Calendar.current.weekdaySymbols.enumerated()), id: \.offset) { index, name in
                    Text(name).tag(index + 1)
                }
            }
            DatePicker("At", selection: time, displayedComponents: .hourAndMinute)
        default:
            EmptyView()
        }
    }

    private var kind: Binding<Kind> {
        Binding {
            switch schedule {
            case .manual: return .manual
            case .interval(let minutes):
                #if DEBUG
                if minutes < 60 { return .debugFiveMinutes }
                #endif
                return .interval
            case .daily: return .daily
            case .weekly: return .weekly
            }
        } set: { newKind in
            let (hour, minute) = currentTime
            switch newKind {
            case .manual: schedule = .manual
            case .interval: schedule = .interval(minutes: 6 * 60)
            case .daily: schedule = .daily(hour: hour, minute: minute)
            case .weekly: schedule = .weekly(weekday: Calendar.current.component(.weekday, from: .now), hour: hour, minute: minute)
            #if DEBUG
            case .debugFiveMinutes: schedule = .interval(minutes: 5)
            #endif
            }
        }
    }

    private var currentTime: (Int, Int) {
        switch schedule {
        case .daily(let hour, let minute), .weekly(_, let hour, let minute): (hour, minute)
        default: (2, 0)
        }
    }

    private var hours: Binding<Int> {
        Binding {
            if case .interval(let minutes) = schedule {
                if minutes < 60 { return 0 }
                return max(minutes / 60, 1)
            }
            return 6
        } set: {
            if $0 > 0 { schedule = .interval(minutes: $0 * 60) }
        }
    }

    private var time: Binding<Date> {
        Binding {
            let (hour, minute) = currentTime
            return Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: .now) ?? .now
        } set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            let hour = parts.hour ?? 2
            let minute = parts.minute ?? 0
            switch schedule {
            case .weekly(let weekday, _, _): schedule = .weekly(weekday: weekday, hour: hour, minute: minute)
            default: schedule = .daily(hour: hour, minute: minute)
            }
        }
    }

    private var weekday: Binding<Int> {
        Binding {
            if case .weekly(let weekday, _, _) = schedule { return weekday }
            return 1
        } set: {
            let (hour, minute) = currentTime
            schedule = .weekly(weekday: $0, hour: hour, minute: minute)
        }
    }
}
