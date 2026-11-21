# Local Voice Design Input — macOS Correctness, Privacy, and Test Design (Neon)

**Target baseline:** Apple Silicon (`arm64`), English, macOS 26+ (checked at runtime via API availability, never version-only assumptions), signed + notarized Hardened Runtime Developer ID app (**non-sandboxed**; App Sandbox is incompatible with active `CGEventTap`, Accessibility paste, and Core Audio HAL process taps). Zero third-party SwiftPM dependencies in the core macOS layer; Swift owns UI, capture, scheduling, storage, text rules, and permissions. Inference runs privately in-process (Parakeet TDT + real local diarizer such as Sortformer 4spk or pyannote pipeline; never `You`/`Them`-only labels, never SpeechAnalyzer as a Parakeet substitute), preferring a first-party Swift + Core ML adapter behind a narrow protocol with trimmed static `transcribe.cpp`+`ggml` as the explicit fallback.

---

## 1. Global Hotkey & Input State Machine

### Mechanism Choice: Active `CGEventTap` (`.defaultTap`)

| Mechanism | Modifier-only triggers (e.g., Right ⌥ / Fn) | Swallows Space (mute) & Esc (cancel) | Permission required | Verdict |
| --- | --- | --- | --- | --- |
| **`CGEventTap` (`.defaultTap`)** | Yes (`.flagsChanged`) | **Yes** (`return nil`) | Accessibility (`AXIsProcessTrusted`) | **Choose** |
| `CGEventTap` (`.listenOnly`) / `NSEvent.addGlobalMonitorForEvents` | Yes | **No** (observe-only) | Input Monitoring | Reject |
| Carbon `RegisterEventHotKey` | **No** (requires non-modifier keycode) | Only registered chords; cannot swallow bare Space selectively | None | Reject |

Guarded paste already requires Accessibility (`AXUIElement` + `CGEvent.post`). Unifying input interception under a single `CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, ...)` avoids split permission UX and makes Hold-Space-to-mute and `Escape` cancellation atomic.

### Event Tap Engineering Rules
- **Dedicated `CFRunLoop` thread:** Never attach the tap source to the main run loop; any SwiftUI layout stall would trigger `.tapDisabledByTimeout` and drop keystrokes system-wide.
- **Zero work in callback:** The C callback reads a single lock-free atomic snapshot (`Synchronization.Atomic<UInt64>` bit-packed mode + trigger config), decides `pass` vs `swallow` in O(1), enqueues a value-type `InputEvent(kind, keyCode, flags, hostTime)` onto a pre-allocated ring/channel, and returns immediately.
- **Memory & recovery invariants:**
  - Always return `Unmanaged.passUnretained(event)` when passing through (returning `passRetained` leaks every system keystroke). Return `nil` strictly when swallowing.
  - On `type == .tapDisabledByTimeout || type == .tapDisabledByUserInput`: immediately call `CGEvent.tapEnable(tap: tapPort, enable: true)`, force-close any open mute interval, and increment a local diagnostic counter.
  - Ignore our own synthesized paste events by checking `event.getIntegerValueField(.eventSourceUserData) == kLocalVoiceSyntheticEventTag`.
- **Permissions & revocation:** Preflight with `AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt: false])`. Poll trust on `NSWorkspace.didActivateApplicationNotification` and a slow 2s timer while onboarding. If Accessibility is denied or revoked mid-session, tear down the Mach port (`CFMachPortInvalidate`) so a broken tap can never wedge input, surface an explicit status banner, and keep manual menu-bar Start/Stop + Copy Last usable. (Verify on a clean macOS 26 VM whether `.defaultTap` also prompts Input Monitoring; document the observed TCC rows.)

### Gesture Semantics & State Machine
States: `idle`, `arming(jobID, pressHostTime)`, `pushToTalk(jobID)`, `handsFree(jobID)`, `handsFreeMuted(jobID, muteStartHostTime)`, `finalizing(jobID)`.

1. **Push-to-talk (PTT) & Hands-Free Toggle:**
   - Trigger `down` in `idle` captures `TargetIdentity` (Section 5), stamps `pressHostTime = mach_absolute_time()`, opens pre-roll slicing, and enters `arming`.
   - Held `>= holdThreshold` (250 ms) → `pushToTalk`; trigger `up` ends capture (`stopHostTime + releaseTail`) and transitions to `finalizing(jobID)`.
   - Released `< holdThreshold`: if tap-to-toggle is enabled (default), enters `handsFree(jobID)`; pressing the trigger again ends capture → `finalizing(jobID)`. In PTT-only mode, releases `< 120 ms` are discarded as accidental blips without touching ASR or clipboard. (Also support a separate explicit Hands-Free toggle shortcut for users who dislike dual-purpose keys.)
   - **Rapid repeat:** Pressing trigger while `finalizing(prevJobID)` starts a fresh `jobID` immediately; the inference scheduler serializes execution and fences delivery by `jobID`.
