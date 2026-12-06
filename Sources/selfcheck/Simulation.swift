// A simulated machine for driving the watcher offline: monitors, their inputs, sleep and failures.
import CoreGraphics
import Foundation

final class FakeSystem: System {
    struct Monitor {
        var identity: MonitorIdentity
        var displayID: CGDirectDisplayID
        var connected = true
        var online = true
        var input: Int? = 17
        var mirroredOnto: CGDirectDisplayID?
    }

    var now = Date(timeIntervalSince1970: 1_000_000)
    var monitors: [String: Monitor] = [:]
    var builtinActive = true
    /// Lid closed; nil for a Mac without a lid.
    var lid: Bool? = false
    /// macOS's stand-in display: with nothing else on, a generic display that counts as active.
    var standIn = false
    /// Emulates BetterDisplay reacting to each display change: "Disconnect built-in display when an external display
    /// is connected" (displays another app turned off don't count as connected, as seen at the desk) and, with
    /// `connectAllOnNoneLeft`, "Auto-connect all displays when no connected displays left".
    var betterDisplay = false
    var connectAllOnNoneLeft = false
    var graphics: Bool? = true
    var local: Displays.State = .awake
    var fresh: Displays.State? = .awake
    /// The next this many enable (or disable) calls fail.
    var failEnables = 0
    var failDisables = 0
    var actions: [String] = []
    var hooks: [String] = []
    var state = RuntimeState()
    /// The state file as it was when a display was last turned off.
    var stateAtLastDisable: RuntimeState?

    static let msi = MonitorIdentity(name: "MSI", vendor: 1, model: 2, serial: 3)
    static let dellA = MonitorIdentity(name: "Dell A", vendor: 4268, model: 16858, serial: 1)
    static let dellB = MonitorIdentity(name: "Dell B", vendor: 4268, model: 16859, serial: 2)

    init(monitors: [String: Monitor] = ["dispext1": Monitor(identity: msi, displayID: 3)]) {
        self.monitors = monitors
    }

    func externalPorts() -> [PortSnapshot] {
        monitors.filter(\.value.connected).sorted { $0.key < $1.key }
            .map { PortSnapshot(port: $0.key, identity: $0.value.identity, displayID: $0.value.online ? $0.value.displayID : nil) }
    }

    var reads = 0
    func readInput(port: String) -> Int? {
        reads += 1
        return monitors[port].flatMap { $0.connected ? $0.input : nil }
    }
    /// Displays of the Mac that are on, not counting the stand-in.
    var realActive: Int { (builtinActive ? 1 : 0) + monitors.values.filter { $0.connected && $0.online }.count }
    func activeDisplayCount() -> Int { standIn && realActive == 0 ? 1 : realActive }
    func displayState() -> Displays.State { local }
    func freshDisplayState() -> Displays.State? { fresh }
    func hasGraphics() -> Bool? { graphics }
    func lidClosed() -> Bool? { lid }

    /// Completions of display changes, delivered after the tick that started them (like a child process).
    var pending: [() -> Void] = []

    func flush() {
        let now = pending
        pending = []
        now.forEach { $0() }
    }

    func setEnabled(_ id: CGDirectDisplayID, _ enabled: Bool, completion: @escaping (Bool) -> Void) {
        actions.append("\(enabled ? "on" : "off") \(id)")
        if !enabled { stateAtLastDisable = state }
        let ok: Bool
        if enabled, failEnables > 0 { failEnables -= 1; ok = false }
        else if !enabled, failDisables > 0 { failDisables -= 1; ok = false }
        else if let key = monitors.first(where: { $0.value.displayID == id })?.key { monitors[key]?.online = enabled; ok = true }
        else { ok = false }
        if ok { changed() }
        pending.append { completion(ok) }
    }

    /// One display change completed: what BetterDisplay then sees and does.
    func changed() {
        guard betterDisplay else { return }
        builtinRule()
        guard connectAllOnNoneLeft, realActive == 0 else { return }
        actions.append("bd: all on")
        for key in monitors.keys where monitors[key]?.connected == true { monitors[key]?.online = true }
        if lid != true { builtinActive = true }
        builtinRule()
    }

    func builtinRule() {
        guard builtinActive, monitors.values.contains(where: { $0.connected && $0.online }) else { return }
        builtinActive = false
        actions.append("bd: built-in off")
    }

