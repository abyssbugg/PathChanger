# PathChanger Product Requirements

> **Status:** Owner-approved product contract under the authorized five-mode persistence implementation plan. This document defines required behavior and acceptance outcomes that are binding for all engineering decisions. It does not itself authorize privileged commands or physical-device mutation. The owner separately authorized execution of the implementation plan and all Git operations explicitly named by it; the plan’s reserved human gates remain binding.

## 1. Product objective and priority

PathChanger must be a reliable, integrated location-spoofing application, not merely a redesigned interface. The system must behave as one path:

**GUI → application state → pymobiledevice3 adapter → connection layer → iOS device → spoofed location**

Priorities, in order:

1. Reliability
2. Correct functionality
3. Truthful state synchronization
4. Connection stability and recovery
5. GUI consistency

The primary success condition is:

> After PathChanger successfully applies a spoofed location, the device remains at that location until the user explicitly changes or clears it, or until an external platform limitation makes continued spoofing impossible and the application reports that loss honestly.

## 2. Scope and terminology

### 2.1 Required user modes

The product has exactly five primary user modes:

1. Teleport
2. Jump Teleport, shown as **Jump** in the current GUI
3. Two-Spot Mode
4. Multi-Spot Mode
5. Joystick

The implementation may reuse shared technical engines. Jump may use discrete teleport operations, and Two-Spot/Multi-Spot may share route playback. Shared implementation does not reduce the requirement for separate behavior contracts and end-to-end tests for all five user modes.

### 2.2 Canonical dependency name

The Python dependency is `pymobiledevice3`. “PyMobile3” in informal discussion means `pymobiledevice3`; source, documentation, logs, and tests should use the canonical name.

### 2.4 Platform and Python runtime (owner decisions 2026-11-30)

- **v1 supports Apple Silicon Macs only (D9).** Intel Macs are out of scope; the release build is verified to be arm64 only, and the location runtime lock is verified for `macosx_14_0_arm64`.
- The managed location runtime uses Python 3.13 only (any patch release) and `pymobiledevice3` pinned exactly, installed only from the tested, hashed lock bundled with the app (`--require-hashes --only-binary :all:`).
- Without Python 3.13, or with a runtime on another Python, the GUI says exactly what to install. A runtime that differs from the tested lock is reported in Diagnostics as a warning and never blocks location work.
- Version bumps follow `docs/pymobiledevice3-updates.md`: at least seven days old, proposed as a pull request, merged only by the owner; emergency bumps only with explicit owner approval.

### 2.3 Location terms

- **Desired location:** the coordinate the user most recently asked PathChanger to maintain.
- **Acknowledged location:** the latest coordinate for which the device adapter returned success.
- **Spoof session:** the retained process/service/session that keeps iOS simulated location active.
- **Movement:** repeated coordinate updates used by routes or joystick control.
- **Hold:** stop movement while keeping the latest spoofed coordinate active.
- **Clear/Reset:** the explicit user action that ends spoofing and allows the device to return to real GPS.
- **Uncertain:** PathChanger has lost enough connection/session evidence that it cannot honestly claim the desired location is still active.

## 3. Five mode contracts

### 3.1 Teleport

- The user selects one valid coordinate and explicitly applies it.
- The GUI must not report active spoofing until injection succeeds.
- After success, PathChanger must retain the spoof session and hold that coordinate.
- Selecting another coordinate replaces the desired location only after the new injection succeeds.
- A cooldown may delay a request only if the GUI clearly reports that no injection occurred. It must not mark the mode active, advance history, or silently ignore the request.
- Only explicit Clear/Reset may intentionally return the device to real GPS.

### 3.2 Jump Teleport

