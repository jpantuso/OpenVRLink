// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import VRLinkCore

final class SensorPointerTests: XCTestCase {
    private let head = Pose(position: Vec3(1, 1.6, 2), right: Vec3(1, 0, 0), up: Vec3(0, 1, 0), forward: Vec3(0, 0, -1))

    private func near(_ a: Vec3, _ b: Vec3, _ slack: Float = 1e-3, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(length(a - b), slack, "\(a) is not \(b)", file: file, line: line)
    }

    /// Android's rotation about its world +z (up) by `angle`, then about the device's +x by `pitch`.
    private func feed(_ pointer: SensorPointer, heading angle: Float, pitch: Float = 0, at now: UInt64 = 1) {
        let (cz, sz, cx, sx) = (cos(angle / 2), sin(angle / 2), cos(pitch / 2), sin(pitch / 2))
        pointer.rotationVector(x: cz * sx, y: sz * sx, z: sz * cx, w: cz * cx, at: now)
    }

    func testNothingWithoutReadings() {
        let pointer = SensorPointer()
        XCTAssertNil(pointer.controller(head: head, at: 1))
        feed(pointer, heading: 0)
        XCTAssertNotNil(pointer.controller(head: head, at: 2))
        XCTAssertNil(pointer.controller(head: head, at: 2 + SensorPointer.stale))
    }

    func testFirstReadingPointsWhereTheHeadFaces() throws {
        let pointer = SensorPointer()
        // Whatever heading the sensor starts with, the device's top edge ends up pointing ahead and its face up.
        feed(pointer, heading: 1.2)
        let state = try XCTUnwrap(pointer.controller(head: head, at: 1))
        near(state.aim!.forward, Vec3(0, 0, -1))
        near(state.aim!.up, Vec3(0, 1, 0))
        // The device is taken to be in front of the chest, and the grip is pitched up from the ray as a Touch's is.
        near(state.aim!.position, head.position + Vec3(0, -0.35, -0.1))
        near(state.grip.pose.position, state.aim!.position)
        let pitch = SensorPointer.gripPitch * Float.pi / 180
        near(state.grip.pose.forward, Vec3(0, sin(pitch), -cos(pitch)))
        // Tilting the ray up tilts the grip with it.
        pointer.tilt = 30
        near(try XCTUnwrap(pointer.controller(head: head, at: 1)).aim!.forward, Vec3(0, 0.5, -Float(3).squareRoot() / 2))
        pointer.tilt = 0
        XCTAssertNotNil(state.aim)
    }

    func testTurningAndTilting() throws {
        let pointer = SensorPointer()
        feed(pointer, heading: 0.4)
        _ = pointer.controller(head: head, at: 1)
        // A quarter turn to the left about the vertical swings the ray to the left.
        feed(pointer, heading: 0.4 + .pi / 2)
        near(try XCTUnwrap(pointer.controller(head: head, at: 1)).aim!.forward, Vec3(-1, 0, 0))
        // Raising the top edge by 30 degrees raises the ray.
        feed(pointer, heading: 0.4, pitch: .pi / 6)
        near(try XCTUnwrap(pointer.controller(head: head, at: 1)).aim!.forward, Vec3(0, 0.5, -Float(3).squareRoot() / 2))
        // Recentering takes the current heading as straight ahead of wherever the head now faces.
        feed(pointer, heading: 2)
        pointer.recenter()
        let turned = Pose(position: head.position, right: Vec3(0, 0, -1), up: Vec3(0, 1, 0), forward: Vec3(-1, 0, 0))
        let state = try XCTUnwrap(pointer.controller(head: turned, at: 1))
        near(state.aim!.forward, Vec3(-1, 0, 0))
        // The spot in front of the chest turns with the head.
        near(state.grip.pose.position, head.position + Vec3(-0.1, -0.35, 0))
    }

    func testCenteringWaitsWhilePointingUp() throws {
        let pointer = SensorPointer()
        feed(pointer, heading: 1, pitch: .pi / 2)
        near(try XCTUnwrap(pointer.controller(head: head, at: 1)).aim!.forward, Vec3(0, 1, 0))
        feed(pointer, heading: 1)
        near(try XCTUnwrap(pointer.controller(head: head, at: 1)).aim!.forward, Vec3(0, 0, -1))
    }

