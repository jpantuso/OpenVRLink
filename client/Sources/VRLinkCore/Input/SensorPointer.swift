// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Where the device's motion sensor is located. Standalone headsets mount it in the headset, while glasses
/// tethered to a handheld compute puck (such as the XREAL Aura) mount it in the puck.
public enum SensorPlacement: String, Codable, CaseIterable, Sendable {
    case head, hand
}

/// Converts a handheld motion sensor plus a button or trackpad into a 3DoF VR controller.
/// When the trackpad axis ranges are provided via `padSpans`, the surface is divided into zones for face
/// buttons, grip, menu/panel, trigger, and thumbstick.
///
/// Because the sensor only provides orientation, the controller is positioned at the tracked hand's palm when
/// available, or at a fixed offset in front of the chest that turns with the head. Orientation comes from the
/// platform's fused rotation vector (`rotationVector`) or, when `fuses` is enabled, from integrating
/// `gyroscope` readings and leveling against `accelerometer`.
///
/// Readings use Android's `SensorEvent` axes (+x right, +y toward the top edge, +z out of the screen; +z up in
/// world space). The device's +y edge becomes the controller's forward axis. Since neither source has an
/// absolute heading, `recenter()` aligns the pointer with the user's head direction (also done automatically on
/// the first reading). Between sensor updates, orientation is extrapolated using gyroscope angular velocity so
/// `controller` can be polled faster than the sensor rate.
///
/// All methods are thread-safe: sensor readings arrive on a sensor thread, touch/click events on an input
/// thread, and `controller` is called from both the render loop and the pose-sending thread.
public final class SensorPointer: @unchecked Sendable {
    /// Fallback controller position in meters relative to the head (right, up, back) when hand tracking is
    /// unavailable: centered in front of the chest.
    static let hold = Vec3(0, -0.35, -0.1)
    /// Degrees a Quest Touch controller's aim ray pitches down from its grip pose, which the host assumes.
    static let gripPitch: Float = 46
    /// Timeout (nanoseconds) after which missing sensor readings stop reporting a controller.
    static let stale: UInt64 = 500_000_000
    /// How long (nanoseconds) the controller stays active after a finger lifts or a button releases so brief
    /// taps do not flicker back to hand tracking.
    static let lingers: UInt64 = 400_000_000
    /// Maximum touch duration (nanoseconds) and travel (pad units) recognized as a tap.
    static let longestTap: UInt64 = 250_000_000
    static let tapSlop: Float = 150
    /// Trigger hold duration (nanoseconds) for a tap, and max gap after a tap for a follow-up touch to hold.
    static let tapClick: UInt64 = 150_000_000
    static let tapThenHold: UInt64 = 300_000_000
    /// Hysteresis fraction for releasing a firm press once pressure drops partway back to baseline.
    static let easedOff: Float = 0.5
    /// Settling window (nanoseconds) to sample a finger's resting baseline pressure on touchdown, plus time
    /// constants (seconds) for tracking slow upward and downward baseline drift.
    static let lands: UInt64 = 80_000_000
    static let restRises: Float = 0.6
    static let restFalls: Float = 0.1
    /// Pressing the pad nudges the puck. Lock the aim ray to its pose `beforePress` nanoseconds earlier until
    /// the puck rotates past `breaksAway` degrees, and keep it steady for `steadyAfter` nanoseconds after release.
    static let beforePress: UInt64 = 120_000_000
    static let breaksAway: Float = 5
    static let steadyAfter: UInt64 = 250_000_000
    /// Delay (nanoseconds) before reporting a trigger press after the controller first appears so the host
    /// registers the down edge.
    static let settles: UInt64 = 100_000_000
    /// How long (nanoseconds) to retain the last tracked palm position after hand tracking is lost.
    static let handKept: UInt64 = 1_000_000_000
    /// Minimum duration (nanoseconds) for a click pulse so inter-frame polls still observe it.
    static let shortestPress: UInt64 = 100_000_000
    /// Complementary-filter weight applied to each accelerometer reading when fusing.
    static let leveling: Float = 0.02
    /// Maximum duration (nanoseconds) to extrapolate orientation forward using gyroscope velocity.
    static let longestGuess: UInt64 = 30_000_000
    static let gravity: Float = 9.81
    /// Top fraction of the pad height reserved for the two face buttons side by side.
    static let buttonRows: Float = 1 / 3
    /// Thumb travel needed for full stick deflection as a fraction of the pad's shorter axis, plus inner dead zone.
    static let stickReach: Float = 0.2
    static let stickSlack: Float = 0.15

