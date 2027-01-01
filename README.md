[🇺🇸 English](README.md) | [🇷🇺 Русский](README.ru.md)

# Walnut · LoopKit Pump Driver

Walnut connects a compatible insulin pump to [Trio+](https://github.com/d3xr/Trio) over Bluetooth LE. It exposes the pump status, basal profile, reservoir, battery, delivery controls and history through `WalnutPumpManager`. The host supplies the dosing algorithm and the bolus screen.

| Component | Responsibility |
|---|---|
| WalnutProtocol | Encodes commands, reads pump history, decodes the five-minute 0xA5 signal and daily counters. |
| WalnutState | Records intent before the first write. Reconciles a missing response with pump history before permitting another delivery. Keeps event identities stable when new measurements correct a dose. |
| [LoopKit adapter](ios/WalnutLoopKitAdapter/README.md) | Owns the BLE connection, profile readback, bolus and temporary basal controls, cancellation, alerts and settings. |

**Start in Open Loop.** A lost response can mean a command reached the pump. Check the pump and reconcile the journal before doing anything that might repeat delivery. An unmeasured interval has no known amount. A blank amount is not a measured zero. This DIY project has no demonstrated clinical validation. Simulator tests cannot establish delivery or sensor accuracy.

## Open Source Maintenance & Roadmap

**Walnut** is an open-source native iOS / LoopKit Bluetooth LE driver for insulin pumps, built for automated insulin delivery (AID) systems including [Trio+](https://github.com/d3xr/Trio) (based on OpenAPS / LoopKit).

- **Usage & community:** Early-stage open-source project in the `#WeAreNotWaiting` DIY diabetes ecosystem (public repositories `d3xr/walnut` and `d3xr/Trio`, active hardware-in-the-loop bench testing and forks by community testers).
- **Maintenance:** Primary maintainer — designing the BLE protocol layer (`WalnutProtocol`), crash-safe command journaling and reconciliation (`WalnutState`), the `LoopKit` adapter, and the `Trio+` integration branch, triaging issues and preparing releases.
- **Latest release:** `v0.1.0` (January 2027).
- **How Codex helps this project:** Expanding deterministic simulator and replay test coverage for interrupted BLE writes and pump-clock edge cases, auditing safety-critical dosing and reconciliation state machines, reviewing PRs, and speeding up verified releases for the Trio+ / LoopKit community.

### Why this project matters

Star count is still low because this is a specialized medical-device driver rather than a general-purpose library, yet reliability here is safety-critical: people with Type 1 diabetes and DIY AID builders depend on accurate bolus/basal accounting, duplicate-delivery prevention, and safe recovery after Bluetooth drops. Maintaining both the BLE pump driver (`Walnut`) and its `Trio+` host integration solo requires extensive edge-case testing and code audits.

### Maintainer

Maintained by **Iskander Vafin** ([`@d3xr`](https://github.com/d3xr) · [Telegram `@shkaf50`](https://t.me/shkaf50) · [cyber-dia.ru](https://cyber-dia.ru)), Senior PM (ML/Recommendations) and lecturer at Innopolis University. Part of a broader open-source DIY diabetes hardware/software stack including [Trio+](https://github.com/d3xr/Trio), [xDrip+ iOS](https://github.com/d3xr/xdrip-plus), and [Pickle / Pickle NG](https://github.com/d3xr/pickle-ng).

## Build and test

On a Mac with full Xcode, XcodeGen, Git and Python 3.10 or later, run the following from the repository root. The Swift package tests do not require a pump.

```sh
export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
make test
python3 scripts/sources.py fetch --only loopkit swiftcharts
make project-check adapter
```

The adapter uses the pinned LoopKit and SwiftCharts sources and an iOS Simulator. To test against a particular simulator, set `WALNUT_SIMULATOR_UDID` locally. For the full set of reference checkouts use `make sources verify`. The [test plan](test-plan/README.md) also references host scenarios. Files under `test-plan/fixtures` document those checks and are outside the standalone test target.

## Integration and distribution

Use the submodule revision pinned by Trio+. Keep the application's signing identity, App Group and keychain access stable when updating. Read the [state migration notes](docs/compatibility.md) before changing any persisted identifier. Treat exported diagnostics as private.

The linked Walnut runtime is [AGPL-3.0-only](LICENSE). Individual files retain their original terms. See the [license map](LICENSES.md), [credits and notices](THIRD_PARTY_NOTICES.md) and [source distribution guide](docs/distribution.md). The host and sensor drivers have their own licensing and distribution requirements.