- The user creates an ordered list of discrete destinations.
- Each explicit Move action applies exactly one next destination (with the default Go through = one stop per Move; §3.6 and §3.6.1 govern where each Move continues).
- Optional Auto jump (owner decision 2026-11-01): when the user turns Auto jump on, one Move applies every remaining destination in order, holding each for a user-chosen pause (1–60 s) before the next. Movement reports running during the sequence and completed at the end; Stop, Clear, leaving Jump mode, editing the stops, or turning Auto jump off ends the sequence and holds the last applied destination.
- The jump index advances only after successful injection.
- The most recently successful jump remains active while waiting for the next action.
- Reaching the final destination holds that destination; it does not clear spoofing.
- Cooldown behavior, if retained, must never create a false successful jump or a false active state.
- Stop-by-stop options (owner decision 2026-11-02, §3.6) apply to Jump. Jump defaults: Getting there = Jump, Jump timing = Fixed, At each stop = 5 s, Go through = one stop per Move, Repeat = One way. With Getting there = Travel, Jump moves between destinations along real roads at the travel-mode speed.

### 3.3 Two-Spot Mode

- The user defines exactly two effective endpoints.
- Starting movement traverses from the start/current point to the destination using the selected speed.
- Pause holds the latest successfully applied coordinate.
- Stop ends movement but holds the latest successfully applied coordinate.
- Normal completion holds the destination.
- Looping, if enabled, repeats between the endpoints without clearing location between cycles.
- Clear/Reset is separate from Pause, Stop, and completion.
- Stop-by-stop options (§3.6) apply. Two-Spot defaults: Getting there = Travel, At each stop = 0 s, Go through = every stop automatically, Repeat = One way. With a held location and one spot, travel starts from the held location.

### 3.4 Multi-Spot Mode

- The user defines an ordered route containing at least two valid waypoints.
- Starting movement traverses the complete ordered route.
- Pause and resume continue from the current progress without resetting location.
- Stop ends movement but holds the latest successfully applied coordinate.
- Normal completion holds the final waypoint.
- Looping restarts from the defined route policy without returning to real GPS between loops.
- Route progress may advance only for acknowledged coordinate updates.
- Stop-by-stop options (§3.6) apply, with the Two-Spot defaults.

### 3.5 Joystick

- The user establishes a valid starting location before movement.
- Engaging the joystick applies movement updates from the latest acknowledged coordinate.
- Releasing/disengaging the joystick stops movement and holds the latest successfully applied coordinate.
- Pause holds the current coordinate; resume continues from it.
- Connection loss must stop movement immediately, preserve the desired coordinate, and enter an uncertain/reconnecting state.
- Successful recovery must reapply the last desired coordinate before movement can resume.
- Clear/Reset is the only normal action that intentionally returns the device to real GPS.
- (Owner decision 2026-11-02) The last heading stays shown after the stick is released, until the next movement or Clear. While a location is held, the map follows the spoofed position without changing the user's zoom. The GUI shows the place or street name of the current spoofed location next to its coordinates when one can be looked up. Joystick speed comes only from its own speed control; travel modes do not apply to Joystick.

### 3.6 Stop-by-stop options (Jump, Two-Spot, Multi-Spot)

Owner decision 2026-11-02. One shared set of options, each with per-mode defaults (§3.2–3.4), so every mode offers every combination:

- **Getting there:** Travel (move along real roads at the travel-mode speed) or Jump (teleport to the next stop).
- **Jump timing** (Getting there = Jump): Fixed (wait the At each stop time) or Realistic (wait as long as the trip would take at the selected travel mode, using road distance when available, else straight-line distance).
- **At each stop:** hold each reached stop for 0–60 s before continuing (0 = continue at once).
- **Go through:** every stop automatically after one Move, or one stop per Move.
- **Repeat:** One way, Loop back to the start (travelling home the same way as the other legs), or Back and forth.
- **Travel modes:** Walking 1.6 m/s, Cycling 5.4 m/s, Riding 11.2 m/s, Driving 15.6 m/s, or a custom speed. Real-road paths come from Apple Maps directions (walking, cycling, and automobile for riding and driving). When no road route is available, the leg is travelled in a straight line and the GUI says so.
- **Pause and Resume** are available while moving; resume continues from the latest acknowledged coordinate. Stop ends the run and holds.
- The GUI shows the next stop, the time left, and a countdown while holding at a stop.
- Every applied point, hop and hold follows §4: progress advances only on acknowledged updates.

