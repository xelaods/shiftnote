import Combine
import Foundation
import EventKit

struct ShifconCalendarShift: Hashable {
    let sourceID: String
    let start: Date
    let end: Date
}

/// Builds a safe, complete snapshot for the five JST dates starting today.
/// A missing, duplicate, or malformed date makes the snapshot unusable, so callers
/// must leave the existing calendar events untouched. Uses the values loaded into
/// the current Shifcon request form before the user edits them.
enum ShifconCalendarSnapshot {
    static let dayCount = 5

    static func cancelledMarkers(period: RequestPeriod, now: Date) -> Set<String> {
        guard make(from: period, now: now) != nil else { return [] }
        let dates = Set((0..<dayCount).map { DayKey(now).adding(days: $0) })
        return Set(period.days.compactMap { day -> String? in
            guard dates.contains(day.date), day.original.shiftType == "2" else { return nil }
            return "shiftnote-shifcon:date-\(day.date.id)"
        })
    }

    static func make(from period: RequestPeriod, now: Date = Date()) -> [ShifconCalendarShift]? {
        let firstDay = DayKey(now)
        let targetDays = (0..<dayCount).map { firstDay.adding(days: $0) }
        let grouped = Dictionary(grouping: period.days, by: \.date)
        guard targetDays.allSatisfy({ grouped[$0]?.count == 1 }) else { return nil }

        var shifts: [ShifconCalendarShift] = []
        for date in targetDays {
            guard let day = grouped[date]?.first else { return nil }
            let fields = day.original
            if fields.shiftType == "2" { continue }
            guard fields.shiftType == "1",
                  let startClock = fields.start,
                  let endClock = fields.end,
                  ShiftClock.startHours.contains(startClock.hour), ShiftClock.endHours.contains(endClock.hour),
                  (0..<60).contains(startClock.minute), (0..<60).contains(endClock.minute),
                  endClock > startClock,
                  endClock.totalMinutes - startClock.totalMinutes <= 24 * 60,
                  let start = JST.gregorian.date(byAdding: .minute, value: startClock.totalMinutes, to: date.date),
                  let end = JST.gregorian.date(byAdding: .minute, value: endClock.totalMinutes, to: date.date),
                  end > start else { return nil }
            shifts.append(ShifconCalendarShift(sourceID: "date-\(date.id)", start: start, end: end))
        }
        return shifts
    }
}


@MainActor
final class ShiftImport: ObservableObject {
    @Published var running = false
    @Published var status = "未取得"
    private var last: Date?

    func run(_ model: AppModel, manual: Bool = false) async {
        guard !model.isDemo, !running, manual || UserDefaults.standard.bool(forKey: "importOnOpen") else { return }
        if !manual, let last, Date().timeIntervalSince(last) < 300 { return }
        running = true
        defer { running = false }
        if !model.hasAccess && manual { await model.requestAccess() }
        guard model.hasAccess else { status = "カレンダーへのフルアクセスが必要です"; return }
        let now = Date()
        let today = DayKey(now)
        let end = today.adding(days: 4)
        // Separate web view so period changes cannot discard edits in the request tab.
        let reader = ShifconClient()
        await reader.refresh()
        for _ in 0..<65 {
            guard reader.phase == .loading else { break }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard var page = reader.period else { status = "取得できません。通信と「申請」のログインを確認してください"; return }
        var days: [RequestDay] = []
        var seen = Set<String>()
        for _ in 0..<6 {
            guard seen.insert(String(describing: page.from.id)).inserted else { break }
            days += page.days
            if days.contains(where: { $0.date == today }) && days.contains(where: { $0.date == end }) { break }
            let back = page.from.date > today.date && !days.contains(where: { $0.date == today })
            guard (back ? page.canGoBack : page.canGoNext) else { break }
            await reader.move(back ? -1 : 1)
            guard let next = reader.period, next.staffName == page.staffName, next.storeName == page.storeName else { break }
            page = next
        }
        page.days = days
        guard DayKey(Date()) == today, let shifts = ShifconCalendarSnapshot.make(from: page, now: now) else {
            status = "提出済みの5日分を確認できず、同期を見送りました"; return
        }
        guard manual || UserDefaults.standard.bool(forKey: "importOnOpen") else { return }
        let store = EKEventStore()
        let target: EKCalendar?
        if let id = model.settings.calendarIdentifier {
            target = store.calendar(withIdentifier: id)
        } else {
            target = store.defaultCalendarForNewEvents
        }
        guard let target, target.allowsContentModifications else { status = "書き込み可能なカレンダーを選んでください"; return }
        let title = model.settings.eventTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { status = "予定の名前を入力してください"; return }
        let existing = store.events(matching: store.predicateForEvents(withStart: today.date,
            end: today.adding(days: 7).date, calendars: nil)).filter {
                $0.title == title || $0.title == "シフト" || ($0.notes ?? "").hasPrefix("shiftnote-")
            }
        let cancelled = ShifconCalendarSnapshot.cancelledMarkers(period: page, now: now)
        let removals = existing.filter { event in
            guard let note = event.notes, cancelled.contains(note),
                  event.calendar.calendarIdentifier == target.calendarIdentifier,
                  !event.hasRecurrenceRules, !event.isAllDay, !event.hasAttendees,
                  event.startDate > Date() else { return false }
            return true
        }
        let retained = existing.filter { !removals.contains($0) }
        var added = 0
        var conflicts = [String]()
        do {
            for event in removals {
                try store.remove(event, span: .thisEvent, commit: false)
            }
            for shift in shifts {
                let marker = "shiftnote-shifcon:" + shift.sourceID
                if retained.contains(where: { $0.startDate == shift.start && $0.endDate == shift.end }) { continue }
                if retained.contains(where: {
                    $0.notes == marker || DayKey($0.startDate) == DayKey(shift.start) ||
                    ($0.startDate < shift.end && $0.endDate > shift.start)
                }) {
                    conflicts.append(String(shift.sourceID.dropFirst(5)))
                    continue
                }
                let event = EKEvent(eventStore: store)
                event.calendar = target
                event.title = title
                event.startDate = shift.start
                event.endDate = shift.end
                event.notes = marker
                try store.save(event, span: .thisEvent, commit: false)
                added += 1
            }
            if added > 0 || !removals.isEmpty { try store.commit() }
            model.reload()
            last = Date()
            status = "\(target.title) に\(added)件追加・\(removals.count)件削除" + (conflicts.isEmpty ? "" : "・既存優先 " + conflicts.joined(separator: "、"))
        } catch {
            store.reset()
            status = "保存できませんでした。カレンダーの権限を確認してください"
        }
    }
}
