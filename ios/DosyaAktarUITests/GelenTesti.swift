import XCTest

/// Bulut denemesi: bilgisayarda "Gönder → Telefon" denen dosya uygulama açılınca iner, alt çubuk adını söyler
/// ve dokununca açılır; ilk ekranda başa sabitlenen klasör ve arama kutusu görünür.
/// (sanal-deneme.sh bu testten hemen önce fiyat.pdf'yi bilgisayarın gönderilecekler listesine koyar)
final class GelenTesti: XCTestCase {
    func testGelenVeIlkEkran() throws {
        let app = XCUIApplication()
        app.launchEnvironment["DOSYA_AKTAR_PIN"] = "2468"
        app.launch()
        let sistem = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let cubuk = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "fiyat.pdf geldi")).firstMatch
        let son = Date().addingTimeInterval(90)
        while Date() < son && !cubuk.exists { // ilk iş eklenince bildirim izni sorulabilir: izin verilir
            for ad in ["Allow", "İzin Ver"] where sistem.buttons[ad].exists { sistem.buttons[ad].tap() }
            sleep(1)
        }
        ekran(app, "15-gelen-cubuk")
        XCTAssertTrue(cubuk.exists, "alt çubuk gelen dosyanın adını söylemedi")
        guard cubuk.exists else { return }
        cubuk.tap()
        XCTAssertTrue(app.navigationBars["fiyat.pdf"].waitForExistence(timeout: 15), "gelen dosya açılmadı")
        XCTAssertTrue(app.buttons["Paylaş"].exists, "gelen dosyada Paylaş yok")
        ekran(app, "16-gelen-acik")
        app.buttons["Kapat"].tap()
        // Deneme › Klasör başa sabitlenir: ilk ekranda görünür
        let deneme = app.staticTexts["Deneme"]
        XCTAssertTrue(deneme.waitForExistence(timeout: 15), "ilk ekranda Deneme yok")
        deneme.tap()
        let klasor = app.staticTexts["Klasör"]
        XCTAssertTrue(klasor.waitForExistence(timeout: 15), "Deneme'de Klasör yok")
        klasor.press(forDuration: 1.5)
        let sabitle = app.buttons["Başa sabitle"]
        XCTAssertTrue(sabitle.waitForExistence(timeout: 5), "Başa sabitle menüsü yok")
        sabitle.tap()
        sleep(1)
        app.navigationBars.buttons["BackButton"].tap()
        XCTAssertTrue(app.staticTexts["Klasör"].waitForExistence(timeout: 10), "sabitlenen klasör ilk ekranda yok")
        let ara = app.searchFields.firstMatch
        if !ara.waitForExistence(timeout: 5) { app.collectionViews.firstMatch.swipeDown() }
        XCTAssertTrue(ara.waitForExistence(timeout: 5), "arama kutusu yok")
        ekran(app, "17-sabit-ve-arama")
    }

    func ekran(_ app: XCUIApplication, _ ad: String) {
        let e = XCTAttachment(screenshot: app.screenshot())
        e.name = ad
        e.lifetime = .keepAlways
        add(e)
    }
}
