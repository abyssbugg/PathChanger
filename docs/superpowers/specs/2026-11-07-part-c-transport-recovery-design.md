# Part C — Transport Recovery Design (USB / Wi‑Fi failover)

| Field | Value |
|---|---|
| Status | **Draft for owner review. Documentation only. No implementation is authorized.** |
| Author | Main agent (connection, Settings, integration lane) |
| Baseline | `main` = `origin/main` = `eef33d0b721e24b07c50aaec959c363611f07701` |
| Date | 2026-11-07 |
| Authority | `PRODUCT_REQUIREMENTS.md` §4, §5, §7.1–7.5 (binding); owner decisions of 2026-11-06 and 2026-11-07 (this document's §1) |
| Next gate | A fresh independent read-only review of the frozen r5 copy (exact hash and line count, the r5 changes, and the full specification for regressions). Then the owner's approval of the reviewed r5. Implementation starts only after that approval. |
| Revision | **r5**: Q15 folded in as OA15 (from `part-c-r4-addendum-1.md`), and the three non-blocking suggestions of the frozen-r4 review addressed. No decision, timing figure, safety invariant or rollout stage changes. r3 and r4 are unchanged in their frozen copies. |

Revision history (each hash computed after all edits to that revision were saved):

| Rev | SHA-256 | Change |
|---|---|---|
| r1 | `7272600253ae63eaaac1b9a46a19844456c60813ef777b034eac5440b7ac4691` (copy: `~/.local/state/pathchanger/spec-revisions/part-c-r1-72726002.md`) | First draft (544 lines). This is the version the independent review read. The hash first reported for r1 (`7495ff2e…`) was wrong: it was computed while a final one-line edit to OD1 was being written, and it matches no saved version. It is not used anywhere. |
| r2 | `773bcd64057f3a8257ae467e82a1dcd28bc8e6cfd6729f1f119da50a4728d396` (copy: `~/.local/state/pathchanger/spec-revisions/part-c-r2.md`) | Owner answers to Q1–Q3, Q5–Q7; §3.3 rewritten (sequential attempts, release steps, step bounds, maximum burst duration); §3.5 stability rule; §3.7 pairing and lane-3 rules; F15, F16; §5, §6, §8, §12 updated. |
| r3 | `24caae6532d44d0057c8c183c41145b45875ef0cd629533c573f3ac5a8235df0`, 707 lines (read-only copy: `~/.local/state/pathchanger/spec-revisions/part-c-r3.md`) | A1: OD1 wording, Q1–Q6 recorded as decided. A2: confirmed close before every later attempt, same transport included; late replies from older attempts rejected. A3: lane‑1 wrapper pins `remotepairing_fallback=False` and checks the provider came from the measured lockdown. A4: §8 marks each scenario as repository-grounded or reconstructed. Q8 decided; mount-once invariant decided and tested; §11 permissions restated. Verified by `semantic-review/2026-11-07-part-c-spec-review-frozen-r3.md` (APPROVE, no blocking issue). An earlier report, `…-review-r3.md`, read a half-edited file and is superseded. |
| r4 | `65351a7d422084d28c1ca357cc4803a9217b11b38aa16dffa26efb8d154054f9`, 779 lines (read-only copy: `~/.local/state/pathchanger/spec-revisions/part-c-r4.md`) | OA9 (lane 3 excluded from explicit Start and Move too), OA10 (Pair Now / Cancel), OA12 (no CLI `mounter` in any connection path), OA13 (R4 stops recovery), OA14 (bounded preflight replaces r3's unconditional pre-burst release; 897 s bound). New §3.7 rule 8 (`require_existing_connection`). G\* scenarios #3, #7, #8 settled as G. New stage S2b. Verified by `semantic-review/2026-11-07-part-c-spec-review-frozen-r4.md` (APPROVE, no blocking issue). Q15 decided in `part-c-r4-addendum-1.md` (SHA-256 `8ae02a53ba2d31c109a64995ff87b23235f5777a1e506d71ef9746fb218685a8`), checked in `semantic-review/2026-11-07-part-c-r4-addendum1-review.md` (CONSISTENT). |
| r5 | given in the report that accompanies this revision (a file cannot contain its own hash); frozen copy `~/.local/state/pathchanger/spec-revisions/part-c-r5.md` | OA15 added to §1.2 and Q15 marked Decided in §12; the Q15 citations in §1.2, §3.3, §3.5 and the §4 rules now cite OA15. Frozen-r4 review suggestions: §9 names the injectable Python factories with their source lines; PF2's 12 s bound and the §5 acknowledgement-timeout row cross-reference each other; §3.12 invariant 2 names rule 8 next to rule 7, the injection slot and the per-UDID lock. OA4 and its owner-correction note are unchanged. |

Evidence labels used throughout:

- **V — Verified**: read in the code at the baseline commit, or found by an exhaustive search. Upstream facts are read from the installed managed runtime (pymobiledevice3 11.49.1, read-only source reading; nothing was executed).
- **A — Assumption**: a design premise or interpretation not yet proven. Each one names how it gets proven.
- **D — Device test required**: only a physical-device run can settle it. Every D item is in §11 and needs explicit owner permission.

Line numbers are from the baseline and are approximate (~) where a function spans several lines. Recheck them before you cite them in a commit.

---

## 1. Requirements

### 1.1 Owner decisions (2026-11-07)

| ID | Decision |
|---|---|
| **OD1** | Retry policy, per burst: the **first preferred attempt runs immediately**. The **second** preferred attempt starts **1 s after the first has definitively failed and its connection is confirmed closed**. The **third** starts **2 s after the second has definitively failed and its connection is confirmed closed**. The **first alternate attempt** starts **4 s after the third preferred attempt has definitively failed and its connection is confirmed closed**, and only if the alternate is eligible. Three alternate attempts follow the same rule (OA2). No random jitter. At most **10 recovery bursts or 30 minutes from the original loss event**, whichever comes first. §3.3 defines an attempt, its release and a burst, and shows where the existing wait schedule fits; §3.4 covers the wait state between bursts. |
| **OD2** | Failback: a manual **Switch back** first. Automatic failback stays disabled until device testing measures and validates the handoff gap. |
| **OD3** | Exhaustion: at the limit, stop active connection attempts and injections, keep observing passively, show **Recovery stopped**, and resume attempts only on an explicit **Retry** or **Reapply**. §3.5 defines whether a manual retry starts a new budget. |
| **OD4** | When USB is preferred, the only fallback allowed at first is an eligible **usbmux Network** route. Bonjour-only helper lanes (remote pairing, mobdev2) are not eligible until transport enforcement and measurement are proven. |
| **OD5** | Recovery pairing: autopair is disabled. Automatic recovery never starts pairing and never causes a Trust prompt. Without a valid Wi‑Fi pairing record, Wi‑Fi is reported unavailable and the user is directed to **Prepare for Wi‑Fi**. |

### 1.2 Decided questions (owner, 2026-11-07)

This is the single record of the decided questions. §12 only points back here, so the timing is stated in one place (review suggestion 1).

| ID | Decision |
|---|---|
| **OA1** (Q1) | The first preferred attempt runs immediately. The 1 s, 2 s and 4 s delays start only after the previous attempt has **definitively failed and closed its connection**. They never count from an attempt's start. No random jitter. The 12 s acknowledgement timeout must never cause attempts to overlap: every attempt finishes or times out, releases and closes its connection, and gives up the injection slot before the next one begins. The maximum burst duration is stated explicitly (§3.3). |
| **OA2** (Q2) | Three alternate attempts per burst, with the same sequential retry and backoff discipline. The delays and release conditions are defined explicitly (§3.3). |
| **OA3** (Q3) | The budget resets only after the new session has stayed stable for **60 continuous seconds**, with a valid current-generation acknowledgement and no new loss. A tunnel merely reporting connected does not count (§3.5). |
| **OA4** (Q4) | Recorded as decided on the owner's instruction of 2026-11-07 ("Record Q1–Q6 as decided"). The owner gave no separate answer to Q4, so the r2 proposal is what is recorded here: a tunnel with no location held uses the same coordinator and budget (connect only, no reapply). Its 60 s stability window starts at a successful helper DVT probe (`connection_status` answers `connected`) and holds only while every later 2 s health probe passes; a tunnel state alone never counts. The frozen-r3 review found this acceptable as recorded, and the main agent agrees. **The owner-correction hook stays open: the owner should correct this row if that proposal is not what was meant.** |
| **OA5** (Q5) | Automatic pairing is permitted only as part of an explicit, user-started Start or Move, never in automatic recovery. The existing confirmation when pairing could disturb a held location is kept. Pairing is never started silently and that confirmation is never bypassed (§3.7). |
| **OA6** (Q6) | The legacy lane (lane 3) is excluded from automatic recovery until its transport can be enforced and measured. Other lanes stay available when they can enforce and verify their actual transport. An unknown transport is never labelled USB or Wi‑Fi (§3.7). |
| **OA7** (Q7) | The 17-scenario list is kept and all 17 are mapped to tests. §8 marks each scenario as **repository-grounded** (traceable to a cited sentence in `PRODUCT_REQUIREMENTS.md`) or **reconstructed** (from conversation history only). The list as a whole is **not** confirmed to match the original owner list, and it is not described as complete until that comparison is possible. This caveat still stands in r4. |
| **OA8** (Q8) | A Python unit-test harness under `scripts/tests/`, run with the managed runtime, is approved. It is used **alongside** Swift/Python parity tests (golden fixtures both sides decode) and the existing Swift integration tests of the helper process; it does not replace either (§9). |
| **OA9** (Q9) | The legacy lane (lane 3) is excluded from **explicit** Start and Move as well as from automatic recovery, until its transport can be enforced and measured (§3.7). |
| **OA10** (Q10) | The Pair Now / Cancel dialog is approved. **Cancel** has no pairing and no connection side effects. **Pair Now** is the user's explicit consent to pair, and the held-location warning and confirmation stay in the dialog (§3.7). |
| **OA11** (Q11) | A Developer Disk Image mount runs **at most once per transport per burst**. This is an invariant with its own test (§8). The worst-case figures in §3.3 (846 s for attempts and delays, **897 s** for a whole burst including the preflight and its release) hold **only** with this invariant. |
| **OA12** (Q12) | The CLI `mounter` path is not used in any transport-sensitive connection path or in recovery. Its UDID-only device selection cannot show that the requested transport is used. It stays out of the active connection path (Move included) until it can enforce and verify the transport (§3.7 rule 6, F15). |
| **OA13** (Q13) | If no release step confirms the close (R4), recovery stops safely: no next attempt, no new injection, and no claim that the location is active (§3.3). |
| **OA14** (Q14) | A replacement connection is opened only after a release, but **first** a bounded **preflight** validates the existing session. The owner approved these details (§3.3): <br>• one `connection_status` probe, at most 8 s; <br>• if appropriate, one `set_location` reapply of the desired coordinate, at most 12 s, with a fresh request ID and the **existing** session generation; <br>• it passes only if every §3.8 check passes, measured transport included; <br>• it is skipped when the helper process has exited or only a v1 record exists; <br>• a valid pass **cancels recovery** instead of closing and replacing the working session; <br>• it counts against the existing recovery budget; its valid acknowledgement starts the 60 s stability window, and a loss during that window continues the same budget and does not reset it; <br>• when it fails or times out, the existing connection is released before any replacement attempt; when the release cannot be confirmed, recovery stops safely (OA13). <br>The bound is 897 s, conditional on the mount-once rule (OA11). It bounds the specified sequence; it is not a guarantee that every recovery finishes in that time. |
| **OA15** (Q15) | Decided by the owner on 2026-11-07, first recorded in `part-c-r4-addendum-1.md` while r4 was frozen. <br>• **Each preflight counts as one of the maximum 10 bursts**, including a preflight that passes and cancels recovery without any replacement attempt. Repeated passing preflights therefore cannot get around the burst limit while health checks keep failing. Each burst begins with exactly one preflight, so "every preflight starts a burst" (§3.3) and "each preflight counts as one burst" are the same count. <br>• **The 30-minute overall budget stays in force**, and preflight time counts against it. <br>• **A passing preflight resets neither budget** (neither the 10-burst count nor the 30-minute window). <br>• **A reset still needs** 60 continuous seconds of stable operation, with a valid current-generation acknowledgement and no loss, handoff, Clear or Stop (OA3, §3.5). |

No question is open as of r5.

### 1.3 Explicit requirements

| ID | Requirement |
|---|---|
| **ER1** | The Preferred Connection changes only through an explicit Settings action. That includes the existing confirmed paths: the Settings choice, the Switch Now dialog, and the Switch Now offered by Prepare for Wi‑Fi. |
| **ER2** | The active transport is **measured**. It is never inferred from the requested `connection_type` hint. If it cannot be measured, it is reported as **Unknown**, and no transport is ever claimed active without evidence. |
| **ER3** | The helper **enforces** the requested transport. A USB attempt must never use a Network lane without saying so. When enforcement cannot be guaranteed, the attempt fails safely, before any location command is sent. |
| **ER4** | The Swift/Python protocol is versioned. The spec defines compatibility behavior and receipt validation. Old or ambiguous helper records are never proof of the new transport semantics. |
| **ER5** | Every handoff closes the old connection before opening the new one, marks the location uncertain during the gap, uses a new session generation, and requires a current-generation acknowledgement before it reports the location active. |
| **ER6** | Stop, Clear, Quit and the existing user-stop latches cancel or suppress recovery. Recovery never restarts movement automatically. |
| **ER7** | A single coordinator owns recovery. Injections never overlap, reconnect loops never compete, and no retry loop is unbounded. |
| **ER8** | The existing 10 Hz movement pipeline is unchanged outside recovery. Map and movement code that recovery does not need is not redesigned. `SimulationView.swift` and the map tests belong to the MapKit agent and are not touched. |
| **ER9** | Dead-code removal is kept separate from behavior changes. Nothing is removed until its caller graph and test references are documented (§7). |

---

## 2. Current behavior (baseline `eef33d0`)

### 2.1 Recovery loops that run today

| Loop | Where | Trigger | Bound |
|---|---|---|---|
| **L1** location burst | `LocationSessionCoordinator.recover` (`LocationSessionCoordinator.swift:~393–481`), started by `AppState.startLocationRecovery` (`PathChangerApp.swift:~3436`) | A loss event with `startsAutomaticRecovery` (`LocationSessionCoordinator.swift:~51–58`) | `ReconnectionStrategy.default`: 5 attempts, about 1/2/4/8 s, with ±25 % jitter (`ReliabilityManager.swift:~30–73`). The burst strategy defaults to it because `AutomaticReconnectEnvironment.live` sets `burstStrategy: nil` (`AutoReconnect.swift:~102–112`). **V** |
| **L2** location wait | `runAutomaticReconnect` (`PathChangerApp.swift:~3816–3892`), using `AutoReconnectWaiter` and `AutoReconnectSchedule` (`AutoReconnect.swift:~73–90`) | L1 runs out of attempts, or no burst could start | **No limit on the number of bursts.** Spacing between bursts is 20 → 40 → 80 → 160 → 300 s; the fallback timer is 60 → 120 → 240 → 300 s. **V** |
| **L3** tunnel reconnect | `TunnelAutoReconnector.run` → `TunneldManager.startTunnelAutomatically` (`TunneldManager.swift:~1136`) → `startTunnel` → `connectHelper(mode: preferredMode)` (`:~1198`) | Tunnel goes running → error, or a lost phone | **No limit on the number of attempts**; retries every 5 → 30 s (`TunnelAutoReconnectPolicy`, `AutoReconnect.swift:~267–313`). It never tries the other transport: `startTunnel` documents "There is no fallback to another mode" (`TunneldManager.swift:~813`). **V** |
| **L4** legacy reconnect | `ReliabilityManager.startReconnection` (`ReliabilityManager.swift:~403–453`) | `DeviceStateManager.connectionLost()` (`DeviceStateManager.swift:~523–529`), reached from `SimulationStateManager.swift:~194` on `deviceNotFound` | 5 attempts behind `CircuitBreaker`. Its only action is `refreshDevices()` (`DeviceStateManager.swift:~287–291`), and its `recoveryState` is shown nowhere (§7). **V** |

How a loss is detected: `TunnelHealthMonitor` checks every 2 s, and after 3 consecutive failures it calls `.healthCheckFailed` (`TunnelHealthMonitor.swift:~316–320`, `TunneldManager.swift:~1444–1470`). The tunnel goes running → error, and `DeviceStateManager.tunnelLossEvent` emits `.tunnelHealthLost` (`DeviceStateManager.swift:~245–272`). That one transition arms both L1/L2 and L3. **V**

### 2.2 Findings

| ID | Finding | Evidence |
|---|---|---|
| **F1** | Recovery does not try the preferred transport first. `establishRecoverySession` (`DeviceStateManager.swift:~455–510`) picks a transport in a fixed order: `preferUSBConnection`+USB → usbmux Network → usbmux USB → Bonjour (Wi‑Fi mode only) → "tunnel running". It never reads the Preferred Connection. Branch 1 can never run, because `preferUSBConnection` follows `USBFallbackManager.preferUSB` (`:~326`), which needs `isUSBConnected`, and **nothing calls `usbConnected()`**. | **V** (code; exhaustive search) |
| **F2** | The transport a receipt names is the one that was requested, not the one that carried the command. The helper writes `physical_transport` from the request's `connection_type` (`location_bridge.py:~1618, ~1647`). Lane 1 (userspace tunnel) does not take `connection_type` (`:~774–800`). The helper keeps **one connection per UDID** whatever the hint (`_cache_key`, `:~410–414`). Upstream `select_device(udid, connection_type=None)` returns the USB entry when one exists and **otherwise the Network entry** (`usbmux.py:~525–537`). So today a USB-hinted lane‑1 open with no cable attached uses Network. | **V** (code, upstream source) |
| **F3** | In USB mode, recovery can already fall back to Wi‑Fi without saying so: the usbmux Network branch of `establishRecoverySession` has no mode check, and lane 1 ignores the USB hint (F2). | code path **V**; on device **D** |
| **F4** | The "tunnel running" branch always labels the session Wi‑Fi, even when the helper connection is on USB. A Clear acknowledgement is rejected when its transport differs from the session identity (`DevLocationBridge.swift:~866`), and so is a durable-application record (`PersistentLocationBridge.swift:~2820`). So the label also decides which acknowledgements are accepted. | **V** |
| **F5** | L3 in USB mode with the cable out fails the `usbmuxReportsUSB()` check (`TunneldManager.swift:~1204`) every 30 s or less, indefinitely. | **V** |
| **F6** | One health loss starts two reconnect loops (L1/L2 and L3). Both open the helper connection, and nothing orders them except the helper's per-UDID open lock. Injections cannot overlap: there is one `pendingRequest`, plus the `locationRecoveryTask == nil` check (`PathChangerApp.swift:~3446`). Duplicate connect attempts do happen; that they are harmless is **A**. | **V** / **A** |
| **F7** | Active attempts have no overall limit (L2, L3). | **V** |
| **F8** | Dead or invisible components: `USBFallbackManager` (`preferUSB` can never become true, yet `wirelessFailed()` runs on every 5 s poll, `DeviceStateManager.swift:~392–396`); `TunnelHealthMonitor.recommendUSBFallback` (read only by `getHealthReport()`, which has no callers); `SessionPersistence` (no callers); `ConnectionStatusBanner` (never instantiated); `ReliabilityManager.recoveryState` (only that banner shows it). Full caller graph in §7. | **V** |
| **F9** | Any handoff must be break-before-make: the helper opens one userspace tunnel per process (`location_bridge.py:~559`, `~1181`) and keeps one connection per UDID (F2). The gap this causes before the reapply is acknowledged has not been measured. | constraint **V**; gap length **D** |
| **F10** | Stop is respected today: `isStoppedByUser` (`TunneldManager.swift:~811`) holds the tunnel; `isAutomaticReconnectLatchedByUser` (`PathChangerApp.swift:~942`; set at `~1516` Clear, `~3370` Stop Tunnel, `~3534` Stop Reconnecting; lifted at `~1352` Start, `~1416` Reconnect tunnel, `~1462` Reapply, `~1865` Move) holds the location. `.tunnelStoppedByUser` and `.appCancelled` do not start recovery. A movement Stop (`stopSimulation` → `completeMovement`, `:~2462`) clears nothing and latches nothing. A successful burst sets movement to idle and never restarts it (`LocationSessionCoordinator.swift:~446–451`). | **V** |
| **F11** | Visibility and USB reconnect eligibility are already kept apart: `DeviceManager.reconnectVisibleDeviceIDs` (`DeviceManager.swift:~1049–1060`) and `helperConnectTransport(for:)` (`:~1068–1073`). | **V** |
| **F12** | Every helper lane autopairs: lane 1 `UserspaceRsdTunnel(..., autopair=True, ...)` (`location_bridge.py:~783`); the mobdev2 and remote-pairing swaps (`:~989–1001`, `:~1203–1215`); lane 2 `create_using_usbmux` uses its default `autopair=True` (`:~399`, `~815–817`; upstream `lockdown.py:~1321–1345`). Whether a recovery attempt can show a Trust prompt today is **D**. | code **V** |
| **F13** | `DeviceStateManager.connectionLost()` emits `.selectedDeviceLost` and then calls `reliabilityManager.connectionLost()`, whose `onConnectionLost` emits `.selectedDeviceLost` **again**, asynchronously (`DeviceStateManager.swift:~293–300`, `~523–529`). The second event goes through `LocationSessionCoordinator.submit` → `connectionLost`, which clears `pendingRequest` (`:~339–383`), and it can land during a burst the first event started. The double emission is **V**. That it can make an in-flight reapply's receipt be rejected (`noPendingRequest`) is **A**, to be proven with a coordinator test. |
| **F14** | `TunneldManager.startTunnel(mode:)` (`:~857–868`) writes `preferredMode` temporarily, and `preferredMode.didSet` persists `tunnelMode`. It has **no production callers** (only DocC examples, `:~424`, `~450`). If anything ever called it, it would break ER1. | **V** |
| **F15** | The Developer Disk Image check is a **second device channel**. `DeveloperDiskImagePreparer` asks the helper first; when the helper cannot answer, it runs pymobiledevice3 CLI subprocesses (`runResolvingDevice`, `DeveloperDiskImagePreparer.swift:~228–240`, 240 s timeout, `:~101–111`). Their arguments name only `--udid` (`mounter list` / `mounter auto-mount`, `DevicePreparationPlanner.swift:~62–83`), so usbmux picks USB if listed and otherwise Network. In any mode other than USB, they also have a mobdev2 fallback (`allowsNetworkFallback`, `DeveloperDiskImagePreparer.swift:~113–115`, `~234`). That path is not transport-enforced. Whether the CLI path autopairs is **A**: the library default is `autopair=True`, and the CLI's own default has not been read yet. The helper status path also opens a connection when the helper holds none (`helperStatus`, `:~185–200`). | **V** (path); pairing **A** |
| **F16** | The helper's own bound on each command is shorter than the Swift reply timeout for it: connect 30 s vs 40 s, location 10 s vs 12 s, DDI status 10 s vs 13 s, DDI mount 120 s vs 130 s (`location_bridge.py:~54–63`; `PersistentLocationBridge.swift:~2283–2292`). A failed or timed-out `set_location` invalidates the helper's cached connection (`location_bridge.py:~1295–1298`). `disconnect_device` takes the same per-UDID lock as an open (`:~466`, `~672–677`), so a close waits for an open in progress. | **V** |

What upstream allows enforcement and measurement to rely on (pymobiledevice3 11.49.1, source reading only):

- `create_using_usbmux(..., connection_type=...)` restricts the usbmux device it selects (`lockdown.py:~1321–1356`). **V**
- `UsbmuxLockdownClient.service.mux_device.connection_type` exposes which usbmux medium the lockdown actually opened (`lockdown.py:~1107`, `~1132`). **V**
- `_create_no_root_tunnel_provider(serial, autopair, remotepairing_fallback)` takes no `connection_type`, and calls `create_using_usbmux(serial=serial, autopair=autopair)` (`remote/userspace_tunnel.py:~640–661`). **V** The helper already replaces module globals in that module during an open, under `_USBMUX_PROVIDER_SWAP_LOCK` (`location_bridge.py:~87–92`, `~992–1001`). **V**

---

## 3. Design

### 3.1 Terms

| Term | Meaning |
|---|---|
| **Preferred Connection** | The saved choice (`connectionMode` / `tunnelMode` keys, `ConnectionSettingsMigration.swift:~15–17`). Only the ER1 actions write it. Recovery only reads it. |
| **Alternate** | The other transport. |
| **Attempt transport** | The transport one attempt asks for. It is sent to the helper as `requested_transport` with enforcement on. |
| **Measured transport** | What the helper proves carried the connection: `USB`, `Network` or `unknown`, together with its evidence (§3.7). |
| **Active connection** | The measured transport plus channel plus session generation of the connection that carries the location; or none. This is what the GUI shows. |
| **Attempt** | One try on one transport (§3.3). |
| **Burst** | One preferred phase followed, when eligible, by one alternate phase (§3.3). |
| **Recovery budget** | At most 10 bursts and at most 30 minutes, counted from the anchor (§3.5). |
| **Handoff** | Any change of the transport carrying the session: failover, Switch back, or a preference change while connected. |

### 3.2 Components and ownership

- **`TransportRecoveryPolicy`** (new, pure, `nonisolated`). Its inputs are a value snapshot: the preference, eligibility per transport (§3.6), the budget counters and anchor, the current phase and attempt index, the user latches, a pending Clear, Quit, and the movement state. It returns one decision: `attempt(transport, index)`, `waitForSignal(spacingUntil, fallbackAt)`, `endBurst(reason)`, `exhausted(reason)` or `refuse(reason)`. It does no I/O and takes the clock as an input.
- **`TransportRecoveryCoordinator`** (new, `@MainActor`). It is **the only** owner of automatic recovery, for the held-location session and for a tunnel with no location held. It runs the policy, sets the per-attempt helper hint, calls the burst executor, consumes wake signals from the existing `AutoReconnectWaiter`, and publishes `RecoveryStatus` for the GUI. It holds at most one `Task` at a time.
- **Burst executor**: `LocationSessionCoordinator` keeps its generation, receipt and phase logic. `recover(...)` is narrowed to "rebuild the session over *this* transport, prepare it, reapply once, validate the receipt"; the coordinator calls it once per attempt. **A**: the narrowing keeps the existing `LocationSessionRecoveryTests` meaningful. Proven by keeping those tests and adapting their call site only.
- L1's orchestration, L2's loop body and L3's run loop all move into the coordinator. L4 is removed (§10, stage S2).

### 3.3 What counts as an attempt and a burst (OD1, OA1, OA2)

**The injection slot.** The coordinator holds one slot per device. An attempt takes it before its first helper command and gives it back only when one of the release conditions below holds. No other attempt, and no automatic reapply, runs while the slot is taken. Explicit user operations (Move, Reapply, Clear, Start, Reconnect tunnel, Switch back) stop the coordinator first and wait for the slot to come back (§3.12). The 10 Hz movement pipeline outside recovery does not change (ER8). It runs only after recovery has ended, and recovery never starts it.

**Attempt.** Each step has a bound, and every bound is a Swift-side reply timeout that is longer than the helper's own bound for the same command (F16, **V**):

| Step | What runs | Swift bound | Helper bound |
|---|---|---|---|
| 0 | Eligibility check (§3.6) from already-published facts. No process or helper command. An ineligible transport ends the attempt as failed here; nothing was opened, so the slot is released at once. | 0 s | — |
| 1 | `connect_device`: requested transport, enforcement on, pairing `never` (§3.7) | 40 s | 30 s |
| 2 | `ddi_status`, through the helper's connection only. The CLI `mounter` command path and its mobdev2 command fallback are **not** used, here or in any other connection path (OA12, F15), and `helperStatus` does not open a second connection. "Helper cannot answer" fails the attempt. | 13 s | 10 s |
| 3 | `ddi_mount`, only when step 2 says not mounted, and only if no mount has yet been **sent** for this transport in this burst (OA11). The coordinator keeps one counter per (burst, transport); a mount counts once it is sent, whether it succeeds, fails or times out. A later attempt on that transport in the same burst whose step 2 says not mounted fails at step 2, with "The iPhone isn't ready for location yet". | 130 s | 120 s |
| 4 | One `set_location` with the desired coordinate | 12 s | 10 s |
| 5 | Receipt validation (§3.8). No I/O. | 0 s | — |

**Success**: step 5 passes. The connection is kept, because it now carries the session, and the slot is released.

**Failure**: any step fails, is refused, or reaches its Swift bound. The attempt then runs these **release steps** in order. A Swift reply timeout on its own **never** releases anything: it only ends the wait for that reply. The attempt is over, its injection slot is given back, and the next delay starts, only when one of these steps confirms:

| Release step | Confirms when | Swift bound |
|---|---|---|
| R1 `disconnect_device` for the UDID (always sent, even after a failed connect, so every attempt ends the same way) | reply `success` with `connected: false`. `disconnect_device` drops the cached connection under the per-UDID lock (`location_bridge.py:~672–677`, **V**). | 8 s |
| R2 `connection_status`, only when R1 did not confirm | the helper reports that it **holds no cached connection** for the UDID. In v1 that is the reply with reason `not connected` (`location_bridge.py:~657–659`); v2 adds an explicit `held: false` field. A reply of `connected: false` because **the probe timed out does not confirm**: in that case the helper keeps the cached connection (`:~649–650`, `~661–663`, **V**). | 8 s |
| R3 restart **this app's own** helper, only when R1 and R2 did not confirm. Uses the existing unprivileged helper stop: `quit`, wait for exit, then the tracked-PID SIGTERM/SIGKILL used for helpers today. Never pattern-matched, never elevated. | the helper PID no longer exists | 15 s (**A**: composed from existing pieces, proven by a fake-helper test before S5 merges) |
| R4 none of R1–R3 confirmed | — | — |

**Close before every attempt (A2).** No attempt starts until a release has been confirmed for everything opened before it:

- **Every attempt after the first in a burst**, on the same transport or on the other one, starts only after the previous attempt's release is confirmed. A retry on the same transport never reuses the previous attempt's connection, even if the helper would report it alive: R1 has closed it.
- **The first attempt of every burst (P1)** starts only after the **preflight** (OA14, below) has either validated the existing session, which cancels recovery and opens nothing, or ended with a **confirmed release** of it. r3's unconditional pre-burst release is replaced by this rule.
- The same rule covers the handoff (§3.9) and Switch back (§3.10), except that they run no preflight: the user asked for the switch, so the existing connection is released (R1–R3) without a validation step.

When nothing confirms (R4), the coordinator **does not start another attempt** (OA13). It sends no new injection, and the location is never reported active. It goes to the exhausted state with "Couldn't close the device connection" (§3.5), because a later attempt could otherwise overlap a connection whose state is unknown. Retry starts again from a fresh preflight.

**Preflight (OA14).** The preflight runs at the start of every burst, before P1: after the loss event, after every wake, and after Retry. It holds the injection slot from its first command to its end. It never opens a connection and never pairs.

| Step | What runs | Swift bound | Outcome |
|---|---|---|---|
| PF0 | Skip check, from already-known facts, no command. **Skip** when the helper process has exited (no helper PID, or a `heldProcessExited` / `bridgeTerminated` loss for this helper), or when only a **v1** record or v1 inherited session exists (ER4, §3.8). | 0 s | Helper exited: its connections ended with the process, which is the R3 confirmation condition, so the release is **confirmed** and P1 may start. v1 only: go straight to release R1–R3 (the existing v1 build-mismatch replacement path counts as R3). |
| PF1 | `connection_status` for the UDID (bounded DVT directory listing in the helper, `location_bridge.py:~647–668`, **V**) | 8 s | (a) **No cached connection** (v1 reason `not connected`; v2 `held: false`). This is the **later-burst case**: the previous burst's last attempt was already released. It is itself the R2 confirmation, so the release is **confirmed**, PF2 is skipped, and P1 may start. The preflight cost is at most 8 s. <br>(b) `connected: true`: go to PF2, or, for a tunnel with no location held (OA4), the preflight **passes** here. <br>(c) `connected: false` because **the probe timed out**. This is the **probe-timeout case**: the helper keeps the cached connection (`:~649–650`, `~661–663`, **V**), so the check has **failed**; release R1–R3 follows. <br>(d) `connected: false` because the probe failed outright (the helper has invalidated the connection), an error reply, or no reply within 8 s: the check has **failed**; release R1–R3 follows. |
| PF2 | One `set_location` of the desired coordinate on the **existing** connection: a **fresh** `request_id`, the **existing** session's `session_generation` (no increment), requested transport = the existing session's measured transport, enforcement on, pairing `never`, and `require_existing_connection: true` (§3.7 rule 8), so the helper refuses rather than opening a new connection if the old one vanished after PF1 | 12 s | **Pass** only when the reply passes **every** §3.8 check, with "current generation" meaning the existing session's generation and measured transport equal to the existing session's. Anything else (refusal, mismatch, error, a timeout at 12 s) has **failed**; release R1–R3 follows. The 12 s bound and its handling are the same as for an attempt's `set_location`: see the §5 row "Acknowledgement timeout" (helper bound 10 s already expired, F16) and the late-reply table below, which rejects a PF2 reply that arrives after the bound. |

On a **pass**:

- recovery is **cancelled**: no connection is closed, none is opened, and the generation stays the same;
- the location is reported active on that receipt (§4.2);
- the 60 s stability window (§3.5) starts at that receipt;
- the burst that ended at the pass **counts as one of the 10 bursts** (OA15), and its time counts against the 30 minutes;
- a loss during the stability window continues the same budget (same anchor, same burst count) and does not reset it.

On a **failure**:

- the release steps R1–R3 run for the UDID, and P1 starts only when one confirms;
- when none confirms (R4), recovery stops safely (OA13).

Any reply to PF2 that arrives after the 12 s bound is a late reply and is rejected like any other (table below); it cannot turn a failed preflight into a pass.

**Why the 12 s acknowledgement timeout cannot cause overlap**: when Swift stops waiting at 12 s, the helper's own 10 s bound on `location.set` has already expired, and a failed `set_location` invalidates the helper's cached connection (F16, **V**). Nothing depends on that alone: R1 is still sent and must confirm, and `disconnect_device` waits for any open still in progress because it takes the same per-UDID lock (**V**). Only after that does the 1 s, 2 s or 4 s delay begin. Delays never count from an attempt's start.

**Late replies from older attempts are rejected (A2).** Every attempt has its own session generation (the generation goes up by one per attempt, existing `LocationSessionIdentity.generation &+ 1`) and its own request IDs. A reply, helper event or helper record that arrives after its attempt has ended can change nothing:

| Where a late reply could land | How it is rejected | Evidence |
|---|---|---|
| The Swift reply reader | Drops any reply whose `request_id` and `session_generation` are not the one pending request (`PersistentLocationBridge.swift:~3060–3067`, `PersistentBridgeRequestGate`, `:~1487–1508`). | **V** for this reader. **A** that every helper reply path goes through it, and that a reply timeout cancels the gate. Both are checked by reading and with a test in S3. |
| `LocationSessionCoordinator.accept` | Requires the current `pendingRequest` and the current generation; returns `noPendingRequest` or `staleGeneration` otherwise. | **V** (existing transition errors, `LocationSessionCoordinator.swift:~6–25`, `~166–238`) |
| The durable helper record | §3.8 check 6 accepts only the entry whose `request_id` and `session_generation` are current; older entries are never proof. | design (S3) |
| A connection a timed-out attempt was still opening | R1 waits for the open on the per-UDID lock and then closes it. In v2 the helper also tags each cached connection with the generation of the attempt that opened it, and refuses `set_location` with `stale_connection` when the request's generation is different (§3.7 rule 7). | lock **V**; tag design (S3) |
| A `LocationBridgeEvent` (for example a held process exit) from an older generation | Ignored by the coordinator, logged, never counted as a new loss of the current session. | design (S5) |

A rejected late reply never sets the location `active`, never ends the current attempt early, and never resets the budget.

**Burst.** Every delay starts when the previous attempt's release is confirmed:

```
PF   preflight (PF0–PF2) of the existing session
       ├─ pass  ─────────────────────────── recovery cancelled; nothing closed or opened; stability window starts
       └─ fail  ── release R1–R3 of the existing connection — must confirm (R4 → recovery stops)
                   (no connection held, the later-burst case, or helper exited: release already confirmed)
P1   preferred attempt 1 — starts as soon as the release confirms (no delay)
     ── P1 released ── wait 1 s
P2   preferred attempt 2
     ── P2 released ── wait 2 s
P3   preferred attempt 3
     ── P3 released ── wait 4 s ── then the alternate phase, only if the alternate is eligible now
A1   alternate attempt 1
     ── A1 released ── wait 1 s
A2   alternate attempt 2
     ── A2 released ── wait 2 s
A3   alternate attempt 3
     ── A3 released ── burst ends
```

- The burst ends at a preflight pass, at the first validated receipt (success), when A3 is released, after P3 when the alternate is not eligible, at R4, or on a cancel.
- There is no random jitter (OA1). L1's ±25 % jitter is dropped.
- A successful preferred attempt ends the burst, so the alternate is never tried while the preferred one can succeed.
- The mirror also holds: once the alternate phase has started, a failed alternate attempt never goes back to the preferred phase within the same burst. The preferred transport is tried again only in the next burst (review suggestion 2).
- Before every attempt, the coordinator rechecks the latches, a pending Clear or Quit, and the budget deadline (§3.5). A cancel during an attempt stops it at its next step boundary and still runs the release steps. Nothing new is sent after the cancel.

**Maximum burst duration.** This is a bound for the specified sequence, computed with every step reaching its Swift bound and every release needing R1 + R2 + R3. **It holds only with the mount-once invariant (OA11).** It is **not** a guarantee that every recovery finishes within it. It also assumes the helper keeps to its own bounds (F16) and that R3 finishes within its assumed 15 s (**A**, §3.3 release table). It does not include the wait between bursts (§3.3, `AutoReconnectSchedule`).

| Item | Seconds |
|---|---|
| Preflight PF1 `connection_status` | 8 |
| Preflight PF2 `set_location` (only when PF1 said connected) | 12 |
| Release after a failed preflight: R1 + R2 + R3 = 8 + 8 + 15 | 31 |
| First attempt on a transport in a burst (mount allowed): 40 + 13 + 130 + 12 + release (8 + 8 + 15) | 226 |
| Second or third attempt on that transport (no second mount, OA11): 40 + 13 + 12 + release (8 + 8 + 15) | 96 |
| Preferred phase: 226 + 96 + 96, plus delays 1 + 2 | 421 |
| Delay before the alternate | 4 |
| Alternate phase: 226 + 96 + 96, plus delays 1 + 2 | 421 |
| Attempts and delays: 421 + 4 + 421 | 846 |
| **Maximum burst: 8 + 12 + 31 + 846** | **897 s (14 min 57 s)** |

The 897 s case is the one where PF1 reports connected, PF2 times out, the release needs all three steps, and every attempt then reaches every bound. In the later-burst case (PF1 finds no connection) the preflight costs at most 8 s and confirms the release itself, so that burst is at most 8 + 846 = 854 s. Without the mount-once invariant, the attempts and delays alone could take 6 × 226 + 10 = 1,366 s (22 min 46 s), or 1,417 s with the preflight and its release. In practice an ineligible attempt takes no time, a connect to a phone that is not there fails within the helper's 30 s bound, and a release of a dead connection confirms at R1 within a second. How long bursts really take is measured in D10 and D11 (owner permission required).

**Where the existing wait schedule fits** (`AutoReconnectSchedule`, unchanged values):

- **Burst 1** starts immediately at the loss event, as today.
- **Burst k+1** starts at the earliest of:
  - a wake signal, once the spacing since burst k ended has passed (spacing 20 → 40 → 80 → 160 → 300 s);
  - a `tunnelLive` signal, which skips the spacing (existing behavior);
  - the fallback timer: 60 → 120 → 240 → 300 s after burst k ended.
- Wake signals by preference:
  - **Wi‑Fi preferred**: usbmux USB ∪ usbmux Network ∪ Bonjour (existing).
  - **USB preferred**: usbmux USB ∪ usbmux Network only. Bonjour never wakes a USB-preferred recovery (F11, OD4).
- Without any signals, the schedule reaches its 30-minute deadline at about burst 8 or 9, so both bounds matter.

### 3.4 Wait state between bursts

- The RemotePairing advert browser stays armed while recovery waits (existing `updateRemotePairingBrowsing`).
- The Bonjour transport refresh keeps serving the awaited device (existing `awaitedReconnectDeviceID`).
- No helper command runs while recovery waits.

### 3.5 Budget, exhaustion and manual retry (OD1, OD3)

**Anchor**: the time of the original loss event. Burst count and the 30-minute window both start there.

**Repeated losses (OA3)**: a recovery closes its budget only when the new session has been **stable for 60 continuous seconds**. Stable means all of these held for the whole 60 s:

- the application state has stayed `.active` on a receipt that passed §3.8 for the **current** generation;
- no loss event arrived (`LocationSessionLossEvent`, health failure, or helper exit);
- no handoff, Clear or Stop happened.

A tunnel or helper connection that only reports connected does not count; the stability clock starts at the validated receipt, which may be a preflight pass (§3.3, OA14). A loss inside the 60 s continues the **same** budget: the same anchor, the same burst count. So a flapping link cannot earn unlimited budgets, and a connection that keeps passing the preflight while its health checks keep failing uses up bursts instead of looping (OA15). A loss after the 60 s starts a new budget anchored at that loss.

For a tunnel with no location held (OA4), no receipt exists. Its stability window starts at a successful helper DVT probe and holds only while every later 2 s health probe passes (§1.2).

**Deadline**: no new preflight and no new attempt starts after the deadline. A preflight or attempt already in flight finishes within its own bounds (a preflight with its release at most 8 + 12 + 31 = 51 s; an attempt with its release at most 226 s, §3.3), and its result counts: an acknowledged reapply is still a success. All automatic activity has therefore stopped no later than **30 min + 226 s** after the anchor.

**Exhausted state** (`RecoveryStatus.stopped`):

- No `connection_status` preflight, `connect_device`, `set_location`, DDI mount or helper replacement is started, and the RemotePairing advert browser is disarmed. The ordinary 2 s health probe of a tunnel that is still running is not part of recovery and is unchanged.
- `awaitedReconnectDeviceID` is cleared, so the Bonjour transport refresh returns to its ordinary gate (`DeviceStateManager.shouldBrowseBonjour`).
- **Passive observation**: the ordinary discovery and status polling that runs anyway (5 s status poll, 120 s discovery) keeps updating the eligibility chips. When the phone is visible again, the notice may say "iPhone visible again — press Retry", and nothing more happens automatically.
- Location state: `application = .uncertain(lastReceipt, "Recovery stopped")`. The desired coordinate and the last receipt are kept. Connection state: `.failed("Recovery stopped")`. Movement state: `.idle`.
- GUI: **Recovery stopped**, the reason (the last eligibility or attempt error for each transport), and a **Retry** button.

**Explicit actions after exhaustion**:

| Action | Effect on recovery |
|---|---|
| **Retry** (new) | Lifts the exhausted state and starts **a new bounded budget** anchored at the press: 10 bursts and 30 minutes, preferred first, then alternate. It does not lift the Stop latches. If the user pressed Stop earlier, Retry is unavailable and Start is the action to use. |
| **Reapply location** (existing, §7.3 controls) | One injection over the **live** connection. It never starts, restarts or stops a connection, and does not start a budget. Without a live connection it says so and offers Retry. It lifts only the location latch (existing). |
| **Start / Reconnect tunnel** (existing) | An explicit preferred-only connect (existing "no fallback" semantics). It lifts the latches (existing) and does not start a budget. The location is not reapplied automatically after an explicit Start, matching the existing rule after a restart. The user presses Reapply. |
| **Move** (existing) | An explicit apply over the preferred connection (existing). It clears the exhausted state. |

### 3.6 Eligibility per direction (OD4, OD5)

| Direction | Eligible when | Otherwise the GUI says |
|---|---|---|
| USB (preferred or fallback) | usbmux lists the UDID as **USB** (`usbDirectDeviceIds`) | "USB fallback unavailable: no cable detected." |
| Wi‑Fi as **preferred** | usbmux lists it as **Network**, **or** (Bonjour advertises it **and** a RemotePairing record `remote_<UDID>.plist` exists, `DeviceManager.discoverKnownRemotePairingDevices`, `:~930`). These are the existing proven lanes. | "Wi‑Fi unavailable: device not reachable." |
| Wi‑Fi as **fallback** (USB preferred), initial rollout | usbmux lists it as **Network** only. The Bonjour-only lanes (remote pairing, mobdev2) are **not eligible** (OD4). | "Wi‑Fi fallback unavailable: device not reachable." |
| Any transport, pairing | The lockdown or RemotePairing handshake must succeed **without pairing** (§3.7). A not-paired / no-record failure marks that transport **not prepared** for the rest of the budget. | Wi‑Fi: "Wi‑Fi unavailable: this Mac has no valid Wi‑Fi pairing for the iPhone. Connect it by USB and use Prepare for Wi‑Fi." USB: "USB unavailable: the iPhone has not trusted this Mac. Connect, unlock and press Start." |

Being visible makes a transport eligible for an attempt. It never makes it connected. Only a validated receipt does.

**A**: a usbmux Network route can be opened without a RemotePairing record, using only the host's lockdown pairing. Settled by D6/D7. If that is wrong, the Wi‑Fi-fallback rule adds "and a pairing record exists".

### 3.7 Helper: enforcing and measuring the transport (ER2, ER3, OD5)

New request fields on `connect_device`, `set_location`, `clear_location`, `connection_status`, `ddi_status` and `ddi_mount`:

- `requested_transport`: `"USB"` or `"Network"`. `connection_type` keeps its v1 meaning for v1 decoders.
- `enforce_transport`: `true`. Every v2 request sends it. There is no unenforced v2 connection.
- `pairing`: `"never"` or `"allowed"`, chosen by these rules (OD5, OA5):
  - **Automatic recovery**, every attempt and every step (including the DDI steps): always `"never"`.
  - **An explicit, user-started Start or Move, with no location held on that device**: `"allowed"`. This keeps today's behavior, where a first connection over USB can bring up the Trust prompt.
  - **An explicit Start or Move while a location is held on that device**: `"never"` first. If the helper answers `not_paired`, the app first runs the release steps R1–R3 for anything that refused attempt left behind (it normally opened nothing, because pairing fails before a connection exists), and only **then** shows the dialog (OA10). The dialog keeps the held-location warning, in the same shape as the existing Prepare for Wi‑Fi confirmation (§7.3): "Pairing talks to the iPhone and might end the location it holds." The choices are **Pair Now** and **Cancel**.
    - **Pair Now** is the user's explicit consent. It repeats that one explicit action once with `"allowed"`.
    - **Cancel** has no side effects: it sends no command at all, no pairing and no connection, and it leaves the held location, the saved preference and the active connection as they were. Because the release ran before the dialog, Cancel has nothing left to close.
    - If R4 is reached before the dialog (the release cannot be confirmed), the dialog is not shown; the action fails with "Couldn't close the device connection", and nothing else is sent.
  - Nothing else ever sends `"allowed"`. Pairing is never started silently, and no confirmation is bypassed.
  - The 10 Hz movement pipeline only reuses an open connection (`ensureDeviceConnection` returns early for the current session, `PersistentLocationBridge.swift:~2534`, **V**), so per-tick commands never reach the pairing decision.

Lane eligibility and enforcement per requested transport, initial rollout:

| Lane | `USB` request | `Network` request | How the transport is enforced and measured |
|---|---|---|---|
| 1 userspace tunnel | yes | yes | Inside the open, under `_USBMUX_PROVIDER_SWAP_LOCK`, the helper replaces `userspace_tunnel.create_using_usbmux` with a wrapper that passes `connection_type=<requested>` and `autopair=(pairing == "allowed")`, and records the lockdown it returned together with `lockdown.service.mux_device.connection_type`. The tunnel is opened with **`remotepairing_fallback=False`, always** (A3, see "Lane‑1 fallback invariant" below). **A**: the lane still applies the location on the device with this wrapper (it was live-proven only in its exact CLI form, 2026-10-31). Settled by D5 before stage S3 merges. |
| 2 usbmux direct | yes | yes | `create_using_usbmux(connection_type=<requested>, autopair=...)`, then the same `mux_device` read. |
| 3 preferred RSD (legacy lane: iOS 17.0–17.3 and unusual setups) | **no** | **no** | Its actual medium cannot be measured or enforced yet (**A**), so it is excluded from automatic recovery (OA6) **and from explicit Start and Move** (OA9), until its transport can be enforced and measured. It is never labelled USB or Wi‑Fi. Consequence: see "Phones on iOS 17.0–17.3" below. |
| 4 remote pairing | no | yes, **only when Wi‑Fi is preferred** | Wi‑Fi by construction (Bonjour, RemotePairing). Evidence `bonjour_lane`. Pairing never: autopair is off in its swapped provider. |
| 5 mobdev2 | no | yes, **only when Wi‑Fi is preferred** | Wi‑Fi by construction (mobdev2 TCP lockdown). Evidence `bonjour_lane`. |

Rules:

1. A lane that measures a medium other than the requested one closes what it opened, records `transport_mismatch`, and the next lane is tried. If no lane matches, the result is `transport_not_enforced`, and **no location command is sent**.
2. A measured `unknown` on an enforced request is a failure, not a success.
3. **Cached connection**: if the helper already holds a connection for the UDID whose measured transport differs from the request, it **refuses** with `transport_mismatch_cached` and does **not** reuse it. Swift then performs the handoff (§3.9). Today the cache is reused whatever the hint (F2).
4. **Pairing never**: the lockdown and RemotePairing handshakes run with autopair off. A not-paired error is returned as `not_paired` with no retry, and Swift marks that transport "not prepared" (§3.6). Every lane, and the lane wrappers the helper installs, take the pairing value from the request; none keeps a hard-coded `autopair=True` (F12).
5. Each response carries `measured_transport` (`USB` / `Network` / `unknown`), `transport_evidence` (`usbmux_mux_device` / `bonjour_lane` / `none`), `actual_channel`, `endpoint_class` and `requested_transport`.
6. **No second device channel** (F15, OA12): the Developer Disk Image steps go through the helper's enforced connection only, in recovery **and** in explicit Start and Move. The CLI `mounter` subprocess path and its mobdev2 fallback select the device by UDID only, so they cannot show which transport they used. They are removed from every connection path until they can enforce and verify the transport. When the helper cannot answer the disk-image check during a Move, the Move fails with a message ("PathChanger couldn't check whether the iPhone is ready for location. Press Move again, or reconnect.") instead of falling back to the CLI. This is a behavior change for explicit Move with some regression risk; it is its own stage (S2b, §10).
7. **Generation-tagged connections** (A2): each cached connection records the `session_generation` of the attempt that opened it. `set_location`, `ddi_status` and `ddi_mount` with a different generation are refused with `stale_connection` and send nothing to the device. A connection opened by an attempt Swift already gave up on can therefore never carry a later attempt's location; R1 closes it.
8. **No implicit open on the preflight** (OA14): a `set_location` with `require_existing_connection: true` is refused with `not_connected`, and sends nothing, when the helper holds no cached connection for the UDID. Without this rule the helper's `set_location` would open a new connection (`_get_or_create_service`, `location_bridge.py:~1282–1288`, **V**), and PF2 would become an unreleased replacement attempt. Only the preflight sends this flag.

**Lane‑1 fallback invariant (A3).** The lane‑1 wrapper must open `UserspaceRsdTunnel(serial=udid, autopair=..., remotepairing_fallback=False)`, never with `True`.

*Why* (upstream source, pymobiledevice3 11.49.1, `remote/userspace_tunnel.py:~640–690`, **V**): `_create_no_root_tunnel_provider` first opens a lockdown with `create_using_usbmux` and tries the CoreDeviceProxy tunnel over it. On a phone without CoreDeviceProxy (iOS before 17.4), it closes that lockdown. With `remotepairing_fallback=True` it then browses Bonjour for a RemotePairing service and returns a tunnel to it, together with `lockdown=None`. That tunnel runs over Wi‑Fi, while the only medium the wrapper measured was the usbmux lockdown's, which can be USB. The helper would then report `USB` for a session that actually runs over Wi‑Fi. With `remotepairing_fallback=False`, the same phone raises `UserspaceTunnelUnavailableError` instead (same lines), and the lane fails cleanly.

Today the helper passes `False` in lane 1 and in the mobdev2 lane (`location_bridge.py:~783`, `~989`, **V**); only the remote-pairing lane's own swapped provider runs with `True` (`:~1209`), and that lane is Wi‑Fi by construction. The exposure is therefore one future edit away, so it becomes an enforced and tested rule:

- The wrapper passes `remotepairing_fallback=False` explicitly; it never relies on a default.
- A measurement counts only when the provider came from **the measured lockdown**: `_create_no_root_tunnel_provider` must have returned a non-`None` lockdown that is the same object the wrapper measured. A `None` lockdown, or a different one, is `transport_mismatch`, and nothing is sent.
- Tests (§8, P layer): a fake upstream that takes the pre‑17.4 path proves that lane 1 raises and reports `transport_not_enforced` (no Bonjour browse, no `set_location`); a fake that returns `lockdown=None` proves it is classified `transport_mismatch`; and a source-level test fails if any lane‑1 or mobdev2 construction passes `remotepairing_fallback=True` or omits the argument.
- Lanes 4 and 5 keep `bonjour_lane` evidence and are only ever used for a `Network` request (rule table above), so the remote-pairing lane's `True` cannot produce a USB label.
- On iOS 17.4 and later, the CoreDeviceProxy tunnel runs over the same lockdown that was measured, so the measurement holds there (review A3; the device check is D6). On iOS 17.0–17.3, lane 1 always fails under this rule.

**Phones on iOS 17.0–17.3 (consequence of A3 and OA9, Suspected; D9).** Lane 1 fails on them by the A3 invariant, and lane 3 is excluded everywhere (OA9). Lane 2's own docstring says it raises `InvalidServiceError` when the developer command needs a tunnel (`location_bridge.py:~804–811`, **V**), which is expected on iOS 17. So over **USB** these phones probably have **no** working lane, for explicit actions and recovery alike. Over **Wi‑Fi**, lanes 4 and 5 remain when Wi‑Fi is the Preferred Connection. The GUI must say so plainly rather than show a generic connection error: "This iPhone's iOS version can't be connected over USB yet. Update to iOS 17.4 or later, or use Wi‑Fi." Whether lane 2 or the Wi‑Fi lanes really work on such a phone is unknown until D9 runs.

### 3.8 Protocol version, compatibility, receipt validation (ER4)

**Version**: `protocol_version` goes from 1 to **2**, in the hello reply and in the helper record (`location_bridge.py:~1548`; Swift `ManagedLocationHelperRecord.supportedProtocolVersion`, `PersistentLocationBridge.swift:~532`). Swift and Python change in the same commit, and their parity is a review gate (AGENTS.md "Python bridge").

**Record format, v2**: each `active_sessions[]` entry gains `requested_transport`, `measured_transport` and `transport_evidence`. It also keeps writing `physical_transport` with the requested value, only so a v1 decoder can still read the record. A v1 build then sees the same semantics it has today, so no new false claim is introduced. The v2 Swift code never reads `physical_transport`.

**Compatibility rules**:

| Situation | Behavior |
|---|---|
| A v1 helper (an earlier build) is found running | The existing path already applies (V): `buildDifferences` reports `protocol_version`, the helper is replaced (`PersistentLocationBridge.swift:~536–565`, `~1238–1252`), and its held sessions become inherited sessions. |
| A v1 record's or v1 inherited session's location | It may supply the **desired coordinate only** (the existing `reapplyInheritedHeldLocation` path, `PathChangerApp.swift:~3651`). It is **never** proof of transport or of an active location. The active transport shows **Unknown** and the location state **uncertain** until a **v2 current-generation receipt** arrives. `adoptHeldSession` (`LocationSessionCoordinator.swift:~501`) refuses v1-derived receipts as `.active`. |
| A v2 record with `measured_transport` = `unknown` or `transport_evidence` = `none` | Treated like v1: the coordinate can be reused, nothing else. |
| A v2 app with a missing or invalid record field | It refuses (existing `invalidResponse` pattern) and the location state is uncertain. |
| A v1 app that finds a v2 helper (rollback) | The existing v1 mismatch path replaces the helper (V). The location ends and a reapply is needed (§10 rollback). |

**Receipt validation** (Swift: `DevLocationBridge` receipt checks `:~492`, `~866`; `PersistentLocationBridge.confirmDurableApplication` `:~2806–2830`). A location acknowledgement **proves "active on transport T"** only when **all** of these hold:

1. `protocol_version` = 2;
2. its `request_id` equals the pending request, and its `session_generation` equals the coordinator's **current** generation (for a preflight PF2, the existing session's generation, which the preflight does not increment, §3.3);
3. `measured_transport` = the attempt transport = T, and `transport_evidence` ≠ `none`;
4. `actual_channel` is supported and consistent with `endpoint_class` (existing);
5. the coordinate matches (existing);
6. the durable helper record agrees on all of the above (existing check, extended to the measured fields).

If any check fails, the receipt is rejected, the location state is uncertain, and the attempt is failed. A receipt from an older generation never proves anything after a reconnect or handoff (§7.1, existing rule, kept). A receipt or reply that arrives after its attempt has ended (a late completion) is rejected by check 2 and by the other points in §3.3 "Late replies from older attempts are rejected"; it is logged and changes no state.

### 3.9 Handoff (ER5)

The same sequence applies to every handoff:

1. **Cancel movement.** The loss already cancelled the engines (`handleLocationSessionLoss`, `PathChangerApp.swift:~3340–3360`). Switch back is offered only while movement is idle.
2. **Mark the location uncertain.** `application = .uncertain(lastReceipt, "Switching to <T>")`; connection `.reconnecting`.
3. **Close the old connection** with the release steps R1–R3 (§3.3), awaited, through the existing `helperStop` serialization (`TunneldManager.swift:~1286–1305`). If none confirms (R4), the handoff stops and recovery goes to the exhausted state, and nothing is opened. Closing a dead connection is a no-op. Closing a live one ends the held location (held-session semantics, AGENTS.md); that is the gap, and it is reported.
4. **Bump the generation** (`LocationSessionIdentity.generation &+ 1`, existing). Any reply from the closed connection's generation is rejected from here on (§3.3).
5. **Open the new connection** with `requested_transport` = T and enforcement on (§3.7).
6. **Prepare** (DDI) and **reapply** the desired coordinate once.
7. Report **active on T** only after a receipt that passes §3.8.

If step 5 or 6 fails, the location stays uncertain and the policy decides the next attempt.

### 3.10 Failback: manual Switch back (OD2)

- The **Switch back to <Preferred>** action is shown when **all** of these hold:
  - the active transport ≠ the Preferred Connection;
  - the preferred transport is eligible (§3.6);
  - movement is idle;
  - no Clear, Stop or handoff is in flight.
- It asks first: "The location pauses while PathChanger switches to Wi‑Fi, and is applied again when Wi‑Fi acknowledges it." The choices are **Switch Back** and **Cancel**. Cancel changes nothing.
- It runs §3.9 to the preferred transport: one preferred burst phase (3 attempts). If that fails, it makes one alternate phase back. If that fails too, a normal bounded recovery starts with a **new budget** anchored at the press (the loss was caused by the handoff, not by a wish to stop).
- **Automatic failback is disabled** (a `TEMPORARY:`-marked constant, removed after D2 validates the gap). The coordinator code for it is not written in this program.

### 3.11 User intent and cancellation (ER6)

| Event | Effect |
|---|---|
| Stop Tunnel / Stop Reconnecting | Existing latches are set. The coordinator cancels its task and waits until it has unwound. No attempt follows until an explicit Start, Move, Reconnect tunnel or Reapply. |
| Clear | Cancels recovery and awaits it (existing producer drain, `PathChangerApp.swift:~1551`). Sets the location latch (existing). |
| Quit | Cancels recovery, waiting at most `quitReconnectWaitLimit` (existing, `:~3916–3930`). |
| A movement Stop | Does not affect recovery. |
| Another phone selected | Cancels recovery for the lost phone (existing for L3, `:~3545`). |
| Preference changed during recovery | Through the ER1 paths only. With a location held, the existing Switch Now confirmation applies. After Switch Now, the coordinator cancels its current attempt and restarts the policy with the **new** preference and the **same** budget anchor. The coordinator never writes the preference. |
| Recovery succeeds | Movement stays `.idle` and is never restarted (existing, F10). |

### 3.12 Concurrency invariants (ER7)

1. At most one coordinator `Task` exists. `TunnelAutoReconnector` keeps its pure policy types but loses its `run` loop. The `AppState` loops L1 and L2 are removed; L4 is removed.
2. At most one helper connect or injection is in flight per device. Four guards enforce it together:
   - the **injection slot** (§3.3), held from an attempt's or preflight's first helper command until its release is confirmed (or, for a preflight, until its pass); a Swift reply timeout never frees the slot on its own, only a confirmed release does;
   - the coordinator's single `pendingRequest`;
   - the helper's **per-UDID lock** (`location_bridge.py:~416–420`, `~466`, `~675`, **V**);
   - §3.7 **rule 7** (generation-tagged connections: a `set_location`, `ddi_status` or `ddi_mount` for another generation is refused with `stale_connection`) and §3.7 **rule 8** (`require_existing_connection`: the preflight's PF2 can never open a new connection, so it can never become a second, unreleased connection beside an attempt's).
3. Explicit user operations (Move, Reapply, Clear, Start, Reconnect tunnel, Switch back) first `await coordinator.stop(reason:)`, which cancels the coordinator and waits for it to finish. This is the existing `stopAutomaticReconnect` pattern, `:~3910`.
4. Each loss cause produces exactly one loss event (fixes F13).
5. Every retry is bounded: within a burst (§3.3), across bursts (§3.5), and explicit Start's own bounded visibility wait (existing).

### 3.13 What the GUI shows

These are surface texts in `OrganicChrome.swift`, `SettingsView.swift` and the `ContentView.swift` notice; not in `SimulationView.swift`:

- **Preferred: Wi‑Fi** (from Settings).
- **Active: USB (fallback)** / **Wi‑Fi** / **Unknown** / **None**. Shown only from the measured transport (§3.8).
- Recovery lines, for example: "Reconnecting on Wi‑Fi (attempt 2 of 3)…", "Trying USB fallback…", the §3.6 unavailability texts, and "Recovery stopped — press Retry."
- Recovery never claims the location is active (§4.2) before a §3.8-valid receipt.

### 3.14 Out of scope

- Automatic failback.
- Bonjour-only fallback when USB is preferred.
- The Wi‑Fi rows in the USB-mode device list (proposed for Part D, as an annotated row that cannot be selected as USB).
- The 10 Hz movement pipeline, map code, and the daemon, which stays removed.
- `PrivilegedTunnelCommand` and `TunnelStartPolicy` are kept and unchanged; recovery never calls them and never elevates.

---

## 4. State-transition diagram

```mermaid
stateDiagram-v2
    [*] --> Connected
    Connected --> Preflight: unexpected loss (startsAutomaticRecovery)\nsame budget if < 60 s stable (§3.5), else a new one
    Connected --> Stopped_by_user: Stop / Clear / Quit
    Preflight --> Connected: preflight pass (§3.3, §3.8): recovery cancelled,\nnothing closed or opened, stability window starts
    Preflight --> Preferred: preflight failed or skipped, and the release is confirmed\n(incl. no connection held: the later-burst case)
    Preflight --> Exhausted: release not confirmed (R4), or deadline reached
    Preferred --> Connected: validated receipt (§3.8) on preferred
    Preferred --> Preferred: attempt failed and its release confirmed, attempts < 3\n(then wait 1 s, or 2 s)
    Preferred --> Alternate: P3 released, wait 4 s, alternate eligible
    Preferred --> Waiting: P3 failed and alternate ineligible
    Alternate --> ConnectedOnFallback: validated receipt on alternate
    Alternate --> Alternate: attempt failed and its release confirmed, attempts < 3\n(then wait 1 s, or 2 s)
    Alternate --> Waiting: A3 failed
    Waiting --> Preflight: wake signal after spacing / tunnelLive / fallback timer\n(budget left)
    Waiting --> Exhausted: 10 bursts used or 30 min elapsed
    Preferred --> Exhausted: deadline reached before next attempt, or close not confirmed (R4)
    Alternate --> Exhausted: deadline reached before next attempt, or close not confirmed (R4)
    ConnectedOnFallback --> Handoff: user Switch back (movement idle, preferred eligible)
    ConnectedOnFallback --> Preflight: loss on fallback (same budget if < 60 s stable, else new)
    Handoff --> Connected: validated receipt on preferred
    Handoff --> ConnectedOnFallback: preferred failed, back on alternate validated
    Handoff --> Preflight: both failed -> new bounded budget
    Handoff --> Exhausted: release not confirmed (R4)
    Exhausted --> Preflight: Retry (new budget)
    Exhausted --> Connected: Reapply over a live connection / Move / Start + Reapply
    Preflight --> Stopped_by_user: Stop / Clear / Quit / other phone selected
    Preferred --> Stopped_by_user: Stop / Clear / Quit / other phone selected
    Alternate --> Stopped_by_user: Stop / Clear / Quit / other phone selected
    Waiting --> Stopped_by_user: Stop / Clear / Quit / other phone selected
    Handoff --> Stopped_by_user: Stop / Clear / Quit
    Stopped_by_user --> Connected: explicit Start / Move / Reconnect / Reapply
```

Rules the diagram does not draw (A2, OA13, OA14):

- **Every** burst (after a loss, a wake or Retry) begins in Preflight. P1 starts only when the preflight has ended with a confirmed release. If the release cannot be confirmed (R4), recovery goes to Exhausted: no next attempt, no new injection, no claim that the location is active.
- A preflight pass counts as one of the 10 bursts (OA15), and a loss inside the stability window that follows it returns to Preflight with the **same** budget.
- Every self-transition (Preferred → Preferred, Alternate → Alternate) and every Preferred → Alternate step happens only after the failed attempt's release is confirmed; a Swift timeout alone never triggers one.
- Handoff runs no preflight (the user asked for the switch); it releases with R1–R3 first.
- A reply that arrives for an attempt or preflight that has already ended triggers no transition (§3.3, §3.8).

Location state in each recovery phase:

| Phase | Application | Connection |
|---|---|---|
| Preflight, Preferred, Alternate, Waiting, Handoff, Exhausted | `.uncertain(lastReceipt, reason)` | `.reconnecting` (or `.failed` while Waiting and Exhausted) |
| Connected, ConnectedOnFallback | `.active(receipt)`, only after §3.8 | ready |

Movement is `.idle` in every recovery phase.

## 5. Failure-state matrix

All rows: the Preferred Connection does not change, the desired coordinate and last receipt are kept, and nothing elevates privileges.

| Case | Detection | Action | Connection / Application / Movement | Message |
|---|---|---|---|---|
| Preferred transport unavailable | Eligibility false, or the attempt fails | P1–P3, then the alternate if eligible | reconnecting / uncertain / idle | "Reconnecting on <preferred>…" |
| Alternate unavailable | Alternate eligibility false after P3 | End the burst, then wait | failed / uncertain / idle | §3.6 text, e.g. "USB fallback unavailable: no cable detected." |
| Both unavailable | Both ineligible | Wait for signals; budget applies | failed / uncertain / idle | both §3.6 texts |
| Device disconnect (cable pulled, Wi‑Fi lost, phone locked) | Health 3×2 s, `selectedDeviceLost`, or `heldProcessExited` | Exactly one loss event (F13), then the preflight, then the policy | reconnecting / uncertain / idle | "Connection lost — reconnecting…" |
| Existing session still works | Preflight PF1 connected and PF2 passes every §3.8 check (OA14) | Recovery cancelled; nothing closed or opened; the burst counts toward the 10; stability window starts | ready / active / idle | "Connection checked — the location is still applied." |
| Preflight probe timed out | PF1 `connected: false` because the probe timed out (the helper keeps the connection) | Check failed. Release R1–R3, then P1. R4 → recovery stops. | reconnecting / uncertain / idle | generic reconnecting text |
| Preflight reapply failed or timed out | PF2 refused, mismatched, or no reply in 12 s (the same bound as the "Acknowledgement timeout" row) | Check failed. Release R1–R3, then P1. A late PF2 reply is rejected. | reconnecting / uncertain / idle | generic reconnecting text |
| No connection held at preflight (later burst) | PF1 reports no cached connection | Release already confirmed; PF2 skipped; P1 | reconnecting / uncertain / idle | generic reconnecting text |
| Helper exited, or only a v1 record | PF0 | Preflight skipped. Helper exited: release confirmed. v1: release R1–R3 (the v1 replacement path). | reconnecting / uncertain / idle | generic reconnecting text |
| Pairing failure | Helper `not_paired` (pairing never) | That transport becomes **not prepared** for this budget; no retry on it | as the row above | §3.6 pairing texts → Prepare for Wi‑Fi / Start |
| Transport not enforceable | Helper `transport_not_enforced` / `transport_mismatch` | Attempt failed; no `set_location` sent | reconnecting / uncertain / idle | "Couldn't confirm the connection uses <T>." |
| Acknowledgement timeout | No `set_location` reply within 12 s (the helper's own 10 s bound has already expired, F16). Applies to an attempt's step 4 and to the preflight's PF2 (§3.3), which use the same bound. | Attempt failed, outcome unknown. The connection is closed **unconditionally** with R1–R3 (§3.3), also when the next attempt is on the same transport, and the next delay starts only after the close is confirmed. The injection slot is given back only then. A late reply or acknowledgement from this attempt is rejected (current request ID and generation required, §3.3, §3.8 check 2) and can never make the location active. For PF2, see also the row "Preflight reapply failed or timed out". | reconnecting / uncertain / idle | "The iPhone didn't confirm the location." |
| Close not confirmed | R1, R2 and R3 all fail to confirm (§3.3, R4), after an attempt, a failed preflight or before a handoff | No further attempt, no new injection, no active claim (OA13). Go to the exhausted state. | failed / uncertain / idle | "Recovery stopped: couldn't close the device connection. Press Retry." |
| Connect, DDI or command reply timeout | No reply within the step's Swift bound (§3.3) | Attempt failed, then release steps R1–R3 | reconnecting / uncertain / idle | generic reconnecting text |
| Receipt invalid (wrong generation, transport, request or coordinate) | §3.8 check fails | Attempt failed | reconnecting / uncertain / idle | logged; generic reconnecting text |
| DDI not mounted or mount fails | Helper `ddi_status` / `ddi_mount` (helper path only, §3.7 rule 6) | Attempt failed, then release. A mount runs at most once per transport per burst. | reconnecting / uncertain / idle | existing preparation text |
| Helper can't answer the disk-image check during an explicit Move | Helper `ddi_status` unavailable (no CLI fallback, OA12) | The Move fails; nothing else is sent | unchanged / unchanged / idle | "PathChanger couldn't check whether the iPhone is ready for location. Press Move again, or reconnect." |
| iOS 17.0–17.3 phone over USB | Lane 1 fails by the A3 invariant, lane 3 excluded (OA9), lane 2 needs a tunnel | Attempt fails with a specific reason; over Wi‑Fi the Bonjour lanes remain when Wi‑Fi is preferred | reconnecting or failed / uncertain / idle | "This iPhone's iOS version can't be connected over USB yet. Update to iOS 17.4 or later, or use Wi‑Fi." |
| Local Network blocked | `localNetworkBlocked` | Wi‑Fi not eligible for this budget; USB still eligible | as above | existing `localNetworkBlockedMessage` |
| User Stop / Stop Reconnecting | Latch | Cancel and await; no attempts | stopped / ended or uncertain (existing rules) / idle | existing stop texts |
| Clear during recovery | Clear | Cancel and await, then Clear (existing) | — / idle after a confirmed Clear / idle | existing |
| Quit during recovery | Quit | Cancel (wait ≤ 2 s) | — | — |
| Preference changed mid-recovery | ER1 path | Restart the policy with the new preference, same anchor | reconnecting / uncertain / idle | "Reconnecting on <new preferred>…" |
| Recovery exhausted | 10 bursts, or 30 min from the anchor (an in-flight attempt still finishes, ≤ 226 s) | Stop active attempts; observe passively | failed / uncertain / idle | **Recovery stopped** + Retry |
| Loss within 60 s of a recovery | Loss event before the 60 s stability window closes (§3.5) | Same budget, same anchor | reconnecting / uncertain / idle | "Connection lost again — reconnecting…" |
| Pairing needed on an explicit Start or Move while a location is held | Helper `not_paired` with pairing `never` (§3.7) | Release R1–R3 first, then ask (Pair Now / Cancel). Cancel sends nothing at all; Pair Now is explicit consent. R4 → no dialog, the action fails. | unchanged until the user chooses | "Pairing talks to the iPhone and might end the location it holds." |
| A loss while on the fallback | Same as a disconnect | New burst, preferred first | reconnecting / uncertain / idle | "Reconnecting on <preferred>…" |

---

## 6. File-by-file change plan

V = the current behavior is verified (§2). A = an assumption. D = a device test is needed (§11). Stage numbers refer to §10.

| File | Current behavior | Change | Evidence | Stage |
|---|---|---|---|---|
| `PathChanger/Core/ReliabilityManager.swift` | Holds `ReconnectionStrategy` (used), `CircuitBreaker`, the L4 loop, `ConnectionRecoveryState`, `SessionPersistence` (unused), `ErrorHandler` and `ErrorClassifier` (used), `USBFallbackManager` (dead) | S1: remove `SessionPersistence` and `USBFallbackManager`. S2: remove the L4 loop, `CircuitBreaker`, `ConnectionRecoveryState` and `ReliabilityStats`. Keep `ReconnectionStrategy`, `ErrorHandler`, `ErrorClassifier` and `TaskRecoverySleeper`. | V | S1, S2 |
| `PathChanger/Core/StateManagers/DeviceStateManager.swift` | Fixed-order `establishRecoverySession`; dead `preferUSBConnection`; `wirelessFailed` poll; double loss emission (F13) | S1: remove the `USBFallbackManager` wiring and `preferUSBConnection` (always false). S2: `connectionLost()` emits one event and no longer touches `ReliabilityManager`. S5: `establishRecoverySession(previous:transport:)` checks eligibility of the **given** transport and throws a typed reason; the ordering and branch 5 are removed; it publishes eligibility facts. | V | S1, S2, S5 |
| `PathChanger/Core/StateManagers/LocationSessionCoordinator.swift` | `recover` loops over a strategy | S5: one attempt per call (rebuild, prepare, reapply, validate), driven by the coordinator; the generation and receipt rules are kept; `adoptHeldSession` refuses v1/unknown-transport receipts as active (S3). | V; A (test-compatibility, §3.2) | S3, S5 |
| `PathChanger/Core/AutoReconnect.swift` | Policies, schedule and waiter; `TunnelAutoReconnector` run loop (L3) | The schedule and waiter are kept. S5: the `TunnelAutoReconnector` loop is removed (folded into the coordinator); `AutoReconnectPolicy` inputs feed the new policy. | V | S5 |
| `PathChanger/Core/Recovery/TransportRecoveryPolicy.swift` (new) | — | The pure policy (§3.2–3.6). | — | S4 |
| `PathChanger/Core/Recovery/TransportRecoveryCoordinator.swift` (new) | — | The single owner (§3.2, §3.12). | — | S5 |
| `PathChanger/PathChangerApp.swift` | Orchestrates L1/L2, `handleLocationSessionLoss`, latches, the `tunnelBecameLive` burst trigger, the stop paths | S5: these delegate to the coordinator; the `runAutomaticReconnect` body moves; latches and their set/lift sites are unchanged (F10). S6: per-attempt hint wiring. S7: Switch back. | V | S5–S7 |
| `PathChanger/Device/DeviceManager.swift` | `helperConnectTransport(for:)` = connection mode; `reconnectVisibleDeviceIDs` | S6: `helperConnectTransport` returns the coordinator's attempt transport during recovery and the preference otherwise; wake signals per §3.3. | V | S6 |
| `PathChanger/Device/PersistentLocationBridge.swift` | Protocol v1; `connection_type` = row/mode hint; durable-application check on `physical_transport` | S3: protocol v2; new request fields; parse `measured_transport` / `transport_evidence`; the record v2 decode; handling of v1 records (§3.8); extended `confirmDurableApplication`; typed errors `transportNotEnforced`, `transportMismatchCached`, `notPaired`. | V | S3 |
| `PathChanger/Device/DevLocationBridge.swift` | Receipt checks compare the hint transport (`:~492`, `~866`) | S3: compare the measured transport. | V | S3 |
| `PathChanger/Models/LocationSessionState.swift` | `LocationProviderAcknowledgement.physicalTransport` (hint) | S3: `measuredTransport: MeasuredTransport` (`.usb`, `.network`, `.unknown`) plus evidence. | V | S3 |
| `PathChanger/Device/TunneldManager.swift` | `connectHelper(mode:)`; `tunnelInfo.mode` from the mode; `adoptHelperConnectionIfPresent` uses the row label; health probe hint from `info.mode`; unused `startTunnel(mode:)` (F14) | S1: remove `startTunnel(mode:)` and its DocC examples. S3/S6: the tunnel info and adoption report the **measured** transport; the probe uses it. | V | S1, S3, S6 |
| `PathChanger/Device/TunnelHealthMonitor.swift` | `recommendUSBFallback` and `getHealthReport` are dead | S1: remove them, and their test asserts. | V | S1 |
| `PathChanger/Device/DeveloperDiskImagePreparer.swift` | Transport from `helperConnectTransport` (`:~119–127`); falls back to CLI `mounter` subprocesses with a mobdev2 retry (`runResolvingDevice`, `:~228–240`; F15); `helperStatus` can open a connection (`:~185–200`). Called from Move (`PathChangerApp.swift:~1999`) and the recovery burst (`:~3455`) only (**V**, search). | S2b: remove the CLI fallback and its mobdev2 retry from `ensureMounted` and the status check, for explicit Move and recovery alike (OA12); a helper that cannot answer fails the step with a message. S5: no extra open in recovery; the mount-once counter. S6: the attempt transport (through the same provider). | V | S2b, S5, S6 |
| `PathChanger/Device/DevicePreparationPlanner.swift` | `ddiMountStatusCommand`, `ddiMountCommand` and their `…Mobdev2Command` forms (`:~62–83`), used only by the preparer's CLI fallback (**V**, search) | S2b: removed with the fallback, after the caller search is re-run at that stage's base and recorded (ER9). They become unused only because of the S2b behavior change, so they go in S2b, not in the dead-code stage S1. | V | S2b |
| `PathChanger/Core/StateManagers/SimulationStateManager.swift` | `deviceNotFound` → `connectionLost()` (`:~194`) | S2: unchanged call; its effect becomes a single event. | V | S2 |
| `PathChanger/UI/ErrorDialogView.swift` | `ConnectionStatusBanner` (never instantiated) | S1: remove it. | V | S1 |
| `PathChanger/UI/OrganicChrome.swift`, `SettingsView.swift`, `ContentView.swift` | Recovery notice and the Stop Reconnecting control | S5: Recovery stopped and Retry. S6: the Active line and the eligibility texts. S7: Switch back and its confirmation. **`SimulationView.swift` is not touched.** | V | S5–S7 |
| `scripts/location_bridge.py` | Protocol v1; lanes ignore or partly honor the hint; autopair on; hint echoed as `physical_transport` | S3: v2; per-request enforcement and measurement (§3.7); the lane‑1 fallback invariant `remotepairing_fallback=False` with the measured-lockdown check (A3); pairing policy; refuse a cached mismatch; generation-tagged connections (rule 7); `require_existing_connection` (rule 8); record v2 fields; lane 3 excluded from recovery and from explicit Start and Move (OA6, OA9). New `scripts/tests/` (OA8). | V; A (lane‑1 wrapper keeps the live recipe: **D5**) | S3 |
| `PRODUCT_REQUIREMENTS.md` §7.4, `docs/superpowers/plans/2026-09-12-…md` hashes, `AGENTS.md` open items | §7.4 defers retry limits and failback to "the recovery design the owner approves" | S0: record the approved numbers, the failback rule and ER1–ER9 in §7.4; re-record the hashes per the plan's convention. | V | S0 |
| `Tests/PathChangerTests/*` | See §7 and §9 | Updated per stage. | — | all |

No `project.yml` change is needed for new Swift files: the app target's sources are `path: PathChanger` (recursive), and the tests use `path: Tests/PathChangerTests` (`project.yml:~27–33`, `~72–73`). **V** The wrapper is regenerated and `scripts/validate-xcode-wrapper.py` is run anyway in every stage that adds files.

---

## 7. Caller graph and test references, before any removal (ER9)

Each production reference was found by searching `PathChanger/**/*.swift`; test references by searching `Tests/**/*.swift` (counts are matching lines). **V**

| Symbol | Production references | Test references | Removal class |
|---|---|---|---|
| `SessionPersistence`, `PersistedSession` | Only its definition (`ReliabilityManager.swift:~557–607`) | none | dead → S1 |
| `ConnectionStatusBanner` | Only its definition (`ErrorDialogView.swift:~359–435`); never instantiated | none | dead → S1 |
| `TunnelHealthMonitor.getHealthReport()` | Only its definition (`:~351`) | none | dead → S1 |
| `TunnelHealthMonitor.recommendUSBFallback` | Set at `:~318`, `~331`, `~340`, `~379`; read only by `getHealthReport` (`:~370`) | `TunnelHealthMonitorTests.swift` (3 lines) | dead → S1 (the test asserts are removed with it) |
| `USBFallbackManager` | Defined in `ReliabilityManager.swift:~758–813`; owned by `DeviceStateManager` (`:~84`, `~174`, `~182`); `$isUSBConnected` sink (`:~319`); `$preferUSB` → `preferUSBConnection` (`:~326–327`); `wirelessFailed`/`wirelessRestored` (`:~392–396`); `AppState.usbFallbackManager` forwarder (`PathChangerApp.swift:~817`) | none | dead: `usbConnected()` is never called, so `isUSBConnected` and `preferUSB` stay false (**V**) → S1 |
| `DeviceStateManager.preferUSBConnection` | Read only at `establishRecoverySession:~475` (always false) | none | dead → S1 |
| `TunneldManager.startTunnel(mode:)` | Only its definition and DocC examples (`:~424`, `~450`, `~506`, `~857`) | to be checked by search in S1 | dead, and a hazard for ER1 → S1 |
| `ReliabilityManager.startReconnection`, `connectionLost`, `retryNow`, `cancelReconnection`, `resume`, `suspend` | `DeviceStateManager.connectionLost` → `reliabilityManager.connectionLost` (`:~528`); `connectionEstablished` (`:~238`, `~517`); `ConnectionStatusBanner` buttons (dead) | `ReliabilityManagerTests.swift` | **not dead**: it emits the second loss event (F13) and refreshes devices → **behavior** change → S2 |
| `CircuitBreaker`, `CircuitBreakerStats`, `ReliabilityStats`, `circuitBreakerOpen`, `persistentFailureDetected` | Used only inside the L4 loop | `ReliabilityManagerTests.swift` (12 + 4 + 2 lines), `ConstantsTests.swift` (1) | goes with L4 → S2 |
| `ConnectionRecoveryState` | `ReliabilityManager.recoveryState`; `DeviceStateManager.recoveryState` (`:~74`, `~309–314`); `AppState.recoveryState` (`PathChangerApp.swift:~795–798`); `ConnectionStatusBanner` | `ReliabilityManagerTests.swift` (10) | goes with L4 → S2 |
| `ReconnectionStrategy` | `AppState.startLocationRecovery` (`:~3447`), `AutomaticReconnectEnvironment.burstStrategy` | `AutomaticReconnectTests`, `LocationSessionRecoveryTests` (to be listed in S2) | **kept** |
| `ErrorHandler`, `ErrorClassifier` | `SimulationStateManager` (`:~62`, `~113–117`, `~141`, `~165`), `AppState.errorHandler` (`:~809`) | — | **kept** |

Before each removal commit, the agent re-runs the searches above at that stage's base commit and puts the output in the commit's review note. A symbol with a new caller is not removed.

---

## 8. The 17 owner recovery scenarios → tests

> **Status (OA7, review A4).** The owner's original architecture document with the numbered list is not in the repository or in project memory, so the list below is **not confirmed to match the original owner list**, and this mapping is not described as complete until that comparison is possible. It was reconstructed from the conversation record ("both directions; both transports unavailable; failback; intermittent drops; held session; coordinate preservation; reapply with acknowledgement over the alternate; no unnecessary clear; no duplicate helper or injection; preference unchanged; recovery failure reported; recovery while on fallback; manual preference change during a session") and split into 17 items.
>
> Each scenario is labelled by where it can be traced:
>
> - **G — repository-grounded**: a cited sentence in `PRODUCT_REQUIREMENTS.md` requires the behavior. G says the behavior is required by the repository. It does **not** say the scenario was on the owner's original list.
> - **R — reconstructed**: traceable only to the conversation record.
>
> The first independent review classified #1, #2, #4, #5, #9, #10, #12, #13, #14 and #17 as G, and #3, #6, #7, #8, #11, #15 and #16 as R. On rechecking the cited sections, the main agent found requirement sentences for #3, #7 and #8 and labelled them G\* in r3. The frozen-r3 review (`semantic-review/2026-11-07-part-c-spec-review-frozen-r3.md`, §4) accepted all three, so r4 labels them **G**. That makes 13 scenarios G and 4 (#6, #11, #15, #16) R. **The list as a whole is still not confirmed against the owner's original list (OA7).**

Test layers: **U** = unit test of the pure policy (table-driven, fake clock); **C** = coordinator/AppState test with a fake connector (`TunneldManager.deviceConnector`), a fake connect sender (`PersistentLocationBridge.deviceConnectSender`), a fake injector and an injectable sleeper and clock (all existing seams, **V**); **P** = Swift↔Python protocol test (golden fixtures plus the helper run against fake pymobiledevice3 modules, OA8); **D** = device test (§11, owner permission required).

| # | Scenario | Source | U | C | P | D |
|---|---|---|---|---|---|---|
| 1 | Wi‑Fi preferred, Wi‑Fi drops, USB attached → USB fallback | **G** §7.4 "Both directions (Wi-Fi then USB, USB then Wi-Fi) are equally required" | phase order P1–P3 → A1 | receipt on USB proves active; Active shows "USB (fallback)" | `requested_transport=USB` measured USB | D3 |
| 2 | USB preferred, cable pulled, usbmux Network listed → Wi‑Fi fallback | **G** §7.4 (same sentence) | the same, mirrored; Bonjour-only is not eligible | the same | measured Network; lanes 4/5 not attempted | D4 |
| 3 | Preferred comes back within P1–P3 → no fallback | **G** (settled from G\* by the frozen-r3 review) §7.4 "first retries the Preferred Connection … and only then tries the alternate transport" | the alternate is never reached | — | — | D3 |
| 4 | Both transports unavailable | **G** §7.3 "Recovery must use bounded retries/backoff"; "If recovery is exhausted, report lost/error honestly" | wait / spacing / fallback timer | no helper call on an ineligible attempt | — | D11 |
| 5 | Failback by manual Switch back | **G** §7.4 names "the failback policy" as part of the approved recovery design | eligibility gate (movement idle) | §3.9 order: confirmed close → generation+1 → open → reapply → validate | close-before-open on the helper | D2 |
| 6 | Intermittent drops (flapping) | **R** | the 60 s stable rule; one budget across flaps | single coordinator task | — | D10 |
| 7 | Held session survives recovery | **G** (settled from G\* by the frozen-r3 review) §7.2 "rebuild the service/session, and reapply the desired coordinate before reporting active"; §5.1 a temporary interruption must not end the spoof | — | the session is rebuilt and the location reapplied before active | record v2 fields | D14 |
| 8 | Coordinate preserved | **G** (settled from G\* by the frozen-r3 review) §7.1 "Transport switching must not clear the desired or acknowledged coordinate"; §4.4 "Preserve the last desired coordinate separately from the last acknowledged coordinate" | — | desired and last receipt unchanged across every phase | — | D3/D4 |
| 9 | Reapply acknowledged over the alternate before active | **G** §7.4 "successful only after the new channel acknowledges reapplication" | — | `.uncertain` until §3.8 passes | measured = attempt | D3/D4 |
| 10 | No unnecessary Clear | **G** §5.1 (must not `clear_location` on a temporary interruption) | — | no `clear_location` sent in any recovery path | — | D3 |
| 11 | No duplicate helper | **R** | — | one helper process; no replacement during recovery | per-UDID single connection; named test `cachedTransportMismatchIsRefusedAndNotReused` (review suggestion 3) | D3/D4 |
| 12 | No duplicate or overlapping injection | **G** §7.4 "never runs two location injections on one device at once" | — | at most one in-flight apply (counting fake); F13 single loss event | — | — |
| 13 | Preference unchanged | **G** §7.4 "never rewrites the saved Preferred Connection"; §7.5 | — | `AppPreferences.store` keys `connectionMode`, `tunnelMode`, `connectionSettingsVersion` are byte-equal before and after every recovery test | — | D3/D4 |
| 14 | Recovery failure reported (exhaustion) | **G** §7.3 "If recovery is exhausted, report lost/error honestly and retain the desired coordinate" | 10 bursts / 30 min bounds; in-flight finishes | Recovery stopped; no helper call afterwards; Retry starts a new budget | — | D11 |
| 15 | Recovery while on the fallback | **R** (§7.5 only says the active connection may differ during fallback) | preferred first again | the same budget if < 60 s stable | — | D10 |
| 16 | Manual preference change during a session | **R** for the during-recovery part; the confirmation itself is **G** §7.3 ("A connection-mode switch that would restart a tunnel holding a location asks first") | restart the policy with the new preference, same anchor | only the ER1 path writes the keys; Switch Now confirmation | — | D13 |
| 17 | User Stop / Clear / Quit during recovery | **G** §7.3 automatic reconnect is "not after Stop Tunnel" and "stays cancelable" | refusal on latch | cancel and await; nothing sent afterwards | — | D12 |

Additional required tests that are not among the 17:

- autopair never in recovery (P: a `not_paired` result; no pairing call on any lane or lane wrapper);
- explicit Start or Move with a held location sends `never` first and asks before `allowed`; Cancel sends nothing (C);
- `transport_not_enforced` sends no `set_location` (P);
- lane 3 is never attempted, in recovery or in explicit Start and Move (P; see also OA9 below);
- the DDI steps never take the CLI path, in recovery or in explicit Move (C; see also OA12 below);
- a v1 record gives the coordinate only and shows Unknown (C/P);
- **no overlap**: a `set_location` that reaches the 12 s bound is followed by R1 before the next delay starts, and a fake helper that records commands shows no attempt starting before the previous release confirmed (C);
- R1→R2→R3→R4 escalation, including R4 going to the exhausted state (C);
- **close before every attempt (A2)**: a retry on the **same** transport after a failed or timed-out attempt sends R1 and waits for its confirmation before the delay, and never reuses the previous connection (C, fake helper that records commands); P1 never starts before the preflight has passed or ended with a confirmed release (C);
- **preflight (OA14)**, each with a fake helper that records commands (C, and P for the helper side):
  - a valid preflight pass cancels recovery, sends no `disconnect_device` and no `connect_device`, keeps the generation, and starts the stability window;
  - a PF2 receipt that fails any §3.8 check (wrong measured transport, wrong generation, wrong request ID) is not a pass;
  - the **probe-timeout case**: PF1 `connected: false` because the probe timed out leads to R1–R3 before P1;
  - the **later-burst case**: PF1 reports no cached connection, PF2 is not sent, and P1 starts without R1;
  - a helper that has exited, or only a v1 record, skips the preflight entirely;
  - a PF2 reply after its 12 s bound is rejected and cannot turn the failure into a pass;
  - the helper refuses a `require_existing_connection` `set_location` with `not_connected` and opens nothing (P);
  - a preflight pass counts as one burst; a loss 59 s after a pass keeps the same budget and burst count; a connection that passes the preflight and then fails health again uses up bursts and reaches the exhausted state instead of looping (U/C);
- **Pair Now / Cancel (OA10)**: the dialog is shown only after the release confirmed; Cancel sends no command at all; Pair Now sends exactly one `"allowed"` request for that one action; at R4 no dialog is shown (C);
- **no CLI `mounter` (OA12)**: no connection path, explicit or recovery, starts a `mounter` subprocess; a helper that cannot answer the disk-image check fails an explicit Move with its message (C, plus a source-level test);
- **lane 3 (OA9)**: never attempted for explicit Start and Move, nor in recovery (P);
- **R2 does not confirm on a probe timeout**: a `connection_status` that reports `connected: false` because the probe timed out (the helper keeps the connection) escalates to R3 (C/P);
- **late replies are rejected (A2)**: a `set_location` reply with an older `request_id` or `session_generation`, delivered after the next attempt began, changes no state, does not set `active`, and does not reset the budget (C); the helper refuses `set_location` with `stale_connection` on a connection opened by another generation (P);
- **lane‑1 fallback invariant (A3)**: a fake upstream on the pre‑17.4 path makes lane 1 report `transport_not_enforced` with no Bonjour browse and no `set_location`; a fake that returns `lockdown=None` is `transport_mismatch`; a source-level test fails if any lane‑1 or mobdev2 construction passes `remotepairing_fallback=True` or omits it (P);
- **mount-once invariant (OA11)**: with a fake whose `ddi_status` always says not mounted, a burst sends exactly one `ddi_mount` per transport, and the second and third attempts on that transport fail at step 2 (C); a mount that times out still counts as sent (C);
- delays are measured from the confirmed release, never from an attempt's start, with an injected clock (U/C);
- the burst stays within its 897 s bound (8 + 12 + 31 + 846) with every fake step at its bound, **with the mount-once invariant in force**, and within 854 s in the later-burst case (C);
- the deadline does not interrupt an in-flight attempt, and nothing starts after it (U/C);
- the 60 s stability window: a loss at 59 s keeps the budget, a loss at 61 s starts a new one, and a tunnel reporting connected without a receipt never starts the window (U/C);
- a successful recovery never restarts movement (C).

---

## 9. Test strategy

1. **Deterministic unit tests** for `TransportRecoveryPolicy`: one table row per §5 matrix case and per §3.3 timeline step. The clock is injected; there is no sleeping.
2. **Coordinator tests** using the existing seams (V): `deviceConnector`, `deviceConnectSender`, the injector protocol (`LocationInjecting.swift`), `RecoverySleeping` and `AutomaticReconnectEnvironment.now`/`sleeper`. Failures are injected per attempt: not visible, connect timeout, `not_paired`, `transport_not_enforced`, acknowledgement timeout, wrong generation, DDI failure, local network blocked.
3. **Protocol and helper tests** (OA8), three kinds that complement each other:
   - **Python unit tests** under `scripts/tests/`, run with the managed runtime (`~/Library/Application Support/PathChanger/runtime/location/bin/python3`). They drive the helper's lanes against fake pymobiledevice3 modules through the helper's existing injectable factories, which `_lazy_import` assigns and skips once `_initialized` is set (`location_bridge.py:~338–341`, **V**), so a test can assign fakes first:
     - `self._lockdown_usb` (`create_using_usbmux`, assigned at `location_bridge.py:~399`; used by lane 2 at `~818`);
     - `self._userspace_tunnel_factory` (`UserspaceRsdTunnel`, assigned at `~402`; used by lane 1 at `~782`, the mobdev2 lane at `~988`, and the remote-pairing lane at `~1202`);
     - the related `self._dvt_module` and `self._location_module` (`~396–397`), so no real DVT service is touched.

     They never touch a device or the real usbmuxd. There is no Python test layer today (**V**), so S3 also adds how these tests are run and where their result is reported.
   - **Swift/Python parity tests**: golden JSON fixtures for the v2 requests, responses and records, plus v1 records, decoded by **both** sides (the Swift `PersistentLocationBridgeTests` fixture style, `:~329`, `~348`, `~2076`, and the Python tests). A field added on one side without the other fails both.
   - **Integration tests** of the real helper process, as the existing Swift tests already start it with the managed runtime (`PersistentBridgeLifecycleTests.swift:~222–241`, **V**), with fake device modules.
4. **Isolation**: every recovery test runs on the test-host store (`com.pathchanger.app.test-host`, `AppPreferences.store`) and asserts that the three connection keys are unchanged (#13). Generations only increase, and an older-generation receipt is rejected.
5. **Gates for every stage**: Debug and Release FlowDeck builds; the full suite through `~/.config/pathchanger/test-lock.py`; `scripts/validate-xcode-wrapper.py`; the real preference domain unchanged. The scheme's test action runs the `ReleaseTesting` configuration, and reports say so.
6. **Device tests** run only with the owner's permission, per §11.

---

## 10. Staged rollout and rollback

Each stage is one or a few atomic commits on its own branch in its own worktree under `$HOME/.config/superpowers/worktrees/PathChanger/`. Each is reviewed read-only by the other agent and merged only by the owner, fast-forward. Documentation commits stay separate from product commits.

| Stage | Content | Kind | Done when | Rollback |
|---|---|---|---|---|
| **S0** | This spec (r3) and the independent review with its four amendments answered; after approval: §7.4 numbers, ER1–ER9, hash re-record, AGENTS.md open item | docs | owner approves the spec, the review and the second agent's r3 verification | revert the docs commit |
| **S1** | Remove only the code proven dead in §7: `SessionPersistence`, `ConnectionStatusBanner`, `getHealthReport` + `recommendUSBFallback`, `USBFallbackManager` + `preferUSBConnection`, `startTunnel(mode:)` | **dead-code only** (no behavior change: every removed branch is unreachable or unread) | the §7 searches re-run with no new callers; suite green | revert the commit |
| **S2** | Remove the L4 loop and `CircuitBreaker` / `ConnectionRecoveryState` / `ReliabilityStats`; a single loss event per cause (F13) | behavior | new coordinator test: one event, no `noPendingRequest` mid-burst; suite green | revert the commit |
| **S2b** | Remove the CLI `mounter` fallback and its mobdev2 retry from the Developer Disk Image preparer, for explicit Move and recovery alike, and the planner commands only it used (OA12). A helper that cannot answer the disk-image check fails the step with its message. | behavior (some regression risk for explicit Move, §3.7 rule 6) | the §6 caller search re-run and recorded; C test "no `mounter` subprocess in any connection path"; source-level test; suite green | revert the commit; the fallback returns as at `eef33d0` |
| **S3** | Protocol v2: helper enforcement and measurement, with the lane‑1 fallback invariant (A3); the pairing policy (`never` / `allowed`) on every lane and lane wrapper, plus the Pair Now confirmation for an explicit Start or Move with a location held; cached-mismatch refusal; generation-tagged connections and `stale_connection` (A2); `require_existing_connection` (rule 8, OA14); R2's explicit `held` field; lane 3 excluded from recovery and from explicit Start and Move (OA6, OA9), with the iOS 17.0–17.3 message; record v2; Swift parsing and §3.8 validation; Active shows the measured transport; the `scripts/tests/` Python harness (OA8). **Still preferred-only; no failover.** | behavior + protocol | Python, parity and integration tests (§9); **D5, D6, D7 passed with owner permission before merge** | revert both sides together. A v2 helper left running is replaced by the v1 build-mismatch path (V); the held location ends and is reapplied by the user (also stated in the S3 user-facing note, review suggestion 5). |
| **S4** | `TransportRecoveryPolicy` and its table tests; not wired | additive | U tests | delete the file |
| **S5** | Coordinator wired: replaces the L1/L2/L3 orchestration. Adds the injection slot, the preflight (OA14) with its confirmed release, sequential attempts with release steps R1–R4 before every later attempt (A2), the R4 stop (OA13), late-reply rejection, the mount-once counter (OA11), the burst schedule, the budget with the 60 s stability window, exhaustion, Recovery stopped, Retry, and helper-only DDI in recovery. The alternate is off through a `TEMPORARY:` constant (reason: S6 pending; removal: S6 merge). | behavior | C tests for #3, #4, #6, #12, #14, #17, plus the overlap, close-before-every-attempt, preflight, late-reply, escalation, mount-once, delay, maximum-duration and stability tests (§8); suite green | revert. The old loops come back as they were at `eef33d0`. |
| **S6** | Turn on the alternate in both directions; eligibility texts; per-attempt hint (helper, DDI) | behavior | C tests for #1, #2, #8–#11, #13, #15, #16; **D3, D4, D8, D10–D14 with permission** | set the constant to off (one-line commit), or revert |
| **S7** | Manual Switch back with its confirmation | behavior + UI | C test #5; **D2 with permission** | revert |
| (S8) | Automatic failback | **not in this program** | only after D2 measures the gap and the owner approves | — |

No stage adds a saved preference key, so no stage needs a preference migration or a migration rollback (**V**: §3 introduces no new `AppPreferences.store` keys).

Compatibility risks:

- The v1/v2 helper upgrade and downgrade (handled in §3.8; the downgrade ends a held location).
- Lane 3 excluded from automatic recovery (OA6) and from explicit Start and Move (OA9). Together with the A3 invariant, iOS 17.0–17.3 phones probably lose USB connections entirely (§3.7, D9).
- Removing the CLI `mounter` fallback (OA12, stage S2b) can make an explicit Move fail where the CLI path used to rescue it (D18).
- The enforced lane‑1 wrapper could regress the 2026-10-31 recipe (D5 gates it).
- Test names that reference the removed types (§7).
- Rolling-latest pymobiledevice3 can change the private globals the lane‑1 wrapper replaces. The helper's existing missing-API classification (`location_bridge.py:~126`) must turn that into `transport_not_enforced`, never into an unenforced open. P test.

---

## 11. Device tests that need explicit owner permission

**None of these has been run, and none may be run without the owner's explicit permission for that specific test.** No agent sets `PATHCHANGER_RUN_DEVICE_TESTS`, starts the app against a phone, or touches the helper, the device or a held location without that permission. Each test needs an unlocked phone with Auto-Lock set to Never and the phone on the same Wi‑Fi (AGENTS.md physical-test protocol), is owner-supervised, and is recorded in the Evidence repository. The stage gates in §10 name which of them must pass before which merge.

| ID | Test | Settles |
|---|---|---|
| D1 | A held location when Wi‑Fi drops and when the cable is pulled: when does iOS return to its real location? Includes a preflight on a connection that the health monitor reported lost while it may still have been holding. | the gap on a loss (F9); OA14 in practice |
| D2 | Manual Switch back in both directions: the time from close to the validated receipt | the handoff gap (OD2); gate for any automatic failback |
| D3 | Wi‑Fi preferred, cable attached, Wi‑Fi turned off → USB fallback acknowledged; then Switch back | scenarios #1, #3, #8–#11, #13 |
| D4 | USB preferred, usbmux Network listed, cable pulled → Wi‑Fi fallback acknowledged; Bonjour-only lanes not tried | #2, OD4 |
| D5 | The enforced lane‑1 wrapper (connection type, autopair off, `remotepairing_fallback=False`) still moves the phone, over USB and over Network | the §3.7 assumption, gate for S3 |
| D6 | The measured `mux_device.connection_type` matches reality, with the cable in and out; on iOS 17.4+ the CoreDeviceProxy tunnel runs over the measured lockdown | ER2, A3 |
| D7 | Pairing never: a trusted phone still connects over USB and Network; no Trust prompt appears in any recovery path | OD5, F12 |
| D8 | Prepare for Wi‑Fi pairing while a location is held over USB: is the USB-held location disturbed? | an earlier owner Unknown |
| D9 | An iOS 17.0–17.3 phone, if one is available, over USB and over Wi‑Fi: with lane 1 failing by A3 and lane 3 excluded (OA9), does any lane remain, and is the GUI message right? | OA6, OA9, A3 |
| D10 | Intermittent Wi‑Fi drops: one budget, the 60 s stable rule; real burst durations | #6, #15, §3.3 estimate |
| D11 | Phone kept away longer than the budget → Recovery stopped, no helper traffic afterwards (helper log), Retry works | #4, #14, OD3 |
| D12 | Stop, Clear and Quit during each recovery phase: nothing reconnects | #17 |
| D13 | Preference changed while on the fallback | #16 |
| D14 | The fallback session holds for at least 3 minutes | #7 |
| D15 | Upgrade with a v1 helper holding a location → coordinate restored, Unknown/uncertain, reapplied with a v2 receipt | ER4 |
| D16 | A Developer Disk Image mount after a reboot during recovery: one mount per transport per burst is enough on a real phone | OA11 in practice |
| D17 | The preflight on a real phone: (a) a connection still holding the location passes and recovery is cancelled without a visible gap; (b) a dead connection fails the probe and the release confirms; (c) the probe-timeout case after a brief stall | OA14 |
| D18 | An explicit Move with the CLI `mounter` fallback removed: does the helper-only disk-image check cover a phone that has just rebooted? | OA12 regression risk |

Device-dependent uncertainties that stay open until these run: the length of every location gap (D1, D2); whether the enforced lane‑1 wrapper keeps the 2026-10-31 working setup (D5); whether the measured medium matches reality (D6); whether any path shows a Trust prompt (D7); whether pairing disturbs a USB-held location (D8); whether iOS 17.0–17.3 phones keep any lane (D9); how long bursts really take (D10, D11); whether one mount per burst is enough (D16); whether the preflight behaves as specified on a real phone (D17); whether removing the CLI `mounter` fallback breaks an explicit Move after a reboot (D18). **Each of D1–D18 needs the owner's explicit permission for that specific test.**

---

## 12. Owner questions

| ID | Question | Status / proposed answer |
|---|---|---|
| Q1 | Retry timing | **Decided** (OD1, OA1) |
| Q2 | Alternate attempts per burst | **Decided** (OA2) |
| Q3 | Budget reset after repeated drops | **Decided** (OA3) |
| Q4 | Tunnel with no location held | **Decided** (OA4), recorded from the r2 proposal on the owner's "Record Q1–Q6 as decided"; the owner may correct it |
| Q5 | Pairing | **Decided** (OA5) |
| Q6 | Legacy lane in automatic recovery | **Decided** (OA6) |
| Q7 | Scenario list | **Decided** (OA7): kept; each scenario labelled G or R (the three G\* rows were settled as G by the frozen-r3 review); not confirmed against the original owner list |
| Q8 | Python unit-test harness | **Decided** (OA8) |
| Q9 | Lane 3 for explicit Start and Move | **Decided** (OA9) |
| Q10 | Pair Now / Cancel dialog | **Decided** (OA10) |
| Q11 | Mount at most once per transport per burst | **Decided** (OA11) |
| Q12 | CLI `mounter` path | **Decided** (OA12) |
| Q13 | Stop when no release step confirms (R4) | **Decided** (OA13) |
| Q14 | Bounded preflight before a replacement connection | **Decided** (OA14), with the owner-approved details |
| Q15 | How the preflight is counted | **Decided** (OA15): each preflight counts as one of the 10 bursts, including one that passes; the 30-minute budget stays in force; a pass resets neither budget; a reset still needs 60 s of stable operation (OA3) |

## 13. Follow-ups outside Part C

- **Legacy daemon cleanup**: identify the process with `pgrep -f "pymobiledevice3 remote tunneld"`, check its owner, and stop it by exact PID only after owner approval. No broad kill.
- **Part D**: Wi‑Fi-visible rows in the USB-mode device list, as annotated rows that cannot be selected as USB.
- The 213 UUID test preference files are still waiting for a separate approval; Part C does not touch them.