    func testPressPullsTheTrigger() throws {
        let pointer = SensorPointer()
        feed(pointer, heading: 0, at: 1_000_000_000)
        XCTAssertFalse(pointer.takeClick())
        XCTAssertEqual(try XCTUnwrap(pointer.controller(head: head, at: 1_000_000_000)).trigger, 0)
        pointer.press(true, at: 1_000_000_000)
        XCTAssertTrue(pointer.takeClick())
        XCTAssertFalse(pointer.takeClick())
        pointer.press(false, at: 1_000_000_001)
        // A press shorter than a frame is still seen.
        let brief = try XCTUnwrap(pointer.controller(head: head, at: 1_050_000_000))
        XCTAssertEqual(brief.trigger, 1)
        XCTAssertTrue(brief.triggerTouched)
        XCTAssertEqual(try XCTUnwrap(pointer.controller(head: head, at: 1_200_000_000)).trigger, 0)
        XCTAssertFalse(brief.lowerButton || brief.menuButton)
    }

    func testTouchDecidesWhenTheDeviceIsInUse() throws {
        let pointer = SensorPointer()
        let second: UInt64 = 1_000_000_000
        feed(pointer, heading: 0, at: second)
        // Before any touch events arrive, the controller stays active continuously.
        XCTAssertFalse(pointer.sensesTouch)
        XCTAssertNotNil(pointer.controller(head: head, at: second))
        // Once touch events are reported, the controller is active only while touched and during the linger window.
        pointer.touch(false, at: second)
        XCTAssertTrue(pointer.sensesTouch)
        XCTAssertNil(pointer.controller(head: head, at: second))
        pointer.touch(true, at: second)
        XCTAssertEqual(try XCTUnwrap(pointer.controller(head: head, at: second)).trigger, 0)
        pointer.touch(false, at: second + 1000)
        XCTAssertNotNil(pointer.controller(head: head, at: second + SensorPointer.lingers / 2))
        feed(pointer, heading: 0, at: 2 * second)
        XCTAssertNil(pointer.controller(head: head, at: 2 * second))
        // An external click wakes the controller; the trigger waits for the settle period, fires even after the
        // click ends, and the controller lingers afterward.
        var triggers: [Float?] = []
        for frame in 0..<80 {
            let now = 2 * second + UInt64(frame) * 10_000_000
            feed(pointer, heading: 0, at: now)
            triggers.append(pointer.controller(head: head, clicked: frame == 0, at: now)?.trigger)
        }
        XCTAssertEqual(Array(triggers[0..<10]), Array(repeating: 0, count: 10))
        XCTAssertEqual(Array(triggers[10..<20]), Array(repeating: 1, count: 10))
        XCTAssertEqual(triggers[25], 0)
        XCTAssertNil(triggers[79] ?? nil)
    }

    func testTapsClickAndTapThenTouchHolds() throws {
        let pointer = SensorPointer()
        let ms: UInt64 = 1_000_000
        var now = 1000 * ms
        var asked = now
        /// Asks every 10 ms up to `now`, as a render loop would, and returns the trigger at `now`.
        func trigger() throws -> Float {
            while asked + 10 * ms < now {
                asked += 10 * ms
                feed(pointer, heading: 0, at: asked)
                _ = pointer.controller(head: head, at: asked)
            }
            asked = now
            feed(pointer, heading: 0, at: now)
            return try XCTUnwrap(pointer.controller(head: head, at: now)).trigger
        }
        // A long touch only aims, as does a short one that slides.
        pointer.touch(true, x: 500, y: 500, at: now)
        XCTAssertEqual(try trigger(), 0)
        now += 600 * ms
        pointer.touch(false, at: now)
        XCTAssertEqual(try trigger(), 0)
        now += 1000 * ms
        pointer.touch(true, x: 500, y: 500, at: now)
        pointer.touch(true, x: 900, y: 500, at: now + 50 * ms)
        now += 100 * ms
        pointer.touch(false, at: now)
        XCTAssertEqual(try trigger(), 0)
        // A tap clicks for a moment once the finger lifts.
        now += 1000 * ms
        pointer.touch(true, x: 500, y: 500, at: now)
        XCTAssertEqual(try trigger(), 0)
        now += 100 * ms
        pointer.touch(false, at: now)
        XCTAssertEqual(try trigger(), 1)
        now += 200 * ms
        XCTAssertEqual(try trigger(), 0)
        // A touch straight after the tap holds the trigger until it lifts, however long and far it goes.
        now += 50 * ms
        pointer.touch(true, x: 500, y: 500, at: now)
        XCTAssertEqual(try trigger(), 1)
        now += 2000 * ms
        pointer.touch(true, x: 1200, y: 100, at: now)
        XCTAssertEqual(try trigger(), 1)
        pointer.touch(false, at: now)
        XCTAssertEqual(try trigger(), 0)
        // And that lift is not itself a tap to hold from.
        now += 100 * ms
        pointer.touch(true, x: 500, y: 500, at: now)
        XCTAssertEqual(try trigger(), 0)
    }

