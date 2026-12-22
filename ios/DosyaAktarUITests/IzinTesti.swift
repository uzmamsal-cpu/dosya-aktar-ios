import XCTest

/// Bulut denemesi: Fotoğraflar izin penceresine bir insan gibi "Tam Erişim" der (yeni iOS'ta simctl izni yetmiyor).
/// Sonra AktarimTestleri fotoğraf denemesini izinli koşar.
final class IzinTesti: XCTestCase {
    func testFotograflarIzni() {
        let app = XCUIApplication()
        app.launchEnvironment["DOSYA_AKTAR_IZIN"] = "1"
        app.launch()
        let sistem = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let durum = app.staticTexts["izinDurumu"]
        let son = Date().addingTimeInterval(45)
        while Date() < son && !durum.exists {
            for ad in ["Allow Full Access", "Tam Erişime İzin Ver", "Allow Access to All Photos"] {
                for kaynak in [sistem, app] where kaynak.buttons[ad].exists { kaynak.buttons[ad].tap() }
            }
            sleep(1)
        }
        XCTAssertTrue(durum.waitForExistence(timeout: 10))
        XCTAssertEqual(durum.label, "izin:3") // 3 = tam erişim
    }
}