#### 3.6.1 Stop progress (owner decision 2026-11-03)

One rule for Jump, Two-Spot and Multi-Spot:

- **Continue:** every Move continues from the next stop not yet reached, starting from the held location and reached per Getting there. A Move never goes back to stop 1 because of Stop, Pause, an option change, a mode change or a connection loss; all of these keep progress.
- **Start over:** progress resets only when the mode's own stops are edited (remove, move, insert, reverse, import or load), on Reset Route, and on a confirmed Clear. Appending a stop keeps progress, and the next Moves reach the new stop. In Two-Spot a further click replaces the destination, which is an edit.
- **Finished run:** a finished One way run starts over at stop 1, reached from the held stop per Getting there. Loop and Back and forth return home by design.
- **Per-mode stops:** each mode keeps its own stops and its own progress. Switching modes shows that mode's stops and never edits another mode's. On a mode's first visit it starts from the stops of the mode being left, as many as it holds.
- **Too far:** when the leg from the held location to the next stop is too long to travel at the chosen speed and update frequency, the Move is refused with a message that names the stop and distance and offers Jump in Getting there or Clear.
- **Readout:** the card shows what the next Move does (the "Next Move" line). A stop index advance is logged per leg.

#### 3.6.2 Map paths (owner decision 2026-11-03)

- With Getting there = Travel, the map draws each leg's road route from Apple Maps directions as a solid line, including the leg the next Move drives from the held location; a leg without a road route is drawn dashed as a straight line. With Getting there = Jump the legs are drawn as thin dashed hops.
- Each stop mode keeps its own travelled trail (owner decision 2026-11-03), drawn from acknowledged points only while that mode is shown. A mode's trail lasts as long as that mode's progress, travel in another mode never erases it, and travel that leaves from somewhere else starts a new line at the point it left from.

## 4. State model and GUI truth

Connection, spoofing, and movement are different state dimensions and must not be collapsed into one Boolean.

### 4.1 Connection state

At minimum, represent:

- unavailable
- discovering
- ready
- reconnecting
- error

USB/Wi-Fi visibility, pymobiledevice3 service availability, and tunnel/RSD health are separate facts. One source reporting a device does not prove another source has a usable location-injection channel.

### 4.2 Location application state

At minimum, represent:

- idle
- applying
- active
- uncertain
- lost
- clearing
- error

“Active” means the latest injection was acknowledged and the required retained session/connection is currently healthy. If iOS or pymobiledevice3 provides no authoritative location readback, the GUI must explain the narrower evidence instead of claiming direct device-location proof.

### 4.3 Movement state

At minimum, represent:

- idle
- running
- paused
- completed
- error

Movement may be idle, paused, or completed while the spoofed location remains active.

### 4.4 Required synchronization rules

- Never report spoofing before injection succeeds.
- Never report connected solely because a stale device entry exists.
- Never report a mode as running after its worker/task/session has ended.
- On transport/session loss, immediately stop movement and mark location state uncertain or lost.
- After recovery, report active only after rebuilding the required session and successfully reapplying the desired coordinate.
- Preserve the last desired coordinate separately from the last acknowledged coordinate.

## 5. Persistence, hold, stop, and clear

### 5.1 Default persistence

A successful spoof must persist during normal operation. The application must not intentionally call `clear_location`, terminate the process that keeps simulated location alive, or discard the desired coordinate merely because:

- movement completed;
- movement was paused or stopped;
- the joystick was released;
- the user changed modes;
- a cooldown began;
- the GUI was minimized;
- a temporary USB or Wi-Fi interruption occurred;
- a tunnel health check failed and recovery remains possible.

