// trackfx — short system sounds through the MacBook trackpad's haptic motor.
// Fork of nospeaker by Cody Collier · a90.com · https://github.com/os6/nospeaker (MIT, see LICENSE).
//
// nospeaker · a90.com
//
// A MacBook's Force Touch trackpad has no speaker: the click you feel is faked by a small motor under the
// glass. This program drives that motor directly, through MultitouchSupport (a private macOS framework), and
// uses it to talk, sing, play a beat, and turn into an instrument under your finger.
//
//   nospeaker                      the show: about a minute and a half, in the terminal
//   nospeaker "any words"          say something
//   nospeaker --sweep              a rising tone from 100 Hz to 4 kHz
//   options                        --voice <name> (any voice from `say -v '?'`), --dark, --plain, --external
//
// How it talks: macOS's own voice (`say`) speaks the line into memory. Every 10 ms, linear prediction finds
// the voice's two strongest resonances (formants), its loudness and its pitch. The motor plays those two
// resonances as sine tones, restarted on every beat of the pitch, so they buzz like a voice. The motor is loud
// from about 100 Hz to 4 kHz, which covers the most important part of speech.
//
// Private API: MultitouchSupport is undocumented and may change with any macOS update. The motor is never
// driven past its normal maximum.

import AppKit
import IOBluetooth
import AVFoundation
import CoreAudio
import Darwin
import IOKit
import IOKit.ps
import Foundation

// MARK: - Run state, keys, clock

var stopRequested = false
var skipRequested = false
var keyPressed = false
/// Leaving goes through the credits: the first Ctrl-C (or q, or esc) jumps there, the next one exits.
var jumpToCredits = false
var inCredits = false
func requestEnd() { if inCredits || jumpToCredits { stopRequested = true } else { jumpToCredits = true } }
func interrupted() -> Bool { stopRequested || skipRequested || jumpToCredits }

var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
let ticksPerSecond = 1e9 * Double(timebase.denom) / Double(timebase.numer)
let t0 = mach_absolute_time()
func now() -> Double { Double(mach_absolute_time() - t0) / ticksPerSecond }
/// Waits for a moment on the clock: sleeps, and spins only for the last ~1.5 ms (keeps timing tight
/// without pinning a CPU core).
func waitUntil(_ t: UInt64) {
    let margin = UInt64(0.0015 * ticksPerSecond)
    while !stopRequested {
        let n = mach_absolute_time()
        if n >= t { return }
        if t - n > margin { usleep(useconds_t(Double(t - n - margin) / ticksPerSecond * 1e6)) }
    }
}
func pause(_ seconds: Double) {
    let end = now() + seconds
    while now() < end && !interrupted() { usleep(5000) }
}

/// Stops with a plain explanation: a headline, then what happened and what to do, indented.
func fail(_ message: String, headline: String = "nospeaker can't play on this Mac.", code: Int32 = 1) -> Never {
    restoreTerminal()
    let body = message.split(separator: "\n", omittingEmptySubsequences: false).map { "  " + $0 }.joined(separator: "\n")
    FileHandle.standardError.write(("\n  " + headline + "\n\n" + body + "\n\n").data(using: .utf8)!)
    exit(code)
}
/// A mistake in how it was run: says what's wrong and points at --help.
func usageError(_ message: String) -> Never {
    fail(message + "\nSee nospeaker --help for the options.", headline: "nospeaker didn't understand that.", code: 64)
}

// MARK: - The haptic motor (MultitouchSupport, resolved at run time)

let mt = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)
func sym<T>(_ name: String, _: T.Type) -> T? {
    guard let mt, let p = dlsym(mt, name) else { return nil }
    return unsafeBitCast(p, to: T.self)
}

typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
typealias GetID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
typealias IsBuiltIn = @convention(c) (UnsafeMutableRawPointer) -> Bool
typealias ActuatorCreate = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
typealias ActuatorOpen = @convention(c) (CFTypeRef) -> Int32
typealias ActuatorClose = @convention(c) (CFTypeRef) -> Int32
typealias ActuationCreate = @convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?
typealias ActuationPlay = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, Float) -> Int32
typealias FrameCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
typealias RegisterCallback = @convention(c) (UnsafeMutableRawPointer, FrameCallback) -> Void
typealias DeviceStart = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
typealias DeviceStop = @convention(c) (UnsafeMutableRawPointer) -> Void

let createList = sym("MTDeviceCreateList", CreateList.self)
let getID = sym("MTDeviceGetDeviceID", GetID.self)
let isBuiltIn = sym("MTDeviceIsBuiltIn", IsBuiltIn.self)
let actuatorCreate = sym("MTActuatorCreateFromDeviceID", ActuatorCreate.self)
let actuatorOpen = sym("MTActuatorOpen", ActuatorOpen.self)
let actuatorClose = sym("MTActuatorClose", ActuatorClose.self)
let actuationCreate = sym("MTActuationCreateFromDictionary", ActuationCreate.self)
let actuationPlay = sym("MTActuationActuate", ActuationPlay.self)
let registerCallback = sym("MTRegisterContactFrameCallback", RegisterCallback.self)
let deviceStart = sym("MTDeviceStart", DeviceStart.self)
let deviceStop = sym("MTDeviceStop", DeviceStop.self)

var deviceCount = 0
var motorDeviceID: UInt64 = 0
var motorBuiltIn = false
var deviceList: CFArray?
/// --external: play through an external Magic Trackpad instead of the built-in trackpad.
var preferExternal = false

/// The Mac's model identifier, like "MacBookPro18,3" or "Mac14,3".
func macModel() -> String {
    var size = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    var buf = [CChar](repeating: 0, count: max(1, size))
    sysctlbyname("hw.model", &buf, &size, nil, 0)
    return String(cString: buf)
}
let isLaptop = macModel().hasPrefix("MacBook") || IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery")) != 0

/// Explains, in plain words, why there's no trackpad to play, and what would fix it.
func noTrackpad(_ found: Bool) -> Never {
    let message: String
    if !found && !isLaptop {
        message = """
        This Mac doesn't have a built-in trackpad, and no trackpad is connected.
        Connect a Magic Trackpad (2 or newer, the ones with Force Touch) and run it again.
        """
    } else if !found {
        message = "No trackpad was found. Make sure the trackpad is on and connected, then run it again."
    } else {
        message = """
        Found a trackpad, but it doesn't have a haptic motor (Force Touch), so it can't make sound.
        It needs a MacBook from 2015 or later, or a Magic Trackpad 2 or newer.
        """
    }
    fail(message)
}

func openMotor() -> CFTypeRef {
    guard let createList, let getID, let actuatorCreate, let actuatorOpen, actuationCreate != nil, actuationPlay != nil else {
        fail("This version of macOS doesn't have the trackpad functions this needs. It was made for macOS 12 to 27.")
    }
    guard let list = createList()?.takeRetainedValue(), CFArrayGetCount(list) > 0 else { noTrackpad(false) }
    deviceList = list
    var ids: [(id: UInt64, builtIn: Bool)] = []
    for i in 0..<CFArrayGetCount(list) {
        guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
        let dev = UnsafeMutableRawPointer(mutating: raw)
        var id: UInt64 = 0
        if getID(dev, &id) == 0 { ids.append((id, isBuiltIn?(dev) ?? false)) }
    }
    deviceCount = ids.count
    // --external: play only through an external trackpad (a Magic Trackpad), never the built-in one.
    if preferExternal {
        for d in ids where !d.builtIn {
            if let ref = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(ref) == 0 {
                motorDeviceID = d.id
                motorBuiltIn = d.builtIn
                return ref
            }
        }
        fail("""
        --external was given, but no external trackpad was found.
        Turn on your Magic Trackpad (2 or newer, the ones with Force Touch), connect it, and run it again.
        """)
    }
    for d in ids.sorted(by: { $0.builtIn && !$1.builtIn }) {
        if let ref = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(ref) == 0 {
            motorDeviceID = d.id
            motorBuiltIn = d.builtIn
            return ref
        }
    }
    noTrackpad(true)
}

var motor: CFTypeRef?
var motorPointer: UnsafeMutableRawPointer?

/// Plays tones (Hz, relative strength) together for `ms` at overall `level` (0…1). Strengths are scaled to
/// add up to 1: past that is louder, but the driver starts stalling on long runs.
func play(_ tones: [(hz: Double, amp: Double)], ms: Double, level: Float) {
    guard let motorPointer, !tones.isEmpty else { return }
    let sum = max(tones.reduce(0) { $0 + $1.amp }, 0.0001)
    let shape: [String: Any] = [
        "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": ms],
        "Tones": tones.map { ["Type": "Sine", "Amplitude": $0.amp / sum, "DurationMS": ms, "DelayMS": 0.0, "FrequencykHz": $0.hz / 1000] },
    ]
    guard let act = actuationCreate!(shape as CFDictionary, 0) else { return }
    _ = actuationPlay!(act, motorPointer, 0, min(1, max(0, level)), 0)
    Unmanaged<AnyObject>.fromOpaque(act).release()
    let first = tones[0].hz
    live {
        $0.actuations += 1; $0.hz = first; $0.level = Double(level); $0.lastPlay = now()
    }
}

// MARK: - The first line

/// Its first words: "Good afternoon. I'm your trackpad. I don't have a speaker. I've been meaning to say something."
/// The greeting follows the clock; the rest is the line.
func greetingLine() -> String {
    let hour = Calendar.current.component(.hour, from: Date())
    let hello = hour < 5 ? "You're up late." : hour < 12 ? "Good morning." : hour < 17 ? "Good afternoon." : hour < 22 ? "Good evening." : "You're up late."
    return "\(hello) I'm your trackpad. I don't have a speaker. I've been meaning to say something."
}

// MARK: - Speakers (are they muted? the proof)

/// True when the Mac's default output is muted or at zero volume; nil if it can't tell.
func speakersMuted() -> Bool? {
    var device = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device) == noErr else { return nil }
    var known = false
    var muted: UInt32 = 0
    size = 4
    addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    if AudioObjectHasProperty(device, &addr), AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &muted) == noErr {
        known = true
        if muted != 0 { return true }
    }
    // Volume: the main element, else the first channel.
    for element in [kAudioObjectPropertyElementMain, 1] {
        var volume: Float32 = 1
        size = 4
        addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
        if AudioObjectHasProperty(device, &addr), AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &volume) == noErr {
            return volume < 0.001
        }
    }
    return known ? false : nil
}

// MARK: - Touch (for "play it")

struct Contact { var down = false; var x: Float = 0; var y: Float = 0; var size: Float = 0 }
var touchLock = os_unfair_lock()
var currentContact = Contact()
var contact: Contact {
    os_unfair_lock_lock(&touchLock); defer { os_unfair_lock_unlock(&touchLock) }
    return currentContact
}
let touchCallback: FrameCallback = { _, data, count, _, _ in
    var best = Contact()
    if let data, count > 0 {
        for i in 0..<Int(count) {
            let rec = data.advanced(by: i * 96)
            let state = rec.load(fromByteOffset: 20, as: Int32.self)
            guard (3...5).contains(state) else { continue }
            best = Contact(down: true, x: rec.load(fromByteOffset: 32, as: Float.self),
                           y: rec.load(fromByteOffset: 36, as: Float.self), size: rec.load(fromByteOffset: 48, as: Float.self))
        }
    }
    os_unfair_lock_lock(&touchLock); currentContact = best; os_unfair_lock_unlock(&touchLock)
    return 0
}
/// Only the trackpad whose motor we opened.
func touchDevices() -> [UnsafeMutableRawPointer] {
    guard let deviceList, let getID else { return [] }
    return (0..<CFArrayGetCount(deviceList)).compactMap { i -> UnsafeMutableRawPointer? in
        guard let raw = CFArrayGetValueAtIndex(deviceList, i) else { return nil }
        let dev = UnsafeMutableRawPointer(mutating: raw)
        var id: UInt64 = 0
        return getID(dev, &id) == 0 && id == motorDeviceID ? dev : nil
    }
}
let unregisterCallback = sym("MTUnregisterContactFrameCallback", RegisterCallback.self)
func startTouch() -> Bool {
    guard let registerCallback, let deviceStart else { return false }
    let devs = touchDevices()
    let quiet = !terminalTaken
    if quiet { silenceOthers() }
    for d in devs { registerCallback(d, touchCallback); deviceStart(d, 0) }
    if quiet { usleep(200_000); unsilence() }
    return !devs.isEmpty
}
func stopTouch() {
    for d in touchDevices() {
        unregisterCallback?(d, touchCallback)
        deviceStop?(d)
    }
}

// MARK: - Speech analysis

struct Frame {
    var formants: [Double] = [500, 1500, 2500]
    var amps: [Double] = [1, 0.5, 0.25]
    var level: Float = 0
    var voiced = false
    var f0 = 110.0
}
let hop = 0.010
let sampleRate = 16000.0
var voiceName: String?

/// True if `say` has a voice by this name. (`say` quietly falls back to the default voice for unknown names.)
func voiceExists(_ name: String) -> Bool {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    p.arguments = ["-v", "?"]
    p.standardOutput = pipe
    guard (try? p.run()) != nil else { return true }   // can't check: let `say` decide
    let list = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    p.waitUntilExit()
    let wanted = name.lowercased()
    return list.split(separator: "\n").contains { line in
        let l = line.lowercased()
        return l.hasPrefix(wanted + " ") || l.hasPrefix(wanted + "\t")
    }
}

