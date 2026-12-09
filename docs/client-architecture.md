# Client architecture

## Rendering

Each frame from the host consists of one or more images rendered from known eye
positions through known frusta. `VRLinkCore` converts each eye's tiles into
world-space quads (in meters) constructed from the rendered eye's position and
its right, up, and forward axes.

Because world-space rendering is standard across XR runtimes, keeping quad
composition in `VRLinkCore` keeps platform backends thin:

- Late-stage reprojection requires no special handling. If the user's head has
  rotated since the host rendered the frame, the runtime simply views the
  world-space quad from the updated eye pose.
- The foveal inset is rendered as another quad with a feathered border.
- All projection and quad-placement math lives in shared platform-independent
  code.

Transforms inside each graphics backend should stay minimal (for example,
coordinate-space conversions).

With each decoded frame, a streaming session produces a `FrameLayout` containing
the host's rendered eye pose and a list of tiles per eye, where each tile maps a
sub-rect of a decoded texture onto a sub-frustum of that eye's view. Steam VR
Link produces two tiles per eye from a single atlas texture (base and fovea).
WiVRn decodes a separate video stream per eye compressed into rectilinear
foveation bands, forming a grid of tiles (`docs/wivrn/protocol.md`), plus an
optional third alpha stream when an OpenXR app submits transparent regions. When
a frame includes alpha, the compositor clears to transparent rather than opaque
black so passthrough remains visible behind the stream. `Composition` converts
`FrameLayout` tiles into world-space `Quad` values independently of the
streaming protocol:

```swift
struct Quad {                    // produced by VRLinkCore, per frame, per eye
    var corners: [Vec3]          // world space, meters: top-left, top-right, bottom-left, bottom-right
    var atlasRect: Rect          // normalized UV sub-rect within the decoded texture
    var picture: Int             // index into the frame's decoded textures
    var feather: Float           // soft border, as a fraction of quad width
}
struct EyeView {                 // produced by the XR runtime (or a window), per displayed frame
    var eye: Pose                // world space
    var frustum: Frustum         // tangents
}
```

## Protocols

Both Valve's Steam VR Link (`StreamSession`) and WiVRn (`WiVRnSession`) are
supported. Displays, decoders, and app shells interact with both through the
common `StreamingSession` interface. Both Steam and WiVRn hosts appear side by
side in the host browser (WiVRn uses mDNS for discovery, so Apple platforms use
a separate mDNS/Bonjour discovery path alongside UDP subnet probing).

## Targets

| library | handles | imports | current target |
|---|---|---|---|
| core | protocol, pairing, session, FEC, timing, geometry, frame composition (`[Quad]`), settings, calibration math | Foundation, POSIX sockets, system crypto frameworks on Apple platforms or swift-crypto elsewhere | `VRLinkCore` |
| XR runtime | eye poses, predicted display time, and drawable render surfaces | CompositorServices *or* OpenXR | `VRLinkVisionCompositor`, `VRLinkOpenXR` |
| tracking and input | head pose, controller and hand poses, buttons and axes, haptics out | ARKit + GameController *or* OpenXR | `VRLinkVisionTracking`, `VRLinkOpenXR` |
| graphics | drawing quads through eye views from a decoded frame | Metal *or* Vulkan | `VRLinkMetal`, `VRLinkOpenXRMetal`, `VRLinkVulkan` |
| decoder | access units in, decoded frames out | VideoToolbox *or* a platform decoder | `VRLinkVideoToolbox`, `VRLinkMediaCodec` |
| audio | PCM out, microphone in | CoreAudio *or* a platform API | `VRLinkAppleAudio`, `VRLinkAndroidAudio` |
| session glue | host discovery, pairing, starting and stopping a session with its decoder and audio, live settings updates | `VRLinkCore` (`HostFinder`, `StreamLink`, `ClientModel`) plus injected platform backends | `VRLinkCore`, `VRLinkAppleSession` (SwiftUI), `VRLinkXRClient` (OpenXR) |
| UI | presenting `ClientModel` and forwarding user actions | SwiftUI *or* Dear ImGui *or* a platform toolkit | `client/visionOS`, `VRLinkPanel` (+ `CImGui`) |
| rooms | room selection for streaming sessions and the Room Setup immersive space | ARKit + RealityKit | `VRLinkVisionRooms` |
| experiments | experimental features isolated so core targets do not depend on them | platform frameworks as needed | `VRLinkVisionExperiments`, `VRLinkAppleFace` |
| app shells | wiring, window or immersive space, settings UI | the platform's app framework | `OpenVRLink` (macOS viewer), `client/visionOS`, `OpenVRLinkXR` (macOS OpenXR), `OpenVRLinkAndroid` + `client/android` (Android) |

Apple-specific frameworks are avoided outside Apple-specific targets, and
platform differences are isolated via `#if` conditionals or separate target
libraries (for example, macOS versus visionOS).

## Libraries

### XR runtime core

The XR runtime layer provides per-eye views, the predicted display timestamp,
and the render surfaces for each frame.

Display refresh rate can change mid-stream: visionOS switches between 45, 60,
90, 96, and 120 Hz based on thermal/performance state and environment, giving
applications minimal control. The XR runtime reports the current refresh period
every frame to `VRLinkCore`. When the period changes, the session publishes the
updated refresh-rate value and the host adjusts the stream without restarting
(`docs/svl-timing/refresh-rate.md`, **captured**).

Eye positions are **not** fixed on every headset, particularly headsets with
dynamic pupil-swim correction. visionOS shifts each eye view by a few
millimeters as the user's eye rotates (since the pupil pivots around the center
of the eyeball), while an SVL host cannot be given updated eye geometry
mid-session. The runtime must avoid reporting eye saccades as spikes in head
velocity; part of the pupil-swim offset can be folded into the reported head
pose, and world-space rendering still uses the exact per-eye view at display
time.

The predicted display time also drives pose prediction and timing reports: both
the pose packet's target-time field and the per-frame timing telemetry sent to
the host are derived from it (`docs/svl-tracking-input/poses.md`,
`docs/svl-video/retransmit.md`).

### XR runtime inputs/outputs

OpenXR exposes head pose, controller poses, buttons, and haptics through a
single API. visionOS splits them across three frameworks: world and hand
tracking come from ARKit, controller buttons and haptics come from
GameController, and frame timing comes from CompositorServices. Accordingly,
`VRLinkCore` defines three separate protocols rather than a monolithic XR input
interface:

```swift
protocol HeadTracking   { func head(at time: DisplayTime) -> TrackedPose }      // pose + velocities
protocol HandTracking   { func hand(_ side: Side, at time: DisplayTime) -> TrackedPose?   // controller grip or tracked hand
                          func skeleton(_ side: Side, at time: DisplayTime) -> HandSkeleton? }
protocol ControllerInput { func state(_ side: Side) -> ControllerState          // buttons, triggers, sticks, touches
                           func vibrate(_ side: Side, _ pulse: HapticPulse) }
```

Each hand reports a `ControllerState` (`VRLinkCore/Input.swift`) containing a
world-space grip pose and button/axis states mapped to the Oculus Touch layout
exposed to the host. The platform backend maps the physical controller inputs
onto those fields, while `VRLinkCore` handles wire encoding and publishes the
controller's device properties to the host the first time a controller appears.

An OpenXR backend implements `HeadTracking`, `HandTracking`, and
`ControllerInput` from a single OpenXR session. On visionOS, `HeadTracking` and
`HandTracking` are backed by ARKit providers while `ControllerInput` uses
GameController, and the backend aligns controller poses and button states to the
same timestamp.

All poses cross this API boundary in the same world coordinate space used by the
render quads.

### Decoder -> graphics

Zero-copy video rendering requires pairing a compatible decoder and graphics
backend (VideoToolbox with Metal, MediaCodec with Vulkan via
`AHardwareBuffer`, or a Windows decoder with Vulkan via shared textures). The
decoder outputs an opaque `DecodedFrame`, and the graphics backend declares
which frame representations it can sample; the app shell wires up a matching
pair. By design, not every decoder works with every graphics backend.

Cross-platform wrapper layers for graphics or video decoding are avoided in
favor of native platform APIs, which provide direct control over memory layout,
color spaces, and synchronization.

Additional decoder and rendering rules:

- Do not perform color conversion on the CPU.
- Prefer a hardware texture format whose sampler converts YCbCr to RGB directly
  (on Metal, private pixel formats 500/505/508 with VideoToolbox `'&xf0'`
  output). Fall back to YCbCr-to-RGB conversion in the fragment shader when
  hardware sampler conversion is unavailable.
- Leave the decoder's output pixel format unspecified where the platform allows;
  requesting a specific format triggers an extra conversion pass that wastes
  bandwidth and power.

Frame buffer lifecycle (partially implemented):

- Access units are decoded immediately upon arrival and placed into a short
  decoded-frame queue. The compositor pulls frames from the queue for rendering,
  bounding queue depth so latency cannot accumulate.
- Each `DecodedFrame` must stay alive until the GPU finishes sampling it—the
  graphics backend retains the frame until its command buffer completes.
- The decoder's buffer pool must hold at least the queue depth plus the
  currently displayed frame plus the codec's reference frames (at least 3).
- The host updates SPS/PPS/VPS bytes dynamically during rate control. The
  decoder must ingest updated parameter sets in place without tearing down the
  session, or it will lose its reference frames.

### Audio

Audio streams raw 48 kHz stereo PCM in both directions with XOR parity
(`docs/svl-audio/`), backed by a jitter buffer, a microphone source, and a
playback sink.

On visionOS, the playback sink also has to keep the OS audio session alive:
CoreAudio can drop or suspend the audio unit inconsistently across app
backgrounding, system notifications, and other interruptions, so the sink
monitors and restarts the session when interrupted.

## Session lifecycle

A headset app can be interrupted at any time—the user removes the headset,
presses the Digital Crown, or switches to another app. Rather than exiting on
backgrounding, this client handles suspension and resumption directly in
`VRLinkCore`:

```
idle -> connecting -> streaming -> suspended -> connecting -> streaming ...
                          \________________________/
                           background / headset doffed     foreground / donned
```

- **Suspend** (app backgrounded, immersive space dismissed, or headset removed):
  send a disconnect notice to the host, stop the session thread, flush the
  decoder and decoded-frame queue, and stop audio so all state from the previous
  stream is cleared.
- **Resume** (app foregrounded with the immersive space active): send a fresh
  `StreamingRequest` on UDP 27036 and start a new streaming session. Because
  each session string is single-use, resuming always requests a new session
  string using the existing pairing secret without repeating PIN pairing.
- SteamVR keeps running for roughly 30 s after a client disconnects
  (`docs/svl-values/startup-exchange.md`). Reconnecting within that window
  restores video within ~250 ms with the running VR application intact; after
  SteamVR exits, resuming takes a few seconds for a cold start.
- `VRLinkCore` exposes a single connection controller with `suspend()` and
  `resume()` methods, which the app shell drives from platform scene-phase and
  headset-worn events. Decoder, graphics, and audio backends must all support
  stopping and restarting cleanly within a single process.

Host selection follows three rules across this lifecycle:

