// Side A — a tiny floating turntable for Spotify.
// Talks to the Spotify desktop app through Apple Events (no login, no API key),
// listens for Spotify's own "playback changed" broadcast instead of polling,
// and spins the record with a Core Animation layer so the GPU does the work.

import SwiftUI
import AppKit
import Combine
import ServiceManagement
import Carbon.HIToolbox
import IOKit.ps

// MARK: - Finishes (themes)

struct Theme {
    var top: Color
    var bot: Color
    var ink: Color          // text + icons
    var inkDim: Double      // secondary text opacity
    var edgeHi: Double      // top-edge highlight
    var grain: Double
    var wood: Bool
    var glow: Double        // the faint pool of lamp light
}

enum Finish: String, CaseIterable, Identifiable {
    case graphite, walnut, cream, matte
    var id: Self { self }
    var name: String {
        switch self { case .graphite: "Graphite"; case .walnut: "Walnut"; case .cream: "Cream"; case .matte: "Matte Black" }
    }
    var theme: Theme {
        let cream = Color(red: 0.94, green: 0.91, blue: 0.86)
        switch self {
        case .graphite:
            return Theme(top: Color(red: 0.135, green: 0.133, blue: 0.140), bot: Color(red: 0.078, green: 0.077, blue: 0.083),
                         ink: cream, inkDim: 0.42, edgeHi: 0.13, grain: 0.045, wood: false, glow: 0.05)
        case .walnut:
            return Theme(top: Color(red: 0.32, green: 0.20, blue: 0.125), bot: Color(red: 0.19, green: 0.115, blue: 0.07),
                         ink: cream, inkDim: 0.55, edgeHi: 0.16, grain: 0.05, wood: true, glow: 0.06)
        case .cream:
            return Theme(top: Color(red: 0.935, green: 0.915, blue: 0.875), bot: Color(red: 0.855, green: 0.83, blue: 0.785),
                         ink: Color(red: 0.16, green: 0.15, blue: 0.14), inkDim: 0.5, edgeHi: 0.7, grain: 0.05, wood: false, glow: 0.25)
        case .matte:
            return Theme(top: Color(white: 0.058), bot: Color(white: 0.038),
                         ink: cream, inkDim: 0.40, edgeHi: 0.07, grain: 0.03, wood: false, glow: 0.025)
        }
    }
    /// The platter mat that shows around the record's edge.
    var mat: CGColor {
        switch self {
        case .graphite: CGColor(red: 0.17, green: 0.17, blue: 0.18, alpha: 1)    // grey felt
        case .walnut:   CGColor(red: 0.60, green: 0.45, blue: 0.31, alpha: 1)    // cork
        case .cream:    CGColor(red: 0.47, green: 0.27, blue: 0.16, alpha: 1)    // cognac leather
        case .matte:    CGColor(red: 0.07, green: 0.07, blue: 0.075, alpha: 1)   // rubber
        }
    }
    /// Black anodized platter rim instead of bare aluminium.
    var darkRim: Bool { self == .matte }
    /// Older decks curve the arm into an S; modern ones keep it short and straight.
    var curvedArm: Bool { self == .walnut || self == .cream }
}

private struct ThemeKey: EnvironmentKey { static let defaultValue = Finish.graphite.theme }
extension EnvironmentValues {
    var theme: Theme { get { self[ThemeKey.self] } set { self[ThemeKey.self] = newValue } }
}

extension Color {
    static let cream = Color(red: 0.94, green: 0.91, blue: 0.86)
    static let sleeveBlank = Color(red: 0.90, green: 0.87, blue: 0.81)
    static let silverHi = Color(white: 0.95)
    static let silverLo = Color(white: 0.55)
}

let silver = LinearGradient(colors: [.silverLo, .silverHi, Color(white: 0.68)],
                            startPoint: .leading, endPoint: .trailing)

// MARK: - Spotify bridge

final class Spotify: ObservableObject {
    @Published var title = ""
    @Published var artist = ""
    @Published var isPlaying = false
    @Published var art: NSImage?
    @Published var artTint: NSColor?            // the cover's main color, for colored vinyl
    @Published var pressing: Pressing?          // a pressing made from the cover's colors
    @Published var duration: Double = 0
    @Published var loaded = false

    /// The last few albums you played, newest first (one per album).
    @Published private(set) var crate: [Past] = []
    @Published private(set) var covers: [String: NSImage] = [:]

    struct Past: Codable, Equatable {
        var art: String
        var uri: String
        var title: String
        var artist: String
    }
    static let crateSize = 5

    private var position: Double = 0
    private var stamp = Date()
    private var trackID = ""
    private var artURL = ""
    private var current: Past?

    init() {
        if let data = UserDefaults.standard.data(forKey: "crate"),
           let saved = try? JSONDecoder().decode([Past].self, from: data) { crate = saved }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.spotify.client.PlaybackStateChanged"),
            object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        refresh()
    }

    func progress(_ now: Date) -> Double {
        guard duration > 0, loaded else { return 0 }
        let p = position + (isPlaying ? now.timeIntervalSince(stamp) : 0)
        return min(max(p / duration, 0), 1)
    }

    func refresh() {
        let src = """
        if application "Spotify" is running then
          tell application "Spotify"
            if player state is stopped then return "STOPPED"
            set t to current track
            set a to ""
            try
              set a to artwork url of t
            end try
            return (name of t) & "|||" & (artist of t) & "|||" & (player state as string) & "|||" & (player position as string) & "|||" & ((duration of t) as string) & "|||" & a & "|||" & (id of t)
          end tell
        end if
        return "OFF"
        """
        guard let out = run(src) else { return }
        if out == "OFF" || out == "STOPPED" { loaded = false; isPlaying = false; return }
        let f = out.components(separatedBy: "|||")
        guard f.count >= 7 else { return }
        title = f[0]
        artist = f[1]
        isPlaying = f[2] == "playing"
        position = Double(f[3].replacingOccurrences(of: ",", with: ".")) ?? 0
        stamp = Date()
        duration = (Double(f[4].replacingOccurrences(of: ",", with: ".")) ?? 0) / 1000
        loaded = true
        if f[6] != trackID {
            trackID = f[6]
            newTrack(Past(art: f[5], uri: f[6], title: f[0], artist: f[1]))
        }
    }

    // When the album changes, the one that was playing goes on the front of the crate.
    private func newTrack(_ now: Past) {
        if now.art != artURL {
            if let prev = current, !prev.art.isEmpty {
                crate.removeAll { $0.art == prev.art }
                crate.insert(prev, at: 0)
            }
            crate.removeAll { $0.art == now.art }
            if crate.count > Spotify.crateSize { crate = Array(crate.prefix(Spotify.crateSize)) }
            if let data = try? JSONEncoder().encode(crate) { UserDefaults.standard.set(data, forKey: "crate") }
            artURL = now.art
        }
        current = now
        let url = now.art
        load(url) { [weak self] img in
            guard let self, self.artURL == url else { return }
            self.art = img
            self.artTint = img.flatMap(Spotify.mainColor)
            self.pressing = img.flatMap { Pressing.make(art: $0, id: url) }
        }
    }

    /// Fetch covers lazily, only for the records you can currently see.
    func want(_ entries: ArraySlice<Past>) {
        for e in entries where covers[e.art] == nil { load(e.art) { _ in } }
    }

    private func load(_ url: String, done: @escaping (NSImage?) -> Void) {
        if let img = covers[url] { done(img); return }
        guard !url.isEmpty, let u = URL(string: url) else { done(nil); return }
        URLSession.shared.dataTask(with: u) { [weak self] data, _, _ in
            let img = data.flatMap { NSImage(data: $0) }
            DispatchQueue.main.async {
                if let img { self?.covers[url] = img }
                done(img)
            }
        }.resume()
    }

    /// The cover's most characteristic color (weighted toward saturated pixels), toned for pressed vinyl.
    static func mainColor(_ img: NSImage) -> NSColor? {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let n = 16
        var px = [UInt8](repeating: 0, count: n * n * 4)
        guard let ctx = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        var r = 0.0, g = 0.0, b = 0.0, total = 0.0
        for i in stride(from: 0, to: px.count, by: 4) {
            let c = NSColor(red: CGFloat(px[i]) / 255, green: CGFloat(px[i + 1]) / 255, blue: CGFloat(px[i + 2]) / 255, alpha: 1)
            let w = Double(c.saturationComponent * c.saturationComponent * c.brightnessComponent) + 0.002
            r += Double(c.redComponent) * w; g += Double(c.greenComponent) * w; b += Double(c.blueComponent) * w
            total += w
        }
        let avg = NSColor(red: CGFloat(r / total), green: CGFloat(g / total), blue: CGFloat(b / total), alpha: 1)
        return NSColor(hue: avg.hueComponent,
                       saturation: min(1, avg.saturationComponent * 1.1),
                       brightness: min(max(avg.brightnessComponent, 0.30), 0.48), alpha: 1)
    }

    @discardableResult
    private func run(_ source: String) -> String? {
        var err: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&err)
        if let err { NSLog("Side A: AppleScript error \(err)"); return nil }
        return result?.stringValue
    }

    private func send(_ cmd: String) { run("tell application \"Spotify\" to \(cmd)") }

    private func freeze() { position = progress(Date()) * duration; stamp = Date() }

    func playPause() { isPlaying ? pause() : play() }
    func play()  { guard !isPlaying else { return }; stamp = Date(); isPlaying = true; send("play") }
    func pause() { guard isPlaying else { return }; freeze(); isPlaying = false; send("pause") }
    func next()     { send("next track") }
    func previous() { send("previous track") }
    func seek(_ frac: Double) {
        guard duration > 0 else { return }
        let s = frac * duration
        position = s; stamp = Date()
        send("set player position to \(String(format: "%.2f", s))")
    }
}

// MARK: - Power (battery / Low Power Mode)

final class Power: ObservableObject {
    @Published var saving = false
    private var timer: Timer?
    init() {
        update()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.update() }
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.update()
        }
    }
    func update() {
        var battery = false
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? {
            battery = type == kIOPSBatteryPowerValue
        }
        let s = battery || ProcessInfo.processInfo.isLowPowerModeEnabled
        if s != saving { saving = s }
    }
}

// MARK: - Preferences

enum Mode: String { case record, pill }