2. **Cancel (`Escape`, keyCode `53`):**
   - Active in `arming`, `pushToTalk`, `handsFree`, `handsFreeMuted`, and `finalizing`. Swallows `Escape` (`return nil`), marks `jobID` cancelled, closes any open mute range, stops capture/discards dictation buffer (never retained), cancels in-flight ASR/cleanup, and returns to `idle`. Cancelled jobs **never** paste.
3. **Hold-Space-to-Mute (Hands-Free Only):**
   - Active **strictly** when `state` is `handsFree` or `handsFreeMuted`, **no** modifiers are held (`Command`, `Control`, `Option`, `Shift` all clear), and `!IsSecureEventInputEnabled()`.
   - On `Space` (keyCode `49`) `keyDown`: swallow (`return nil`) including repeats (`keyboardEventAutorepeat == 1`). On initial down only, stamp `muteStartHostTime = mach_absolute_time()` and transition `handsFree → handsFreeMuted`.
   - On `Space` `keyUp`: swallow (`return nil`), emit closed half-open interval `[muteStartHostTime, mach_absolute_time())`, and return to `handsFree`.
   - **Stuck-mute prevention:** Any exit from `handsFreeMuted` (trigger stop, `Escape` cancel, tap timeout/disable, app sleep) force-closes the open interval at the exit `hostTime` so mute never leaks into the next session.

---

## 2. Non-Activating `NSPanel` HUD

The recording/status pill must never steal key focus, main window status, or Space context from the user's target app:
- Subclass `NSPanel` with `styleMask: [.borderless, .nonactivatingPanel]`, `isFloatingPanel = true`, `level = .statusBar`, `hidesOnDeactivate = false`, `isOpaque = false`, `backgroundColor = .clear`, `hasShadow = true`.
- Set `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]`.
- Override `canBecomeKey` → `false` and `canBecomeMain` → `false`. Present strictly with `orderFrontRegardless()` — never `makeKeyAndOrderFront` or `NSApp.activate()`.
- Host SwiftUI content in `NSHostingView`. Keep `ignoresMouseEvents = true` during recording/processing so accidental clicks pass through; flip `ignoresMouseEvents = false` only during an interactive recovery toast ("Copy" / "Paste Last" / "Dismiss"), whose buttons fire actions without activating the app.
- Drive the live audio meter by polling a single `Atomic<UInt32>` (Float32 RMS bit-pattern) on a 30 Hz UI timer — never push callbacks from the audio thread. Anchor to the bottom-center `visibleFrame` of the screen containing the focused window (falling back to cursor screen).

---

## 3. Audio Capture, Real-Time Safety, Resampling, and Mute Masking

### `AVAudioEngine` Lifecycle & Monotonic Host-Time Clock
- `AudioCaptureController` runs on a dedicated non-UI serial queue, decoupled from SwiftUI and inference.
- Timestamp every buffer using `AVAudioTime.hostTime` (kernel `mach_absolute_time()`). Cache `mach_timebase_info` once at startup and compute relative seconds from session `t0HostTime` via `Double(hostTime - t0HostTime) * Double(numer) / (Double(denom) * 1e9)` (avoiding `UInt64` overflow). Wall-clock `Date()` is stored only as display metadata, never for alignment, mute slicing, or ASR timings.
- Observe `AVAudioEngineConfigurationChange` and `kAudioHardwarePropertyDefaultInputDevice`. On device switch (e.g., AirPods jumping 48 kHz ↔ 16 kHz HFP/SCO), rebuild the input format converter cleanly and record a timeline discontinuity marker `(gapStartHostTime, gapEndHostTime)` rather than silently stretching timestamps.

### Real-Time-Safe Audio Callback (Zero Allocation, Lock-Free)
Inside `inputNode.installTap(...)` (and Core Audio HAL I/O proc for system audio):
- **Forbidden:** heap allocations, Swift class instantiation / ARC retain-release of non-immortal objects, mutexes (`NSLock`, `os_unfair_lock`), Objective-C messaging, disk I/O, `DispatchQueue.async`, Swift `Task {}`.
- **Implementation:** Pre-allocate a fixed-capacity **lock-free SPSC ring buffer** backed by `UnsafeMutablePointer<Float>` plus a companion fixed-capacity metadata ring `(hostTime: UInt64, frameCount: UInt32, sampleRate: Double, channelCount: UInt16, flags: UInt16)`, synchronized via Swift 6 stdlib `Synchronization.Atomic<Int>` (`.acquiring` / `.releasing`) — zero third-party packages.
- On overflow, drop the newest block (or advance read index in rolling pre-roll mode) and increment `droppedFrames: Atomic<UInt64>` — never block.
- Update `rmsBits: Atomic<UInt32>` lock-free and wake the consumer thread via a pre-created `DispatchSourceUserDataOr.add(data: 1)` (wait-free, zero allocation).

