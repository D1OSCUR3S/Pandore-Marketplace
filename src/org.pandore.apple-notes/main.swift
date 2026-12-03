// Apple Notes, a native addon for Pandore (Swift).
//
// The same views as the bundled notes addon (list, editor, pin, copy,
// delete), but the notes are the user's Apple Notes, read and written with
// Apple Events sent by /usr/bin/osascript (Notes publishes an AppleScript
// dictionary). Pandore cannot limit this access: a native addon runs with the
// user's rights.
//
// Notes are edited as plain text: saving a note replaces its body, so its
// formatting is lost. Notes with attachments open read only, so an image or a
// file is never dropped. Locked notes are not listed.

import AppKit
import CPandoreNative
import Foundation

/// One Apple note. `id` is empty for a new note not yet created in Notes.
struct Note {
    var id: String
    var text: String
}

/// Characters of a note shown in the list and beside the housing.
let titleChars = 40
/// Below the host's string limit (64 KiB by default).
let maxNoteBytes = 60 * 1024
/// Timers: list refresh and the delayed save while typing.
let refreshTimer = 1, saveTimer = 2

// State, touched on the work queue only.
nonisolated(unsafe) var notes: [Note] = []
nonisolated(unsafe) var loaded = false
/// Apple Notes id of the pinned note, kept in storage.kv.
nonisolated(unsafe) var pinned: String?
/// The note open in the editor; the list when nil.
nonisolated(unsafe) var selected: Int?
/// The open note has attachments: shown, never saved.
nonisolated(unsafe) var readOnly = false
/// The open note changed since the last save.
nonisolated(unsafe) var dirty = false
nonisolated(unsafe) var clipboard = false
/// Ids of the notes this addon created since it started.
nonisolated(unsafe) var createdHere = Set<String>()
/// Delete was pressed once; the next press deletes.
nonisolated(unsafe) var armed = false
/// String key of the last status line, and whether it is an error.
nonisolated(unsafe) var status: (key: String, error: Bool)?
let work = DispatchQueue(label: "pandore.apple-notes")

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

func granted(_ name: String) -> Bool { call("granted", ["name": name]).1 as? Bool == true }

// ---- Apple Notes ----

struct ScriptError: Error { let number: Int }

/// `tell application "Notes"` starts Notes in front when it is closed, so
/// every read would pop its window. Start it hidden and in the background
/// first; the script then finds it running.
func launchHidden() {
    guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Notes").isEmpty else { return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-g", "-j", "-b", "com.apple.Notes"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return }
    p.waitUntilExit()
}

