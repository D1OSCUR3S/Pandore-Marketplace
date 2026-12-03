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
import ImageIO
import UniformTypeIdentifiers

/// Days read, today included.
let days = 7
/// Reads again and redraws, so past events leave and the wing stays current.
let tickTimer = 1
/// Visible height of the list, the height of a classic page (the music cover):
/// the panel keeps its size and the list scrolls. Needs Pandore 0.1.7.
let listHeight = 112

/// One event. Times are wall-clock seconds from today's midnight, so a
/// daylight saving change never shifts them.
struct Event {
    var title: String
    var calendar: String
    /// The calendar's color as a base64 PNG dot, or nil.
    var dot: String?
    var start: Int
    var end: Int
    var allDay: Bool
    /// Where it takes place, or empty.
    var location: String
    /// EventKit's id, to show the event in Calendar.
    var id: String
}

// State, touched on the work queue only.
nonisolated(unsafe) var events: [Event] = []
nonisolated(unsafe) var loaded = false
/// String key of the last error.
nonisolated(unsafe) var problem: String?
/// Wing settings: "next" shows the next event always, "soon" only when it
/// starts within `soonMinutes` (or is running).
nonisolated(unsafe) var wingMode = "next"
nonisolated(unsafe) var soonMinutes = 30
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

/// Color dots already drawn, by color.
nonisolated(unsafe) var dots: [String: String] = [:]

/// A filled circle of `color` as a base64 PNG, for an `image` node.
func dot(_ color: CGColor?) -> String? {
    guard let color, let rgb = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)
    else { return nil }
    let tag = rgb.components?.map { String(format: "%.3f", $0) }.joined(separator: ",") ?? ""
    if let cached = dots[tag] { return cached }
    let side = 24
    guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.setFillColor(rgb)
    ctx.fillEllipse(in: CGRect(x: 2, y: 2, width: side - 4, height: side - 4))
    let out = NSMutableData()
    guard let image = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    let encoded = (out as Data).base64EncodedString()
    dots[tag] = encoded
    return encoded
}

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
        Event(title: e.title ?? "", calendar: e.calendar?.title ?? "", dot: dot(e.calendar?.cgColor),
              start: seconds(e.startDate, from: today), end: seconds(e.endDate, from: today), allDay: e.isAllDay,
              location: e.location ?? "", id: e.calendarItemIdentifier)
    }.sorted { ($0.start, $0.allDay ? 0 : 1, $0.title) < ($1.start, $1.allDay ? 0 : 1, $1.title) }
    problem = nil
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
    return value(longDay.string(from: date).capitalized)
}

// Formatters are slow to make: one each, on the work queue only.
let longDay = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("EEEEdMMMM"); return f }()
let shortDay = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("EEE"); return f }()
nonisolated(unsafe) let relativeTime = { let f = RelativeDateTimeFormatter(); f.unitsStyle = .short; return f }()

// ---- tree ----

func key(_ k: String) -> [String: Any] { ["key": k] }
func value(_ v: String) -> [String: Any] { ["value": v] }

func text(_ t: [String: Any], _ extra: [String: Any] = [:]) -> [String: Any] {
    ["type": "text", "text": t].merging(extra) { $1 }
}

func title(_ e: Event) -> [String: Any] {
    e.title.isEmpty ? key("apple-calendar.untitled") : value(e.title)
}

/// "In 25 min" in the user's language, for an event that starts soon.
func relative(_ start: Int, now: Int) -> String {
    let t = relativeTime.localizedString(fromTimeInterval: TimeInterval(start - now))
    return t.prefix(1).uppercased() + t.dropFirst()
}

/// One event: the calendar's color, the title, when and which calendar, then where.
func row(_ e: Event, day: Int, now: Int, first: Bool) -> [String: Any] {
    var when: [[String: Any]] = []
    let small: [String: Any] = ["size": "small", "color": "secondary"]
    if e.allDay || (e.start < day * 86400 && e.end > (day + 1) * 86400) {
        when.append(text(key("apple-calendar.all-day"), small))
    } else if e.start <= now && day == 0 {
        // Running now.
        when.append(text(key("apple-calendar.now"), ["size": "small", "weight": "bold"]))
        when.append(text(key("apple-calendar.left"), small))
        when.append(text(value(short((e.end - now + 59) / 60)), small))
    } else if e.start < day * 86400 {
        when.append(text(value("→ " + clock(e.end)), small))
    } else {
        var t = clock(e.start) + " – " + clock(e.end)
        // The next event of today, within the hour: how long until it starts, first.
        if first && day == 0 && e.start - now <= 3600 { t = relative(e.start, now: now) + " · " + t }
        when.append(text(value(t), small))
    }
    if !e.calendar.isEmpty { when.append(text(value("· " + e.calendar), small.merging(["marquee": true]) { $1 })) }
    var children: [[String: Any]] = []
    if let d = e.dot { children.append(["type": "image", "data": d, "size": 8]) }
    var lines: [[String: Any]] = [text(title(e), ["weight": "bold", "marquee": true]), ["type": "row", "children": when]]
    if !e.location.isEmpty { lines.append(text(value(e.location), small.merging(["marquee": true]) { $1 })) }
    children.append(["type": "column", "children": lines])
    return ["type": "row", "children": children]
}