### Off-RT Consumer: Pre-Roll, Resampling (`AVAudioConverter`), and Upstream Mute Masking
A dedicated `.userInitiated` consumer thread drains the SPSC ring and owns all format conversion and fan-out:
1. **Pre-roll & release tail:** Retain a rolling 400 ms pre-roll ring while armed and capture 200 ms after PTT release; clip boundaries are sliced strictly in monotonic `hostTime` (`[pressHostTime - preRoll, releaseHostTime + releaseTail]`).
2. **Resampling to 16 kHz Mono Float32:** Use `AVAudioConverter` from device native format to canonical `AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)` with `sampleRateConverterQuality = AVAudioQuality.high.rawValue`. For multi-channel USB interfaces (e.g., XLR mic wired only to channel 1 of a 2-ch interface), downmix explicitly via configurable input channel or energy-safe mono sum rather than dropping channel 2 or halving SNR blindly. Account for `primeInfo` delay in sample-to-host-time mapping, and flush with `.endOfStream` on stop.
3. **Mute Ranges Applied Upstream of EVERY Consumer (Hard Privacy Invariant):**
   - Mute ranges are half-open host-time intervals `[muteStartHostTime, muteEndHostTime)` mapped onto 16 kHz output sample indices `[s0, s1)`.
   - Overwrite `[s0, s1)` in-place with exact bitwise `0.0f` (with a 4 ms cosine fade strictly inside the *adjacent unmuted* 64 samples to avoid click transients), and zero the drained raw ring slots after copying.
   - **Fan-out rule:** Live preview/streaming ASR, final batch ASR buffer, optional dictation clip retention, and meeting track writers **only** ever read post-mute 16 kHz buffers (and skip all-muted chunks for ASR). Muted speech therefore never reaches any model, RAM history, or disk file — not merely hidden in UI.

---

## 4. System Audio Capture for Meetings

### Choice: Core Audio Process Taps (`AudioHardwareCreateProcessTap`), NOT `ScreenCaptureKit`

| Dimension | Core Audio Process Taps (macOS 14.2+) | `ScreenCaptureKit` (`SCStream`) |
| --- | --- | --- |
| `Info.plist` key | `NSAudioCaptureUsageDescription` | `NSScreenCaptureUsageDescription` |
| macOS TCC bucket | **System Audio Recording Only** | **Screen & System Audio Recording** |
| Sequoia/macOS 26 UX | Standard audio-only consent; no screen indicator pill | Monthly *"bypass private window picker"* nag + screen-recording indicator |
| Video/pipeline overhead | None; raw HAL PCM on `mach_absolute_time()` | Dummy video plumbing + SCK audio gating quirks |
| Self-playback exclusion | Native `CATapDescription(stereoGlobalTapButExcludeProcesses:)` | Requires app exclusion filter |

- **Setup:** Translate our own PID via `kAudioHardwarePropertyTranslatePIDToProcessObject`, build `CATapDescription(stereoGlobalTapButExcludeProcesses: [selfProcObj])` with `isPrivate = true`, `isExclusive = true`, `muteBehavior = .unmuted`, call `AudioHardwareCreateProcessTap`, wrap `kAudioSubTapUIDKey` inside a private `AudioHardwareCreateAggregateDevice` (`kAudioAggregateDeviceIsPrivateKey = true`, `kAudioAggregateDeviceTapListKey`), and attach `AudioDeviceCreateIOProcIDWithBlock` pushing into a second lock-free SPSC ring.
- **Shared timeline:** Both `AVAudioEngine` (mic) and the HAL tap I/O proc (system audio) emit `mach_absolute_time()` host timestamps; both resample independently to 16 kHz mono and write independent track files (`raw/mic.caf`, `raw/sys.caf`) anchored to a single `meetingT0HostTime`.
- **Permission & teardown handling:** Apple exposes no public preflight API for System Audio Recording Only; **do not call private TCC APIs**. Attempt tap creation on explicit meeting start (or onboarding test button), inspect `OSStatus` (`kAudioHardwareIllegalOperationError` / failure) and provide a deep link to System Settings (`x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture`) while offering immediate **mic-only** recording fallback. Always destroy IOProc, aggregate device, and process tap in `defer`, `deinit`, and `applicationWillTerminate` so private HAL devices never orphan.

---

## 5. Guarded Paste & Delivery Safety

