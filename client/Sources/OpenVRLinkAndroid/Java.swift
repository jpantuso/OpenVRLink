// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if os(Android)
import Android
import CAndroidNDK
import Foundation

/// Calls Android framework APIs over JNI when the C NDK does not expose them, such as runtime permissions,
/// starting activities, and reading the user-assigned device name.
///
/// Methods look up standard Android classes by name and signature so the APK does not need custom Java
/// subclasses. If a JNI call throws a Java exception, `Java` clears it and returns `nil` or `false`.
struct Java {
    let env: UnsafeMutablePointer<JNIEnv?>
    private var calls: JNINativeInterface { env.pointee!.pointee }

    /// Runs `body` with the calling thread attached to the virtual machine, detaching again if it was not
    /// attached before. Local references made inside are released on return.
    static func attached<Result>(to vm: UnsafeMutablePointer<JavaVM?>, _ body: (Java) -> Result) -> Result? {
        var raw: UnsafeMutableRawPointer?
        var attachedHere = false
        if vm.pointee!.pointee.GetEnv(vm, &raw, JNI_VERSION_1_6) != JNI_OK {
            var environment: UnsafeMutablePointer<JNIEnv?>?
            guard vm.pointee!.pointee.AttachCurrentThread(vm, &environment, nil) == JNI_OK else { return nil }
            raw = UnsafeMutableRawPointer(environment)
            attachedHere = true
        }
        defer { if attachedHere { _ = vm.pointee!.pointee.DetachCurrentThread(vm) } }
        guard let raw else { return nil }
        let java = Java(env: raw.assumingMemoryBound(to: JNIEnv?.self))
        guard java.calls.PushLocalFrame(java.env, 32) == JNI_OK else { return nil }
        defer { _ = java.calls.PopLocalFrame(java.env, nil) }
        return body(java)
    }

    /// Clears any pending Java exception and returns `true` if one was thrown.
    @discardableResult
    private func threw() -> Bool {
        guard calls.ExceptionCheck(env) != 0 else { return false }
        calls.ExceptionClear(env)
        return true
    }

    func string(_ text: String) -> jobject? {
        calls.NewStringUTF(env, text)
    }

    func text(_ string: jobject?) -> String? {
        guard let string, let characters = calls.GetStringUTFChars(env, string, nil) else { return nil }
        defer { calls.ReleaseStringUTFChars(env, string, characters) }
        return String(cString: characters)
    }

    func strings(_ texts: [String]) -> jobject? {
        guard let kind = calls.FindClass(env, "java/lang/String"),
              let array = calls.NewObjectArray(env, jsize(texts.count), kind, nil)
        else { return nil }
        for (index, text) in texts.enumerated() { calls.SetObjectArrayElement(env, array, jsize(index), string(text)) }
        return array
    }

    private func method(of object: jobject?, _ name: String, _ signature: String) -> jmethodID? {
        guard let object, let kind = calls.GetObjectClass(env, object) else { return nil }
        let found = calls.GetMethodID(env, kind, name, signature)
        return threw() ? nil : found
    }

    func object(_ target: jobject?, _ name: String, _ signature: String, _ arguments: [jvalue] = []) -> jobject? {
        guard let method = method(of: target, name, signature) else { return nil }
        let result = calls.CallObjectMethodA(env, target, method, arguments)
        return threw() ? nil : result
    }

    func int(_ target: jobject?, _ name: String, _ signature: String, _ arguments: [jvalue] = []) -> Int32? {
        guard let method = method(of: target, name, signature) else { return nil }
        let result = calls.CallIntMethodA(env, target, method, arguments)
        return threw() ? nil : result
    }

    func bool(_ target: jobject?, _ name: String, _ signature: String, _ arguments: [jvalue] = []) -> Bool? {
        guard let method = method(of: target, name, signature) else { return nil }
        let result = calls.CallBooleanMethodA(env, target, method, arguments)
        return threw() ? nil : result != 0
    }

    func float(_ target: jobject?, _ name: String, _ signature: String, _ arguments: [jvalue] = []) -> Float? {
        guard let method = method(of: target, name, signature) else { return nil }
        let result = calls.CallFloatMethodA(env, target, method, arguments)
        return threw() ? nil : result
    }