    func testThePadIsLaidOutAsButtonsAndAStick() throws {
        let pointer = SensorPointer()
        pointer.pressRise = 2
        pointer.padSpans(x: 0...2000, y: 0...1200)
        let ms: UInt64 = 1_000_000
        var now = 1000 * ms
        var asked = now
        /// Asks every 10 ms up to `now`, as a render loop would, and returns the controller at `now`.
        func state() throws -> ControllerState {
            while asked + 10 * ms < now {
                asked += 10 * ms
                feed(pointer, heading: 0, at: asked)
                _ = pointer.controller(head: head, at: asked)
            }
            asked = now
            feed(pointer, heading: 0, at: now)
            return try XCTUnwrap(pointer.controller(head: head, at: now))
        }
        // A thumb resting on the top left rests on the upper button, and pressing down there presses it.
        pointer.touch(true, x: 400, y: 200, pressure: 0.01, at: now)
        now += 300 * ms
        var got = try state()
        XCTAssertTrue(got.upperButtonTouched)
        XCTAssertFalse(got.upperButton || got.lowerButton || got.stickTouched)
        pointer.touch(true, x: 400, y: 200, pressure: 0.08, at: now)
        now += 50 * ms
        got = try state()
        XCTAssertTrue(got.upperButton)
        XCTAssertEqual(got.trigger, 0)
        XCTAssertFalse(got.lowerButton)
        pointer.touch(false, at: now)
        now += 60 * ms      // A press lasts a tenth of a second at the least.
        XCTAssertFalse(try state().upperButton)
        // A tap on the top right clicks the lower button.
        now += 1000 * ms
        pointer.touch(true, x: 1600, y: 200, pressure: 0.01, at: now)
        now += 100 * ms
        pointer.touch(false, at: now)
        now += 120 * ms
        got = try state()
        XCTAssertTrue(got.lowerButton)
        XCTAssertEqual(got.trigger, 0)
        // Set down in the rest, the thumb pushes the stick by how far it slides from there.
        now += 1000 * ms
        pointer.touch(true, x: 1000, y: 800, pressure: 0.01, at: now)
        now += 300 * ms
        got = try state()
        XCTAssertTrue(got.stickTouched)
        XCTAssertEqual(got.stickX, 0)
        pointer.touch(true, x: 1020, y: 800, pressure: 0.01, at: now)
        XCTAssertEqual(try state().stickX, 0)
        pointer.touch(true, x: 1000, y: 800 - 138, pressure: 0.01, at: now)
        got = try state()
        XCTAssertEqual(got.stickX, 0, accuracy: 1e-4)
        XCTAssertEqual(got.stickY, 0.5, accuracy: 0.01)
        // No further than all the way, and pressing down pulls the trigger with the stick still pushed.
        pointer.touch(true, x: 1900, y: 800, pressure: 0.01, at: now)
        XCTAssertEqual(try state().stickX, 1, accuracy: 1e-3)
        pointer.touch(true, x: 1900, y: 800, pressure: 0.08, at: now)
        now += 50 * ms
        got = try state()
        XCTAssertEqual(got.trigger, 1)
        XCTAssertEqual(got.stickX, 1, accuracy: 1e-3)
        // Sliding up onto a button with the trigger held lets the stick go but keeps the trigger.
        pointer.touch(true, x: 1900, y: 100, pressure: 0.08, at: now)
        got = try state()
        XCTAssertEqual(got.trigger, 1)
        XCTAssertEqual(got.stickX, 0)
        XCTAssertTrue(got.lowerButtonTouched)
        XCTAssertFalse(got.lowerButton || got.stickTouched)
        // Eased off there and pressed again, it is the button.
        pointer.touch(true, x: 1900, y: 100, pressure: 0.01, at: now)
        now += 60 * ms      // A press lasts a tenth of a second at the least.
        XCTAssertEqual(try state().trigger, 0)
        pointer.touch(true, x: 1900, y: 100, pressure: 0.08, at: now)
        now += 50 * ms
        got = try state()
        XCTAssertTrue(got.lowerButton)
        XCTAssertEqual(got.trigger, 0)
        // Across to the other button, then back down onto the stick, which starts again from where it came on.
        pointer.touch(true, x: 600, y: 100, pressure: 0.01, at: now)
        now += 60 * ms      // A press lasts a tenth of a second at the least.
        got = try state()
        XCTAssertTrue(got.upperButtonTouched)
        XCTAssertFalse(got.lowerButton || got.lowerButtonTouched)
        pointer.touch(true, x: 600, y: 500, pressure: 0.01, at: now)
        got = try state()
        XCTAssertTrue(got.stickTouched)
        XCTAssertEqual(got.stickY, 0)
        pointer.touch(true, x: 600, y: 740, pressure: 0.01, at: now)
        XCTAssertEqual(try state().stickY, -1, accuracy: 1e-3)
        // The left edge squeezes the grip for as long as the finger is on it, and a press there pulls the trigger too.
        pointer.touch(true, x: 100, y: 700, pressure: 0.01, at: now)
        got = try state()
        XCTAssertEqual(got.squeeze, 1)
        XCTAssertEqual(got.stickY, 0)
        XCTAssertEqual(got.trigger, 0)
        pointer.touch(true, x: 100, y: 700, pressure: 0.08, at: now)
        now += 50 * ms
        got = try state()
        XCTAssertEqual(got.squeeze, 1)
        XCTAssertEqual(got.trigger, 1)
        pointer.touch(false, at: now)
        now += 60 * ms      // A press lasts a tenth of a second at the least.
        got = try state()
        XCTAssertEqual(got.squeeze, 0)
        XCTAssertEqual(got.trigger, 0)
        // In the left hand the grip is on the right edge instead.
        pointer.inLeftHand = true
        now += 1000 * ms
        pointer.touch(true, x: 100, y: 700, pressure: 0.01, at: now)
        XCTAssertEqual(try state().squeeze, 0)
        pointer.touch(true, x: 1900, y: 700, pressure: 0.01, at: now)
        XCTAssertEqual(try state().squeeze, 1)
        pointer.touch(false, at: now)
        pointer.inLeftHand = false
        // A tap on the bottom strip clicks the menu button and nothing else.
        now += 1000 * ms
        pointer.touch(true, x: 1000, y: 1100, pressure: 0.01, at: now)
        XCTAssertFalse(try state().menuButton)
        now += 100 * ms
        pointer.touch(false, at: now)
        now += 120 * ms
        got = try state()
        XCTAssertTrue(got.menuButton)
        XCTAssertEqual(got.trigger, 0)
        now += 300 * ms
        XCTAssertFalse(try state().menuButton)
    }