enum SpinSpeed: String, CaseIterable, Identifiable {
    case slow, rpm33, rpm45
    var id: Self { self }
    var label: String { switch self { case .slow: "Slow"; case .rpm33: "33⅓"; case .rpm45: "45" } }
    var seconds: Double { switch self { case .slow: 5.0; case .rpm33: 1.8; case .rpm45: 1.333 } }
}

enum VinylColor: String, CaseIterable, Identifiable {
    case black, album, pressed
    var id: Self { self }
}

enum HideRule: String, CaseIterable, Identifiable {
    case never, paused, closed
    var id: Self { self }
    var label: String { switch self { case .never: "Never"; case .paused: "When paused"; case .closed: "When Spotify is closed" } }
}

enum Shortcut: String, CaseIterable, Identifiable {
    case off, optCmdS, ctrlOptS, optCmdV
    var id: Self { self }
    var label: String { switch self { case .off: "None"; case .optCmdS: "⌥⌘S"; case .ctrlOptS: "⌃⌥S"; case .optCmdV: "⌥⌘V" } }
    var combo: (key: UInt32, mods: UInt32)? {
        switch self {
        case .off: nil
        case .optCmdS: (UInt32(kVK_ANSI_S), UInt32(optionKey | cmdKey))
        case .ctrlOptS: (UInt32(kVK_ANSI_S), UInt32(controlKey | optionKey))
        case .optCmdV: (UInt32(kVK_ANSI_V), UInt32(optionKey | cmdKey))
        }
    }
}

enum Limits {
    static let minDisc: CGFloat = 100      // you can drag down to this…
    static let pillBelow: CGFloat = 122    // …and letting go under this turns it into a pill
    static let maxDisc: CGFloat = 380
    static let pillH: CGFloat = 40
    static let pillMinW: CGFloat = 200
    static let pillMaxW: CGFloat = 420
    static let recordAbove: CGFloat = 408  // stretch the pill to the end and it becomes a record again
    static let pullToRecord: CGFloat = 46  // or drag the pill's top/bottom edge this far
    static let presets: [(String, CGFloat)] = [("Small", 140), ("Medium", 190), ("Large", 260)]
    static let edge: CGFloat = 11          // grab zone along every edge
    static let corner: CGFloat = 22        // and a bigger one at the corners
}

final class Prefs: ObservableObject {
    private static let ud = UserDefaults.standard
    private static func get<T: RawRepresentable>(_ k: String, _ d: T) -> T where T.RawValue == String {
        T(rawValue: ud.string(forKey: k) ?? "") ?? d
    }
    private static func bool(_ k: String, _ d: Bool) -> Bool { ud.object(forKey: k) as? Bool ?? d }
    private func save(_ v: Any, _ k: String) { Prefs.ud.set(v, forKey: k) }

    @Published var mode: Mode               = get("mode", .record)       { didSet { save(mode.rawValue, "mode") } }
    @Published var onTop: Bool              = bool("onTop", true)        { didSet { save(onTop, "onTop") } }
    @Published var finish: Finish           = get("finish", .graphite)   { didSet { save(finish.rawValue, "finish") } }
    @Published var vinyl: VinylColor        = get("vinyl", .black)       { didSet { save(vinyl.rawValue, "vinyl") } }
    @Published var showSleeve: Bool         = bool("showSleeve", true)   { didSet { save(showSleeve, "showSleeve") } }
    @Published var showCrate: Bool          = bool("showCrate", true)    { didSet { save(showCrate, "showCrate") } }
    @Published var spin: SpinSpeed          = get("spin", .slow)         { didSet { save(spin.rawValue, "spin") } }
    @Published var hide: HideRule           = get("hide", .never)        { didSet { save(hide.rawValue, "hide") } }
    @Published var saveBattery: Bool        = bool("saveBattery", false)  { didSet { save(saveBattery, "saveBattery") } }
    @Published var shortcut: Shortcut       = get("shortcut", .optCmdS)  { didSet { save(shortcut.rawValue, "shortcut") } }
    @Published var pillArtist: Bool         = bool("pillArtist", true)   { didSet { save(pillArtist, "pillArtist") } }
    @Published var pillProgress: Bool       = bool("pillProgress", true) { didSet { save(pillProgress, "pillProgress") } }
    @Published var dustCover: Bool          = bool("dustCover", true)    { didSet { save(dustCover, "dustCover") } }
    @Published var hoverControls: Bool      = bool("hoverControls", true) { didSet { save(hoverControls, "hoverControls") } }

    var disc: CGFloat {
        get { CGFloat(Prefs.ud.object(forKey: "disc2") as? Double ?? 190) }
        set { save(Double(newValue), "disc2") }
    }
    /// The record window's size, any shape you like (nil = the default shape for `disc`).
    var recordSize: CGSize? {
        get {
            guard let w = Prefs.ud.object(forKey: "recW") as? Double, let h = Prefs.ud.object(forKey: "recH") as? Double else { return nil }
            return CGSize(width: w, height: h)
        }
        set {
            if let v = newValue { save(Double(v.width), "recW"); save(Double(v.height), "recH") }
            else { Prefs.ud.removeObject(forKey: "recW"); Prefs.ud.removeObject(forKey: "recH") }
        }
    }
    var pillWidth: CGFloat {
        get { CGFloat(Prefs.ud.object(forKey: "pillWidth") as? Double ?? 250) }
        set { save(Double(newValue), "pillWidth") }
    }
    func toggleMode() { mode = mode == .pill ? .record : .pill }
}

// MARK: - Global show/hide shortcut (Carbon hot keys: no extra permissions needed)

final class HotKey {
    static var action: (() -> Void)?
    private var ref: EventHotKeyRef?
    private static var installed = false

    func set(_ s: Shortcut) {
        if let ref { UnregisterEventHotKey(ref); self.ref = nil }
        guard let c = s.combo else { return }
        if !HotKey.installed {
            HotKey.installed = true
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                HotKey.action?(); return noErr
            }, 1, &spec, nil, nil)
        }
        let id = EventHotKeyID(signature: OSType(0x53494441), id: 1)   // "SIDA"
        RegisterEventHotKey(c.key, c.mods, id, GetApplicationEventTarget(), 0, &ref)
    }
}

// MARK: - Pressings (records pressed from the cover's own colors)

struct Pressing: Equatable {
    enum Style: Int, CaseIterable { case marble, splatter, clear, picture, split }
    let style: Style
    let colors: [NSColor]       // main, second, light
    let seed: UInt64
    let art: CGImage?
    let key: String
    static func == (a: Pressing, b: Pressing) -> Bool { a.key == b.key }

    /// The same album always gets the same pressing.
    static func make(art img: NSImage, id: String) -> Pressing? {
        guard let cols = palette(img) else { return nil }
        var h: UInt64 = 0xcbf29ce484222325
        for b in id.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        let style = Style.allCases[Int(h % UInt64(Style.allCases.count))]
        return Pressing(style: style, colors: cols, seed: h | 1,
                        art: img.cgImage(forProposedRect: nil, context: nil, hints: nil), key: id)
    }

    /// Two strong colors far apart on the color wheel, plus a light one, toned like pressed vinyl.
    static func palette(_ img: NSImage) -> [NSColor]? {
        guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let n = 24
        var px = [UInt8](repeating: 0, count: n * n * 4)
        guard let ctx = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        let bins = 12
        var w = [Double](repeating: 0, count: bins)
        var rgb = [[Double]](repeating: [0, 0, 0], count: bins)
        var light = [0.0, 0.0, 0.0], lightN = 0.0
        for i in stride(from: 0, to: px.count, by: 4) {
            let c = NSColor(red: CGFloat(px[i]) / 255, green: CGFloat(px[i + 1]) / 255, blue: CGFloat(px[i + 2]) / 255, alpha: 1)
            let s = Double(c.saturationComponent), v = Double(c.brightnessComponent)
            if v > 0.72 && s < 0.35 {
                light[0] += Double(c.redComponent); light[1] += Double(c.greenComponent); light[2] += Double(c.blueComponent); lightN += 1
            }
            let k = min(bins - 1, Int(Double(c.hueComponent) * Double(bins)))
            let wt = s * s * v + 0.001
            w[k] += wt
            rgb[k][0] += Double(c.redComponent) * wt; rgb[k][1] += Double(c.greenComponent) * wt; rgb[k][2] += Double(c.blueComponent) * wt
        }
        func color(_ k: Int) -> NSColor {
            NSColor(red: CGFloat(rgb[k][0] / w[k]), green: CGFloat(rgb[k][1] / w[k]), blue: CGFloat(rgb[k][2] / w[k]), alpha: 1)
        }
        func vinyl(_ c: NSColor, lo: CGFloat = 0.32, hi: CGFloat = 0.62) -> NSColor {
            NSColor(hue: c.hueComponent, saturation: min(1, c.saturationComponent * 1.15),
                    brightness: min(max(c.brightnessComponent, lo), hi), alpha: 1)
        }
        guard let first = w.indices.max(by: { w[$0] < w[$1] }) else { return nil }
        let main = vinyl(color(first))
        let far = w.indices.filter { i in let d = abs(i - first); return min(d, bins - d) >= 3 }
        let second: NSColor
        if let k = far.max(by: { w[$0] < w[$1] }), w[k] > w[first] * 0.12 {
            second = vinyl(color(k))
        } else {
            // a near-monochrome cover: use a deeper shade of the same color
            second = NSColor(hue: main.hueComponent, saturation: main.saturationComponent,
                             brightness: main.brightnessComponent * 0.55, alpha: 1)
        }
        let paper = lightN > 4
            ? NSColor(red: CGFloat(light[0] / lightN), green: CGFloat(light[1] / lightN), blue: CGFloat(light[2] / lightN), alpha: 1)
            : NSColor(red: 0.93, green: 0.89, blue: 0.82, alpha: 1)
        return [main, second, vinyl(paper, lo: 0.78, hi: 0.95)]
    }
}

// MARK: - Textures (drawn once per size, cached)

enum Vinyl {
    private static func context(_ px: Int) -> CGContext? {
        CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    static func grooves(px: Int, tint: NSColor? = nil) -> CGImage? { record(px: px, tint: tint, pressing: nil) }

    /// The record: near-black, one album color, or a pressing; fine grooves, track gaps, a soft rim.
    static func record(px: Int, tint: NSColor?, pressing: Pressing?) -> CGImage? {
        guard px > 0, let ctx = context(px) else { return nil }
        let s = CGFloat(px), R = s / 2, c = CGPoint(x: R, y: R)
        func ring(_ r: CGFloat) -> CGRect { CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2) }

        var seed: UInt64 = pressing?.seed ?? 0x9E3779B97F4A7C15
        func rnd() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat((seed >> 33) % 10000) / 10000
        }