/// Runs one AppleScript with osascript. Values go in as arguments of its run
/// handler, never inside the script text. Returns its output, or the
/// AppleScript error number found in its error text.
func osascript(_ source: String, _ args: [String] = []) -> Result<String, ScriptError> {
    launchHidden()
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", source] + args
    let out = Pipe(), err = Pipe()
    p.standardOutput = out
    p.standardError = err
    do { try p.run() } catch { return .failure(ScriptError(number: 0)) }
    // Read before waiting: a full pipe would block osascript.
    var text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    let message = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    if p.terminationStatus == 0 {
        // osascript ends its output with one newline; the note text keeps its own.
        if text.hasSuffix("\n") { text.removeLast() }
        return .success(text)
    }
    let number = message.range(of: #"\((-?\d+)\)"#, options: .regularExpression)
        .flatMap { Int(message[$0].dropFirst().dropLast()) } ?? 0
    return .failure(ScriptError(number: number))
}

/// Every unlocked note as id, age in seconds and plain text, separated by
/// ASCII record (30) and unit (31) separators. Properties are read for every
/// note at once: one Apple Event each, not one per note.
let listScript = """
on run
  tell application "Notes"
    set noteIds to id of every note
    set noteTexts to plaintext of every note
    set noteDates to modification date of every note
    set noteLocks to password protected of every note
  end tell
  set nowDate to current date
  set out to {}
  repeat with i from 1 to count of noteIds
    if item i of noteLocks is false then
      set end of out to (item i of noteIds) & (character id 31) & ((nowDate - (item i of noteDates)) as integer as text) & (character id 31) & (item i of noteTexts)
    end if
  end repeat
  set AppleScript's text item delimiters to (character id 30)
  return out as text
end run
"""

func failed(_ e: ScriptError) -> (key: String, error: Bool) {
    // -1743: the user did not allow Pandore to control Notes.
    (e.number == -1743 ? "apple-notes.not-allowed" : "apple-notes.error", true)
}

/// Plain text as a Notes body: one div per line, HTML escaped.
func html(_ text: String) -> String {
    text.components(separatedBy: "\n").map { line in
        let escaped = line.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return "<div>\(escaped.isEmpty ? "<br>" : escaped)</div>"
    }.joined()
}

/// Reloads the list, newest first. Skipped while a note is open, so the
/// editor never jumps.
func refresh() {
    guard selected == nil else { return }
    switch osascript(listScript) {
    case let .success(out):
        let records = out.isEmpty ? [] : out.components(separatedBy: "\u{1E}")
        notes = records.compactMap { record -> (Note, Int)? in
            let f = record.components(separatedBy: "\u{1F}")
            guard f.count >= 3, let age = Int(f[1]) else { return nil }
            return (Note(id: f[0], text: f[2...].joined(separator: "\u{1F}")), age)
        }.sorted { $0.1 < $1.1 }.map(\.0)
        if status?.key == "apple-notes.not-allowed" || status?.key == "apple-notes.error" { status = nil }
    case let .failure(e):
        status = failed(e)
    }
    loaded = true
}

/// Writes the open note to Notes: creates it the first time it has text.
func save() {
    guard dirty, let i = selected, !readOnly else { return }
    let note = notes[i]
    let result: Result<String, ScriptError>
    if note.id.isEmpty {
        if note.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        result = osascript("""
            on run argv
              tell application "Notes" to return id of (make new note with properties {body:item 1 of argv})
            end run
            """, [html(note.text)])
        if case let .success(id) = result { notes[i].id = id; createdHere.insert(id) }
    } else {
        result = osascript("""
            on run argv
              tell application "Notes" to set body of note id (item 1 of argv) to (item 2 of argv)
            end run
            """, [note.id, html(note.text)])
    }
    switch result {
    case .success: dirty = false
    case let .failure(e): status = e.number == -1743 ? failed(e) : ("apple-notes.save-failed", true)
    }
}

/// Deletes note `i` from Notes, which moves it to Recently Deleted.
func remove(_ i: Int) {
    let id = notes[i].id
    if !id.isEmpty {
        let r = osascript("""
            on run argv
              tell application "Notes" to delete note id (item 1 of argv)
            end run
            """, [id])
        if case let .failure(e) = r {
            status = e.number == -1743 ? failed(e) : ("apple-notes.delete-failed", true)
            return
        }
    }
    notes.remove(at: i)
    if pinned == id { setPinned(nil) }
}

func setPinned(_ id: String?) {
    pinned = id
    if call("kv_set", ["key": "pinned", "value": id ?? ""]).0 != 0 {
        status = ("apple-notes.save-failed", true)
    }
}

func open(_ i: Int) {
    selected = i
    dirty = false
    // Count the attachments of this note only: an edit would drop them.
    let r = osascript("""
        on run argv
          tell application "Notes" to return (count of attachments of note id (item 1 of argv)) as text
        end run
        """, [notes[i].id])
    switch r {
    case let .success(count): readOnly = count != "0"
    case let .failure(e): readOnly = true; status = failed(e)
    }
}

/// Back to the list. A note created here and left empty is deleted, so "new"
/// then "back" leaves nothing behind. A note that was already in Notes is
/// never deleted this way.
func close() {
    save()
    if let i = selected, notes[i].id.isEmpty || createdHere.contains(notes[i].id),
       notes[i].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !readOnly {
        remove(i)
    }
    selected = nil
    readOnly = false
    refresh()
}

func cut(_ s: String) -> String {
    guard s.utf8.count > maxNoteBytes else { return s }
    var out = s
    while out.utf8.count > maxNoteBytes { out.removeLast() }
    return out
}

// ---- tree ----

func key(_ k: String) -> [String: Any] { ["key": k] }
func value(_ v: String) -> [String: Any] { ["value": v] }

/// The first non-empty line, as a list or header label.
func title(_ text: String) -> [String: Any] {
    guard let line = text.components(separatedBy: "\n")
        .map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty })
    else { return key("apple-notes.untitled") }
    return value(String(line.prefix(titleChars)))
}

func button(_ id: String, _ label: String, icon: String) -> [String: Any] {
    ["type": "button", "id": id, "label": key(label), "icon": icon]
}

func text(_ t: [String: Any], _ extra: [String: Any] = [:]) -> [String: Any] {
    ["type": "text", "text": t].merging(extra) { $1 }
}

func list() -> [[String: Any]] {
    var body: [[String: Any]] = [["type": "row", "children": [
        text(key("apple-notes.title"), ["size": "large", "weight": "bold"]),
        text(value(String(notes.count)), ["color": "secondary"]),
        ["type": "spacer"],
        button("new", "apple-notes.new", icon: "add"),
    ]]]
    if !loaded {
        body.append(text(key("apple-notes.loading"), ["color": "secondary"]))
        return body
    }
    if notes.isEmpty {
        body.append(text(key("apple-notes.empty"), ["color": "secondary"]))
        return body
    }
    // The pinned note first, then the others, newest first.
    let first = notes.indices.filter { notes[$0].id == pinned }
    let items = (first + notes.indices.filter { notes[$0].id != pinned })
        .map { ["type": "button", "id": "note-\($0)", "label": title(notes[$0].text)] as [String: Any] }
    body.append(["type": "scroll", "child": ["type": "column", "children": items]])
    return body
}