1. **Target Capture at Start:** When capture transitions out of `idle`, snapshot `TargetIdentity(pid, bundleIdentifier, appName, windowNumber)` from `NSWorkspace.shared.frontmostApplication` and query the focused `AXUIElement` snapshot.
2. **Pre-Paste Verification Gates (fail-closed → Safe Recovery HUD, never force-focus or paste blind):**
   - **Job Fence:** `jobID == activeJobID && !job.isCancelled`. Cancelled work terminates silently.
   - **Secure Input (2-layer block):** Check `Carbon.IsSecureEventInputEnabled() == true` **and** focused `AXUIElement` `kAXSubroleAttribute == "AXSecureTextField"` (or role `"AXSecureTextField"`). If either triggers, **refuse paste AND do not touch the system clipboard**; show recovery toast with explicit manual Copy button only.
   - **Focus Integrity:** Re-read `NSWorkspace.shared.frontmostApplication?.processIdentifier`. If `currentPID != target.pid`, **refuse auto-paste** (never steal focus back and never type into an unrelated app). Show recovery toast ("App changed — Paste Last or Copy").
   - **AX Element Validity:** Query `AXUIElementCreateApplication(target.pid)` → `kAXFocusedUIElementAttribute`. Hard-block disabled elements (`kAXEnabledAttribute == false`) and clearly non-editable controls (`AXButton`, `AXMenuItem`, `AXCheckBox`, `AXSlider`, `AXSecureTextField`). Allow editable text roles (`AXTextField`, `AXTextArea`, `AXComboBox`, `AXWebArea`, settable `kAXValueAttribute`/`kAXSelectedTextAttribute`), plus opaque Electron/Terminal/Canvas trees (`AXGroup`/`AXWindow` or `kAXErrorNoValue`) **only** when `pid == target.pid`, `!IsSecureEventInputEnabled()`, and Accessibility trust is intact.
3. **Clipboard `changeCount` Ownership Handshake & Conditional Restore:**
   - Read existing `NSPasteboard.general.pasteboardItems` and snapshot all concrete `(type, Data)` payloads up to a **25 MB** memory ceiling (skip materializing promised/file-promise/oversized items and mark `canRestore = false` so we never OOM or hang Finder).
   - Call `let ourCount = pasteboard.prepareForNewContents(with: .currentHostOnly)` — `.currentHostOnly` blocks Universal Clipboard / Handoff sync to nearby iPhones/iPads.
   - Write one `NSPasteboardItem` carrying: `.string` (final text), `org.nspasteboard.TransientType` (empty `Data()`), and `org.nspasteboard.AutoGeneratedType` (empty `Data()`) so clipboard managers (Maccy/Raycast/Alfred) ignore the transient swap.
   - Synthesize `Cmd+V` using `CGEventSource(stateID: .privateState)` (prevents inheriting held physical modifiers from the hotkey), resolving the `'v'` virtual keycode for the active keyboard layout via `TISCopyCurrentKeyboardLayoutInputSource` + `UCKeyTranslate` (fallback `kVK_ANSI_V = 0x09` — prevents breaking Dvorak/Colemak), setting `flags = .maskCommand` exclusively, tagging `.eventSourceUserData = kLocalVoiceSyntheticEventTag`, and posting `keyDown` + `keyUp` to `.cgAnnotatedSessionEventTap`.
   - **Never synthesize Return/Enter** under any circumstance. Strip or preserve newlines only per text rules, never as an auto-submit keypress.
   - Wait a configurable settle delay (default 180 ms, tunable up to 350 ms for slow Electron apps). Re-read `pasteboard.changeCount`. **Only if** `pasteboard.changeCount == ourCount && canRestore`, restore the snapshotted items with `.currentHostOnly`. If `changeCount` changed (user or another app copied mid-delivery), **abort restore immediately**.
4. **Recovery (`Paste Last` / `Copy Last`):** Persist the latest `LastDictationRecord(id, rawText, cleanedText, createdAt)` in memory (and history if enabled). `Paste Last` re-runs the secure-input + AX gates against the *current* frontmost app; `Copy Last` writes cleanly without `TransientType`.

---

## 6. Optional Apple Intelligence (`FoundationModels`) Cleanup & Fallback