/// "30m", "1h05", "2h": a duration in whole minutes, for the wings.
func short(_ minutes: Int) -> String {
    minutes < 60 ? "\(minutes)m" : "\(minutes / 60)h" + (minutes % 60 == 0 ? "" : String(format: "%02d", minutes % 60))
}

/// The event the wings show: the running one until half the time from its
/// start to the next start, then the next one.
func wingEvent(now: Int) -> Event? {
    let timed = events.filter { !$0.allDay && $0.end > now }
    let next = timed.first { $0.start > now }
    guard let running = timed.last(where: { $0.start <= now }) else { return next }
    if let next, now >= running.start + (next.start - running.start) / 2 { return next }
    return running
}

/// The wings beside the notch, by the wing setting. "next" (2 slots) shows
/// the time only, so it is never cut; "next-wide" (3 slots) the time then the
/// title. The time is how long until it starts, or how long since it started;
/// not today, the day and the start time. Empty when there is nothing to show.
func wings(now: Int) -> [[String: Any]] {
    guard let next = wingEvent(now: now) else { return [] }
    if wingMode == "soon" && next.start > now + soonMinutes * 60 { return [] }
    let time: String
    let day = Int(floor(Double(next.start) / 86400))
    if next.start <= now {
        time = short((now - next.start) / 60)
    } else if day == 0 {
        time = short((next.start - now + 59) / 60)
    } else {
        // Not today: "Tue 14:00".
        let date = Calendar.current.date(byAdding: .day, value: day, to: Calendar.current.startOfDay(for: Date())) ?? Date()
        time = shortDay.string(from: date) + " " + clock(next.start)
    }
    return [
        ["type": "wing", "id": "next", "children": [text(value(time), ["weight": "bold"])]],
        ["type": "wing", "id": "next-wide", "children": [
            text(value(time), ["weight": "bold"]),
            text(title(next), ["color": "secondary", "marquee": true]),
        ]],
    ]
}

/// Events of the list by the index in their `pressable` id, from the last
/// render. A `plain` pressable needs Pandore 0.1.8.
nonisolated(unsafe) var shown: [Event] = []

/// Shows the event in Calendar. A repeating event opens on its series.
func open(_ e: Event) {
    let id = e.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? e.id
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["ical://ekevent/\(id)?method=show&options=more"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
}

func render() {
    let now = nowSeconds()
    var body: [[String: Any]] = []
    body += wings(now: now)
    shown = []
    if let p = problem {
        body.append(text(key(p), ["size": "small", "color": "error"]))
    } else if !loaded {
        body.append(text(key("apple-calendar.loading"), ["color": "secondary"]))
    } else {
        // Past events leave the list: the first one is always running or next.
        let upcoming = events.filter { $0.end > now }
        var list: [[String: Any]] = []
        for d in 0..<days {
            let dayEvents = upcoming.filter { $0.end > d * 86400 && $0.start < (d + 1) * 86400 }
            if dayEvents.isEmpty { continue }
            let firstDay = list.isEmpty
            list.append(text(dayTitle(d), ["size": "small", "weight": "bold", "color": "secondary"]))
            for (i, e) in dayEvents.enumerated() {
                list.append(["type": "pressable", "id": "event-\(shown.count)", "plain": true,
                             "child": row(e, day: d, now: now, first: firstDay && i == 0)])
                shown.append(e)
            }
        }
        if list.isEmpty {
            body.append(text(key("apple-calendar.free"), ["color": "secondary"]))
        } else {
            body.append(["type": "scroll", "height": listHeight, "child": ["type": "column", "children": list]])
        }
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
        let values = event["values"] as? [String: Any]
        // A choice comes as a string; an older install may still hold a number.
        let mode = values?["wing"] as? String
        let minutes = (values?["soon-minutes"] as? String).flatMap(Int.init) ?? (values?["soon-minutes"] as? NSNumber)?.intValue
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
                // Pandore sends no event when the page opens: read every
                // minute (a few milliseconds), on top of the change notifications.
                reload()
            case ("settings", _, _):
                wingMode = mode ?? wingMode
                soonMinutes = minutes ?? soonMinutes
            case ("grants-changed", _, _):
                reload()
            case ("widget", let n?, "press") where n.hasPrefix("event-"):
                if let i = Int(n.dropFirst(6)), shown.indices.contains(i) { open(shown[i]) }
                return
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