### 5.2 Explicit reset boundary

Returning to real GPS is a distinct, destructive product action. It requires an explicit Clear/Reset command or an unavoidable external event such as device reboot or platform termination of the simulation service.

Pause, Stop Movement, Disconnect Transport, Stop Tunnel, and Clear Location must not be presented as equivalent operations. If stopping a tunnel necessarily ends a tunnel-backed spoof session, the GUI must warn that location persistence will be lost and must update state truthfully after the stop.

After a successful Clear (owner decision 2026-11-02), the last spoofed coordinate stays on the map as a staged starting point for the next mode. It is shown as staged, not applied, and nothing is sent to the device until the user starts a mode.

### 5.3 App termination and relaunch

The application must not promise persistence across app termination unless the underlying retained service is proven to survive. On relaunch, PathChanger may discover/adopt an existing session or offer to reapply the previous desired location, but it must not silently claim active spoofing from stored UI state alone.

## 6. Safe Mode and cooldown

Safe Mode and cooldown are not primary product modes. Their existence must be justified by measured safety or platform constraints.

Current disposition:

- They must not clear location, terminate the spoof session, or return the device to real GPS.
- They must not change the requested coordinate through random drift unless the user explicitly enables and understands that behavior.
- They must not silently reject an injection after the GUI has declared simulation active.
- They must default to off until their behavior is tested across all five modes and both transports.
- If retained, cooldown is a transparent request-throttling policy, not a location-reset policy.
- If these constraints cannot be met cleanly, remove the user-facing Safe Mode/cooldown features rather than layering workarounds over the core modes.

## 7. USB and Wi-Fi transport requirements

### 7.1 Shared requirements

- Both transports must expose truthful readiness, injection, and recovery state.
- Device entries must be deduplicated by stable identity while retaining per-transport facts.
- The transport selected for a command must be recorded in diagnostics.
- A successful injection response must identify which transport/session accepted it.
- Each acknowledgement must produce a structured receipt containing the stable device identity, selected transport/channel, session generation or endpoint class, request identity, requested coordinate, completion time, and result; redact sensitive identifiers in diagnostics.
- A receipt from an older session generation cannot prove that spoofing remains active after reconnect or failover.
- Transport switching must not clear the desired or acknowledged coordinate.

### 7.2 USB

- USB is a fully supported Preferred Connection (§7.5); it is not the default.
- Cable removal must stop movement, preserve desired location, and mark the applied state uncertain if session health is lost.
- Reconnection must rediscover the same device, rebuild the service/session, and reapply the desired coordinate before reporting active.
- No stale USB flag may override live service failure.

### 7.3 Wi-Fi

- Temporary Wi-Fi loss must enter reconnecting/uncertain state without intentionally clearing location.
- Recovery must use bounded retries/backoff and remain cancelable.
- After reconnection, rebuild pymobiledevice3/tunnel state as required and reapply the desired coordinate.
- If recovery is exhausted, report lost/error honestly and retain the desired coordinate for an explicit retry.
- Automatic reconnect (owner decision 2026-11-02): when the phone becomes reachable again after a connection loss the user did not cause (not after Stop Tunnel), PathChanger reopens the helper's unprivileged device connection and reapplies the held desired coordinate without waiting for Start. This never elevates privileges, never starts a privileged tunnel or daemon, stays cancelable, and reports reconnecting until the reapplication is acknowledged.
- Wi-Fi availability must not be inferred from a paired placeholder alone.
- Controls (owner decision 2026-11-03): the tunnel status pill and Settings own the tunnel (Start, Reconnect tunnel, Stop Reconnecting, Stop); Reconnect tunnel never stops a live tunnel. The location area offers only Reapply location, which reapplies the held location over the live connection and never starts, restarts or stops the tunnel.
- A connection-mode switch that would restart a tunnel holding a location asks first and changes nothing on Cancel (owner request 2026-11-04: the GUI must not end a spoof as a side effect). The dialog offers Switch Now and Cancel; Cancel keeps the saved preference, the active connection and the held location (owner decision 2026-11-06). With a location held, Prepare for Wi-Fi asks first (Switch Now, or Prepare Now when Wi-Fi is already preferred) before it runs any pairing command, because the pairing talks to the iPhone over the cable and is not shown to leave a USB-held location intact; Cancel runs nothing. Its status reports the pairing and the preference, never a live Wi-Fi connection.
- A location helper left running by an earlier PathChanger launch is replaced before a device connection is opened through it (macOS stops letting it use the local network once the app that started it exits), and a Clear, Stop or Move of the current launch supersedes the location it held. A helper whose PathChanger is still running is never replaced or stopped by another instance.