- **Deterministic-first pipeline:** Always apply deterministic Swift text rules first (empty/silence gate, whitespace normalization, editable local dictionary replacements with word-boundary matching) producing `deterministicText`. Dictation never depends on `FoundationModels`.
- **Availability gating:** Check `userSettings.enableAppleIntelligenceCleanup` AND `SystemLanguageModel.default.availability` on every call — never rely solely on `#available(macOS 26, *)`. Map `.unavailable(.appleIntelligenceNotEnabled)`, `.unavailable(.deviceNotEligible)`, and `.unavailable(.modelNotReady)` to clear Settings status badges without impairing dictation.
- **Privacy & session isolation:** Instantiate a fresh stateless `LanguageModelSession(model: SystemLanguageModel(useCase: .general), instructions: cleanupSystemPrompt)` per request. Pass **only** `deterministicText` (zero screen context, zero AX text, zero clipboard, zero tools, zero remote fallback).
- **Input bounds & timeout:** Respect the ~4,096-token shared context window: bypass cleanup if `deterministicText.count < 12` (or single token); cap single-pass dictation input at **1,200 characters** (~300 tokens; chunk on sentence boundaries for longer dictations/meetings). Set `GenerationOptions(sampling: .greedy, maximumResponseTokens: min(estimatedTokens * 3 / 2 + 32, 600))`. Race `session.respond(to:options:)` against a hard **3.0 s** dictation timeout (cancelled immediately on job cancel). Catch all `LanguageModelSession.GenerationError` cases (`.exceededContextWindowSize`, `.guardrailViolation`, `.refusal`, `.rateLimited`, `.concurrentRequests`).
- **Output validation (fail-closed to `deterministicText`):** Reject candidate output and retain `deterministicText` if ANY check fails:
  1. Empty or whitespace-only.
  2. Character length ratio outside `[0.55, 1.45]` (with `+24` char floor for short phrases).
  3. Starts with chatty/refusal preamble (`"Sure"`, `"Here is"`, `"I cannot"`, `"I'm sorry"`, `"As an AI"`) absent from input.
  4. Normalized content-word overlap `< 0.60` with `deterministicText`.
  5. **Numeric/identifier hallucination guard:** Any digit sequence, URL, or email token present in output that did not appear in `deterministicText`.
  6. Unsolicited markdown code fences or outer quotation marks absent from input.
- Log only non-sensitive reason codes (`cleanup_ok`, `fallback_disabled`, `fallback_unavailable`, `fallback_timeout`, `fallback_validation_digits`, etc.).

---

## 7. Privacy, Zero-Network Proof, Logging, and Storage

### Proving No Network Usage (4-Layer Gate)
1. **Entitlements:** Omit `com.apple.security.network.client` and `com.apple.security.network.server`. Assert via `codesign -d --entitlements :- LocalVoice.app` in CI/release checks.
2. **Static source gate (CI fails on match in `Sources/`):** Reject `URLSession`, `NSURLConnection`, `NWConnection`, `NWListener`, `NWBrowser`, `CFHTTP`, `CFSocket`, `WebKit`, `Sparkle`, `Sentry`, `Telemetry`, and raw BSD socket calls (`connect(`, `bind(`, `listen(`).
3. **Binary linkage & symbol audit:** Inspect built `.app` executable and any vendored native static libraries (`otool -L`, `nm -u`): assert zero linkage to `Network.framework`, `WebKit`, `libcurl`, and zero unresolved BSD socket symbols (`_connect`, `_sendto`, `_bind`, `_listen`) in first-party `.o` or vendored C++ `.a` archives.
4. **Offline runtime proof:** Execute both warm and cold dictation + meeting pipelines on the isolated macOS runner with all network interfaces down (`ifconfig` / VM NIC disconnected); verify zero errors and `lsof -nP -i -a -p <pid>` returns empty.

### Unified Logging (`os.Logger`)
- Use `Logger(subsystem: "com.localvoice.app", category: ...)` exclusively.
- **Hard ban:** Never log transcript text, cleaned text, cleanup prompts, dictionary terms, clipboard contents, window titles, or audio samples — at any log level, even with `.private`.
- Mark operational identifiers (bundle IDs, audio device names, file paths) explicitly `privacy: .private`; log only numeric durations, state enum names, `jobID` UUID prefixes, `OSStatus`, and fallback codes as `.public`. Enforce via CI regex banning `print(`, `NSLog(`, `debugPrint(`, and unreviewed `.public` interpolations.