func render(_ text: String) -> [Frame] {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("nospeaker-\(getpid()).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    p.arguments = ["-o", url.path, "--file-format=WAVE", "--data-format=LEF32@16000"] + (voiceName.map { ["-v", $0] } ?? []) + [text]
    do { try p.run() } catch { fail("It couldn't run macOS's voice (/usr/bin/say), which it needs to talk.") }
    p.waitUntilExit()
    guard p.terminationStatus == 0, let file = try? AVAudioFile(forReading: url),
          let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
          (try? file.read(into: buf)) != nil, let ch = buf.floatChannelData?[0] else {
        if let voiceName {
            fail("There's no voice called \"\(voiceName)\" on this Mac.\nList the voices you have with: say -v '?'", headline: "nospeaker can't use that voice.")
        }
        fail("macOS's voice (say) couldn't speak that line.", headline: "nospeaker couldn't prepare its voice.")
    }
    var f = analyse(Array(UnsafeBufferPointer(start: ch, count: Int(buf.frameLength))))
    while let first = f.first, first.level == 0 { f.removeFirst() }
    while let last = f.last, last.level == 0 { f.removeLast() }
    return f
}

func lpc(_ x: [Double], order p: Int) -> ([Double], Double) {
    var r = [Double](repeating: 0, count: p + 1)
    for k in 0...p { var s = 0.0; for i in k..<x.count { s += x[i] * x[i - k] }; r[k] = s }
    var a = [Double](repeating: 0, count: p + 1); a[0] = 1
    guard r[0] > 1e-12 else { return (a, 0) }
    r[0] *= 1.0001
    var e = r[0]
    for i in 1...p {
        var acc = r[i]
        for j in 1..<i { acc += a[j] * r[i - j] }
        let k = -acc / e
        var na = a
        for j in 1..<i { na[j] = a[j] + k * a[i - j] }
        na[i] = k
        a = na
        e *= 1 - k * k
    }
    return (a, e)
}

struct C {
    var re: Double, im: Double
    static func + (l: C, r: C) -> C { C(re: l.re + r.re, im: l.im + r.im) }
    static func - (l: C, r: C) -> C { C(re: l.re - r.re, im: l.im - r.im) }
    static func * (l: C, r: C) -> C { C(re: l.re * r.re - l.im * r.im, im: l.re * r.im + l.im * r.re) }
    static func / (l: C, r: C) -> C {
        let d = r.re * r.re + r.im * r.im
        return C(re: (l.re * r.re + l.im * r.im) / d, im: (l.im * r.re - l.re * r.im) / d)
    }
}

func roots(_ a: [Double]) -> [C] {
    let p = a.count - 1
    var z = (0..<p).map { k -> C in
        let ang = 2 * Double.pi * Double(k) / Double(p) + 0.4
        return C(re: 0.9 * cos(ang), im: 0.9 * sin(ang))
    }
    func poly(_ x: C) -> C { var s = C(re: 1, im: 0); for k in 1...p { s = s * x + C(re: a[k], im: 0) }; return s }
    for _ in 0..<300 {
        var moved = 0.0
        for i in 0..<p {
            var d = C(re: 1, im: 0)
            for j in 0..<p where j != i { d = d * (z[i] - z[j]) }
            if d.re == 0 && d.im == 0 { d = C(re: 1e-12, im: 0) }
            let step = poly(z[i]) / d
            z[i] = z[i] - step
            moved = max(moved, abs(step.re) + abs(step.im))
        }
        if moved < 1e-10 { break }
    }
    return z
}

func analyse(_ x: [Float]) -> [Frame] {
    let win = Int(0.025 * sampleRate), hopN = Int(hop * sampleRate), order = 18
    let hamming = (0..<win).map { 0.54 - 0.46 * cos(2 * .pi * Double($0) / Double(win - 1)) }
    var frames: [Frame] = [], rmsList: [Double] = []
    var prev = Frame()
    var i = 0
    while i + win <= x.count {
        let seg = (0..<win).map { Double(x[i + $0]) }
        rmsList.append(sqrt(seg.reduce(0) { $0 + $1 * $1 } / Double(win)))
        var f = prev
        var zc = 0
        for k in 1..<win where (seg[k] >= 0) != (seg[k - 1] >= 0) { zc += 1 }
        var bestLag = 0, bestR = 0.0
        for lag in Int(sampleRate / 300)...Int(sampleRate / 70) where lag < win - 40 {
            var s = 0.0, ea = 0.0, eb = 0.0
            for k in 0..<(win - lag) { s += seg[k] * seg[k + lag]; ea += seg[k] * seg[k]; eb += seg[k + lag] * seg[k + lag] }
            let r = s / max(sqrt(ea * eb), 1e-12)
            if r > bestR { bestR = r; bestLag = lag }
        }
        f.voiced = bestR > 0.35 && Double(zc) / Double(win) < 0.22
        if f.voiced, bestLag > 0 { f.f0 = sampleRate / Double(bestLag) }
        var pe = [Double](repeating: 0, count: win)
        for k in 0..<win { pe[k] = (seg[k] - 0.97 * (k > 0 ? seg[k - 1] : 0)) * hamming[k] }
        let (a, err) = lpc(pe, order: order)
        var cands: [Double] = []
        if err > 0 {
            for z in roots(a) where z.im > 0 {
                let hz = atan2(z.im, z.re) * sampleRate / (2 * .pi)
                let bw = -log(max(1e-9, sqrt(z.re * z.re + z.im * z.im))) * sampleRate / .pi
                if hz > 150, hz < 4200, bw < 500 { cands.append(hz) }
            }
        }
        func pick(_ lo: Double, _ hi: Double, near: Double) -> Double? {
            cands.filter { $0 >= lo && $0 <= hi }.min { abs($0 - near) < abs($1 - near) }
        }
        if let f1 = pick(200, 1000, near: prev.formants[0]) { f.formants[0] = f1 }
        if let f2 = pick(max(f.formants[0] + 200, 650), 2700, near: prev.formants[1]) { f.formants[1] = f2 }
        if let f3 = pick(max(f.formants[1] + 300, 1700), 3900, near: prev.formants[2]) { f.formants[2] = f3 }
        if err > 0 {
            f.amps = f.formants.map { hz in
                let w = 2 * Double.pi * hz / sampleRate
                var re = 0.0, im = 0.0
                for k in 0...order { re += a[k] * cos(w * Double(k)); im -= a[k] * sin(w * Double(k)) }
                return 1 / max(sqrt(re * re + im * im), 1e-6)
            }
        }
        frames.append(f)
        prev = f
        i += hopN
    }
    let peak = rmsList.max() ?? 1
    for k in frames.indices {
        let rel = rmsList[k] / max(peak, 1e-9)
        frames[k].level = rel < 0.02 ? 0 : Float(min(1, pow(rel, 0.45)))
        if frames[k].level == 0 { frames[k].voiced = false }
    }
    func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
    let raw = frames
    for k in frames.indices {
        let lo = max(0, k - 2), hi = min(frames.count - 1, k + 2)
        for j in 0..<3 { frames[k].formants[j] = median((lo...hi).map { raw[$0].formants[j] }) }
        frames[k].f0 = min(250, max(70, median((lo...hi).map { raw[$0].f0 })))
    }
    return frames
}

/// A voiced frame as two tones, F1 and F2. Two rather than three: in a blind test two were clearer, and louder,
/// because the motor's strength is split fewer ways.
func voiceTones(_ f: Frame) -> [(hz: Double, amp: Double)] {
    let w = [f.amps[0], f.amps[1] * 1.8]
    let sum = max(w[0] + w[1], 1e-9)
    return [(f.formants[0], w[0] / sum), (f.formants[1], w[1] / sum)]
}

// MARK: - Live state shared with the screen

enum Scene { case intro, heart, sweep, talk, sing, beat, rap, yourTurn, touch, say, outro }

struct LiveState {
    var scene: Scene = .intro
    var part = 1
    var partName = "LOADING"
    var hz = 0.0, level = 0.0, lastPlay = -9.0
    var f0 = 0.0, f1 = 0.0, f2 = 0.0
    var caption = "", captionStart = 0.0, captionDur = 1.0
    var kick = -9.0, snare = -9.0, hat = -9.0
    var step = -1, bar = 0, bars = 4, bpm = 92.0
    var noteRow = -1, noteName = ""
    var touchSeen = false, touchDown = false, touchX = 0.5, touchY = 0.5, touchEnds = 0.0, touchWaitUntil = 0.0, touchMissed = false
    var waitingForKey = false
    var followOpenedAt = -9.0
    // Say anything: what's being typed, and where it is (typing, preparing, speaking).
    var inputActive = false, inputText = "", inputSubmitted = false, inputDone = false
    var sayStatus = "typing", sayCount = 0
    var muted: Bool? = nil
    var actuations = 0
    var started = 0.0
    var stepDone = 0, stepTotal = 0
}
let liveLock = NSLock()
var liveState = LiveState()
func live(_ f: (inout LiveState) -> Void) { liveLock.lock(); f(&liveState); liveLock.unlock() }
func snapshot() -> LiveState { liveLock.lock(); defer { liveLock.unlock() }; return liveState }

let partCount = 10
/// Moves the show to a new part: what the screen draws, and the part number and name in the status bar.
func enter(_ scene: Scene, _ part: Int, _ name: String) {
    skipRequested = false
    live { $0.scene = scene; $0.part = part; $0.partName = name }
}
func caption(_ text: String, seconds: Double) { live { $0.caption = text; $0.captionStart = now(); $0.captionDur = seconds } }

// MARK: - Notes

func hz(_ note: String) -> Double {
    let names: [String: Int] = ["C": -9, "C#": -8, "D": -7, "D#": -6, "E": -5, "F": -4, "F#": -3, "G": -2, "G#": -1, "A": 0, "A#": 1, "B": 2]
    guard let octave = Int(String(note.last!)), let semi = names[String(note.dropLast())] else { return 440 }
    return 440 * pow(2, Double(semi + (octave - 4) * 12) / 12)
}

// MARK: - The show's parts (sound)

/// A felt-and-heard thump: a fast pitch dive.
func thump(_ amp: Double) {
    let start = mach_absolute_time()
    var t = 0.0
    while t < 0.11 && !stopRequested {
        let f = 120 + 780 * exp(-t / 0.02)
        let seg = 1 / f
        play([(f, 1)], ms: seg * 1000, level: Float(amp * exp(-t / 0.05)))
        t += seg
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
}

func heartbeat() {
    for _ in 0..<2 where !interrupted() {
        thump(1); pause(0.17); thump(0.7); pause(0.75)
    }
}

func sweep(seconds: Double = 6) {
    let start = mach_absolute_time()
    var t = 0.0
    while t < seconds && !interrupted() {
        let f = 100 * pow(40, t / seconds)
        let seg = max(1, (0.02 * f).rounded()) / f
        play([(f, 1)], ms: seg * 1000, level: 1)
        t += seg
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
}

func talk(_ frames: [Frame], text: String) {
    guard !frames.isEmpty else { return }
    let total = Double(frames.count) * hop
    caption(text, seconds: total)
    let start = mach_absolute_time()
    var t = 0.0
    while t < total && !interrupted() {
        let f = frames[min(frames.count - 1, Int(t / hop))]
        var step = 0.005
        if f.level > 0 {
            if f.voiced {
                step = 1 / f.f0
                play(voiceTones(f), ms: step * 1000, level: f.level)
                live { $0.f0 = f.f0; $0.f1 = f.formants[0]; $0.f2 = f.formants[1] }
            } else {
                step = 0.004
                play((0..<3).map { _ in (Double.random(in: 2700...4300), 1.0) }, ms: step * 1000, level: f.level * 0.7)
            }
        }
        t += step
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
    live { $0.f0 = 0; $0.f1 = 0; $0.f2 = 0 }
}

/// An original hook in the motor's loudest, cleanest octave, with scoops, glides and vibrato.
let rollNotes = ["C7", "A6", "G6", "E6", "C6", "A5"]
func sing() {
    let beat = 60.0 / 112
    let melody: [(String, Double)] = [("E6", 0.5), ("G6", 0.5), ("A6", 1), ("G6", 0.5), ("E6", 0.5), ("C6", 1),
                                      ("E6", 0.5), ("G6", 0.5), ("A6", 0.5), ("C7", 0.5), ("A6", 1), ("G6", 1),
                                      ("E6", 0.5), ("C6", 0.5), ("A5", 1), ("C6", 0.5), ("E6", 0.5), ("A6", 2.5)]
    let phraseEnds: Set<Int> = [5, 11, 17]
    var previous: Double?
    let start = mach_absolute_time()
    var t = 0.0, at = 0.0
    for (i, (name, beats)) in melody.enumerated() {
        if interrupted() { break }
        let target = hz(name), length = beats * beat
        let sounding = phraseEnds.contains(i) ? length * 0.86 : length
        live { $0.noteRow = rollNotes.firstIndex(of: name) ?? -1; $0.noteName = name }
        let from = previous
        while t < at + sounding && !interrupted() {
            let age = t - at
            var f = target
            if let from, age < 0.045 { f = from * pow(target / from, age / 0.045) }
            else if from == nil, age < 0.04 { f = target * pow(2, -0.6 * (1 - age / 0.04) / 12) }
            if age > 0.2 { f *= pow(2, min(1, (age - 0.2) / 0.25) * 0.22 * sin(2 * .pi * 5.8 * age) / 12) }
            var level = age < 0.015 ? 0.6 + 0.4 * age / 0.015 : 1.0
            if i == melody.count - 1 { level *= max(0, 1 - age / length) }
            let seg = max(1, ((age < 0.06 ? 0.02 : 0.045) * f).rounded()) / f
            play([(f, 1)], ms: min(seg, at + sounding - t + 0.004) * 1000, level: Float(level))
            t += seg
            waitUntil(start + UInt64(t * ticksPerSecond))
        }
        previous = phraseEnds.contains(i) ? nil : target
        live { $0.noteRow = -1 }
        at += length
        if t < at { t = at; waitUntil(start + UInt64(t * ticksPerSecond)) }
    }
}

/// Drums, bass and (from `rapBar`) a rapped line, mixed into each actuation. Everything restarts on one
/// carrier period: the bass note, or the voice's own pitch while it raps, so the ear hears that as the low
/// note. While the voice talks, the bass drops out and the drums duck.
func groove(bars: Int, rapBar: Int, rap: [Frame], rapText: String) {
    let bpm = 92.0
    let s16 = 15 / bpm, barLen = 16 * s16
    let kickP = Array("X.........X..x.."), snareP = Array("....X.......X..."), hatP = Array("x.x.x.x.x.x.xxx.")
    let bassHz = [110.0, 87.31, 130.81, 98.0]
    let bassRhythm = Array("x.....x...x.....")
    struct Hit { let t: Double; let kind: Int; let acc: Double }
    var hits: [Hit] = []
    for i in 0..<(bars * 16) {
        for (k, p) in [kickP, snareP, hatP].enumerated() where p[i % 16] != "." {
            hits.append(Hit(t: Double(i) * s16, kind: k, acc: p[i % 16] == "X" ? 1 : 0.65))
        }
    }
    hits.sort { $0.t < $1.t }
    live { $0.bpm = bpm; $0.bars = bars }
    let rapStart = Double(rapBar) * barLen
    let end = Double(bars) * barLen
    var t = 0.0, next = 0, rapping = false
    var ringing: [Hit] = []
    let start = mach_absolute_time()
    while t < end && !stopRequested {
        if (skipRequested && !rapping) || jumpToCredits { break }
        while next < hits.count, hits[next].t <= t + 0.0005 {
            let h = hits[next]
            ringing.append(h)
            let when = now()
            live { if h.kind == 0 { $0.kick = when } else if h.kind == 1 { $0.snare = when } else { $0.hat = when } }
            next += 1
        }
        ringing.removeAll { t - $0.t > 0.2 }
        let i16 = Int(t / s16)
        live { $0.step = i16 % 16; $0.bar = i16 / 16 }
        if !rapping, t >= rapStart {
            rapping = true
            enter(.rap, 6, "RAP")
            caption(rapText, seconds: Double(rap.count) * hop)
        }
        var frame: Frame?
        if t >= rapStart { let idx = Int((t - rapStart) / hop); if idx < rap.count { frame = rap[idx] } }
        let talking = (frame?.level ?? 0) > 0
        let bass = bassHz[(i16 / 16) % bassHz.count]
        var carrier = bass
        if let f = frame, talking, f.voiced { carrier = f.f0 }
        var tones: [(hz: Double, amp: Double)] = []
        var step = 1 / carrier
        if let f = frame, talking {
            if f.voiced {
                for v in voiceTones(f) { tones.append((v.hz, Double(f.level) * v.amp)) }
                live { $0.f0 = f.f0; $0.f1 = f.formants[0]; $0.f2 = f.formants[1] }
            } else {
                step = 0.004
                for _ in 0..<2 { tones.append((Double.random(in: 2700...4300), Double(f.level) * 0.4)) }
            }
        } else {
            let pos = i16 % 16
            let lastHit = (0...pos).last { bassRhythm[$0] != "." } ?? 0
            let age = t - Double((i16 / 16) * 16 + lastHit) * s16
            let env = (age < 0.01 ? age / 0.01 : 1) * (0.25 + 0.75 * exp(-age * 7))
            for (target, w) in [(880.0, 0.6), (1320.0, 0.4)] {
                tones.append((max(1, (target / bass).rounded()) * bass, 0.45 * env * w))
            }
        }
        for h in ringing {
            let age = t - h.t
            let duck = talking ? [0.4, 0.25, 0.0][h.kind] : 1.0
            switch h.kind {
            case 0 where age < 0.14:
                tones.append((150 + 850 * exp(-age / 0.018), duck * 0.9 * h.acc * 1.3 * exp(-age / 0.05)))
            case 1 where age < 0.16:
                let e = duck * 0.9 * h.acc * exp(-age / 0.045)
                tones.append((Double.random(in: 1300...3800), e * 0.55))
                tones.append((Double.random(in: 1300...3800), e * 0.45))
            case 2 where age < 0.05 && duck > 0:
                tones.append((3951, 0.9 * h.acc * 0.55 * exp(-age / 0.012)))
            default: break
            }
        }
        if next < hits.count {
            let dt = hits[next].t - t
            if dt > 0.0035, dt < step { step = dt }
        }
        tones.sort { $0.amp > $1.amp }
        let use = Array(tones.prefix(6))
        let total = use.reduce(0) { $0 + $1.amp }
        if total > 0.01 { play(use, ms: step * 1000, level: Float(min(1, total))) }
        t += step
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
    live { $0.step = -1; $0.f0 = 0; $0.f1 = 0; $0.f2 = 0 }
}

/// Touch to play: the trackpad as an instrument. Slide for pitch (snapped to the motor's cleanest notes, with a
/// glide), move up for more vibrato, press with more of your finger for louder.
func touchToPlay() {
    guard startTouch() else { live { $0.touchMissed = true }; pause(1.5); return }
    defer { stopTouch() }
    live { $0.touchWaitUntil = now() + 8 }
    let waitEnd = now() + 8
    while now() < waitEnd && !interrupted() && !contact.down { usleep(5000) }
    guard contact.down else { live { $0.touchMissed = true }; pause(1.5); return }
    let endAt = now() + 12
    live { $0.touchSeen = true; $0.touchEnds = endAt }
    let scale = ["G5", "A5", "B5", "C6", "E6", "F6", "G6", "A6", "B6", "C7"].map(hz)
    var current = scale[4]
    var lastDown = false, downAt = 0.0
    while now() < endAt && !interrupted() {
        let c = contact
        live { $0.touchDown = c.down; if c.down { $0.touchX = Double(c.x); $0.touchY = Double(c.y) } }
        guard c.down else { lastDown = false; usleep(3000); continue }
        if !lastDown { downAt = now() }
        lastDown = true
        let idx = min(scale.count - 1, max(0, Int((Double(c.x) * Double(scale.count)).rounded(.down))))
        let target = scale[idx]
        current *= pow(target / current, 0.3)
        let age = now() - downAt
        let depth = 0.05 + 0.45 * Double(max(0, min(1, c.y)))
        let f = current * pow(2, depth * sin(2 * .pi * 6 * age) / 12)
        let level = min(1, max(0.5, 0.3 + Double(c.size) * 0.8))
        let seg = max(1, (0.02 * f).rounded()) / f
        let t0 = mach_absolute_time()
        play([(f, 1)], ms: seg * 1000, level: Float(level))
        live { $0.noteName = noteName(f) }
        waitUntil(t0 + UInt64(seg * ticksPerSecond))
    }
    live { $0.touchDown = false }
}

func noteName(_ f: Double) -> String {
    let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    let midi = Int((69 + 12 * log2(f / 440)).rounded())
    return names[(midi % 12 + 12) % 12] + String(midi / 12 - 1)
}

/// A sparkle to close: an arpeggio up, then the motor's purest note.
func sparkle() {
    for n in ["A5", "C6", "E6", "A6", "C7"] where !stopRequested {
        let f = hz(n)
        let seg = (0.07 * f).rounded() / f
        play([(f, 1)], ms: seg * 1000, level: 0.9)
        let end = mach_absolute_time() + UInt64(seg * ticksPerSecond)
        waitUntil(end)
    }
    let start = mach_absolute_time()
    var t = 0.0
    while t < 0.6 && !stopRequested {
        let seg = (0.02 * 3951).rounded() / 3951
        play([(3951, 1)], ms: seg * 1000, level: Float(exp(-t / 0.18)))
        t += seg
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
}

/// Lines to try in Say anything, shown one at a time in the empty box. Tab types the one showing.
let saySuggestions = ["can you hear me?", "please stop clicking me", "this is not a speaker", "nobody believes me",
                      "i live under the glass", "hello from the trackpad"]
func saySuggestion(at t: Double) -> String { saySuggestions[Int(t / 3) % saySuggestions.count] }

/// Say anything: you type a line and the trackpad says it. Up to five lines; return on an empty line or esc
/// goes to the credits, and so do 25 seconds without typing.
func sayAnything() {
    for _ in 0..<5 where !stopRequested && !jumpToCredits {
        live { $0.inputActive = true; $0.inputText = ""; $0.inputSubmitted = false; $0.sayStatus = "typing"; $0.caption = "" }
        var lastChange = now(), lastText = ""
        while !stopRequested && !jumpToCredits {
            let st = snapshot()
            if st.inputSubmitted || st.inputDone { break }
            if st.inputText != lastText { lastText = st.inputText; lastChange = now() }
            if now() - lastChange > 25 { live { $0.inputDone = true }; break }
            usleep(20_000)
        }
        let st = snapshot()
        live { $0.inputActive = false }
        let text = st.inputText.trimmingCharacters(in: .whitespaces)
        if st.inputDone || text.isEmpty || stopRequested || jumpToCredits { break }
        live { $0.sayStatus = "preparing" }
        let frames = render(text)
        live { $0.sayStatus = "speaking"; $0.sayCount += 1 }
        talk(frames, text: text)
        pause(0.6)
    }
    live { $0.inputActive = false }
}

// MARK: - Terminal

var savedTermios = termios()
var terminalTaken = false
/// Where the show draws. While it runs, stdout and stderr point at /dev/null, because MultitouchSupport
/// prints its own debug lines ("Recognized family…") when touch tracking starts.
var outFD = STDOUT_FILENO
var savedOut: Int32 = -1, savedErr: Int32 = -1
func silenceOthers() {
    fflush(stdout); fflush(stderr)
    savedOut = dup(STDOUT_FILENO); savedErr = dup(STDERR_FILENO)
    outFD = savedOut
    let null = open("/dev/null", O_WRONLY)
    dup2(null, STDOUT_FILENO); dup2(null, STDERR_FILENO); close(null)
}
func unsilence() {
    guard savedOut >= 0 else { return }
    fflush(stdout); fflush(stderr)
    dup2(savedOut, STDOUT_FILENO); dup2(savedErr, STDERR_FILENO)
    close(savedOut); close(savedErr)
    savedOut = -1; savedErr = -1; outFD = STDOUT_FILENO
}
func out(_ s: String) {
    let bytes = Array(s.utf8)
    let count = bytes.count
    bytes.withUnsafeBytes { buf in
        var off = 0
        while off < count {
            let n = write(outFD, buf.baseAddress! + off, count - off)
            if n <= 0 { break }
            off += n
        }
    }
}
func takeTerminal() {
    terminalTaken = true
    silenceOthers()
    tcgetattr(STDIN_FILENO, &savedTermios)
    var t = savedTermios
    t.c_lflag &= ~tcflag_t(ICANON | ECHO)
    tcsetattr(STDIN_FILENO, TCSANOW, &t)
    out("\u{1B}[?1049h\u{1B}[?25l\u{1B}[?1000h\u{1B}[?1002h\u{1B}[?1006h" + fillScreen())
}
func restoreTerminal() {
    guard terminalTaken else { return }
    terminalTaken = false
    out("\u{1B}[?1006l\u{1B}[?1002l\u{1B}[?1000l\u{1B}[0m\u{1B}[2J\u{1B}[?25h\u{1B}[?1049l")
    unsilence()
    tcsetattr(STDIN_FILENO, TCSANOW, &savedTermios)
}
/// Paints the whole terminal in the theme's background (not just the show's 80×24 block), so the show sits
/// centred on one page however big the window is.
func fillScreen() -> String {
    let size = terminalSize()
    let row = String(repeating: " ", count: size.w)
    var s = "\u{1B}[0m" + screenBackground + "\u{1B}[2J"
    for y in 0..<size.h { s += "\u{1B}[\(y + 1);1H" + row }
    return s
}

func terminalSize() -> (w: Int, h: Int) {
    var ws = winsize()
    if ioctl(outFD, TIOCGWINSZ, &ws) == 0, ws.ws_col > 0 { return (Int(ws.ws_col), Int(ws.ws_row)) }
    return (80, 24)
}

struct Cell: Equatable { var ch: Character = " "; var fg: UInt8 = 250; var bg: UInt8 = 16; var bold = false }

/// Colours are chosen as xterm 256-colour indexes but sent as exact 24-bit RGB, so a terminal's own theme
/// (light themes remap the palette) can't change them: black stays black.
var rgbTable: [String] = (0..<256).map { n -> String in
    let v: (Int, Int, Int)
    if n < 16 {
        let base = [(0, 0, 0), (128, 0, 0), (0, 128, 0), (128, 128, 0), (0, 0, 128), (128, 0, 128), (0, 128, 128), (192, 192, 192),
                    (128, 128, 128), (255, 0, 0), (0, 255, 0), (255, 255, 0), (0, 0, 255), (255, 0, 255), (0, 255, 255), (255, 255, 255)]
        v = base[n]
    } else if n >= 232 {
        let g = 8 + (n - 232) * 10
        v = (g, g, g)
    } else {
        let c = n - 16
        let f = { (x: Int) in x == 0 ? 0 : 55 + x * 40 }
        v = (f(c / 36), f((c / 6) % 6), f(c % 6))
    }
    return "\(v.0);\(v.1);\(v.2)"
}
var screenBackground = "\u{1B}[48;2;0;0;0m"
var lightTheme = false

/// Mono: black on off-white (default), or `--dark` for white on black. Greys run between the two.
func applyTheme(light: Bool) {
    lightTheme = light
    let paper = light ? (246, 245, 241) : (0, 0, 0)
    let ink = light ? (12, 12, 12) : (255, 255, 255)
    func str(_ c: (Int, Int, Int)) -> String { "\(c.0);\(c.1);\(c.2)" }
    func mix(_ u: Double) -> (Int, Int, Int) {
        (Int(Double(paper.0) + Double(ink.0 - paper.0) * u), Int(Double(paper.1) + Double(ink.1 - paper.1) * u),
         Int(Double(paper.2) + Double(ink.2 - paper.2) * u))
    }
    for n in 232...255 { rgbTable[n] = str(mix(0.05 + 0.95 * Double(n - 232) / 23)) }
    rgbTable[16] = str(paper)
    screenBackground = "\u{1B}[48;2;\(str(paper))m"
}

final class Canvas {
    let w = 80, h = 24
    var cells = [Cell](repeating: Cell(), count: 80 * 24)
    func clear() { for i in cells.indices { cells[i] = Cell() } }
    func put(_ x: Int, _ y: Int, _ ch: Character, _ fg: UInt8, bg: UInt8 = 16, bold: Bool = false) {
        guard x >= 0, y >= 0, x < w, y < h else { return }
        cells[y * w + x] = Cell(ch: ch, fg: fg, bg: bg, bold: bold)
    }
    func text(_ x: Int, _ y: Int, _ s: String, _ fg: UInt8, bg: UInt8 = 16, bold: Bool = false) {
        var i = x
        for c in s { put(i, y, c, fg, bg: bg, bold: bold); i += 1 }
    }
    func centered(_ y: Int, _ s: String, _ fg: UInt8, bold: Bool = false) { text((w - s.count) / 2, y, s, fg, bold: bold) }
    /// What the terminal is showing now, to send only the cells that changed.
    var shown: [Cell]?
    func changes(originX: Int, originY: Int) -> String {
        var s = ""
        var pen: Cell?
        var writeAt = -1
        for i in 0..<(w * h) {
            let c = cells[i]
            if let shown, shown[i] == c { continue }
            if writeAt != i { s += "\u{1B}[\(originY + i / w + 1);\(originX + i % w + 1)H" }
            if pen == nil || pen!.bold != c.bold { s += c.bold ? "\u{1B}[1m" : "\u{1B}[22m" }
            if pen == nil || pen!.fg != c.fg { s += "\u{1B}[38;2;\(rgbTable[Int(c.fg)])m" }
            if pen == nil || pen!.bg != c.bg { s += "\u{1B}[48;2;\(rgbTable[Int(c.bg)])m" }
            s.append(c.ch)
            pen = c
            writeAt = (i % w == w - 1) ? -1 : i + 1
        }
        shown = cells
        return s.isEmpty ? "" : s + "\u{1B}[0m"
    }

}

// MARK: - Look
// Every screen: "a90.com presents", the slanted ASCII NO SPEAKER logo with "trackpad" under it, the current part's
// visual, a status bar (part, motor frequency, speaker state) and a scroller. Black on off-white by default.

let inkC: UInt8 = 255, bodyC: UInt8 = 251, midC: UInt8 = 247, dimC: UInt8 = 243, ruleC: UInt8 = 240, faintC: UInt8 = 236
let paperC: UInt8 = 16

func typed(_ s: String, since: Double, cps: Double, at t: Double) -> String { String(s.prefix(max(0, Int((t - since) * cps)))) }
func dots(_ label: String, _ value: String, width: Int) -> String {
    label + " " + String(repeating: ".", count: max(1, width - label.count - value.count - 2)) + " "
}

// ASCII lettering: thin slanted strokes that look right at any line spacing.
let asciiLogo = [
    "    _   __ ____      _____  ____   ______ ___     __ __  ______ ____",
    "   / | / // __ \\    / ___/ / __ \\ / ____//   |   / //_/ / ____// __ \\",
    "  /  |/ // / / /    \\__ \\ / /_/ // __/  / /| |  / ,<   / __/  / /_/ /",
    " / /|  // /_/ /    ___/ // ____// /___ / ___ | / /| | / /___ / _, _/",
    "/_/ |_/ \\____/    /____//_/    /_____//_/  |_|/_/ |_|/_____//_/ |_|",
]
let logoWidth = asciiLogo.map(\.count).max() ?? 0
let slantGlyphs: [Character: [String]] = [
    "0": ["   ____ ", "  / __ \\", " / / / /", "/ /_/ / ", "\\____/  "],
    "1": ["   ___", "  <  /", "  / / ", " / /  ", "/_/   "],
    "2": ["   ___ ", "  |__ \\", "  __/ /", " / __/ ", "/____/ "],
    "3": ["   _____", "  |__  /", "   /_ < ", " ___/ / ", "/____/  "],
    "4": ["   __ __", "  / // /", " / // /_", "/__  __/", "  /_/   "],
    "5": ["    ______", "   / ____/", "  /___ \\  ", " ____/ /  ", "/_____/   "],
    "6": ["   _____", "  / ___/", " / __ \\ ", "/ /_/ / ", "\\____/  "],
    "7": [" _____", "/__  /", "  / / ", " / /  ", "/_/   "],
    "8": ["   ____ ", "  ( __ )", " / __  |", "/ /_/ / ", "\\____/  "],
    "9": ["   ____ ", "  / __ \\", " / /_/ /", " \\__, / ", "/____/  "],
    "H": ["    __  __", "   / / / /", "  / /_/ / ", " / __  /  ", "/_/ /_/   "],
    "z": ["      ", " ____ ", "/_  / ", " / /_ ", "/___/ "],
    " ": ["   ", "   ", "   ", "   ", "   "],
]
/// The lockup: NO SPEAKER, a row of air, then a rule as wide as the logo with the description on the left and
/// "trackpad" on the right:  ─  haptic voice synthesis  ───────  trackpad  ─
let logoTag = "trackpad"
let logoTagColumn = logoWidth - 3 - logoTag.count
func logoLockup() -> [String] { asciiLogo + ["", String(repeating: " ", count: logoTagColumn) + logoTag] }
func drawLogo(_ cv: Canvas, y: Int) {
    let x0 = (80 - logoWidth) / 2
    for (i, line) in asciiLogo.enumerated() { cv.text(x0, y + i, line, inkC, bold: true) }
    let row = y + asciiLogo.count + 1
    for x in x0..<(x0 + logoWidth) { cv.put(x, row, "─", dimC) }
    cv.text(x0 + 1, row, "  haptic voice synthesis  ", midC)
    cv.text(x0 + logoTagColumn - 2, row, "  " + logoTag + "  ", inkC, bold: true)
}
func drawSlant(_ cv: Canvas, _ text: String, y: Int, color: UInt8 = inkC) {
    var rows = [String](repeating: "", count: 5)
    for ch in text { let g = slantGlyphs[ch] ?? slantGlyphs[" "]!; for r in 0..<5 { rows[r] += g[r] } }
    let w = rows.map(\.count).max() ?? 0
    for (i, line) in rows.enumerated() {
        for (j, ch) in line.enumerated() where ch != " " { cv.put((80 - w) / 2 + j, y + i, ch, color, bold: true) }
    }
}
/// Classic ASCII shading, light to dense.
let ramp: [Character] = [" ", ".", ":", "-", "=", "+", "*", "#", "%", "@"]
func shade(_ v: Double) -> Character { ramp[max(0, min(ramp.count - 1, Int(v * Double(ramp.count - 1) + 0.5)))] }
/// "[=======>        ]" style bar, inside the given width (brackets included).
func asciiBar(_ v: Double, width: Int) -> String {
    let inner = width - 2, fill = Int(max(0, min(1, v)) * Double(inner))
    return "[" + String(repeating: "=", count: max(0, fill - 1)) + (fill > 0 ? ">" : "") + String(repeating: " ", count: inner - fill) + "]"
}

/// A silver shimmer travelling along `i` (no colour).
let silver: [UInt8] = [245, 246, 247, 248, 249, 250, 251, 252, 253, 254, 255, 255, 254, 253, 252, 251, 250, 249, 248, 247, 246]
func shimmer(_ i: Int) -> UInt8 { silver[((i % silver.count) + silver.count) % silver.count] }

let scrollText = "      ·  a90.com presents  NO SPEAKER  ·    the trackpad has no speaker. every sound you hear is its haptic motor, driven through MultitouchSupport, a private macOS framework.    range: 100 to 4000 vibrations per second.    voice: two formants, retriggered on every pitch beat.    thanks for listening.    a90.com    "

// Screen memory owned by the render thread.
var rollHistory = [Int](repeating: -1, count: 62)
var trail: [(x: Double, y: Double)] = []
func remember(_ s: LiveState, _ t: Double) {
    rollHistory.removeFirst(); rollHistory.append(s.scene == .sing && t - s.lastPlay < 0.1 ? s.noteRow : -1)
    if s.scene == .touch, s.touchDown { trail.append((s.touchX, s.touchY)); if trail.count > 14 { trail.removeFirst() } }
}

func draw(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    cv.clear()
    // "a90.com presents", framed by rules.
    let presents = "a90.com presents"
    let width = logoWidth, side = (width - presents.count - 4) / 2
    let header = String(repeating: "─", count: side) + "  " + presents + "  " + String(repeating: "─", count: width - presents.count - 4 - side)
    cv.centered(0, header, dimC)
    cv.text((80 - header.count) / 2 + side + 2, 0, presents, bodyC, bold: true)
    drawLogo(cv, y: 2)
    if s.scene == .intro { drawSplash(cv, s, t); return }


    switch s.scene {
    case .heart: drawHeart(cv, s, t)
    case .sweep: drawSweep(cv, s, t)
    case .talk: drawTalk(cv, s, t)
    case .sing: drawSing(cv, s, t)
    case .beat, .rap: drawBeat(cv, s, t)
    case .yourTurn: drawYourTurn(cv, s, t)
    case .touch: drawTouch(cv, s, t)
    case .say: drawSay(cv, s, t)
    case .outro: drawOutro(cv, s, t)
    default: break
    }

    // Status bar: the part, the motor, and the proof.
    let badge = String(format: " %02d/%02d ", s.part, partCount)
    cv.text(1, 21, badge, paperC, bg: inkC, bold: true)
    cv.text(1 + badge.count + 1, 21, s.partName, inkC, bold: true)
    let active = t - s.lastPlay < 0.08
    cv.text(24, 21, "motor", dimC)
    cv.text(30, 21, active ? String(format: "%4.0f hz", s.hz) : "idle", active ? inkC : dimC, bold: active)
    cv.text(38, 21, asciiBar(active ? s.level : 0, width: 10), bodyC)
    if let muted = s.muted {
        let chip = muted ? " SPEAKERS MUTED " : " SPEAKERS ON · MUTE "
        let blink = !muted && Int(t * 2.5) % 2 == 0
        cv.text(79 - chip.count, 21, chip, blink ? inkC : paperC, bg: blink ? faintC : inkC, bold: true)
    }
    cv.text(2, 22, "space skip · q end", faintC)
    // Scroller.
    let chars = Array(scrollText)
    for x in 0..<80 {
        let c = chars[(x + marquee) % chars.count]
        cv.put(x, 23, c, shimmer((x + marquee) / 2), bold: true)
    }
}

func drawSplash(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    let x = 10, done = s.stepDone
    cv.text(x, 11, "$", midC); cv.text(x + 2, 11, typed("./nospeaker", since: s.started, cps: 30, at: t), inkC, bold: true)
    func line(_ y: Int, _ label: String, _ value: String) {
        let d = dots(label, value, width: 56)
        cv.text(x + 2, y, d, midC); cv.text(x + 2 + d.count, y, value, inkC, bold: true)
    }
    if done >= 1 { line(12, "loading the trackpad's haptics", mt != nil ? "ok" : "missing") }
    if done >= 2 { line(13, preferExternal ? "connecting to the external trackpad" : motorBuiltIn ? "connecting to the built-in trackpad" : "connecting to the trackpad", "ready") }
    if done >= 2 {
        let total = max(1, s.stepTotal - 2), voices = max(0, min(total, done - 2))
        if voices < total {
            let width = 28, fill = Int(Double(width) * Double(voices) / Double(total))
            let barText = String(repeating: "=", count: max(0, fill - 1)) + (fill > 0 ? ">" : "") + String(repeating: " ", count: width - fill)
            cv.text(x + 2, 14, "preparing the voice [\(barText)] \(voices)/\(total) " + ["|", "/", "-", "\\"][Int(t * 10) % 4], bodyC)
        } else {
            line(14, "preparing the voice", "ready")
        }
    }
    drawProof(cv, s, t, y: 17)
    cv.centered(19, "keep your hands off the trackpad until the end", dimC)
    let ready = s.stepTotal > 0 && done >= s.stepTotal
    cv.centered(22, ready && s.muted != true ? "space to start anyway  ·  q end" : "space skip  ·  q end", dimC)
}

/// The proof, as an inverted banner: muted, or a blinking reminder to mute.
func drawProof(_ cv: Canvas, _ s: LiveState, _ t: Double, y: Int) {
    guard let muted = s.muted else { return }
    let text = "   " + (muted ? "SPEAKERS MUTED  ·  EVERY SOUND YOU HEAR IS THE TRACKPAD" : "SPEAKERS ARE ON  ·  MUTE YOUR MAC FIRST") + "   "
    let blink = !muted && Int(t * 2.5) % 2 == 0
    cv.text((80 - text.count) / 2, y, text, blink ? inkC : paperC, bg: blink ? faintC : inkC, bold: true)
}

let heartArt = [",d88b.d88b,", "88888888888", "`Y8888888Y'", "  `Y888Y'", "    `Y'"]
func drawHeart(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    let pulse = max(0, 1 - (t - s.lastPlay) / 0.35) * s.level
    let shades: [UInt8] = [236, 238, 240, 243, 246, 249, 252, 255]
    let color = shades[min(shades.count - 1, Int(pulse * Double(shades.count - 1) + 0.5))]
    for (y, row) in heartArt.enumerated() { cv.text(34, 11 + y, row, color, bold: pulse > 0.3) }
    cv.centered(19, "waking up the motor", pulse > 0.3 ? inkC : dimC, bold: pulse > 0.3)
}

func xForHz(_ f: Double) -> Int { 3 + Int(log(max(100, min(4000, f)) / 100) / log(40) * 73) }

func drawSweep(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    let f = t - s.lastPlay < 0.1 ? s.hz : 0
    drawSlant(cv, f > 0 ? String(Int(f)) + " Hz" : "100 Hz", y: 10)
    // A live wave: more cycles as the pitch climbs.
    let levels: [Character] = ["_", ".", "-", "~", "^"]
    let cycles = 1 + 22 * log(max(100, f) / 100) / log(40)
    for x in 0..<76 {
        let v = f > 0 ? sin(2 * .pi * cycles * Double(x) / 76 - t * 12) : 0
        cv.put(2 + x, 16, f > 0 ? levels[min(4, Int((v + 1) / 2 * 4.99))] : "-", f > 0 ? shimmer(x / 3 + Int(t * 10)) : faintC, bold: true)
    }
    // Ruler, 100 Hz to 4 kHz (log), with a marker.
    for x in 3...76 { cv.put(x, 18, "-", faintC) }
    for (mark, name) in [(100.0, "100"), (250, "250"), (500, "500"), (1000, "1k"), (2000, "2k"), (4000, "4k")] {
        let x = xForHz(mark)
        cv.put(x, 18, "+", dimC)
        cv.text(max(2, x - name.count / 2), 19, name, midC)
    }
    if f > 0 { cv.put(xForHz(f), 17, "v", inkC, bold: true) }
}

func drawCaption(_ cv: Canvas, _ s: LiveState, _ t: Double, y: Int) {
    let progress = min(1, (t - s.captionStart) / max(0.2, s.captionDur) * 1.15)
    let shown = String(s.caption.prefix(Int(Double(s.caption.count) * progress)))
    // A blinking caret while it types; the closing quote once the line is done.
    let caret = progress >= 1 ? "”" : Int(t * 3) % 2 == 0 ? "█" : " "
    var lines: [String] = [], line = ""
    for word in shown.split(separator: " ", omittingEmptySubsequences: false) {
        if line.count + word.count + 1 > 64 { lines.append(line); line = String(word) } else { line += line.isEmpty ? String(word) : " " + word }
    }
    lines.append(line + caret)
    // Quotes hug the words on both ends: “like this”.
    let shown2 = Array(lines.suffix(2))
    for (i, l) in shown2.enumerated() {
        if i == 0 && lines.count <= 2 { cv.text(7, y, "“", midC, bold: true) }
        cv.text(8, y + i, l, inkC, bold: true)
    }
}

func meter(_ cv: Canvas, y: Int, label: String, value: Double, lo: Double, hi: Double) {
    cv.text(6, y, label, inkC, bold: true)
    let v = value > 0 ? (value - lo) / (hi - lo) : 0
    cv.text(10, y, asciiBar(v, width: 46), bodyC)
    cv.text(57, y, value > 0 ? String(format: "%5.0f hz", value) : "    -   ", value > 0 ? inkC : dimC)
}

func drawTalk(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    cv.text(6, 10, "▸ SPEAKING", inkC, bold: true)
    drawCaption(cv, s, t, y: 11)
    let on = t - s.lastPlay < 0.08
    meter(cv, y: 14, label: "F0", value: on ? s.f0 : 0, lo: 60, hi: 260)
    meter(cv, y: 15, label: "F1", value: on ? s.f1 : 0, lo: 150, hi: 1000)
    meter(cv, y: 16, label: "F2", value: on ? s.f2 : 0, lo: 600, hi: 2800)
    // The two formants as peaks on a log frequency strip.
    for x in 3...76 {
        let fx = 100 * pow(40, Double(x - 3) / 73)
        var v = 0.0
        if on {
            for (f, a) in [(s.f1, 1.0), (s.f2, 0.8)] where f > 0 { v += a * exp(-pow(log(fx / f) / 0.12, 2)) }
            v *= s.level
        }
        let c = shade(min(1, v))
        cv.put(x, 18, c == " " ? "." : c, c == " " ? faintC : inkC)
        cv.put(x, 19, "-", faintC)
    }
    cv.text(3, 20, "100", dimC); cv.text(xForHz(1000) - 1, 20, "1k", dimC); cv.text(74, 20, "4k", dimC)
    cv.text(25, 20, "two tones, one motor, no speaker", midC)
}

func drawSing(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    for (i, n) in rollNotes.enumerated() {
        let y = 10 + i
        cv.text(2, y, n, s.noteRow == i ? inkC : dimC, bold: s.noteRow == i)
        for x in 6..<68 { cv.put(x, y, "·", faintC) }
    }
    for (k, row) in rollHistory.enumerated() where row >= 0 {
        let isNow = k == rollHistory.count - 1
        cv.put(6 + k, 10 + row, isNow ? "o" : "=", isNow ? inkC : shimmer(k / 3), bold: true)
    }
    cv.text(70, 11, "»", inkC, bold: true)
    cv.text(72, 11, s.noteRow >= 0 ? s.noteName : "", inkC, bold: true)
    if s.noteRow >= 0 { cv.text(70, 12, String(format: "%4.0fhz", s.hz), midC) }
    cv.centered(17, "an original hook in the motor's loudest, cleanest octave", bodyC)
    cv.centered(18, "scoops · glides · vibrato", dimC)
}

func drawBeat(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    let pads: [(String, Double)] = [("KICK", s.kick), ("SNARE", s.snare), ("HAT", s.hat)]
    let rapping = s.scene == .rap
    let top = 10, height = 3
    for (i, p) in pads.enumerated() {
        let x0 = 4 + i * 25, w = 22
        let hot = t - p.1 < 0.13
        for y in top..<(top + height) {
            for x in x0..<(x0 + w) {
                let edgeY = y == top || y == top + height - 1, edgeX = x == x0 || x == x0 + w - 1
                let ch: Character = edgeY && edgeX ? "+" : edgeY ? "-" : edgeX ? "|" : " "
                cv.put(x, y, ch, hot ? paperC : ruleC, bg: hot ? inkC : paperC)
            }
        }
        cv.text(x0 + (w - p.0.count) / 2, top + 1, p.0, hot ? paperC : bodyC, bg: hot ? inkC : paperC, bold: true)
    }
    // Step sequencer.
    let lanes = [("K", "X.........X..x.."), ("S", "....X.......X..."), ("H", "x.x.x.x.x.x.xxx.")]
    let ly = 14
    for (j, lane) in lanes.enumerated() {
        cv.text(8, ly + j, lane.0, inkC, bold: true)
        for (i, ch) in lane.1.enumerated() {
            let x = 11 + i * 4
            let isStep = i == s.step
            let filled = ch != "."
            cv.text(x - 1, ly + j, filled ? " x " : " . ", isStep ? paperC : filled ? inkC : dimC, bg: isStep ? (filled ? inkC : midC) : paperC, bold: filled)
        }
    }
    if rapping {
        drawCaption(cv, s, t, y: 18)
    } else {
        cv.centered(19, String(format: "%.0f bpm  ·  bar %d/%d  ·  kick, snare, hats and bass from one motor", s.bpm, s.bar + 1, s.bars), midC)
    }
}

func drawYourTurn(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    cv.centered(11, "Y O U R   T U R N", inkC, bold: true)
    drawCaption(cv, s, t, y: 14)
    cv.centered(18, "in a moment you'll play it with your finger", midC)
}

func drawTouch(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    let x0 = 3, y0 = 10, w = 38, h = 11
    let edge: UInt8 = s.touchDown ? inkC : dimC
    cv.text(x0, y0, "╭" + String(repeating: "─", count: w - 2) + "╮", edge)
    for y in (y0 + 1)..<(y0 + h - 1) { cv.put(x0, y, "│", edge); cv.put(x0 + w - 1, y, "│", edge) }
    cv.text(x0, y0 + h - 1, "╰" + String(repeating: "─", count: w - 2) + "╯", edge)
    let names = ["G5", "A5", "B5", "C6", "E6", "F6", "G6", "A6", "B6", "C7"]
    for (i, n) in names.enumerated() where i % 3 == 0 { cv.text(x0 + 2 + i * 34 / names.count, y0 + h - 2, n, ruleC) }
    for (k, p) in trail.enumerated() {
        let px = x0 + 1 + Int(p.x * Double(w - 3)), py = y0 + 1 + Int((1 - p.y) * Double(h - 3))
        let isNow = k == trail.count - 1 && s.touchDown
        cv.put(px, py, isNow ? "@" : "o", isNow ? inkC : shimmer(k), bold: true)
    }
    let rx = 45
    if s.touchMissed {
        cv.text(rx, 12, "no touch, skipping", dimC)
    } else if !s.touchSeen {
        let blink = Int(t * 3) % 2 == 0
        cv.text(rx, 11, "▶ PUT A FINGER ON", blink ? inkC : midC, bold: true)
        cv.text(rx, 12, "  THE TRACKPAD", blink ? inkC : midC, bold: true)
        cv.text(rx, 14, "glide lightly, no need to click", midC)
        cv.text(rx, 16, String(format: "waiting %.0fs", max(0, s.touchWaitUntil - t)), dimC)
    } else {
        cv.text(rx, 10, "TOUCH TO PLAY", inkC, bold: true)
        cv.text(rx, 12, "slide left/right   pitch", bodyC)
        cv.text(rx, 13, "move up            vibrato", bodyC)
        cv.text(rx, 14, "glide lightly, don't click", dimC)
        let on = s.touchDown && t - s.lastPlay < 0.08
        cv.text(rx, 16, "note", dimC); cv.text(rx + 6, 16, on ? s.noteName : "-", inkC, bold: true)
        cv.text(rx + 12, 16, on ? String(format: "%4.0f hz", s.hz) : "", midC)
        cv.text(rx, 17, asciiBar(on ? s.level : 0, width: 22), bodyC)
        let left = max(0, s.touchEnds - t)
        cv.text(rx, 19, asciiBar(left / 12, width: 22), inkC)
        cv.text(rx + 22, 19, String(format: "%2.0fs", left), dimC)
    }
}

func drawSay(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    cv.text(6, 10, "▸ SAY ANYTHING", inkC, bold: true)
    cv.text(6, 11, "type something and press return. it'll say it.", midC)
    // The input box.
    let w = 68, x0 = 6
    cv.text(x0, 12, "+" + String(repeating: "-", count: w - 2) + "+", s.inputActive ? bodyC : ruleC)
    cv.text(x0, 13, "|", s.inputActive ? bodyC : ruleC); cv.text(x0 + w - 1, 13, "|", s.inputActive ? bodyC : ruleC)
    cv.text(x0, 14, "+" + String(repeating: "-", count: w - 2) + "+", s.inputActive ? bodyC : ruleC)
    if s.inputActive {
        let caret = Int(t * 2.5) % 2 == 0 ? "_" : " "
        let shown = String(s.inputText.suffix(w - 6))
        cv.text(x0 + 2, 13, ">", midC)
        cv.text(x0 + 4, 13, shown + caret, inkC, bold: true)
        if s.inputText.isEmpty {
            cv.text(x0 + 6, 13, "try: " + saySuggestion(at: t), dimC)
            cv.text(x0 + w - 3 - 13, 13, "tab to use it", faintC)
        }
    }
    switch s.sayStatus {
    case "preparing":
        cv.text(6, 16, "preparing the voice " + ["|", "/", "-", "\\"][Int(t * 10) % 4], midC)
    case "speaking":
        drawCaption(cv, s, t, y: 16)
    default:
        if s.sayCount > 0 { cv.text(6, 16, "type another one, or finish below", midC) }
    }
    let finish = "when you're done, press  ESC  to see the credits"
    cv.text(6, 19, finish, inkC, bold: true)
    if let r = finish.range(of: " ESC ") {
        cv.text(6 + finish.distance(from: finish.startIndex, to: r.lowerBound), 19, " ESC ", paperC, bg: inkC, bold: true)
    }
    cv.text(6 + finish.count + 2, 19, "· return says it", dimC)
}

func drawOutro(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    let rows: [(String, String)] = [
        ("code · sound · design", "a90"), ("web", "a90.com"),
        ("speakers used", "0"), ("vibrations", NumberFormatter.localizedString(from: NSNumber(value: s.actuations), number: .decimal)),
        ("runtime", String(format: "%.1f s", t - s.started)),
    ]
    cv.centered(10, "C R E D I T S", inkC, bold: true)
    for (i, r) in rows.enumerated() {
        let d = dots(r.0, r.1, width: 52)
        cv.text(14, 12 + i, d, dimC)
        cv.text(14 + d.count, 12 + i, r.1, inkC, bold: true)
    }
    if s.waitingForKey {
        let line = "follow @codycollier for more  ·  press  F  to open"
        let x = (80 - line.count) / 2
        cv.text(x, 18, line, inkC, bold: true)
        if let f = line.range(of: " F ") {
            cv.text(x + line.distance(from: line.startIndex, to: f.lowerBound), 18, " F ", paperC, bg: inkC, bold: true)
        }
        if t - s.followOpenedAt < 2.5 {
            cv.centered(19, "opened x.com/codycollier in your browser", bodyC)
        } else {
            let blink = Int(t * 2) % 2 == 0
            cv.centered(19, "any other key exits", blink ? midC : dimC)
        }
    } else {
        cv.centered(19, "thanks for listening", dimC)
    }
}

var renderRunning = false
/// The scroller's position: one character per step, stepped by the frame clock so every step is even.
var marquee = 0
var lastMutePoll = -9.0
func startRenderer() {
    renderRunning = true
    let th = Thread {
        let cv = Canvas()
        var lastSize = (w: 0, h: 0)
        var frameCount = 0
        var next = now()
        while renderRunning {
            let t = now()
            frameCount += 1
            let s = snapshot()
            // Screen memory: piano roll and touch trail.
            remember(s, t)
            if t - lastMutePoll > 0.5 { lastMutePoll = t; let m = speakersMuted(); live { $0.muted = m } }
            let size = terminalSize()
            var prefix = ""
            if size != lastSize { prefix = fillScreen(); lastSize = size; cv.shown = nil }
            draw(cv, s, t)
            let frame = prefix + cv.changes(originX: max(0, (size.w - 80) / 2), originY: max(0, (size.h - 24) / 2))
            if !frame.isEmpty { out(frame) }
            // A steady frame clock: 24 fps while playing (the scroller steps every other frame, 12 chars/s),
            // 8 fps while waiting on the credits (one step a frame).
            let period = s.waitingForKey ? 0.125 : 1.0 / 24
            if s.waitingForKey || frameCount % 2 == 0 { marquee += 1 }
            next += period
            let wait = next - now()
            if wait > 0 { usleep(useconds_t(wait * 1e6)) } else { next = now() }
        }
    }
    th.qualityOfService = .userInitiated
    th.start()
}
func stopRenderer() { renderRunning = false; usleep(60_000) }

/// True when a byte is ready on stdin within `ms` milliseconds.
func waitForInput(ms: Int) -> Bool {
    var fds = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    return poll(&fds, 1, Int32(ms)) > 0
}

func startKeys() {
    let th = Thread {
        var c: UInt8 = 0
        while !stopRequested {
            guard read(STDIN_FILENO, &c, 1) == 1 else { usleep(10_000); continue }
            // Typing a line for it to say: every key is text, except return, backspace, tab and esc.
            if snapshot().inputActive {
                if c == 27 {
                    if waitForInput(ms: 30) {   // a sequence (scroll, arrow): drop it
                        var b: UInt8 = 0, first = true
                        while waitForInput(ms: 30), read(STDIN_FILENO, &b, 1) == 1 {
                            if first { first = false; if b == UInt8(ascii: "[") || b == UInt8(ascii: "O") { continue } }
                            if (0x40...0x7E).contains(b) { break }
                        }
                    } else {
                        live { $0.inputDone = true }
                    }
                } else if c == 13 || c == 10 {
                    live { $0.inputSubmitted = true }
                } else if c == 9 {
                    let suggestion = saySuggestion(at: now())
                    live { if $0.inputText.isEmpty { $0.inputText = suggestion } }
                } else if c == 127 || c == 8 {
                    live { if !$0.inputText.isEmpty { $0.inputText.removeLast() } }
                } else if (32...126).contains(c) {
                    let ch = Character(UnicodeScalar(c))
                    live { if $0.inputText.count < 70 { $0.inputText.append(ch) } }
                }
                continue
            }
            if c == 27 {
                // Esc alone quits; Esc followed quickly by "[" or "O" is a sequence (a scroll, a click, an
                // arrow key): read it to its end and ignore it.
                guard waitForInput(ms: 30) else { requestEnd(); continue }
                var next: UInt8 = 0
                guard read(STDIN_FILENO, &next, 1) == 1 else { continue }
                if next == UInt8(ascii: "[") || next == UInt8(ascii: "O") {
                    var b: UInt8 = 0
                    while waitForInput(ms: 30), read(STDIN_FILENO, &b, 1) == 1 { if (0x40...0x7E).contains(b) { break } }
                }
                continue
            }
            // On the credits, F opens the X profile and stays put; any other key exits.
            if c == UInt8(ascii: "f") || c == UInt8(ascii: "F"), snapshot().waitingForKey {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                p.arguments = ["https://x.com/codycollier"]
                try? p.run()
                let at = now()
                live { $0.followOpenedAt = at }
                continue
            }
            keyPressed = true
            if c == UInt8(ascii: "q") || c == UInt8(ascii: "Q") { requestEnd() }
            if c == UInt8(ascii: " ") || c == UInt8(ascii: "s") { skipRequested = true }
        }
    }
    th.start()
}

// MARK: - The show

func show(visuals: Bool) {
    let say = { (s: String) in if !visuals { print(s) } }
    live { $0.started = now() }
    if visuals { takeTerminal(); startKeys(); startRenderer() }
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)

    // 1. Intro: what's about to happen, while the voice is prepared (a real loading bar).
    enter(.intro, 1, "LOADING")
    say("a90.com presents NO SPEAKER. Your trackpad doesn't have one. In a moment it's going to talk.")
    let introStart = now()
    let rapLine = "No speaker. No wires. Just a motor and a beat."
    let turnLine = "Your turn. Be gentle."
    let byeLine = "Okay. Back to clicking."
    let greeting = greetingLine()
    let phrases = [greeting, rapLine, turnLine, byeLine]
    let steps = 2 + phrases.count
    func progress(_ done: Int, _ label: String) {
        live { $0.stepDone = done; $0.stepTotal = steps }
    }
    progress(0, "opening MultitouchSupport.framework")
    pause(0.6)
    progress(1, "connecting to the trackpad")
    pause(0.5)
    var voices: [String: [Frame]] = [:]
    for (i, line) in phrases.enumerated() where !stopRequested {
        progress(2 + i, "preparing the voice \(i + 1)/\(phrases.count)")
        voices[line] = render(line)
    }
    progress(steps, "ready")
    pause(max(0.6, 4.0 - (now() - introStart)))
    // The proof is the point: hold here until the speakers are muted (space starts anyway; 15 s at most).
    if visuals {
        let holdUntil = now() + 15
        while speakersMuted() == false && !interrupted() && now() < holdUntil { usleep(100_000) }
        if speakersMuted() == true { live { $0.muted = true }; pause(1.2) }
        skipRequested = false
    }

    // 2. It wakes up: a heartbeat, no words yet.
    if !stopRequested && !jumpToCredits { enter(.heart, 2, "WAKING UP"); pause(0.3); heartbeat() }
    // 3. Its first words: hello, who it is, what it knows (the reveal).
    if !stopRequested && !jumpToCredits { enter(.talk, 3, "FIRST WORDS"); say("“\(greeting)”"); pause(0.4); talk(voices[greeting]!, text: greeting); pause(0.9) }
    // 4. How: the sweep.
    if !stopRequested && !jumpToCredits { enter(.sweep, 4, "SWEEP"); say("sweep 100 Hz → 4 kHz"); pause(0.3); sweep(); pause(0.4) }
    // 5. Melody.
    if !stopRequested && !jumpToCredits { enter(.sing, 5, "MELODY"); say("♪ melody"); pause(0.4); sing(); pause(0.5) }
    // 6. Beat, then the rap over it.
    if !stopRequested && !jumpToCredits {
        enter(.beat, 6, "BEAT"); say("beat · then rap: “\(rapLine)”")
        groove(bars: 4, rapBar: 2, rap: voices[rapLine]!, rapText: rapLine); pause(0.5)
    }
    // 7. Your turn.
    if !stopRequested && !jumpToCredits { enter(.yourTurn, 7, "YOUR TURN"); say("“\(turnLine)”"); pause(0.3); talk(voices[turnLine]!, text: turnLine); pause(0.4) }
    // 8. Touch to play.
    if !stopRequested && !jumpToCredits { enter(.touch, 8, "TOUCH TO PLAY"); say("touch the trackpad: slide for pitch (12 s)"); touchToPlay() }
    // 9. Say anything (only with the screen: it needs typing).
    if !stopRequested && !jumpToCredits && visuals { enter(.say, 9, "SAY ANYTHING"); sayAnything() }
    // 10. Outro.
    if !stopRequested {
        jumpToCredits = false
        inCredits = true
        enter(.outro, 10, "OUTRO")
        talk(voices[byeLine] ?? render(byeLine), text: byeLine)
        live { $0.scene = .outro }
        sparkle()
        if visuals {
            keyPressed = false
            live { $0.waitingForKey = true }
            while !keyPressed && !stopRequested { usleep(20_000) }
        } else {
            pause(1.0)
        }
    }

    let s = snapshot()
    if visuals { stopRenderer(); restoreTerminal() }
    signOff(seconds: Int(now() - s.started), actuations: s.actuations)
}

func signOff(seconds: Int, actuations: Int) {
    // The sign-off: the logo stays in their terminal as a souvenir, with what to run next.
    // Plain bold and dim only, so it reads in any terminal theme.
    let esc = "\u{1B}["
    let vibrations = NumberFormatter.localizedString(from: NSNumber(value: actuations), number: .decimal)
    var me = CommandLine.arguments[0].contains("/") ? CommandLine.arguments[0] : "nospeaker"
    let home = NSHomeDirectory()
    if me.hasPrefix(home + "/") { me = "~" + me.dropFirst(home.count) }
    print("")
    let lockup = logoLockup()
    for (i, line) in lockup.enumerated() { print("  " + (i < asciiLogo.count ? "\(esc)1m" : "\(esc)2m") + line + "\(esc)0m") }
    print("")
    print("  \(esc)1m\(seconds / 60):" + String(format: "%02d", seconds % 60) + "\(esc)0m  ·  \(esc)1m\(vibrations)\(esc)0m vibrations  ·  \(esc)1m0\(esc)0m speakers used")
    print("  more        \(esc)1mx.com/codycollier\(esc)0m")
    print("  play again  \(esc)2m\(me)\(esc)0m")
    print("  say a line  \(esc)2m\(me) \"hello there\"\(esc)0m")
    print("")
}

// MARK: - Main

var args = Array(CommandLine.arguments.dropFirst())
/// The value after `flag` (and removes both), or nil if the flag isn't there. A flag with no value is a mistake.
func option(_ flag: String, example: String) -> String? {
    guard let i = args.firstIndex(of: flag) else { return nil }
    guard i + 1 < args.count, !args[i + 1].hasPrefix("-") else { usageError("\(flag) needs a value, like: \(flag) \(example)") }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}
func flag(_ f: String) -> Bool { if let i = args.firstIndex(of: f) { args.remove(at: i); return true }; return false }

// MARK: - trackfx: tones and morse

/// Safe default loudness for trackfx sounds. Never above 1.
let defaultLevel = 0.4
/// Hard cap on one tone, seconds.
let maxToneSeconds = 2.0

/// A steady tone made of whole-period chunks (~20 ms), with a 5 ms fade in and out so it doesn't click.
func tone(_ f: Double, seconds: Double, level: Double) {
    let seconds = min(seconds, maxToneSeconds)
    let level = min(1, max(0, level))
    let start = mach_absolute_time()
    var t = 0.0
    let fade = min(0.005, seconds / 4)
    while t < seconds && !stopRequested {
        let seg = max(1, (0.02 * f).rounded()) / f
        let left = seconds - t
        let env = min(1, t / max(fade, 0.0001), left / max(fade, 0.0001))
        play([(f, 1)], ms: min(seg, left) * 1000, level: Float(level * max(0.15, env)))
        t += min(seg, left)
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
}

/// A soft bell-like note: quick 4 ms attack, then exponential decay (tau = a third of the length).
func bell(_ f: Double, seconds: Double, level: Double) {
    let seconds = min(seconds, maxToneSeconds)
    let level = min(1, max(0, level))
    let start = mach_absolute_time()
    var t = 0.0
    let tau = seconds / 3
    while t < seconds && !stopRequested {
        let seg = max(1, (0.01 * f).rounded()) / f
        let env = min(1, t / 0.004) * exp(-t / tau)
        play([(f, 1)], ms: min(seg, seconds - t) * 1000, level: Float(level * env))
        t += min(seg, seconds - t)
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
}

/// "hz:ms hz:ms …" played as bell notes one after another (a note with hz 0 is a rest).
func chime(_ notes: [String], level: Double) {
    var total = 0.0
    for n in notes where !stopRequested {
        let p = n.split(separator: ":").map { Double($0) ?? 0 }
        guard p.count == 2, p[1] > 0, total + p[1] <= maxToneSeconds * 1000 else { continue }
        total += p[1]
        if p[0] < 100 { usleep(useconds_t(p[1] * 1000)) } else { bell(min(4000, p[0]), seconds: p[1] / 1000, level: level) }
    }
}

/// A pitch glide from f0 to f1 (exponential curve) with an exponential fade (tau seconds).
func glide(from f0: Double, to f1: Double, seconds: Double, level: Double, tau: Double) {
    let seconds = min(seconds, maxToneSeconds)
    let start = mach_absolute_time()
    var t = 0.0
    while t < seconds && !stopRequested {
        let f = min(4000, max(100, f0 * pow(f1 / f0, t / seconds)))
        let seg = 1 / f
        let env = min(1, t / 0.003) * exp(-t / tau)
        play([(f, 1)], ms: seg * 1000, level: Float(min(1, level * env)))
        t += seg
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
}

/// A water drop: a fast upward "plink" and a smaller, quieter bounce. `up == false` plays it in reverse
/// (gliding down). `base` sets the pitch (800 = middle).
func drop(base: Double, up: Bool, level: Double) {
    let top = base * 3.1
    let (a, b) = up ? (base, top) : (top, base)
    glide(from: a, to: b, seconds: 0.035, level: level, tau: 0.05)
    usleep(70_000)
    glide(from: a * 1.15, to: b * 1.15, seconds: 0.025, level: level * 0.45, tau: 0.03)
}

/// A singing bowl: a soft strike, then a long tone that fades slowly and pulses gently (like two close
/// partials beating). `wobble` is pulses per second.
func bowl(_ f0: Double, to f1: Double? = nil, seconds: Double, level: Double, wobble: Double = 3.5) {
    let seconds = min(seconds, maxToneSeconds)
    let start = mach_absolute_time()
    var t = 0.0
    let tau = seconds / 3.2
    while t < seconds && !stopRequested {
        let f = f0 * pow((f1 ?? f0) / f0, t / seconds)
        let seg = max(1, (0.02 * f).rounded()) / f
        let strike = 1 + 0.6 * exp(-t / 0.04)
        let pulse = 0.78 + 0.22 * cos(2 * Double.pi * wobble * t)
        let env = min(1, t / 0.006) * exp(-t / tau) * pulse * strike
        play([(f, 1)], ms: min(seg, seconds - t) * 1000, level: Float(min(1, level * env)))
        t += min(seg, seconds - t)
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
}

/// Hourly chime: two firm strikes, a short higher bell and a lower one that hums like the focus bowl.
func clockChime(level: Double) {
    bell(392, seconds: 0.32, level: level * 1.15)
    pause(0.05)
    bowl(330, seconds: 1.0, level: level, wobble: 3)
}

/// Low-battery heartbeat: lub-dub twice; `gap` is the rest between beats (shorter = faster = more urgent).
func batteryHeart(gap: Double, level: Double, beats: Int = 2) {
    for i in 0..<beats where !stopRequested {
        thump(level); pause(0.17); thump(level * 0.7)
        if i < beats - 1 { pause(gap) }
    }
}

/// The approved set (picked by ear, one sound at a time). Level is always `defaultLevel` (0.4).
let soundNames = ["usb-in", "usb-out", "bt-in", "jack-in", "out", "sms", "focus", "evening", "hello", "clock",
                  "heart-20", "heart-10", "heart-5", "charge-in", "charge-out", "beep"]
func playSound(_ name: String) -> Bool {
    let l = defaultLevel
    switch name {
    case "usb-in": chime(["392:150", "523:150", "659:360"], level: l)
    case "usb-out": chime(["659:150", "523:150", "392:360"], level: l)
    case "sms": morse("SMS", f: 160, level: l)   // low "vibrate" buzz, like an old phone
    case "bt-in", "jack-in": chime(["392:200", "523:360"], level: l)
    case "out": chime(["523:200", "392:360"], level: l)
    case "focus": horn(["349:110", "349:110", "523:320"], level: l)
    case "beep": horn(["659:130", "0:70", "659:220"], level: l)   // "beep-beep" along with the system alert sound
    case "evening": horn(["523:320", "440:320", "349:850"], level: l, soft: true)
    case "hello": chime(["294:150", "370:150", "440:150", "587:200", "554:150", "659:200", "587:700"], level: l)
    case "clock": clockChime(level: l)
    case "heart-20": batteryHeart(gap: 0.75, level: l)
    case "heart-10": batteryHeart(gap: 0.4, level: l, beats: 3)
    case "heart-5": batteryHeart(gap: 0.22, level: l, beats: 4)
    case "charge-in": chime(["330:80", "370:72", "415:65", "466:58", "523:52", "587:46", "659:260"], level: l)
    case "charge-out": chime(["659:46", "587:52", "523:58", "466:65", "415:72", "370:80", "330:260"], level: l)
    default: return false
    }
    return true
}

/// A rich bell: the note plus its 2nd and 3rd harmonics; the harmonics fade faster than the note, like a real
/// bell. Whole periods of f per chunk keep all three in phase.
func richBell(_ f: Double, seconds: Double, level: Double, bright: Double = 1) {
    let seconds = min(seconds, maxToneSeconds)
    let start = mach_absolute_time()
    var t = 0.0
    let tau = seconds / 3
    while t < seconds && !stopRequested {
        let seg = max(1, (0.01 * f).rounded()) / f
        let attack = min(1, t / 0.003)
        let tones: [(hz: Double, amp: Double)] = [
            (f, 1),
            (min(4000, 2 * f), 0.5 * bright * exp(-t / (tau * 0.4))),
            (min(4000, 3 * f), 0.3 * bright * exp(-t / (tau * 0.2))),
        ]
        play(tones, ms: min(seg, seconds - t) * 1000, level: Float(level * attack * exp(-t / tau)))
        t += min(seg, seconds - t)
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
}

/// A horn note: sustained (not a bell), with 2nd and 3rd harmonics for a brassy tone; 15 ms attack, 40 ms fade.
/// `soft`: slower attack and fade, less brass.
func hornNote(_ f: Double, seconds: Double, level: Double, soft: Bool = false) {
    let seconds = min(seconds, maxToneSeconds)
    let start = mach_absolute_time()
    var t = 0.0
    while t < seconds && !stopRequested {
        let seg = max(1, (0.01 * f).rounded()) / f
        let env = soft ? min(1, t / 0.06, (seconds - t) / 0.15) * (1 - 0.35 * t / seconds)
                       : min(1, t / 0.015, (seconds - t) / 0.04) * (1 - 0.15 * t / seconds)
        let h2 = soft ? 0.28 : 0.55, h3 = soft ? 0.1 : 0.3
        play([(f, 1), (min(4000, 2 * f), h2), (min(4000, 3 * f), h3)], ms: min(seg, seconds - t) * 1000, level: Float(level * max(0, env)))
        t += min(seg, seconds - t)
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
}

/// "hz:ms …" as horn notes with a short breath between them (hz < 100 = rest).
/// `soft`: gentle attack, less brass, and each note a bit quieter than the last (a fading call).
func horn(_ notes: [String], level: Double, soft: Bool = false) {
    for (i, n) in notes.enumerated() where !stopRequested {
        let p = n.split(separator: ":").map { Double($0) ?? 0 }
        guard p.count == 2 else { continue }
        let l = soft ? level * pow(0.85, Double(i)) : level
        if p[0] < 100 { pause(p[1] / 1000) } else { hornNote(p[0], seconds: p[1] / 1000, level: l, soft: soft); pause(soft ? 0.06 : 0.03) }
    }
}

let morseTable: [Character: String] = [
    "A": ".-", "B": "-...", "C": "-.-.", "D": "-..", "E": ".", "F": "..-.", "G": "--.", "H": "....", "I": "..",
    "J": ".---", "K": "-.-", "L": ".-..", "M": "--", "N": "-.", "O": "---", "P": ".--.", "Q": "--.-", "R": ".-.",
    "S": "...", "T": "-", "U": "..-", "V": "...-", "W": ".--", "X": "-..-", "Y": "-.--", "Z": "--..",
    "0": "-----", "1": ".----", "2": "..---", "3": "...--", "4": "....-", "5": ".....", "6": "-....", "7": "--...",
    "8": "---..", "9": "----.",
]
/// Morse timing (seconds): dot, dash, gap inside a letter, gap between letters.
var morseDot = 0.060, morseDash = 0.180, morseGap = 0.060, morseLetterGap = 0.180

/// Plays up to 4 letters/digits as morse at `f` Hz.
func morse(_ text: String, f: Double, level: Double) {
    let letters = Array(text.uppercased().filter { morseTable[$0] != nil }.prefix(4))
    for (i, ch) in letters.enumerated() where !stopRequested {
        if i > 0 { usleep(useconds_t(morseLetterGap * 1e6)) }
        for (j, el) in morseTable[ch]!.enumerated() where !stopRequested {
            if j > 0 { usleep(useconds_t(morseGap * 1e6)) }
            tone(f, seconds: el == "." ? morseDot : morseDash, level: level)
        }
    }
}

func trackfxHelp() -> Never {
    print("""
    trackfx — system sounds through the trackpad (fork of nospeaker by Cody Collier, a90.com)

      trackfx play <name>                  play a sound through the daemon (with all safeguards):
                                           \(soundNames.joined(separator: " "))
      trackfx test <name>                  play it right now, directly (for listening; no safeguards)
      trackfx daemon                       run in the background: queue, limits, log
      trackfx health                       look for haptic driver errors in the last 7 days
      trackfx disks                        show connected drives and which ones count as USB
      trackfx off | on | status            switch sounds off/on, show today's budget and last events

      trackfx tone <hz> <ms> [level]       one steady tone (100–4000 Hz, up to 2000 ms, level 0–1, default 0.4)
      trackfx morse <TEXT> [hz] [level]    up to 4 letters in morse (default 700 Hz, level 0.4)
      trackfx chime <hz:ms> … [level]      bell notes in a row (0:ms = rest), up to 2 s total
      trackfx drop [base] [up|down] [level] a water drop (base 800 = middle pitch)
      trackfx bowl [hz] [ms] [level] [to]  a singing-bowl strike (default 392 Hz, 2000 ms; [to] = slide)
      trackfx glide <from> <to> <ms> [level]  a fading pitch slide
      trackfx clock [level]                hourly chime: two strikes
      trackfx heart [20|10|5] [level]      low-battery heartbeat, faster as the battery drops
      trackfx sweep                        nospeaker's rising test tone
    """)
    exit(0)
}

func number(_ s: String?, _ name: String, _ range: ClosedRange<Double>) -> Double? {
    guard let s else { return nil }
    guard let v = Double(s.replacingOccurrences(of: ",", with: ".")), range.contains(v) else {
        fail("\(name) must be a number from \(range.lowerBound) to \(range.upperBound), got \"\(s)\".", headline: "trackfx didn't understand that.", code: 64)
    }
    return v
}

// MARK: - trackfx: daemon, safeguards, log

let fxHome = NSHomeDirectory()
let fxDir = fxHome + "/Library/Application Support/trackfx"
let fxStatePath = fxDir + "/state.json"
let fxOffPath = fxDir + "/off"
let fxPidPath = fxDir + "/daemon.pid"
let fxLogPath = fxHome + "/Library/Logs/trackfx.log"
let fxPlayNote = Notification.Name("local.trackfx.play")

/// Safeguards.
/// A generous safety net, not a daily rationing: a normal day uses ~1–1.5 min. It stops runaway loops (a device
/// reconnecting every second) from running the motor for long. Context: os6/nospeaker#15, a MacBook Air lost its
/// haptics after minutes of full-strength sound.
let dailyBudgetSeconds = 180.0
/// Only collapses duplicate signals of one event (AirPods/mouse send 2–3 within a second).
let dedupeSeconds = 2.0
let maxPerMinute = 10
let maxQueued = 3
let quietFrom = 23, quietUntil = 8
let focusSettleSeconds = 1.5
/// Focus sounds: if modes change in a burst, only the last one plays.
let focusGroup: Set<String> = ["focus", "evening"]
/// Rough length of each sound, seconds (to check the budget before playing).
let soundLength: [String: Double] = [
    "usb-in": 0.7, "usb-out": 0.7, "sms": 1.4, "bt-in": 0.6, "jack-in": 0.6, "out": 0.6, "focus": 0.65, "evening": 1.7,
    "hello": 1.7, "clock": 1.4, "heart-20": 1.5, "heart-10": 1.6, "heart-5": 1.7, "charge-in": 0.7, "charge-out": 0.7,
]

struct FxEvent: Codable { var name: String; var at: Date; var result: String }
struct FxState: Codable { var day = ""; var used = 0.0; var recent: [FxEvent] = [] }

let dayFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f }()
let logFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()

func fxLog(_ line: String) {
    let text = logFormatter.string(from: Date()) + "  " + line + "\n"
    if let h = FileHandle(forWritingAtPath: fxLogPath) { h.seekToEndOfFile(); h.write(text.data(using: .utf8)!); h.closeFile() }
    else { FileManager.default.createFile(atPath: fxLogPath, contents: text.data(using: .utf8)) }
}
func loadState() -> FxState {
    guard let d = FileManager.default.contents(atPath: fxStatePath) else { return FxState() }
    let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
    return (try? dec.decode(FxState.self, from: d)) ?? FxState()
}
func saveState(_ st: FxState) {
    let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = .prettyPrinted
    if let d = try? enc.encode(st) { try? d.write(to: URL(fileURLWithPath: fxStatePath), options: .atomic) }
}
func isOff() -> Bool { FileManager.default.fileExists(atPath: fxOffPath) }
func isNight(_ d: Date = Date()) -> Bool { let h = Calendar.current.component(.hour, from: d); return h >= quietFrom || h < quietUntil }
func daemonPid() -> pid_t? {
    guard let s = try? String(contentsOfFile: fxPidPath, encoding: .utf8), let p = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)),
          p > 0, kill(p, 0) == 0 else { return nil }
    return p
}

/// Opens the built-in trackpad's motor without exiting on failure (the daemon must survive).
func openMotorQuiet() -> CFTypeRef? {
    guard let createList, let getID, let actuatorCreate, let actuatorOpen, actuationCreate != nil, actuationPlay != nil,
          let list = createList()?.takeRetainedValue() else { return nil }
    deviceList = list
    var ids: [(UInt64, Bool)] = []
    for i in 0..<CFArrayGetCount(list) {
        guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
        let dev = UnsafeMutableRawPointer(mutating: raw)
        var id: UInt64 = 0
        if getID(dev, &id) == 0 { ids.append((id, isBuiltIn?(dev) ?? false)) }
    }
    for (id, _) in ids.sorted(by: { $0.1 && !$1.1 }) {
        if let ref = actuatorCreate(id)?.takeRetainedValue(), actuatorOpen(ref) == 0 { return ref }
    }
    return nil
}

/// The daemon's brain. Everything here runs on the main thread; the motor plays on `player`, one sound at a time.
final class FxDaemon {
    var st = loadState()
    var lastByKey: [String: Date] = [:]
    /// Per-key de-duplication window, when it isn't the default 30 s (battery: 10 min).
    var windowByKey: [String: Double] = [:]
    var playTimes: [Date] = []
    var queued = 0
    var focusSeq = 0
    var focusPending: String?
    let player = DispatchQueue(label: "trackfx.player", qos: .userInteractive)

    func rollDay() {
        let today = dayFormatter.string(from: Date())
        if st.day != today { st.day = today; st.used = 0; saveState(st) }
    }
    func note(_ name: String, _ result: String) {
        st.recent.append(FxEvent(name: name, at: Date(), result: result))
        if st.recent.count > 50 { st.recent.removeFirst(st.recent.count - 50) }
        saveState(st)
        fxLog("\(name): \(result)")
    }
    /// Why `name` may not play now, or nil if it may.
    func refusal(_ name: String, key: String) -> String? {
        rollDay()
        let t = Date()
        if isOff() { return "skipped (trackfx is off)" }
        let exempt = false
        if !exempt && isNight(t) { return "skipped (night quiet \(quietFrom):00–\(String(format: "%02d", quietUntil)):00)" }
        if !exempt && dailyBudgetSeconds.isFinite && st.used + (soundLength[name] ?? 2) > dailyBudgetSeconds {
            return "skipped (daily budget used: \(String(format: "%.1f", st.used)) of \(Int(dailyBudgetSeconds)) s)"
        }
        if let last = lastByKey[key], t.timeIntervalSince(last) < (windowByKey[key] ?? dedupeSeconds) { return "skipped (same event \(Int(t.timeIntervalSince(last))) s ago)" }
        playTimes.removeAll { t.timeIntervalSince($0) > 60 }
        if !exempt && playTimes.count >= maxPerMinute { return "skipped (more than \(maxPerMinute) sounds this minute)" }
        if queued >= maxQueued { return "skipped (queue full)" }
        return nil
    }
    /// An event asks for a sound. `key` identifies the event for de-duplication (defaults to the sound name).
    func request(_ name: String, key: String? = nil, window: Double? = nil) {
        if let key, let window { windowByKey[key] = window }
        guard soundNames.contains(name) else { fxLog("unknown sound \"\(name)\" ignored"); return }
        if focusGroup.contains(name) {
            // A burst of focus changes (mode A off + mode B on) plays once; turning the evening mode on wins.
            focusSeq += 1
            let seq = focusSeq
            if focusPending != "evening" { focusPending = name }
            DispatchQueue.main.asyncAfter(deadline: .now() + focusSettleSeconds) { [self] in
                guard seq == focusSeq, let pick = focusPending else { return }
                focusPending = nil
                admit(pick, key: "focus:" + pick)
            }
            return
        }
        admit(name, key: key ?? name)
    }
    func admit(_ name: String, key: String) {
        if let why = refusal(name, key: key) { note(name, why); return }
        let t = Date()
        lastByKey[key] = t
        playTimes.append(t)
        queued += 1
        player.async { [self] in
            var seconds = 0.0
            var ok = false
            if let m = openMotorQuiet() {
                motor = m
                motorPointer = Unmanaged.passUnretained(m as AnyObject).toOpaque()
                let start = now()
                ok = playSound(name)
                seconds = now() - start
                usleep(80_000)
                _ = actuatorClose?(m)
                motorPointer = nil; motor = nil
            }
            DispatchQueue.main.async { [self] in
                queued -= 1
                rollDay()
                st.used += seconds
                note(name, ok ? "played \(String(format: "%.2f", seconds)) s (today \(String(format: "%.1f", st.used)) s)" : "failed: trackpad motor didn't open")
            }
        }
    }
}

// MARK: - trackfx: disks

struct DiskInfo { var path: String; var volume: String; var model: String; var bus: String; var solidState: Bool?; var kind: String? }

/// What `diskutil` says about the volume mounted at `path`; kind is "usb", or nil if it isn't a plugged-in drive.
func diskInfo(_ path: String) -> DiskInfo? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
    p.arguments = ["info", "-plist", path]
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
    var info = DiskInfo(path: path, volume: d["VolumeName"] as? String ?? "", model: (d["MediaName"] as? String ?? "").trimmingCharacters(in: .whitespaces),
                        bus: d["BusProtocol"] as? String ?? "", solidState: d["SolidState"] as? Bool, kind: nil)
    let internalDisk = d["Internal"] as? Bool ?? true
    let image = info.bus == "Disk Image" || (d["VirtualOrPhysical"] as? String) == "Virtual" && info.bus.isEmpty
    guard path.hasPrefix("/Volumes/") else { return info }
    if image { info.kind = "image" }            // a mounted .dmg / disk image: same sounds as a drive
    else if !internalDisk { info.kind = "usb" } // every plugged-in drive (HDD or flash) sounds the same
    return info
}

/// Watches mounts: a plugged-in drive (HDD or flash) or a disk image plays usb-in, its removal plays usb-out.
final class DiskWatch {
    var known: [String: String] = [:]   // mount path → kind
    let work = DispatchQueue(label: "trackfx.disks")
    init(_ d: FxDaemon) {
        for url in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? [] {
            if let k = diskInfo(url.path)?.kind { known[url.path] = k }
        }
        if !known.isEmpty { fxLog("disks already connected: " + known.map { "\($0.key) (\($0.value))" }.joined(separator: ", ")) }
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [self] n in
            guard let url = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            work.async { [self] in
                let info = diskInfo(url.path)
                DispatchQueue.main.async { [self] in
                    guard let info, let kind = info.kind else { return }
                    known[url.path] = kind
                    fxLog("mounted \(url.path) — model \"\(info.model)\", bus \(info.bus), solid state \(info.solidState.map { $0 ? "yes" : "no" } ?? "?") → \(kind)")
                    d.request("usb-in", key: "usb-in")
                }
            }
        }
        nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [self] n in
            guard let url = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL, let kind = known.removeValue(forKey: url.path) else { return }
            fxLog("unmounted \(url.path) (\(kind))")
            d.request("usb-out", key: "usb-out")
        }
    }
}
var diskWatch: DiskWatch?

func printDisks() {
    for url in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? [] {
        guard let i = diskInfo(url.path), url.path.hasPrefix("/Volumes/") || url.path == "/" else { continue }
        print("  \(i.path)  volume \"\(i.volume)\"  model \"\(i.model)\"  bus \(i.bus)  solid state \(i.solidState.map { $0 ? "yes" : "no" } ?? "?")  → \(i.kind ?? "ignored")")
    }
}

// MARK: - trackfx: Bluetooth

/// Device names that never make a sound (one per line, exact name as in Bluetooth settings).
let fxBtIgnorePath = fxDir + "/bt-ignore.txt"
func btIgnored() -> Set<String> {
    Set(((try? String(contentsOfFile: fxBtIgnorePath, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") })
}

/// Bluetooth connect → bt-in, disconnect → out. Devices already connected when the daemon starts stay silent.
final class BTWatch: NSObject {
    let d: FxDaemon
    var connectNote: IOBluetoothUserNotification?
    var disconnectNotes: [String: IOBluetoothUserNotification] = [:]
    let started = Date()
    init(_ d: FxDaemon) {
        self.d = d
        super.init()
        connectNote = IOBluetoothDevice.register(forConnectNotifications: self, selector: #selector(connected(_:device:)))
        if connectNote == nil { fxLog("bluetooth: couldn't watch connections (permission?)") }
    }
    @objc func connected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        let name = device.name ?? "unknown device"
        let id = device.addressString ?? name
        if disconnectNotes[id] == nil {
            disconnectNotes[id] = device.register(forDisconnectNotification: self, selector: #selector(disconnected(_:device:)))
        }
        // Nameless connections are background system links (one shows up every 15 minutes), never headphones.
        guard let realName = device.name, !realName.isEmpty else { return }
        if Date().timeIntervalSince(started) < 5 { fxLog("bluetooth: already connected: \(name)"); return }
        if btIgnored().contains(name) { fxLog("bluetooth: \(name) connected (ignored)"); return }
        fxLog("bluetooth: \(name) connected")
        d.request("bt-in", key: "bt-in", window: 5)
    }
    @objc func disconnected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        let name = device.name ?? "unknown device"
        let id = device.addressString ?? name
        disconnectNotes.removeValue(forKey: id)?.unregister()
        guard let realName = device.name, !realName.isEmpty else { return }
        if btIgnored().contains(name) { fxLog("bluetooth: \(name) disconnected (ignored)"); return }
        fxLog("bluetooth: \(name) disconnected")
        d.request("out", key: "bt-out", window: 5)
    }
}
var btWatch: BTWatch?

/// Bluetooth Low Energy mice and keyboards (e.g. a Logitech MX Master) never send IOBluetooth's disconnect
/// notification, so this also watches their input-device entries in the I/O registry disappearing.
/// Uses plain IOKit service notifications: no Input Monitoring permission needed.
final class BLEInputWatch {
    let d: FxDaemon
    let port: IONotificationPortRef
    var names: [UInt64: String] = [:]   // registry entry ID → product name
    var iters: [io_iterator_t] = []
    var lastOut: [String: Date] = [:]
    init(_ d: FxDaemon) {
        self.d = d
        port = IONotificationPortCreate(kIOMainPortDefault)
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .defaultMode)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        for transport in ["Bluetooth Low Energy", "Bluetooth"] {
            for (kind, cb) in [(kIOFirstMatchNotification, BLEInputWatch.onMatch), (kIOTerminatedNotification, BLEInputWatch.onGone)] {
                let match = IOServiceMatching("IOHIDDevice") as NSMutableDictionary
                match[kIOPropertyMatchKey] = ["Transport": transport]
                var it: io_iterator_t = 0
                guard IOServiceAddMatchingNotification(port, kind, match, cb, ctx, &it) == KERN_SUCCESS else { continue }
                iters.append(it)
                // draining arms the notification; first-match also records devices that are already connected
                kind == kIOFirstMatchNotification ? record(it) : drain(it)
            }
        }
    }
    static let onMatch: IOServiceMatchingCallback = { ctx, it in
        Unmanaged<BLEInputWatch>.fromOpaque(ctx!).takeUnretainedValue().record(it)
    }
    static let onGone: IOServiceMatchingCallback = { ctx, it in
        Unmanaged<BLEInputWatch>.fromOpaque(ctx!).takeUnretainedValue().gone(it)
    }
    func entryID(_ s: io_object_t) -> UInt64 { var id: UInt64 = 0; IORegistryEntryGetRegistryEntryID(s, &id); return id }
    func product(_ s: io_object_t) -> String? {
        IORegistryEntryCreateCFProperty(s, "Product" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
    }
    func record(_ it: io_iterator_t) {
        while case let s = IOIteratorNext(it), s != 0 {
            if let n = product(s), !n.isEmpty { names[entryID(s)] = n }
            IOObjectRelease(s)
        }
    }
    func drain(_ it: io_iterator_t) { while case let s = IOIteratorNext(it), s != 0 { IOObjectRelease(s) } }
    func gone(_ it: io_iterator_t) {
        while case let s = IOIteratorNext(it), s != 0 {
            let name = names.removeValue(forKey: entryID(s)) ?? product(s)
            IOObjectRelease(s)
            guard let name, !name.isEmpty else { continue }
            // one device has several input entries; log it once
            if let t = lastOut[name], Date().timeIntervalSince(t) < 5 { continue }
            lastOut[name] = Date()
            if btIgnored().contains(name) { fxLog("bluetooth: \(name) disconnected (ignored)"); continue }
            fxLog("bluetooth: \(name) disconnected (input device gone)")
            d.request("out", key: "bt-out", window: 5)
        }
    }
}
var bleInputWatch: BLEInputWatch?

// MARK: - trackfx: wired headphones (3.5 mm jack)

/// True if a built-in output device reports the headphone data source ('hdpn'). On Apple Silicon a plugged-in
/// jack shows up as its own built-in device ("External Headphones").
func headphonesPlugged() -> Bool {
    func get<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ v: inout T) -> Bool {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr
    }
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return false }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return false }
    let hdpn: UInt32 = 0x6864706E, builtin: UInt32 = 0x626C746E   // 'hdpn', 'bltn'
    for id in ids {
        var transport: UInt32 = 0, src: UInt32 = 0
        if get(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, &transport), transport == builtin,
           get(id, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput, &src), src == hdpn { return true }
    }
    return false
}

/// Jack in → jack-in, jack out → out. A change counts only if it holds for 0.5 s (debounce).
final class JackWatch {
    var plugged = headphonesPlugged()
    var seq = 0
    init(_ d: FxDaemon) {
        fxLog("jack: headphones \(plugged ? "plugged in" : "not plugged in") at start")
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, .main) { [self] _, _ in
            seq += 1
            let mine = seq
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                guard mine == seq else { return }
                let now = headphonesPlugged()
                guard now != plugged else { return }
                plugged = now
                fxLog("jack: headphones \(now ? "plugged in" : "unplugged")")
                d.request(now ? "jack-in" : "out", key: now ? "jack-in" : "jack-out")
            }
        }
    }
}
var jackWatch: JackWatch?

// MARK: - trackfx: power (charger and battery)

/// (on AC power, battery percent) from IOPowerSources.
func powerState() -> (ac: Bool, percent: Int?) {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return (true, nil) }
    let ac = (IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?) == kIOPMACPowerKey
    var percent: Int?
    if let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
                  let cur = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            percent = Int((Double(cur) * 100 / Double(max)).rounded())
        }
    }
    return (ac, percent)
}

/// Charger plugged → charge-in, unplugged → charge-out (must hold 1 s). On battery, dropping to 20 / 10 / 5 %
/// plays the heartbeat for that level, at most once per 10 minutes.
final class PowerWatch {
    let d: FxDaemon
    var ac: Bool
    var percent: Int?
    var seq = 0
    var source: CFRunLoopSource?
    init(_ d: FxDaemon) {
        self.d = d
        (ac, percent) = powerState()
        fxLog("power: \(ac ? "charger" : "battery")\(percent.map { ", \($0) %" } ?? "") at start")
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        source = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            Unmanaged<PowerWatch>.fromOpaque(ctx).takeUnretainedValue().changed()
        }, ctx)?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode) }
    }
    func changed() {
        let (nowAC, nowPct) = powerState()
        if let p = nowPct, let old = percent, !nowAC {
            for level in [5, 10, 20] where p <= level && old > level {
                fxLog("power: battery down to \(p) %")
                d.request("heart-\(level)", key: "battery", window: 600)
                break
            }
        }
        percent = nowPct
        guard nowAC != ac else { return }
        seq += 1
        let mine = seq
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
            guard mine == seq else { return }
            let confirmed = powerState().ac
            guard confirmed != ac else { return }
            ac = confirmed
            fxLog("power: charger \(confirmed ? "plugged in" : "unplugged")")
            d.request(confirmed ? "charge-in" : "charge-out")
        }
    }
}
var powerWatch: PowerWatch?

