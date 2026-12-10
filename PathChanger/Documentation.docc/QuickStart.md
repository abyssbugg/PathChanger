# Quick Start

Get started with PathChanger in minutes.

## Overview

This guide walks you through your first location simulation session. PathChanger has five user modes — Teleport, Jump, Two-Spot, Multi-Spot, and Joystick — and a held-session model: once a location is applied it stays spoofed until you explicitly Clear it or an external loss is reported honestly.

## Connecting a Device

1. **Connect via USB** (or prepare the device once over USB, then use **Wi-Fi** — the default Preferred Connection)
2. **Trust This Mac**: accept the trust dialog on your device and keep it unlocked
3. **Launch PathChanger** and select your device in the device picker
4. PathChanger bootstraps its managed Python runtime automatically on first use — no manual `pip install`

## Applying a Location (Teleport)

Teleport applies one selected target and holds it.

### Using Search or the Map

1. Search for a place or click the map to drop a target
2. Press **Move** to apply the location
3. The status chrome shows Connection, Application, and Movement separately — "Active / Held" means the spoof is live

### Preset Locations

Quick-access presets include Times Square, the Eiffel Tower, Tokyo Tower, the Statue of Liberty, Sydney Opera House, Apple Park, Big Ben, and the Colosseum — plus your own saved places.

## The Other Modes

- **Jump** — an ordered list of discrete destinations; each Move applies the next stop (optional Auto jump runs them all with a pause between)
- **Two-Spot** — traverse repeatedly between two endpoints
- **Multi-Spot** — play an ordered route; import GPX files from the route card
- **Joystick** — steer continuously with the on-screen stick or arrow keys; release holds the last applied point

Stop-by-stop options (Getting there = Travel or Jump, At each stop hold time, Go through, Repeat) are configured per mode on the mode card.

## Holding, Stopping, and Clearing

- **Pause / Stop movement** end movement but keep the last applied coordinate spoofed
- **Clear** is the only normal action that returns the device to real GPS — it is destructive, asks for confirmation, and succeeds only after the provider acknowledges the reset
- A completed route or released joystick never clears the location by itself

## Tips

- The tunnel status pill owns the connection (Start / Reconnect tunnel / Stop Reconnecting); the location area offers Reapply location over a live connection
- Keyboard shortcuts: `Cmd-L` set location, `Cmd-K` clear location, `Cmd-R` refresh devices, `Cmd-Space` start simulation, `Cmd-P` pause
- Check **Diagnostics** for the actual transport and DVT channel in use
- Quit asks what to do with a held location: **Clear and Quit**, **Preserve and Quit**, or (when no live connection can confirm the clear) **Quit Without Clearing**