- The initial connection is always chosen explicitly by the user in the entry
  window, which lists discovered hosts and accepts a manually typed IP address.
- Once selected, that host remains the active target for the lifetime of the app
  process; resuming reconnects to it automatically without reopening the window.
- Launching the app fresh always opens the entry window rather than
  auto-connecting to a previously used host.

On visionOS, display geometry APIs are unavailable outside an immersive space.
Because the host needs display parameters before starting the stream, the app
briefly opens a compositor layer once per launch to measure eye positions,
frusta, and refresh rate.

On visionOS, removing and putting the headset back on pauses and resumes the
immersive space, automatically suspending and resuming the stream; backgrounding
the 2D window does not disturb an active immersive session. If the system closes
the immersive space entirely, the stream ends and the host-picker window
reappears. Frames from an ended stream are discarded immediately so resuming
shows the waiting backdrop rather than a stale frame from the prior session.

Two lifecycle cases remain unimplemented: keeping a stream alive across brief
interruptions within the host's 30 s grace window, and displaying connection
status inside the immersive space while resuming.

## OpenXR

`VRLinkOpenXR` implements the XR runtime, tracking, and input backends for
OpenXR headsets. Unlike visionOS, where `VRLinkVisionCompositor` and
`VRLinkVisionTracking` wrap separate system frameworks, OpenXR exposes display
timing, swapchains, and input through a single API, so `VRLinkOpenXR` handles
all of them in one target. Rendering is delegated to an `XRGraphics` backend
(`VRLinkOpenXRMetal` or `VRLinkVulkan`) that the app shell pairs with a matching
video decoder.

| component | location |
|---|---|
| Unmodified Khronos OpenXR headers (no loader linked at build time) | `COpenXR` |
| Runtime discovery and function pointer resolution | `VRLinkOpenXR/Loader.swift`, `XRInstance.swift` |
| Session management, frame loop, swapchains, display metrics, and timing reports | `XRDisplay.swift` |
| Action bindings, `ControllerState` mapping, hand tracking, and haptics | `XRInput.swift` |
| Graphics backend protocol for OpenXR swapchains | `XRGraphics.swift` |
| Quad layer for a 2D panel, with controller and hand pointer rays | `XRPanelLayer.swift` |
| Platform-independent OpenXR client (display, link, panel, and model wired together) | `VRLinkXRClient` |
| Metal graphics backend (`XR_KHR_metal_enable`) using `QuadRenderer` | `VRLinkOpenXRMetal` |
| Vulkan graphics backend (`XR_KHR_vulkan_enable2`) sampling `AHardwareBuffer` | `VRLinkVulkan` |

### Reconnecting lost streams

SteamVR does not send a disconnect packet when it closes or restarts; packets
simply stop arriving. Once a host has sent its first packet, `StreamSession`
ends the session (`onEnded`) after four seconds of silence (`silenceLimit`)
without sending a goodbye packet, avoiding shutting down a SteamVR instance that
is restarting. Before the first packet arrives, the session waits indefinitely
while SteamVR starts up.

When a session ends in `XRClient`, an initial connection failure returns to the
host list. If the stream had already connected, `XRClient` retries every two
seconds (`lost`, `ClientModel.streamInterrupted`) until it reconnects or the
user presses Stop, displaying the disconnect reason in the panel and preserving
any active recenter offset.

`XRClient` uses the same restart path to switch between Wi-Fi and a wired
interface, since `HostConnector` selects the network interface when a session
starts. Every two seconds, `followLink` checks whether a preferred wired
interface is available; if the state differs from startup on two consecutive
checks, `XRClient` stops and restarts the stream over the new interface, briefly
interrupting video while reconnecting.

On Apple platforms, `Connection` implements the same reconnection and
link-switching behavior around `StreamLink` while keeping the immersive space
open: `start` stores a restart closure cleared by `stop`, `lost` retries every
two seconds after a running stream drops, and `followLink` restarts the stream
when `WiredInterfaces` detects Ethernet (such as the developer strap) connecting
or disconnecting.

### Runtime loading

`VRLinkOpenXR` does not link an OpenXR loader at build time. Instead, it
resolves every OpenXR function pointer through `xrGetInstanceProcAddr` at
runtime. On macOS and Linux, `Loader` reads the active runtime manifest directly
(`XR_RUNTIME_JSON`, followed by `~/.config/openxr/1/active_runtime.json` and
standard XDG/system directories), loads the runtime shared library, and calls
`xrNegotiateLoaderRuntimeInterface` directly. Setting `OPENXR_LOADER` loads an
external Khronos loader library instead when API layers are needed. On Android,
`libopenxr_loader.so` is bundled in the APK because connecting to the device's
runtime goes through Android's OpenXR runtime broker. Windows registry lookup
for active runtimes is not implemented yet.

### Frame loop and session lifecycle

Each frame, `XRDisplay` waits for the runtime's predicted display time, samples
head, controller, and hand poses for that timestamp, locates both eye views, and
draws the latest decoded frame's quads into per-eye swapchains. It submits a
single `XrCompositionLayerProjection` in the same reference space as the quads
so the runtime performs late-stage reprojection, matching visionOS. When
`XR_KHR_convert_timespec_time` is available, display timestamps are converted to
the monotonic clock used by `Uptime` for `frameShown` and `displayRefreshes`
telemetry; otherwise, the display time is estimated as one refresh period ahead.

Once the OpenXR runtime begins the session and reports valid eye views,
`XRDisplay.onReady` builds a `DeviceProfile` from `xrLocateViews` in view space,
the recommended swapchain dimensions, and the refresh rate from
`XR_FB_display_refresh_rate` (or the predicted frame period), so the app does
not need a separate measurement pass. `XRClient` starts connecting as soon as
both the session is running and the user has picked a host
(`ClientModel.state.target`). If the runtime stops the session (for example,
when you take off the headset or switch to another app), `XRClient` disconnects
the stream, keeps the selected host, and reconnects when the session resumes.
Pressing Stop in the panel clears the selected host and sends a disconnect
notice so the host closes the session.

### Reference spaces and input

Polling controllers, hands, eye gaze, and face tracking takes dozens of OpenXR
calls per update. On Android XR, each call crosses an IPC boundary into the
runtime process, adding up to roughly 10 ms per update. Running those queries
synchronously on the render thread capped a 90 Hz session at 50–55 fps, which
also caused Android XR to throttle the recommended eye swapchain resolution by
4x. To keep input polling off the render path, `TrackingThread` (in
`XRDisplay.swift`) polls `XRInput` and `XRFace` on a dedicated thread using the
latest predicted display timestamp passed from the frame loop. `FramePace` logs
a per-stage breakdown (`of which ...`) so frame-loop bottlenecks are visible in
the logs.

Tracking and rendering prefer the `STAGE` reference space when supported (using
`xrGetReferenceSpaceBoundsRect` as the room chaperone boundary sent to the
host), falling back to `LOCAL_FLOOR` and then `LOCAL`. OpenXR relies directly on
the runtime's boundary system rather than maintaining saved rooms or spatial
anchors. When the user recenters or edits their boundary in the system UI, the
runtime posts a reference-space change event; once its change timestamp arrives,
`XRDisplay.onSpaceChanged` fires so `XRClient` can re-read the bounds and send
them to the host. When the host requests a recenter, `XRClient` moves the
play-space origin beneath the user's head for the rest of the session (matching
visionOS) and transforms the boundary corners so the chaperone stays in the same
physical spot. System-initiated recenters (such as holding the headset's home
button) update the play-space origin the same way. When tracking in `STAGE`
space, a system recenter moves the runtime's `LOCAL` space while leaving `STAGE`
fixed to the physical room. `XRDisplay` polls the `LOCAL` origin in stage
coordinates twice per second (`followSystemRecenter`), and when it shifts by
more than 5 cm or roughly 3 degrees, `XRClient` updates the play-space origin to
match. Polling avoids relying on reference-space change events, which runtimes
emit inconsistently on recenter (for example, Android XR posts change events for
every space, including `STAGE`).

Eye gaze uses `XR_EXT_eye_gaze_interaction`. Because that extension provides a
gaze ray in view space without a convergence distance, `XRInput` projects a
fixation point 10 m along the ray. Face tracking (`XRFace.swift`) uses either
`XR_ANDROID_face_tracking` (whose first 63 blendshape weights match the
`XR_FB_face_tracking2` layout expected by the host, with `TONGUE_OUT` mapped to
index 68) or `XR_FB_face_tracking2` on Quest (`XRFaceMeta`), which uses the same
70-weight layout as `FaceExpressions` directly. On Galaxy XR, the runtime
reports no face weights until the user completes system face calibration;
`XRFace` queries `xrGetFaceCalibrationStateANDROID` so the in-headset panel can
prompt the user to calibrate.

On Android, the system back button is delivered to the `NativeActivity` input
queue rather than OpenXR. During an immersive session, `Activity.swift` consumes
`AKEYCODE_BACK` so it does not close the activity, and `XRInput.systemButton`
forwards it as the left controller menu button (or the left-hand menu gesture
when using hand tracking) to open the SteamVR dashboard. On runtimes that
support `XR_FB_hand_tracking_aim` (such as Quest), `XRInput` also reads the
left-hand menu pinch gesture alongside the hand joints and maps it to the same
menu bit.

Controller identity is reported per hand from the active OpenXR interaction
profile (`xrGetCurrentInteractionProfile`). `ControllerModel` stores `vrlink`'s
`staticProps` strings and `poseAction` grip offsets (from
`controller_config.json`) for Oculus Touch, Touch Pro, Touch Plus, Pico Neo 3,
Pico 4, and Vive Focus 3, so a Quest 3 paired with Touch Pro controllers reports
Touch Pro models to SteamVR. Unrecognized interaction profiles fall back to
Quest 2 Touch. `HeadsetQuirks.gripOffset`, which maps non-Quest grip poses onto
the Quest Touch frame, is only applied when reporting a Touch-family controller.

On Android, the device's motion sensor can act as a 3DoF VR controller via
`SensorPointer` and `MotionSensorReader`. This is designed for glasses that
tether to a handheld compute puck (such as the XREAL Aura), where the motion
sensor and trackpad sit in the puck instead of the headset. At startup, the
Android client checks for both a `SOURCE_TOUCHPAD` input device and an IMU
before showing the panel's Input tab or enabling controller emulation. When
puck controller emulation is enabled, the panel shows an initial recenter
prompt on startup ("Point the trackpad here and click") before entering the
main tabs. In the Input tab, you can toggle between no controller emulation and
using the puck trackpad as a controller, pick left or right hand, recenter, and
adjust press sensitivity; `HeadsetQuirks.sensorPlacement` sets the default for
known devices. Because the sensor only reports orientation (using
Android's game rotation vector, or fusing gyroscope and accelerometer readings
when no rotation vector is available), the controller anchors to the tracked
palm of the assigned hand, or falls back to a fixed spot in front of the chest
when that hand is not tracked. Its heading aligns with the head on the first
reading and whenever you recenter, and its grip pose pitches up by the Quest
Touch aim-to-grip angle so SteamVR draws the pointer ray along the puck. Click
input comes from `XR_ANDROID_mouse_interaction`, pointer buttons, or Enter-style
keys sent to the immersive activity. `XRInput.heldSensor` replaces hand tracking
on that side for the host stream unless an OpenXR controller is active there,
while keeping the hand's own pointer active on the panel.