### Local Storage (`~/Library/Application Support/LocalVoice/`)
```text
~/Library/Application Support/LocalVoice/
├── config/       settings.v1.json, dictionary.v1.json
├── history/      dictation-index.v1.json, clips/<uuid>.caf (opt-in only; OFF by default)
├── meetings/<id>/
│   ├── manifest.v1.json          # schemaVersion, t0 metadata, track paths, capture gap intervals
│   ├── raw/mic.caf, raw/sys.caf  # append-safe CAF (>4 GB safe, crash-recoverable vs WAV RIFF)
│   ├── derived/transcript.v1.json # immutable model output (timed ASR + diarizer speakerIDs + model SHA)
│   └── edits/user-edits.v1.json  # user text overrides + speaker rename/merge keyed by stable IDs
└── models/       manifest.v1.json + provisioned weights (verified SHA-256; no auto-downloader)
```
- **Versioned atomic writes:** Every JSON file embeds `"schemaVersion": 1`. Write to `<file>.tmp.<uuid>`, flush to disk via `fcntl(fd, F_FULLFSYNC)`, atomically swap via `FileManager.replaceItemAt`, and `fsync` the parent directory. Never truncate-in-place.
- **Edit & crash isolation:** User edits live exclusively in `edits/user-edits.v1.json`. Reprocessing or cancelling a reprocess writes to a staged `derived/transcript.tmp` and never modifies `raw/*.caf` or `edits/user-edits.v1.json`.
- **Permissions & retention:** Enforce POSIX `0700` directories and `0600` files. Dictation audio retention defaults to `false`. Run bounded retention pruning on launch and post-session (configurable max days + max disk quota), plus one-click "Purge History" and per-meeting deletion that unlinks raw tracks immediately.

---

## 8. Test Design

### Epistemic Boundary: What Fakes Prove vs. What Fakes Do NOT Prove

| Fakes / Headless Unit Tests **PROVE** | Fakes **DO NOT PROVE** (Require Real Models / Real macOS Hardware) |
| --- | --- |
| State machine transitions, race/cancellation fencing, job-ID isolation | Real ASR accuracy (WER), silence hallucinations, or punctuation quality |
| Mute interval algebra & bitwise zeroing before every consumer | Real multi-speaker diarization separation (DER) or overlap recall |
| Lock-free SPSC correctness under TSan & `AVAudioConverter` math | Core ML / Metal ANE residency, peak unified memory, cold/warm latency |
| TDT decode step/duration invariants & diarizer-to-ASR alignment logic | Real macOS TCC prompts, denials, revocations, or Sequoia+ audio permissions |
| Clipboard `changeCount` handshake, secure-input gating, zero-Return rule | Actual `CGEventTap` swallowing under WindowServer & `IsSecureEventInputEnabled` |
| Crash-safe atomic storage, edit isolation, retention pruning, schema errors | Real target-app Cmd+V quirks (Electron, Terminal, Safari, Notes, Dvorak) |
| Cleanup validator rejection rules & deterministic fallback | Real `FoundationModels` latency, refusals, or memory contention with ASR |
| Static zero-network / zero-PII-logging invariants | Clean managed-VM offline behavior & Core Audio Bluetooth SCO switches |