    /// Edge fraction of pad width for the grip strip, and bottom fraction of pad height for the menu/panel button.
    static let gripColumn: Float = 0.1
    static let menuRows: Float = 0.2

    /// Touchpad zones named by their primary action. `trigger` also acts as the thumbstick, and a firm press on
    /// `grip` pulls the trigger while keeping grip squeezed.
    enum Key { case trigger, upper, lower, grip, menu }

    /// Integrate `gyroscope` and `accelerometer` readings instead of using `rotationVector`.
    public var fuses: Bool {
        get { lock.withLock { fusing } }
        set { lock.withLock { fusing = newValue } }
    }

    private let lock = NSLock()
    private var fusing = false
    /// Orientation in a +y-up frame with arbitrary heading (position is unused).
    private var held: Pose?
    /// Angular velocity (rad/s) around the controller's right, up, and back axes.
    private var spin = Vec3(0, 0, 0)
    private var readAt: UInt64 = 0
    private var gyroscopeTime: Int64?
    private var leveled = false
    /// Yaw offset (radians) aligning `held` with tracking space.
    private var turn: Float = 0
    private var centering = true
    private var pressed = false, pressedUntil: UInt64 = 0
    private var pendingClick = false, wasExternalClick = false
    /// Whether the device reports touchpad contacts, whether a finger is down, and when the linger window expires.
    private var touchKnown = false, touched = false, usedUntil: UInt64 = 0
    /// Active touch tracking: start time and position, max travel, peak pressure, tap-and-hold state, and last tap time.
    private var touchedAt: UInt64 = 0, touchedFrom: (x: Float, y: Float) = (0, 0), travel: Float = 0, hardest: Float = 0
    private var holding = false, tappedAt: UInt64 = 0, touchesNoted = 0, readings = 0
    /// Whether the finger is currently pressing firmly, and whether a firm press occurred during this touch.
    private var firm = false, pushed = false
    /// Baseline resting pressure for the current touch and timestamp of the last pressure sample.
    private var rest: Float = 0, pressureAt: UInt64 = 0
    private var clicks: ((_ strength: Float) -> Void)?
    /// Recent orientation history (~200 ms) used to restore the pre-press aim ray.
    private var earlier: [(at: UInt64, pose: Pose)] = []
    /// Aim-stabilization state during a firm press: locked pose, real pose at press start, breakaway flag, and release time.
    private var steady: (shown: Pose, real: Pose)?, broke = false, steadyEnds: UInt64?
    /// Timestamps of the last `controller` call and when the current active session began.
    private var givenAt: UInt64 = 0, appearedAt: UInt64 = 0
    /// Last tracked palm position in body-relative coordinates (right, up, back from head) and its timestamp.
    private var handInBody: Vec3?, handSeenAt: UInt64 = 0
    private var firmness = Settings().sensorPressRise
    /// Touchpad axis ranges once queried; when `nil`, the entire surface maps to the trigger.
    private var pad: (x: ClosedRange<Float>, y: ClosedRange<Float>)?
    /// Current zone under the finger, locked zone for an active click/press, and zone for a timed pulse.
    private var under = Key.trigger, key = Key.trigger, pulsed = Key.trigger
    /// Thumbstick origin where the finger entered the trigger/stick zone, and current stick deflection.
    private var stickFrom: (x: Float, y: Float) = (0, 0), stick: (x: Float, y: Float) = (0, 0)

    /// Degrees to pitch the aim ray upward from the device's top edge.
    public var tilt: Float {
        get { lock.withLock { tilted } }
        set { lock.withLock { tilted = newValue } }
    }
    private var tilted: Float = 0

    /// Pressure multiplier over resting contact needed to trigger a firm press, or `0` to disable pressure clicks.
    /// Capacitive touchpads report contact area rather than physical force, so a flat thumb can read as high as a
    /// hard fingertip press. Detecting a rapid rise relative to the touch's resting baseline avoids false triggers.
    public var pressRise: Float {
        get { lock.withLock { firmness } }
        set { lock.withLock { firmness = newValue } }
    }