While handheld mode is active, the immersive window requests Android pointer
capture so the touchpad delivers raw `SOURCE_TOUCHPAD` finger events. Once a
touchpad event arrives, the puck only takes over from hand tracking while the
pad is touched or clicked (plus a 0.4 s linger window), leaving hand tracking
active the rest of the time. Because pointer capture disables Android's default
tap-to-click behavior and the Aura's IQS9150 trackpad has no physical click
switch, `SensorPointer` detects taps and presses directly. A quick tap pulls
the trigger briefly, and tapping followed immediately by another touch holds it
until you lift your finger. The Android input loop polls every 4 ms and replays
batched historical touch samples with their original timestamps so short taps
are not missed. Capacitive touchpads measure contact area rather than physical
force (a flat thumb can read as high as a hard fingertip press), so a firm press
is detected as a rapid rise to `Settings.sensorPressRise` times the touch's
resting baseline, releasing once pressure drops halfway back. Because pressing
down nudges the puck, `SensorPointer` locks the aim ray to where it pointed
just before the press until the puck turns more than a few degrees, and delays
trigger presses for 0.1 s after the controller first appears so the host sees
the button transition down.

Once `InputDevice.getMotionRange` reports the touchpad dimensions (passed to
`SensorPointer.padSpans`), the surface splits into Touch-style zones. Resting a
finger on the outer 10% edge (left edge for right hand, right edge for left
hand) squeezes the grip, and pressing firmly there also pulls the trigger. The
bottom 20% acts as the menu button in the left hand, or immediately toggles the
panel in the right hand (`XRInput.takePanelAsk`) since SteamVR only has a left
menu button. The top third maps to the upper and lower face buttons (B on the
left and A on the right for the right hand; Y and X for the left hand). The
remaining center area acts as both the trigger and a relative thumbstick,
reaching full deflection at 20% of the pad's shorter dimension from where your
thumb entered that zone. Sliding off the stick zone releases the stick, while
an active click stays locked to the zone where it started. Resting your thumb
in any zone also reports the matching capacitive touch state.

The puck's vibrator (`ActivityCalls.vibrate` using `USAGE_PHYSICAL_EMULATION`)
gives a short haptic tick when a click starts or a held click releases, and
plays host haptic pulses for the assigned hand (`XRInput.sensorHaptic`).

`XRInput` defines a single action set covering `ControllerState` inputs, with
suggested bindings for Oculus Touch, Touch Pro, Meta Touch Plus, Pico Neo 3,
Pico 4, Vive Focus 3, Valve Index, YVR Touch (used by YVR and Play For Dream
headsets, which otherwise bind the simple controller profile with select mapped
to the A button), and Khronos simple controller profiles. When a hand is not
holding an active controller, `XRInput` queries the 26 joints from
`XR_EXT_hand_tracking`, which already match the joint ordering and axis
convention of `TrackedHand`. Transparent or chroma-keyed streams request
`XR_ENVIRONMENT_BLEND_MODE_ALPHA_BLEND` when supported. If the runtime does not
offer alpha-blend mode (or `HeadsetQuirks.passthroughLayer` is enabled),
`XRDisplay` creates an `XR_FB_passthrough` layer and submits it behind the
source-alpha projection layer. `XRDisplay` explicitly starts and pauses
passthrough cameras with `xrPassthroughStartFB` and `xrPassthroughPauseFB` as
transparency changes because the YVR runtime ignores
`XR_PASSTHROUGH_IS_RUNNING_AT_CREATION_BIT_FB`. Both `MetalXRGraphics` and
`VulkanXRGraphics` support chroma keying; the Vulkan backend compiles a second
`quad.frag` variant that uses dual-source blending to match `Quad.metal`.

### Sharp layer

OpenXR runtimes often recommend an eye swapchain resolution well below the
panel's center pixel density (for example, Galaxy XR recommends 1856 x 2160 for
its 3552 x 3840 panels, or roughly 18 PPD), whereas a Steam host's foveal tile
packs 2048 pixels into roughly 55 degrees. Rendering everything into the single
eye swapchain discards about half of the foveal tile's resolution on each axis.

When a frame's layout specifies a high-density region (`FrameLayout.View.sharp`),
`XRDisplay` submits two projection layers per eye, similar to how `vrlink`
submits separate base and foveal layers:

- The base eye layer covering the full field of view.
- A sharp overlay layer backed by a second swapchain per eye
  (`HeadsetQuirks.sharpLayerPixels`). Its field of view is computed by
  `Composition.sharpFrustum` to tightly enclose the high-density region from the
  current display eye pose, tracking the host's gaze-steered foveal tile each
  frame so the compositor samples it at native density.

`XRDisplay` renders into the top-left sub-rect of the sharp swapchain matching
the source region's pixel dimensions (clamped to the swapchain size). On Steam
hosts, where a single foveal tile covers the region, only that tile is drawn
onto a transparent attachment and alpha-blended over the base layer using its
feathered border. On WiVRn hosts, where foveation uses rectilinear bands rather
than an alpha-feathered inset, all quads are drawn into the sharp layer with a
hard resolution boundary; rendering all quads at the full 2048 x 2048 swapchain
size increased frame draw times on Galaxy XR from ~3 ms to ~11 ms, dropping
below 72 Hz.

To keep GPU fill cost low when rendering two layers:

- When the sharp layer draws a standalone foveal tile (Steam hosts), `XRDisplay`
  omits that tile from the base eye layer and renders the base layer into a
  swapchain sub-rect sized to 1.25x the peripheral tile dimensions (1152 or 2048
  square) rather than the full eye swapchain.
- When no new video frame has arrived since the previous display refresh,
  `XRDisplay` skips rendering and resubmits the previous frame's swapchain
  layers with their original render poses, letting the OpenXR compositor
  reproject them to the updated head pose.

When `XR_EXT_performance_settings` is available and
`HeadsetQuirks.sustainedPerformance` is enabled, `XRDisplay` requests sustained
high CPU and GPU performance levels at session startup and logs thermal or
throttling notifications (`openxr: GPU heat went from level 0 to 25 ...`).

On Steam hosts, `sharp` corresponds to the foveal tile; on WiVRn hosts, it
corresponds to the uncompressed center band. Because WiVRn only enables
foveation when the requested eye resolution exceeds the encoded stream size,
enabling the sharp layer causes the client to report
`DeviceProfile.detailEyePixels` (the runtime's recommended resolution multiplied
by `HeadsetQuirks.eyeDetail`) to WiVRn hosts. Steam hosts still receive the
standard recommended size, since SteamVR crops the foveal tile directly from its
render target according to SteamVR's render resolution setting.

When the sharp layer activates, `XRDisplay` logs `openxr: sharp layer on: ...`
with the effective pixels per degree of both layers.

### Host chroma key

In addition to the client's local HSV chroma key (configured in the app with an
arbitrary target color and near/far tolerances), the client supports SteamVR's
per-application host chroma key (`docs/svl-values/vte-id-table.md`). SteamVR
stores a key mode, one of six primary/secondary key colors, and a key threshold
per application, optionally shifts scene colors away from the key to prevent
accidental cutouts, and tags each frame header with the active key color and
dimming flag. Whenever passthrough is available (on OpenXR and visionOS across
all renderers), the client advertises host chroma-key support in
`DeviceProfile.capabilities` and `chromaKey`, receives the threshold over value
transport and the color and dimming flag in each frame header
(`FrameLayout.HostKey`), and keys the frame using a port of `vrlink`'s shader
(`hostKeyed` in `quad.frag` and `Quad.metal`). Frames carrying `HostKey` use the
host's chroma key, while untagged frames fall back to the client's local chroma
key if enabled.

Host chroma keying coordinates passthrough state, dimming, and foveated blending
to match `vrlink`:

- **Room view.** Value `0x36` tells the client whether the current scene needs
  passthrough behind the stream (enabled whenever key-colored geometry is
  visible, or continuously in "key content" mode). `StreamSession` echoes the
  state back in `0x34` and clears `hostKey` from frame layouts when room view is
  off so frames render opaquely; if the host never sends `0x36`, passthrough is
  enabled whenever a frame carries a key. Keying continues for 300 ms after room
  view turns off (`roomViewLinger`) so in-flight frames with key-colored pixels
  do not flash. In `XRDisplay`, passthrough only runs while the background can
  show through (before the first frame arrives, when local chroma keying is
  enabled, or when a frame has alpha or `hostKey`); otherwise the environment
  blend mode switches to opaque and any `XR_FB_passthrough` layer and camera
  feed are paused.
- **Dimming.** When a frame's dimming flag is set, both renderers blend
  passthrough behind keyed regions toward black up to 75% opacity, ramping in
  over 50 ms and out over 100 ms (`dimNow`).
- **Foveal tile blending.** When rendering with standard premultiplied "over"
  blending in Vulkan, overlapping opaque or semi-transparent tiles would double
  up passthrough occlusion across the foveal fade band. Given a foveal tile
  blended at alpha `a * c` (for feather weight `c`), `quad.frag` scales the
  underlying base tile's alpha in the overlap region (`Quad.covered`) to
  `a * (1 - c) / (1 - a * c)` so the combined alpha equals `a`. The same math
  applies when the runtime composites the sharp layer over the base projection
  layer. On Metal, dual-source blending cross-fades the foveal tile directly
  against the base tile (`cover = feather`), preserving combined alpha `a`
  without adjusting the base tile.

SteamVR hosts encode video frames using the BT.709 matrix without writing VUI
matrix coefficients in the bitstream, while `vrlink` configures its decoder for
BT.2020 and applies a 3x3 correction matrix (`_valve1_d2020d709`) in its
fragment shader (`docs/svl-values/vte-id-table.md`). `FrameMetadata` sets
`FrameLayout.encodedWith = .bt709` on Steam frames accordingly. On Android,
`ColorProbe` targets full-range BT.709 (producing `_valve1_d2020d709` when a
decoder converts using BT.2020) and re-probes the test frame with the correction
enabled at startup to verify the output colors. On Apple platforms, VideoToolbox
leaves the color matrix attachment unset on untagged bitstreams—which causes
Metal's sampler to default to BT.601—so `VideoDecoder` attaches the matrix from
`FrameLayout.encodedWith` to each decoded `CVPixelBuffer` (verified at 8-bit and
10-bit by `ColorPathTests`). Streams that specify color metadata in their
bitstream headers (such as WiVRn) leave `encodedWith` unset and use the
decoder's color conversion directly.

### Probing the video color pipeline

Hardware decoders and Vulkan `VkSamplerYcbcrConversion` drivers handle
full-range BT.2020 video inconsistently across Android headsets. Some Qualcomm
drivers apply a narrow-range expansion to full-range frames (pushing black
below zero), and samplers importing vendor-private `AHardwareBuffer` formats may
ignore the requested color matrix. To handle this automatically on Android, the
client probes the active decode-and-sample path at startup.