    func setMirror(_ id: CGDirectDisplayID, of target: CGDirectDisplayID?, completion: @escaping (Bool) -> Void) {
        actions.append(target.map { "mirror \(id) onto \($0)" } ?? "unmirror \(id)")
        let key = monitors.first(where: { $0.value.displayID == id })?.key
        if let key { monitors[key]?.mirroredOnto = target }
        pending.append { completion(key != nil) }
    }

    func isMirroring(_ id: CGDirectDisplayID) -> Bool { monitors.values.first { $0.displayID == id }?.mirroredOnto != nil }
    func mirrorTarget(for id: CGDirectDisplayID) -> CGDirectDisplayID? { builtinActive ? 1 : nil }

    func runHook(_ command: String?, event: String, monitor: String, port: String, input: Int?) {
        hooks.append(event)
    }

    func loadState() -> RuntimeState { state }
    func saveState(_ state: RuntimeState) { self.state = state }

    var display: Monitor {
        get { monitors["dispext1"]! }
        set { monitors["dispext1"] = newValue }
    }

    func setInput(_ port: String, _ input: Int?) { monitors[port]?.input = input }
    func online(_ port: String) -> Bool { monitors[port]?.online == true }
}

/// A watcher on a fake machine with one monitor whose Mac input is 17.
func simulation(action: AwayAction = .disable, hooks: Bool = false) -> (Watcher, FakeSystem) {
    let fake = FakeSystem()
    var monitor = MonitorConfig(FakeSystem.msi, macInput: 17)
    monitor.action = action
    if hooks { monitor.onAway = "away"; monitor.onBack = "back" }
    var config = Config()
    config.monitors = [monitor]
    return (Watcher(system: fake, config: config), fake)
}

/// The desk: two monitors shared with another computer on input 15, and the built-in display kept off by BetterDisplay's
/// "Disconnect built-in display when an external display is connected" (emulated). Dell A (dispext0, display 3)
/// shows the Mac on input 17, Dell B (dispext1, display 2) on input 18.
func desk(allowNoDisplays: Bool = true, connectAllOnNoneLeft: Bool = false) -> (Watcher, FakeSystem) {
    let fake = FakeSystem(monitors: ["dispext0": FakeSystem.Monitor(identity: FakeSystem.dellA, displayID: 3),
                                     "dispext1": FakeSystem.Monitor(identity: FakeSystem.dellB, displayID: 2, input: 18)])
    fake.builtinActive = false
    fake.betterDisplay = true
    fake.connectAllOnNoneLeft = connectAllOnNoneLeft
    let config = Config(allowNoDisplays: allowNoDisplays,
                        monitors: [MonitorConfig(FakeSystem.dellA, macInput: 17), MonitorConfig(FakeSystem.dellB, macInput: 18)])
    return (Watcher(system: fake, config: config), fake)
}

/// Both monitors switch to the other computer, one after the other.
func bothAway(_ w: Watcher, _ fake: FakeSystem) {
    fake.setInput("dispext0", 15)
    run(w, fake, seconds: 3)
    fake.setInput("dispext1", 15)
    run(w, fake, seconds: 3)
}

/// What the Mac reports with nothing on: no display at all, or macOS's stand-in display.
func nothingOn(_ fake: FakeSystem) {
    if !fake.standIn { fake.local = .none; fake.fresh = Displays.State.none }
}

func somethingOn(_ fake: FakeSystem) {
    fake.local = .awake
    fake.fresh = .awake
}

/// Advances the clock a second at a time, ticking the watcher each second.
func run(_ watcher: Watcher, _ fake: FakeSystem, seconds: Int) {
    for _ in 0..<seconds {
        fake.now = fake.now.addingTimeInterval(1)
        watcher.tick()
        fake.flush()
    }
}

