// Apple Calendar, a native addon for Pandore (Swift).
//
// Shows the events of the coming days from the user's calendars, read with
// EventKit, and the next event of the day beside the notch. Read only.
// Calendar.app is never started. macOS asks for calendar access in the name
// of Pandore.app, which carries the usage string. Pandore cannot limit this
// access: a native addon runs with the user's rights.

import CPandoreNative
@preconcurrency import EventKit
import Foundation

/// Days read, today included.
let days = 7
/// Redraws so the next event stays current, and reads again after midnight.
let tickTimer = 1

/// One event. Times are wall-clock seconds from today's midnight, so a
/// daylight saving change never shifts them.
struct Event {
    var title: String
    var calendar: String
    var start: Int
    var end: Int
    var allDay: Bool
}

// State, touched on the work queue only.
nonisolated(unsafe) var events: [Event] = []
nonisolated(unsafe) var loaded = false
/// String key of the last error.
nonisolated(unsafe) var problem: String?
/// The day the events were read, to read again after midnight.
nonisolated(unsafe) var readDay = Calendar.current.startOfDay(for: Date())
let work = DispatchQueue(label: "pandore.apple-calendar")

// ---- host ----

func json(_ value: Any) -> Data {
    (try? JSONSerialization.data(withJSONObject: value)) ?? Data("{}".utf8)
}

@discardableResult
func call(_ name: String, _ args: [String: Any]) -> (Int32, Any?) {
    let data = json(args)
    var out = PandoreNativeBytes(ptr: nil, len: 0)
    let code = data.withUnsafeBytes { raw in
        pandore_native_call(name, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out)
    }
    guard code == 0, let ptr = out.ptr else { return (code, nil) }
    let result = try? JSONSerialization.jsonObject(with: Data(bytes: ptr, count: out.len), options: .fragmentsAllowed)
    pandore_native_bytes_free(out)
    return (code, result)
}

// ---- EventKit ----

nonisolated(unsafe) let store = EKEventStore()

/// Wall-clock seconds from today's midnight, counted in days and time of day
/// so a daylight saving change never shifts them.
func seconds(_ date: Date, from today: Date) -> Int {
    let cal = Calendar.current
    let days = cal.dateComponents([.day], from: today, to: cal.startOfDay(for: date)).day ?? 0
    let c = cal.dateComponents([.hour, .minute, .second], from: date)
    return days * 86400 + (c.hour ?? 0) * 3600 + (c.minute ?? 0) * 60 + (c.second ?? 0)
}

/// Reads the events of today and the next days. Repeating events come
/// expanded, one per occurrence. Asks for access the first time.
func reload() {
    switch EKEventStore.authorizationStatus(for: .event) {
    case .notDetermined:
        // The prompt answers later; its handler reads again.
        store.requestFullAccessToEvents { _, _ in work.async { reload(); render() } }
        return
    case .fullAccess:
        break
    default:
        // Denied, restricted, or write only: nothing can be read.
        problem = "apple-calendar.not-allowed"
        loaded = true
        return
    }
    let today = Calendar.current.startOfDay(for: Date())
    let end = Calendar.current.date(byAdding: .day, value: days, to: today) ?? today
    let found = store.events(matching: store.predicateForEvents(withStart: today, end: end, calendars: nil))
    events = found.map { e in
        Event(title: e.title ?? "", calendar: e.calendar?.title ?? "",
              start: seconds(e.startDate, from: today), end: seconds(e.endDate, from: today), allDay: e.isAllDay)
    }.sorted { ($0.start, $0.allDay ? 0 : 1, $0.title) < ($1.start, $1.allDay ? 0 : 1, $1.title) }
    problem = nil
    readDay = today
    loaded = true
}

// ---- time ----

/// Wall-clock seconds since today's midnight.
func nowSeconds() -> Int {
    let c = Calendar.current.dateComponents([.hour, .minute, .second], from: Date())
    return (c.hour ?? 0) * 3600 + (c.minute ?? 0) * 60 + (c.second ?? 0)
}

/// "14:30" in the user's locale, for seconds from today's midnight.
func clock(_ seconds: Int) -> String {
    let s = ((seconds % 86400) + 86400) % 86400
    let date = Calendar.current.date(bySettingHour: s / 3600, minute: s % 3600 / 60, second: 0, of: Date()) ?? Date()
    return DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
}

/// Title of day `d` (0 is today).
func dayTitle(_ d: Int) -> [String: Any] {
    if d == 0 { return key("apple-calendar.today") }
    if d == 1 { return key("apple-calendar.tomorrow") }
    let date = Calendar.current.date(byAdding: .day, value: d, to: Calendar.current.startOfDay(for: Date())) ?? Date()
    let f = DateFormatter()
    f.setLocalizedDateFormatFromTemplate("EEEEdMMMM")
    return value(f.string(from: date).capitalized)
}

