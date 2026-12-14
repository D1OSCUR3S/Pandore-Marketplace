// Notion Calendar, a native addon for Pandore (Swift).
//
// Shows the events of the coming days and the next event of the day beside
// the notch. A press shows the event in Notion Calendar. Read only.
//
// Notion Calendar has no API to read events, only a link to show one
// (https://www.notion.com/help/notion-calendar-connections). So the events
// are read from the app's own local database: a Chromium IndexedDB, which is
// a LevelDB folder whose values are V8-serialized objects. None of this is
// documented by Notion: an update of the app can change it, and then the
// page says so instead of showing events. The database holds what the app
// last fetched, so it is current only while Notion Calendar runs (it does in
// the menu bar). Pandore cannot limit this access: a native addon runs with
// the user's rights.

import CPandoreNative
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Days read, today included.
let days = 7
/// Redraws when the minute changes, so past events leave and the wing stays
/// current. A short tick puts the wing right within seconds of a wake.
let tickTimer = 1
let tickMs = 5_000
/// The database is read again after this many seconds.
let reloadEvery: TimeInterval = 60
/// Visible height of the list, the height of a classic page (the music cover):
/// the panel keeps its size and the list scrolls. Needs Pandore 0.1.7.
let listHeight = 112

/// One event. `start` and `end` are wall-clock seconds from today's midnight,
/// so a daylight saving change never shifts them; `rebase` recounts them from
/// `from` and `to` when the day changes, as after a night asleep.
struct Event {
    var title: String
    var calendar: String
    /// The calendar's color as a base64 PNG dot, or nil.
    var dot: String?
    var start: Int
    var end: Int
    var from: Date
    var to: Date
    var allDay: Bool
    /// Where it takes place, or empty.
    var location: String
    /// Shows the event in Notion Calendar, or nil: then the app is opened.
    var link: URL?
}

// State, touched on the work queue only.
nonisolated(unsafe) var events: [Event] = []
nonisolated(unsafe) var loaded = false
/// When the database was last read.
nonisolated(unsafe) var readAt = Date.distantPast
/// The midnight `start` and `end` count from.
nonisolated(unsafe) var eventsDay = Date.distantPast
/// The minute of the last render, from 1970: a tick redraws only when it changes.
nonisolated(unsafe) var renderedMinute = -1
/// String key of the last error.
nonisolated(unsafe) var problem: String?
/// Wing settings: "next" shows the next event always, "soon" only when it
/// starts within `soonMinutes` (or is running).
nonisolated(unsafe) var wingMode = "next"
nonisolated(unsafe) var soonMinutes = 30
/// The wing shows the time left in a running event instead of the time since it started.
nonisolated(unsafe) var showLeft = false
let work = DispatchQueue(label: "pandore.notion-calendar")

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

// ---- bytes ----

struct Truncated: Error {}

/// Bounds-checked reader: the app may be writing a file while it is read, and
/// a wrong byte must end the read, never the process.
struct Reader {
    let b: [UInt8]
    var i = 0
    init(_ b: [UInt8]) { self.b = b }
    var left: Int { b.count - i }
    func peek() throws -> UInt8 {
        guard i < b.count else { throw Truncated() }
        return b[i]
    }
    mutating func u8() throws -> UInt8 {
        let c = try peek()
        i += 1
        return c
    }
    mutating func take(_ n: Int) throws -> [UInt8] {
        guard n >= 0, n <= left else { throw Truncated() }
        i += n
        return Array(b[i - n..<i])
    }
    mutating func varint() throws -> Int {
        var r = 0, s = 0
        while true {
            let c = try u8()
            guard s < 63 else { throw Truncated() }
            r |= Int(c & 0x7f) << s
            s += 7
            if c < 0x80 { return r }
        }
    }
    /// Little-endian integer of `n` bytes, 8 at most.
    mutating func le(_ n: Int) throws -> UInt64 {
        guard n <= 8 else { throw Truncated() }
        return try take(n).reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }
}

