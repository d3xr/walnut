# Walnut — third-party notices

Walnut is a pump integration module, not the author of the Trio/OpenAPS dosing algorithm. The combined Walnut runtime is distributed under AGPL-3.0-only. Individual MIT components retain their permissions; see LICENSES.md.

## ApexKit — MIT

Source: https://github.com/JetFoxy/apexkit, commit `80fc0171b9be4eb17371453a408817632482de4f`. Copyright (c) 2026 Yang Li. Full permission and warranty notice: `Licenses/ApexKit-MIT.txt`.

- `Sources/WalnutProtocol/ReceivedFrames.swift`: adapted framing, CRC and version decoding from `Sources/ApexKit/ApexPumpProtocol.swift`.
- `Sources/WalnutProtocol/WalnutReadProtocol.swift`: read framing, combined with atc3 status/history/authentication formats.
- `Sources/WalnutProtocol/WalnutCommands.swift`: control packet formats/builders, combined with atc3 command behavior.
- `ios/WalnutLoopKitAdapter/Sources/WalnutBluetoothSession.swift`: BLE facts and transport behavior, combined with atc3 authorization. The upstream PumpManager lifecycle is not copied wholesale.

## atc3 — AGPL-3.0-only

Source: https://github.com/russoturisto2026-create/aaps-apex-driver, commit `a09dc607db210e8745e7f6f331b4a8793236691a`. Full license: `Licenses/atc3-AGPL-3.0.txt`. Version 3 is selected from the pinned license; no separate later-version grant was found in the inspected atc3 headers or README. Upstream authorship remains in its source; no individual copyright attribution is invented.

- `Sources/WalnutProtocol/WalnutReadProtocol.swift`: status, profile, delivery-history and authorization layouts.
- `Sources/WalnutProtocol/WalnutCommands.swift`: bolus/cancel, temporary basal/cancel, suspend/resume, profile and clock commands.
- `Sources/WalnutProtocol/WalnutHistoryModels.swift`: temporary-basal status/finish, alarms, refills and settings.
- `Sources/WalnutProtocol/WalnutHandshake.swift`: independently structured Swift state machine adapting authorization order and acceptance behavior from Atc3BtPassword, Atc3BLE and Atc3Connection.
- `ios/WalnutLoopKitAdapter/Sources/WalnutBluetoothSession.swift`: authorization order, response handling and timing.

Swift adaptation date: 2026-11-10. Modified for Walnut naming and distribution on 2026-11-11. Translation to Swift is not a claim of independent provenance.

## Apex v4 — AGPL-3.0

Source: https://github.com/russoturisto2026-create/aaps-apex-driver, commit `7863f7c1c65d9cb3b70361cf4447c9f8ca631e03`, `pump/apex`. See `Licenses/atc3-AGPL-3.0.txt` for the AGPL-3.0 text.

- `Sources/WalnutProtocol/WalnutReadProtocol.swift`: daily statistics command and record layout from `ApexManager.kt`, `ApexDailyRecord.kt` and `ApexStamp.kt`.
- `Sources/WalnutState/PumpModels.swift`: counter-difference accounting within a matched interval, based on `BasalPeriod.kt`. Walnut starts a fresh interval on day rollover or counter discontinuity and does not place the aggregate into timed dose history.

## Linked module dependencies

- LoopKit, https://github.com/loopandlearn/LoopKit, `f974241f5f25053d51da3e80833c85b13c387e6f`: MIT, copyright Nathan Racklyeft and LoopKit Authors; full notice in `Licenses/LoopKit-MIT.txt`.
- SwiftCharts, https://github.com/ivanschuetz/SwiftCharts, `3d011f67eccb1ffa622fbfccb1348eed80309ae8`: Apache-2.0, copyright Ivan Schütz; full notice in `Licenses/SwiftCharts-Apache-2.0.txt`. No separate NOTICE exists in the pinned tree.

## References and exclusions

LiveTuneR durability scenarios are behavior references for the project's own durable store/outbox contracts. Older Android branches and mirrors were comparison materials, not linked runtimes; their history is retained outside the active module tree. Independence of every historical line or primary protocol observation is not established.

`protocol-research` has no established copying license. Its texts/tools, research archives, APKs, Bluetooth captures, personal settings and medical databases are excluded from targets and source kits. Only technical facts are referenced; no right to redistribute that research is asserted.

`design/` is an independently authored offline prototype. Playwright and playwright-core 1.65.0 are Apache-2.0 development tools, not iOS dependencies. Their source package notices remain with those tools.