    /// Invoked on the input thread when a click starts or a held click releases, with haptic strength in `0...1`.
    public var onClick: ((_ strength: Float) -> Void)? {
        get { lock.withLock { clicks } }
        set { lock.withLock { clicks = newValue } }
    }

    /// Mirrors the grip strip from the left edge to the right edge when held in the left hand.
    public var inLeftHand: Bool {
        get { lock.withLock { mirrored } }
        set { lock.withLock { mirrored = newValue } }
    }
    private var mirrored = false

    public init() {}

    /// Sets the touchpad axis ranges reported by `touch`, with `y` increasing toward the bottom edge.
    /// Once set, the pad is divided into zones: edge strip for grip, bottom fifth for menu/panel, top third split
    /// between upper and lower face buttons (B/A on right hand, Y/X on left), and center for trigger and thumbstick.
    /// Sliding off the stick zone releases the stick, while an active click stays locked to the zone where it started.
    public func padSpans(x: ClosedRange<Float>, y: ClosedRange<Float>) {
        guard x.upperBound > x.lowerBound, y.upperBound > y.lowerBound else { return }
        lock.withLock { pad = (x, y) }
    }

    /// Maps a touchpad coordinate to its zone. Call with `lock` held.
    private func part(x: Float, y: Float) -> Key {
        guard let pad else { return .trigger }
        let across = (x - pad.x.lowerBound) / (pad.x.upperBound - pad.x.lowerBound)
        let along = (y - pad.y.lowerBound) / (pad.y.upperBound - pad.y.lowerBound)
        if (mirrored ? 1 - across : across) < SensorPointer.gripColumn { return .grip }
        if along >= 1 - SensorPointer.menuRows { return .menu }
        if along >= SensorPointer.buttonRows { return .trigger }
        return across < 0.5 ? .upper : .lower
    }

    /// Computes normalized thumbstick deflection from displacement since entering the stick zone. Call with `lock` held.
    private func pushed(across: Float, along: Float) -> (x: Float, y: Float) {
        guard let pad, under == .trigger else { return (0, 0) }
        let reach = SensorPointer.stickReach * min(pad.x.upperBound - pad.x.lowerBound, pad.y.upperBound - pad.y.lowerBound)
        let size = (across * across + along * along).squareRoot() / reach
        guard size > SensorPointer.stickSlack else { return (0, 0) }
        let scale = min(1, (size - SensorPointer.stickSlack) / (1 - SensorPointer.stickSlack)) / (size * reach)
        return (across * scale, -along * scale)
    }

    static let level = Pose(position: Vec3(0, 0, 0), right: Vec3(1, 0, 0), up: Vec3(0, 1, 0), forward: Vec3(0, 0, -1))

    /// Converts a vector from Android sensor axes into OpenXR tracking-space axes.
    static func converted(_ x: Float, _ y: Float, _ z: Float) -> Vec3 { Vec3(x, z, -y) }

    /// Clears all sensor and touch state so the next reading starts fresh and recenters.
    public func reset() {
        lock.withLock {
            held = nil
            spin = Vec3(0, 0, 0)
            readAt = 0
            gyroscopeTime = nil
            leveled = false
            centering = true
            pressed = false
            pressedUntil = 0
            pendingClick = false
            wasExternalClick = false
            earlier = []
            (steady, steadyEnds, firm, handInBody) = (nil, nil, false, nil)
            stick = (0, 0)
        }
    }

    /// Updates orientation from an Android game rotation vector quaternion.
    public func rotationVector(x: Float, y: Float, z: Float, w: Float, at now: UInt64 = Uptime.nanoseconds) {
        let size = (x * x + y * y + z * z + w * w).squareRoot()
        guard size > 0.5, !fuses else { return }
        let axis = SensorPointer.converted(x / size, y / size, z / size)
        lock.withLock {
            held = Pose(position: Vec3(0, 0, 0), quaternion: [w / size, axis.x, axis.y, axis.z])
            readAt = now
            remember(at: now)
        }
    }

