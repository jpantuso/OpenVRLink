// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CImGui
import Foundation
import VRLinkCore

/// Renders the `ClientModel` host picker, manual IP keypad, pairing PIN prompt, connection status, and
/// settings UI into an RGBA pixel buffer using Dear ImGui.
///
/// Because output is rasterized on the CPU into a plain RGBA buffer (`PanelPicture`), app shells can upload
/// it to an OpenXR quad swapchain (`XRDisplay.panel`) or blit it directly into a 2D window. The shell updates
/// `pointer` in panel pixel coordinates and calls `update()` once per frame.
///
/// Dear ImGui uses a single global context, so each process creates one `Panel` and accesses it from one
/// thread at a time.
public final class Panel {
    public let model: ClientModel
    public let width: Int, height: Int
    /// Platform capabilities controlling which settings items are shown.
    public var features: SettingsForm.Features
    /// Detected headset quirks (before user overrides) shown in the Quirks tab, or `nil` to hide the tab.
    public var quirks: HeadsetQuirks?
    /// Active quirks from app startup, used to indicate pending changes that require a restart.
    public var quirksInEffect: HeadsetQuirks?
    /// Motion sensor controls and status shown in the Input tab.
    public struct MotionSensor {
        /// Default sensor placement for this headset when the user has not overridden it.
        public var usual: SensorPlacement
        /// Realigns the handheld pointer ray with the current head direction.
        public var recenter: () -> Void
        /// Short status line describing the active motion sensor.
        public var status: () -> String
        /// Returns and clears whether the trackpad was clicked since the last check, used to confirm recentering.
        public var takeClick: () -> Bool

        public init(usual: SensorPlacement, recenter: @escaping () -> Void, status: @escaping () -> String,
                    takeClick: @escaping () -> Bool = { false }) {
            self.usual = usual
            self.recenter = recenter
            self.status = status
            self.takeClick = takeClick
        }
    }

    /// Device motion sensor configuration, or `nil` to hide the Input tab on platforms without a trackpad + IMU.
    public var motionSensor: MotionSensor?
    private let recenterLock = NSLock()
    private var recenterAsked = false
    /// When `true` and trackpad controller emulation is active, shows the recenter prompt. Thread-safe.
    public var asksRecenter: Bool {
        get { recenterLock.withLock { recenterAsked } }
        set { recenterLock.withLock { recenterAsked = newValue } }
    }
    /// Timestamp when the recenter prompt became visible, used to ignore clicks during the hysteresis window.
    private var recenterPromptShownAt: UInt64?
    /// Hysteresis (nanoseconds) after opening the recenter prompt before a trackpad click confirms recentering.
    var recenterHysteresis: UInt64 = 500_000_000
    /// Subtitle displayed next to the header (for example, app version and device model).
    public var caption = ""
    /// Optional footer hint explaining how to toggle the panel while streaming.
    public var hint = ""
    /// Current pointer position in pixels from the top-left corner and button state, or `nil` when inactive.
    public var pointer: (x: Float, y: Float, pressed: Bool)?
    /// Vertical thumbstick deflection in `-1...1` (positive up) used to scroll the active list under the
    /// pointer, or at the center of the panel when no pointer ray hits it.
    public var scroll: Float = 0
    /// Action invoked when the top-right close button (`X`) is pressed; when `nil`, the close button is hidden.
    public var onClose: (() -> Void)?
    /// Heading of the release notes while they are on screen in place of the tabs.
    private var notesHeading: String?
    private var notesPlatform = ReleaseNotes.Platform.android
    /// Scroll speed in wheel steps per second at full thumbstick deflection.
    private static let scrollRate: Float = 4
    /// Whether to draw a cursor dot at `pointer` (enabled for ray pointers, disabled for direct touch).
    public var showsPointer = false
    /// Most recently rasterized RGBA image of the panel.
    public private(set) var picture: PanelPicture

    private let rasterizer: PanelRasterizer
    private var lastDrawn: UInt64 = 0
    private var lastUpdate = Uptime.nanoseconds
    /// In-progress keypad input for an IP address or pairing PIN.
    private var typed = ""
    private var typing = false
    private let unit: Float

