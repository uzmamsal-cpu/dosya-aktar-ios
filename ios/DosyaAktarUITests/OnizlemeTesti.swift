import XCTest

/// Bulut denemesi: klasörde küçük resimler görünür, resme dokununca büyük önizleme açılır.
final class OnizlemeTesti: XCTestCase {
    func testResmeDokununcaBuyukAcilir() throws {
        let app = XCUIApplication()
        app.launchEnvironment["DOSYA_AKTAR_YOL"] = "/tmp/dosya-aktar-deneme"
        app.launchEnvironment["DOSYA_AKTAR_PIN"] = "2468"
        app.launch()
        let satir = app.staticTexts["resim.png"]
        let liste = app.collectionViews.firstMatch
        XCTAssertTrue(liste.waitForExistence(timeout: 30))
        sleep(2) // liste gelsin
        var n = 0
        while !satir.exists && n < 10 { liste.swipeUp(); n += 1 } // liste uzun: yalnız görünen satırlar vardır
        XCTAssertTrue(satir.waitForExistence(timeout: 5), "resim.png listede yok")
        let alt = app.buttons["Telefondan gönder"]
        if alt.exists && satir.frame.maxY > alt.frame.minY - 8 { // satır alttaki düğmenin altında kalmasın
            let bas = satir.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            bas.press(forDuration: 0.1, thenDragTo: bas.withOffset(CGVector(dx: 0, dy: -250)))
        }
        sleep(4) // küçük resimler gelsin
        ekran(app, "4-kucuk-resimler")
        satir.tap()
        XCTAssertTrue(app.buttons["Telefona al"].waitForExistence(timeout: 15), "önizleme açılmadı")
        sleep(4) // büyük resim gelsin
        ekran(app, "5-onizleme")
        // iki parmakla büyür, çift dokununca eski hâline döner
        let buyuk = app.descendants(matching: .any)["buyukResim"]
        XCTAssertTrue(buyuk.waitForExistence(timeout: 10), "yakınlaşan resim yok")
        buyuk.pinch(withScale: 3, velocity: 2)
        sleep(1)
        let olcek = Double((buyuk.value as? String) ?? "") ?? 0
        XCTAssertGreaterThan(olcek, 1.2, "iki parmakla büyümedi")
        ekran(app, "6-yakinlasti")
        buyuk.doubleTap()
        sleep(1)
        XCTAssertEqual(buyuk.value as? String, "1.0", "çift dokununca eski hâline dönmedi")
        // PDF kaydetmeden açılır
        app.buttons["Kapat"].tap()
        let belge = app.staticTexts["belge.pdf"]
        _ = belge.waitForExistence(timeout: 3)
        for _ in 0..<8 where !belge.exists || !belge.isHittable { app.swipeDown(); sleep(1) } // liste resim.png'ye kaydırılmıştı
        ekran(app, "7-liste")
        XCTAssertTrue(belge.exists, "belge.pdf listede yok")
        belge.tap()
        XCTAssertTrue(app.descendants(matching: .any)["belgeAcik"].waitForExistence(timeout: 20), "PDF açılmadı")
        sleep(3)
        ekran(app, "8-pdf")
        // metin belgesi QuickLook'la
        app.buttons["Kapat"].tap()
        let metin = app.staticTexts["not.txt"]
        for _ in 0..<8 where !metin.exists || !metin.isHittable { app.swipeUp(); sleep(1) }
        metin.tap()
        XCTAssertTrue(app.descendants(matching: .any)["belgeAcik"].waitForExistence(timeout: 20), "metin açılmadı")
        sleep(3)
        ekran(app, "9-metin")
    }

    func ekran(_ app: XCUIApplication, _ ad: String) {
        let e = XCTAttachment(screenshot: app.screenshot())
        e.name = ad
        e.lifetime = .keepAlways
        add(e)
    }
}