    /// Updates angular velocity and integrates orientation from a gyroscope reading (rad/s) with sensor timestamp (ns).
    public func gyroscope(x: Float, y: Float, z: Float, timestamp: Int64, at now: UInt64 = Uptime.nanoseconds) {
        lock.withLock {
            spin = SensorPointer.converted(x, y, z)
            let before = gyroscopeTime
            gyroscopeTime = timestamp
            // Integrate gyroscope updates between rotation-vector samples, which may arrive at a lower rate.
            guard fusing || held != nil else { return }
            readAt = now
            let from = held ?? SensorPointer.level
            guard let before, timestamp > before, timestamp - before < 200_000_000 else {
                held = from
                return
            }
            let seconds = Float(timestamp - before) / 1e9
            let around = from.right * spin.x + from.up * spin.y + from.forward * -spin.z
            held = SensorPointer.squared(from.turned(by: around * seconds))
            remember(at: now)
        }
    }

    /// Updates gravity direction from an accelerometer reading (m/s^2) to level orientation when fusing.
    public func accelerometer(x: Float, y: Float, z: Float) {
        let size = (x * x + y * y + z * z).squareRoot()
        // Ignore readings far from 1g, which indicate linear acceleration rather than gravity.
        guard size > SensorPointer.gravity * 0.7, size < SensorPointer.gravity * 1.3 else { return }
        let up = SensorPointer.converted(x / size, y / size, z / size)
        lock.withLock {
            guard fusing else { return }
            let from = held ?? SensorPointer.level
            let felt = from.right * up.x + from.up * up.y + from.forward * -up.z
            let axis = felt.cross(Vec3(0, 1, 0)), sine = axis.dot(axis).squareRoot()
            guard sine > 1e-5 else {
                leveled = true
                return
            }
            let angle = atan2(sine, felt.y)
            held = from.turned(by: axis * (angle / sine * (leveled ? SensorPointer.leveling : 1)))
            leveled = true
        }
    }

    /// Appends `held` to the recent pose history. Call with `lock` held after updating `held`.
    private func remember(at now: UInt64) {
        guard let held, now &- (earlier.last?.at ?? 0) >= 20_000_000 else { return }
        earlier.append((now, held))
        if earlier.count > 10 { earlier.removeFirst() }
    }

    /// Re-orthonormalizes basis vectors after repeated incremental rotations.
    private static func squared(_ pose: Pose) -> Pose {
        func unit(_ v: Vec3) -> Vec3 { v * (1 / max(1e-6, v.dot(v).squareRoot())) }
        let forward = unit(pose.forward)
        let right = unit(forward.cross(pose.up))
        return Pose(position: pose.position, right: right, up: right.cross(forward), forward: forward)
    }

    /// Updates physical button press state.
    public func press(_ down: Bool, at now: UInt64 = Uptime.nanoseconds) {
        lock.withLock {
            if down, !pressed { pendingClick = true }
            pressed = down
            if down { (pressedUntil, pulsed) = (now &+ SensorPointer.shortestPress, .trigger) }
        }
    }