    /// Candidate system font paths tried in order; falls back to ImGui's built-in bitmap font if none exist.
    public static let systemFonts = [
        "/system/fonts/Roboto-Regular.ttf", "/system/fonts/NotoSans-Regular.ttf", "/system/fonts/DroidSans.ttf",
        "/System/Library/Fonts/Supplemental/Arial.ttf", "/Library/Fonts/Arial.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", "/usr/share/fonts/TTF/DejaVuSans.ttf",
        "C:\\Windows\\Fonts\\segoeui.ttf",
    ]

    /// - Parameters:
    ///   - width, height: Output image dimensions in pixels. Layout metrics are authored at 1280x800 and scale with `height`.
    public init(model: ClientModel, features: SettingsForm.Features, width: Int = 1280, height: Int = 800,
                fonts: [String] = Panel.systemFonts) {
        self.model = model
        self.features = features
        self.width = width
        self.height = height
        picture = PanelPicture(width: width, height: height)
        unit = Float(height) / 800
        let font = fonts.first { FileManager.default.isReadableFile(atPath: $0) }
        igCreate(font, (30 * unit).rounded(), 2 * unit)
        var pixels: UnsafePointer<UInt8>?
        var atlasWidth: Int32 = 0, atlasHeight: Int32 = 0
        igFontAtlas(&pixels, &atlasWidth, &atlasHeight)
        rasterizer = PanelRasterizer(atlas: Array(UnsafeBufferPointer(start: pixels, count: Int(atlasWidth * atlasHeight))),
                                     atlasWidth: Int(atlasWidth), atlasHeight: Int(atlasHeight))
        igStyleRounding(24 * unit, 12 * unit, 10 * unit)
        igStylePadding(32 * unit, 24 * unit, 18 * unit, 12 * unit, 14 * unit, 12 * unit)
        igStyleColor(IGColorWindow, 0.10, 0.11, 0.13, 0.96)
        igStyleColor(IGColorChild, 0, 0, 0, 0)
        igStyleColor(IGColorTextDisabled, 0.62, 0.64, 0.68, 1)
        igStyleColor(IGColorFrame, 0.20, 0.22, 0.26, 1)
        igStyleColor(IGColorFrameHovered, 0.26, 0.29, 0.35, 1)
        igStyleColor(IGColorFrameActive, 0.30, 0.34, 0.42, 1)
        igStyleColor(IGColorButton, 0.22, 0.25, 0.31, 1)
        igStyleColor(IGColorButtonHovered, 0.24, 0.42, 0.70, 1)
        igStyleColor(IGColorButtonActive, 0.20, 0.50, 0.90, 1)
        igStyleColor(IGColorTab, 0.16, 0.18, 0.22, 1)
        igStyleColor(IGColorTabHovered, 0.24, 0.42, 0.70, 1)
        igStyleColor(IGColorTabSelected, 0.20, 0.36, 0.62, 1)
        igStyleColor(IGColorSlider, 0.36, 0.58, 0.92, 1)
        igStyleColor(IGColorSliderActive, 0.50, 0.70, 1.0, 1)
        igStyleColor(IGColorCheck, 0.50, 0.75, 1.0, 1)
        igStyleColor(IGColorScrollbar, 0, 0, 0, 0)
    }

    deinit { igDestroy() }

    /// Shows the release notes in place of the tabs until dismissed, if `version` is not the one they were
    /// last shown for. Call once at startup with the running app's version.
    public func showReleaseNotes(for version: String, on platform: ReleaseNotes.Platform) {
        var remembered = model.remembered
        guard remembered.notesSeenFor != version else { return }
        remembered.notesSeenFor = version
        model.remembered = remembered
        notesPlatform = platform
        notesHeading = "OpenVRLink v" + version
    }

    /// Runs one ImGui frame for the current `model` state and `pointer`, re-rasterizing `picture` only when
    /// the draw lists change. Returns `true` if `picture` was updated.
    @discardableResult
    public func update() -> Bool {
        let now = Uptime.nanoseconds
        let elapsed = Float(now &- lastUpdate) / 1e9
        lastUpdate = now
        // Apply a 0.25 dead zone and scale scroll speed linearly with thumbstick deflection.
        let pushed = abs(scroll) < 0.25 ? 0 : (abs(scroll) - 0.25) / 0.75 * (scroll < 0 ? -1 : 1)
        if let pointer {
            igPointer(pointer.x, pointer.y, pointer.pressed)
        } else if pushed != 0 {
            igPointer(Float(width) / 2, Float(height) / 2, false)
        } else {
            igPointer(-1, -1, false)
        }
        if pushed != 0 { igScroll(pushed * Panel.scrollRate * min(0.25, elapsed)) }
        igNewFrame(Float(width), Float(height), min(0.25, elapsed))
        layout()
        if showsPointer, let pointer { igDot(pointer.x, pointer.y, (pointer.pressed ? 9 : 12) * unit) }
        igRender()
        return draw()
    }