### 7.4 Transport failover

Automatic USB/Wi-Fi failover is allowed only when it preserves identity and desired state. A failover is successful only after the new channel acknowledges reapplication of the desired coordinate. Until then, the GUI reports reconnecting or uncertain, never active.

Recovery order (owner decision 2026-11-06): after an unexpected drop, PathChanger first retries the Preferred Connection (§7.5) within a bounded retry policy, and only then tries the alternate transport. Both directions (Wi-Fi then USB, USB then Wi-Fi) are equally required. Recovery never rewrites the saved Preferred Connection, never requests administrator privileges, never runs two location injections on one device at once, and reports the transport actually carrying the session.

**v1 shipping recovery contract (owner direction 2026-12-25):** For **v1**, the binding shipped recovery implementation is the P0-1–P0-4 + PR #16 engine already on `main`:
- **Order & fallback:** `DeviceStateManager.preferredRecoveryAttempts = 3` retries the Preferred Connection three times first before falling back to the alternate transport in both directions (USB → Wi-Fi over an eligible usbmux Network route, and Wi-Fi → USB over cable) without rewriting the saved preference.
- **Handoff & transport truth:** Every transport switch closes the previous connection before opening the new one (break-before-make, P0-2) and reports measured transport truth (`Ready · transport unknown` until proven, P0-1).
- **Preferred-RSD legacy lane (`_open_preferred_rsd`):** Excluded from explicit `USB` requests (`connection_type == "USB"`, which uses usbmux lanes 1–2 only so USB never silently crosses to Wi-Fi); permitted in v1 as a non-USB fallback (including iOS 17.0–17.3) reporting `physical_transport = "unknown"` (`Ready · transport unknown`, 2026-12-01 Option 2).
- **Budgets:** Bounded to 10 bursts / 30 min for location recovery and 30 min / 120 attempts for tunnel recovery.
- **Locked v1 companion & behavior scope:** `PathChangerCompanion` remains unbundled/unsupported until a dedicated v1.1+ pairing/auth design; the Stop latch remains session-scoped; GPX import preserves full track points (within parser caps); and Clear-while-unreachable stops reconnecting while a later Refresh re-surfaces `Uncertain` until Clear reaches the phone.

**v1.1 target recovery design (owner approval 2026-11-07; `S4–S7` deferred to v1.1 on 2026-12-25 pending physical-device G1–G3 validation):** `docs/superpowers/specs/2026-11-07-part-c-transport-recovery-design.md`, revision r5 (SHA-256 `bd95cb7dcc604f865a02add24c1752302651d59267a12361fbe4ede34527650f`), subject to its recorded OA4 and OA7 caveats. Its v1.1 `TransportRecoveryCoordinator` / helper protocol v2 retry limits, lane exclusions, and failback policy (superseding the v1 recovery engine once stages `S2b`/`S3`–`S7` merge):