        ctx.saveGState()
        ctx.addEllipse(in: ring(R)); ctx.clip()
        var colored = tint != nil
        if let p = pressing {
            colored = true
            let a = p.colors[0].cgColor, b = p.colors[1].cgColor, l = p.colors[2].cgColor
            switch p.style {
            case .marble:
                ctx.setFillColor(a); ctx.fill(ring(R))
                ctx.setLineCap(.round); ctx.setLineJoin(.round)
                for i in 0..<10 {
                    let col = i % 3 == 2 ? l : b
                    let path = CGMutablePath()
                    var ang = rnd() * 2 * .pi, rr = R * (0.2 + rnd() * 0.75)
                    path.move(to: CGPoint(x: c.x + cos(ang) * rr, y: c.y + sin(ang) * rr))
                    for _ in 0..<5 {
                        ang += 0.5 + rnd() * 0.9
                        let r2 = R * (0.2 + rnd() * 0.8)
                        let ctl = CGPoint(x: c.x + cos(ang - 0.4) * r2 * 1.2, y: c.y + sin(ang - 0.4) * r2 * 1.2)
                        path.addQuadCurve(to: CGPoint(x: c.x + cos(ang) * r2, y: c.y + sin(ang) * r2), control: ctl)
                        rr = r2
                    }
                    let w = R * (0.06 + rnd() * 0.10)
                    // soft edges: the same swirl laid down wide and faint, then narrow and stronger
                    for (k, al) in [(2.6, 0.07), (1.8, 0.12), (1.1, 0.18), (0.5, 0.26)] {
                        ctx.setStrokeColor(col.copy(alpha: al) ?? col)
                        ctx.setLineWidth(w * CGFloat(k))
                        ctx.addPath(path); ctx.strokePath()
                    }
                }
            case .splatter:
                ctx.setFillColor(l); ctx.fill(ring(R))
                for _ in 0..<150 {
                    ctx.setFillColor(rnd() < 0.55 ? a : b)
                    let ang = rnd() * 2 * .pi, dist = sqrt(rnd()) * R
                    let sz = R * (0.006 + rnd() * rnd() * 0.05)
                    ctx.saveGState()
                    ctx.translateBy(x: c.x + cos(ang) * dist, y: c.y + sin(ang) * dist)
                    ctx.rotate(by: rnd() * .pi)
                    ctx.fillEllipse(in: CGRect(x: -sz, y: -sz * (0.4 + rnd() * 0.6), width: sz * 2, height: sz * (0.8 + rnd() * 1.2)))
                    ctx.restoreGState()
                }
            case .clear:
                // thinner-looking in the middle, denser toward the edge, like light through colored acrylic
                let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                   colors: [a.copy(alpha: 0.30)!, a.copy(alpha: 0.55)!, a.copy(alpha: 0.85)!] as CFArray,
                                   locations: [0, 0.75, 1])!
                ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: R, options: [])
            case .picture:
                if let art = p.art { ctx.draw(art, in: ring(R)) } else { ctx.setFillColor(a); ctx.fill(ring(R)) }
                ctx.setFillColor(CGColor(gray: 0, alpha: 0.12)); ctx.fill(ring(R))
            case .split:
                ctx.setFillColor(a); ctx.fill(CGRect(x: 0, y: R, width: s, height: R))
                ctx.setFillColor(b); ctx.fill(CGRect(x: 0, y: 0, width: s, height: R))
            }
        } else {
            ctx.setFillColor(tint?.cgColor ?? CGColor(red: 0.038, green: 0.038, blue: 0.044, alpha: 1))
            ctx.fill(ring(R))
        }
        ctx.restoreGState()

        let step = max(1.0, R / 160)
        ctx.setLineWidth(max(0.5, step * 0.5))
        var r = R * 0.38
        while r < R * 0.965 {
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.02 + 0.045 * rnd()))
            ctx.strokeEllipse(in: ring(r))
            r += step
        }
        ctx.setLineWidth(step * 1.8)
        ctx.setStrokeColor(CGColor(gray: 0, alpha: pressing?.style == .picture ? 0.12 : colored ? 0.18 : 0.6))
        for f: CGFloat in [0.50, 0.61, 0.72, 0.84] { ctx.strokeEllipse(in: ring(R * f)) }

        ctx.setLineWidth(max(1, R * 0.014))
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.07))
        ctx.strokeEllipse(in: ring(R * 0.985))
        return ctx.makeImage()
    }

    /// The light catching the grooves, brightest along the line toward the lamp. It never rotates
    /// with the record; it only turns when the window moves under the light.
    static let sheenAngle: CGFloat = 0.85
    static func sheen(px: Int) -> CGImage? {
        guard px > 0, let ctx = context(px) else { return nil }
        let s = CGFloat(px), R = s / 2, c = CGPoint(x: R, y: R)
        let ringPath = CGMutablePath()
        ringPath.addEllipse(in: CGRect(x: c.x - R * 0.97, y: c.y - R * 0.97, width: R * 1.94, height: R * 1.94))
        ringPath.addEllipse(in: CGRect(x: c.x - R * 0.36, y: c.y - R * 0.36, width: R * 0.72, height: R * 0.72))
        ctx.addPath(ringPath)
        ctx.clip(using: .evenOdd)
        for deg in 0..<360 {
            let a = Double(deg) * .pi / 180
            let k = max(0, cos(2 * (a - Double(sheenAngle))))
            let w = pow(k, 8) * 0.13 + pow(k, 2) * 0.02
            guard w > 0.002 else { continue }
            ctx.setFillColor(CGColor(gray: 1, alpha: w))
            ctx.move(to: c)
            ctx.addArc(center: c, radius: R, startAngle: a, endAngle: a + .pi / 180 * 1.05, clockwise: false)
            ctx.closePath()
            ctx.fillPath()
        }
        return ctx.makeImage()
    }

    /// The center label: the cover (or plain paper) with fine print running around the edge.
    static func label(px: Int, art: CGImage?, text: String) -> CGImage? {
        guard px > 0, let ctx = context(px) else { return nil }
        let s = CGFloat(px), R = s / 2, c = CGPoint(x: R, y: R)
        ctx.addEllipse(in: CGRect(x: 0, y: 0, width: s, height: s)); ctx.clip()
        let ink: CGColor
        if let art {
            // fill the circle with the cover, cropped square
            let side = CGFloat(min(art.width, art.height))
            let crop = art.cropping(to: CGRect(x: (CGFloat(art.width) - side) / 2, y: (CGFloat(art.height) - side) / 2,
                                               width: side, height: side)) ?? art
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: s, height: s))
            // a darker band around the edge so the print stays readable on any cover
            let band = CGMutablePath()
            band.addEllipse(in: CGRect(x: 0, y: 0, width: s, height: s))
            band.addEllipse(in: CGRect(x: R * 0.25, y: R * 0.25, width: R * 1.5, height: R * 1.5))
            ctx.addPath(band); ctx.setFillColor(CGColor(gray: 0, alpha: 0.42)); ctx.fillPath(using: .evenOdd)
            ink = CGColor(gray: 1, alpha: 0.86)
        } else {
            ctx.setFillColor(CGColor(red: 0.91, green: 0.87, blue: 0.80, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: s, height: s))
            ctx.setStrokeColor(CGColor(red: 0.25, green: 0.2, blue: 0.17, alpha: 0.35)); ctx.setLineWidth(max(1, R * 0.012))
            ctx.strokeEllipse(in: CGRect(x: R * 0.25, y: R * 0.25, width: R * 1.5, height: R * 1.5))
            ink = CGColor(red: 0.2, green: 0.16, blue: 0.13, alpha: 0.9)
        }
        // curved print, reading clockwise
        ctx.textMatrix = .identity
        let font = NSFont.systemFont(ofSize: R * 0.13, weight: .semibold)
        let radius = R * 0.83
        let circ = 2 * .pi * radius
        var glyphs: [(CTLine, CGFloat)] = []
        func measure(_ str: String) -> [(CTLine, CGFloat)] {
            str.map { ch in
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(ch), attributes: [
                    .font: font, .foregroundColor: NSColor(cgColor: ink) ?? .white]))
                return (line, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
            }
        }
        let unit = measure(text)
        let unitW = unit.reduce(0) { $0 + $1.1 }
        guard unitW > 0 else { return ctx.makeImage() }
        let reps = max(1, Int(circ / unitW))
        for _ in 0..<reps { glyphs += unit }
        let total = glyphs.reduce(0) { $0 + $1.1 }
        let gap = max(0, (circ - total) / CGFloat(glyphs.count))
        var a: CGFloat = 0
        for (line, w) in glyphs {
            let mid = a + (w / 2) / radius
            ctx.saveGState()
            ctx.translateBy(x: c.x + radius * sin(mid), y: c.y + radius * cos(mid))
            ctx.rotate(by: -mid)
            ctx.textPosition = CGPoint(x: -w / 2, y: -font.capHeight / 2)
            CTLineDraw(line, ctx)
            ctx.restoreGState()
            a += (w + gap) / radius
        }
        return ctx.makeImage()
    }

    /// The platter under the record: the mat showing past the edge, and a machined rim with strobe dots.
    /// `record` is the record's diameter as a fraction of the platter's.
    static func platter(px: Int, mat: CGColor, darkRim: Bool, record: CGFloat) -> CGImage? {
        guard px > 0, let ctx = context(px) else { return nil }
        let s = CGFloat(px), R = s / 2, c = CGPoint(x: R, y: R)
        func ring(_ r: CGFloat) -> CGRect { CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2) }
        let rimIn = R * (record + (1 - record) * 0.42)
        // rim: a metal band, lit from the top
        let metal = darkRim ? (0.13, 0.22) : (0.52, 0.80)
        let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(),
                              colors: [CGColor(gray: metal.1, alpha: 1), CGColor(gray: metal.0, alpha: 1)] as CFArray,
                              locations: [0, 1])!
        ctx.saveGState()
        ctx.addEllipse(in: ring(R)); ctx.clip()
        ctx.drawLinearGradient(grad, start: CGPoint(x: c.x, y: s), end: CGPoint(x: c.x, y: 0), options: [])
        ctx.restoreGState()
        // strobe dots around the rim
        let dots = 90
        let dotR = (R - rimIn) * 0.2
        ctx.setFillColor(darkRim ? CGColor(gray: 0.5, alpha: 0.9) : CGColor(gray: 0.18, alpha: 0.75))
        for i in 0..<dots {
            let a = CGFloat(i) / CGFloat(dots) * 2 * .pi
            let rr = (R + rimIn) / 2
            ctx.fillEllipse(in: CGRect(x: c.x + cos(a) * rr - dotR, y: c.y + sin(a) * rr - dotR, width: dotR * 2, height: dotR * 2))
        }
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.35)); ctx.setLineWidth(max(0.5, R * 0.004))
        ctx.strokeEllipse(in: ring(rimIn))
        // the mat
        ctx.setFillColor(mat); ctx.fillEllipse(in: ring(rimIn - R * 0.002))
        return ctx.makeImage()
    }

    private static func gray(w: Int, h: Int, seed s0: UInt64, _ f: (Int, Int, Double) -> Double) -> CGImage? {
        var buf = [UInt8](repeating: 0, count: w * h)
        var seed = s0
        for y in 0..<h { for x in 0..<w {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let n = Double((seed >> 40) & 0xFF) / 255
            buf[y * w + x] = UInt8(max(0, min(255, f(x, y, n) * 255)))
        }}
        guard let provider = CGDataProvider(data: Data(buf) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Fine film grain for the plinth, tiled.
    static let grain: CGImage? = gray(w: 160, h: 160, seed: 0xD1B54A32D192ED03) { _, _, n in n }

    /// Long, gently wavy wood grain for the Walnut finish, tiled.
    static let wood: CGImage? = gray(w: 1024, h: 760, seed: 0xA24BAED4963EE407) { x, y, n in
        let fx = Double(x), fy = Double(y)
        let wave = sin(fy * 0.085 + 2.4 * sin(fx * 0.0123) + 0.9 * sin(fx * 0.031 + fy * 0.02))
        let fine = sin(fy * 0.55 + 1.5 * sin(fx * 0.02))
        return 0.5 + 0.22 * wave + 0.06 * fine + (n - 0.5) * 0.08
    }
}

// MARK: - Spinning disc

/// How big the platter is next to the record it carries.
let platterScale: CGFloat = 1.07

struct PlatterLook: Equatable {
    var mat: CGColor
    var darkRim: Bool
}

/// The record (and its platter) spin on a Core Animation layer. Starting and stopping run frame by
/// frame so the platter has weight: it takes a moment to come up to speed and coasts to a stop.
/// At full speed it hands off to a repeating GPU animation, so steady play costs almost nothing.
final class DiscNSView: NSView {
    private let spinner = CALayer(), platterL = CALayer(), disc = CALayer(), label = CALayer(), hole = CALayer(), sheen = CALayer()
    private var lastPx = 0
    private var duration = 5.0
    private var pending: DispatchWorkItem?

    private var angle: CGFloat = 0
    private var vel: CGFloat = 0       // 0 = stopped, 1 = full speed
    private var target: CGFloat = 0
    private var link: CADisplayLink?
    private var lastT: CFTimeInterval = 0
    private var steady = false
    private var moveObservers: [NSObjectProtocol] = []

    var art: NSImage? { didSet { if art !== oldValue { updateLabel() } } }
    var labelText = "" { didSet { if labelText != oldValue { updateLabel() } } }
    var tint: NSColor? { didSet { if tint != oldValue, lastPx > 0 { redraw(lastPx) } } }
    var pressing: Pressing? {
        didSet {
            guard pressing != oldValue else { return }
            if lastPx > 0 { redraw(lastPx) }
            if (pressing?.style == .picture) != (oldValue?.style == .picture) { updateLabel() }
        }
    }
    var platter: PlatterLook? {
        didSet { if platter != oldValue { needsLayout = true; if lastPx > 0 { redraw(lastPx) } } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(spinner)
        spinner.addSublayer(platterL)
        spinner.addSublayer(disc)
        spinner.addSublayer(label)
        spinner.addSublayer(hole)
        layer?.addSublayer(sheen)
        label.masksToBounds = true
        label.borderColor = CGColor(gray: 0, alpha: 0.35)
        label.borderWidth = 0.5
        hole.backgroundColor = CGColor(red: 0.09, green: 0.085, blue: 0.08, alpha: 1)
        hole.borderColor = CGColor(gray: 1, alpha: 0.25)
        hole.borderWidth = 0.5
        updateLabel()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // MARK: spin

    func setDuration(_ d: Double) {
        guard d != duration else { return }
        duration = d
        if steady { leaveSteady(); enterSteady() }
    }

    func setSpinning(_ on: Bool) {
        let t: CGFloat = on ? 1 : 0
        guard t != target else { return }
        target = t
        leaveSteady()
        startLink()
    }

    private func setAngle(_ a: CGFloat) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        spinner.setValue(a, forKeyPath: "transform.rotation.z")
        CATransaction.commit()
    }

    private func leaveSteady() {
        guard steady else { return }
        if let p = spinner.presentation()?.value(forKeyPath: "transform.rotation.z") as? CGFloat { angle = p }
        spinner.removeAnimation(forKey: "spin")
        setAngle(angle)
        steady = false
    }

    private func enterSteady() {
        let a = CABasicAnimation(keyPath: "transform.rotation.z")
        a.fromValue = angle
        a.toValue = angle - 2 * .pi           // clockwise
        a.duration = duration
        a.repeatCount = .infinity
        spinner.add(a, forKey: "spin")
        steady = true
    }

    private func startLink() {
        guard link == nil, window != nil else { return }
        let l = displayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
        lastT = 0
    }

    @objc private func tick(_ l: CADisplayLink) {
        let now = l.timestamp
        let dt = lastT == 0 ? 1.0 / 60 : min(0.05, now - lastT)
        lastT = now
        // about 0.9 s to come up to speed, about 1.6 s to coast down
        if target > vel { vel = min(target, vel + CGFloat(dt / 0.9)) } else { vel = max(target, vel - CGFloat(dt / 1.6)) }
        let eased = target > 0 ? vel * vel * (3 - 2 * vel) : vel * (2 - vel)
        angle -= eased * 2 * .pi * CGFloat(dt / duration)
        angle = angle.truncatingRemainder(dividingBy: 2 * .pi)
        setAngle(angle)
        if vel == target {
            link?.invalidate(); link = nil
            if target == 1 { enterSteady() }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        moveObservers.forEach { NotificationCenter.default.removeObserver($0) }
        moveObservers = []
        guard let w = window else { link?.invalidate(); link = nil; return }
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification] {
            moveObservers.append(NotificationCenter.default.addObserver(forName: name, object: w, queue: .main) { [weak self] _ in
                self?.updateLight()
            })
        }
        updateLight()
        if vel != target { startLink() }
    }

    deinit { moveObservers.forEach { NotificationCenter.default.removeObserver($0) } }

    /// Picture a lamp above the middle of the screen: the shine on the grooves points at it,
    /// so it swings around as you move the player.
    private func updateLight() {
        guard let w = window, let screen = w.screen ?? NSScreen.main else { return }
        let r = w.convertToScreen(convert(bounds, to: nil))
        let lamp = CGPoint(x: screen.frame.midX, y: screen.frame.maxY + screen.frame.height * 0.15)
        let phi = atan2(lamp.y - r.midY, lamp.x - r.midX)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        sheen.setAffineTransform(CGAffineTransform(rotationAngle: phi - Vinyl.sheenAngle))
        CATransaction.commit()
    }

    // MARK: drawing

    private var recordRect: CGRect {
        let b = bounds
        guard platter != nil else { return b }
        let rd = b.width / platterScale
        return CGRect(x: (b.width - rd) / 2, y: (b.height - rd) / 2, width: rd, height: rd)
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let b = bounds
        let scale = window?.backingScaleFactor ?? 2
        // keep the rotation while re-framing
        let a = spinner.value(forKeyPath: "transform.rotation.z") as? CGFloat ?? 0
        spinner.setValue(0, forKeyPath: "transform.rotation.z")
        spinner.frame = b
        spinner.setValue(a, forKeyPath: "transform.rotation.z")
        platterL.frame = b
        platterL.isHidden = platter == nil
        let rr = recordRect
        disc.frame = rr
        sheen.setAffineTransform(.identity)
        sheen.frame = rr
        let lw = rr.width * 0.36
        label.frame = CGRect(x: b.midX - lw / 2, y: b.midY - lw / 2, width: lw, height: lw)
        label.cornerRadius = lw / 2
        let hw = max(2, rr.width * 0.03)
        hole.frame = CGRect(x: b.midX - hw / 2, y: b.midY - hw / 2, width: hw, height: hw)
        hole.cornerRadius = hw / 2
        for l in [spinner, platterL, disc, label, hole, sheen] { l.contentsScale = scale }
        CATransaction.commit()
        updateLight()

        // While resizing, only redraw on big jumps (the GPU stretches in between),
        // then once more at the exact size when the resizing settles.
        let px = Int(b.width * scale)
        guard px > 0, px != lastPx else { return }
        if lastPx == 0 || abs(Double(px - lastPx)) / Double(lastPx) > 0.2 { redraw(px) }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let now = Int(self.bounds.width * (self.window?.backingScaleFactor ?? 2))
            if now > 0, now != self.lastPx { self.redraw(now) }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func redraw(_ px: Int) {
        lastPx = px
        let rpx = platter == nil ? px : Int(CGFloat(px) / platterScale)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        disc.contents = Vinyl.record(px: rpx, tint: pressing == nil ? tint : nil, pressing: pressing)
        sheen.contents = Vinyl.sheen(px: rpx)
        if let p = platter {
            platterL.contents = Vinyl.platter(px: px, mat: p.mat, darkRim: p.darkRim, record: 1 / platterScale)
        }
        CATransaction.commit()
    }

    private func updateLabel() {
        // a picture disc already shows the cover, so its label is plain paper
        let cover = pressing?.style == .picture ? nil : art?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let img = Vinyl.label(px: 480, art: cover, text: labelText)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        label.contents = img
        CATransaction.commit()
    }
}

struct Disc: NSViewRepresentable {
    var art: NSImage?
    var spinning: Bool
    var tint: NSColor? = nil
    var pressing: Pressing? = nil
    var seconds: Double = 5.0
    var labelText = ""
    var platter: PlatterLook? = nil
    func makeNSView(context: Context) -> DiscNSView { DiscNSView() }
    func updateNSView(_ v: DiscNSView, context: Context) {
        if v.art !== art { v.art = art }
        v.labelText = labelText
        v.tint = tint
        v.pressing = pressing
        v.platter = platter
        v.setDuration(seconds)
        v.setSpinning(spinning)
    }
}

extension NSEvent {
    /// Where this event happened on screen (bottom-left origin), not where the mouse is by now.
    var screenPoint: NSPoint {
        guard let cg = cgEvent?.location, let h = NSScreen.screens.first?.frame.height else { return NSEvent.mouseLocation }
        return NSPoint(x: cg.x, y: h - cg.y)
    }
}

// MARK: - Resizing (every edge and corner is a handle, with Mac's resize arrows)

struct Edges: OptionSet {
    let rawValue: Int
    static let left = Edges(rawValue: 1), right = Edges(rawValue: 2)
    static let top = Edges(rawValue: 4), bottom = Edges(rawValue: 8)
}

final class DragNSView: NSView {
    weak var controller: AppDelegate?
    private var showingResize = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Sits on top of the whole player but only claims clicks in the edge/corner zones.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        return bounds.contains(p) && !edges(at: p).isEmpty ? self : nil
    }

    func edges(at p: NSPoint) -> Edges {
        let b = bounds, e = Limits.edge, c = Limits.corner
        var out: Edges = []
        let nearL = p.x < e, nearR = p.x > b.width - e, nearB = p.y < e, nearT = p.y > b.height - e
        let cornerL = p.x < c, cornerR = p.x > b.width - c, cornerB = p.y < c, cornerT = p.y > b.height - c
        if nearL || (cornerL && (cornerB || cornerT)) { out.insert(.left) }
        if nearR || (cornerR && (cornerB || cornerT)) { out.insert(.right) }
        if nearB || (cornerB && (cornerL || cornerR)) { out.insert(.bottom) }
        if nearT || (cornerT && (cornerL || cornerR)) { out.insert(.top) }
        return out
    }

    // The window never becomes active (so it doesn't steal your keyboard), and macOS only shows
    // resize cursors in active windows, so the cursor is set by hand from a tracking area.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate],
                                       owner: self))
    }

    private func updateCursor(_ e: NSEvent) {
        let ed = edges(at: convert(e.locationInWindow, from: nil))
        if !ed.isEmpty {
            DragNSView.cursor(for: ed).set()
            showingResize = true
        } else if showingResize {
            NSCursor.arrow.set()
            showingResize = false
        }
    }
    override func mouseMoved(with e: NSEvent) { updateCursor(e) }
    override func mouseEntered(with e: NSEvent) { updateCursor(e) }
    override func cursorUpdate(with e: NSEvent) { updateCursor(e) }
    override func mouseExited(with e: NSEvent) {
        if showingResize { NSCursor.arrow.set(); showingResize = false }
    }

    static func cursor(for e: Edges) -> NSCursor {
        if #available(macOS 15.0, *) {
            let pos: NSCursor.FrameResizePosition
            switch e {
            case [.left, .top]: pos = .topLeft
            case [.right, .top]: pos = .topRight
            case [.left, .bottom]: pos = .bottomLeft
            case [.right, .bottom]: pos = .bottomRight
            case [.left]: pos = .left
            case [.right]: pos = .right
            case [.top]: pos = .top
            default: pos = .bottom
            }
            return NSCursor.frameResize(position: pos, directions: .all)
        }
        if e == [.left] || e == [.right] { return .resizeLeftRight }
        if e == [.top] || e == [.bottom] { return .resizeUpDown }
        return .crosshair
    }

    override func mouseDown(with event: NSEvent) {
        guard let window, let controller else { return }
        let ed = edges(at: convert(event.locationInWindow, from: nil))
        guard !ed.isEmpty else { window.performDrag(with: event); return }
        let cursor = DragNSView.cursor(for: ed)

        // Follow the mouse until it's released.
        let start = window.frame
        let origin = event.screenPoint
        var last = origin
        while let e = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            cursor.set()
            last = e.screenPoint
            window.setFrame(controller.resized(from: start, edges: ed, dx: last.x - origin.x, dy: last.y - origin.y),
                            display: true)
            if e.type == .leftMouseUp { break }
        }
        controller.resizeEnded(edges: ed, dy: last.y - origin.y)
    }
}