    // MARK: Drawing

    private func draw() -> Bool {
        // Hash ImGui's vertex and index buffers so unchanged frames skip CPU rasterization.
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        func mix(_ bytes: UnsafeRawBufferPointer) {
            var index = 0
            while index + 8 <= bytes.count {
                hash = (hash ^ bytes.loadUnaligned(fromByteOffset: index, as: UInt64.self)) &* 0x0000_0100_0000_01B3
                index += 8
            }
            while index < bytes.count {
                hash = (hash ^ UInt64(bytes[index])) &* 0x0000_0100_0000_01B3
                index += 1
            }
        }
        let lists = (0..<Int(igDrawListCount())).map { igDrawListAt(Int32($0)) }
        for list in lists {
            mix(UnsafeRawBufferPointer(start: list.vertices, count: Int(list.vertexCount) * MemoryLayout<IGVertex>.stride))
            mix(UnsafeRawBufferPointer(start: list.indices, count: Int(list.indexCount) * 2))
        }
        if hash == lastDrawn { return false }
        lastDrawn = hash
        picture.pixels.withUnsafeMutableBytes { _ = $0.initializeMemory(as: UInt8.self, repeating: 0) }
        for (number, list) in lists.enumerated() {
            let vertices = UnsafeRawBufferPointer(start: list.vertices, count: Int(list.vertexCount) * MemoryLayout<IGVertex>.stride)
                .bindMemory(to: PanelRasterizer.Vertex.self)
            for command in 0..<list.commandCount {
                let drawn = igDrawCommandAt(Int32(number), command)
                guard drawn.elementCount > 0, let first = list.indices else { continue }
                let indices = UnsafeBufferPointer(start: first + Int(drawn.indexOffset), count: Int(drawn.elementCount))
                let offset = UnsafeBufferPointer(rebasing: vertices[Int(drawn.vertexOffset)...])
                rasterizer.draw(offset, indices, clip: drawn.clip, into: &picture)
            }
        }
        return true
    }

    // MARK: Layout

    private func layout() {
        let state = model.state
        igBeginPanel("OpenVRLink")
        // Release notes yield to an active stream or PIN prompt.
        if let notesHeading, state.phase == .choosing, !state.askingForPin {
            releaseNotes(notesHeading)
            igEnd()
            return
        }
        // Show the trackpad recenter prompt on first boot or when requested from the Input tab.
        if asksRecenter, let motionSensor, (model.settings.sensorPlacement ?? motionSensor.usual) == .hand, !state.askingForPin {
            let now = Uptime.nanoseconds
            if let shownAt = recenterPromptShownAt {
                if now &- shownAt < recenterHysteresis {
                    _ = motionSensor.takeClick()
                } else if motionSensor.takeClick() {
                    motionSensor.recenter()
                    asksRecenter = false
                    recenterPromptShownAt = nil
                }
            } else {
                recenterPromptShownAt = now
                _ = motionSensor.takeClick()
            }
            if asksRecenter {
                recenterPrompt()
                igEnd()
                return
            }
        } else {
            recenterPromptShownAt = nil
        }
        igFontScale(1.5)
        igText("OpenVRLink")
        igFontScale(1)
        if !caption.isEmpty {
            igSameLine(16 * unit)
            igTextDim(caption)
        }
        if let onClose {
            igSameLine(0)
            igCursorX(Float(width) - 100 * unit)
            if igButton("X", 68 * unit, 56 * unit) { onClose() }
        }
        if igBeginTabBar("tabs") {
            if igBeginTabItem("Stream") {
                igSpacing()
                if state.askingForPin {
                    askPin()
                } else if state.phase == .choosing {
                    choose(state)
                } else {
                    streaming(state)
                }
                igEndTabItem()
            }
            if igBeginTabItem("Settings") {
                settings()
                igEndTabItem()
            }
            if let motionSensor, igBeginTabItem("Input") {
                inputTab(motionSensor)
                igEndTabItem()
            }
            if let quirks, igBeginTabItem("Quirks") {
                quirksTab(quirks)
                igEndTabItem()
            }
            igEndTabBar()
        }
        igEnd()
    }