    func long(_ target: jobject?, _ name: String, _ signature: String, _ arguments: [jvalue] = []) -> Int64? {
        guard let method = method(of: target, name, signature) else { return nil }
        let result = calls.CallLongMethodA(env, target, method, arguments)
        return threw() ? nil : result
    }

    /// Returns the non-null elements of a Java object array.
    func elements(_ array: jobject?) -> [jobject] {
        guard let array else { return [] }
        return (0..<calls.GetArrayLength(env, array)).compactMap { calls.GetObjectArrayElement(env, array, $0) }
    }

    /// Returns the elements of a Java `int[]` array.
    func ints(_ array: jobject?) -> [Int32] {
        guard let array else { return [] }
        let count = Int(calls.GetArrayLength(env, array))
        guard count > 0 else { return [] }
        var values = [jint](repeating: 0, count: count)
        values.withUnsafeMutableBufferPointer { buffer in
            calls.GetIntArrayRegion(env, array, 0, jsize(count), buffer.baseAddress)
        }
        return threw() ? [] : values
    }

    @discardableResult
    func void(_ target: jobject?, _ name: String, _ signature: String, _ arguments: [jvalue] = []) -> Bool {
        guard let method = method(of: target, name, signature) else { return false }
        calls.CallVoidMethodA(env, target, method, arguments)
        return !threw()
    }

    func staticObject(_ className: String, _ name: String, _ signature: String, _ arguments: [jvalue] = []) -> jobject? {
        guard let kind = calls.FindClass(env, className), !threw(),
              let method = calls.GetStaticMethodID(env, kind, name, signature), !threw()
        else {
            threw()
            return nil
        }
        let result = calls.CallStaticObjectMethodA(env, kind, method, arguments)
        return threw() ? nil : result
    }

    func new(_ className: String, _ signature: String = "()V", _ arguments: [jvalue] = []) -> jobject? {
        guard let kind = calls.FindClass(env, className), !threw(),
              let method = calls.GetMethodID(env, kind, "<init>", signature), !threw()
        else {
            threw()
            return nil
        }
        let result = calls.NewObjectA(env, kind, method, arguments)
        return threw() ? nil : result
    }

    /// Returns a reference to `object` that stays valid across threads and JNI frames until `release(_:)`.
    func retained(_ object: jobject?) -> jobject? {
        object.flatMap { calls.NewGlobalRef(env, $0) }
    }

    func release(_ object: jobject) {
        calls.DeleteGlobalRef(env, object)
    }

    func stringField(_ target: jobject?, _ name: String) -> String? {
        guard let target, let kind = calls.GetObjectClass(env, target),
              let field = calls.GetFieldID(env, kind, name, "Ljava/lang/String;"), !threw()
        else {
            threw()
            return nil
        }
        return text(calls.GetObjectField(env, target, field))
    }

    func intField(_ target: jobject?, _ name: String) -> Int32? {
        guard let target, let kind = calls.GetObjectClass(env, target),
              let field = calls.GetFieldID(env, kind, name, "I"), !threw()
        else {
            threw()
            return nil
        }
        return calls.GetIntField(env, target, field)
    }
}

/// Wraps `android.app.Activity` calls over JNI.
struct ActivityCalls {
    let java: Java
    /// Underlying Java `Activity` reference (`ANativeActivity.clazz`).
    let activity: jobject

    /// Returns whether `permission` is currently granted.
    func has(_ permission: String) -> Bool {
        java.int(activity, "checkSelfPermission", "(Ljava/lang/String;)I", [jvalue(l: java.string(permission))]) == 0
    }

    /// Returns whether `permission` is defined on this system (Android XR permissions do not exist on other
    /// headsets and would be auto-denied without a dialog).
    func knows(_ permission: String) -> Bool {
        let packages = java.object(activity, "getPackageManager", "()Landroid/content/pm/PackageManager;")
        return java.object(packages, "getPermissionInfo", "(Ljava/lang/String;I)Landroid/content/pm/PermissionInfo;",
                           [jvalue(l: java.string(permission)), jvalue(i: 0)]) != nil
    }