// ---- tree ----

func key(_ k: String) -> [String: Any] { ["key": k] }
func value(_ v: String) -> [String: Any] { ["value": v] }

func text(_ t: [String: Any], _ extra: [String: Any] = [:]) -> [String: Any] {
    ["type": "text", "text": t].merging(extra) { $1 }
}

func title(_ e: Event) -> [String: Any] {
    e.title.isEmpty ? key("apple-calendar.untitled") : value(e.title)
}

/// One event in the list: time on the left, title and calendar on the right.
func row(_ e: Event, day: Int, now: Int) -> [String: Any] {
    // An event that started on an earlier day shows "until" its end, or all day.
    let time: [String: Any]
    if e.allDay || (e.start < day * 86400 && e.end > (day + 1) * 86400) {
        time = key("apple-calendar.all-day")
    } else if e.start < day * 86400 {
        time = value("→ " + clock(e.end))
    } else {
        time = value(clock(e.start))
    }
    let past = e.end <= now
    return ["type": "row", "children": [
        text(time, ["color": "secondary", "monospace": true]),
        ["type": "column", "children": [
            text(title(e), ["weight": past ? "normal" : "bold", "color": past ? "secondary" : "default", "marquee": true]),
            text(value(e.calendar), ["size": "small", "color": "secondary"]),
        ]],
    ]]
}

func render() {
    let now = nowSeconds()
    var body: [[String: Any]] = []
    // Beside the notch: the event running now or the next one today.
    if let next = events.first(where: { !$0.allDay && $0.end > now && $0.start < 86400 }) {
        let time = next.start <= now ? "→ " + clock(next.end) : clock(next.start)
        body.append(["type": "wing", "id": "next", "children": [
            text(value(time), ["color": "secondary"]),
            text(title(next), ["marquee": true]),
        ]])
    }
    body.append(["type": "row", "children": [
        text(key("apple-calendar.title"), ["size": "large", "weight": "bold"]),
        ["type": "spacer"],
        ["type": "button", "id": "reload", "label": key("apple-calendar.reload"), "icon": "restart"],
    ]])
    if let p = problem {
        body.append(text(key(p), ["size": "small", "color": "error"]))
    }
    if !loaded {
        body.append(text(key("apple-calendar.loading"), ["color": "secondary"]))
    } else if problem == nil {
        var list: [[String: Any]] = []
        for d in 0..<days {
            let dayEvents = events.filter { $0.end > d * 86400 && $0.start < (d + 1) * 86400 }
            if dayEvents.isEmpty && d > 0 { continue }
            list.append(text(dayTitle(d), ["weight": "bold"]))
            if dayEvents.isEmpty {
                list.append(text(key("apple-calendar.free"), ["color": "secondary"]))
            }
            list += dayEvents.map { row($0, day: d, now: now) }
        }
        body.append(["type": "scroll", "child": ["type": "column", "children": list]])
    }
    let data = json(["type": "column", "children": body])
    _ = data.withUnsafeBytes { raw in
        pandore_native_render(raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
    }
}

// ---- events ----

/// Set on the work queue once the host sent `start`: before it, nothing may be rendered.
nonisolated(unsafe) var started = false

// Any change to the calendars, from this Mac or a synced account.
NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: nil) { _ in
    work.async {
        guard started else { return }
        reload()
        render()
    }
}

/// Built in a function: a closure written at the top level of main.swift is
/// isolated to the main thread, and events come on another thread.
func makeAddon() -> PandoreNativeAddon {
    PandoreNativeAddon(ctx: nil, on_event: { _, ptr, len in
        guard let ptr,
              let event = try? JSONSerialization.jsonObject(with: Data(bytes: ptr, count: len)) as? [String: Any]
        else { return }
        let type = event["type"] as? String
        let node = event["node"] as? String, kind = event["kind"] as? String
        if type == "start" {
            // The host wants a tree before `start` is done: render the loading
            // page now, read after.
            work.sync { render(); started = true }
            call("timer_set", ["id": tickTimer, "interval_ms": 60_000, "repeat": true])
            work.async { reload(); render() }
            return
        }
        work.async {
            switch (type, node, kind) {
            case ("timer", _, _):
                if readDay != Calendar.current.startOfDay(for: Date()) { reload() }
            case ("widget", "reload", "press"), ("grants-changed", _, _):
                reload()
            default:
                return
            }
            render()
        }
    })
}

// Events come on this thread; the main thread runs the run loop EventKit
// posts its change notifications from.
Thread {
    var addon = makeAddon()
    exit(pandore_native_run(&addon))
}.start()
RunLoop.main.run()
