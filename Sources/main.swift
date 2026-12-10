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
    @Published var duration: Double = 0
    @Published var loaded = false

    /// The crate: albums you've played, newest first (one entry per album, up to 50).
    @Published private(set) var crate: [Past] = []
    @Published private(set) var covers: [String: NSImage] = [:]

    struct Past: Codable, Equatable {
        var art: String
        var uri: String
        var title: String
        var artist: String
    }
    static let crateSize = 50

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
        }
    }

    /// Fetch covers lazily, only for the records you can currently see.
    func want(_ entries: ArraySlice<Past>) {
        for e in entries where covers[e.art] == nil { load(e.art) { _ in } }
    }

    /// Put a record from the crate back on.
    func play(_ e: Past) {
        stamp = Date(); isPlaying = true
        send("play track \"\(e.uri)\"")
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
    case black, album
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
    @Published var saveBattery: Bool        = bool("saveBattery", true)  { didSet { save(saveBattery, "saveBattery") } }
    @Published var shortcut: Shortcut       = get("shortcut", .optCmdS)  { didSet { save(shortcut.rawValue, "shortcut") } }
    @Published var pillArtist: Bool         = bool("pillArtist", true)   { didSet { save(pillArtist, "pillArtist") } }
    @Published var pillProgress: Bool       = bool("pillProgress", true) { didSet { save(pillProgress, "pillProgress") } }

    var disc: CGFloat {
        get { CGFloat(Prefs.ud.object(forKey: "disc2") as? Double ?? 190) }
        set { save(Double(newValue), "disc2") }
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

// MARK: - Textures (drawn once per size, cached)

enum Vinyl {
    private static func context(_ px: Int) -> CGContext? {
        CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    /// The record: near-black (or pressed in the album's color), fine grooves, track gaps, a soft rim.
    static func grooves(px: Int, tint: NSColor? = nil) -> CGImage? {
        guard px > 0, let ctx = context(px) else { return nil }
        let s = CGFloat(px), R = s / 2, c = CGPoint(x: R, y: R)
        func ring(_ r: CGFloat) -> CGRect { CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2) }

        ctx.setFillColor(tint?.cgColor ?? CGColor(red: 0.038, green: 0.038, blue: 0.044, alpha: 1))
        ctx.fillEllipse(in: ring(R))

        var seed: UInt64 = 0x9E3779B97F4A7C15
        func rnd() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat((seed >> 33) % 1000) / 1000
        }
        let step = max(1.0, R / 160)
        ctx.setLineWidth(max(0.5, step * 0.5))
        var r = R * 0.38
        while r < R * 0.965 {
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.02 + 0.045 * rnd()))
            ctx.strokeEllipse(in: ring(r))
            r += step
        }
        ctx.setLineWidth(step * 1.8)
        ctx.setStrokeColor(CGColor(gray: 0, alpha: tint == nil ? 0.6 : 0.35))
        for f: CGFloat in [0.50, 0.61, 0.72, 0.84] { ctx.strokeEllipse(in: ring(R * f)) }

        ctx.setLineWidth(max(1, R * 0.014))
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.07))
        ctx.strokeEllipse(in: ring(R * 0.985))
        return ctx.makeImage()
    }

    /// The light catching the grooves. It never rotates, which is what sells the spin.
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
            let w = pow(max(0, cos(2 * (a - 0.85))), 8) * 0.13 + pow(max(0, cos(2 * (a - 0.85))), 2) * 0.02
            guard w > 0.002 else { continue }
            ctx.setFillColor(CGColor(gray: 1, alpha: w))
            ctx.move(to: c)
            ctx.addArc(center: c, radius: R, startAngle: a, endAngle: a + .pi / 180 * 1.05, clockwise: false)
            ctx.closePath()
            ctx.fillPath()
        }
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

// MARK: - Spinning disc (Core Animation, GPU-composited)