### Tier 1: Headless Unit Tests (Run with Fakes, Zero Models, Zero TCC/GUI)
1. **`HotkeyStateMachineTests`:** PTT hold (`>=250ms`) vs quick-tap hands-free toggle; `<120ms` blip discard in PTT-only mode; rapid repeat creating distinct `jobID`s; `Escape` cancel from every active state swallowing `Escape` and preventing paste; Hold-Space-to-mute swallowing `keyDown` + autorepeats + `keyUp` **only** in `handsFree`/`handsFreeMuted` with zero modifiers and `!secureInput`; Space passes through in `idle`, `pushToTalk`, or with modifiers; forced mute-range closure on stop/cancel/tap-timeout; `.tapDisabledByTimeout` triggers re-enable; own magic-tag synthetic events ignored.
2. **`MuteRangeMathTests`:** Half-open `[start, end)` clamping, merging overlapping/adjacent intervals, open-ended interval closure at clip end; host-time-to-sample conversion across multiple `mach_timebase_info` ratios (`125/3`, `1/1`) without `UInt64` overflow; proves bitwise `0.0f` across muted indices in **both** inference input and retained audio sink; discontinuity gap timestamps preserved across simulated device switch.
3. **`AudioPipelineTests`:** Lock-free SPSC ring wrap-around, full-buffer drop counting, concurrent producer/consumer fuzzing under TSan; `AVAudioConverter` resampling of deterministic 1 kHz sine sweeps (48 kHz stereo, 44.1 kHz, 24 kHz → 16 kHz mono) verifying frame count within priming bounds, spectral peak at 1 kHz, channel-1-only 2-ch interface preservation, `.endOfStream` flush, and silence RMS gate rejection.
4. **`TDTDecoderTests`:** Synthetic `(tokenLogits, durationLogits)` matrices verifying: blank skips forward by predicted duration `d >= 1`; non-blank with `d = 0` emits multiple tokens at one frame bounded by `maxSymbolsPerStep` infinite-loop guard; non-blank with `d > 0` advances frame accurately; strictly monotonic timestamps (`start <= end <= next.start`); SentencePiece spacing/detokenization; all-blank silence yields empty string; NaN/shape mismatch returns typed error.
5. **`DiarizationAlignmentTests`:** Sortformer-style 4-speaker frame probability curves with hysteresis + min-turn smoothing aligned to timed ASR tokens: single speaker, clean turn handoff, short backchannel, multi-speaker simultaneous speech emitting explicit `.overlap` (and low-confidence emitting `.unknown` rather than guessing); dual-track merge (`mic` + diarized `sys`) onto one monotonic timeline; stable `speakerID`/`segmentID` preservation across rename/merge and capture gaps.
6. **`ClipboardDeliveryTests` (`FakePasteboard`, `FakeFocusInspector`, `FakeEventPoster`):** Happy path multi-UTI snapshot → `.currentHostOnly` + `TransientType` + `AutoGeneratedType` → private-source Cmd+V with magic tag → unchanged `changeCount` → exact restore; mid-delivery `changeCount` bump aborts restore; PID focus drift refuses paste without stealing focus; `IsSecureEventInputEnabled` or `AXSecureTextField` refuses paste AND leaves clipboard untouched; disabled/non-editable AX refuses paste; opaque Electron/Terminal AX passes only with matching PID + non-secure; late cancelled job dropped at `jobID` fence; zero Return/Enter keycodes ever emitted; `>25 MB` clipboard skips snapshot safely; Paste Last re-validates gates.
7. **`StorageAtomicityTests`:** Simulated write failure/crash mid-save preserves previous file cleanly and removes `.tmp`; unsupported `schemaVersion` returns typed error; meeting text edits and speaker rename/merge in `edits/user-edits.v1.json` survive reprocess and cancelled reprocess without touching `raw/*.caf`; retention pruning enforces age + byte quotas; `retainDictationAudio == false` writes zero `.caf` files; POSIX `0700`/`0600` verified.
8. **`CleanupValidatorTests` (`FakeLanguageModel`):** Dictionary word-boundary & case rules; `.unavailable` reasons and disabled toggle bypass model cleanly; timeout cancels task and returns `deterministicText`; validator rejects empty, `<55%` truncated, `>145%` bloated, refusal/chatty preambles, `<60%` word overlap, hallucinated digits/URLs/emails, and markdown fences; oversized input respects chunk/bound limits.
9. **`PrivacyAndManifestTests` + CI Static Checks:** Model manifest loader fails cleanly on missing file, wrong SHA-256, or wrong size; CI script asserts forbidden network/telemetry/logging patterns return zero hits.

### Tier 2: Gated Model Integration Tests (`LOCALVOICE_MODEL_DIR`)
Disabled by default for fast unit loops; enabled when `LOCALVOICE_MODEL_DIR` points to provisioned local weights (and required in release CI via `LOCALVOICE_REQUIRE_MODEL_TESTS=1`).
- **Licensed public audio fixtures (CC-BY-4.0, pinned SHA-256, provisioned externally — never private user recordings):**
  1. **LibriSpeech `test-clean` (CC-BY-4.0, OpenSLR SLR12):** 6–10 utterances spanning 2 s–30 s plus synthetic 3 s pure silence and 3 s broadband noise. Assert: WER below target ceiling (e.g., `< 8%` clean English), silence/noise yields empty transcript, token timestamps strictly monotonic within clip duration, warm & cold elapsed time and peak RSS recorded.
  2. **AMI Meeting Corpus (CC-BY-4.0, University of Edinburgh):** 90–120 s 3–4 speaker excerpt (e.g., `ES2002a` / `IS1009a`) using separated headset channels to build a realistic two-track fixture (Speaker A on `mic`, Speakers B/C/D mixed on `sys`) plus a synthetic **2.0 s mid-stream capture gap**. Assert: distinct individual speaker labels assigned on the mixed `sys` track (proving real diarization, not `You`/`Them`), timestamps remain monotonic and accurate across the 2.0 s gap, overlap segments flagged rather than silently dropped.
- **Failure-mode & offline checks:** Corrupted SHA-256 weight file and missing diarizer file produce typed actionable errors without crashing; full suite passes with network disabled.

### Tier 3: Manual Real-Device Checklist (1:1 Mapping to `docs/acceptance.md`)
All native builds, tests, and runs must execute on an **approved isolated Apple Silicon runner/VM** (never on an unapproved host without an explicit exception; record any gap honestly). Every release check logs: `commit SHA`, `Mac model + macOS build`, `model asset names + SHA-256`.