struct EdgeHandles: NSViewRepresentable {
    func makeNSView(context: Context) -> DragNSView {
        let v = DragNSView()
        v.controller = NSApp.delegate as? AppDelegate
        return v
    }
    func updateNSView(_ v: DragNSView, context: Context) {}
}

// MARK: - What's clickable (everything else moves the window)

/// Where the buttons and the tonearm are, in window coordinates (top-left origin).
enum Hotspots {
    static var buttons: [CGRect] = []
    static var arm: (a: CGPoint, b: CGPoint, r: CGFloat)?
    static func contains(_ p: CGPoint) -> Bool {
        if buttons.contains(where: { $0.insetBy(dx: -2, dy: -2).contains(p) }) { return true }
        guard let arm else { return false }
        let ab = CGPoint(x: arm.b.x - arm.a.x, y: arm.b.y - arm.a.y)
        let len2 = ab.x * ab.x + ab.y * ab.y
        let t = len2 > 0 ? max(0, min(1, ((p.x - arm.a.x) * ab.x + (p.y - arm.a.y) * ab.y) / len2)) : 0
        let q = CGPoint(x: arm.a.x + ab.x * t, y: arm.a.y + ab.y * t)
        return hypot(p.x - q.x, p.y - q.y) <= arm.r
    }
}