final class DiscNSView: NSView {
    private let disc = CALayer(), label = CALayer(), hole = CALayer(), sheen = CALayer()
    private var lastPx = 0
    private var spinning = false
    private var duration = 0.0
    private var pending: DispatchWorkItem?
    var art: NSImage? { didSet { updateLabel() } }
    var tint: NSColor? { didSet { if tint != oldValue, lastPx > 0 { redraw(lastPx) } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(disc)
        disc.addSublayer(label)
        disc.addSublayer(hole)
        layer?.addSublayer(sheen)
        label.masksToBounds = true
        label.contentsGravity = .resizeAspectFill
        label.borderColor = CGColor(gray: 0, alpha: 0.35)
        label.borderWidth = 0.5
        hole.backgroundColor = CGColor(red: 0.09, green: 0.085, blue: 0.08, alpha: 1)
        hole.borderColor = CGColor(gray: 1, alpha: 0.25)
        hole.borderWidth = 0.5
        setDuration(5.0)
        updateLabel()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setDuration(_ d: Double) {
        guard d != duration else { return }
        duration = d
        disc.removeAnimation(forKey: "spin")
        disc.speed = 1; disc.timeOffset = 0; disc.beginTime = 0
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = -2 * Double.pi          // clockwise
        spin.duration = d
        spin.repeatCount = .infinity
        disc.add(spin, forKey: "spin")
        if !spinning {
            let t = disc.convertTime(CACurrentMediaTime(), from: nil)
            disc.speed = 0; disc.timeOffset = t
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let b = bounds
        let scale = window?.backingScaleFactor ?? 2
        disc.frame = b
        sheen.frame = b
        let lw = b.width * 0.36
        label.frame = CGRect(x: (b.width - lw) / 2, y: (b.height - lw) / 2, width: lw, height: lw)
        label.cornerRadius = lw / 2
        let hw = max(2, b.width * 0.03)
        hole.frame = CGRect(x: (b.width - hw) / 2, y: (b.height - hw) / 2, width: hw, height: hw)
        hole.cornerRadius = hw / 2
        for l in [disc, label, hole, sheen] { l.contentsScale = scale }
        CATransaction.commit()

        // While resizing, only redraw the grooves on big jumps (the GPU stretches in between),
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
        CATransaction.begin(); CATransaction.setDisableActions(true)
        disc.contents = Vinyl.grooves(px: px, tint: tint)
        sheen.contents = Vinyl.sheen(px: px)
        CATransaction.commit()
    }

    private func updateLabel() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let art, let cg = art.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            label.contents = cg
            label.backgroundColor = nil
        } else {
            label.contents = nil
            label.backgroundColor = CGColor(red: 0.91, green: 0.87, blue: 0.80, alpha: 1)
        }
        CATransaction.commit()
    }

    func setSpinning(_ on: Bool) {
        guard on != spinning else { return }
        spinning = on
        if on {
            let paused = disc.timeOffset
            disc.speed = 1
            disc.timeOffset = 0
            disc.beginTime = 0
            disc.beginTime = disc.convertTime(CACurrentMediaTime(), from: nil) - paused
        } else {
            let t = disc.convertTime(CACurrentMediaTime(), from: nil)
            disc.speed = 0
            disc.timeOffset = t
        }
    }
}

struct Disc: NSViewRepresentable {
    var art: NSImage?
    var spinning: Bool
    var tint: NSColor? = nil
    var seconds: Double = 5.0
    func makeNSView(context: Context) -> DiscNSView { DiscNSView() }
    func updateNSView(_ v: DiscNSView, context: Context) {
        if v.art !== art { v.art = art }
        v.tint = tint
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

struct Tonearm: View {
    let g: Geo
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
            Capsule()
                .fill(silver)
                .frame(width: max(1.8, d * 0.016), height: g.L - d * 0.085)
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
        .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(t.edgeHi), .black.opacity(0.10)],
                                                   startPoint: .top, endPoint: .bottom), lineWidth: 1))
        .allowsHitTesting(false)
    }
}

// MARK: - Record mode

struct Deck: View {
    @ObservedObject var sp: Spotify
    @ObservedObject var prefs: Prefs
    @ObservedObject var power: Power
    let d: CGFloat
    @Environment(\.theme) private var theme
    @State private var dragAngle: Double?
    @State private var hover = false
    @State private var browse: Int?          // nil = the record that's playing; 0… = digging through the crate