| `docs/acceptance.md` Area | Manual Real-Device Verification Steps | Required Pass Evidence |
| --- | --- | --- |
| **Package & model supply chain** | Inspect signed `.app`; run `codesign -dv --entitlements :-`, `otool -L`, `nm -u`; verify dependency/license notices; test launching with missing/corrupted/wrong model manifest. | Clean signature, zero network entitlements/libs, clear failure UI on bad weights, recorded model SHAs. |
| **Local speech** | Disable networking; cold-launch and warm-run LibriSpeech + silence fixtures through real Parakeet model; check `lsof -i`. | Accurate transcript, silence rejected, monotonic timings, zero sockets, recorded warm/cold latency + RSS. |
| **Dictation & output** | Test global PTT + hands-free in Notes, VS Code, Terminal, Safari: normal paste, `Escape` cancel, focus switch mid-finalize, rapid repeat, mid-paste clipboard copy, password field (`AXSecureTextField` / Terminal Secure Keyboard Entry), Paste Last recovery, and Hold-Space-to-mute (inspect exported/debug clip + transcript). | Text lands only in intended non-sensitive target; clipboard restored iff unowned; never presses Return; muted speech absent from both transcript AND retained audio file. |
| **Apple Intelligence** | Run dictation with Apple Intelligence (a) enabled & available, (b) explicitly disabled in app, (c) disabled in macOS Settings, (d) simulated timeout/bad-output fault injection. | Clean fallback to deterministic Swift text in (b)-(d); dictation unbroken; no remote calls. |
| **Meetings** | Record explicit 2+ speaker call (or played AMI fixture via speakers/app + mic) with deliberate Bluetooth/device switch or pause; verify post-call speaker labels on `sys` track; edit segment text, rename & merge speakers, play back per-segment audio, export, then trigger and cancel a reprocess. | Independent `mic.caf`/`sys.caf`, monotonic timestamps post-gap, distinct speaker IDs on mixed track, user edits survive reload and cancelled reprocess. |
| **Deployment boundary** | Fresh managed-style Apple Silicon Mac/VM, network disabled: test granting, denying, and revoking Mic, Accessibility, and System Audio Recording Only; verify `os.Logger` stream (`log show`) contains zero transcript/clipboard/audio text and no HTTP server port is listening. | Documented TCC matrix, clean degraded UX on every denial/revocation, zero PII in unified logs, zero open ports. |

---

## 9. Disagreements / Risks

1. **Non-sandboxed deployment is a hard trade-off:** Active `CGEventTap(.defaultTap)` + `AXUIElement` + `AudioHardwareCreateProcessTap` cannot ship in the Mac App Store sandbox. The architecture commits to Developer ID notarization / managed enterprise distribution; if MAS were ever required, Hold-Space-to-mute swallowing and universal paste would have to be redesigned away.
2. **Hold-Space-to-mute global Space capture risk:** Swallowing bare Space whenever hands-free is active prevents typing spaces in any other app while hands-free runs. If users forget hands-free is active, Space feels "broken." Mitigate with an unmistakable HUD indicator (`Hands-Free · Hold Space to Mute`), an explicit setting to disable/rebind mute, and an optional idle-silence auto-stop guard.
3. **AX tree opacity in Electron / Chromium / Terminal apps:** Strict AX editability checks will false-refuse VS Code, Slack, or custom terminals whose AX elements appear as `AXGroup` until `AXManualAccessibility` is set. Our compromise (hard-block `AXSecureTextField` + `IsSecureEventInputEnabled()` + disabled/button controls, require strict PID match) needs real-app validation across Notes, Safari, Chrome, VS Code, Slack, and Terminal/Ghostty.
4. **Core Audio Process Tap operational roughness:** There is no public authorization preflight API, and HAL aggregate devices can behave unexpectedly across sleep/wake and Bluetooth SCO sample-rate switches. Build an isolated real-hardware audio spike early before locking meeting capture assumptions.
5. **Core ML parity vs. `transcribe.cpp` contingency:** Preferring a first-party Swift + Core ML adapter keeps dependencies minimal, but Parakeet TDT stateful duration-step decoding and Sortformer streaming diarization have nontrivial mel-frontend and Core ML numerical parity risks. Treat Core ML vs. trimmed static `transcribe.cpp`+`ggml` as a benchmarked gate against the LibriSpeech + AMI fixtures behind one narrow Swift protocol, not a faith-based decision.
6. **Unified memory pressure (`FoundationModels` + ASR):** Running Apple Intelligence concurrently with resident Parakeet/Sortformer weights can spike unified memory on 16 GB Macs. Enforce strict serialized scheduling (finish ASR, then run bounded 3 s cleanup) and document measured peak RSS on real hardware before claiming smooth 16 GB support.
7. **Non-QWERTY keyboard layouts for `Cmd+V`:** Hardcoding `kVK_ANSI_V` pastes the wrong shortcut on Dvorak/Colemak. Resolving `'v'` dynamically via `TISCopyCurrentKeyboardLayoutInputSource` + `UCKeyTranslate` is small, zero-dependency Carbon/HIToolbox code and eliminates a classic macOS utility bug.
