# PulseRelay

A small .NET 8 console tool for a specific, common IT problem: a Bluetooth
controller sends a one-way command (for example, "start" to gym chairs) and
the link is weak or noisy, so the receiver often never gets a clean message.

## The three modes

### 1. scan — see the air
```
PulseRelay scan [--seconds N] [--log file.csv]
```
Lists every BLE device in range with live RSSI, average RSSI, jitter
(max-min spread — a big spread on a device sitting still is a noisy link),
packet count, and last-seen time. Run this first, standing where the chairs
are, and watch the controller's numbers. This tells you whether the command
travels as a broadcast advertisement at all, and how bad the link really is.

### 2. pulse — send a one-way command
```
PulseRelay pulse [--seconds N] [--command 0x01]
```
Broadcasts a BLE advertisement carrying a small payload (manufacturer data,
company id 0xFFFF, the SIG's testing id): magic "PLS", a sequence number,
and a command byte. No pairing, no connection — fire-and-forget, the same
shape as the controllers this tool is built to help.

### 3. relay — hear it weak, say it loud
```
PulseRelay relay --learn     (once: fire the real controller, pick its signature)
PulseRelay relay             (then: park near the chairs and leave it running)
```
Learn mode listens while you fire the existing controller and saves the
exact manufacturer-data signature it uses. Relay mode then listens for that
signature and re-broadcasts the identical payload at full local power for a
few seconds, debounced so one press becomes one shout. The relay box wants
to be any spare Windows machine or stick PC with Bluetooth — the kind of
device every IT team has in a drawer — placed near the receivers.

Honest limit: if a controller pairs and connects (GATT) instead of
broadcasting, its command never appears in the air as an advertisement, and
learn mode will find nothing. The scan tells you which world you're in
before you invest anything.

## Build and run

Requires Windows 10/11 with a BLE-capable adapter and the .NET 8 SDK
(or publish it self-contained from a machine that has one).

```
dotnet build -c Release
dotnet run -c Release -- scan
```

It only runs on Windows (it drives the Windows Bluetooth radio), but it
compiles anywhere with `EnableWindowsTargeting` — this build was verified
from a Linux box. Run it from an ordinary console; for scan/pulse/relay it
needs no admin rights, just Bluetooth switched on.

## Files

- `Program.cs` — everything, one file on purpose
- `PulseRelay.csproj` — net8.0-windows10.0.19041.0
- `relay.json` — written by `relay --learn`: the signature to listen for