    func testPressingDownPullsTheTrigger() throws {
        let pointer = SensorPointer()
        pointer.pressRise = 2
        let ms: UInt64 = 1_000_000
        var now = 1000 * ms
        var asked = now
        /// Asks every 10 ms up to `now`, as a render loop would, and returns the trigger at `now`.
        func trigger() throws -> Float {
            while asked + 10 * ms < now {
                asked += 10 * ms
                feed(pointer, heading: 0, at: asked)
                _ = pointer.controller(head: head, at: asked)
            }
            asked = now
            feed(pointer, heading: 0, at: now)
            return try XCTUnwrap(pointer.controller(head: head, at: now)).trigger
        }
        // Initial landing pressure sets the resting baseline rather than firing a press.
        pointer.touch(true, pressure: 0.01, at: now)
        pointer.touch(true, pressure: 0.02, at: now + 40 * ms)
        now += 90 * ms
        asked = now
        pointer.touch(true, pressure: 0.02, at: now)
        // A press right as the controller appears waits briefly so the host sees the button transition down.
        pointer.touch(true, pressure: 0.055, at: now)
        XCTAssertEqual(try trigger(), 0)
        now += 50 * ms
        XCTAssertEqual(try trigger(), 0)
        now += 60 * ms
        XCTAssertEqual(try trigger(), 1)
        // The press stays held until pressure drops well below the trigger threshold.
        now += 150 * ms
        pointer.touch(true, pressure: 0.04, at: now)
        XCTAssertEqual(try trigger(), 1)
        pointer.touch(true, pressure: 0.025, at: now)
        XCTAssertEqual(try trigger(), 0)
        // Gradually rolling a thumb flat raises the resting baseline without triggering, and a press still
        // requires a rapid rise above that new baseline.
        for step in 1...150 {
            now += 20 * ms
            pointer.touch(true, pressure: 0.025 + 0.045 * Float(step) / 150, at: now)
            XCTAssertEqual(try trigger(), 0)
        }
        now += 500 * ms
        pointer.touch(true, pressure: 0.07, at: now)
        XCTAssertEqual(try trigger(), 0)
        pointer.touch(true, pressure: 0.15, at: now)
        XCTAssertEqual(try trigger(), 1)
        now += 150 * ms
        pointer.touch(true, pressure: 0.07, at: now)
        XCTAssertEqual(try trigger(), 0)
        // Lifting after a quick firm press does not fire an extra tap.
        pointer.touch(true, pressure: 0.2, at: now)
        now += 100 * ms
        pointer.touch(false, at: now)
        XCTAssertEqual(try trigger(), 0)
        // With pressure clicks disabled, only taps click.
        pointer.pressRise = 0
        now += 1000 * ms
        pointer.touch(true, pressure: 0.2, at: now)
        pointer.touch(true, pressure: 0.2, at: now)
        XCTAssertEqual(try trigger(), 0)
    }

