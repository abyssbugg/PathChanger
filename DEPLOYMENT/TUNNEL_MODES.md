# Connection and Transport Guide

How PathChanger connects to iOS devices and which settings to use.

> **Status note (2026-11, production remediation):** this document was rewritten
> for the remediated state. Earlier revisions described Auto/USB/WiFi/**Daemon**
> tunnel modes and a privileged `tunneld` service — all removed. The product now
> has exactly two user-facing connection choices and one unprivileged managed
> helper. See `PRODUCT_REQUIREMENTS.md` §7 for the binding contract.

## Preferred Connection (the only user choice)

Settings offer exactly two options:

| Preferred Connection | Best for | Notes |
|---|---|---|
| **Wi-Fi** (default) | Untethered use, walking/running routes | Phone must stay unlocked, awake, and on the same network; prepare once over USB (below) |
| **USB** | Maximum reliability, development | Cable required; survives nothing the cable doesn't |

Auto, Random, and Background Daemon are **not** user choices anymore. Saved settings from earlier builds migrate once (`ConnectionSettingsMigration`, rules in `PRODUCT_REQUIREMENTS.md` §7.5).

The **Preferred Connection** is a saved preference, separate from the **active connection** actually carrying the session. During recovery PathChanger may carry the session over the other transport, but it never rewrites the preference and always reports the transport actually in use.

## Transport vs. DVT channel

Two different facts are tracked independently:

- **Physical transport** — how the phone is reached: USB (lockdown) or Wi-Fi (a "Network" device through usbmux / RemotePairing Bonjour).
- **DVT service channel** — how the location service is actually reached: direct lockdown, explicit RSD, native RSD, or userspace RSD. Normal use applies the hybrid capability policy; strict diagnostics never silently substitute a requested channel.

A phone being *visible* never proves an injection channel exists — the GUI reports these as separate dimensions.

## The managed helper (no daemon, no admin)

All device connections are owned by PathChanger's managed location helper — an unprivileged Python process the app starts and supervises. There is no background `tunneld` service, no privileged tunnel start, and the app never asks for your password. Stopping everything PathChanger started is a normal, supported operation.

## Wi-Fi preparation (one-time, over USB)

1. Connect the phone by cable and trust this Mac.
2. Select the device and run **Prepare for Wi-Fi**.
3. The phone is paired for wireless connections; afterwards the cable can stay unplugged.

Wi-Fi pairing records are matched by the phone's `peer_alt_irk`; iOS refuses to create a RemotePairing pairing over Wi-Fi itself, so the one-time cable step is required.

## Recovery and failover

- A lost connection stops movement, preserves the desired coordinate, and reports reconnecting/uncertain — never false "active".
- Current implementation: the helper auto-reconnects in helper modes whether or not a location is held, with bounded backoff (5→30 s), never stops a live tunnel, stays cancelable, and a RemotePairing advert can wake it sooner.
- Approved next step (design r5, `docs/superpowers/specs/2026-11-07-part-c-transport-recovery-design.md`): recovery retries the **Preferred Connection** first within a bounded burst/budget policy, then the alternate transport; failover counts only after the new channel acknowledges reapplication. Its stages merge incrementally — check `AGENTS.md` open items for what is live before relying on any specific behavior.

## Known limitations (honest status)

- **Wi-Fi discovery visibility is unstable in bursts.** Device-acceptance gates G1–G3 are **not passed**; the owner accepted Stage 2 closeout with this real-device limitation documented (decision 2026-11-23). Observed: the phone can flicker in and out of usbmux visibility for seconds at a time; a cross-band (2.4 GHz vs 5 GHz) cause is a hypothesis, not confirmed.
- An idle, locked, or off-network phone drops out of discovery — keep it unlocked and awake for Wi-Fi sessions.
- The macOS Local Network permission prompt/denial path for in-app Bonjour browsing has not been fully verified on hardware.

## Troubleshooting

### "No devices found"

- **USB:** check the cable (must carry data), unlock the phone, re-trust the Mac, confirm Developer Mode is on.
- **Wi-Fi:** confirm same network, no client isolation on the router, and that Prepare for Wi-Fi ran successfully over USB first.

### "Connection lost" / repeated reconnecting

- Check phone state first: unlocked, awake, same network, screen not auto-locked.
- Look at Diagnostics for which transport and DVT channel are in use.
- If the phone is paired but invisible, try Prepare for Wi-Fi again over USB.

### What NOT to do

- Do not run `killall usbmuxd`, `pkill -f pymobiledevice3`, or any `sudo`/`launchctl` cleanup — these kill system or managed processes other apps may depend on, and PathChanger needs no elevated commands.
- Do not `pip install` pymobiledevice3 into system Python — the app manages its own runtime; use the dependency check's **Install in PathChanger** if the runtime is broken.

## See Also

- `PRODUCT_REQUIREMENTS.md` §7 — binding transport/recovery contract
- `03_SECURITY_VERIFICATION_CHECKLIST.md` — security review
- `04_PERFORMANCE_BASELINE.md` — measurement template (historical numbers; re-measure on the release candidate)
