// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// What changed in this release, shown once after each update by every app
/// (the visionOS sheet and the Android panel). Rewrite for each release.
public enum ReleaseNotes {
    public enum Platform {
        case visionOS, android
    }

    public struct Note {
        public let text: String
        /// The only platform this note is shown on, or `nil` for all of them.
        public let only: Platform?

        init(_ text: String, only: Platform? = nil) {
            self.text = text
            self.only = only
        }
    }

    // TODO: Remove these changes before App Store

    static let changes = [
        Note("Reduced GPU memory bandwidth and per-frame overhead in Metal and Vulkan renderers"),
        Note("Optimized depth estimation, mesh generation, and in-headset panel rasterization"),
        Note("Optimized packet parsing, FEC, audio buffering, and bitstream scanning hot paths"),
        Note("Fixed connection lifecycle and network-switching race conditions"),
        Note("Improved network socket reliability, cancellation, and recovery from stalled connections"),
        Note("Hardened packet and stream parsing against malformed or truncated network data"),
        Note("(Hotfix) Added support for 2x2 atlases used on some AMD GPUs"),
        Note("Added support for OpenXR/Android. Currently support has been tested on Quest Pro, Play for Dream MR, and Galaxy XR.", only: .android),
        Note("Improved Metal renderer; higher framerate selections now work as expected most of the time", only: .visionOS),
        Note("Added support for SteamVR's built-in chroma keying and Room View passthrough"),
        Note("Fixed color accuracy on SteamVR streams"),
        Note("Improved automatic reconnection when a stream drops"),
        Note("Added network hot-swapping between Wi-Fi and wired connections (stream may hitch briefly when switching, however)"),
        Note("Added a button to reset settings to defaults"),
        Note("(Extension) Added support for Galaxy XR controller models", only: .android),
        Note("(Extension) Added support for Play for Dream MR controller models", only: .android),
    ]

    static let knownIssues = [
        Note("With the RealityKit renderer, taking the headset off and putting it back on does not resume the stream.", only: .visionOS),
        Note("Streaming from ARM64 Linux machines (DGX Spark et al) for SteamVR Link is not currently working."),
        Note("Headset-specific controller models (and other features) require installing the companion app"),
        Note("Room wall appearance does not work in SteamVR for now, only showing the floor does"),
    ]

    public static func changes(on platform: Platform) -> [String] {
        changes.filter { $0.only == nil || $0.only == platform }.map(\.text)
    }

    public static func knownIssues(on platform: Platform) -> [String] {
        knownIssues.filter { $0.only == nil || $0.only == platform }.map(\.text)
    }

    public static let changesTitle = "What's changed?"
    public static let knownIssuesTitle = "Known issues:"

    /// Every note for every platform as Markdown, for the release page.
    public static func markdown(build: String) -> String {
        func list(_ notes: [Note]) -> String { notes.map { "- " + $0.text + "\n" }.joined() }
        return "Changelog (build \(build)):\n" + list(changes) + "\nKnown issues:\n" + list(knownIssues)
    }

    /// The notes as one block of text, for views that show plain text.
    public static func text(on platform: Platform) -> String {
        func list(_ notes: [String]) -> String { notes.map { "• " + $0 }.joined(separator: "\n") }
        var text = changesTitle + "\n\n" + list(changes(on: platform))
        let issues = knownIssues(on: platform)
        if !issues.isEmpty {
            text += "\n\n___________________________\n\n" + knownIssuesTitle + "\n\n" + list(issues)
        }
        return text
    }
}