    func testPressHoldsTheRayStill() throws {
        let pointer = SensorPointer()
        pointer.pressRise = 2
        let ms: UInt64 = 1_000_000
        var now = 1000 * ms
        func forward(_ heading: Float) throws -> Vec3 {
            feed(pointer, heading: heading, at: now)
            return try XCTUnwrap(pointer.controller(head: head, at: now)).aim!.forward
        }
        func at(_ heading: Float) -> Vec3 { Vec3(-sin(heading), 0, -cos(heading)) }
        pointer.touch(true, pressure: 0.02, at: now)
        // Resting and aiming straight ahead for a while, then the press nudges the device 2 degrees.
        for _ in 0..<10 {
            near(try forward(0), at(0))
            now += 20 * ms
        }
        let nudge = 2 * Float.pi / 180
        for _ in 0..<4 {
            _ = try forward(nudge)
            now += 20 * ms
        }
        pointer.touch(true, pressure: 0.06, at: now)
        // The ray goes back to where it pointed before the nudge and stays there through the press.
        near(try forward(nudge), at(0))
        now += 200 * ms
        near(try forward(nudge * 1.5), at(0))
        // Turning past the breakaway angle resumes tracking smoothly from the held pose (for drags).
        let far = 10 * Float.pi / 180
        near(try forward(far), at(far - nudge), 2e-3)
        // After release, hold the ray briefly so the release settles before snapping back to live orientation.
        pointer.touch(true, pressure: 0.01, at: now)
        near(try forward(far), at(far - nudge), 2e-3)
        now += SensorPointer.steadyAfter + ms
        near(try forward(far), at(far))
    }

    func testFollowsTheHandWhenItIsTracked() throws {
        let pointer = SensorPointer()
        let second: UInt64 = 1_000_000_000
        feed(pointer, heading: 0, at: second)
        let palm = Vec3(1.3, 1.1, 1.6)
        near(try XCTUnwrap(pointer.controller(head: head, hand: palm, at: second)).grip.pose.position, palm)
        // Losing sight of the hand keeps it where it was beside the body for a moment, then falls back to the chest.
        feed(pointer, heading: 0, at: second + 500_000_000)
        near(try XCTUnwrap(pointer.controller(head: head, at: second + 500_000_000)).grip.pose.position, palm)
        feed(pointer, heading: 0, at: 3 * second)
        near(try XCTUnwrap(pointer.controller(head: head, at: 3 * second)).grip.pose.position, head.position + Vec3(0, -0.35, -0.1))
    }

