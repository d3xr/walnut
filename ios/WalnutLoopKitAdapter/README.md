# WalnutLoopKitAdapter

Нативный модуль LoopKit: manager, Bluetooth, команды, история, UI. `make adapter` собирает самостоятельный framework и запускает тесты с синтетическим транспортом; исходники Trio не нужны. Проект — `Integration/LoopKit/AdapterProject`.

Host подключает `WalnutPumpManager` через `PumpManagerUI`, исполняя [контракты](../../docs/contracts.md) состояния и истории. [Миграция](../../docs/compatibility.md), [лицензии](../../LICENSES.md), [поставка](../../docs/distribution.md). Фактический Bluetooth проверяется отдельно с помпой.

Минимальный `Integration/LoopKit/TestHost` используется только XCTest в Simulator для Keychain и UIKit. Он не содержит Trio, не создаёт manager и не открывает Bluetooth. Подпись ad hoc (`-`), без Apple Team и личных сертификатов; на телефон этот target не собирается.