    /// Updates touchpad contact state, coordinates (in pad units), and capacitive pressure. Once called,
    /// `controller` only reports a controller while the pad is touched or clicked (plus the linger window),
    /// leaving the hand free for hand tracking the rest of the time.
    ///
    /// For touchpads without a physical click button, short stationary touches register as taps, tapping and
    /// immediately touching again holds the button until release, and pressing `pressRise` times harder than
    /// resting pressure also holds the button.
    public func touch(_ down: Bool, x: Float = 0, y: Float = 0, pressure: Float = 0, at now: UInt64 = Uptime.nanoseconds) {
        var said: String?, tick: Float?
        let clicks = onClick
        defer { if let tick { clicks?(tick) } }
        lock.withLock {
            touchKnown = true
            let was = firm, wasHolding = holding
            if touched || down { usedUntil = now &+ SensorPointer.lingers }
            if down, !touched {
                touchedAt = now
                touchedFrom = (x, y)
                (travel, hardest, pushed, readings) = (0, pressure, false, 1)
                holding = now &- tappedAt < SensorPointer.tapThenHold
                tappedAt = 0
                under = part(x: x, y: y)
                key = under
                (stickFrom, stick) = ((x, y), (0, 0))
            } else if down {
                let (across, along) = (x - touchedFrom.x, y - touchedFrom.y)
                travel = max(travel, (across * across + along * along).squareRoot())
                hardest = max(hardest, pressure)
                readings += 1
                let part = part(x: x, y: y)
                if part != under { (under, stickFrom) = (part, (x, y)) }
                if !firm, !holding { key = under }
                stick = pushed(across: x - stickFrom.x, along: y - stickFrom.y)
            } else if touched {
                if firm, steady != nil { steadyEnds = now &+ SensorPointer.steadyAfter }
                firm = false
                stick = (0, 0)
                let tapped = !holding && !pushed && key != .grip && now &- touchedAt < SensorPointer.longestTap && travel < SensorPointer.tapSlop
                if tapped || wasHolding { tick = tapped ? 1 : 0.4 }
                if tapped {
                    (pressedUntil, pulsed) = (now &+ SensorPointer.tapClick, key)
                    tappedAt = now
                    pendingClick = true
                }
                if touchesNoted < 30 {
                    touchesNoted += 1
                    let what = [Key.trigger: "the trigger", .upper: "the upper button", .lower: "the lower button", .grip: "the grip",
                                .menu: "the menu button"][key] ?? ""
                    said = String(format: "pointer: touch of %.0f ms (%d readings) from %.0f, %.0f, moved %.0f, rested at %.3f, hardest %.3f: %@ %@",
                                  Double(now &- touchedAt) / 1e6, readings, touchedFrom.x, touchedFrom.y, travel, rest, hardest,
                                  holding ? "held" : pushed ? "pressed" : tapped ? "clicked" : "rested on", what)
                }
                holding = false
            }
            // Detect firm presses relative to baseline pressure, releasing with hysteresis once pressure drops.
            if down, !touched {
                (rest, pressureAt) = (pressure, now)
            } else if down, now &- touchedAt < SensorPointer.lands {
                (rest, pressureAt) = (max(rest, pressure), now)
            } else if down {
                let rise = max(firmness, 1) - 1
                if firmness > 0, pressure >= rest * (1 + rise * (firm ? SensorPointer.easedOff : 1)), rest > 0 {
                    firm = true
                    pushed = true
                } else {
                    firm = false
                    let seconds = Float(now &- pressureAt) / 1e9
                    rest += (pressure - rest) * (1 - exp(-seconds / (pressure < rest ? SensorPointer.restFalls : SensorPointer.restRises)))
                }
                pressureAt = now
            }
            if firm != was { tick = firm ? 1 : 0.4 }
            if firm, !was { pendingClick = true }
            if holding, !wasHolding {
                tick = 1
                pendingClick = true
            }
            // Keep brief presses active long enough for the next frame poll to observe them.
            if firm, !was { (pressedUntil, pulsed) = (max(pressedUntil, now &+ SensorPointer.shortestPress), key) }
            if firm, !was, let held {
                let before = earlier.last { now &- $0.at >= SensorPointer.beforePress && now &- $0.at < 2 * SensorPointer.beforePress }
                steady = (before?.pose ?? held, held)
                (broke, steadyEnds) = (false, nil)
            } else if was, !firm, steady != nil {
                steadyEnds = now &+ SensorPointer.steadyAfter
            }
            touched = down
        }
        if let said { Log.note(said) }
    }

    /// Whether `touch` has been called at least once.
    public var sensesTouch: Bool { lock.withLock { touchKnown } }

    /// Realigns the controller's forward heading with the head pose on the next `controller` call.
    public func recenter() {
        lock.withLock { centering = true }
    }

    /// Returns and clears whether a trackpad tap, press, or click occurred since the last check.
    public func takeClick() -> Bool {
        lock.withLock {
            let had = pendingClick
            pendingClick = false
            return had
        }
    }

    /// Whether fresh sensor readings are arriving.
    public func isLive(at now: UInt64 = Uptime.nanoseconds) -> Bool {
        lock.withLock { held != nil && now &- readAt < SensorPointer.stale }
    }