func editor(_ i: Int) -> [[String: Any]] {
    let isPinned = !notes[i].id.isEmpty && pinned == notes[i].id
    var actions = [button("back", "apple-notes.back", icon: "back"), ["type": "spacer"]]
    if !notes[i].id.isEmpty {
        actions.append(isPinned ? button("pin", "apple-notes.unpin", icon: "unpin")
                                : button("pin", "apple-notes.pin", icon: "pin"))
    }
    if clipboard { actions.append(button("copy", "apple-notes.copy", icon: "copy")) }
    actions.append(button("delete", "apple-notes.delete", icon: "delete"))
    var body: [[String: Any]] = [["type": "row", "children": actions]]
    if readOnly {
        body.append(["type": "scroll", "child": text(value(notes[i].text))])
        body.append(text(key("apple-notes.read-only"), ["size": "small", "color": "secondary"]))
    } else {
        body.append(["type": "text-input", "id": "editor", "value": notes[i].text,
                     "multiline": true, "placeholder": key("apple-notes.placeholder")])
    }
    if isPinned && status == nil {
        body.append(text(key("apple-notes.pinned"), ["size": "small", "color": "secondary"]))
    }
    return body
}

func render() {
    var body: [[String: Any]] = []
    // Beside the housing: a pin on the left, the pinned title on the right.
    if let p = pinned, let note = notes.first(where: { $0.id == p }) {
        body.append(["type": "header",
                     "leading": [["type": "image", "path": "pin.svg", "size": 14]],
                     "trailing": [text(title(note.text), ["marquee": true])]])
    }
    body += selected.map(editor) ?? list()
    if let s = status {
        body.append(text(key(s.key), ["size": "small", "color": s.error ? "error" : "secondary"]))
    }
    let data = json(["type": "column", "children": body])
    _ = data.withUnsafeBytes { raw in
        pandore_native_render(raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
    }
}

// ---- events ----

func widget(_ node: String, _ kind: String, _ v: String?) {
    let wasArmed = armed
    armed = false
    if kind == "press" || kind == "change" { status = nil }
    switch (node, kind) {
    case ("new", "press"):
        notes.insert(Note(id: "", text: ""), at: 0)
        selected = 0
        readOnly = false
        dirty = false
    case ("back", "press"):
        close()
    case ("editor", "change"):
        guard let i = selected, let v, !readOnly else { return }
        notes[i].text = cut(v)
        dirty = true
        // Save once typing pauses, not on every key.
        call("timer_set", ["id": saveTimer, "interval_ms": 800, "repeat": false])
    case ("editor", _):
        // Focus and blur of the editor keep a pending delete.
        armed = wasArmed
    case ("pin", "press"):
        guard let i = selected, !notes[i].id.isEmpty else { return }
        setPinned(pinned == notes[i].id ? nil : notes[i].id)
    case ("delete", "press"):
        guard let i = selected else { return }
        if wasArmed {
            remove(i)
            if status == nil { selected = nil; readOnly = false; refresh() }
        } else {
            armed = true
            status = ("apple-notes.delete-confirm", true)
        }
    case ("copy", "press"):
        guard let i = selected else { return }
        status = call("clipboard_write", ["text": notes[i].text]).0 == 0
            ? ("apple-notes.copied", false) : ("apple-notes.copy-failed", true)
    case (let n, "press") where n.hasPrefix("note-"):
        if let i = Int(n.dropFirst(5)), notes.indices.contains(i) { open(i) }
    default:
        return
    }
}

var addon = PandoreNativeAddon(ctx: nil, on_event: { _, ptr, len in
    guard let ptr,
          let event = try? JSONSerialization.jsonObject(with: Data(bytes: ptr, count: len)) as? [String: Any]
    else { return }
    let type = event["type"] as? String
    let timer = event["timer"] as? Int, node = event["node"] as? String ?? ""
    let kind = event["kind"] as? String ?? "", input = event["value"] as? String
    if type == "stop" {
        // Last chance to keep what was typed.
        work.sync { save() }
        return
    }
    if type == "start" {
        // The host wants a tree before `start` is done: render the loading
        // list now, read Notes after.
        work.sync {
            let stored = call("kv_get", ["key": "pinned"]).1 as? String
            pinned = stored?.isEmpty == false ? stored : nil
            clipboard = granted("clipboard.write")
            render()
        }
        call("timer_set", ["id": refreshTimer, "interval_ms": 15000, "repeat": true])
        work.async { refresh(); render() }
        return
    }
    // Events return at once; Apple Events run on the work queue, so a
    // consent prompt does not hold the event past its deadline.
    work.async {
        switch type {
        case "grants-changed":
            clipboard = granted("clipboard.write")
        case "timer":
            if timer == saveTimer { save() } else { refresh() }
        case "widget":
            widget(node, kind, input)
        default:
            return
        }
        render()
    }
})
exit(pandore_native_run(&addon))