struct HotspotKey: PreferenceKey {
    static var defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

extension View {
    /// Marks this view as clickable, so pressing on it doesn't drag the window.
    func hotspot(_ active: Bool = true) -> some View {
        background(GeometryReader { g in
            Color.clear.preference(key: HotspotKey.self, value: active ? [g.frame(in: .global)] : [])
        })
    }
}

// MARK: - Small controls

struct IconButton: View {
    let symbol: String
    let size: CGFloat
    var active = true
    var color: Color? = nil
    let action: () -> Void
    @Environment(\.theme) private var theme
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle((color ?? theme.ink).opacity(hover ? 1 : 0.6))
                .frame(width: size * 2.2, height: size * 2.2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.15), value: hover)
        .hotspot(active)
    }
}

// MARK: - Turntable geometry (everything scales with the record's diameter)

struct Geo {
    static func ratio(sleeve: Bool) -> (w: CGFloat, h: CGFloat) { sleeve ? (1.965, 1.46) : (1.45, 1.42) }
    let d: CGFloat
    var sleeveOn = true
    var W: CGFloat        { d * Geo.ratio(sleeve: sleeveOn).w }
    var H: CGFloat        { d * Geo.ratio(sleeve: sleeveOn).h }
    var top: CGFloat      { d * (sleeveOn ? 0.15 : 0.11) }
    var left: CGFloat     { d * (sleeveOn ? 0.15 : 0.10) }   // where the sleeve / text start
    var sleeve: CGFloat   { d * 1.03 }
    var sleeveC: CGPoint  { CGPoint(x: left + sleeve / 2, y: c.y) }
    var c: CGPoint {
        CGPoint(x: sleeveOn ? left + sleeve / 2 + d * 0.45 : left + d / 2, y: top + d / 2)
    }
    var pivot: CGPoint    { CGPoint(x: c.x + d * 0.5 + d * 0.145, y: top + d * 0.13) }
    var textY: CGFloat    { top + d + d * 0.07 }
    var textH: CGFloat    { d * 0.20 }
    var L: CGFloat        { d * 0.80 }
    var cw: CGFloat       { d * 0.14 }
    var armW: CGFloat     { d * 0.16 }
    var armH: CGFloat     { cw + L + d * 0.02 }
    var anchor: UnitPoint { UnitPoint(x: 0.5, y: cw / armH) }
    var armCenter: CGPoint { CGPoint(x: pivot.x, y: pivot.y - cw + armH / 2) }
    var outerR: CGFloat   { d * 0.462 }
    var innerR: CGFloat   { d * 0.215 }
    /// The arm rests a little outboard, leaving room for the controls on the arc.
    let rest: Double = -6
    /// A point on a circle around the platter (degrees, clockwise from the right).
    func arc(_ deg: Double, _ r: CGFloat) -> CGPoint {
        let t = deg * .pi / 180
        return CGPoint(x: c.x + r * CGFloat(cos(t)), y: c.y + r * CGFloat(sin(t)))
    }

    func tip(_ deg: Double) -> CGPoint {
        let t = deg * .pi / 180
        return CGPoint(x: pivot.x - L * CGFloat(sin(t)), y: pivot.y + L * CGFloat(cos(t)))
    }
    func dist(_ deg: Double) -> CGFloat { let t = tip(deg); return hypot(t.x - c.x, t.y - c.y) }
    func angle(radius r: CGFloat) -> Double {
        var a = 0.0
        while a < 80 { if dist(a) <= r { return a }; a += 0.05 }
        return 80
    }
    var outerA: Double { angle(radius: outerR) }
    var innerA: Double { angle(radius: innerR) }
    func angle(progress: Double) -> Double { angle(radius: outerR - (outerR - innerR) * CGFloat(progress)) }
    func progress(atAngle a: Double) -> Double {
        Double(min(max((outerR - dist(a)) / (outerR - innerR), 0), 1))
    }
}

// MARK: - Tonearm

/// A tube that narrows from the pivot to the headshell.
struct TaperedTube: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let top = r.width, bot = r.width * 0.55
        p.move(to: CGPoint(x: r.midX - top / 2, y: r.minY))
        p.addLine(to: CGPoint(x: r.midX + top / 2, y: r.minY))
        p.addLine(to: CGPoint(x: r.midX + bot / 2, y: r.maxY))
        p.addLine(to: CGPoint(x: r.midX - bot / 2, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

/// The classic S-shaped arm: it leaves the pivot, swings out, and comes back in line at the headshell.
struct SCurve: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let w = r.width * 0.5
        p.move(to: CGPoint(x: r.midX, y: r.minY))
        p.addCurve(to: CGPoint(x: r.midX, y: r.maxY),
                   control1: CGPoint(x: r.midX + w, y: r.minY + r.height * 0.42),
                   control2: CGPoint(x: r.midX - w, y: r.minY + r.height * 0.70))
        return p
    }
}