// MARK: - trackfx: greeting and hourly clock

/// Seconds since the Mac booted.
func uptimeSeconds() -> Double {
    var tv = timeval(); var size = MemoryLayout<timeval>.size
    guard sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0 else { return .infinity }
    return Date().timeIntervalSince1970 - Double(tv.tv_sec)
}

/// "hello" on every screen unlock, and once at login right after the Mac starts.
/// The hourly "clock" on the hour (night quiet keeps it silent 23:00–08:00).
final class TimeWatch {
    let d: FxDaemon
    var hourTimer: Timer?
    init(_ d: FxDaemon) {
        self.d = d
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in
            fxLog("screen unlocked")
            d.request("hello")
        }
        if uptimeSeconds() < 300 { fxLog("login after start-up"); d.request("hello") }
        scheduleHour()
        // After sleep the timer may be late or early: re-aim it on every wake.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [self] _ in
            scheduleHour()
        }
    }
    func scheduleHour() {
        hourTimer?.invalidate()
        let cal = Calendar.current
        let next = cal.nextDate(after: Date(), matching: DateComponents(minute: 0, second: 0), matchingPolicy: .nextTime) ?? Date().addingTimeInterval(3600)
        let t = Timer(fire: next, interval: 0, repeats: false) { [self] _ in
            // Only chime if it's really the top of the hour (not a timer that fired late after sleep).
            let m = cal.component(.minute, from: Date()), sec = cal.component(.second, from: Date())
            if m == 0 && sec < 30 { d.request("clock", key: "clock", window: 600) }
            else { fxLog("clock: skipped (timer fired late, \(m):\(String(format: "%02d", sec)))") }
            scheduleHour()
        }
        t.tolerance = 0
        RunLoop.main.add(t, forMode: .common)
        hourTimer = t
    }
}
var timeWatch: TimeWatch?