- **Burst.** Each burst begins with one bounded preflight of the existing session (a status probe, at most 8 s, and when connected one reapply, at most 12 s). A preflight that passes every acknowledgement check cancels recovery; otherwise the existing connection is released before any replacement attempt. Then up to 3 attempts on the Preferred Connection: the first immediately, the second 1 s and the third 2 s after the previous attempt has definitively failed **and its connection is confirmed closed**. Then, if the alternate is eligible, its first attempt 4 s after the third preferred attempt is confirmed closed, and up to 2 more alternate attempts at the same 1 s and 2 s spacing. No random jitter. A Swift timeout alone never ends an attempt; only a confirmed close does. If no close can be confirmed, recovery stops.
- **Budget.** At most 10 bursts or 30 minutes from the original loss, whichever comes first. Each preflight counts as one burst, including one that passes. A budget resets only after 60 continuous seconds of stable operation with a valid current-generation acknowledgement and no loss, handoff, Clear or Stop. The worst-case burst is 897 s, a bound for the specified sequence that depends on mounting the Developer Disk Image at most once per transport per burst; it is not a guarantee.
- **Exhaustion.** No further connection attempts or injections; passive observation only; the GUI shows **Recovery stopped**, and only an explicit Retry (a new bounded budget) or Reapply resumes.
- **Failback.** A manual **Switch back** with confirmation only. Automatic failback stays disabled until device testing measures and validates the handoff gap.
- **Eligibility.** With USB preferred, the only Wi-Fi fallback is an eligible usbmux Network route. Automatic recovery never pairs and never causes a Trust prompt; Wi-Fi without a valid pairing record is reported unavailable, with Prepare for Wi-Fi as the remedy.
- **Transport truth (v1.1 strict lane exclusion).** The active transport is measured, never inferred from the requested hint, and reported as Unknown when it cannot be measured. The helper enforces the requested transport or fails before sending a location. Once v1.1 (`S2b`/`S3`–`S7`) merges, the legacy preferred-RSD lane and the CLI `mounter` path stay out of every connection path until they can enforce and verify their transport.
- **Handoff.** Every handoff closes the old connection before opening the new one, marks the location uncertain during the gap, uses a new session generation, and reports active only after a current-generation acknowledgement.
- **User intent and ownership.** Stop, Clear, Quit and the existing user-stop latches cancel or suppress recovery, and recovery never restarts movement. One coordinator owns recovery: no overlapping injections, no competing reconnect loops, no unbounded retries. The 10 Hz movement pipeline outside recovery is unchanged.

### 7.5 Preferred Connection (owner decisions 2026-11-06)

- The user chooses exactly one **Preferred Connection**: **Wi-Fi** (the default for a new installation or an unreadable saved value) or **USB**. Auto, Random and Background Daemon are no longer user choices.
- The Preferred Connection changes only when the user changes it. The **active connection** is the transport actually carrying the location session; it may differ from the preference during fallback, and the GUI reports it truthfully.
- Saved settings from earlier builds migrate once, before either is read:

| Saved connection mode | Saved tunnel mode | Preferred Connection |
|---|---|---|
| USB Only | any value, Background Daemon included | USB |
| WiFi Only | any value, Background Daemon included | Wi-Fi |
| Random | USB (Lockdown) | USB |
| Random | WiFi Only | Wi-Fi |
| Random | anything else, or none | Wi-Fi |
| Auto | any value | Wi-Fi |
| missing or unknown | USB (Lockdown) | USB |
| missing or unknown | anything else, or none | Wi-Fi |

## 8. pymobiledevice3 and connection-layer contract

- Centralize location injection, clear, session retention, and connection-error translation behind one application-facing adapter boundary.
- Do not scatter direct pymobiledevice3 subprocess/service decisions through GUI or mode code.
- Serialize persistent bridge requests unless a tested request-ID protocol proves concurrent correctness.
- Bridge process termination must notify the application state owner.
- Invalidate stale service caches after connection errors.
- Reconnection must rebuild the service and reapply desired state; refreshing a device list alone is insufficient.
- Rate limiting must never report a queued/dropped coordinate as applied.
- Route progress and jump indices advance only after acknowledged injection.
- Preserve structured diagnostic context without leaking UDIDs, personal device names, home paths, credentials, or license identifiers.