struct Tonearm: View {
    let g: Geo
    var curved = false
    var body: some View {
        let d = g.d
        ZStack(alignment: .top) {
            // counterweight: a short machined cylinder
            RoundedRectangle(cornerRadius: d * 0.012, style: .continuous)
                .fill(LinearGradient(colors: [Color(white: 0.34), Color(white: 0.14), Color(white: 0.24)],
                                     startPoint: .leading, endPoint: .trailing))
                .overlay(Rectangle().fill(Color.black.opacity(0.35)).frame(height: 0.75).offset(y: -d * 0.02))
                .overlay(RoundedRectangle(cornerRadius: d * 0.012, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5))
                .frame(width: d * 0.064, height: d * 0.095)
                .offset(y: g.cw - d * 0.122)
            // tube
            Group {
                if curved {
                    SCurve()
                        .stroke(silver, style: StrokeStyle(lineWidth: max(1.8, d * 0.016), lineCap: .round))
                        .frame(width: d * 0.15, height: g.L - d * 0.085)
                } else {
                    TaperedTube()
                        .fill(silver)
                        .frame(width: max(2.4, d * 0.022), height: g.L - d * 0.085)
                }
            }
            .shadow(color: .black.opacity(0.5), radius: d * 0.012, x: d * 0.012, y: d * 0.018)
            .offset(y: g.cw)
            // headshell with a little finger lift
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: d * 0.008, style: .continuous)
                    .fill(LinearGradient(colors: [Color(white: 0.22), Color(white: 0.12)],
                                         startPoint: .leading, endPoint: .trailing))
                    .overlay(RoundedRectangle(cornerRadius: d * 0.008, style: .continuous)
                        .strokeBorder(Color(white: 0.8).opacity(0.35), lineWidth: 0.5))
                    .frame(width: d * 0.048, height: d * 0.10)
                Capsule().fill(silver)
                    .frame(width: d * 0.036, height: max(1.2, d * 0.009))
                    .offset(x: d * 0.03, y: d * 0.03)
            }
            .rotationEffect(.degrees(16), anchor: .top)
            .offset(y: g.cw + g.L - d * 0.10)
            // pivot cap
            Circle()
                .fill(silver)
                .overlay(Circle().fill(Color(white: 0.18)).frame(width: d * 0.014))
                .frame(width: d * 0.05, height: d * 0.05)
                .shadow(color: .black.opacity(0.4), radius: 1.5, y: 1)
                .offset(y: g.cw - d * 0.025)
        }
        .frame(width: g.armW, height: g.armH, alignment: .top)
        .contentShape(Rectangle())
    }
}

// MARK: - Album sleeve

struct Sleeve: View {
    let art: NSImage?
    let side: CGFloat
    var dim: Double = 0
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: side * 0.012, style: .continuous)
        ZStack(alignment: .bottomLeading) {
            if let art {
                Image(nsImage: art).resizable().aspectRatio(contentMode: .fill)
            } else {
                Color.sleeveBlank
                Text("Side A")
                    .font(.system(size: side * 0.07, weight: .semibold))
                    .foregroundStyle(Color.black.opacity(0.55))
                    .padding(side * 0.07)
            }
            // printed-cardboard feel: soft light from the top-left, worn darker edge
            LinearGradient(colors: [.white.opacity(0.10), .clear, .black.opacity(0.12)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Color.black.opacity(dim)
        }
        .frame(width: side, height: side)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.black.opacity(0.35), lineWidth: 0.5))
    }
}

// MARK: - Plinth (the body of the turntable / pill)

struct Plinth<S: InsettableShape>: View {
    let shape: S
    let glowSize: CGFloat
    @Environment(\.theme) private var t
    var body: some View {
        ZStack {
            shape.fill(LinearGradient(colors: [t.top, t.bot], startPoint: .top, endPoint: .bottom))
            if t.wood, let wood = Vinyl.wood {
                // stretched, not tiled, so the grain never shows a seam
                Image(decorative: wood, scale: 1).resizable().scaledToFill()
                    .opacity(0.55).blendMode(.overlay)
            }
            if let grain = Vinyl.grain {
                Image(decorative: grain, scale: 2).resizable(resizingMode: .tile)
                    .opacity(t.grain).blendMode(.overlay)
            }
            RadialGradient(colors: [.white.opacity(t.glow), .clear],
                           center: UnitPoint(x: 0.42, y: 0.0), startRadius: 0, endRadius: glowSize)
        }
        .clipShape(shape)
        .allowsHitTesting(false)
    }
}

// MARK: - Dust cover

struct DustCover: View {
    let d: CGFloat
    let size: CGSize
    var body: some View {
        let inset = d * 0.035
        let shape = RoundedRectangle(cornerRadius: d * 0.075, style: .continuous)
        ZStack {
            shape.fill(Color(red: 0.05, green: 0.05, blue: 0.055).opacity(0.38))
            // a long reflection across the acrylic
            Rectangle()
                .fill(LinearGradient(colors: [.white.opacity(0), .white.opacity(0.07), .white.opacity(0)],
                                     startPoint: .leading, endPoint: .trailing))
                .frame(width: size.width * 0.22, height: size.height * 2)
                .rotationEffect(.degrees(28))
                .offset(x: -size.width * 0.18)
                .clipShape(shape)
            shape.strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75)
        }
        .frame(width: size.width - inset * 2, height: size.height - inset * 2)
        .position(x: size.width / 2, y: size.height / 2)
    }
}

// MARK: - Record mode

struct Deck: View {
    @ObservedObject var sp: Spotify
    @ObservedObject var prefs: Prefs
    @ObservedObject var power: Power
    let size: CGSize
    @Environment(\.theme) private var theme
    @State private var dragAngle: Double?
    @State private var hover = false
    @State private var lidClosed = false
    @State private var lidTask: DispatchWorkItem?

    var body: some View {
        // Any window shape: the turntable scales to fit and sits centered; the body fills the rest.
        let r = Geo.ratio(sleeve: prefs.showSleeve)
        let d = min(size.width / r.w, size.height / r.h)
        let g = Geo(d: d, sleeveOn: prefs.showSleeve)
        let ox = (size.width - g.W) / 2, oy = (size.height - g.H) / 2
        let k = d / 190
        let crateOn = prefs.showSleeve && prefs.showCrate
        let crate = crateOn ? sp.crate : []
        let behind = crate.prefix(5)        // the last five albums, fanned out behind the sleeve
        let spinning = sp.isPlaying && !(prefs.saveBattery && power.saving)
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let target = sp.isPlaying ? g.angle(progress: sp.progress(ctx.date)) : g.rest
            let tip = g.tip(dragAngle ?? target)
            let _ = (Hotspots.arm = (CGPoint(x: g.pivot.x + ox, y: g.pivot.y + oy), CGPoint(x: tip.x + ox, y: tip.y + oy), max(10, d * 0.07)))
            ZStack(alignment: .topLeading) {

                if prefs.showSleeve {
                    // the crate: the next few records fanned out behind the sleeve
                    ForEach(Array(behind.enumerated().reversed()), id: \.element.art) { i, e in
                        let n = CGFloat(i + 1)
                        // a gentle fan, so even the fifth sleeve keeps clear of the edge
                        Sleeve(art: sp.covers[e.art], side: g.sleeve * (1 - 0.035 * n), dim: 0.16 + 0.09 * Double(n))
                            .rotationEffect(.degrees(-2.2 * Double(n)))
                            .shadow(color: .black.opacity(0.35), radius: d * 0.02, y: d * 0.01)
                            .position(x: g.sleeveC.x - d * 0.02 * n, y: g.sleeveC.y - d * 0.018 * n)
                            .allowsHitTesting(false)
                    }

                    Sleeve(art: sp.art, side: g.sleeve)
                        .shadow(color: .black.opacity(0.5), radius: d * 0.03, y: d * 0.015)
                        .position(g.sleeveC)
                        .allowsHitTesting(false)
                }

                Disc(art: sp.art, spinning: spinning,
                     tint: prefs.vinyl == .album ? sp.artTint : nil,
                     pressing: prefs.vinyl == .pressed ? sp.pressing : nil,
                     seconds: prefs.spin.seconds,
                     labelText: labelText,
                     platter: PlatterLook(mat: prefs.finish.mat, darkRim: prefs.finish.darkRim))
                    .frame(width: d * platterScale, height: d * platterScale)
                    .shadow(color: .black.opacity(0.55), radius: d * 0.025, x: -d * 0.01, y: d * 0.012)
                    .position(g.c)

                // pivot base: housing + bearing ring
                ZStack {
                    Circle()
                        .fill(RadialGradient(colors: [Color(white: 0.21), Color(white: 0.085)],
                                             center: UnitPoint(x: 0.3, y: 0.25), startRadius: 0, endRadius: d * 0.1))
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75))
                        .frame(width: d * 0.13, height: d * 0.13)
                    Circle()
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
                        .frame(width: d * 0.085, height: d * 0.085)
                }
                .shadow(color: .black.opacity(0.3), radius: d * 0.015, y: d * 0.008)
                .position(g.pivot)
                .allowsHitTesting(false)

                Tonearm(g: g, curved: prefs.finish.curvedArm)
                    .rotationEffect(.degrees(dragAngle ?? target), anchor: g.anchor)
                    // swing only when the needle is dropped or lifted, so resizing never drags a stale animation along
                    .animation(dragAngle == nil ? .spring(response: 0.75, dampingFraction: 0.86) : nil,
                               value: sp.isPlaying)
                    .position(g.armCenter)
                    .gesture(armGesture(g))
                    .help("Drop the needle to play · lift it to pause")