    var body: some View {
        let g = Geo(d: d, sleeveOn: prefs.showSleeve)
        let k = d / 190
        let crateOn = prefs.showSleeve && prefs.showCrate
        let crate = crateOn ? sp.crate : []
        let b = browse.map { min($0, crate.count - 1) }
        let front: Spotify.Past? = b.flatMap { $0 >= 0 ? crate[$0] : nil }
        let behind = crate.dropFirst((b ?? -1) + 1).prefix(4)
        let spinning = sp.isPlaying && !(prefs.saveBattery && power.saving)
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let target = sp.isPlaying ? g.angle(progress: sp.progress(ctx.date)) : 0
            let _ = (Hotspots.arm = (g.pivot, g.tip(dragAngle ?? target), max(10, d * 0.07)))
            ZStack(alignment: .topLeading) {
                Plinth(shape: RoundedRectangle(cornerRadius: d * 0.10, style: .continuous), glowSize: d * 1.2)
                    .frame(width: g.W, height: g.H)

                if prefs.showSleeve {
                    // the crate: the next few records fanned out behind the sleeve
                    ForEach(Array(behind.enumerated().reversed()), id: \.element.art) { i, e in
                        let n = CGFloat(i + 1)
                        Sleeve(art: sp.covers[e.art], side: g.sleeve * (1 - 0.035 * n), dim: 0.16 + 0.09 * Double(n))
                            .rotationEffect(.degrees(-3.2 * Double(n)))
                            .shadow(color: .black.opacity(0.35), radius: d * 0.02, y: d * 0.01)
                            .position(x: g.sleeveC.x - d * 0.03 * n, y: g.sleeveC.y - d * 0.026 * n)
                            .allowsHitTesting(false)
                    }

                    Sleeve(art: front.map { sp.covers[$0.art] } ?? sp.art, side: g.sleeve)
                        .shadow(color: .black.opacity(0.5), radius: d * 0.03, y: d * 0.015)
                        .position(g.sleeveC)
                        .allowsHitTesting(false)
                        .id(front?.art ?? "now")
                        .transition(.asymmetric(insertion: .move(edge: .leading).combined(with: .opacity),
                                                removal: .opacity))
                }

                Disc(art: sp.art, spinning: spinning,
                     tint: prefs.vinyl == .album ? sp.artTint : nil, seconds: prefs.spin.seconds)
                    .frame(width: d, height: d)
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

                Tonearm(g: g)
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
                        Text(front?.title ?? (sp.loaded ? sp.title : "Nothing spinning"))
                            .font(.system(size: 14 * k, weight: .semibold))
                            .tracking(-0.15 * k)
                            .foregroundStyle(theme.ink)
                        Text((front.map { "From the crate · " + $0.artist } ?? (sp.loaded ? sp.artist : "Drop the needle")).uppercased())
                            .font(.system(size: 7.5 * k, weight: .semibold))
                            .tracking(1.6 * k)
                            .foregroundStyle(theme.ink.opacity(theme.inkDim))
                    }
                    .lineLimit(1)
                    .allowsHitTesting(false)
                    Spacer(minLength: 4)
                    HStack(spacing: 2 * k) {
                        IconButton(symbol: "backward.fill", size: 9 * k) { sp.previous() }
                        IconButton(symbol: sp.isPlaying ? "pause.fill" : "play.fill", size: 11.5 * k) { sp.playPause() }
                        IconButton(symbol: "forward.fill", size: 9 * k) { sp.next() }
                    }
                }
                .padding(.leading, g.left)
                .padding(.trailing, d * 0.09)
                .frame(width: g.W, height: g.textH)
                .position(x: g.W / 2, y: g.textY + g.textH / 2)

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