`ColorProbe` (in `VRLinkCore`) embeds short 256 x 256 HEVC Main 10 and Main
(8-bit) test clips containing 16 flat color patches with known Y'CbCr values (8
grays and 8 chroma patches) and VUI headers matching the live stream (full
range, BT.2020 primaries, gamma 2.2, `identity` matrix). At startup,
`Activity.measureColors` decodes each clip through a temporary
`MediaCodecDecoder` and passes the decoded frames to
`VulkanXRGraphics.probeColors`, which renders them through the stream's Y'CbCr
sampler into the offscreen stereo-downsample target with no color correction and
reads the pixels back. During the probe pass, `quad.frag` encodes outputs as
`sampled * 0.5 + 0.25` so out-of-range values below `0` or above `1` are
preserved in the 8-bit readback buffer. Because some decoders treat the initial
frame differently from subsequent frames, the probe evaluates both the first and
sixth decoded frames and uses the steady-state result.

`ColorProbe.analyze` compares the 16 sampled patch colors against each known
driver behavior: RGB conversion using BT.2020, BT.709, or BT.601, or unconverted
Y'CbCr, each with or without narrow-range expansion. When a candidate matches
within `0.03` per channel, `VulkanXRGraphics` stores the exact analytical
inverse 3x4 affine matrix (`Treatment.correction`, passed to `quad.frag` as
`style.fix0`–`fix2`) for that `AHardwareBuffer` external format. The matched
behavior is logged (`colors: ...`); if no candidate fits, all 16 patch readings
are logged and the renderer falls back to `HeadsetQuirks.shaderColorConversion`
and `HeadsetQuirks.undoRangeStretch`.

If a decoder switches to a different vendor buffer format mid-stream (as observed
on Play For Dream shortly after stream startup), any unprobed format also falls
back to the configured quirks. This probe only characterizes decoding and Y'CbCr
sampling up to the fragment shader; compositor color management on the output
swapchain is configured separately via `XR_FB_color_space`.

### Depth correction

`StereoDepthEstimator` (in `VRLinkCore`, generic over the decoded frame type and
typealiased as `DepthEstimator` in `VRLinkVideoToolbox`) estimates scene depth
from stereo disparity between the left and right eye views, allowing `XRDisplay`
to warp the stream quads for translational reprojection just like
`CompositorDisplay` on visionOS. Each `XRGraphics` backend supplies its own
frame readback path:

- `MetalXRGraphics` runs stereo downsampling and matching on the GPU with
  `StereoShrink`, sharing the implementation used on visionOS.
- `VulkanXRGraphics` renders both eyes side by side into a small offscreen image
  using the existing quad pipeline and render pass, copies the result into a
  host-visible buffer, and reads the pixels back once that frame's fence
  signals. `StereoDepthEstimator` then runs `StereoMatcher` on the CPU on a
  utility-priority queue. This path is enabled when using an 8-bit swapchain
  format.

### In-headset panel