                // progress ring, title, artist and controls
                HStack(alignment: .center, spacing: 8 * k) {
                    let ring = max(8, 11 * k), stroke = max(1, 1.3 * k)
                    let prog = sp.progress(ctx.date)
                    ZStack {
                        Circle().stroke(theme.ink.opacity(0.14), lineWidth: stroke)
                        Circle()
                            .trim(from: 0, to: prog)
                            .stroke(theme.ink.opacity(0.9), style: StrokeStyle(lineWidth: stroke, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: ring, height: ring)
                    .allowsHitTesting(false)
                    VStack(alignment: .leading, spacing: 3 * k) {
                        Text(sp.loaded ? sp.title : "Nothing spinning")
                            .font(.system(size: 14 * k, weight: .semibold))
                            .tracking(-0.15 * k)
                            .foregroundStyle(theme.ink)
                        Text((sp.loaded ? sp.artist : "Drop the needle").uppercased())
                            .font(.system(size: 7.5 * k, weight: .semibold))
                            .tracking(1.6 * k)
                            .foregroundStyle(theme.ink.opacity(theme.inkDim))
                    }
                    .lineLimit(1)
                    .allowsHitTesting(false)
                    Spacer(minLength: 4)
                }
                .padding(.leading, g.left)
                .padding(.trailing, d * 0.09)
                .frame(width: g.W, height: g.textH)
                .position(x: g.W / 2, y: g.textY + g.textH / 2)

                // transport controls on an arc around the platter
                let showControls = hover || !prefs.hoverControls
                let rArc = d * 0.635
                IconButton(symbol: "backward.fill", size: 9 * k, active: showControls) { sp.previous() }
                    .position(g.arc(48, rArc)).opacity(showControls ? 1 : 0)
                IconButton(symbol: sp.isPlaying ? "pause.fill" : "play.fill", size: 11.5 * k, active: showControls) { sp.playPause() }
                    .position(g.arc(34, rArc)).opacity(showControls ? 1 : 0)
                IconButton(symbol: "forward.fill", size: 9 * k, active: showControls) { sp.next() }
                    .position(g.arc(20, rArc)).opacity(showControls ? 1 : 0)

                // hover-only window controls, above the record
                HStack(spacing: 0) {
                    IconButton(symbol: prefs.onTop ? "pin.fill" : "pin.slash", size: 8 * max(k, 0.85), active: hover) { prefs.onTop.toggle() }
                        .help(prefs.onTop ? "Floating above windows" : "Behaves like a normal window")
                    IconButton(symbol: "capsule", size: 8 * max(k, 0.85), active: hover) { prefs.mode = .pill }
                        .help("Shrink to pill")
                }
                .position(x: g.c.x + d * 0.22, y: g.top * 0.5)
                .opacity(hover ? 1 : 0)
                .allowsHitTesting(hover)

            }
            .frame(width: g.W, height: g.H)
            .coordinateSpace(name: "deck")
        }
        .frame(width: size.width, height: size.height)
        .background(Plinth(shape: RoundedRectangle(cornerRadius: d * 0.10, style: .continuous),
                           glowSize: max(size.width, size.height) * 0.75))
        // the smoked dust cover, lowered over the whole deck after a long pause
        .overlay(alignment: .top) {
            DustCover(d: d, size: size)
                .mask(alignment: .top) { Rectangle().frame(height: lidClosed ? size.height : 0) }
                .animation(.easeInOut(duration: 1.1), value: lidClosed)
                .allowsHitTesting(false)
        }
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.2), value: hover)
        .onAppear { sp.want(sp.crate.prefix(5)); updateLid() }
        .onChange(of: sp.crate) { _, c in sp.want(c.prefix(5)) }
        .onChange(of: sp.isPlaying) { _, _ in updateLid() }
        .onChange(of: sp.loaded) { _, _ in updateLid() }
        .onChange(of: prefs.dustCover) { _, _ in updateLid() }
    }

    private var labelText: String {
        let speed = prefs.spin == .rpm45 ? "45 RPM" : "33⅓ RPM"
        let parts = sp.loaded ? ["SIDE A", speed, sp.title.uppercased(), sp.artist.uppercased()] : ["SIDE A", speed]
        return parts.joined(separator: "  ·  ") + "  ·  "
    }

    /// Open the lid the moment music plays; lower it after a while of silence.
    private func updateLid() {
        lidTask?.cancel()
        if sp.isPlaying || !prefs.dustCover { lidClosed = false; return }
        let work = DispatchWorkItem { if !sp.isPlaying && prefs.dustCover { lidClosed = true } }
        lidTask = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: work)
    }

    private func armGesture(_ g: Geo) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named("deck"))
            .onChanged { v in
                let dx = v.location.x - g.pivot.x, dy = v.location.y - g.pivot.y
                let deg = atan2(-Double(dx), Double(dy)) * 180 / .pi
                dragAngle = min(max(deg, g.rest), g.innerA + 1.5)
            }
            .onEnded { _ in
                guard let a = dragAngle else { return }
                if a >= g.outerA * 0.55 {
                    let frac = g.progress(atAngle: a)
                    if sp.loaded, frac > 0.015 { sp.seek(frac) }
                    sp.play()
                } else {
                    sp.pause()
                }
                dragAngle = nil
            }
    }
}

// MARK: - Pill mode

struct Pill: View {
    @ObservedObject var sp: Spotify
    @ObservedObject var prefs: Prefs
    @ObservedObject var power: Power
    let width: CGFloat
    static let radius: CGFloat = 13       // Apple-style continuous corners: soft, not a full capsule
    @Environment(\.theme) private var theme
    @State private var hover = false

    var body: some View {
        let W = width, H = Limits.pillH
        let _ = (Hotspots.arm = nil)
        HStack(spacing: 9) {
            Disc(art: sp.art, spinning: sp.isPlaying && !(prefs.saveBattery && power.saving),
                 tint: prefs.vinyl == .album ? sp.artTint : nil,
                 pressing: prefs.vinyl == .pressed ? sp.pressing : nil,
                 seconds: prefs.spin.seconds)
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 1.5) {
                Text(sp.loaded ? sp.title : "Nothing spinning")
                    .font(.system(size: 12, weight: .semibold))
                    .tracking(-0.1)
                    .foregroundStyle(theme.ink)
                if prefs.pillArtist {
                    Text((sp.loaded ? sp.artist : "Side A").uppercased())
                        .font(.system(size: 7, weight: .semibold))
                        .tracking(1.3)
                        .foregroundStyle(theme.ink.opacity(theme.inkDim))
                }
            }
            .lineLimit(1)
            .allowsHitTesting(false)
            Spacer(minLength: 2)
            if hover {
                IconButton(symbol: "arrow.up.left.and.arrow.down.right", size: 8.5) { prefs.toggleMode() }
                    .help("Back to the turntable")
                    .transition(.opacity)
            }
            IconButton(symbol: sp.isPlaying ? "pause.fill" : "play.fill", size: 11) { sp.playPause() }
            IconButton(symbol: "forward.fill", size: 9) { sp.next() }
        }
        .padding(.leading, 6)
        .padding(.trailing, 7)
        .frame(width: W, height: H)
        .background(Plinth(shape: RoundedRectangle(cornerRadius: Pill.radius, style: .continuous), glowSize: W * 0.6))
        .overlay(alignment: .bottomLeading) {
            if prefs.pillProgress {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Capsule()
                        .fill(theme.ink.opacity(sp.isPlaying ? 0.7 : 0.3))
                        .frame(width: max(0, (W - 2 * Pill.radius) * sp.progress(ctx.date)), height: 1.5)
                }
                .padding(.leading, Pill.radius)
                .padding(.bottom, 2.5)
                .allowsHitTesting(false)
            }
        }
        .onHover { h in withAnimation(.easeOut(duration: 0.18)) { hover = h } }
    }
}

// MARK: - Root