    private func releaseNotes(_ heading: String) {
        igFontScale(1.5)
        igText(heading)
        igFontScale(1)
        igSpacing()
        igBeginChild("notes", 0, igAvailableHeight() - 100 * unit, false)
        igText(ReleaseNotes.changesTitle)
        igSpacing()
        for note in ReleaseNotes.changes(on: notesPlatform) { igBulletWrapped(note) }
        let issues = ReleaseNotes.knownIssues(on: notesPlatform)
        if !issues.isEmpty {
            igSpacing()
            igSeparator()
            igSpacing()
            igText(ReleaseNotes.knownIssuesTitle)
            igSpacing()
            for note in issues { igBulletWrapped(note) }
        }
        igEndChild()
        igSpacing()
        igCursorX((Float(width) - 260 * unit) / 2)
        if igButton("Dismiss", 260 * unit, 64 * unit) { notesHeading = nil }
    }

    private func recenterPrompt() {
        igDummy(0, 110 * unit)
        igFontScale(1.4)
        centered("Recenter Trackpad")
        igFontScale(1)
        igSpacing()
        igSpacing()
        centered("Point the trackpad at the target and click", dim: true)
        igDummy(0, 28 * unit)
        // Let left-handed users switch hands with hand tracking before centering.
        var settings = model.settings
        let rowW = igTextWidth("Left hand") + igTextWidth("Right hand") + 2 * igFrameHeight() + 56 * unit
        igCursorX((Float(width) - rowW) / 2)
        if igRadio("Left hand", settings.sensorInLeftHand) {
            settings.sensorInLeftHand = true
            model.settings = settings
        }
        igSameLine(30 * unit)
        if igRadio("Right hand", !settings.sensorInLeftHand) {
            settings.sensorInLeftHand = false
            model.settings = settings
        }
        igDummy(0, 24 * unit)
        // Non-interactive two-circle target so only the trackpad click confirms recentering.
        var targetX: Float = 0, targetY: Float = 0
        igCursorScreenPos(&targetX, &targetY)
        let outerR = 46 * unit, innerR = 17 * unit, dotR = 3.5 * unit
        let cx = Float(width) * 0.5
        let cy = targetY + outerR + 14 * unit
        igDrawRectFilled(cx - outerR, cy - outerR, cx + outerR, cy + outerR, outerR, rgba(92, 148, 235, 32))
        igDrawCircle(cx, cy, outerR, 3 * unit, rgba(105, 162, 245, 230))
        igDrawCircle(cx, cy, innerR, 3 * unit, rgba(225, 238, 255, 245))
        igDrawRectFilled(cx - dotR, cy - dotR, cx + dotR, cy + dotR, dotR, rgba(235, 244, 255, 255))
        igDummy(0, outerR * 2 + 28 * unit)
        igDummy(0, 16 * unit)
        let skipW = 180 * unit, skipH = 54 * unit
        igCursorX((Float(width) - skipW) / 2)
        if igButton("Skip", skipW, skipH) {
            asksRecenter = false
            recenterPromptShownAt = nil
        }
    }

    private func centered(_ text: String, dim: Bool = false) {
        igCursorX(max(igGetCursorX(), (Float(width) - igTextWidth(text)) / 2))
        if dim { igTextDim(text) } else { igText(text) }
    }

    private func choose(_ state: ClientModel.State) {
        if typing {
            enterAddress()
            return
        }
        centered(state.hosts.isEmpty ? "Searching for hosts on your network..." : "Found on your network:")
        igSpacing()
        igBeginChild("hosts", 0, 300 * unit, false)
        // Lay out two host buttons per row so long hostnames with "(WiVRn)" still fit.
        let tile = (width: (igAvailableWidth() - 14 * unit) / 2 - 1, height: 110 * unit)
        for (index, host) in state.hosts.enumerated() {
            if index % 2 != 0 { igSameLine(-1) }
            igPushID(Int32(index))
            if igButton(host.title, tile.width, tile.height) { model.connect(to: host) }
            igPopID()
        }
        igEndChild()
        if igButton("Connect by IP address", 420 * unit, 0) {
            typed = model.remembered.address
            typing = true
        }
        igSpacing()
        igTextDim(state.status)
        if !hint.isEmpty { igTextDim(hint) }
    }