    /// Builds a `ControllerState` for the current head pose, or returns `nil` when sensor readings are stale or
    /// the touchpad is idle. Places the controller at `hand` when tracked, or in front of the chest otherwise.
    /// `clicked` forwards external click input (such as `XR_ANDROID_mouse_interaction`).
    public func controller(head: Pose, hand: Vec3? = nil, clicked: Bool = false, at now: UInt64 = Uptime.nanoseconds) -> ControllerState? {
        lock.lock()
        defer { lock.unlock() }
        if clicked, !wasExternalClick { pendingClick = true }
        wasExternalClick = clicked
        var down: Key? = clicked || pressed ? .trigger : holding || firm ? key : now < pressedUntil ? pulsed : nil
        if down != nil { usedUntil = now &+ SensorPointer.lingers }
        guard var held, now &- readAt < SensorPointer.stale, !touchKnown || touched || now < usedUntil else { return nil }
        if now &- givenAt > SensorPointer.settles { appearedAt = now }
        givenAt = now
        if touchKnown, now &- appearedAt < SensorPointer.settles {
            // Defer clicks briefly after the controller appears so the host sees the button transition down.
            if let down {
                pressedUntil = max(pressedUntil, appearedAt &+ SensorPointer.settles &+ SensorPointer.shortestPress)
                pulsed = down
            }
            down = nil
        }
        // Extrapolate orientation forward using the latest gyroscope angular velocity for smooth motion.
        let ahead = Float(min(now &- readAt, SensorPointer.longestGuess)) / 1e9
        held = held.turned(by: (held.right * spin.x + held.up * spin.y + held.forward * -spin.z) * ahead)
        var spin = spin
        if let ends = steadyEnds, now > ends { (steady, steadyEnds) = (nil, nil) }
        if let steady {
            if held.forward.dot(steady.real.forward) < cos(SensorPointer.breaksAway * .pi / 180) { broke = true }
            if broke {
                // Once the puck rotates past the breakaway angle (e.g., during a drag), resume tracking smoothly
                // from the held pose without a sudden jump.
                func carried(_ v: Vec3) -> Vec3 {
                    steady.shown.right * v.dot(steady.real.right) + steady.shown.up * v.dot(steady.real.up)
                        + steady.shown.forward * v.dot(steady.real.forward)
                }
                held = Pose(position: held.position, right: carried(held.right), up: carried(held.up), forward: carried(held.forward))
            } else {
                held = steady.shown
                spin = Vec3(0, 0, 0)
            }
        }
        let facing = FloorFrame.heading(of: head)
        // Wait to recenter if the device is pointed nearly straight up or down where yaw is ill-defined.
        if centering, held.forward.x * held.forward.x + held.forward.z * held.forward.z > 0.25 {
            centering = false
            turn = facing - FloorFrame.heading(of: held)
        }
        var aimed = held.turned(by: Vec3(0, turn, 0))
        aimed = aimed.turned(by: aimed.right * (tilted * .pi / 180))
        let body = Pose(position: head.position, quaternion: [cos(facing / 2), 0, sin(facing / 2), 0])
        if let hand {
            let from = hand - head.position
            handInBody = Vec3(from.dot(body.right), from.dot(body.up), -from.dot(body.forward))
            handSeenAt = now
        }
        let place = handInBody.flatMap { now &- handSeenAt < SensorPointer.handKept ? $0 : nil } ?? SensorPointer.hold
        aimed.position = body.placing(Pose(position: place, right: aimed.right, up: aimed.up, forward: aimed.forward)).position
        var aim = TrackedPose(pose: aimed)
        aim.angularVelocity = spin
        // Pitch the grip upward by the Quest Touch aim-to-grip offset so the host's ray aligns with the device.
        let half = SensorPointer.gripPitch * Float.pi / 360
        let grip = aim.placing(Pose(position: Vec3(0, 0, 0), quaternion: [cos(half), sin(half), 0, 0]))
        var state = ControllerState(grip: grip)
        state.aim = aimed
        state.trigger = down == .trigger || down == .grip ? 1 : 0
        (state.upperButton, state.lowerButton, state.menuButton) = (down == .upper, down == .lower, down == .menu)
        // Report capacitive touch for the active zone, and squeeze grip while a finger rests on the grip strip.
        let rests = touched && pad != nil ? under : nil
        state.squeeze = rests == .grip ? 1 : 0
        state.triggerTouched = state.trigger > 0
        state.upperButtonTouched = down == .upper || rests == .upper
        state.lowerButtonTouched = down == .lower || rests == .lower
        state.stickTouched = rests == .trigger
        (state.stickX, state.stickY) = stick
        return state
    }
}
