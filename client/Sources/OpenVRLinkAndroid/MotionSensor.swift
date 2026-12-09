// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if os(Android)
import Android
import CAndroidNDK
import Foundation
import VRLinkCore

/// Reads Android motion sensors into a `SensorPointer` while enabled via `want(true)`.
///
/// Uses `SensorManager` sensors, which live inside the headset on standalone devices and inside the handheld
/// compute puck on glasses like the XREAL Aura. Prefers Android's fused game rotation vector when available,
/// falling back to gyroscope and accelerometer fusion in `SensorPointer`. Sensors stay off until requested.
final class MotionSensorReader: @unchecked Sendable {
    let pointer = SensorPointer()

    /// Target sampling interval in microseconds; slower sensors run at their minimum supported delay.
    private static let period: Int32 = 2500

    private let package: String
    private let lock = NSLock()
    private var wanted = false, started = false
    private var described = "Motion sensor is idle."

    init(package: String) {
        self.package = package
    }

    /// Returns whether this device exposes a rotation vector sensor or a gyroscope and accelerometer pair.
    static func hasIMU(package: String) -> Bool {
        guard let manager = ASensorManager_getInstanceForPackage(package) else { return false }
        let hasRotation = ASensorManager_getDefaultSensor(manager, Int32(ASENSOR_TYPE_GAME_ROTATION_VECTOR)) != nil
            || ASensorManager_getDefaultSensor(manager, Int32(ASENSOR_TYPE_ROTATION_VECTOR)) != nil
        let hasGyroAccel = ASensorManager_getDefaultSensor(manager, Int32(ASENSOR_TYPE_GYROSCOPE)) != nil
            && ASensorManager_getDefaultSensor(manager, Int32(ASENSOR_TYPE_ACCELEROMETER)) != nil
        return hasRotation || hasGyroAccel
    }

    /// Short status line describing the active sensor for the Input tab.
    var status: String {
        let said = lock.withLock { described }
        return pointer.isLive() || !lock.withLock({ wanted }) ? said : said + " Waiting for readings."
    }

    /// Enables or disables sensor reading. Safe to call every frame.
    func want(_ on: Bool) {
        lock.lock()
        let changed = wanted != on, begin = on && !started
        wanted = on
        if begin { started = true }
        lock.unlock()
        if changed { Log.note("motion sensor: \(on ? "wanted" : "no longer wanted")") }
        guard begin else { return }
        let thread = Thread { [self] in read() }
        thread.name = "motion-sensor"
        thread.start()
    }

    private func say(_ text: String) {
        lock.withLock { described = text }
        Log.note("motion sensor: " + text)
    }

    private func read() {
        guard let looper = ALooper_prepare(0), let manager = ASensorManager_getInstanceForPackage(package),
              let queue = ASensorManager_createEventQueue(manager, looper, 1, nil, nil)
        else {
            say("Could not access Android sensor service.")
            return
        }
        func sensor(_ type: Int32) -> OpaquePointer? { ASensorManager_getDefaultSensor(manager, type) }
        func name(_ sensor: OpaquePointer) -> String {
            [ASensor_getVendor(sensor), ASensor_getName(sensor)].compactMap { $0.map { String(cString: $0) } }.joined(separator: " ")
        }
        let rotation = sensor(Int32(ASENSOR_TYPE_GAME_ROTATION_VECTOR)) ?? sensor(Int32(ASENSOR_TYPE_ROTATION_VECTOR))
        let gyroscope = sensor(Int32(ASENSOR_TYPE_GYROSCOPE)), accelerometer = sensor(Int32(ASENSOR_TYPE_ACCELEROMETER))
        var used: [OpaquePointer] = []
        if let rotation {
            used = [rotation] + (gyroscope.map { [$0] } ?? [])
            pointer.fuses = false
            say("Using \(name(rotation)).")
        } else if let gyroscope, let accelerometer {
            used = [gyroscope, accelerometer]
            pointer.fuses = true
            say("Using \(name(gyroscope)) and \(name(accelerometer)).")
        } else {
            say("No rotation sensor or gyroscope found on this device.")
            return
        }

        /// Shortest delay supported by the sensor, clamped to at least `period`.
        func period(_ sensor: OpaquePointer) -> Int32 { max(MotionSensorReader.period, ASensor_getMinDelay(sensor)) }
        for sensor in used { Log.note("motion sensor: \(name(sensor)) min delay \(ASensor_getMinDelay(sensor)) us") }
        var on = false
        // Count events per sensor type since `countedFrom` to log actual delivery rates.
        var counted: [Int32: Int] = [:], countedFrom = Uptime.nanoseconds, ratesNoted = 0
        var events = [ASensorEvent](repeating: ASensorEvent(), count: 32)
        while true {
            let now = lock.withLock { wanted }
            if now != on {
                on = now
                pointer.reset()
                (counted, countedFrom, ratesNoted) = ([:], Uptime.nanoseconds, 0)
                for sensor in used {
                    if on {
                        if ASensorEventQueue_registerSensor(queue, sensor, period(sensor), 0) < 0 {
                            Log.note("motion sensor: failed to enable \(name(sensor))")
                        }
                    } else {
                        ASensorEventQueue_disableSensor(queue, sensor)
                    }
                }
            }
            // Wake on incoming events while active; otherwise poll occasionally to check `wanted`.
            _ = ALooper_pollOnce(on ? 100 : 300, nil, nil, nil)
            guard on else { continue }
            while true {
                let count = ASensorEventQueue_getEvents(queue, &events, events.count)
                guard count > 0 else { break }
                for index in 0..<Int(count) {
                    let type = events[index].type, timestamp = events[index].timestamp
                    counted[type, default: 0] += 1
                    let v = withUnsafePointer(to: &events[index]) { event -> (Float, Float, Float, Float) in
                        let values = CAndroidSensorValues(event)!
                        return (values[0], values[1], values[2], values[3])
                    }
                    switch type {
                    case Int32(ASENSOR_TYPE_GAME_ROTATION_VECTOR), Int32(ASENSOR_TYPE_ROTATION_VECTOR):
                        pointer.rotationVector(x: v.0, y: v.1, z: v.2, w: v.3)
                    case Int32(ASENSOR_TYPE_GYROSCOPE):
                        pointer.gyroscope(x: v.0, y: v.1, z: v.2, timestamp: timestamp)
                    case Int32(ASENSOR_TYPE_ACCELEROMETER):
                        pointer.accelerometer(x: v.0, y: v.1, z: v.2)
                    default:
                        break
                    }
                }
            }
            // Log delivered rates after 2 s and again after 10 s once rates stabilize.
            let span = Uptime.nanoseconds &- countedFrom
            let due: UInt64 = ratesNoted == 0 ? 2_000_000_000 : 10_000_000_000
            if ratesNoted <= 1 && span >= due {
                let rates = counted.sorted { $0.key < $1.key }.map { "type \($0.key) at \(Int(Double($0.value) / (Double(span) / 1e9))) Hz" }
                Log.note("motion sensor: readings arriving: " + (rates.isEmpty ? "none" : rates.joined(separator: ", ")))
                (counted, countedFrom, ratesNoted) = ([:], Uptime.nanoseconds, ratesNoted + 1)
            }
        }
    }
}
#endif