    /// Displays the system runtime permission dialog for `permissions`. Because receiving
    /// `onRequestPermissionsResult` requires a Java `Activity` subclass, callers watch activity pause/resume and
    /// re-check `has(_:)`.
    func request(_ permissions: [String]) {
        java.void(activity, "requestPermissions", "([Ljava/lang/String;I)V", [jvalue(l: java.strings(permissions)), jvalue(i: 1)])
    }

    /// Returns connected Ethernet and USB networks as `(interfaceName, networkHandle)` pairs for
    /// `android_setsocknetwork`. Requires `ACCESS_NETWORK_STATE`.
    func wiredNetworks() -> [(name: String, handle: Int64)] {
        let manager = java.object(activity, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;",
                                  [jvalue(l: java.string("connectivity"))])
        let networks = java.elements(java.object(manager, "getAllNetworks", "()[Landroid/net/Network;"))
        return networks.compactMap { network in
            let can = java.object(manager, "getNetworkCapabilities", "(Landroid/net/Network;)Landroid/net/NetworkCapabilities;",
                                  [jvalue(l: network)])
            // NetworkCapabilities.TRANSPORT_ETHERNET = 3, TRANSPORT_USB = 8.
            guard [3, 8].contains(where: { java.bool(can, "hasTransport", "(I)Z", [jvalue(i: $0)]) == true }) else { return nil }
            let link = java.object(manager, "getLinkProperties", "(Landroid/net/Network;)Landroid/net/LinkProperties;", [jvalue(l: network)])
            guard let name = java.text(java.object(link, "getInterfaceName", "()Ljava/lang/String;")),
                  let handle = java.long(network, "getNetworkHandle", "()J")
            else { return nil }
            return (name, handle)
        }
    }

