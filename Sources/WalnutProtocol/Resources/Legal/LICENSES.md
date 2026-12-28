# Лицензионные границы Walnut

Walnut / «Орех» — модуль управления помпой для LoopKit. Алгоритм дозирования остаётся Trio/OpenAPS. Название не меняет происхождение адаптированного кода.

Корневой `LICENSE` содержит полный GNU AGPL version 3. Связанный runtime Walnut распространяется на **AGPL-3.0-only**. В закреплённом atc3 не найдено отдельного разрешения `or later`; пример применения лицензии в конце её текста таким разрешением не является.

| Область | Условия отдельных исходников |
|---|---|
| WalnutReadProtocol, WalnutCommands, WalnutHistoryModels, WalnutHandshake, WalnutBluetoothSession | AGPL-3.0-only; MIT-уведомления включённых частей ApexKit сохраняются |
| ReceivedFrames.swift | MIT, адаптация ApexKit, © 2026 Yang Li |
| WalnutState, собственные manager/history/UI/contracts, локализация, тесты, инфраструктура | MIT отдельных файлов; исходный текст в `Licenses/Walnut-MIT.txt` |
| LoopKit | MIT, внешняя зависимость |
| SwiftCharts | Apache-2.0, зависимость LoopKitUI |

MIT отдельных файлов не отменяет AGPL связанного результата. Историческое имя в собственном copyright сохраняет происхождение; новый бренд — Walnut. SPDX-заголовки обозначают условия файлов, а не разрешение распространять весь бинарь только на MIT.

Swift-адаптации выполнены 10.11.2026. 11.11.2026 изменены имена, локализация, регистрация менеджера и лицензионная поставка. Доноры не переименованы. Карта — [reuse-map](docs/reuse-map.md), машинный перечень — [components.json](licensing/components.json).

Вместе с модулем получатель получает архив `make source-kit` для точной ревизии: Walnut, LoopKit, SwiftCharts, ресурсы, тесты и скрипты. Ссылка только на закрытый GitHub передачу исходников не заменяет. Основания: [AGPL §§1, 5, 6](https://www.gnu.org/licenses/agpl-3.0.html), [MIT](https://opensource.org/license/mit).