    /// Renders a 12-button numeric keypad for entering IPv4 addresses and pairing PINs.
    private func keypad() {
        let key = (width: 110 * unit, height: 76 * unit)
        for (index, label) in ["1", "2", "3", "4", "5", "6", "7", "8", "9", ".", "0", "<"].enumerated() {
            if index % 3 != 0 { igSameLine(-1) }
            if igButton(label, key.width, key.height) {
                if label == "<" {
                    if !typed.isEmpty { typed.removeLast() }
                } else if typed.count < 40 {
                    typed += label
                }
            }
        }
    }

    private func enterAddress() {
        var remembered = model.remembered
        igText("Connect by IP address")
        igBeginChild("keys", 380 * unit, 370 * unit, false)
        keypad()
        igEndChild()
        igSameLine(40 * unit)
        igBeginChild("address", 0, 370 * unit, false)
        igFontScale(1.4)
        igText(typed.isEmpty ? "192.168.1.2" : typed)
        igFontScale(1)
        igSeparator()
        igSpacing()
        igText("Protocol")
        if igRadio("Steam", remembered.kind == .steam) { remembered.kind = .steam }
        igSameLine(30 * unit)
        if igRadio("WiVRn", remembered.kind == .wivrn) { remembered.kind = .wivrn }
        igSpacing()
        igSpacing()
        if igButton("Cancel", 200 * unit, 0) { typing = false }
        igSameLine(-1)
        igBeginDisabled(typed.isEmpty)
        if igButton("Connect", 200 * unit, 0) {
            remembered.address = typed
            typing = false
            model.remembered = remembered
            model.connectToTyped()
        }
        igEndDisabled()
        igEndChild()
        if remembered.kind != model.remembered.kind {
            var kept = model.remembered
            kept.kind = remembered.kind
            model.remembered = kept
        }
    }

    private func askPin() {
        igText("Pair with WiVRn")
        igTextDim("Type the PIN the computer shows.")
        igBeginChild("keys", 380 * unit, 370 * unit, false)
        keypad()
        igEndChild()
        igSameLine(40 * unit)
        igBeginChild("pin", 0, 370 * unit, false)
        igFontScale(1.8)
        igText(typed.isEmpty ? "------" : typed)
        igFontScale(1)
        igSeparator()
        igSpacing()
        if igButton("Cancel", 200 * unit, 0) {
            typed = ""
            model.answerPin(nil)
        }
        igSameLine(-1)
        igBeginDisabled(typed.isEmpty)
        if igButton("Pair", 200 * unit, 0) {
            model.answerPin(typed)
            typed = ""
        }
        igEndDisabled()
        igEndChild()
    }

    private func streaming(_ state: ClientModel.State) {
        igDummy(0, 60 * unit)
        if let target = state.target { centered(target.kind == .steam ? target.name : target.name + " (WiVRn)", dim: true) }
        igSpacing()
        igFontScale(1.2)
        if igTextWidth(state.status) < igAvailableWidth() { centered(state.status) } else { igTextWrapped(state.status) }
        igFontScale(1)
        igDummy(0, 30 * unit)
        igCursorX((Float(width) - 260 * unit) / 2)
        if igButton("Stop", 260 * unit, 80 * unit) { model.stop() }
        if !hint.isEmpty {
            igDummy(0, 30 * unit)
            igTextDim(hint)
        }
    }

