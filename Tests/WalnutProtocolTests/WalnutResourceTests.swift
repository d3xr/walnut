// SPDX-License-Identifier: MIT
import Foundation
import XCTest
import WalnutProtocol

final class WalnutResourceTests: XCTestCase {
    func testEnglishAndRussianBrandAndInterpolatedErrors() {
        XCTAssertEqual(WalnutLocalization.text("Орех", language: "en"), "Walnut")
        XCTAssertEqual(WalnutLocalization.text("Орех", language: "ru"), "Орех")
        let detail = "B/P 123"
        XCTAssertEqual(WalnutLocalization.text("Не удалось прочитать помпу: \(detail)", language: "en"),
                       "Could not read the pump: B/P 123")
        XCTAssertEqual(WalnutLocalization.text("Не удалось прочитать помпу: \(detail)", language: "ru"),
                       "Не удалось прочитать помпу: B/P 123")
    }
    func testRedesignedPumpSettingsTranslateToEnglish() {
        XCTAssertEqual(WalnutLocalization.text("Состояние помпы", language: "en"), "Pump status")
        XCTAssertEqual(WalnutLocalization.text("Базальный график", language: "en"), "Basal schedule")
        XCTAssertEqual(WalnutLocalization.text("Совпадает с Trio", language: "en"), "Matches Trio")
        XCTAssertEqual(WalnutLocalization.text("Отличается от Trio", language: "en"), "Different from Trio")
        XCTAssertEqual(WalnutLocalization.text("Экспорт диагностики (.json)", language: "en"), "Export diagnostics (.json)")
        XCTAssertEqual(WalnutLocalization.text("Проверь базальный профиль в настройках Walnut.", language: "en"),
                       "Check the basal schedule in Walnut settings.")
    }
    func testUnknownEndLabelInBothLanguages() {
        let title: WalnutLocalizedString = "Записи временного базала без точного времени окончания"
        XCTAssertEqual(WalnutLocalization.text(title, language: "en"), "Temp basal records without a confirmed end time")
        XCTAssertEqual(WalnutLocalization.text(title, language: "ru"), "Записи временного базала без точного времени окончания")
    }

    func testClockDriftMessagesInBothLanguages() {
        XCTAssertEqual(WalnutLocalization.text("Часы помпы расходятся с iPhone", language: "en"),
                       "Pump clock differs from iPhone")
        XCTAssertEqual(WalnutLocalization.text("Разница около \(5) мин. Проверь синхронизацию времени в настройках помпы.", language: "en"),
                       "Difference is about 5 min. Check time sync in pump settings.")
        XCTAssertEqual(WalnutLocalization.text("Расхождение часов с iPhone", language: "en"),
                       "Clock difference from iPhone")
        XCTAssertEqual(WalnutLocalization.text("\(5) мин", language: "en"), "5 min")
        XCTAssertEqual(WalnutLocalization.text("\(5) мин", language: "ru"), "5 мин")
        XCTAssertEqual(WalnutLocalization.text("Ограничено помпой (в Trio: \("12.00 U/h"))", language: "en"),
                       "Limited by pump (Trio: 12.00 U/h)")
        XCTAssertEqual(WalnutLocalization.text("Ограничено Trio (в помпе: \("20.00 U"))", language: "en"),
                       "Limited by Trio (pump: 20.00 U)")
        XCTAssertEqual(WalnutLocalization.text("Trio и помпа совпадают", language: "en"),
                       "Trio and pump match")
        XCTAssertEqual(WalnutLocalization.text("По данным помпы (в Trio не задан)", language: "en"),
                       "From pump status (not set in Trio)")
        XCTAssertEqual(WalnutLocalization.text("Задано в Trio (помпа не прочитана)", language: "en"),
                       "Set in Trio (pump not read)")
        XCTAssertEqual(WalnutLocalization.text("Действует минимум лимитов Trio и помпы (статус помпы от \("01:00")). Лимит самой помпы меняется в меню помпы, затем обнови данные.", language: "en"),
                       "The lower of Trio and pump limits applies (pump status from 01:00). Change the pump’s own limit on the pump, then refresh.")
    }

    func testProfileReconciliationMessagesInBothLanguages() {
        let detail: WalnutLocalizedString = "История прочитана. Сверка не завершена. Базальные профили различаются в \(1) из 48 интервалов."
        XCTAssertEqual(WalnutLocalization.text(detail, language: "en"),
                       "History read. Reconciliation is incomplete. Basal schedules differ in 1 of 48 intervals.")
        XCTAssertEqual(WalnutLocalization.text(detail, language: "ru"),
                       "История прочитана. Сверка не завершена. Базальные профили различаются в 1 из 48 интервалов.")
        XCTAssertEqual(WalnutLocalization.text("История прочитана. Сверка не завершена.", language: "en"),
                       "History read. Reconciliation is incomplete.")
        XCTAssertEqual(WalnutLocalization.text("Сверка истории с Trio", language: "en"),
                       "History reconciliation with Trio")
    }

    func testActualResourceBundleIncludesModuleNoticesAndFullPermissions() {
        let documents = Dictionary(uniqueKeysWithValues: WalnutLicenses.documents.map { ($0.name, $0.text) })
        XCTAssertEqual(documents.count, 8)
        XCTAssertTrue(documents["LICENSE"]?.contains("GNU AFFERO GENERAL PUBLIC LICENSE") == true)
        XCTAssertTrue(documents["ApexKit-MIT.txt"]?.contains("Copyright (c) 2026 Yang Li") == true)
        XCTAssertTrue(documents["ApexKit-MIT.txt"]?.contains("Permission is hereby granted") == true)
        XCTAssertTrue(documents["SwiftCharts-Apache-2.0.txt"]?.contains("Apache License") == true)
        XCTAssertFalse(documents.keys.contains("Trio-MIT.txt"))
    }
}