// MARK: - trackfx: motor health

/// Haptic-driver errors in the system log (the warning sign from os6/nospeaker#15). Returns the count, or nil if
/// the log couldn't be read. Slow (reads a day of log), so never call it on the main thread.
func actuatorErrors(hours: Int) -> Int? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
    p.arguments = ["show", "--last", "\(hours)h", "--style", "compact",
                   "--predicate", "process == \"kernel\" AND eventMessage CONTAINS \"AppleActuator\" AND eventMessage CONTAINS \"Error\""]
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return nil }
    return text.split(separator: "\n").filter { $0.contains("AppleActuator") && $0.contains("Error") }.count
}

let fxHealthPath = fxDir + "/health.txt"
func loadHealth() -> String? { (try? String(contentsOfFile: fxHealthPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) }

/// Once a day: look for haptic-driver errors. If there are any, switch trackfx off and say so.
final class HealthWatch {
    let work = DispatchQueue(label: "trackfx.health", qos: .utility)
    var timer: Timer?
    init() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 300) { [self] in check() }
        let t = Timer(timeInterval: 24 * 3600, repeats: true) { [self] _ in check() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
    func check() {
        work.async {
            let n = actuatorErrors(hours: 24)
            let stamp = logFormatter.string(from: Date())
            let line: String
            switch n {
            case nil: line = "\(stamp): couldn't read the system log"
            case 0?: line = "\(stamp): ok, no haptic driver errors in the last 24 h"
            case let k?:
                line = "\(stamp): \(k) haptic driver errors in the last 24 h — trackfx switched itself OFF"
                FileManager.default.createFile(atPath: fxOffPath, contents: nil)
                let note = Process()
                note.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                note.arguments = ["-e", "display notification \"Haptic driver errors found. trackfx turned itself off. Check: trackfx health\" with title \"trackfx\""]
                try? note.run()
            }
            try? line.write(toFile: fxHealthPath, atomically: true, encoding: .utf8)
            fxLog("health: " + line.dropFirst(stamp.count + 2))
        }
    }
}
var healthWatch: HealthWatch?

/// Plays "beep" whenever macOS plays the alert sound. There's no public event for it, so this follows
/// systemsoundserverd's log: every alert request is logged as "ssid 4096" (the user's preferred alert sound).
final class BeepWatch {
    let d: FxDaemon
    var proc: Process?
    var buffer = Data()
    init(_ d: FxDaemon) { self.d = d; start() }
    func start() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        p.arguments = ["stream", "--style", "compact", "--level", "info",
                       "--predicate", "process == \"systemsoundserverd\" AND eventMessage CONTAINS \"ssid 4096,\""]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            DispatchQueue.main.async { self?.feed(chunk) }
        }
        p.terminationHandler = { [weak self] _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { if !stopRequested { fxLog("alert watch restarted"); self?.start() } }
        }
        do { try p.run(); proc = p } catch { fxLog("alert watch: couldn't start log stream") }
    }
    func feed(_ chunk: Data) {
        buffer.append(chunk)
        while let nl = buffer.firstIndex(of: 10) {
            let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...nl)
            // skip log's own header line, which repeats the filter text
            guard line.contains("systemsoundserverd["), line.contains("ssid 4096,") else { continue }
            let who = line.range(of: #"clientPID \d+\(([^)]*)\)"#, options: .regularExpression).map { String(line[$0]) } ?? ""
            fxLog("system alert sound " + who)
            d.request("beep", key: "beep")
        }
    }
}
var beepWatch: BeepWatch?

