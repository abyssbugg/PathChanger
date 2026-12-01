# ``PathChanger``

Location simulation toolkit for iOS devices using pymobiledevice3.

## Overview

PathChanger is a macOS application that enables GPS location spoofing on trusted iOS devices. It provides five user modes: Teleport, Jump Teleport, Two-Spot, Multi-Spot, and Joystick, all backed by a held-session model in which an applied spoofed location stays active until an explicit Clear/Reset or an honestly reported external loss.

### Key Features

- **Five user modes**: Teleport, Jump (discrete hops), Two-Spot, Multi-Spot (ordered routes), and Joystick
- **Held-session spoofing**: an applied coordinate remains active while PathChanger keeps the session open; Stop, Pause, and mode changes hold the spoof — only Clear/Reset ends it
- **Managed runtime**: the app bootstraps and manages its own Python runtime and pymobiledevice3 installation (Python 3.13, exact `pymobiledevice3` pin from a hashed lock); users do not install dependencies into system Python
- **USB and Wi-Fi transports**: the managed helper owns the device connection; a Preferred Connection setting chooses Wi-Fi (default) or USB
- **Future-compatible iOS support**: runtime capability probes select supported pymobiledevice3 providers without a hard-coded maximum iOS version

### Requirements

- macOS 14.0 or later
- An unlocked, trusted iOS 17-or-later device with Developer Mode enabled
- PathChanger-managed Python runtime (bootstrapped by the app itself)

### iOS Compatibility

PathChanger has no hard-coded maximum iOS version. It probes available pymobiledevice3 providers at runtime, records the physical transport and actual DVT channel independently, and fails with actionable diagnostics when a required capability is unavailable.

Unknown future iOS versions are evaluated by capability rather than rejected by version number. iOS 18 and newer are surfaced as caution-only; the flag is advisory and never blocks injection. USB or Wi-Fi reachability does not itself prove that a location-service channel is available.

## Topics

### Getting Started

- <doc:Installation>
- <doc:QuickStart>

### Core Components

- ``AppState``
- ``DevLocationBridge``
- ``DeviceManager``
- ``PersistentLocationBridge``
- ``TunneldManager``

### Simulation Modes

- ``LocationMode``
- ``SimulationSpeed``
- ``SimulationPlanner``

### Device Management

- ``Device``
- ``DeviceError``
- ``DeviceConnectionState``

### Location Types

- ``LocationCoordinate``
- ``LocationInjectionError``

### Configuration

- ``AppSettings``
- ``AppConstants``

### Reliability & Monitoring

- ``LocationSessionCoordinator``
- ``ReconnectionStrategy``
- ``RateLimiter``
- ``Logger``