    /// Renders per-quirk override controls persisted to `Settings.quirkOverrides` (applied on next app launch).
    private func quirksTab(_ defaults: HeadsetQuirks) {
        igBeginChild("quirks", 0, 0, false)
        var overrides = model.settings.quirkOverrides
        let before = overrides
        let current = defaults.overridden(by: overrides)
        igTextWrapped("Workarounds for \(defaults.headset.rawValue). Changes take effect the next time the app starts.")
        igSpacing()
        var id: Int32 = 1000
        for option in HeadsetQuirks.options {
            guard let usual = defaults.value(of: option.key), let now = current.value(of: option.key) else { continue }
            id += 1
            igPushID(id)
            /// Stores an override only when the value differs from the headset default.
            func set(_ value: String) { overrides[option.key] = value == usual ? nil : value }
            let waiting = !HeadsetQuirks.liveKeys.contains(option.key) && quirksInEffect?.value(of: option.key).map { $0 != now } ?? false
            let title = option.title + (waiting ? "  (restart the app to apply)" : now == usual ? "" : "  (changed)")
            switch option.kind {
            case .flag:
                var on = now == "1"
                if igCheckbox(title, &on) { set(on ? "1" : "0") }
            case .choice(let names):
                // Render radio choices below the label, wrapping onto a new line when horizontal space runs out.
                igText(title)
                for (index, name) in names.enumerated() {
                    if index > 0 {
                        igSameLine(16 * unit)
                        if igAvailableWidth() < igTextWidth(name) + 70 * unit { igDummy(0, 0) }
                    }
                    if igRadio(name, now == name) { set(name) }
                }
            case .number(let range, let step):
                var value = Float(now) ?? range.lowerBound
                igNextItemWidth(520 * unit)
                if igSlider(title, &value, range.lowerBound, range.upperBound, step < 1 ? "%.1f" : "%.0f") {
                    let stepped = (value / step).rounded() * step
                    set(step < 1 ? String(format: "%.1f", stepped) : String(Int(stepped)))
                }
            }
            igPopID()
        }
        igSpacing()
        if !overrides.isEmpty, igButton("Reset to this headset's defaults", 0, 0) { overrides = [:] }
        if overrides != before {
            var settings = model.settings
            settings.quirkOverrides = overrides
            model.settings = settings
        }
        igEndChild()
    }

    /// Renders trackpad controller emulation settings and the handheld puck zone diagram.
    private func inputTab(_ sensor: MotionSensor) {
        igBeginChild("input", 0, 0, false)
        var settings = model.settings
        let before = settings
        let placed = settings.sensorPlacement ?? sensor.usual
        let defaultRise = Settings().sensorPressRise
        let inputDiffers = settings.sensorPlacement != nil || settings.sensorInLeftHand || settings.sensorPressRise != defaultRise

        igSeparatorText("Controller emulation")
        igSpacing()
        if igRadio("No controller emulation", placed == .head) {
            settings.sensorPlacement = sensor.usual == .head ? nil : .head
        }
        igSameLine(30 * unit)
        if igRadio("Use puck trackpad as controller", placed == .hand) {
            settings.sensorPlacement = sensor.usual == .hand ? nil : .hand
        }

        if placed == .hand {
            igSpacing()
            igSpacing()
            let totalWidth = igAvailableWidth()
            let availHeight = igAvailableHeight()
            let diagramColumnWidth = 320 * unit
            let leftWidth = max(460 * unit, totalWidth - diagramColumnWidth - 24 * unit)
            let rowHeight = max(400 * unit, availHeight)

            igBeginChild("input-controls", leftWidth, rowHeight, false)
            igText("Hand")
            igSameLine(20 * unit)
            if igRadio("Left", settings.sensorInLeftHand) { settings.sensorInLeftHand = true }
            igSameLine(24 * unit)
            if igRadio("Right", !settings.sensorInLeftHand) { settings.sensorInLeftHand = false }
            igSpacing()
            igSpacing()
            if igButton("Recenter pointer", 0, 0) { asksRecenter = true }
            igSpacing()
            let status = sensor.status()
            if !status.isEmpty { igTextDim(status) }
            igSpacing()
            igSpacing()
            var rise = settings.sensorPressRise
            igNextItemWidth(min(400 * unit, max(200 * unit, leftWidth - 260 * unit)))
            igPushID(2001)
            if igSlider("Press sensitivity", &rise, Settings.sensorPressRiseRange.lowerBound,
                        Settings.sensorPressRiseRange.upperBound, "%.2fx") {
                settings.sensorPressRise = (rise * 20).rounded() / 20
            }
            igPopID()
            igSpacing()
            igSpacing()
            igBeginDisabled(!inputDiffers)
            if igButton("Reset to device defaults", 0, 0) {
                settings.sensorPlacement = nil
                settings.sensorInLeftHand = false
                settings.sensorPressRise = defaultRise
            }
            igEndDisabled()
            igEndChild()

            igSameLine(24 * unit)
            igBeginChild("input-diagram", diagramColumnWidth, rowHeight, false)
            drawTrackpadDiagram(inLeftHand: settings.sensorInLeftHand)
            igEndChild()
        } else {
            igSpacing()
            igSpacing()
            igBeginDisabled(!inputDiffers)
            if igButton("Reset to device defaults", 0, 0) {
                settings.sensorPlacement = nil
                settings.sensorInLeftHand = false
                settings.sensorPressRise = defaultRise
            }
            igEndDisabled()
        }
        if settings != before { model.settings = settings }
        igEndChild()
    }

