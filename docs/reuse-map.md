# Происхождение Walnut

Полные SHA и URL: [sources.lock.json](../sources.lock.json). Условия: [LICENSES.md](../LICENSES.md), [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md). Названия внешних источников сохраняются.

| Текущий файл | Источник | Вид использования |
|---|---|---|
| `Sources/WalnutProtocol/ReceivedFrames.swift` | ApexKit `80fc0171`, Sources/ApexKit/ApexPumpProtocol.swift | Адаптация framing, CRC и декодера версии, MIT |
| `Sources/WalnutProtocol/WalnutReadProtocol.swift` | ApexKit + atc3 `a09dc607`, Atc3Protocol/Atc3Payload, protocol/Atc3*.kt | Адаптация чтения, статуса, профилей, истории и авторизации |
| `Sources/WalnutProtocol/WalnutCommands.swift` | ApexKit + atc3 Atc3Protocol/Atc3Payload | Адаптация управляющих форматов и поведения |
| `Sources/WalnutProtocol/WalnutHistoryModels.swift` | atc3 Atc3TbrStatus, Atc3FinishedTbr, Atc3Alarm, Atc3RefillRecord, Atc3Settings | Адаптация моделей |
| `Sources/WalnutProtocol/WalnutHandshake.swift` | atc3 Atc3BtPassword, Atc3BLE, Atc3Connection | Собственная организация state machine с адаптацией порядка авторизации и принятия ответа |
| `ios/WalnutLoopKitAdapter/Sources/WalnutBluetoothSession.swift` | ApexKit transport + atc3 B/P | Технические UUID и адаптация поведения обмена/авторизации |
| `Sources/WalnutState` | Собственные контракты; сценарии LiveTuneR Apex7 как reference | Самостоятельный snapshot, операции, корреляция, outbox; независимость каждой строки не доказана |
| WalnutPumpManager, WalnutPumpCommands, WalnutPumpHistory | Собственная реализация, API LoopKit | Интеграция протокола с устойчивым состоянием; MIT файлов, AGPL runtime |
| WalnutPumpViewController, локализация, legal viewer, тесты | Собственный код, контракты setup/settings LoopKit | Самостоятельная реализация |

Swift-адаптации: 10.11.2026. Переименование/лицензионное оформление: 11.11.2026. Алгоритм дозирования — Trio/OpenAPS; Walnut исполняет команды и согласует фактическую историю.

Первичное происхождение всех наблюдений ApexKit независимо не подтверждено. Это пробел доказательств, не установленная утечка. Тексты и инструменты `protocol-research` с неустановленной лицензией не входят в поставку.
