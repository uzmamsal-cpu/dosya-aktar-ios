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
        XCTAssertTrue(app.buttons["Paylaş"].exists, "bakılan belgede Paylaş yok")
        // metin belgesi QuickLook'la
        app.buttons["Kapat"].tap()
        satiraDokun(app, app.staticTexts["not.txt"])
        XCTAssertTrue(app.descendants(matching: .any)["belgeAcik"].waitForExistence(timeout: 20), "metin açılmadı")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Şantiye ölçüleri'")).firstMatch
            .waitForExistence(timeout: 5), "metnin içi görünmüyor")
        ekran(app, "9-metin")
        // DWG: önizlemesi yok, dokununca adı ve Paylaş görünür (seçilmez)
        app.buttons["Kapat"].tap()
        satiraDokun(app, app.staticTexts["cizim.dwg"])
        XCTAssertTrue(app.descendants(matching: .any)["belgeAcik"].waitForExistence(timeout: 20), "çizim açılmadı")
        XCTAssertTrue(app.buttons["Paylaş"].exists, "çizimde Paylaş yok")
        ekran(app, "9b-cizim")
        // Word ve Excel Apple'ın tam ekran önizlemesinde (ayrı süreç: kapatma düğmesine test dokunamaz,
        // her belgeden sonra uygulama yeniden açılır). İçerik bulutta yavaş gelir: yazısı beklenir.
        for (ad, icerik, resim) in [("teklif.docx", "çamaşır", "10-word"), ("liste.xlsx", "Kurutma", "11-excel")] {
            yenidenAc(app, klasor: true)
            let satir = app.staticTexts[ad]
            XCTAssertTrue(app.collectionViews.firstMatch.waitForExistence(timeout: 30))
            sleep(2)
            satiraDokun(app, satir)
            let yazi = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", icerik)).firstMatch
            XCTAssertTrue(yazi.waitForExistence(timeout: 90), "\(ad) içeriği görünmedi")
            ekran(app, resim)
        }
        // İlk ekran: Son dosyalar
        yenidenAc(app, klasor: false)
        let son = app.staticTexts["Son dosyalar"]
        XCTAssertTrue(son.waitForExistence(timeout: 15), "ilk ekranda Son dosyalar yok")
        son.tap()
        XCTAssertTrue(app.navigationBars["Son dosyalar"].waitForExistence(timeout: 15), "Son dosyalar açılmadı")
        sleep(3) // liste gelsin
        XCTAssertFalse(app.staticTexts["Son 7 günde kaydedilen dosya yok"].exists, "Son dosyalar boş")
        XCTAssertGreaterThan(app.collectionViews.firstMatch.cells.count, 1)
        ekran(app, "12-son-dosyalar")
        // Adla arama (ilk ekranda; bulutta ilk ekranın yerleri deneme klasörünü de içerir)
        app.navigationBars.buttons["BackButton"].tap()
        let aramaKutusu = app.searchFields.firstMatch
        if !aramaKutusu.waitForExistence(timeout: 5) { app.collectionViews.firstMatch.swipeDown() }
        XCTAssertTrue(aramaKutusu.waitForExistence(timeout: 5), "arama kutusu yok")
        aramaKutusu.tap()
        aramaKutusu.typeText("klasor")
        XCTAssertTrue(app.staticTexts["Klasör"].waitForExistence(timeout: 20), "arama sonucu gelmedi")
        sleep(1)
        ekran(app, "13-arama")
        // Fotoğrafa bakarken Paylaş: asıl fotoğraf iner, iOS paylaşım sayfası açılır
        yenidenAc(app, klasor: true)
        XCTAssertTrue(app.collectionViews.firstMatch.waitForExistence(timeout: 30))
        sleep(2)
        satiraDokun(app, app.staticTexts["resim.png"])
        let paylas = app.buttons["Paylaş"]
        XCTAssertTrue(paylas.waitForExistence(timeout: 15), "fotoğrafta Paylaş yok")
        paylas.tap()
        _ = app.otherElements["ActivityListView"].waitForExistence(timeout: 20) // iOS'un kendi sayfası: adı sürüme göre değişebilir
        sleep(2)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "yeniden deneyin")).firstMatch.exists, "fotoğraf inmedi")
        ekran(app, "14-foto-paylas")
    }

    /// Satırı üstteki başlığın ve alttaki düğmenin arasına getirip dokunur
    /// (hızlı kaydırma fazla gidince satır yarı saydam başlığın altında kalıp dokunuş başlığa gidiyordu).
    func satiraDokun(_ app: XCUIApplication, _ satir: XCUIElement) {
        let liste = app.collectionViews.firstMatch
        for _ in 0..<8 where !satir.exists { liste.swipeUp(velocity: .slow); sleep(1) }
        for _ in 0..<16 where !satir.exists { liste.swipeDown(velocity: .slow); sleep(1) } // satır yukarıda kalmış olabilir
        guard satir.exists else { return XCTFail("satır listede yok") }
        let ust = app.navigationBars.firstMatch.frame.maxY + 8
        let gonder = app.buttons["Telefondan gönder"]
        let alt = (gonder.exists ? gonder.frame.minY : app.frame.maxY) - 8
        for _ in 0..<8 {
            let f = satir.frame
            let dy: CGFloat = f.minY < ust ? 180 : (f.maxY > alt ? -180 : 0) // artı: içerik aşağı iner
            if dy == 0 { break }
            let bas = liste.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            bas.press(forDuration: 0.05, thenDragTo: bas.withOffset(CGVector(dx: 0, dy: dy)))
            sleep(1)
        }
        satir.tap()
    }

    func yenidenAc(_ app: XCUIApplication, klasor: Bool) {
        app.terminate()
        app.launchEnvironment["DOSYA_AKTAR_YOL"] = klasor ? "/tmp/dosya-aktar-deneme" : nil
        app.launch()
    }

    func ekran(_ app: XCUIApplication, _ ad: String) {
        let e = XCTAttachment(screenshot: app.screenshot())
        e.name = ad
        e.lifetime = .keepAlways
        add(e)
    }
}