func simulationChecks() {
    do {  // switching away turns the display off; switching back turns it on
        let (w, fake) = simulation(hooks: true)
        run(w, fake, seconds: 3)
        check(fake.actions.isEmpty, "sim: steady on the Mac does nothing")
        fake.display.input = 15
        run(w, fake, seconds: 3)
        check(fake.actions == ["off 3"] && !fake.display.online, "sim: away turns the display off")
        check(fake.state.off == ["dispext1": 3], "sim: away is recorded")
        fake.display.input = 17
        run(w, fake, seconds: 3)
        check(fake.actions == ["off 3", "on 3"] && fake.display.online, "sim: back turns the display on")
        check(fake.hooks == ["away", "back"], "sim: hooks run once each")
        check(fake.state.isEmpty, "sim: back clears the record")
    }
    do {  // a bounce to another input right after turning on is ignored
        let (w, fake) = simulation()
        fake.display.input = 15
        run(w, fake, seconds: 3)
        fake.display.input = 17
        run(w, fake, seconds: 3)
        fake.display.input = 15
        run(w, fake, seconds: 5)
        check(fake.actions == ["off 3", "on 3"], "sim: bounce while settling is ignored")
        run(w, fake, seconds: 15)
        check(fake.actions == ["off 3", "on 3", "off 3"], "sim: another input after settling turns it off")
    }
    do {  // a dark wake does nothing; a full wake turns displays back on
        let (w, fake) = simulation()
        fake.display.input = 15
        run(w, fake, seconds: 3)
        w.pause("will sleep")
        fake.graphics = false
        run(w, fake, seconds: 120)
        check(fake.actions == ["off 3"], "sim: nothing happens in a dark wake")
        fake.graphics = true
        run(w, fake, seconds: 3)
        check(fake.actions == ["off 3"], "sim: wake restore waits for wakeGrace")
        run(w, fake, seconds: 4)
        check(fake.actions == ["off 3", "on 3"], "sim: full wake turns the display back on")
        run(w, fake, seconds: 20)
        check(fake.actions == ["off 3", "on 3", "off 3"], "sim: still on the other input after settling: off again")
    }
    do {  // the monitor jumps to another input while the Mac sleeps or wakes: the display stays on
        let (w, fake) = simulation()
        run(w, fake, seconds: 3)
        w.pause("will sleep")
        fake.graphics = false
        run(w, fake, seconds: 60)
        fake.display.input = 15  // auto input-select found no signal from the Mac
        fake.graphics = true
        run(w, fake, seconds: 15)
        check(fake.actions.isEmpty, "sim: input jump just after a wake is ignored")
        fake.display.input = 17  // the Mac's signal is back and the monitor found it
        run(w, fake, seconds: 30)
        check(fake.actions.isEmpty && fake.display.online, "sim: display stays on through a wake bounce")
        w.pause("will sleep")
        fake.graphics = false
        run(w, fake, seconds: 60)
        fake.display.input = 15  // this time another computer really is on the other input
        fake.graphics = true
        run(w, fake, seconds: 40)
        check(fake.actions == ["off 3"], "sim: other input still there after the wake settle: off")
    }
    do {  // turning on fails for a long time: retries with backoff, never gives up
        let (w, fake) = simulation()
        fake.display.input = 15
        run(w, fake, seconds: 3)
        fake.failEnables = 1000
        fake.display.input = 17
        run(w, fake, seconds: 3600)
        let tries = fake.actions.filter { $0 == "on 3" }.count
        check(tries > 50 && tries < 80, "sim: failing enable retried about once a minute (\(tries) tries)")
        fake.failEnables = 0
        run(w, fake, seconds: 61)
        check(fake.display.online, "sim: enable that starts working turns the display on")
    }
    do {  // a display left off with no record (state lost) is turned on once the monitor shows the Mac
        let fake = FakeSystem()
        fake.state = RuntimeState(known: ["dispext1": 3])
        fake.display.online = false
        fake.display.input = 15
        var config = Config()
        config.monitors = [MonitorConfig(FakeSystem.msi, macInput: 17)]
        let w = Watcher(system: fake, config: config)
        run(w, fake, seconds: 5)
        check(fake.actions.isEmpty && fake.state.off == ["dispext1": 3], "sim: unrecorded off display is adopted")
        fake.display.input = 17
        run(w, fake, seconds: 2)
        check(fake.actions == ["on 3"] && fake.display.online, "sim: adopted display turned on when back")
    }
    do {  // a disable reported as failed that happened anyway is still followed
        let (w, fake) = simulation()
        fake.display.input = 15
        fake.failDisables = 1
        run(w, fake, seconds: 3)
        fake.display.online = false  // it went off after all
        run(w, fake, seconds: 2)
        fake.display.input = 17
        run(w, fake, seconds: 2)
        check(fake.display.online, "sim: display that went off despite an error is turned back on")
    }
    do {  // the record is written before disabling
        let (w, fake) = simulation()
        fake.display.input = 15
        run(w, fake, seconds: 3)
        check(fake.stateAtLastDisable?.off == ["dispext1": 3], "sim: away recorded before the disable")
    }
    do {  // monitor gone while off: retried until on; an ID now on another port is dropped
        let (w, fake) = simulation()
        fake.display.input = 15
        run(w, fake, seconds: 3)
        fake.display.connected = false
        fake.failEnables = 3
        run(w, fake, seconds: 30)
        check(fake.state.off.isEmpty && fake.actions.filter { $0 == "on 3" }.count == 4,
              "sim: gone while off is retried until it works")
        let (w2, fake2) = simulation()
        fake2.monitors["dispext2"] = FakeSystem.Monitor(identity: MonitorIdentity(name: "Other", vendor: 9, model: 9, serial: 9), displayID: 4)
        fake2.display.input = 15
        run(w2, fake2, seconds: 3)
        fake2.display.connected = false
        fake2.monitors["dispext2"]?.displayID = 3  // ID reused by another monitor
        fake2.failEnables = 1000
        run(w2, fake2, seconds: 5)
        check(fake2.state.off.isEmpty, "sim: record whose ID is on another port is dropped")
    }
    do {  // hooks stay balanced when the monitor is unplugged while away
        let (w, fake) = simulation(action: .none, hooks: true)
        fake.display.input = 15
        run(w, fake, seconds: 3)
        fake.display.connected = false
        run(w, fake, seconds: 2)
        check(fake.hooks == ["away", "back"], "sim: unplugged while away still runs onBack")
    }
    do {  // onBack waits until the display is actually on
        let (w, fake) = simulation(hooks: true)
        fake.display.input = 15
        run(w, fake, seconds: 3)
        fake.failEnables = 1
        fake.display.input = 17
        run(w, fake, seconds: 2)
        check(fake.hooks == ["away"], "sim: onBack not run while the enable failed")
        run(w, fake, seconds: 3)
        check(fake.hooks == ["away", "back"] && fake.display.online, "sim: onBack once the display is on")
    }
    do {  // lid closed with the external display off: nothing on screen, so turn it on
        let (w, fake) = simulation()
        fake.display.input = 15
        run(w, fake, seconds: 3)
        fake.builtinActive = false
        fake.local = .none
        fake.fresh = Displays.State.none
        run(w, fake, seconds: 4)
        check(fake.display.online, "sim: nothing on screen turns the display back on")
    }
    do {  // a stale local view of the displays does not pause the watcher
        let (w, fake) = simulation()
        fake.local = .asleep
        fake.fresh = .awake
        run(w, fake, seconds: 10)
        check(!w.sleeping, "sim: stale local view does not pause")
        fake.fresh = .asleep
        run(w, fake, seconds: 4)
        check(w.sleeping, "sim: displays asleep pauses")
        fake.local = .awake
        fake.fresh = .awake
        run(w, fake, seconds: 4)
        check(!w.sleeping, "sim: displays awake resumes")
    }
    do {  // a turn-off that keeps failing backs off instead of retrying every other second
        let (w, fake) = simulation()
        fake.failDisables = 1000
        fake.display.input = 15
        run(w, fake, seconds: 120)
        let tries = fake.actions.filter { $0 == "off 3" }.count
        check(tries >= 4 && tries <= 8, "sim: failing disable backs off (\(tries) tries in 2 minutes)")
    }
    do {  // mirroring away and back, with hooks
        let (w, fake) = simulation(action: .mirror, hooks: true)
        fake.display.input = 15
        run(w, fake, seconds: 3)
        fake.display.input = 17
        run(w, fake, seconds: 4)
        check(fake.actions == ["mirror 3 onto 1", "unmirror 3"] && fake.hooks == ["away", "back"], "sim: mirror away and back")
    }
    do {  // a sleep notification while graphics still reads on doesn't end the pause right away
        let (w, fake) = simulation()
        w.pause("will sleep")
        run(w, fake, seconds: 50)
        check(w.sleeping, "sim: graphics still on just after will-sleep keeps the pause")
        run(w, fake, seconds: 15)
        check(!w.sleeping, "sim: still on after a minute: resumes (missed wake)")
    }
    do {  // graphics unreadable: a system pause ends by the displays
        let (w, fake) = simulation()
        fake.graphics = nil
        w.pause("will sleep")
        fake.fresh = .asleep
        run(w, fake, seconds: 90)
        check(w.sleeping, "sim: unknown graphics and displays asleep: stays paused")
        fake.fresh = .awake
        run(w, fake, seconds: 12)
        check(!w.sleeping, "sim: unknown graphics and displays awake: resumes")
    }
    do {  // the fresh check can't run: displays count as awake, no pause
        let (w, fake) = simulation()
        fake.local = .asleep
        fake.fresh = nil
        run(w, fake, seconds: 10)
        check(!w.sleeping, "sim: fresh check unavailable does not pause")
    }
    do {  // after resuming, one asleep reading doesn't pause again
        let (w, fake) = simulation()
        fake.local = .asleep
        fake.fresh = .asleep
        run(w, fake, seconds: 4)
        w.resume("did wake")
        fake.local = .awake
        fake.fresh = .awake
        run(w, fake, seconds: 1)
        fake.local = .asleep
        fake.fresh = .asleep
        run(w, fake, seconds: 1)
        check(!w.sleeping, "sim: resume resets the asleep debounce")
    }
    do {  // display sleep, then the Mac sleeps: the pause becomes a system one
        let (w, fake) = simulation()
        fake.local = .asleep
        fake.fresh = .asleep
        run(w, fake, seconds: 4)
        fake.graphics = false
        run(w, fake, seconds: 2)
        if case .pausedForSystem = w.activity {} else { check(false, "sim: display pause upgraded to system") }
    }
    do {  // a silent monitor is read less often, and still restored after ddcLossTimeout
        let (w, fake) = simulation()
        fake.display.input = 15
        run(w, fake, seconds: 3)
        fake.display.input = nil
        fake.reads = 0
        run(w, fake, seconds: 60)
        check(fake.reads < 25, "sim: silent monitor read about every 5s (\(fake.reads) reads in a minute)")
        check(fake.display.online, "sim: silent monitor restored after ddcLossTimeout")
    }
    do {  // stop: entries that could not be restored stay in the state file
        let state = RuntimeState(off: ["dispext1": 3, "dispext2": 4])
        let left = StateStore.restore(state, enable: { $0 == 4 }, unmirror: { _ in true })
        check(left.off == ["dispext1": 3], "restore keeps what could not be turned on")
    }
    noDisplaysChecks()
}