    /// Acquires a `WifiManager.WifiLock` in `WIFI_MODE_FULL_LOW_LATENCY` mode (matching `vrlink`'s
    /// `WifiLock::Lock`), disabling Wi-Fi power save while the app is foregrounded. Returns a global JNI
    /// reference to pass to `drop(wifiLock:)`, or `nil` on failure. Requires `WAKE_LOCK`.
    func holdWifiLock() -> jobject? {
        let context = java.object(activity, "getApplicationContext", "()Landroid/content/Context;")
        let manager = java.object(context, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;", [jvalue(l: java.string("wifi"))])
        // WifiManager.WIFI_MODE_FULL_LOW_LATENCY = 4 (Android 10 and later).
        let held = java.object(manager, "createWifiLock", "(ILjava/lang/String;)Landroid/net/wifi/WifiManager$WifiLock;",
                               [jvalue(i: 4), jvalue(l: java.string("OpenVRLink"))])
        guard java.void(held, "acquire", "()V"), java.bool(held, "isHeld", "()Z") == true else { return nil }
        return java.retained(held)
    }

    func drop(wifiLock: jobject) {
        java.void(wifiLock, "release", "()V")
        java.release(wifiLock)
    }

    /// Reads the user-assigned device name from `Settings.Global`, if set.
    func deviceName() -> String? {
        let resolver = java.object(activity, "getContentResolver", "()Landroid/content/ContentResolver;")
        let name = java.text(java.staticObject("android/provider/Settings$Global", "getString",
                                               "(Landroid/content/ContentResolver;Ljava/lang/String;)Ljava/lang/String;",
                                               [jvalue(l: resolver), jvalue(l: java.string("device_name"))]))
        return name?.isEmpty == false ? name : nil
    }

    /// Returns the launched component class name (for example, `android.app.NativeActivity` or the `.Panel` alias).
    func componentClass() -> String? {
        let intent = java.object(activity, "getIntent", "()Landroid/content/Intent;")
        let component = java.object(intent, "getComponent", "()Landroid/content/ComponentName;")
        return java.text(java.object(component, "getClassName", "()Ljava/lang/String;"))
    }

    /// Requests or releases pointer capture on the activity window and returns whether capture is active.
    /// Under pointer capture, touchpad input arrives as `SOURCE_TOUCHPAD` motion events instead of moving a cursor.
    func capturePointer(_ wanted: Bool) -> Bool {
        let window = java.object(activity, "getWindow", "()Landroid/view/Window;")
        guard let view = java.object(window, "getDecorView", "()Landroid/view/View;") else { return false }
        let has = java.bool(view, "hasPointerCapture", "()Z") ?? false
        if has != wanted { _ = java.void(view, wanted ? "requestPointerCapture" : "releasePointerCapture", "()V") }
        return has
    }

    /// Returns whether any connected Android input device supports `source` (for example, `AINPUT_SOURCE_TOUCHPAD`).
    func hasInputSource(_ source: Int32) -> Bool {
        let ids = java.ints(java.staticObject("android/view/InputDevice", "getDeviceIds", "()[I"))
        for id in ids {
            let device = java.staticObject("android/view/InputDevice", "getDevice", "(I)Landroid/view/InputDevice;", [jvalue(i: id)])
            if let sources = java.int(device, "getSources", "()I"), sources & source == source { return true }
        }
        return false
    }

    /// Returns the min/max range reported by `InputDevice.getMotionRange` for an axis (`AXIS_X` = 0, `AXIS_Y` = 1)
    /// and input source.
    func motionRange(device: Int32, axis: Int32, source: Int32) -> ClosedRange<Float>? {
        let device = java.staticObject("android/view/InputDevice", "getDevice", "(I)Landroid/view/InputDevice;", [jvalue(i: device)])
        let range = java.object(device, "getMotionRange", "(II)Landroid/view/InputDevice$MotionRange;", [jvalue(i: axis), jvalue(i: source)])
        guard let low = java.float(range, "getMin", "()F"), let high = java.float(range, "getMax", "()F"), high > low else { return nil }
        return low...high
    }

    /// Triggers a single vibration pulse at strength `0...1`. Requires the `VIBRATE` permission.
    func vibrate(milliseconds: Int64, strength: Float) {
        guard let vibrator = java.object(activity, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;",
                                         [jvalue(l: java.string("vibrator"))]) else { return }
        let effect = java.staticObject("android/os/VibrationEffect", "createOneShot", "(JI)Landroid/os/VibrationEffect;",
                                       [jvalue(j: milliseconds), jvalue(i: Int32(max(1, min(255, strength * 255))))])
        guard let effect else { return }
        // Use USAGE_PHYSICAL_EMULATION (API 33) so haptics still play on headsets that suppress touch feedback.
        if let usage = java.staticObject("android/os/VibrationAttributes", "createForUsage", "(I)Landroid/os/VibrationAttributes;",
                                         [jvalue(i: 34)]),
           java.void(vibrator, "vibrate", "(Landroid/os/VibrationEffect;Landroid/os/VibrationAttributes;)V", [jvalue(l: effect), jvalue(l: usage)]) {
            return
        }
        java.void(vibrator, "vibrate", "(Landroid/os/VibrationEffect;)V", [jvalue(l: effect)])
    }

    func packageName() -> String? {
        java.text(java.object(activity, "getPackageName", "()Ljava/lang/String;"))
    }

    private func packageInfo() -> jobject? {
        let packages = java.object(activity, "getPackageManager", "()Landroid/content/pm/PackageManager;")
        return java.object(packages, "getPackageInfo", "(Ljava/lang/String;I)Landroid/content/pm/PackageInfo;",
                           [jvalue(l: java.string(packageName() ?? "")), jvalue(i: 0)])
    }

    /// Returns `versionName` from the package's `PackageInfo`.
    func versionName() -> String? {
        java.stringField(packageInfo(), "versionName")
    }

    /// Returns `versionCode` (the build number) from the package's `PackageInfo`.
    func versionCode() -> Int32? {
        java.intField(packageInfo(), "versionCode")
    }

    /// Launches another activity in this package in a new task.
    @discardableResult
    func start(activityClass: String) -> Bool {
        guard let package = packageName(), let intent = java.new("android/content/Intent") else { return false }
        _ = java.object(intent, "setClassName", "(Ljava/lang/String;Ljava/lang/String;)Landroid/content/Intent;",
                        [jvalue(l: java.string(package)), jvalue(l: java.string(activityClass))])
        _ = java.object(intent, "addFlags", "(I)Landroid/content/Intent;", [jvalue(i: 0x1000_0000)])       // FLAG_ACTIVITY_NEW_TASK
        return java.void(activity, "startActivity", "(Landroid/content/Intent;)V", [jvalue(l: intent)])
    }
}
#endif
