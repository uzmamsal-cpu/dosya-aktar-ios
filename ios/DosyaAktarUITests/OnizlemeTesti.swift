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
        // satır alttaki düğmenin altında kalmasın (düğmeden sürüklemek listeyi kaydırmaz): liste ortasından kaydır
        for _ in 0..<6 where alt.exists && satir.frame.maxY > alt.frame.minY - 8 { liste.swipeUp(); sleep(1) }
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
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Şantiye ölçüleri'")).firstMatch
            .waitForExistence(timeout: 5), "metnin içi görünmüyor")
        ekran(app, "9-metin")
        // Word belgesi WebKit'le
        app.buttons["Kapat"].tap()
        let word = app.staticTexts["teklif.docx"]
        for _ in 0..<8 where !word.exists || !word.isHittable { app.swipeUp(); sleep(1) }
        word.tap()
        sleep(6) // iner, tam ekran önizleme açılır
        ekran(app, "10-word")
        kapatOnizleme(app)
        // Excel
        app.buttons["Kapat"].tap()
        let excel = app.staticTexts["liste.xlsx"]
        for _ in 0..<8 where !excel.exists || !excel.isHittable { app.swipeDown(); sleep(1) }
        excel.tap()
        sleep(6)
        ekran(app, "11-excel")
        kapatOnizleme(app)
        XCTAssertTrue(app.buttons["Belgeyi aç"].waitForExistence(timeout: 5), "önizleme kapanınca belge ekranına dönülmedi")
        // İlk ekran: Son dosyalar
        app.buttons["Kapat"].tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let son = app.staticTexts["Son dosyalar"]
        XCTAssertTrue(son.waitForExistence(timeout: 15), "ilk ekranda Son dosyalar yok")
        son.tap()
        XCTAssertTrue(app.navigationBars["Son dosyalar"].waitForExistence(timeout: 15), "Son dosyalar açılmadı")
        sleep(3) // liste gelsin
        XCTAssertFalse(app.staticTexts["Son 7 günde kaydedilen dosya yok"].exists, "Son dosyalar boş")
        XCTAssertGreaterThan(app.collectionViews.firstMatch.cells.count, 1)
        ekran(app, "12-son-dosyalar")
        // Adla arama (ilk ekrana dönüp deneme klasörüne gir, orada ara)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let aramaKutusu = app.searchFields.firstMatch
        if !aramaKutusu.waitForExistence(timeout: 5) { app.collectionViews.firstMatch.swipeDown() }
        XCTAssertTrue(aramaKutusu.waitForExistence(timeout: 5), "arama kutusu yok")
        aramaKutusu.tap()
        aramaKutusu.typeText("klasor")
        XCTAssertTrue(app.staticTexts["Klasör"].waitForExistence(timeout: 20), "arama sonucu gelmedi")
        sleep(1)
        ekran(app, "13-arama")
    }

    /// Apple'ın tam ekran önizlemesindeki "Bitti" düğmesi (dil İngilizce ya da Türkçe olabilir).
    func kapatOnizleme(_ app: XCUIApplication) {
        for ad in ["Done", "Bitti"] where app.buttons[ad].exists { app.buttons[ad].tap(); sleep(1); return }
        app.swipeDown(velocity: .fast) // düğme bulunamazsa aşağı çekerek kapanır
        sleep(1)
    }

    func ekran(_ app: XCUIApplication, _ ad: String) {
        let e = XCTAttachment(screenshot: app.screenshot())
        e.name = ad
        e.lifetime = .keepAlways
        add(e)
    }
}