/// Snappy, the compression of LevelDB table blocks.
func snappy(_ b: [UInt8]) throws -> [UInt8] {
    var r = Reader(b)
    let size = try r.varint()
    var out: [UInt8] = []
    out.reserveCapacity(min(size, 1 << 24))
    while r.left > 0 {
        let t = Int(try r.u8())
        if t & 3 == 0 {
            var n = t >> 2
            if n >= 60 { n = Int(try r.le(n - 59)) }
            out += try r.take(n + 1)
            continue
        }
        let n: Int, back: Int
        switch t & 3 {
        case 1: n = (t >> 2 & 7) + 4; back = (t >> 5) << 8 | Int(try r.u8())
        case 2: n = (t >> 2) + 1; back = Int(try r.le(2))
        default: n = (t >> 2) + 1; back = Int(try r.le(4))
        }
        guard back > 0, back <= out.count else { throw Truncated() }
        for _ in 0..<n { out.append(out[out.count - back]) }
    }
    return out
}

// ---- LevelDB ----

/// The newest value of each key, nil when the key was deleted.
typealias Table = [[UInt8]: (seq: UInt64, value: [UInt8]?)]

func put(_ db: inout Table, _ key: [UInt8], _ seq: UInt64, _ value: [UInt8]?) {
    if let old = db[key], old.seq >= seq { return }
    db[key] = (seq, value)
}

/// A write-ahead log (.log): 32 KiB blocks of records, each record a piece of
/// a write batch.
func readLog(_ b: [UInt8], into db: inout Table) throws {
    var r = Reader(b)
    var batch: [UInt8] = []
    while r.left >= 7 {
        let room = 32768 - r.i % 32768
        if room < 7 { r.i += room; continue }
        _ = try r.take(4)
        let length = Int(try r.le(2)), type = try r.u8()
        if type == 0 && length == 0 { r.i += room - 7; continue }
        let piece = try r.take(length)
        switch type {
        case 1: batch = piece
        case 2: batch = piece; continue
        case 3: batch += piece; continue
        case 4: batch += piece
        default: continue
        }
        var rec = Reader(batch)
        let seq = try rec.le(8), count = try rec.le(4)
        for n in 0..<count {
            let isPut = try rec.u8() == 1
            let keySize = try rec.varint()
            let key = try rec.take(keySize)
            var value: [UInt8]?
            if isPut {
                let size = try rec.varint()
                value = try rec.take(size)
            }
            put(&db, key, seq + n, value)
        }
    }
}

/// One block of a table, decompressed.
func block(_ b: [UInt8], _ offset: Int, _ size: Int) throws -> [UInt8] {
    guard offset >= 0, offset < b.count, size >= 0, size < b.count - offset else { throw Truncated() }
    let raw = Array(b[offset..<offset + size])
    return b[offset + size] == 1 ? try snappy(raw) : raw
}

/// The entries of a block: keys are stored as a suffix of the previous one.
func entries(_ blk: [UInt8]) throws -> [(key: [UInt8], value: [UInt8])] {
    guard blk.count >= 4 else { throw Truncated() }
    var tail = Reader(Array(blk[(blk.count - 4)...]))
    let end = blk.count - 4 - 4 * Int(try tail.le(4))
    guard end >= 0 else { throw Truncated() }
    var r = Reader(blk)
    var key: [UInt8] = []
    var out: [(key: [UInt8], value: [UInt8])] = []
    while r.i < end {
        let shared = try r.varint(), added = try r.varint(), size = try r.varint()
        guard shared <= key.count else { throw Truncated() }
        key = Array(key[..<shared]) + (try r.take(added))
        out.append((key, try r.take(size)))
    }
    return out
}

/// A sorted table (.ldb): a footer points to an index of data blocks.
func readTable(_ b: [UInt8], into db: inout Table) throws {
    guard b.count >= 48 else { throw Truncated() }
    var footer = Reader(Array(b[(b.count - 48)...]))
    _ = try footer.varint()
    _ = try footer.varint()
    let indexOffset = try footer.varint(), indexSize = try footer.varint()
    for handle in try entries(block(b, indexOffset, indexSize)) {
        var h = Reader(handle.value)
        let offset = try h.varint(), size = try h.varint()
        for e in try entries(block(b, offset, size)) {
            // A key ends with 8 bytes: the sequence number and 1 for a value, 0 for a deletion.
            guard e.key.count >= 8 else { continue }
            var t = Reader(Array(e.key[(e.key.count - 8)...]))
            let tag = try t.le(8)
            put(&db, Array(e.key[..<(e.key.count - 8)]), tag >> 8, tag & 0xff == 1 ? e.value : nil)
        }
    }
}

// ---- IndexedDB ----