func runDaemon() -> Never {
    try? FileManager.default.createDirectory(atPath: fxDir, withIntermediateDirectories: true)
    if let p = daemonPid(), p != getpid() { fail("trackfx daemon is already running (pid \(p)).", headline: "trackfx: already running.", code: 0) }
    try? "\(getpid())".write(toFile: fxPidPath, atomically: true, encoding: .utf8)
    let d = FxDaemon()
    d.rollDay()
    fxLog("daemon started (pid \(getpid()))")
    DistributedNotificationCenter.default().addObserver(forName: fxPlayNote, object: nil, queue: .main) { n in
        if let name = n.object as? String { d.request(name, key: "cli:" + name) }
    }
    for sig in [SIGTERM, SIGINT] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler {
            stopRequested = true
            beepWatch?.proc?.terminate()
            fxLog("daemon stopped")
            try? FileManager.default.removeItem(atPath: fxPidPath)
            exit(0)
        }
        src.resume()
        fxSignalSources.append(src)
    }
    daemon = d
    diskWatch = DiskWatch(d)
    btWatch = BTWatch(d)
    bleInputWatch = BLEInputWatch(d)
    jackWatch = JackWatch(d)
    powerWatch = PowerWatch(d)
    timeWatch = TimeWatch(d)
    healthWatch = HealthWatch()
    beepWatch = BeepWatch(d)
    RunLoop.main.run()
    exit(0)
}
var fxSignalSources: [DispatchSourceSignal] = []
var daemon: FxDaemon?