                // crate digging: flip back through what you've played, then put one on
                if !crate.isEmpty {
                    let visibleW = g.c.x - d / 2 - g.left          // the part of the sleeve not under the record
                    VStack(spacing: 8 * k) {
                        if let e = front {
                            Button { sp.play(e); withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { browse = nil } } label: {
                                Label("Play", systemImage: "play.fill")
                                    .font(.system(size: 9.5 * k, weight: .semibold))
                                    .foregroundStyle(Color.cream)
                                    .padding(.horizontal, 10 * k).padding(.vertical, 5 * k)
                                    .background(Capsule().fill(Color.black.opacity(0.62)))
                                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.15), lineWidth: 0.5))
                            }
                            .buttonStyle(.plain)
                            .hotspot()
                        }
                        HStack(spacing: 0) {
                            IconButton(symbol: "chevron.left", size: 8 * k, active: hover || browse != nil, color: .cream) { dig(+1, crate.count) }
                                .opacity((b ?? -1) + 1 < crate.count ? 1 : 0.3)
                            Text(b.map { "\($0 + 1) / \(crate.count)" } ?? "\(crate.count)")
                                .font(.system(size: 8 * k, weight: .semibold).monospacedDigit())
                                .foregroundStyle(Color.cream.opacity(0.8))
                                .frame(minWidth: 26 * k)
                            IconButton(symbol: "chevron.right", size: 8 * k, active: hover || browse != nil, color: .cream) { dig(-1, crate.count) }
                                .opacity(b == nil ? 0.3 : 1)
                        }
                        .padding(.horizontal, 2 * k)
                        .background(Capsule().fill(Color.black.opacity(0.62)))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.15), lineWidth: 0.5))
                        .help("Dig through the records you've played")
                    }
                    .position(x: g.left + visibleW / 2, y: g.sleeveC.y + g.sleeve * 0.32 - (front == nil ? 0 : 12 * k))
                    .opacity(hover || browse != nil ? 1 : 0)
                    .allowsHitTesting(hover || browse != nil)
                    .onAppear { sp.want(crate.prefix(5)) }
                }
            }
            .frame(width: g.W, height: g.H)
            .coordinateSpace(name: "deck")
        }
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.2), value: hover)
        .task(id: browse) {
            // Wander off and it drops back to what's playing.
            guard browse != nil else { return }
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { browse = nil }
        }
    }

    /// +1 = older, -1 = newer. Going newer than the first record returns to what's playing.
    private func dig(_ step: Int, _ count: Int) {
        let next = (browse ?? -1) + step
        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
            browse = next < 0 ? nil : min(next, count - 1)
        }
        sp.want(sp.crate.dropFirst(max(0, browse ?? 0)).prefix(6))
    }

    private func armGesture(_ g: Geo) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named("deck"))
            .onChanged { v in
                let dx = v.location.x - g.pivot.x, dy = v.location.y - g.pivot.y
                let deg = atan2(-Double(dx), Double(dy)) * 180 / .pi
                dragAngle = min(max(deg, 0), g.innerA + 1.5)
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
                 tint: prefs.vinyl == .album ? sp.artTint : nil, seconds: prefs.spin.seconds)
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
                    Deck(sp: sp, prefs: prefs, power: power,
                         d: geo.size.width / Geo.ratio(sleeve: prefs.showSleeve).w)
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
                }
                Toggle("Album sleeve", isOn: $prefs.showSleeve)
                Toggle("Crate of recent records", isOn: $prefs.showCrate)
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
            : CGSize(width: prefs.disc * ratio.w, height: prefs.disc * ratio.h)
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
        panel.hasShadow = true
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
            guard let self, self.prefs.mode == .record else { return }
            self.apply(mode: .record)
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
        // Record: keep its shape, follow whichever direction you pulled further.
        let r = ratio
        var candidates: [CGFloat] = []
        if edges.contains(.left)   { candidates.append(s.width - dx) }
        if edges.contains(.right)  { candidates.append(s.width + dx) }
        if edges.contains(.top)    { candidates.append((s.height + dy) * r.w / r.h) }
        if edges.contains(.bottom) { candidates.append((s.height - dy) * r.w / r.h) }
        var w = candidates.max(by: { abs($0 - s.width) < abs($1 - s.width) }) ?? s.width
        w = min(max(w, Limits.minDisc * r.w), Limits.maxDisc * r.w)
        let h = w / r.w * r.h
        f.size = CGSize(width: w, height: h)
        f.origin.x = edges.contains(.left) ? s.maxX - w : s.minX
        f.origin.y = edges.contains(.top) && !edges.contains(.bottom) ? s.minY : s.maxY - h
        return f
    }

    /// Let go of an edge: a small record becomes a pill; a pill pulled wide or tall becomes a record.
    func resizeEnded(edges: Edges, dy: CGFloat) {
        let w = panel.frame.width
        if prefs.mode == .record {
            let d = w / ratio.w
            if d < Limits.pillBelow { prefs.mode = .pill } else { prefs.disc = d }
        } else {
            let pulled = (edges.contains(.bottom) && -dy > Limits.pullToRecord) || (edges.contains(.top) && dy > Limits.pullToRecord)
            if w >= Limits.recordAbove || pulled {
                prefs.disc = Limits.presets[0].1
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

    private func applyLevel() { panel.level = prefs.onTop ? .floating : .normal }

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