## 9. Previous working build as reference

The previous working build is a behavioral reference, not automatically a source-code authority.

Before copying old code:

1. Identify the exact artifact, branch, tag, commit, or external source.
2. Reproduce its behavior on an authorized device and record the evidence.
3. Compare behavior at the GUI, application-state, pymobiledevice3, transport, and device levels.
4. Extract the smallest proven mechanism responsible for persistence or recovery.
5. Port that mechanism into the current architecture with current security and testing requirements.

Current Git history does not identify a separate five-mode known-good implementation. Do not invent one. If the prior working artifact cannot be tied to source, use it only as a black-box behavioral oracle.

## 10. Required test matrix

Each user mode must pass the complete workflow on both USB and Wi-Fi.

| Mode | USB | Wi-Fi | Required terminal behavior |
|---|---|---|---|
| Teleport | Required | Required | Selected coordinate remains held |
| Jump Teleport | Required | Required | Each acknowledged hop remains held until the next hop |
| Two-Spot | Required | Required | Destination remains held after completion/stop |
| Multi-Spot | Required | Required | Final acknowledged waypoint remains held after completion/stop |
| Joystick | Required | Required | Last acknowledged coordinate remains held after disengage |

For each of these ten mode/transport combinations, verify:

1. Mode selection
2. Device and transport readiness
3. Location application
4. Acknowledgement and truthful GUI state
5. Persistence during an observation window defined by the active test plan
6. Mode-specific movement/action
7. Temporary connection interruption
8. Reconnection and desired-location reapplication
9. Final location/session state
10. Explicit Clear/Reset behavior

### 10.1 Failure scenarios

Test at minimum:

- Wi-Fi disappears and returns.
- USB cable disconnects and reconnects.
- Tunnel/RSD health is lost.
- The persistent Python bridge exits unexpectedly.
- A location update is rate-limited or queued.
- A route update fails mid-route.
- The application is paused/minimized during spoofing.
- The user changes mode while holding a spoofed location.
- Clear/Reset fails after a connection change.

### 10.2 Test layers

1. Deterministic unit tests for planners, state transitions, cooldown decisions, route progress, and reapply policy.
2. Adapter tests with deterministic fake pymobiledevice3/session responses.
3. Integration tests for bridge process lifecycle and reconnection.
4. FlowDeck build and automated test execution.
5. FlowDeck-driven GUI verification through the real controls.
6. Explicitly authorized physical-device tests for the ten USB/Wi-Fi workflows.

A UI-only test is insufficient. A successful subprocess without matching GUI truth is also insufficient.

## 11. Product acceptance criteria

The core product is not complete until all of the following are true:

- All five user modes pass their separate contracts.
- All ten mode/transport paths are evidenced on supported hardware.
- Successful spoofing remains active through the required persistence window.
- Pause, movement stop, completion, and mode changes do not clear location.
- Explicit Clear/Reset reliably ends spoofing and updates state.
- Temporary connection loss produces reconnecting/uncertain state, not false active state.
- Successful recovery reapplies desired location before active state returns.
- Exhausted recovery reports failure without erasing the desired coordinate.
- GUI, application state, pymobiledevice3 state, connection health, and known device behavior agree within the limits of available readback.
- No accepted fix depends on an unexplained workaround, swallowed error, or false success state.

## 12. Implementation order

Use this dependency order unless an accepted governance contract narrows it further:

