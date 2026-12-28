[🇺🇸 English](README.md) | [🇷🇺 Русский](README.ru.md)

# Walnut · LoopKit Pump Driver

Walnut connects a compatible insulin pump to [Trio+](https://github.com/d3xr/Trio) over Bluetooth LE. It exposes the pump status, basal profile, reservoir, battery, delivery controls and history through `WalnutPumpManager`. The host supplies the dosing algorithm and the bolus screen.

| Component | Responsibility |
|---|---|
| WalnutProtocol | Encodes commands, reads pump history, decodes the five-minute 0xA5 signal and daily counters. |
| WalnutState | Records intent before the first write. Reconciles a missing response with pump history before permitting another delivery. Keeps event identities stable when new measurements correct a dose. |
| [LoopKit adapter](ios/WalnutLoopKitAdapter/README.md) | Owns the BLE connection, profile readback, bolus and temporary basal controls, cancellation, alerts and settings. |

**Start in Open Loop.** A lost response can mean a command reached the pump. Check the pump and reconcile the journal before doing anything that might repeat delivery. An unmeasured interval has no known amount. A blank amount is not a measured zero. This DIY project has no demonstrated clinical validation. Simulator tests cannot establish delivery or sensor accuracy.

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