/// The string key of an object store record; throws for anything else
/// (indexes, metadata, keys of another type).
func recordKey(_ k: [UInt8]) throws -> String {
    var r = Reader(k)
    let sizes = Int(try r.u8())
    let database = try r.le((sizes >> 5 & 7) + 1)
    _ = try r.le((sizes >> 2 & 7) + 1)
    let index = try r.le((sizes & 3) + 1)
    guard database != 0, index == 1, try r.u8() == 1 else { throw Truncated() }
    let length = try r.varint()
    guard length < 1 << 16, let s = String(bytes: try r.take(2 * length), encoding: .utf16BigEndian) else { throw Truncated() }
    return s
}

/// Reads a value written by V8's serializer (structured clone): the subset
/// plain objects use. An unknown tag throws.
struct V8 {
    var r: Reader
    /// Objects and arrays by the order they started, for back references.
    var seen: [Any] = []

    mutating func string(_ encoding: String.Encoding) throws -> String {
        let size = try r.varint()
        return String(bytes: try r.take(size), encoding: encoding) ?? ""
    }

    mutating func read(depth: Int = 0) throws -> Any {
        guard depth < 64 else { throw Truncated() }
        var t = try r.u8()
        // Padding, version headers, and Blink's trailer offset come before a value.
        while t == 0 || t == 0xff || t == 0xfe {
            if t == 0xff { _ = try r.varint() }
            if t == 0xfe { _ = try r.take(12) }
            t = try r.u8()
        }
        switch Character(UnicodeScalar(t)) {
        case "o":
            let id = seen.count
            seen.append(NSNull())
            var object: [String: Any] = [:]
            while try r.peek() != UInt8(ascii: "{") {
                let key = try read(depth: depth + 1)
                object["\(key)"] = try read(depth: depth + 1)
            }
            _ = try r.u8()
            _ = try r.varint()
            seen[id] = object
            return object
        case "A":
            let id = seen.count
            seen.append(NSNull())
            let count = try r.varint()
            var array: [Any] = []
            for _ in 0..<count { array.append(try read(depth: depth + 1)) }
            guard try r.u8() == UInt8(ascii: "$") else { throw Truncated() }
            _ = try r.varint()
            _ = try r.varint()
            seen[id] = array
            return array
        case "\"": return try string(.isoLatin1)
        case "c": return try string(.utf16LittleEndian)
        case "S": return try string(.utf8)
        case "I":
            let v = try r.varint()
            return (v >> 1) ^ -(v & 1)
        case "U": return try r.varint()
        case "N", "D": return Double(bitPattern: try r.le(8))
        case "T": return true
        case "F": return false
        case "_", "0", "-": return NSNull()
        case "^":
            let id = try r.varint()
            guard id < seen.count else { throw Truncated() }
            return seen[id]
        default: throw Truncated()
        }
    }
}

// ---- Notion Calendar ----

/// Notion Calendar's local database.
let cacheDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
    "Library/Application Support/Notion Calendar/IndexedDB/https_calendar.notion.com_0.indexeddb.leveldb")

/// The records of the `/event/` and `/calendar/` stores by key, or nil
/// without a database. They are Google Calendar's own event and calendar
/// objects, plus `accountId`, `calendarId`, `timeSpanStart`, `timeSpanEnd`.
func records() -> [String: [String: Any]]? {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path) else { return nil }
    var db: Table = [:]
    // shortcut: reads every .ldb and .log file, not only those the MANIFEST
    // lists. LevelDB deletes an obsolete file right after a compaction and the
    // sequence numbers settle the rest. Read the MANIFEST if stale events show.
    for name in names.sorted() {
        guard name.hasSuffix(".ldb") || name.hasSuffix(".log"),
              let data = try? Data(contentsOf: cacheDir.appendingPathComponent(name)) else { continue }
        // A file cut by a write in progress keeps what was read before the cut.
        if name.hasSuffix(".ldb") { try? readTable([UInt8](data), into: &db) } else { try? readLog([UInt8](data), into: &db) }
    }
    var out: [String: [String: Any]] = [:]
    for (k, entry) in db {
        guard let v = entry.value, let key = try? recordKey(k),
              key.hasPrefix("/event/") || key.hasPrefix("/calendar/") else { continue }
        var r = Reader(v)
        guard (try? r.varint()) != nil else { continue }
        var value = V8(r: r)
        if let object = (try? value.read()) as? [String: Any] { out[key] = object }
    }
    return out
}

/// Color dots already drawn, by color.
nonisolated(unsafe) var dots: [String: String] = [:]