    func testFusingGyroscopeAndAccelerometer() throws {
        let pointer = SensorPointer()
        pointer.fuses = true
        // Lying flat, gravity is felt along the device's +z.
        pointer.gyroscope(x: 0, y: 0, z: 0, timestamp: 0, at: 1)
        pointer.accelerometer(x: 0, y: 0, z: 9.81)
        near(try XCTUnwrap(pointer.controller(head: head, at: 1)).aim!.forward, Vec3(0, 0, -1))
        // Turning at 90 degrees a second about the device's +z (up) for a second swings the ray a quarter turn left.
        for step in 1...200 {
            pointer.gyroscope(x: 0, y: 0, z: .pi / 2, timestamp: Int64(step) * 5_000_000, at: 1)
            pointer.accelerometer(x: 0, y: 0, z: 9.81)
        }
        let turned = try XCTUnwrap(pointer.controller(head: head, at: 1))
        near(turned.aim!.forward, Vec3(-1, 0, 0), 0.02)
        // Its spin is about the controller's own up axis, and the rotation vector is ignored while fusing.
        near(turned.grip.worldAngularVelocity, Vec3(0, .pi / 2, 0))
        feed(pointer, heading: 3)
        near(try XCTUnwrap(pointer.controller(head: head, at: 1)).aim!.forward, Vec3(-1, 0, 0), 0.02)
    }

    func testGyroscopeCarriesRotationVectorOn() throws {
        let pointer = SensorPointer()
        feed(pointer, heading: 0, at: 1_000_000_000)
        _ = pointer.controller(head: head, at: 1_000_000_000)
        // Turning left at 1 rad/s: two gyroscope readings 10 ms apart, then asked 10 ms after the last.
        pointer.gyroscope(x: 0, y: 0, z: 1, timestamp: 0, at: 1_000_000_000)
        pointer.gyroscope(x: 0, y: 0, z: 1, timestamp: 10_000_000, at: 1_010_000_000)
        let ahead = try XCTUnwrap(pointer.controller(head: head, at: 1_020_000_000)).aim!.forward
        near(ahead, Vec3(-sin(0.02), 0, -cos(0.02)), 1e-4)
        // The guess stops growing once the readings are overdue, and the next rotation vector replaces it.
        let late = try XCTUnwrap(pointer.controller(head: head, at: 1_200_000_000)).aim!.forward
        near(late, Vec3(-sin(0.04), 0, -cos(0.04)), 1e-4)
        pointer.gyroscope(x: 0, y: 0, z: 0, timestamp: 20_000_000, at: 1_200_000_000)
        feed(pointer, heading: 0.5, at: 1_200_000_000)
        near(try XCTUnwrap(pointer.controller(head: head, at: 1_200_000_000)).aim!.forward, Vec3(-sin(0.5), 0, -cos(0.5)), 1e-4)
    }

    func testAccelerometerLevelsATiltedStart() throws {
        let pointer = SensorPointer()
        pointer.fuses = true
        pointer.gyroscope(x: 0, y: 0, z: 0, timestamp: 0, at: 1)
        // Raising the top edge 30 degrees projects part of gravity onto the device's +y axis.
        pointer.accelerometer(x: 0, y: 9.81 * 0.5, z: 9.81 * Float(3).squareRoot() / 2)
        near(try XCTUnwrap(pointer.controller(head: head, at: 1)).aim!.forward, Vec3(0, 0.5, -Float(3).squareRoot() / 2))
    }

    func testPlacementDefaultsAndSettings() throws {
        XCTAssertEqual(HeadsetQuirks.identify(manufacturer: "XREAL", model: "Aura", device: "aura", product: "aura"), .xrealAura)
        XCTAssertEqual(HeadsetQuirks(.xrealAura).sensorPlacement, .hand)
        XCTAssertEqual(HeadsetQuirks(.galaxyXR).sensorPlacement, .head)
        XCTAssertEqual(HeadsetQuirks.identify(manufacturer: "samsung", model: "SM-I610", device: "xrvst2", product: "xrvst2"), .galaxyXR)
        var settings = Settings()
        XCTAssertNil(settings.sensorPlacement)
        settings.sensorPlacement = .hand
        settings.sensorInLeftHand = true
        let read = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(read.sensorPlacement, .hand)
        XCTAssertTrue(read.sensorInLeftHand)
        XCTAssertNil(settings.resetToDefaults().sensorPlacement)
    }
}