OpenXR targets do not have a system window manager for a host picker, so the UI
is rendered into an RGBA pixel buffer and shown as a quad layer inside the VR
session. `VRLinkPanel.Panel` draws `ClientModel` (see [UI model](#ui-model))
with Dear ImGui, including discovered hosts, an on-screen keypad for manual IP
entry, connection status, the WiVRn PIN prompt, and settings from
`SettingsForm`.

Rather than maintaining separate ImGui GPU backends for Metal and Vulkan,
`PanelRasterizer` rasterizes ImGui's triangle lists on the CPU into a
premultiplied RGBA buffer. The same pixel buffer can back an OpenXR quad layer
or a 2D launcher window, and unit tests can check the rendered output directly.
`Panel` hashes ImGui's draw lists each frame and only re-rasterizes when they
change. Graphics backends copy that buffer into an 8-bit sRGB swapchain image
through a staging buffer (`choosePanelFormat`, `adoptPanel`, and `drawPanel` on
`XRGraphics`).

`XRPanelLayer` places the panel as an `XrCompositionLayerQuad` 1.6 m in front of
you each time it appears and intersects pointer rays with the quad to get panel
pixel coordinates. Those rays use dedicated `point` and `press` actions bound to
controller aim and trigger, or to hand aim and pinch through
`XR_EXT_hand_interaction`. On runtimes that support `XR_EXT_hand_tracking`
without `XR_EXT_hand_interaction` (such as Play For Dream), bare hands have no
OpenXR aim action pose, so `XRInput` falls back to `HandPointer`, which computes
the pointer ray and index-pinch state from the hand joints using the same
geometry sent to the host. Keeping panel actions separate from the stream's
`aim` and `trigger` actions prevents a hand-interaction profile from making a
tracked hand look like a controller to the host.

The panel stays up until the first video frame is decoded. Holding the menu
button for 0.8 s shows or hides the panel during an active stream, while short
presses still go to SteamVR. The platform system button (Android's back
button) does the same without a controller. Hand tracking does not have a gesture to reopen the
panel yet, so without controllers it only reappears after the stream ends.

Dear ImGui (`CImGui`, v1.91.9b) is vendored with build flags at the bottom of
`imconfig.h` and wrapped in a plain C header (`CImGui.h`). Swift can import
`imgui.h` directly through C++ interop, but enabling C++ interop on a Swift
target forces every downstream target to enable it too, which would compile the
app targets and their OpenXR, Vulkan, and Android NDK headers as C++.

### macOS OpenXR client

`OpenVRLinkXR` runs OpenVRLink as a macOS OpenXR application, pairing
VideoToolbox decoding, `QuadRenderer`, and CoreAudio with an `XRDisplay` session
instead of an AppKit window. You can test it against
[OXRSys](https://github.com/demonixis/oxrsys), a macOS OpenXR runtime that
forwards frames to a Quest, Pico, or Vision Pro headset:

```
XR_RUNTIME_JSON=<oxrsys>/build/runtime/oxrsys-runtime.json swift run OpenVRLinkXR [host]
```

Running without a host argument opens the in-headset panel with hosts found on
the local network; passing `address`, `steam://address`, or
`wivrn://address[:port]` connects right away. `main.swift` sets up VideoToolbox,
CoreAudio, microphone capture, and Bonjour discovery, and hands session
management off to `XRClient`. Pass `--pictures <folder>` to save periodic
left-eye swapchain captures and redrawn panel images as PNGs for headless
debugging. Controller input, hand tracking, pointer rays, haptics, and physical
headset output via OXRSys still need testing on hardware.

### Android

`client/android/build.sh` cross-compiles `libOpenVRLinkAndroid.so` with the
Swift SDK for Android and packages a signed APK using the Android SDK
command-line tools (`aapt2`, `zipalign`, and `apksigner`), with no Gradle, Java,
or Kotlin code. Android's built-in `NativeActivity` loads the native library and
calls `ANativeActivity_onCreate` in `OpenVRLinkAndroid/Activity.swift`. The
manifest includes metadata for Android XR, Quest, and Pico, targeting Android 10
(API 29) and later.

| component | Android implementation | location |
|---|---|---|
| decoder | `AMediaCodec` decoding into `AImageReader` surfaces (`AHardwareBuffer` frames, one codec per video stream) | `VRLinkMediaCodec/MediaCodecDecoder.swift` |
| graphics | Vulkan renderer importing `AHardwareBuffer` images with `VkSamplerYcbcrConversion` | `VRLinkVulkan/VulkanXRGraphics.swift`, `Shaders/` |
| audio | Low-latency PCM output and microphone capture via AAudio | `VRLinkAndroidAudio` |
| WiVRn discovery | `MulticastDNS` (in `VRLinkCore`), a UDP mDNS/DNS-SD browser | `VRLinkCore/MulticastDNS.swift` |
| platform APIs | JNI calls into Android framework classes for runtime permissions, activity launches, and device name lookup | `OpenVRLinkAndroid/Java.swift` |
| NDK bindings | C module exposing NativeActivity, MediaCodec, AAudio, and Vulkan headers | `CAndroidNDK` |

The Vulkan shaders are written in GLSL under `VRLinkVulkan/Shaders` and
precompiled to SPIR-V into `QuadShaders.swift` by `compile.sh`. The signed APK
is roughly 70 MB, about 40 MB of which is Swift Foundation's ICU data. The
launcher icon is an adaptive icon generated from the visionOS icon layers by
`android/make-icon.py` and compiled from `android/res` with `aapt2`.

Android XR's OpenXR runtime is a system library (`libopenxr.google.so`), so
`AndroidManifest.xml` must declare it with `<uses-native-library>` to expose it
to the app's linker namespace; otherwise the OpenXR loader fails with
`XR_ERROR_RUNTIME_UNAVAILABLE`.

#### Launch modes

Some standalone headsets launch VR apps directly into an immersive OpenXR
session, while others expect a 2D launcher window first. By default, `build.sh`
includes only the immersive entry point in `AndroidManifest.xml`; passing
`--flat` adds the 2D entry point and marks it with the `LAUNCHER` intent
category:

- `android.app.NativeActivity` starts directly in an immersive session
  (`XR_ACTIVITY_START_MODE_FULL_SPACE_UNMANAGED`) and runs `XRClient` with the
  panel shown as a quad layer.
- `.Panel` is an `<activity-alias>` without the immersive XR metadata, so
  Android opens it as a 2D window. `Activity.swift` copies the panel's RGBA
  buffer into the window with `ANativeWindow_lock` and forwards touch events
  from `AInputQueue` to the panel. Selecting a host launches the immersive
  activity to start the stream.

We use an `<activity-alias>` so the APK does not need a custom Java `Activity`
subclass; native code checks the component name on the launch intent to tell
which entry point started it. Both activities run in the same process and share
one `ClientModel` and `Panel` behind a lock, since Dear ImGui uses a single
global context.

The `--flat` 2D entry point is not supported on Android XR. On Galaxy XR, an
`<activity-alias>` inherits the target activity's unmanaged full-space mode
regardless of its own start-mode property, leaving a 2D window stuck on the
splash screen without pointer input. Because the Galaxy XR launcher also opened
the alias even when only the immersive activity carried `LAUNCHER`, default
builds omit the alias from the manifest. Supporting a 2D launcher window on
Android XR would require a separate Java `Activity` subclass and a DEX build
step.

#### Permissions

Runtime permissions are requested over JNI with `Activity.requestPermissions`.
Receiving `onRequestPermissionsResult` would require a custom Java `Activity`
subclass, so native code waits for the activity to pause and resume around the
system permission dialog and then re-checks the permission state.

- `android.permission.HAND_TRACKING`, `EYE_TRACKING_FINE`, and `FACE_TRACKING`
  (Android XR) are requested when the immersive activity starts, before creating
  the OpenXR instance, because the runtime only advertises hand tracking,
  `XR_EXT_eye_gaze_interaction`, and `XR_ANDROID_face_tracking` when the
  corresponding permission is already granted. Devices that do not define those
  permissions skip the prompt (Quest grants `com.oculus.permission.HAND_TRACKING`
  at install time).
- `com.oculus.permission.EYE_TRACKING`, `com.oculus.permission.FACE_TRACKING`
  (Quest), and `com.picovr.permission.EYE_TRACKING` (Pico) are included in the
  same startup permission request on devices that define them to enable
  `XR_EXT_eye_gaze_interaction` and `XR_FB_face_tracking2`.
- `android.permission.RECORD_AUDIO` is requested when a stream starts with
  "Send my microphone" enabled.
- "Send my face tracking" and "Send my eye tracking" (`Settings.faceTracking`
  and `Settings.eyeTracking`, both enabled by default) are shown alongside the
  microphone toggle when the OpenXR runtime provides the corresponding tracker.
  Disabling either toggle stops sampling immediately via
  `XRDisplay.sendsFaceAndEyes`. Because tracking capabilities are advertised in
  `DeviceProfile` when connecting, enabling a toggle that was off when the
  session started takes effect on the next connection.

#### Headset quirks

`HeadsetQuirks` (in `VRLinkCore`) identifies the headset from Android's `Build`
properties and stores per-device workarounds for behavior that OpenXR and
MediaCodec do not report. Defaults follow ALVR's OpenXR client:

| quirk | default | description |
|---|---|---|
| `floatTarget` | off | Render to `R16G16B16A16_SFLOAT` swapchains when offered. Off by default because the video stream is 8-bit and 8-bit sRGB swapchains behave consistently across runtimes. |
| `floatTargetIsEncoded` | on for Pico and Galaxy XR | Whether the compositor treats a float swapchain as sRGB-encoded rather than linear, which OpenXR leaves unspecified. |
| `encodedTarget` | off (on for Quest headsets) | Renders to sRGB swapchains through 8-bit UNORM image views (`XR_SWAPCHAIN_USAGE_MUTABLE_FORMAT_BIT`) so the fragment shader writes sRGB-encoded values directly instead of converting each pixel to linear light for the GPU to re-encode. Alpha blending then operates on sRGB-encoded values. Falls back to standard sRGB views if the runtime rejects mutable-format swapchains (`debug.openvrlink.encoded_target`). |
| `sharpWhenTransparent` | on (off for Quest Pro) | Keeps rendering the sharp foveal layer while the stream is transparent during room view or chroma keying. Chroma keying adds per-pixel shader cost and passthrough adds compositor GPU overhead, which prevents Quest Pro from maintaining 90 Hz when both are enabled (`debug.openvrlink.sharp_when_transparent`). |
| `videoRange` | as reported by decoder | Overrides narrow or full YCbCr range conversion for decoders that misreport color range. |
| `measureColors` | on | Probes the video decode and Y'CbCr sampling path at startup with `ColorProbe` and applies an inverse 3x4 color matrix in `quad.frag` (see [Probing the video color pipeline](#probing-the-video-color-pipeline)). When disabled or when the probe matches no known behavior, the renderer falls back to `shaderColorConversion` and `undoRangeStretch`. |
| `shaderColorConversion` | off | Configures the Vulkan sampler with `RGB_IDENTITY` and converts Y'CbCr to RGB (full-range BT.2020, non-constant luminance) in `quad.frag` instead of using the GPU driver's Y'CbCr conversion. |
| `undoRangeStretch` | on for Play For Dream | Inverts a narrow-range expansion (16...235 to 0...255) applied by the decoder or GPU driver to full-range frames, matching the range fix ALVR applies on most standalone headsets. |
| `headVelocityFromPoses`, `controllerVelocityFromPoses` | head: Pico, Vive, YVR, Play For Dream; controllers: Pico, Vive | Derives linear and angular velocities by finite-differencing poses 20 ms apart instead of using the runtime's reported velocity vectors. These runtimes report velocities in the wrong coordinate frame, causing misdirected host pose prediction (matching ALVR's `get_head_data` workaround). |
| `layerFilter` | `none` (`sharpen_quality` on Galaxy XR) | Projection layer scaling filter requested via `XR_FB_composition_layer_settings` when supported (sharpening when upscaling, supersampling when downscaling, or runtime auto-selection, matching `vrlink`). |
| `colorSpace` | `rec709` | Color space declared to the compositor via `XR_FB_color_space` when supported (matching ALVR). Leaving wide-gamut displays unmanaged oversaturates the sRGB-rendered stream. |
| `decoderWidth`, `decoderHeight` | 2048 x 2048 | Initial decoder dimensions used when parameter sets are not parsed beforehand (currently AV1). `PictureSize` parses H.264 and HEVC dimensions from the SPS. |
| `decoderLowLatency` | on | Enables the Android 11 `low-latency` key and Qualcomm's vendor low-latency extension. |
| `gripOffset` | per-headset (from ALVR) | Local transform `(x, y, z, pitch, yaw, roll)` applied to the left controller grip pose (and mirrored for the right) so non-Quest controllers align with the Quest Touch profile reported to the host. Computed by composing ALVR's per-headset offset with the inverse of ALVR's Quest offset (`get_controller_offset` in `alvr/client_openxr/src/interaction.rs`); on Galaxy XR this shifts the grip 5.5 cm back along +Z with +15 deg of pitch. |
| `waitForGPU` | on (off for Quest headsets and Galaxy XR) | Waits on the frame's GPU fence before releasing swapchain images to the OpenXR runtime. When disabled, the renderer triple-buffers per-frame Vulkan resources so the CPU can prepare the next frame while the GPU is still rendering the current one. On Quest Pro in 90 Hz room view, disabling this raised the frame rate from 65-75 fps to 89-90 fps while adding 3-4 ms of predicted latency (`debug.openvrlink.wait_for_gpu`). |
| `emptyTopLayer` | off (on for Galaxy XR) | Submits a 1 mm transparent quad 1 m ahead in view space on top of all other layers, backed by a 2 x 2 Android `Surface` swapchain (`XR_KHR_android_surface_swapchain`, which Galaxy XR enables even though it does not list the extension). On Galaxy XR, the compositor downscales projection layers unless the frame includes an Android `Surface` layer such as the system menu. Adding this quad keeps opaque streams sharp on Galaxy XR, though the compositor still downscales frames during passthrough. Angelo Pascuzzi's `xr-porting-hub` Steam Link patches use the same workaround. |
| `skipEmptyProjection` | off (on for Galaxy XR) | Omits the projection layer when no video stream is active. On Galaxy XR, submitting a projection layer while passthrough is visible causes the compositor to downscale every layer, including the UI panel. Submitting only the panel's quad layer when idle keeps the UI sharp. |
| `streamQuads` | `never` (`room` on Galaxy XR) | Submits video views as per-eye `XrCompositionLayerQuad` layers instead of projection layers. Can be set to `never`, `always`, or `room` (which uses quads only while passthrough is visible to avoid Galaxy XR's projection-layer downscaling). Each quad is placed where the view frustum intersects a plane `quadDistance` meters in front of the eye. |
| `quadDistance` | 50 | Distance in meters from the eye to the quad plane used by `streamQuads`. Placing the quads at 50 m makes compositor reprojection behave nearly like a projection layer and avoids the translational judder seen on Galaxy XR at closer distances like `vrlink`'s ~2 m. |
| `reuseFrames` | on | When no new video frame has arrived on a display refresh, resubmits the previously rendered swapchain images and poses for the compositor to reproject (disabled when `compositorPlacesLayers` is off). Because compositor reprojection is rotation-only, `XRDisplay` re-renders every refresh while stereo depth warping is active to avoid translational judder, falling back to frame reuse if GPU draw time exceeds 60% of the refresh period until it drops back below 40%. When off, `XRDisplay` re-renders every refresh. |
| `blendTest` | `none` | Overrides the environment blend mode and layer alpha flags to test compositor downscaling during passthrough on Galaxy XR. Setting `env` uses alpha-blend environment mode on opaque frames, `flag` sets the source-alpha blend flag on opaque layers, and `both` turns on both overrides. Setting `no_env` keeps opaque environment mode on transparent frames, and `no_flag` clears the source-alpha blend flag on transparent layers. |
| `sharpLayerPixels` | 2048 | Width and height in pixels of the secondary per-eye swapchain used for the high-density foveal layer (see [Sharp layer](#sharp-layer)); 0 disables the second layer. |
| `eyeDetail` | 1.4 (1.9 on Galaxy XR) | Ratio of the display's center pixel density to the runtime's recommended eye swapchain size. Multiplied into the eye resolution reported to WiVRn hosts when the sharp layer is active so WiVRn enables foveation. |
| `sustainedPerformance` | on | Requests sustained high CPU and GPU performance levels via `XR_EXT_performance_settings` when the OpenXR session starts. |
| `compositorPlacesLayers` | off for YVR and Play For Dream | Whether the OpenXR compositor honors per-layer poses and fields of view. When off, `XRDisplay` renders every frame from the current display view and disables the sharp layer, sub-rect eye rendering, and frame-layer reuse (matching ALVR's `use_custom_reprojection` workaround). |
| `passthroughLayer` | on for YVR and Play For Dream | Uses an `XR_FB_passthrough` composition layer for passthrough even if the runtime advertises `XR_ENVIRONMENT_BLEND_MODE_ALPHA_BLEND`. Runtimes without alpha-blend mode use `XR_FB_passthrough` automatically. |
| `leanUplink` | on for Galaxy XR | Starts sessions sending hand-tracking packets once per video frame rather than with every pose update. On Galaxy XR, Wi-Fi begins rejecting outgoing packets with `EAGAIN` once the Wi-Fi thermal sensor exceeds ~75 °C. On all headsets, any 1-second interval with rejected sends steps down the uplink rate (hands once per frame, poses twice per frame, then poses once per frame), and 10 seconds without errors steps it back up (logged as `uplink: ...`). |
| `decoderOperatingRate` | 32767 | `operating-rate` passed to `AMediaCodec` (0 leaves it unset). Qualcomm decoders scale clocks from this hint and default to 30 fps without it; 32767 matches ALVR's maximum-rate setting. If configuring the codec fails with this key set, the decoder retries without it. |

On Android, the in-headset panel's Quirks tab exposes most of these settings
(`HeadsetQuirks.options`) initialized to the detected headset's defaults and
persists user changes in `Settings.quirkOverrides`. Changes to `emptyTopLayer`,
`skipEmptyProjection`, `streamQuads`, `quadDistance`, `reuseFrames`,
`sharpWhenTransparent`, and `blendTest` take effect immediately; other quirks apply the next time an
immersive session starts. At session startup, OpenVRLink applies the headset
defaults, then saved panel overrides, and finally any `debug.openvrlink.*`
system properties.

You can override any of these without rebuilding by setting
`debug.openvrlink.*` system properties before launching the app. Active values
are logged at startup along with the chosen swapchain format and the decoder's
reported YCbCr model and range:

```
adb shell setprop debug.openvrlink.float_target 1
adb shell setprop debug.openvrlink.float_encoded 0
adb shell setprop debug.openvrlink.video_range full      # narrow, full, or auto
adb shell setprop debug.openvrlink.decoder_operating_rate 0
adb shell setprop debug.openvrlink.sustained_performance 0
adb shell setprop debug.openvrlink.lean_uplink 0
adb shell setprop debug.openvrlink.compositor_places_layers 0
adb shell setprop debug.openvrlink.passthrough_layer 1
adb shell setprop debug.openvrlink.shader_color_conversion 1
adb shell setprop debug.openvrlink.sharp_layer 0         # pixels per side; 0 turns the sharp layer off
adb shell setprop debug.openvrlink.eye_detail 1.5
adb shell setprop debug.openvrlink.grip_offset 0,0,0.055,15,0,0   # x,y,z meters; pitch,yaw,roll degrees
adb logcat -s OpenVRLink
```

To connect without using the panel during testing, write a target host
(`steam://address`, `wivrn://address[:port]`, or a plain address) to `host.txt`
in the app's internal files directory, and the immersive activity will connect
to it on launch.

#### Wired networks

Android routes sockets over its default network unless bound explicitly, and a
direct USB or Ethernet connection to a PC without internet access never becomes
the default network. `Activity.swift` queries `ConnectivityManager` over JNI for
connected `TRANSPORT_ETHERNET` and `TRANSPORT_USB` networks and passes their
interface names to `HostConnector`. When connecting over one of those
interfaces, `NetworkInterfaces.bind` (in `VRLinkCore`) binds each socket to the
matching network handle via `android_setsocknetwork` and logs
`using wired interface <name>`.

#### Low-latency Wi-Fi

While streaming, `Activity.swift` acquires a `WifiManager.WifiLock` in
`WIFI_MODE_FULL_LOW_LATENCY` (mode 4, Android 10+) over JNI and releases it when
the stream stops. Android honors this lock while the app is foregrounded with
the display active, disabling Wi-Fi power save and requesting low-latency mode
from the Wi-Fi driver. This matches `vrlink` (`WifiLock::Lock` in
`libvrlink_scene.so` calls `createWifiLock(4, ...)` after checking
`WAKE_LOCK`). Acquiring the lock requires `ACCESS_WIFI_STATE` and `WAKE_LOCK`,
plus `com.oculus.permission.WIFI_LOCK` on Quest. Acquisition status is logged
as `wifi: holding the low-latency lock`.

Android apps cannot disable background Wi-Fi scanning directly; whether
`WIFI_MODE_FULL_LOW_LATENCY` also suppresses background scans or roaming
depends on the vendor Wi-Fi driver.

#### Headset manifest metadata

`AndroidManifest.xml` includes the vendor-specific metadata and categories
expected by standalone headset launchers, modeled after `steamlink-vr.apk`
(`com.valvesoftware.steamlinkvr` 2.0.20):

| entry | purpose |
|---|---|
| `com.oculus.intent.category.VR`, `com.oculus.supportedDevices`, `com.oculus.vr.focusaware` | Quest: marks the app as immersive VR across all Quest models and keeps rendering behind the system overlay |
| `com.yvr.intent.category.VR` | YVR and Play For Dream launchers |
| `pvr.app.type` (application and activity), `pvr.sdk.version` = `OpenXR` | Pico |
| `com.htc.vr.content.NumDoFHmd`, `NumDoFController`, `NumController` | Vive (declares 6DoF HMD and two 6DoF controllers) |
| `android.window.PROPERTY_XR_BOUNDARY_TYPE_RECOMMENDED` = `XR_BOUNDARY_TYPE_LARGE` | Android XR: requests system room-boundary rendering during opaque full-space streaming |
| `android.hardware.xr.input.controller`, `hand_tracking`, `eye_tracking` (optional) | Android XR input feature declarations |
| `resizeableActivity` = `false`, fullscreen theme | Disables window chrome and resizing on the immersive activity |

Several entries from `steamlink-vr.apk` are omitted intentionally:
`com.oculus.handtracking.frequency` = `LOW` (already the default), Pico face
tracking permissions (not implemented), `oculus.software.vr.app.hybrid` and
location permissions (used by the 2D Steam Link shell and its 5 GHz Wi-Fi
check), and `libopenxr_forwardloader.oculus.so` (OpenVRLink bundles the
standard Khronos loader instead).

#### Thermal throttling

`XRDisplay` monitors thermal notifications from `XR_EXT_performance_settings`
(`XR_PERF_SETTINGS_SUB_DOMAIN_THERMAL_EXT`). While the highest reported thermal
level is `XR_PERF_SETTINGS_NOTIF_LEVEL_IMPAIRED_EXT` (`75`), `XRDisplay` steps
the display refresh rate down one supported rate at a time—first after 3 s, and
then every 30 s. Once thermal state returns to normal (`0`) for 30 s, it steps
the refresh rate back up toward the host's requested rate. Each rate change
updates the frame interval reported by the streaming session so the host scales
back rendering and encoding to match (`openxr: heat level 75; holding the stream
to ...`).

If thermal throttling remains active at the display's lowest native refresh
rate (for example, 60 Hz), `XRDisplay` adds one final half-rate step (30 fps):
the display stays at 60 Hz, while the session reports a 2x frame interval so
the host renders and encodes every other display refresh. Intermediate
half-rates of higher refresh rates (such as 45 fps at 90 Hz or 36 fps at 72 Hz)
are skipped because switching from 60 Hz up to 90 Hz to reach 45 fps raises
display clocks while the headset is already hot, and each rate change triggers
an encoder reset on the host (stepping through 60, 45, 36, and 30 fps on Galaxy
XR caused up to eight host encoder resets within 15 s).

Because `driver_vrlink` selects its target rate from the client's advertised
rate list and retries every second if the client runs slower (`vrlink: Client
is ignoring our request for 72.00 Hz (still at 60.00 Hz); retrying`),
`StreamingSession.holdRefreshRates` restricts the advertised `availableRates`
list to rates at or below the active thermal cap (or the half-rate alone)
before changing the reported frame interval, then restores the full list once
throttling clears.

On Galaxy XR over Wi-Fi, high temperatures can also stall the kernel's outbound
UDP queue, causing non-blocking `send` calls to fail with `EAGAIN` even at low
packet rates. `UDPSocket` requests a 4 MB `SO_SNDBUF` (up from the default
buffer of roughly 100 small packets) and queries `SIOCOUTQ` to log outbound
queue buildup (`uplink: N KB sent but still held by the system`).

#### Performance logging

During an active stream, `XRDisplay` and `MediaCodecDecoder` log summary metrics
every five seconds:

- `openxr: showed N frames/s of R (M new pictures/s); each frame waited ...,
  prepared ..., drew ..., ended ...` (`FramePace` in `XRDisplay`): reports
  average time spent in `xrWaitFrame`, building quad meshes, `XRGraphics.draw`
  (including waiting on the previous frame's fence), and `xrEndFrame`.
- `decoder: N pictures/s in (B Mbit/s), M out, each taking T ms`
  (`MediaCodecDecoder`): reports input packet rate and bitrate, decoded output
  rate, and queue-to-output decode latency.

If the new-picture rate drops while draw times stay short, the bottleneck is on
the network or in `MediaCodec`; if draw times grow or displayed frames fall
below the refresh rate, rendering is falling behind. Stream resolution is chosen
by the host (`driver_vrlink/streamFormatWidth`, which the companion sets to 2048
for a 2048 x 8192 atlas) and cannot be negotiated by the client
(`docs/svl-values/startup-exchange.md`).

`MediaCodecDecoder` outputs pooled `AHardwareBuffer` instances that
`VulkanXRGraphics` imports once and caches by buffer ID. Because the hardware
decoder writes into those buffers from an external queue, `VulkanXRGraphics`
records a queue-family ownership transfer from `VK_QUEUE_FAMILY_FOREIGN_EXT`
before sampling a buffer in a frame and releases ownership back at the end of
the command buffer so newly decoded contents are visible to Vulkan.

Current limitations on Android:

- Chroma keying requires Vulkan `dualSrcBlend` and
  `XR_ENVIRONMENT_BLEND_MODE_ALPHA_BLEND` passthrough; the chroma-key settings
  are hidden when either is unsupported.
- Vulkan stereo depth readback requires an 8-bit swapchain format.
- Battery reporting is not implemented.
- AV1 streams configure the decoder with placeholder initial dimensions.
- AAudio streams do not recover after audio output device changes yet.
- Hand tracking has no gesture to reopen the panel during a stream.

### UI model

`ClientModel` (in `VRLinkCore`) holds the client's UI state and user actions
without depending on a UI framework. `ClientModel.State` tracks the connection
phase (`choosing`, `connecting`, or `streaming`), status text, discovered hosts,
whether a WiVRn PIN prompt is up, and the selected target host. Whenever state,
settings, or the last manually entered address change, `ClientModel` fires
`onChange` and saves updated settings or addresses in the background.

UI code calls `connect(to:)`, `connectToTyped()`, `stop()`, and `answerPin(_:)`,
and reads or writes `settings` and `remembered`. On the other side, the app
shell provides `startStream` and `stopStream` closures and reports session
events back through `show`, `streamStarted`, `streamPaused`, and `streamEnded`.
When a WiVRn host asks to pair, `askPin` blocks the connection thread until the
user enters a PIN or cancels.

`SettingsForm` describes the user-facing settings as sections of toggles,
sliders, and color pickers bound to `Settings` key paths. Filtering by a
platform's `Features` gives any UI toolkit the list of controls to draw without
duplicating the form layout.

| UI | how it uses `ClientModel` |
|---|---|
| visionOS (SwiftUI) | `Connection` republishes the model's hosts, status, and PIN prompt as `@Published` properties. The views manage opening immersive spaces directly, and their settings forms are written in SwiftUI because they mix in visionOS-only controls (Room Setup and calibrations). |
| OpenXR shells (Dear ImGui) | `Panel` reads `state` each frame and invokes the action methods; `XRClient` wires up the shell callbacks. |
| Win32, Android views, or other toolkits | Observe `state` via `onChange`, invoke the same action methods, and generate settings controls from `SettingsForm`. |

### Cross-platform refactoring

Several shared types in `VRLinkCore` keep session, UI, discovery, and rendering
logic out of the platform backends:

- `StreamFrame` and `StreamDecoder` (`VRLinkCore/StreamLink.swift`) make
  `DisplayQueue`, `XRDisplay`, and session management generic over platform
  frame and decoder types.
- `StreamLink` manages host connection, pairing, decoder wiring, and `PlaySpace`
  transforms without depending on SwiftUI or platform session frameworks.
  `VRLinkAppleSession.Connection` wraps it as a SwiftUI `ObservableObject`.
- `HostFinder` maintains a combined list of Steam hosts (found via UDP
  broadcast) and WiVRn hosts (found via `ServiceFinder`, backed by Bonjour's
  `ServiceBrowser` on Apple platforms and `MulticastDNS` elsewhere).
- `ClientModel` and `SettingsForm` hold shared UI state and settings definitions
  (see [UI model](#ui-model)).
- `DeviceIdentity` bundles the device name, hardware model, OS version, and
  client version sent to hosts during pairing and session setup.
  `SystemVersion.device(named:)` builds it on Apple platforms, while Android
  reads system properties and JNI.
- `PictureAssembler` groups decoded images from multi-stream frames (such as
  WiVRn stereo and alpha streams) into complete frames for `VideoDecoder` and
  `MediaCodecDecoder`.
- `PictureSize` parses coded display dimensions from H.264 and HEVC sequence
  parameter sets.
- `HeadsetQuirks` stores per-headset workarounds for behavior that runtimes do
  not report.
- `QuadMesh` projects world-space quads into clip-space triangle meshes for
  per-eye rendering.
- `Log.write` redirects log output (for example, to Android `logcat`).
- `SystemCalls.swift` re-exports platform C libraries (`Android` or `Glibc` on
  non-Apple platforms) and wraps POSIX socket calls and flags whose types differ
  on Linux and Android.

`MulticastDNS` sends one-shot mDNS queries from an ephemeral port. Responders
answer unicast to queries from non-5353 ports (RFC 6762 section 6.7), so the
client does not need to bind port 5353 or acquire an Android Wi-Fi multicast
lock. It returns IPv4 addresses directly because Android's system resolver does
not resolve `.local` hostnames.

Remaining platform coupling to clean up:

- `QuadRenderer` packs vertices separately instead of using `QuadMesh`. Its
  vertex layout interleaves both eyes for visionOS single-pass layered rendering
  with reversed-Z depth, while `QuadMesh` builds one mesh per eye; unifying them
  requires updating the Metal shaders' vertex layout.
- The AV1 sequence-header parser lives in `VRLinkVideoToolbox`, so `PictureSize`
  does not support AV1 yet.
- `DeviceProfile.ownModel` checks for `"visionOS"` by string.
- Room selection and spatial anchors (`RoomTracker` and Room Setup) are tied
  to ARKit and RealityKit, though the room data model and polygon math live in
  `VRLinkCore` (OpenXR uses the runtime's stage boundary directly).
- `DeviceProfile.handValues` picks between Oculus Touch and PSVR2 Sense
  controller models rather than reading the active OpenXR interaction profile.
- The visionOS settings views build their forms in SwiftUI instead of using
  `SettingsForm`.

## Rooms

A room defines a saved play area with a center point, forward direction, floor
height, and floor boundary polygon. On visionOS, users create and edit rooms in
the Room Setup immersive space, and room definitions are persisted to
`rooms.json` in the data directory.

| component | file |
|---|---|
| Room model, `PlaySpace` transforms, and SteamVR chaperone JSON | `VRLinkCore/Rooms.swift` |
| Floor polygon math (stroke loops, expansion, self-intersection cleanup, inscribed play-area rectangle) | `VRLinkCore/FloorShape.swift` |
| Applying `PlaySpace` to outgoing poses and incoming frames | `VRLinkAppleSession/Connection.swift` (`playSpace`) |
| ARKit world anchors and floor plane detection | `VRLinkVisionTracking/RoomAnchors.swift` |
| Active room selection and recentering during a session | `VRLinkVisionRooms/RoomTracker.swift` |
| Room Setup immersive space and controls | `VRLinkVisionRooms/RoomSetupSpace.swift` |

### World anchors

Each room is stored relative to a platform world anchor (an ARKit `WorldAnchor`
on visionOS), and the room uses the anchor's UUID as its identifier. Because
world anchors stay fixed in physical space across tracking-origin resets, app
relaunches, and headset reboots, saved rooms stay aligned with the physical
room. Only the anchor's position and horizontal yaw are used so the room's axes
remain level. Because ARKit only runs world tracking inside an immersive space,
anchors can only be added, removed, or located while an immersive space is open.
Whenever ARKit reports an anchor that does not match any saved room in
`rooms.json`, `RoomAnchors` deletes it; this also cleans up anchors left behind
when the user presses "Delete All Rooms" from the 2D settings window.

### Play-space transforms

During streaming, `Connection` transforms every outgoing pose (head,
controllers, hand joints, and pinch rays) into the active room's coordinate
space, where `y = 0` is the room's floor. When decoded frames arrive from the
host, `Connection` transforms their rendered eye poses back into tracking space.
Handling both conversions in `Connection` keeps trackers, renderers, and stereo
depth estimation in raw tracking space, so neither streaming protocol
implementation needs room-specific logic.

### Room selection and boundaries

`RoomTracker` picks a room once per session after the streaming immersive space
opens and ARKit reports a valid head pose (the network connection starts before
the space opens, while tracking is still inactive). A room matches if the user
is standing inside its boundary or within 2.5 m of its center; if multiple rooms
match, the one with the closest center is selected. Rooms whose anchors ARKit
has not located are ignored, though `RoomTracker` waits up to 4 s for ARKit to
report on all saved rooms before deciding. If no room matches, `Connection`
falls back to the raw tracking origin with no boundary. Because poses are sent
in tracking space until room selection finishes, the view can shift once during
the first few moments of a session.

For Steam hosts, the room boundary is sent in the `VTE_CLIENT_CHAPERONE` value
(`docs/svl-values/vte-id-table.md`), with one chaperone wall per polygon edge
and a fresh `universeID` on every update so SteamVR reloads it mid-session.
WiVRn has no boundary message, so WiVRn hosts receive room-relative poses
without a boundary.

### Recentering

Recentering can be triggered either by the Steam host sending VTE event 0x16
(SteamVR's local zero-pose reset, such as `vrcmd --recenter`, is handled
entirely on the host) or by the user holding the Digital Crown on visionOS,
which resets the system tracking origin and fires `onWorldRecenter`. In either
case, `RoomTracker` moves the play space's origin beneath the user's head and
rotates it to match their current heading for the remainder of the session. The
physical boundary does not move: its corners are recomputed in the recentered
play space and re-sent to the host, so the play-space origin may no longer sit
at the center of the boundary. The saved room in `rooms.json` is left untouched
for future sessions.

After a Digital Crown recenter, `RoomTracker` waits until the room's anchor has
been re-measured against the new tracking origin before updating the play space.
When playing without a room, a Digital Crown recenter requires no extra work
because visionOS shifts the tracking origin directly, whereas a host recenter
places a temporary play-space frame beneath the user in tracking space. Inside
Room Setup, holding the Digital Crown has no effect on room positions because
rooms are attached to world anchors rather than the tracking origin.

### Room Setup

Room Setup opens an immersive space paired with a compact floating toolbar
(`Basic/Advanced`, `Add Room`, `Remove Room` when standing in a room, and
`Done`). Each room renders a center post two-thirds of the headset's height, a
forward-pointing flag at the top of the post, a floor grid of three concentric
rings spaced 1 m apart with six radial spokes, and its boundary polygon. Users
interact using either hand pinches (gaze-targeted from a distance or direct
touch) or VR controllers (aimed with the trigger or held directly against an
object):

- Dragging the post or flag moves the room center or rotates its forward
  direction. When grabbed from beyond 35 cm, movement scales proportionally with
  distance up to 8x so you can adjust a room from across the space.
- Holding a hand or controller below the active room's floor for 0.15 s pushes
  the floor down to that height. Pressing "Reset Floor Height" next to the post
  raises the floor halfway to the headset so you can push it back down. New
  rooms initialize their floor height from ARKit horizontal plane detection
  beneath the headset.
- In Basic mode, painting a stroke on the floor creates a boundary once the
  stroke closes a loop (crossing itself or coming within one brush width of
  itself while enclosing at least 0.2 m²). Once a boundary exists, painting a
  stroke that exits and re-enters the boundary expands the polygon to include
  the newly enclosed area; stroke endpoints within 10 cm outside the boundary
  snap across it automatically. Resulting polygons are simplified with a 2 cm
  tolerance and trimmed of self-intersections.
- In Advanced mode, pinching the floor places polygon corners one by one until
  you select the first corner again to close the loop. Existing corners can be
  dragged at any time, and holding a pinch on an edge for 0.3 s inserts a new
  corner. Basic and Advanced modes edit the same underlying polygon.

Controllers aim along their aim pose. For hand pinches, visionOS only provides
an eye-gaze ray at the start of an indirect pinch, so floor strokes begin where
you are looking and then move horizontally at 4x your hand displacement. Hand
rotation is ignored because steering with wrist angle or fingertip direction
proved too jittery.

The active room (the room you are standing in, or otherwise the closest room) is
highlighted with a yellow flag and green boundary, while inactive rooms are
drawn in gray.

### ARKit anchor coordinate drift

On visionOS, ARKit's reported `WorldAnchor` transforms do not stay aligned with
the tracking origin used for `queryDeviceAnchor` head poses: rooms can shift
whenever an immersive space opens or the Digital Crown recenters, and newly
created rooms can appear below the floor behind the user until a crown recenter.
To compensate, `RoomAnchors` places a temporary marker `WorldAnchor` at the
current head position, where its true tracking-space transform is known. When
polling `allAnchors`, `RoomAnchors` computes the correction transform from the
marker's reported pose to its true pose and applies that correction to every
room anchor in the same snapshot.

`RoomAnchors` places a fresh marker whenever the tracking origin may have
changed (when tracking starts in an immersive space, when the head position
jumps by more than 0.5 m between samples, or on a recenter). Until the new
marker is reported back, rooms are hidden briefly in Room Setup and active
streaming sessions hold their previous play space. Because some origin shifts
happen without an obvious jump (for example, an initial floor-height offset on
the first stream after launch), `RoomAnchors` also refreshes the marker every
5 s while keeping the previous correction active until the new marker resolves.
If the origin moves while a marker is still being added, that marker is
discarded. Significant corrections are logged
(`rooms: anchor transforms offset from tracking origin by ...`).

All ARKit calls in `RoomAnchors` (anchor queries, marker placement, and anchor
deletion) run in independent tasks with a 3 s timeout so a hung ARKit call
cannot stall tracking (previously, a mid-stream crown recenter could cause a
room to disappear from both the stream and Room Setup until app restart if a
sequential ARKit call hung). Diagnostic logs report anchor state transitions
(`rooms: room <id> anchor is tracked / reported but not tracked / not reported`),
stalled marker measurements (`rooms: waiting N s for anchor marker ...`), and
timed-out ARKit calls.

Timeout recovery and host-initiated recentering (0x16, not yet seen on the wire)
have not been verified on hardware yet, and SteamVR currently renders the
boundary only while its Chaperone settings page is open.

## Networking quirks and minutiae

Apple platforms restrict UDP broadcast and multicast: on visionOS, iOS, and
iPadOS, sending to `255.255.255.255` or `ff02::1` fails with "No route to host"
unless the app holds Apple's multicast entitlement. As a workaround, the client
derives the local subnet from the network interface's IP address and netmask and
sends unicast discovery probes to each host address, which Steam hosts answer
normally. The client refuses to sweep subnets wider than `/22` (1022 usable
addresses) rather than silently scanning a partial range, requiring explicit IP
addresses instead.

Rather than branching discovery logic per platform, the client uses the same
approach everywhere:

- sweep the local subnet with unicast probes (hosts answer unicast probes from
  any source port)
- directly probe previously paired hosts at their last known IP addresses
- accept manually entered IP addresses for subnets wider than `/22`, routed
  networks, or firewalls that drop discovery traffic

Networking prefers wired Ethernet over Wi-Fi when available. On visionOS, wired
Ethernet is available via a USB-C dongle attached to the Developer Strap;
interface detection on other platforms is handled per platform (driving a USB
Wi-Fi adapter from userspace may also be worth exploring).

On Apple platforms, the OS displays a local-network permission prompt on first
network use, and early UDP packets are dropped until the user grants access.
(TODO: surface a hint in the UI if discovery receives no responses.)

## Configuration storage

Settings and pairing secrets are stored in an `OpenVRLink` directory inside the
platform's per-user application data location (see
`VRLinkCore/DataDirectory.swift`). On Linux and Android this follows
`XDG_DATA_HOME` rather than splitting files across `XDG_CONFIG_HOME`:

| platform | folder |
|---|---|
| Linux, Android | `$XDG_DATA_HOME/OpenVRLink`, defaulting to `~/.local/share/OpenVRLink` |
| Windows | `%LOCALAPPDATA%\OpenVRLink` (`AppData\Local`) |
| macOS | `~/Library/Application Support/OpenVRLink` |
| iOS, visionOS | `OpenVRLink` inside the app's Documents folder |

This directory holds `settings.json` along with all saved host pairing secrets.
(TODO: consider pruning stale pairing keys.)

`Sources/VRLinkCore/Settings.swift` reads and writes `settings.json`. The schema
is backward- and forward-compatible and shared across platforms, so individual
fields may only apply to specific platforms.

## Experiments

Experimental features live in their own settings tab, default to off, and may
change or break between builds.

### Camera-based face and eye tracking

Platforms without dedicated eye- or face-tracking APIs can estimate both from a
camera feed of the user's face. On visionOS, the "front camera" feed delivers
the system-rendered Spatial Persona, whose facial expressions and eye movements
track the user.

| step | location |
|---|---|
| camera capture and Apple Vision face-landmark detection | `VRLinkAppleFace/FaceCamera.swift` (also runs against a Mac webcam) |
| mapping landmarks to 70 `XR_FB_face_tracking2` weights and pupil positions | core, `FaceFromLandmarks.swift` |
| mapping pupil positions to a gaze ray | core, `GazeCalibration.swift` |
| combining camera capture, settings, and calibration on visionOS | `Sources/VRLinkVisionExperiments/PersonaTracking.swift` |
| RealityKit gaze calibration space | `Sources/VRLinkVisionExperiments/GazeCalibrationSpace.swift` |
| RealityKit stream renderer that anchors the Persona camera to the head | `Sources/VRLinkVisionExperiments/RealityKitDisplay.swift` |

visionOS renders the Spatial Persona from the viewpoint of a SwiftUI view tagged
with `cameraAnchor`. Because a Metal `CompositorLayer` cannot host SwiftUI
views, the standard compositor renderer leaves the Persona camera fixed at the
2D app window. However, a RealityKit immersive space with no open 2D windows can
attach the `cameraAnchor` to a head-tracked entity, and toggling that entity's
enabled state prompts visionOS to update the Persona camera pose rapidly.

### RealityKit stream renderer

`Sources/VRLinkVisionExperiments/RealityKitDisplay.swift`, modeled after ALVR's
RealityKit renderer:

- The standard quad renderer flattens each decoded frame into a single
  top-bottom stereo texture (left eye in the lower half, right eye in the upper
  half), compositing the foveal tile over the base tile from the host's exact
  rendered eye pose so this pass only resamples. Each axis uses 1.6 texture
  pixels per source tile pixel (clamped to 3072) to retain foveal detail.
- Each eye views a world-space plane spanning the host's frustum at 80 m out for
  the left eye and 70 m out for the right eye (offset to prevent depth
  fighting). Using ALVR's `SBSMaterial.usda` (`_L` and `_R` variants), each
  plane displays its half of the texture to its matching eye and stays
  invisible to the other eye. RealityKit then reprojects those world-space
  planes from the live eye poses at display time, matching the Metal compositor
  path.
- Three texture-and-plane pairs are cycled in a ring with only the newest pair
  enabled so texture contents and plane transforms update together in the same
  RealityKit frame.
- Because RealityKit does not report display geometry, this renderer reuses the
  `MeasuredDisplay` measurements captured before the first connection (see
  [Session lifecycle](#session-lifecycle)).
- Because RealityKit does not expose exact presentation timestamps, a display
  link tracks refresh times and `VsyncPrediction` (ALVR's method) advances by a
  whole number of refresh intervals sufficient to cover RealityKit's ~14 ms
  running-average render duration. That predicted display time is reported to
  the session and used as the target timestamp for head and hand poses.

This path adds a second full-screen render pass and does not yet support display
foveation or rate-map gaze. Gaze calibration also runs in a RealityKit space so
the Persona camera views the pupils from the same head-relative position during
calibration and streaming; it closes the app's 2D window while running (since
any open window claims the Persona camera anchor), renders instructions beneath
the target dots, and reopens the window afterward.

**Gaze estimation.** After leveling face roll, the landmark estimator computes
four features per eye:

- horizontal pupil position between the eye corners (`across`, `-0.5 ... 0.5`)
- vertical pupil offset relative to the center of the eye outline (`down`, in
  eye widths)
- vertical pupil offset relative to the line through the two eye corners
  (`belowCorners`)
- eyelid aperture (`open`)

`belowCorners` and `open` compensate for eyelid coupling: because the upper and
lower eyelids move vertically with the pupil, `down` alone changes very little
during upward or downward gaze (which previously caused vertical gaze to stick
on the headset), whereas the eye corners stay fixed and the eyelids lower on
downward gaze. Features are averaged across both eyes, and calibration fits a
quadratic model mapping them to horizontal and vertical gaze tangents in head
space:

```
    across = k . [1, a, d, a*a, a*d, d*d, c, o]        up = likewise, own k
```

Calibration fits `k` via least squares from `(features, targetDirection)` sample
pairs.

Ground-truth gaze direction comes from the single visionOS interaction that
reveals where the user is looking: a distant pinch delivers a ray from the eyes
to the gazed target. The calibration space displays 19 head-locked dots 1.5 m
ahead (forcing eye rotation rather than head rotation); as the user looks at
each dot and pinches, the pinch ray—transformed into head space—is paired with
the eye features averaged over the preceding 0.4 s. Quadratic terms receive
mild ridge regularization and are omitted entirely when fewer than 10 samples
are available. Both the fitted coefficients and residual sample error are stored
in `settings.json`. At runtime, the estimated gaze vector is scaled to a fixed
1.5 m distance and smoothed. Gaze freezes only when both eyes are completely
closed, since treating partially lowered eyelids during downward gaze as blinks
previously froze vertical tracking. Without a saved calibration, the RealityKit
renderer sends no gaze data.

**Continuous calibration** (setting `continuousGazeCalibration`, off by default;
implemented in `GazeCalibration.tuned` and wired in `PersonaTracking.learn`).
Because headset fit shifts during and between sessions, enabling this mode
records each distant pinch made while streaming as an additional calibration
sample—pairing the head-space pinch ray with eye features averaged over the
preceding 0.4 s. Up to 60 samples are retained, and the fit is recomputed on
each new sample:

- Any sample more than 0.35 in tangent space (~19 degrees) from the current
  model's prediction is discarded as an outlier, since users do not hold their
  eyes stationary during normal pinches; headset shifts larger than that require
  re-running manual calibration.
- Once 60 samples are stored, a new sample replaces the existing sample with the
  nearest gaze direction rather than evicting the oldest sample, preserving edge
  samples when pinches cluster near the center of the view.
- Samples decay exponentially by a weight factor of 0.97 per step so recent
  observations carry greater weight.

Updated coefficients take effect immediately and are persisted to
`settings.json` only when the stream ends rather than on every pinch (writing
settings mid-stream triggers a SwiftUI view update that can displace the Persona
camera anchor). Calibrations saved before sample history was added cannot be
tuned incrementally and must be re-run once.

For vergence and focal distance, only the ray direction is used and features are
averaged across both eyes, so inward vergence on near targets should cancel out
(**inferred**; untested on the headset).

**Face calibration.** Face calibration (`FaceCalibration.swift`,
`Sources/VRLinkVisionExperiments/FaceCalibrationSpace.swift`) replaces default
author-tuned thresholds with per-user measurements. A panel displays the user's
Persona and prompts for nine expressions in sequence (rest, jaw open, smile,
frown, pucker, brows up, brows down, eyes closed, and eyes wide), counting down
before sampling each expression for slightly over a second. Ten normalized
landmark distances relative to face size are recorded (`FaceMeasures`: mouth gap
and width, left/right mouth corner drop, left/right brow lift, and left/right
eye openness). Each outgoing blendshape weight (`0` to `1`) interpolates from
the resting baseline to that expression's peak calibration measurement;
expressions without a dedicated calibration pose remain `0`. When calibrated
gaze is available, it drives the eight `eyesLook` weights. Weights are smoothed
with a 50 ms time constant.

## Dependencies

- **Crypto**: Uses operating-system frameworks on Apple platforms (CryptoKit,
  CommonCrypto, Security) so Apple builds carry no bundled cryptography library,
  and **swift-crypto** on Linux, Windows, and Android (excluded from Apple
  builds). Platform selection uses `#if` in a single core file (`Primitives`),
  the sole exception to injected backends, with shared known-answer tests
  verifying both paths. Pairing uses X25519, SHA-256, AES-CBC, single-block
  AES-ECB (for the encrypted IV), and RSA-OAEP with SHA-1
  (`_RSA.Encryption.Padding.PKCS1_OAEP`), all included in swift-crypto 3.x.
- **Dear ImGui** (MIT, vendored in `client/Sources/CImGui` at v1.91.9b): Draws
  the in-headset panel for OpenXR targets. Only the core library is included,
  with no platform or renderer backends, and the visionOS app does not link it.
- **Khronos OpenXR loader** (Apache 2.0): Downloaded from Maven Central by
  `client/android/build.sh` and bundled into the Android APK. Other platforms do
  not use it.
- **Protobuf**: Serialized by hand (`VRLinkCore/Protobuf.swift`) rather than
  adding a protobuf dependency, since only four broadcast message flows are
  needed.

## Remaining work

1. **visionOS**: finish remaining missing features.
2. **Windows helper**: install PSVR2 assets and optionally patch
   `driver_vrlink` for additional features (such as improved transport
   encoding).
3. **Android**: profile Wi-Fi streaming performance on Galaxy XR, verify Vulkan
   chroma keying, stereo depth estimation, controller grip offsets, and
   wired-network socket binding on hardware, and test Quest, Pico, and Lynx to
   finalize per-headset quirks and launch modes.
4. **Windows**: pair `VRLinkOpenXR` with a Vulkan or Direct3D graphics backend,
   a platform video decoder, and audio output (primarily as a desktop debugging
   target rather than an end-user build).

## Open questions

- Which decoder API to target on Windows (vendor SDKs, Media Foundation, or
  Vulkan Video), and how to import its output surfaces into Vulkan without extra
  copies.
- Whether the host requires exact client display timestamps or only consistent
  frame intervals (see the delivered-versus-agreed frame rate discussion in
  `docs/svl-values/startup-exchange.md`).
- Color pipeline handling: the stream signals BT.2020 primaries and gamma 2.2,
  while `vrlink` configures its decoder output as linear.
- How to report controller identity on platforms whose controllers differ from
  the Quest Touch profile described by `vrlink`.