/// `allowNoDisplays` on the desk from `desk()`.
func noDisplaysChecks() {
    do {  // option off: as before, the last monitor stays on
        let (w, fake) = desk(allowNoDisplays: false)
        bothAway(w, fake)
        run(w, fake, seconds: 10)
        check(fake.actions == ["off 3"] && fake.online("dispext1"), "none: option off keeps the last display on (\(fake.actions))")
    }
    for standIn in [false, true] {  // both away: no display; one back; both back
        let (w, fake) = desk()
        fake.standIn = standIn
        bothAway(w, fake)
        nothingOn(fake)
        check(fake.actions == ["off 3", "off 2"] && fake.realActive == 0,
              "none: both away leaves no display on (stand-in \(standIn), \(fake.actions))")
        check(fake.state.off == ["dispext0": 3, "dispext1": 2], "none: both recorded off (stand-in \(standIn))")
        run(w, fake, seconds: 120)
        check(fake.actions == ["off 3", "off 2"], "none: nothing turns a display on while both show another input (stand-in \(standIn), \(fake.actions))")
        fake.setInput("dispext1", 18)
        run(w, fake, seconds: 3)
        somethingOn(fake)
        check(fake.actions == ["off 3", "off 2", "on 2"] && fake.online("dispext1") && !fake.online("dispext0") && !fake.builtinActive,
              "none: one back turns only its display on (stand-in \(standIn), \(fake.actions))")
        run(w, fake, seconds: 30)
        fake.setInput("dispext0", 17)
        run(w, fake, seconds: 3)
        check(fake.actions == ["off 3", "off 2", "on 2", "on 3"] && fake.realActive == 2 && fake.state.isEmpty,
              "none: both back (stand-in \(standIn), \(fake.actions))")
    }
    do {  // no display on: a restarted watcher leaves both off and still turns them on when back
        let (w, fake) = desk()
        bothAway(w, fake)
        nothingOn(fake)
        let restarted = Watcher(system: fake, config: w.config)
        run(restarted, fake, seconds: 60)
        check(fake.actions == ["off 3", "off 2"], "none: a restarted watcher leaves both off (\(fake.actions))")
        fake.setInput("dispext0", 17)
        run(restarted, fake, seconds: 3)
        check(fake.actions == ["off 3", "off 2", "on 3"] && fake.online("dispext0"), "none: back after a restart (\(fake.actions))")
    }
    do {  // no display on: stop turns both on; the next watcher turns them off again
        let (w, fake) = desk()
        bothAway(w, fake)
        fake.state = StateStore.restore(fake.state, enable: { id in
            var ok = false
            fake.setEnabled(id, true) { ok = $0 }
            fake.flush()
            return ok
        }, unmirror: { _ in true })
        check(fake.realActive == 2 && fake.state.isEmpty, "none: stop turns both displays on")
        let next = Watcher(system: fake, config: w.config)
        run(next, fake, seconds: 3)
        check(fake.actions == ["off 3", "off 2", "on 3", "on 2", "off 3", "off 2"] && fake.realActive == 0,
              "none: the next watcher turns both off again (\(fake.actions))")
    }
    do {  // no display on through a sleep: both on after the wake, off again once still away after the settle
        let (w, fake) = desk()
        bothAway(w, fake)
        w.pause("will sleep")
        fake.graphics = false
        run(w, fake, seconds: 120)
        fake.graphics = true
        run(w, fake, seconds: 7)
        check(fake.actions == ["off 3", "off 2", "on 3", "on 2"] && fake.realActive == 2, "none: a wake turns both on (\(fake.actions))")
        run(w, fake, seconds: 40)
        check(fake.actions == ["off 3", "off 2", "on 3", "on 2", "off 3", "off 2"] && fake.realActive == 0,
              "none: still away after the wake settle: no display on again (\(fake.actions))")
        fake.setInput("dispext1", 18)
        run(w, fake, seconds: 3)
        check(fake.online("dispext1"), "none: back after the wake")
    }
    do {  // macOS's stand-in display read asleep: the watcher keeps going, so a monitor switching back is seen
        let (w, fake) = desk()
        fake.standIn = true
        bothAway(w, fake)
        fake.local = .asleep
        fake.fresh = .asleep
        run(w, fake, seconds: 30)
        check(!w.sleeping, "none: no display on does not pause for display sleep")
        fake.setInput("dispext0", 17)
        run(w, fake, seconds: 3)
        check(fake.online("dispext0"), "none: monitor back while the stand-in display reads asleep")
    }
    do {  // lid closed: the last display stays on; closed with none on: one comes back
        let (w, fake) = desk()
        fake.lid = true
        bothAway(w, fake)
        run(w, fake, seconds: 10)
        check(fake.actions == ["off 3"] && fake.online("dispext1"), "none: lid closed keeps the last display on (\(fake.actions))")
        let (w2, fake2) = desk()
        bothAway(w2, fake2)
        fake2.lid = true
        nothingOn(fake2)
        run(w2, fake2, seconds: 30)
        check(fake2.actions == ["off 3", "off 2", "on 3"] && fake2.realActive == 1,
              "none: lid closed with no display on turns one back on (\(fake2.actions))")
    }
    do {  // BetterDisplay's "Auto-connect all displays when no connected displays left" undoes it: logged once, no fight
        var lines: [String] = []
        logTap = { lines.append($0) }
        defer { logTap = nil }
        let (w, fake) = desk(connectAllOnNoneLeft: true)
        bothAway(w, fake)
        run(w, fake, seconds: 120)
        check(fake.actions == ["off 3", "off 2", "bd: all on", "bd: built-in off", "off 3"] && fake.online("dispext1"),
              "none: turned back on by another app: one round, then the last display stays on (\(fake.actions))")
        check(fake.state.off == ["dispext0": 3], "none: only the first display recorded off (\(fake.state.off))")
        let undone = lines.filter { $0.contains("another app turns displays on when none is left") }
        check(undone.count == 1 && undone[0].contains("Auto-connect all displays when no connected displays left"),
              "none: undo logged once, naming BetterDisplay's setting (\(undone))")
        fake.setInput("dispext0", 17)
        run(w, fake, seconds: 20)
        fake.setInput("dispext0", 15)
        run(w, fake, seconds: 20)
        check(fake.actions.suffix(2) == ["on 3", "off 2"] && fake.online("dispext0"),
              "none: after an undo, the monitors are followed as without the option (\(fake.actions))")
    }
}