struct Root: View {
    @ObservedObject var sp: Spotify
    @ObservedObject var prefs: Prefs
    @ObservedObject var power: Power
    var body: some View {
        // The window's size drives everything, so dragging an edge rescales the whole deck live.
        GeometryReader { geo in
            ZStack {
                if prefs.mode == .pill {
                    Pill(sp: sp, prefs: prefs, power: power, width: geo.size.width)
                } else {
                    Deck(sp: sp, prefs: prefs, power: power, size: geo.size)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .overlay(EdgeHandles())
            .onPreferenceChange(HotspotKey.self) { Hotspots.buttons = $0 }
        }
        .environment(\.theme, prefs.finish.theme)
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var prefs: Prefs
    @State private var login = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section("Look") {
                Picker("Finish", selection: $prefs.finish) {
                    ForEach(Finish.allCases) { Text($0.name).tag($0) }
                }
                Picker("Record", selection: $prefs.vinyl) {
                    Text("Classic black").tag(VinylColor.black)
                    Text("Album color").tag(VinylColor.album)
                    Text("Pressed from the album").tag(VinylColor.pressed)
                }
                Toggle("Album sleeve", isOn: $prefs.showSleeve)
                Toggle("Recent records behind the sleeve", isOn: $prefs.showCrate)
                    .disabled(!prefs.showSleeve)
                Picker("Spin speed", selection: $prefs.spin) {
                    ForEach(SpinSpeed.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            Section("Behavior") {
                Picker("Hide", selection: $prefs.hide) {
                    ForEach(HideRule.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Show controls only on hover", isOn: $prefs.hoverControls)
                Toggle("Lower the dust cover after a pause", isOn: $prefs.dustCover)
                Toggle("Stop spinning on battery or Low Power Mode", isOn: $prefs.saveBattery)
                Toggle("Float above other windows", isOn: $prefs.onTop)
                Toggle("Launch at login", isOn: $login)
                    .onChange(of: login) { _, on in
                        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                        catch { NSLog("Side A: launch at login failed: \(error)") }
                        login = SMAppService.mainApp.status == .enabled
                    }
                Picker("Show / hide shortcut", selection: $prefs.shortcut) {
                    ForEach(Shortcut.allCases) { Text($0.label).tag($0) }
                }
            }
            Section("Pill") {
                Toggle("Show artist", isOn: $prefs.pillArtist)
                Toggle("Show progress line", isOn: $prefs.pillProgress)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - App icon (rendered from the same parts)

struct IconArt: View {
    var body: some View {
        let d: CGFloat = 560
        let g = Geo(d: d, sleeveOn: false)
        ZStack {
            RoundedRectangle(cornerRadius: 186, style: .continuous)
                .fill(LinearGradient(colors: [Color(white: 0.17), Color(white: 0.07)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 186, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 3))
                .frame(width: 824, height: 824)
            ZStack(alignment: .topLeading) {
                Image(decorative: Vinyl.grooves(px: 1120)!, scale: 2)
                    .resizable().frame(width: d, height: d).position(g.c)
                Image(decorative: Vinyl.sheen(px: 1120)!, scale: 2)
                    .resizable().frame(width: d, height: d).position(g.c)
                Circle().fill(Color(red: 0.86, green: 0.47, blue: 0.33))
                    .frame(width: d * 0.36, height: d * 0.36).position(g.c)
                Circle().fill(Color(white: 0.08)).frame(width: d * 0.03, height: d * 0.03).position(g.c)
                Circle().fill(Color(white: 0.12)).frame(width: d * 0.13, height: d * 0.13).position(g.pivot)
                Tonearm(g: g)
                    .rotationEffect(.degrees(g.angle(progress: 0.35)), anchor: g.anchor)
                    .position(g.armCenter)
            }
            .frame(width: g.W, height: g.H)
            .offset(x: 470 - g.c.x, y: 512 - g.c.y)
            .frame(width: 1024, height: 1024, alignment: .topLeading)
        }
        .frame(width: 1024, height: 1024)
    }
}

@MainActor func renderIcon(to path: String) {
    let r = ImageRenderer(content: IconArt())
    r.scale = 1
    guard let cg = r.cgImage else { print("icon render failed"); return }
    let rep = NSBitmapImageRep(cgImage: cg)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    print("icon written: \(path)")
}

// MARK: - Window + app

final class HostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class Panel: NSPanel {
    var onDoubleClick: (() -> Void)?
    override var canBecomeKey: Bool { true }

    // Buttons and the tonearm get their clicks; the edges resize; anywhere else moves the window.
    override func sendEvent(_ e: NSEvent) {
        if e.type == .leftMouseDown, let cv = contentView {
            let local = cv.convert(e.locationInWindow, from: nil)
            var p = local
            if !cv.isFlipped { p.y = cv.bounds.height - p.y }
            let onEdge = cv.hitTest(local) is DragNSView
            if !onEdge && !Hotspots.contains(p) {
                if e.clickCount == 2 { onDoubleClick?(); return }
                // Move with the mouse until it's released (exact, no lag, no lost motion).
                let start = frame.origin, origin = e.screenPoint
                while let ev = nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                    let m = ev.screenPoint
                    setFrameOrigin(NSPoint(x: start.x + m.x - origin.x, y: start.y + m.y - origin.y))
                    if ev.type == .leftMouseUp { break }
                }
                saveFrame(usingName: "SideA.window")
                return
            }
        }
        super.sendEvent(e)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let sp = Spotify()
    let prefs = Prefs()
    let power = Power()
    let hotKey = HotKey()
    var panel: Panel!
    var status: NSStatusItem!
    var settings: NSWindow?
    var bag = Set<AnyCancellable>()
    private var manuallyHidden = false
    private var autoHidden = false

    private var ratio: (w: CGFloat, h: CGFloat) { Geo.ratio(sleeve: prefs.showSleeve) }

    private func targetSize(_ m: Mode) -> CGSize {
        m == .pill
            ? CGSize(width: prefs.pillWidth, height: Limits.pillH)
            : (prefs.recordSize ?? CGSize(width: prefs.disc * ratio.w, height: prefs.disc * ratio.h))
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        let size = targetSize(prefs.mode)
        panel = Panel(contentRect: NSRect(origin: .zero, size: size),
                      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.onDoubleClick = { [weak self] in self?.prefs.toggleMode() }
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // A clear window lets clicks fall through wherever macOS thinks it's see-through, and the
        // GPU-drawn layers look see-through to it. Claim every click so dragging and resizing work.
        panel.ignoresMouseEvents = false
        panel.hasShadow = false        // the system shadow draws a light hairline around the edge
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.acceptsMouseMovedEvents = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let host = HostingView(rootView: Root(sp: sp, prefs: prefs, power: power))
        host.menu = makeMenu(forStatus: false)
        panel.contentView = host

        if !panel.setFrameUsingName("SideA.window") {
            if let vf = NSScreen.main?.visibleFrame {
                panel.setFrameOrigin(NSPoint(x: vf.maxX - size.width - 24, y: vf.maxY - size.height - 24))
            }
        }
        panel.setFrameAutosaveName("SideA.window")
        apply(mode: prefs.mode)
        applyLevel()
        panel.orderFrontRegardless()

        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let img = NSImage(systemSymbolName: "music.note", accessibilityDescription: "Side A")
        img?.isTemplate = true
        status.button?.image = img
        status.menu = makeMenu(forStatus: true)

        HotKey.action = { [weak self] in self?.toggleVisible() }
        hotKey.set(prefs.shortcut)

        prefs.$mode.dropFirst().receive(on: RunLoop.main).sink { [weak self] m in self?.apply(mode: m) }.store(in: &bag)
        prefs.$onTop.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.applyLevel() }.store(in: &bag)
        prefs.$showSleeve.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            self.prefs.recordSize = nil
            if self.prefs.mode == .record { self.apply(mode: .record) }
        }.store(in: &bag)
        prefs.$shortcut.dropFirst().sink { [weak self] s in self?.hotKey.set(s) }.store(in: &bag)

        // Hide automatically when paused / when Spotify is closed (after a short grace period).
        Publishers.CombineLatest3(sp.$isPlaying, sp.$loaded, prefs.$hide)
            .debounce(for: .seconds(1.5), scheduler: RunLoop.main)
            .sink { [weak self] playing, loaded, rule in
                guard let self else { return }
                let hide = (rule == .paused && !playing) || (rule == .closed && !loaded)
                if hide != self.autoHidden { self.autoHidden = hide; if !hide { self.manuallyHidden = false } }
                self.updateVisibility()
            }.store(in: &bag)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        manuallyHidden = false; panel.orderFrontRegardless(); return true
    }

    private func updateVisibility() {
        if manuallyHidden || autoHidden { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
    }

    // MARK: resizing

    /// Where the window should be while an edge is being dragged.
    func resized(from s: NSRect, edges: Edges, dx: CGFloat, dy: CGFloat) -> NSRect {
        var f = s
        if prefs.mode == .pill {
            var w = s.width
            if edges.contains(.left) { w -= dx } else if edges.contains(.right) { w += dx }
            w = min(max(w, Limits.pillMinW), Limits.pillMaxW)
            f.size = CGSize(width: w, height: Limits.pillH)
            f.origin.x = edges.contains(.left) ? s.maxX - w : s.minX
            return f
        }
        // Record: any shape. Width and height follow the mouse on their own, like any Mac window.
        let r = ratio
        var w = s.width, h = s.height
        if edges.contains(.left)   { w -= dx }
        if edges.contains(.right)  { w += dx }
        if edges.contains(.top)    { h += dy }
        if edges.contains(.bottom) { h -= dy }
        let vf = (panel.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 3000, height: 2000)
        w = min(max(w, Limits.minDisc * r.w), vf.width)
        h = min(max(h, Limits.minDisc * r.h), vf.height)
        f.size = CGSize(width: w, height: h)
        f.origin.x = edges.contains(.left) ? s.maxX - w : s.minX
        f.origin.y = edges.contains(.top) && !edges.contains(.bottom) ? s.minY : s.maxY - h
        return f
    }

    /// Let go of an edge: a small record becomes a pill; a pill pulled wide or tall becomes a record.
    func resizeEnded(edges: Edges, dy: CGFloat) {
        let w = panel.frame.width
        if prefs.mode == .record {
            let d = min(w / ratio.w, panel.frame.height / ratio.h)
            if d < Limits.pillBelow { prefs.mode = .pill }
            else { prefs.disc = d; prefs.recordSize = panel.frame.size }
        } else {
            let pulled = (edges.contains(.bottom) && -dy > Limits.pullToRecord) || (edges.contains(.top) && dy > Limits.pullToRecord)
            if w >= Limits.recordAbove || pulled {
                prefs.disc = Limits.presets[0].1
                prefs.recordSize = nil
                prefs.mode = .record
            } else {
                prefs.pillWidth = w
            }
        }
        panel.invalidateShadow()
    }

    private func apply(mode m: Mode) {
        let new = targetSize(m)
        var f = panel.frame
        let top = f.maxY
        f.size = new
        f.origin.y = top - new.height
        if let vf = (panel.screen ?? NSScreen.main)?.visibleFrame {
            f.origin.x = min(max(f.origin.x, vf.minX), vf.maxX - f.width)
            f.origin.y = min(max(f.origin.y, vf.minY), vf.maxY - f.height)
        }
        panel.setFrame(f, display: true)
        panel.invalidateShadow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.panel.invalidateShadow() }
    }

    /// Float on: above every window, on every desktop, and over full-screen apps.
    /// Float off: an ordinary window that other apps cover, and it stays out of full-screen apps.
    private func applyLevel() {
        panel.level = prefs.onTop ? .floating : .normal
        panel.isFloatingPanel = prefs.onTop
        // "Every desktop" also means every full-screen app (each is its own Space), so only float gets it.
        panel.collectionBehavior = prefs.onTop ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.managed]
        // Spaces membership is only re-read when the window is shown again.
        if panel.isVisible { panel.orderOut(nil); panel.orderFrontRegardless() }
    }

    // MARK: menus (right-click and menu bar)

    private func makeMenu(forStatus: Bool) -> NSMenu {
        let m = NSMenu()
        m.delegate = self
        m.identifier = NSUserInterfaceItemIdentifier(forStatus ? "status" : "context")
        return m
    }

    private func item(_ title: String, _ sel: Selector, on: Bool = false, tag: Int = 0, key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        it.target = self
        it.state = on ? .on : .off
        it.tag = tag
        return it
    }

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        if m.identifier?.rawValue == "status" {
            m.addItem(item(panel.isVisible ? "Hide Side A" : "Show Side A", #selector(toggleVisible)))
            m.addItem(.separator())
        }
        m.addItem(item("Pill", #selector(pickPill), on: prefs.mode == .pill))
        for (i, (name, d)) in Limits.presets.enumerated() {
            m.addItem(item("\(name) Record", #selector(pickSize(_:)),
                           on: prefs.mode == .record && abs(prefs.disc - d) < 1, tag: i))
        }
        m.addItem(.separator())
        m.addItem(item("Settings…", #selector(openSettings), key: ","))
        m.addItem(item("Open Spotify", #selector(openSpotify)))
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: "Quit Side A", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc func toggleVisible() {
        if panel.isVisible { manuallyHidden = true; panel.orderOut(nil) }
        else { manuallyHidden = false; autoHidden = false; panel.orderFrontRegardless() }
    }
    @objc func pickPill() { prefs.mode = .pill }
    @objc func pickSize(_ i: NSMenuItem) {
        prefs.disc = Limits.presets[i.tag].1
        prefs.recordSize = nil
        if prefs.mode == .record { apply(mode: .record) } else { prefs.mode = .record }
    }
    @objc func openSettings() {
        if settings == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 560),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "Side A Settings"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: SettingsView(prefs: prefs))
            w.center()
            settings = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settings?.makeKeyAndOrderFront(nil)
    }
    @objc func openSpotify() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.spotify.client") {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
    }
}

// MARK: - Entry

if let i = CommandLine.arguments.firstIndex(of: "--icon"), i + 1 < CommandLine.arguments.count {
    MainActor.assumeIsolated { renderIcon(to: CommandLine.arguments[i + 1]) }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