1. Define the independent connection, location-application, and movement state models.
2. Add regression tests for the known false-active and unintended-clear paths.
3. Make adapter/session termination and transport loss observable by the state owner.
4. Implement desired-location preservation and idempotent reapply after recovery.
5. Correct Teleport and Jump success/index semantics.
6. Correct Two-Spot and Multi-Spot completion, pause, stop, and progress semantics.
7. Correct Joystick disengage, interruption, and resume semantics.
8. Reevaluate or remove Safe Mode, random drift, and cooldown behavior.
9. Verify USB and Wi-Fi interruption/recovery end to end.
10. Align all GUI labels and indicators with the verified state model.

Do not fix GUI truth by hiding underlying connection or injection failures.

## 13. Current-code evidence motivating these requirements

These references describe the baseline inspected when this document was written; line numbers may move and must be re-resolved before implementation.

- `PathChanger/UI/ContentView.swift:12-22` defines the five user modes.
- `PathChanger/Simulation/SimulationPlanner.swift:25-40` maps them onto teleport, route, and joystick plans.
- `PathChanger/PathChangerApp.swift:520-556` can mark simulation active before injection and clears location during Stop.
- `PathChanger/Core/StateManagers/SimulationStateManager.swift:158-215` can reject a teleport during cooldown after higher-level state has already changed.
- `PathChanger/PathChangerApp.swift:355-366` stops tunnel-dependent sessions when tunnel state becomes inactive without synchronizing simulation truth.
- `PathChanger/PathChangerApp.swift:675-710` completes route movement without a distinct completed-versus-held state.
- `PathChanger/PathChangerApp.swift:731-773` disengages joystick while leaving held-location behavior separate from GUI activity.
- `PathChanger/Device/DevLocationBridge.swift:353-374` shows that terminating a held DVT session can end persistence.
- `PathChanger/Device/DevLocationBridge.swift:409-505` falls back between persistent and subprocess paths and may queue rate-limited requests.
- `PathChanger/Device/PersistentLocationBridge.swift:409-424` cleans up after bridge termination without a direct simulation-state callback.
- `PathChanger/Core/StateManagers/DeviceStateManager.swift:150-175` reconnects by refreshing devices/readiness, not by reapplying desired location.
- `PathChanger/Device/TunnelStateMachine.swift:623-670` enters an honest error state after tunnel health/process loss and requires explicit privileged restart.
- `scripts/location_bridge.py:76-132` caches pymobiledevice3 services and invalidates them on error but does not own application recovery state.

## 14. Engineering autonomy and required human gates

### 14.1 Proceed without routine confirmation

Within an explicitly approved task scope, agents should independently:

- inspect code and history;
- choose routine implementation details consistent with architecture;
- write tests and minimal fixes;
- run non-destructive builds, tests, and background GUI verification;
- use subagents for independent investigations and reviews;
- update plans and task tracking;
- fix ordinary defects discovered within the active scope;
- report meaningful results at phase or gate boundaries rather than after every file edit.

Do not invent extra approval steps beyond the active governance contract.

### 14.2 Confirmation remains mandatory

Ask before:

- destructive Git operations or discarding existing work;
- commit, push, merge, tag, or branch deletion unless the user explicitly authorized that exact action;
- privileged/elevated commands or administrator prompts;
- tunnel start/stop or physical-device mutation when not already explicitly authorized by the active test plan;
- location injection on a real device when not already explicitly authorized;
- payment, account, license, or credential actions;
- foreground automation that takes control of the user’s desktop;
- scope expansion beyond an accepted governance contract;
- accepting a gate or making an accountable human decision.

Human review is a safety boundary, not a substitute for routine engineering judgment.

## 15. Non-goals

- Do not preserve Safe Mode/cooldown merely because the current UI contains them.
- Do not declare success from UI selection alone.
- Do not treat device discovery as proof of an injection-ready channel.
- Do not clear location as a generic cleanup response.
- Do not copy an old implementation without proving its behavior and compatibility.
- Do not trade truthful state for optimistic status text.
- Do not make release/signing/packaging claims from a development-only artifact.
