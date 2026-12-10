# PathChangerCompanion — UNSUPPORTED / NOT DISTRIBUTED

> ## ⚠️ UNSUPPORTED — DO NOT SHIP
>
> **This iOS companion app is NOT a supported or shipped product feature.**
> It is experimental research code retained in the repository for reference
> only. There is no release workflow, no distribution channel, no pairing or
> authentication, and it has not been device-verified.
>
> The companion implements MultipeerConnectivity invitation handling that
> **auto-accepts nearby peers** (`advertiser(_:didReceiveInvitationFromPeer:…)`
> calls `invitationHandler(true, session)` unconditionally) and the macOS host
> side has been removed from the shipping app (see
> `PathChanger/Device/CompanionHostService.swift` deletion in the
> production-remediation program, finding F-05). Anyone building this package
> does so at their own risk.

## What it is (historical)

A minimal iOS 17 SwiftUI companion that browses/advertises the
`locspoof-comp` MultipeerConnectivity service to show spoofing status and send
an emergency-stop message to a macOS PathChanger host.

## Known security gaps (why it is unsupported)

- **No authentication or pairing**: any nearby device advertising/browsing the
  service type can connect and receive spoofing status or inject an
  `emergencyStop` message.
- **Auto-accept invitations**: both sides accept any invitation without user
  confirmation or identity checks.
- **No encryption of application-layer semantics** beyond MCSession's
  `.required` transport encryption; message contents are unauthenticated JSON.
- Shares live location/route status — sensitive data — to unauthenticated peers.

## Re-enabling requires (owner decision)

Re-enabling this feature is **not** a code-only change. It requires an explicit
owner product decision plus:

1. A pairing/authentication protocol design (e.g. PIN, QR code, or
   key-exchange) reviewed for the threat model.
2. Implementation of explicit user-consent invitation handling (no
   auto-accept).
3. A macOS host service reintroduction, wired deliberately into the app
   lifecycle.
4. Device acceptance testing on physical iOS hardware across supported iOS
   versions.

Until all of the above exist and are owner-approved, treat this directory as
dead reference code.