func printStatus() {
    let st = loadState()
    let today = dayFormatter.string(from: Date())
    let used = st.day == today ? st.used : 0
    print("trackfx is \(isOff() ? "OFF" : "on")" + (daemonPid().map { ", daemon running (pid \($0))" } ?? ", daemon NOT running"))
    print("today: \(String(format: "%.1f", used)) of \(Int(dailyBudgetSeconds)) s of motor time used")
    print("motor health: " + (loadHealth() ?? "not checked yet"))
    print("night quiet \(quietFrom):00–\(String(format: "%02d", quietUntil)):00" + (isNight() ? " (now)" : ""))
    let recent = st.recent.suffix(10)
    if !recent.isEmpty {
        print("last events:")
        let f = DateFormatter(); f.dateFormat = "dd.MM HH:mm:ss"
        for e in recent { print("  \(f.string(from: e.at))  \(e.name): \(e.result)") }
    }
}

/// Commands that don't touch the motor.
if CommandLine.arguments.count > 1, ["daemon", "off", "on", "status", "play", "disks", "health"].contains(CommandLine.arguments[1]) {
    try? FileManager.default.createDirectory(atPath: fxDir, withIntermediateDirectories: true)
    let a = Array(CommandLine.arguments.dropFirst(2))
    switch CommandLine.arguments[1] {
    case "daemon": runDaemon()
    case "off":
        FileManager.default.createFile(atPath: fxOffPath, contents: nil); fxLog("turned off"); print("trackfx is off: no sounds until `trackfx on`.")
    case "on":
        try? FileManager.default.removeItem(atPath: fxOffPath); fxLog("turned on"); print("trackfx is on.")
    case "status": printStatus()
    case "disks": printDisks()
    case "health":
        print("reading the system log for haptic driver errors (last 7 days, takes a minute)…")
        if let n = actuatorErrors(hours: 24 * 7) {
            print(n == 0 ? "ok: no haptic driver errors in the last 7 days." : "WARNING: \(n) haptic driver errors in the last 7 days. Run `trackfx off` and stop using sound on this trackpad.")
        } else { print("couldn't read the system log.") }
    default:
        guard let name = a.first, soundNames.contains(name) else {
            fail("Name one of: " + soundNames.joined(separator: ", "), headline: "trackfx: which sound?", code: 64)
        }
        guard daemonPid() != nil else {
            fail("The daemon isn't running, so there's nothing to play it (and no safeguards).\nStart it with: trackfx daemon   ·   to just listen once: trackfx test \(name)", headline: "trackfx: daemon not running.")
        }
        DistributedNotificationCenter.default().postNotificationName(fxPlayNote, object: name, userInfo: nil, deliverImmediately: true)
    }
    exit(0)
}