/// A filled circle of the color `hex` ("#ED201D") as a base64 PNG, for an `image` node.
func dot(_ hex: String?) -> String? {
    guard let hex, hex.count == 7, let rgb = Int(hex.dropFirst(), radix: 16) else { return nil }
    if let cached = dots[hex] { return cached }
    let side = 24
    guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.setFillColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 0xff) / 255, blue: CGFloat(rgb & 0xff) / 255, alpha: 1)
    ctx.fillEllipse(in: CGRect(x: 2, y: 2, width: side - 4, height: side - 4))
    let out = NSMutableData()
    guard let image = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    let encoded = (out as Data).base64EncodedString()
    dots[hex] = encoded
    return encoded
}

/// Wall-clock seconds from today's midnight, counted in days and time of day
/// so a daylight saving change never shifts them.
func seconds(_ date: Date, from today: Date) -> Int {
    let cal = Calendar.current
    let days = cal.dateComponents([.day], from: today, to: cal.startOfDay(for: date)).day ?? 0
    let c = cal.dateComponents([.hour, .minute, .second], from: date)
    return days * 86400 + (c.hour ?? 0) * 3600 + (c.minute ?? 0) * 60 + (c.second ?? 0)
}

// On the work queue only.
nonisolated(unsafe) let instant = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
nonisolated(unsafe) let wholeDay = { let f = ISO8601DateFormatter(); f.formatOptions = [.withFullDate]; f.timeZone = .current; return f }()

/// Notion Calendar's link to one event: `cron://showEvent` with the account's
/// email, the iCal UID and the dates of the occurrence, written as
/// `startDate` and `endDate` give them.
func link(email: String, uid: String, start: String, end: String, title: String) -> URL? {
    var c = URLComponents()
    c.scheme = "cron"
    c.host = "showEvent"
    c.queryItems = [
        URLQueryItem(name: "accountEmail", value: email),
        URLQueryItem(name: "iCalUID", value: uid),
        URLQueryItem(name: "startDate", value: start),
        URLQueryItem(name: "endDate", value: end),
        URLQueryItem(name: "title", value: title),
        URLQueryItem(name: "ref", value: "org.pandore.notion-calendar"),
    ]
    // URLComponents leaves "+" as it is, and a query reads it as a space.
    c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    return c.url
}

/// Reads the events of today and the next days from Notion Calendar's
/// database. Repeating events are stored expanded, one record per occurrence.
func reload() {
    loaded = true
    readAt = Date()
    guard let all = records() else {
        problem = "notion-calendar.no-cache"
        return
    }
    // Calendars by "account/calendar", and the email of each account: the id of its primary calendar.
    var calendars: [String: [String: Any]] = [:]
    var emails: [String: String] = [:]
    for (key, c) in all where key.hasPrefix("/calendar/") {
        guard let account = c["accountId"] as? String, let id = c["id"] as? String else { continue }
        calendars[account + "/" + id] = c
        if c["primary"] as? Bool == true { emails[account] = id }
    }
    let today = Calendar.current.startOfDay(for: Date())
    var found: [Event] = []
    for (key, e) in all where key.hasPrefix("/event/") {
        // A cancelled event stays stored. A record with `recurrence` is the
        // rule of a series: its occurrences have their own records.
        guard e["status"] as? String != "cancelled", e["recurrence"] == nil,
              let account = e["accountId"] as? String, let calendarId = e["calendarId"] as? String,
              let start = e["start"] as? [String: Any], let end = e["end"] as? [String: Any] else { continue }
        let calendar = calendars[account + "/" + calendarId] ?? [:]
        // Unticked in Notion Calendar's list.
        if calendar["selected"] as? Bool == false || calendar["hidden"] as? Bool == true { continue }
        let from: Date, to: Date, startText: String, endText: String
        let allDay = start["date"] != nil
        if allDay {
            // "2026-12-14" to the day after the last one.
            guard let s = start["date"] as? String, let t = end["date"] as? String,
                  let a = wholeDay.date(from: s), let b = wholeDay.date(from: t) else { continue }
            (from, to, startText, endText) = (a, b, s, t)
        } else {
            // Milliseconds since 1970.
            guard let a = e["timeSpanStart"] as? Double, let b = e["timeSpanEnd"] as? Double else { continue }
            from = Date(timeIntervalSince1970: a / 1000)
            to = Date(timeIntervalSince1970: b / 1000)
            (startText, endText) = (instant.string(from: from), instant.string(from: to))
        }
        let first = seconds(from, from: today), last = seconds(to, from: today)
        guard last > 0, first < days * 86400 else { continue }
        let title = e["summary"] as? String ?? ""
        found.append(Event(
            title: title,
            calendar: calendar["summaryOverride"] as? String ?? calendar["summary"] as? String ?? "",
            dot: dot(calendar["backgroundColor"] as? String),
            start: first, end: last, from: from, to: to, allDay: allDay,
            location: e["location"] as? String ?? "",
            link: emails[account].flatMap { email in
                (e["iCalUID"] as? String).flatMap { link(email: email, uid: $0, start: startText, end: endText, title: title) }
            }))
    }
    eventsDay = today
    events = found.sorted { ($0.start, $0.allDay ? 0 : 1, $0.title) < ($1.start, $1.allDay ? 0 : 1, $1.title) }
    problem = nil
}

