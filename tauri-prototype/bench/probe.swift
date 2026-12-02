// Measurement helper for the Tauri-vs-Swift comparison. Build: swiftc -O probe.swift -o probe
//   probe launch <exe> [KEY=VALUE ...]   spawn exe, print ms until its first normal window is on screen, leave it running, print pid
//   probe windows <pid>                  list the pid's on-screen windows with layer and bounds
//   probe hit <x> <y>                    name the app a click there would reach
//   probe click <x> <y>                  left click there
//   probe move <x> <y>                   glide the pointer there (global points, top-left origin)
import AppKit
import CoreGraphics

func windows(of pid: pid_t) -> [[String: Any]] {
    let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return all.filter { ($0[kCGWindowOwnerPID as String] as? pid_t) == pid }
}
func bounds(_ w: [String: Any]) -> CGRect {
    CGRect(dictionaryRepresentation: w[kCGWindowBounds as String] as! CFDictionary) ?? .zero
}

let args = CommandLine.arguments
switch args.count > 1 ? args[1] : "" {
case "launch":
    let process = Process()
    process.executableURL = URL(fileURLWithPath: args[2])
    var environment = ProcessInfo.processInfo.environment
    for pair in args.dropFirst(3) { let kv = pair.split(separator: "=", maxSplits: 1); environment[String(kv[0])] = String(kv[1]) }
    process.environment = environment
    process.standardOutput = FileHandle.nullDevice
    let log = environment["PROBE_STDERR"] ?? "/dev/null"; FileManager.default.createFile(atPath: log, contents: nil); process.standardError = FileHandle(forWritingAtPath: log)
    let start = DispatchTime.now()
    try process.run()
    while true {
        let main = windows(of: process.processIdentifier).first { ($0[kCGWindowLayer as String] as? Int) == 0 && bounds($0).width > 300 }
        if main != nil { break }
        if DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds > 20_000_000_000 { print("timeout"); exit(1) }
        usleep(2000)
    }
    let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
    print(String(format: "window_ms=%.0f pid=%d", ms, process.processIdentifier))
case "windows":
    for w in windows(of: pid_t(args[2])!) {
        print("id=\(w[kCGWindowNumber as String] ?? "?") layer=\(w[kCGWindowLayer as String] ?? "?") bounds=\(bounds(w)) name=\(w[kCGWindowName as String] ?? "")")
    }
    let menuBar = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [])
        .filter { ($0[kCGWindowOwnerName as String] as? String) == "Window Server" && ($0[kCGWindowName as String] as? String) == "Menubar" }
    for m in menuBar { print("menubar layer=\(m[kCGWindowLayer as String] ?? "?") bounds=\(bounds(m))") }
case "move":
    // Glide in 12 steps over ~120 ms, like a hand: apps that listen for mouse-moved events need more than one warp.
    let target = CGPoint(x: Double(args[2])!, y: Double(args[3])!)
    let start = CGEvent(source: nil)?.location ?? target
    let source = CGEventSource(stateID: .hidSystemState)
    for step in 1...12 {
        let t = Double(step) / 12
        let point = CGPoint(x: start.x + (target.x - start.x) * t, y: start.y + (target.y - start.y) * t)
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(10_000)
    }
case "hit":
    // Which app the pointer would hit at a point: click-through windows are skipped.
    var element: AXUIElement?
    let result = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(args[2])!, Float(args[3])!, &element)
    var pid: pid_t = 0
    if let element { AXUIElementGetPid(element, &pid) }
    print("hit pid=\(pid) app=\(NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?") ax=\(result.rawValue)")
case "click":
    let point = CGPoint(x: Double(args[2])!, y: Double(args[3])!)
    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(30_000)
    }
default:
    print("usage: probe launch|windows|move")
}