/// Subcommands. Anything else falls through to nospeaker's own options.
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "test",
   CommandLine.arguments.count < 3 || !soundNames.contains(CommandLine.arguments[2]) {
    fail("Name one of: " + soundNames.joined(separator: ", "), headline: "trackfx: which sound?", code: 64)
}
if let cmd = CommandLine.arguments.dropFirst().first, ["tone", "morse", "chime", "drop", "bowl", "glide", "clock", "heart", "test", "rbell", "horn", "shorn", "sweep", "help"].contains(cmd) {
    let a = Array(CommandLine.arguments.dropFirst(2))
    if cmd == "help" { trackfxHelp() }
    signal(SIGINT) { _ in stopRequested = true }
    signal(SIGTERM) { _ in stopRequested = true }
    motor = openMotor()
    motorPointer = Unmanaged.passUnretained(motor! as AnyObject).toOpaque()
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    switch cmd {
    case "tone":
        guard a.count >= 2 else { trackfxHelp() }
        let f = number(a[0], "hz", 100...4000)!, ms = number(a[1], "ms", 1...2000)!
        let level = number(a.count > 2 ? a[2] : nil, "level", 0...1) ?? defaultLevel
        tone(f, seconds: ms / 1000, level: level)
    case "morse":
        guard let text = a.first else { trackfxHelp() }
        let f = number(a.count > 1 ? a[1] : nil, "hz", 100...4000) ?? 700
        let level = number(a.count > 2 ? a[2] : nil, "level", 0...1) ?? defaultLevel
        morse(text, f: f, level: level)
    case "chime":
        var notes = a
        var level = defaultLevel
        if let last = notes.last, !last.contains(":") { level = number(last, "level", 0...1)!; notes.removeLast() }
        chime(notes, level: level)
    case "drop":
        let base = number(a.first, "base hz", 100...1300) ?? 800
        let up = !(a.count > 1 && a[1] == "down")
        let level = number(a.count > 2 ? a[2] : nil, "level", 0...1) ?? defaultLevel
        drop(base: base, up: up, level: level)
    case "bowl":
        let f = number(a.first, "hz", 100...4000) ?? 392
        let ms = number(a.count > 1 ? a[1] : nil, "ms", 100...2000) ?? 2000
        let level = number(a.count > 2 ? a[2] : nil, "level", 0...1) ?? defaultLevel
        let to = number(a.count > 3 ? a[3] : nil, "to hz", 100...4000)
        bowl(f, to: to, seconds: ms / 1000, level: level)
    case "glide":
        guard a.count >= 3 else { trackfxHelp() }
        let f0 = number(a[0], "from hz", 100...4000)!, f1 = number(a[1], "to hz", 100...4000)!
        let ms = number(a[2], "ms", 10...2000)!
        let level = number(a.count > 3 ? a[3] : nil, "level", 0...1) ?? defaultLevel
        glide(from: f0, to: f1, seconds: ms / 1000, level: level, tau: ms / 1000 / 2.2)
    case "clock":
        let level = number(a.first, "level", 0...1) ?? defaultLevel
        clockChime(level: level)
    case "heart":
        let pct = Int(number(a.first, "battery %", 1...20) ?? 20)
        let level = number(a.count > 1 ? a[1] : nil, "level", 0...1) ?? defaultLevel
        if pct <= 5 { batteryHeart(gap: 0.22, level: level, beats: 4) }
        else if pct <= 10 { batteryHeart(gap: 0.4, level: level, beats: 3) }
        else { batteryHeart(gap: 0.75, level: level) }
    case "horn", "shorn":
        var notes = a; var level = defaultLevel
        if let last = notes.last, !last.contains(":") { level = number(last, "level", 0...1)!; notes.removeLast() }
        horn(notes, level: level, soft: cmd == "shorn")
    case "rbell":
        // rbell hz:ms [hz:ms …] [level]  — rich bell notes in a row
        var notes = a; var level = defaultLevel
        if let last = notes.last, !last.contains(":") { level = number(last, "level", 0...1)!; notes.removeLast() }
        for n in notes where !stopRequested {
            let p = n.split(separator: ":").map { Double($0) ?? 0 }
            if p.count == 2, p[0] >= 100 { richBell(p[0], seconds: p[1] / 1000, level: level) } else if p.count == 2 { pause(p[1] / 1000) }
        }
    case "test":
        _ = playSound(a[0])
    default:
        sweep(seconds: 5)
    }
    usleep(120_000)
    _ = actuatorClose?(motor!)
    exit(0)
}