// ---- time ----

/// Counts `start` and `end` from today's midnight again if the day changed
/// since they were counted.
func rebase() {
    let today = Calendar.current.startOfDay(for: Date())
    guard today != eventsDay else { return }
    eventsDay = today
    for i in events.indices {
        events[i].start = seconds(events[i].from, from: today)
        events[i].end = seconds(events[i].to, from: today)
    }
}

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
    if d == 0 { return key("notion-calendar.today") }
    if d == 1 { return key("notion-calendar.tomorrow") }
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
    e.title.isEmpty ? key("notion-calendar.untitled") : value(e.title)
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
        when.append(text(key("notion-calendar.all-day"), small))
    } else if e.start <= now && day == 0 {
        // Running now.
        when.append(text(key("notion-calendar.now"), ["size": "small", "weight": "bold"]))
        when.append(text(key("notion-calendar.left"), small))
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
/// title. The time is how long until it starts, or how long since it started
/// (how long it has left with the `running` setting on "left");
/// not today, the day and the start time. Empty when there is nothing to show.
func wings(now: Int) -> [[String: Any]] {
    guard let next = wingEvent(now: now) else { return [] }
    if wingMode == "soon" && next.start > now + soonMinutes * 60 { return [] }
    let time: String
    let day = Int(floor(Double(next.start) / 86400))
    if next.start <= now {
        time = showLeft ? short((next.end - now + 59) / 60) : short((now - next.start) / 60)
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

/// Shows the event in Notion Calendar, or only opens the app without a link.
func open(_ e: Event) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = e.link.map { [$0.absoluteString] } ?? ["-b", "com.cron.electron"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
}

func render() {
    rebase()
    renderedMinute = Int(Date().timeIntervalSince1970 / 60)
    let now = nowSeconds()
    var body: [[String: Any]] = []
    body += wings(now: now)
    shown = []
    if let p = problem {
        body.append(text(key(p), ["size": "small", "color": "error"]))
    } else if !loaded {
        body.append(text(key("notion-calendar.loading"), ["color": "secondary"]))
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
            body.append(text(key("notion-calendar.free"), ["color": "secondary"]))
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
        let running = values?["running"] as? String
        let minutes = (values?["soon-minutes"] as? String).flatMap(Int.init) ?? (values?["soon-minutes"] as? NSNumber)?.intValue
        if type == "start" {
            // The host wants a tree before `start` is done: render the loading
            // page now, read after.
            work.sync { render(); started = true }
            call("timer_set", ["id": tickTimer, "interval_ms": tickMs, "repeat": true])
            work.async { reload(); render() }
            return
        }
        work.async {
            switch (type, node, kind) {
            case ("timer", _, _):
                // Pandore sends no event when the page opens: read every
                // minute (a few milliseconds), and at once after a sleep.
                if Date().timeIntervalSince(readAt) >= reloadEvery {
                    reload()
                } else if Int(Date().timeIntervalSince1970 / 60) == renderedMinute {
                    return
                }
            case ("settings", _, _):
                wingMode = mode ?? wingMode
                soonMinutes = minutes ?? soonMinutes
                showLeft = running.map { $0 == "left" } ?? showLeft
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

// `--dump` prints what would be shown and exits: a check without Pandore.
if CommandLine.arguments.contains("--dump") {
    reload()
    print(problem ?? "\(events.count) events")
    for e in events {
        print(e.start / 86400, e.allDay ? "all day" : clock(e.start) + "-" + clock(e.end), "|", e.title, "|", e.calendar,
              "|", e.link == nil ? "no link" : "link")
    }
    exit(0)
}

var addon = makeAddon()
exit(pandore_native_run(&addon))