    private func rgba(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8 = 255) -> UInt32 {
        UInt32(r) | (UInt32(g) << 8) | (UInt32(b) << 16) | (UInt32(a) << 24)
    }

    /// Draws a proportional diagram of the handheld puck's touchpad zones and bottom light bar.
    private func drawTrackpadDiagram(inLeftHand: Bool) {
        var originX: Float = 0, originY: Float = 0
        igCursorScreenPos(&originX, &originY)
        let availW = igAvailableWidth()

        // iPhone Pro non-Max proportions (~71.5 x 149.6 mm -> 1 : 2.09) with wider rounded corners.
        let puckH = 382 * unit
        let puckW = (puckH * (71.5 / 149.6)).rounded()
        let cornerR = 34 * unit
        // Offset horizontally to leave space for the Grip callout on whichever side it sits.
        let puckX0 = originX + (availW - puckW) * 0.5 + (inLeftHand ? -20 * unit : 20 * unit)
        let puckY0 = originY + 4 * unit
        let puckX1 = puckX0 + puckW
        let puckY1 = puckY0 + puckH

        // Outer puck body and subtle bezel border.
        igDrawRectFilled(puckX0, puckY0, puckX1, puckY1, cornerR, rgba(24, 27, 34))
        igDrawRect(puckX0, puckY0, puckX1, puckY1, cornerR, 2 * unit, rgba(118, 130, 154, 210))

        // Inner touchpad area inset from the chassis edge.
        let bezel = 5 * unit
        let padX0 = puckX0 + bezel, padY0 = puckY0 + bezel
        let padX1 = puckX1 - bezel, padY1 = puckY1 - bezel
        let padW = padX1 - padX0, padH = padY1 - padY0
        let padR = cornerR - bezel

        // Zone boundaries matching SensorPointer.
        let gripW = padW * 0.10
        let gripX0 = inLeftHand ? padX1 - gripW : padX0
        let gripX1 = inLeftHand ? padX1 : padX0 + gripW
        let mainX0 = inLeftHand ? padX0 : padX0 + gripW
        let mainX1 = inLeftHand ? padX1 - gripW : padX1
        let midX = padX0 + padW * 0.50
        let topEndY = padY0 + padH / 3.0
        let bottomStartY = padY0 + padH * 0.80

        // Fill each zone clipped cleanly to the rounded touchpad silhouette.
        igDrawRectFilledInRounded(gripX0, padY0, gripX1, padY1, padX0, padY0, padX1, padY1, padR, rgba(64, 152, 138, 105))
        igDrawRectFilledInRounded(mainX0, padY0, midX, topEndY, padX0, padY0, padX1, padY1, padR, rgba(66, 114, 190, 105))
        igDrawRectFilledInRounded(midX, padY0, mainX1, topEndY, padX0, padY0, padX1, padY1, padR, rgba(84, 102, 184, 80))
        igDrawRectFilledInRounded(mainX0, topEndY, mainX1, bottomStartY, padX0, padY0, padX1, padY1, padR, rgba(50, 58, 74, 120))
        igDrawRectFilledInRounded(mainX0, bottomStartY, mainX1, padY1, padX0, padY0, padX1, padY1, padR, rgba(94, 80, 138, 105))

        // Zone dividers.
        let lineColor = rgba(168, 180, 204, 145)
        let lineWidth = 1.5 * unit
        // Compute where the vertical grip divider meets the top and bottom corner arcs.
        let dxFromCorner = padR - gripW
        let gripArcInset = dxFromCorner > 0 ? padR - (padR * padR - dxFromCorner * dxFromCorner).squareRoot() : 0
        let gripDivX = inLeftHand ? gripX0 : gripX1
        igDrawLine(gripDivX, padY0 + gripArcInset, gripDivX, padY1 - gripArcInset, lineWidth, lineColor)
        igDrawLine(mainX0, topEndY, mainX1, topEndY, lineWidth, lineColor)
        igDrawLine(mainX0, bottomStartY, mainX1, bottomStartY, lineWidth, lineColor)
        igDrawLine(midX, padY0, midX, topEndY, lineWidth, lineColor)

        // Subtle thumbstick icon in the center zone.
        let mainCenterX = (mainX0 + mainX1) * 0.5
        let stickCenterY = (topEndY + bottomStartY) * 0.5 - 16 * unit
        igDrawCircle(mainCenterX, stickCenterY, 22 * unit, 1.5 * unit, rgba(185, 198, 224, 120))
        igDrawCircle(mainCenterX, stickCenterY, 7 * unit, 1.5 * unit, rgba(185, 198, 224, 165))

        // Bottom 1-inch light bar (~35.5% of puck width, ~3 mm from the bottom edge).
        let barW = puckW * (25.4 / 71.5)
        let barH = 4 * unit
        let barCenterY = puckY1 - puckH * (3.0 / 149.6) - barH * 0.5
        let barX0 = (puckX0 + puckX1 - barW) * 0.5
        let barX1 = barX0 + barW
        igDrawRectFilled(barX0 - 3 * unit, barCenterY - barH, barX1 + 3 * unit, barCenterY + barH, barH, rgba(170, 210, 255, 55))
        igDrawRectFilled(barX0, barCenterY - barH * 0.5, barX1, barCenterY + barH * 0.5, barH * 0.5, rgba(232, 244, 255, 235))

        // Zone labels.
        let labelColor = rgba(238, 242, 250, 245)
        let subLabelColor = rgba(190, 200, 220, 220)
        igDrawTextCentered((mainX0 + midX) * 0.5, (padY0 + topEndY) * 0.5, 0.92, labelColor, inLeftHand ? "Y" : "B")
        igDrawTextCentered((midX + mainX1) * 0.5, (padY0 + topEndY) * 0.5, 0.92, labelColor, inLeftHand ? "X" : "A")
        igDrawTextCentered(mainCenterX, stickCenterY + 36 * unit, 0.74, labelColor, "Stick")
        igDrawTextCentered(mainCenterX, stickCenterY + 56 * unit, 0.62, subLabelColor, "Tap/Press: Trigger")
        igDrawTextCentered(mainCenterX, (bottomStartY + barCenterY - barH) * 0.5, 0.74, labelColor, inLeftHand ? "Menu" : "Panel")

        // External callout for the narrow edge Grip strip.
        let calloutY = (topEndY + bottomStartY) * 0.5
        let leaderColor = rgba(120, 205, 190, 210)
        if inLeftHand {
            let lineStart = (gripX0 + gripX1) * 0.5
            let lineEnd = puckX1 + 14 * unit
            igDrawLine(lineStart, calloutY, lineEnd, calloutY, 1.5 * unit, leaderColor)
            igDrawTextLeft(lineEnd + 6 * unit, calloutY, 0.74, labelColor, "Grip")
        } else {
            let lineStart = (gripX0 + gripX1) * 0.5
            let lineEnd = puckX0 - 14 * unit
            igDrawLine(lineStart, calloutY, lineEnd, calloutY, 1.5 * unit, leaderColor)
            igDrawTextRight(lineEnd - 6 * unit, calloutY, 0.74, labelColor, "Grip")
        }

        igDummy(availW, puckH + 8 * unit)
    }

    private func settings() {
        igBeginChild("settings", 0, 0, false)
        var settings = model.settings
        let before = settings
        var id: Int32 = 0
        for section in SettingsForm.sections(for: features) {
            igSeparatorText(section.title)
            for item in section.items {
                id += 1
                igPushID(id)
                switch item.control {
                case .toggle(let field):
                    var value = settings[keyPath: field]
                    if igCheckbox(item.title, &value) { settings[keyPath: field] = value }
                case .slider(let field, let range, let step):
                    var value = settings[keyPath: field]
                    igNextItemWidth(520 * unit)
                    if igSlider(item.title, &value, range.lowerBound, range.upperBound, "%.2f") {
                        settings[keyPath: field] = (value / step).rounded() * step
                    }
                case .color(let field):
                    var value = settings[keyPath: field]
                    if value.count == 3, igColor(item.title, &value) { settings[keyPath: field] = value }
                }
                igPopID()
            }
            if let footer = section.footer { igTextDim(footer) }
            igSpacing()
        }
        if settings.differsFromDefaults, igButton("Reset settings to defaults", 0, 0) { settings = settings.resetToDefaults() }
        if settings != before { model.settings = settings }
        igEndChild()
    }
}