if flag("--help") || flag("-h") {
    print("""
    NO SPEAKER · a90.com presents
    Your MacBook's trackpad has no speaker. This makes it talk anyway, through its haptic motor.

      nospeaker                         the show (space skips a part, q goes to the end)
      nospeaker "any words"             just say something
      nospeaker --sweep                 a rising tone, 100 Hz to 4 kHz
      --voice Daniel                    any voice from `say -v '?'`
      --dark                            white on black instead of black on white
      --plain                           no visuals
      --external                        play through an external Magic Trackpad

    Mute your Mac: it still talks. Put it on a table, and keep your hands off the trackpad until it asks.
    a90.com · x.com/codycollier
    """)
    exit(0)
}

voiceName = option("--voice", example: "Daniel")
if let v = voiceName, !voiceExists(v) {
    fail("There's no voice called \"\(v)\" on this Mac.\nList the voices you have with: say -v '?'", headline: "nospeaker can't use that voice.", code: 64)
}
applyTheme(light: !flag("--dark"))
let plain = flag("--plain")
let wantsSweep = flag("--sweep")
preferExternal = flag("--external")
if let unknown = args.first(where: { $0.hasPrefix("-") }) { usageError("\"\(unknown)\" isn't an option.") }

signal(SIGINT) { _ in requestEnd() }
signal(SIGTERM) { _ in stopRequested = true }
atexit { restoreTerminal() }

motor = openMotor()
motorPointer = Unmanaged.passUnretained(motor! as AnyObject).toOpaque()

if wantsSweep || !args.isEmpty {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    if wantsSweep { print("sweeping 100 Hz → 4 kHz…"); sweep(seconds: 5) }
    if !args.isEmpty {
        let text = args.joined(separator: " ")
        let frames = render(text)
        print("trackpad: “\(text)”")
        talk(frames, text: text)
    }
} else {
    let interactive = isatty(STDOUT_FILENO) == 1 && isatty(STDIN_FILENO) == 1
    // Too small a window: say so, and start by itself as soon as it's big enough.
    if !plain && interactive {
        var size = terminalSize()
        if size.w < 80 || size.h < 24 {
            print("\n  nospeaker needs a slightly bigger window: at least 80 × 24.")
            print("  Drag the window's corner to make it bigger, and it starts by itself.  (ctrl-c to stop)\n")
            while (size.w < 80 || size.h < 24) && !stopRequested && !jumpToCredits {
                usleep(200_000)
                size = terminalSize()
            }
            if stopRequested || jumpToCredits { exit(0) }
        }
    }
    let size = terminalSize()
    let visuals = !plain && interactive && size.w >= 80 && size.h >= 24
    show(visuals: visuals)
}
usleep(120_000)
if let motor { _ = actuatorClose?(motor) }
