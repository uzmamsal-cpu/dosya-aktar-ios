import AVFoundation
import Photos
import UIKit
import XCTest
@testable import DosyaAktar

/// Bulutta sanal iPhone'da, Mac'teki deneme sunucusuna (aynı aktar.py) karşı koşar. araclar/sanal-deneme.sh hazırlar.
final class AktarimTestleri: XCTestCase {
    let klasor = "/tmp/dosya-aktar-deneme"
    static let boyut = 5_000_123

    /// Deneme sunucusundaki rastgele.bin ile aynı içerik (araclar/deneme_sunucu.py aynı formülle yazar).
    static func ornek(_ n: Int) -> Data { Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 8)) }) }

    override func setUp() async throws {
        try await Sunucu.shared.giris(pin: "2468")
    }

    func bitmesini(_ a: Aktarim, _ adet: Int, sure: TimeInterval = 180) async throws -> [Satir] {
        let son = Date().addingTimeInterval(sure)
        while Date() < son {
            let s = await MainActor.run { a.satirlar }
            if s.count >= adet && s.allSatisfy(\.bitti) { return s }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        let s = await MainActor.run { a.satirlar }
        XCTFail("Zaman aşımı: \(s.map { "\($0.ad): \($0.yazi)" })")
        return s
    }

    var belgeler: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    func testYanlisPinGirmez() async throws {
        do {
            try await Sunucu.shared.giris(pin: "0000")
            XCTFail("yanlış PIN kabul edildi")
        } catch {
            XCTAssertEqual(error.localizedDescription, "PIN yanlış")
        }
    }

    func testListeVeAgac() async throws {
        let l = try await Sunucu.shared.liste(klasor)
        XCTAssertTrue(l.ogeler.contains { $0.ad == "rastgele.bin" && $0.boyut == Int64(Self.boyut) })
        let a = try await Sunucu.shared.agac(klasor + "/Klasör")
        XCTAssertEqual(Set(a.dosyalar.map(\.goreli)), ["Klasör/alt/ş.txt", "Klasör/b+c&d.txt"])
        XCTAssertEqual(a.atlanan, 1, "okunamayan alt klasör sayılmadı")
    }

    func testIndirBirebirVeTarih() async throws {
        let a = Aktarim(ayar: .default)
        let l = try await Sunucu.shared.liste(klasor)
        let o = try XCTUnwrap(l.ogeler.first { $0.ad == "rastgele.bin" })
        try await a.al([o], fotograflara: false)
        let s = try await bitmesini(a, 1)
        XCTAssertFalse(s[0].hatali, s[0].yazi)
        let yer = belgeler.appendingPathComponent(s[0].ad)
        XCTAssertEqual(try Data(contentsOf: yer), Self.ornek(Self.boyut))
        let tarih = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: yer.path)[.modificationDate] as? Date)
        XCTAssertEqual(tarih.timeIntervalSince1970, 1_700_000_000, accuracy: 1)
    }

    func testBuyukKlasorSorulur() async throws {
        let a = Aktarim(ayar: .default)
        let l = try await Sunucu.shared.liste(klasor)
        let o = try XCTUnwrap(l.ogeler.first { $0.ad == "Klasör" })
        let k = try await a.alinacaklar([o], fotograflara: false)
        XCTAssertEqual(k.gorevler.count, 2)
        XCTAssertEqual(k.bayt, Int64("şçğüöı".utf8.count + "artı ve".utf8.count))
        XCTAssertFalse(k.buyuk)
        var b = k
        b.bayt = 2 << 30
        XCTAssertTrue(b.buyuk)
        b.kusak = -1 // listelenirken Durdur'a basıldı: eklenmez
        await a.kuyrugaAl(b)
        let bos = await MainActor.run { a.satirlar.isEmpty }
        XCTAssertTrue(bos)
    }

    func testKlasorYapisiKorunur() async throws {
        let a = Aktarim(ayar: .default)
        let l = try await Sunucu.shared.liste(klasor)
        let o = try XCTUnwrap(l.ogeler.first { $0.ad == "Klasör" })
        let atlanan = try await a.al([o], fotograflara: false)
        XCTAssertEqual(atlanan, 1)
        let uyari = await MainActor.run { a.uyari }
        XCTAssertTrue(uyari?.hasPrefix("1 öğe alınamadı") == true, uyari ?? "uyarı yok")
        let s = try await bitmesini(a, 2)
        XCTAssertTrue(s.allSatisfy { !$0.hatali }, s.map(\.yazi).joined(separator: ", "))
        XCTAssertEqual(try String(contentsOf: belgeler.appendingPathComponent("Klasör/alt/ş.txt"), encoding: .utf8), "şçğüöı")
        XCTAssertEqual(try String(contentsOf: belgeler.appendingPathComponent("Klasör/b+c&d.txt"), encoding: .utf8), "artı ve")
    }

    func testGonderBirebirZorAd() async throws {
        let a = Aktarim(ayar: .default)
        let veri = Self.ornek(3_000_001)
        let url = Aktarim.giden.appendingPathComponent(UUID().uuidString)
        try veri.write(to: url)
        let sha = try Ozet.dosya(url)
        await MainActor.run {
            a.gonder(dosya: url, ad: "ş + & = ?.bin", sha: sha, tarih: Date(timeIntervalSince1970: 1_600_000_000), pcKlasor: klasor)
        }
        let s = try await bitmesini(a, 1)
        XCTAssertFalse(s[0].hatali, s[0].yazi)
        XCTAssertEqual(s[0].ad, "ş + & = _.bin") // "?" Windows'ta yasak
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "gönderilen geçici dosya silinmeli")
        // bilgisayardaki dosyayı geri indir: bayt bayt aynı, tarih korunmuş
        let l = try await Sunucu.shared.liste(klasor)
        let o = try XCTUnwrap(l.ogeler.first { $0.ad == s[0].ad })
        XCTAssertEqual(o.tarih ?? 0, 1_600_000_000, accuracy: 1)
        let geri = Aktarim(ayar: .default)
        try await geri.al([o], fotograflara: false)
        let g = try await bitmesini(geri, 1)
        XCTAssertEqual(try Data(contentsOf: belgeler.appendingPathComponent(g[0].ad)), veri)
    }

    func testBozukGelenKaydedilmez() async throws {
        var r = Sunucu.shared.istek("/api/yukle", [("klasor", klasor), ("ad", "bozuk.bin")], yontem: "PUT")
        r.setValue(String(repeating: "0", count: 64), forHTTPHeaderField: "X-SHA256")
        r.httpBody = Data("merhaba".utf8)
        let (_, y) = try await URLSession.shared.data(for: r)
        XCTAssertEqual((y as? HTTPURLResponse)?.statusCode, 422)
        let l = try await Sunucu.shared.liste(klasor)
        XCTAssertFalse(l.ogeler.contains { $0.ad == "bozuk.bin" })
    }

    /// Bağlantı koptu: bilgisayarda yarım kalan kısım tutulur, telefon nerede kaldığını sorup oradan sürdürür.
    func testKopanGonderimKaldigiYerdenSurer() async throws {
        Aktarim.dilim = 500_000 // gerçekte 256 MB; burada kalan 1,3 MB üç dilimde gider
        defer { Aktarim.dilim = 256 << 20 }
        let a = Aktarim(ayar: .default)
        let veri = Self.ornek(2_000_003)
        let url = Aktarim.giden.appendingPathComponent(UUID().uuidString)
        try veri.write(to: url)
        let sha = try Ozet.dosya(url)
        var g = Gorev(tur: .gonder, ad: "yarim.bin", kaynak: url.lastPathComponent, klasor: klasor, sha: sha)
        g.boyut = Int64(veri.count)
        // ilk 700 KB bilgisayara ulaşmış, sonra bağlantı kopmuş
        var r = Sunucu.shared.istek("/api/yukle", [("klasor", klasor), ("ad", g.ad), ("parca", g.parca), ("konum", "0"),
                                                   ("toplam", String(veri.count))], yontem: "PUT")
        r.setValue(sha, forHTTPHeaderField: "X-SHA256")
        let (d, y) = try await URLSession.shared.upload(for: r, from: veri.prefix(700_000))
        XCTAssertEqual((y as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(try JSONDecoder().decode(YuklemeYaniti.self, from: d).konum, 700_000)
        await MainActor.run { a.satirlariEkle([g]); a.surdur(g) }
        let s = try await bitmesini(a, 1)
        XCTAssertFalse(s[0].hatali, s[0].yazi)
        XCTAssertEqual(s[0].gorev.konum, 1_700_000, "baştan gönderdi ya da dilimlere bölmedi") // 700k → 1,2M → 1,7M → son
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let l = try await Sunucu.shared.liste(klasor)
        let o = try XCTUnwrap(l.ogeler.first { $0.ad == s[0].ad })
        let geri = Aktarim(ayar: .default)
        try await geri.al([o], fotograflara: false)
        let gg = try await bitmesini(geri, 1)
        XCTAssertEqual(try Data(contentsOf: belgeler.appendingPathComponent(gg[0].ad)), veri)
    }

    /// Bilgisayarın küçük resmi gelir; resmi olmayan dosyada simge kalır.
    func testOnizleme() async throws {
        let l = try await Sunucu.shared.liste(klasor)
        let resim = try XCTUnwrap(l.ogeler.first { $0.ad == "resim.png" })
        let kucuk = await Onizlemeler.shared.resim(resim, 160)
        XCTAssertEqual(try XCTUnwrap(kucuk).size.width, 160, accuracy: 1)
        XCTAssertNotNil(Onizlemeler.shared.hazir(resim, 160), "küçük resim bellekte tutulmalı")
        XCTAssertTrue(Onizlemeler.shared.resimli(resim))
        let buyuk = await Onizlemeler.shared.resim(resim, 1600)
        XCTAssertGreaterThan(try XCTUnwrap(buyuk).size.width, 160)
        XCTAssertNil(Onizlemeler.shared.hazir(resim, 1600), "büyük önizleme bellekte tutulmamalı")
        let bin = try XCTUnwrap(l.ogeler.first { $0.ad == "rastgele.bin" })
        let yok = await Onizlemeler.shared.resim(bin, 160)
        XCTAssertNil(yok)
        XCTAssertFalse(Onizlemeler.shared.resimli(bin))
    }

    /// Oturum bir an düşerse küçük resim "yok" sayılmaz: PIN girilince gelir.
    func testOturumDusunceResimKaybolmaz() async throws {
        let o = Oge(ad: "resim.png", yol: klasor + "/resim.png", klasor: false, boyut: 1, tarih: 4242) // yeni önbellek anahtarı
        Sunucu.shared.cikis()
        let yok = await Onizlemeler.shared.resim(o, 160)
        XCTAssertNil(yok)
        XCTAssertTrue(Onizlemeler.shared.resimli(o), "oturum düşünce önizlemesi yok sayıldı")
        try await Sunucu.shared.giris(pin: "2468")
        let var_ = await Onizlemeler.shared.resim(o, 160)
        XCTAssertNotNil(var_)
    }

    /// Dosyalar'dan kopyalama olmazsa yarım kopya kalmaz, satır hatalı biter.
    func testKopyalanamayanArtikBirakmaz() async throws {
        let a = Aktarim(ayar: .default)
        let klasorUrl = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: klasorUrl, withIntermediateDirectories: true)
        let once = Set(try FileManager.default.contentsOfDirectory(atPath: Aktarim.giden.path))
        await a.dosyalardan([klasorUrl], pcKlasor: klasor)
        let s = try await bitmesini(a, 1)
        XCTAssertTrue(s[0].hatali)
        XCTAssertEqual(s[0].yazi, "Dosya okunamadı")
        let sonra = Set(try FileManager.default.contentsOfDirectory(atPath: Aktarim.giden.path))
        XCTAssertTrue(sonra.subtracting(once).isEmpty, "yarım kopya kaldı: \(sonra.subtracting(once))")
    }

    /// Geçmiş yazma: 20.000 satır ne kadar sürüyor (bulut kaydında görünür); aralık büyük listede uzar.
    func testGecmisYazmaOlcumu() throws {
        let satirlar = (0..<20_000).map { i in
            Satir(gorev: Gorev(tur: .al, ad: "IMG_\(i).JPG", kaynak: "C:/Users/x/Pictures/2024/IMG_\(i).JPG", klasor: "Pictures/2024"),
                  ad: "IMG_\(i).JPG")
        }
        let bas = Date()
        let veri = try JSONEncoder().encode(satirlar)
        try veri.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("olcum.json"), options: .atomic)
        print("OLCUM gecmis 20000 satir: \(Int(Date().timeIntervalSince(bas) * 1000)) ms, \(veri.count / 1024) KB")
        XCTAssertEqual(Aktarim.kayitAraligi(100), 1)
        XCTAssertEqual(Aktarim.kayitAraligi(2000), 1)
        XCTAssertEqual(Aktarim.kayitAraligi(4000), 2)
        XCTAssertEqual(Aktarim.kayitAraligi(20_000), 10)
        XCTAssertEqual(Aktarim.kayitAraligi(500_000), 30)
    }

    /// Yer bitince doğru yazı; eski oturumun cevabı yeni oturumu düşürmez.
    func testHataEslemeleri() {
        let yer = "Telefonda yer kalmadı"
        XCTAssertEqual(Aktarim.okumaHatasi(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))), yer)
        XCTAssertEqual(Aktarim.okumaHatasi(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)), yer)
        let sarili = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                             userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])
        XCTAssertEqual(Aktarim.okumaHatasi(sarili), yer)
        XCTAssertEqual(Aktarim.okumaHatasi(NSError(domain: NSPOSIXErrorDomain, code: Int(EISDIR))), "Dosya okunamadı")
        XCTAssertFalse(Aktarim.yerHatasi(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotWriteToFile))) // yer bol
        XCTAssertTrue(Aktarim.eskiOturum("oturum=eski", simdiki: "yeni"))
        XCTAssertFalse(Aktarim.eskiOturum("oturum=yeni", simdiki: "yeni"))
        XCTAssertFalse(Aktarim.eskiOturum("oturum=eski", simdiki: nil)) // oturum yok: PIN sorulur
        XCTAssertFalse(Aktarim.eskiOturum(nil, simdiki: "yeni")) // çerez bilinmiyor: PIN sorulur, döngü yok
        // ulaşılamayınca hangisinin kapalı olduğu söylenir
        XCTAssertEqual(SunucuHatasi.baglantiYok(URLError(.cannotFindHost)).errorDescription, "Telefonda Tailscale kapalı")
        XCTAssertEqual(SunucuHatasi.baglantiYok(URLError(.notConnectedToInternet)).errorDescription, "Telefonda internet yok")
        XCTAssertEqual(SunucuHatasi.baglantiYok(kod: 502).errorDescription, "Bilgisayardaki Dosya Aktar kapalı")
        XCTAssertEqual(SunucuHatasi.baglantiYok(URLError(.timedOut)).errorDescription, "Bilgisayar kapalı ya da uykuda")
        XCTAssertEqual(SunucuHatasi.baglantiYok().errorDescription, "Bilgisayar kapalı ya da uykuda")
    }

    /// Fotoğraf uyarısı: izinsiz ve kaynağı çıkmayan ayrı ayrı söylenir.
    func testFotoUyarisi() {
        XCTAssertNil(Aktarim.fotoUyarisi(izinsiz: 0, kaynaksiz: 0))
        XCTAssertEqual(Aktarim.fotoUyarisi(izinsiz: 0, kaynaksiz: 1), "1 fotoğraf alınamadı")
        XCTAssertEqual(Aktarim.fotoUyarisi(izinsiz: 2, kaynaksiz: 3)?.components(separatedBy: "\n").count, 2)
    }

    /// Uygulama açılırken Anahtarlık okunamadıysa (ilk kilit açılmadı) oturum sonradan okunur.
    func testOturumSonradanOkunur() async throws {
        Sunucu.shared.cikis()
        Anahtarlik.yaz("sonradan123")
        XCTAssertEqual(Sunucu.shared.istek("/api/liste").value(forHTTPHeaderField: "Cookie"), "oturum=sonradan123")
        try await Sunucu.shared.giris(pin: "2468")
    }

    /// Klasör alınamazsa (yok, çok büyük) uyarı ekrandan bağımsız kalır.
    func testAlinamayanKlasorUyarir() async throws {
        let a = Aktarim(ayar: .default)
        await a.alVeUyar([Oge(ad: "yok", yol: klasor + "/boyle-klasor-yok", klasor: true, boyut: nil, tarih: nil)], fotograflara: false)
        let uyari = await MainActor.run { a.uyari }
        XCTAssertNotNil(uyari)
        let satir = await MainActor.run { a.satirlar.count }
        XCTAssertEqual(satir, 0)
    }

    /// Gitmiş ama geçmişe "bitti" yazılamamış gönderim (çökme): açılınca yeniden gönderilmez, hatalı da görünmez.
    func testGitmisGonderimCokmedenSonraTamamlanir() async throws {
        let veri = Self.ornek(333_333)
        let url = Aktarim.giden.appendingPathComponent(UUID().uuidString)
        try veri.write(to: url)
        let sha = try Ozet.dosya(url)
        let ad = UUID().uuidString + ".bin"
        let a = Aktarim(ayar: .default)
        await MainActor.run { a.gonder(dosya: url, ad: ad, sha: sha, tarih: nil, pcKlasor: klasor) }
        let s = try await bitmesini(a, 1)
        XCTAssertFalse(s[0].hatali, s[0].yazi)
        try? FileManager.default.removeItem(at: url)
        var g = s[0].gorev // geçmişte bitmemiş, Giden'deki kopya silinmiş hâli
        g.sorgu = false
        let dosya = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try JSONEncoder().encode([Satir(gorev: g, ad: g.ad)]).write(to: dosya)
        let b = await MainActor.run { Aktarim(ayar: .default, gecmis: dosya) }
        let s2 = try await bitmesini(b, 1)
        XCTAssertFalse(s2[0].hatali, s2[0].yazi)
        XCTAssertEqual(s2[0].ad, ad)
        let l = try await Sunucu.shared.liste(klasor)
        XCTAssertEqual(l.ogeler.filter { $0.ad.hasPrefix((ad as NSString).deletingPathExtension) }.count, 1, "ikinci kopya oluştu")
    }

    /// Olmayan aktarım "Yeniden dene" ile tamamlanır.
    func testOlmayanYenidenDenenir() async throws {
        let a = Aktarim(ayar: .default)
        let o = Oge(ad: "sonra.bin", yol: klasor + "/sonra.bin", klasor: false, boyut: nil, tarih: nil)
        try await a.al([o], fotograflara: false)
        var s = try await bitmesini(a, 1)
        XCTAssertTrue(s[0].hatali)
        XCTAssertEqual(s[0].yazi, "Dosya bulunamadı")
        // dosya bilgisayara konur, sonra yeniden denenir
        let veri = Self.ornek(123_457)
        let url = Aktarim.giden.appendingPathComponent(UUID().uuidString)
        try veri.write(to: url)
        let yukle = Aktarim(ayar: .default)
        let sha = try Ozet.dosya(url)
        await MainActor.run { yukle.gonder(dosya: url, ad: "sonra.bin", sha: sha, tarih: nil, pcKlasor: klasor) }
        _ = try await bitmesini(yukle, 1)
        await MainActor.run { a.yenidenDene() }
        s = try await bitmesini(a, 1)
        XCTAssertFalse(s[0].hatali, s[0].yazi)
        XCTAssertEqual(try Data(contentsOf: belgeler.appendingPathComponent(s[0].ad)), veri)
    }

    /// Uygulama kapanıp açılınca: yarım kalan iniş baştan kurulur ve biter, geçmiş kaybolmaz.
    func testKapanincaYarimKalanSurer() async throws {
        let dosya = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        let l = try await Sunucu.shared.liste(klasor)
        let o = try XCTUnwrap(l.ogeler.first { $0.ad == "rastgele.bin" })
        var yarim = Satir(gorev: Gorev(tur: .al, ad: o.ad, kaynak: o.yol, klasor: "Yarım"), ad: o.ad)
        yarim.yazi = "Alınıyor"
        yarim.oran = 0.4
        var biten = Satir(gorev: Gorev(tur: .gonder, ad: "eski.jpg", kaynak: "", klasor: klasor), ad: "eski.jpg")
        biten.bitti = true
        biten.yazi = "Birebir doğrulandı ✓"
        try JSONEncoder().encode([yarim, biten]).write(to: dosya)
        let a = await MainActor.run { Aktarim(ayar: .default, gecmis: dosya) } // uygulama yeniden açıldı
        let s = try await bitmesini(a, 2)
        let inen = try XCTUnwrap(s.first { $0.id == yarim.id })
        XCTAssertFalse(inen.hatali, inen.yazi)
        XCTAssertEqual(try Data(contentsOf: belgeler.appendingPathComponent("Yarım").appendingPathComponent(inen.ad)),
                       Self.ornek(Self.boyut))
        await MainActor.run { a.kaydet() }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let kayitli = try JSONDecoder().decode([Satir].self, from: Data(contentsOf: dosya))
        XCTAssertEqual(Set(kayitli.map(\.id)), [yarim.id, biten.id])
        XCTAssertTrue(kayitli.allSatisfy { $0.bitti && !$0.hatali })
    }

    /// İnmiş ama doğrulanmadan kalmış dosya: uygulama açılınca yeniden inmeden doğrulanıp yerine konur.
    func testInenDosyaKapanincaYenidenInmez() async throws {
        let dosya = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        let veri = Self.ornek(222_222)
        let ad = UUID().uuidString + ".bin"
        try veri.write(to: Aktarim.gelen.appendingPathComponent(ad))
        let sahipsiz = Aktarim.gelen.appendingPathComponent(UUID().uuidString)
        try Data("x".utf8).write(to: sahipsiz)
        var g = Gorev(tur: .al, ad: "inmisti.bin", kaynak: klasor + "/boyle-bir-dosya-yok.bin", klasor: "Inmis")
        g.inen = ad
        g.sha = try Ozet.dosya(Aktarim.gelen.appendingPathComponent(ad))
        g.tarih = 1_650_000_000
        var satir = Satir(gorev: g, ad: g.ad)
        satir.yazi = "Doğrulanıyor"
        try JSONEncoder().encode([satir]).write(to: dosya)
        let a = await MainActor.run { Aktarim(ayar: .default, gecmis: dosya) } // uygulama yeniden açıldı
        XCTAssertFalse(FileManager.default.fileExists(atPath: sahipsiz.path), "sahipsiz dosya kalmamalı")
        let s = try await bitmesini(a, 1)
        XCTAssertFalse(s[0].hatali, s[0].yazi) // yeniden inseydi "Dosya bulunamadı" olurdu
        let yer = belgeler.appendingPathComponent("Inmis").appendingPathComponent(s[0].ad)
        XCTAssertEqual(try Data(contentsOf: yer), veri)
        let tarih = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: yer.path)[.modificationDate] as? Date)
        XCTAssertEqual(tarih.timeIntervalSince1970, 1_650_000_000, accuracy: 1)
    }

    /// Temizle: vazgeçilen gönderimin bilgisayardaki yarım dosyası da silinir.
    func testTemizleBilgisayardakiYarimiSiler() async throws {
        let veri = Self.ornek(900_000)
        let url = Aktarim.giden.appendingPathComponent(UUID().uuidString)
        try veri.write(to: url)
        let sha = try Ozet.dosya(url)
        try FileManager.default.removeItem(at: url)
        var g = Gorev(tur: .gonder, ad: "vazgecildi.bin", kaynak: url.lastPathComponent, klasor: klasor, sha: sha)
        g.boyut = Int64(veri.count)
        var r = Sunucu.shared.istek("/api/yukle", [("klasor", klasor), ("ad", g.ad), ("parca", g.parca), ("konum", "0"),
                                                   ("toplam", String(veri.count))], yontem: "PUT")
        r.setValue(sha, forHTTPHeaderField: "X-SHA256")
        _ = try await URLSession.shared.upload(for: r, from: veri.prefix(300_000))
        func konum() async throws -> Int64 {
            var d = Sunucu.shared.istek("/api/yukle/durum", [("klasor", klasor), ("ad", g.ad), ("parca", g.parca),
                                                             ("toplam", String(veri.count))])
            d.setValue(sha, forHTTPHeaderField: "X-SHA256")
            return try JSONDecoder().decode(YuklemeYaniti.self, from: try await URLSession.shared.data(for: d).0).konum
        }
        let yarim = try await konum()
        XCTAssertEqual(yarim, 300_000)
        var satir = Satir(gorev: g, ad: g.ad)
        satir.bitti = true
        satir.hatali = true
        satir.yazi = "Durduruldu"
        let dosya = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try JSONEncoder().encode([satir]).write(to: dosya)
        let a = await MainActor.run { Aktarim(ayar: .default, gecmis: dosya) }
        await MainActor.run { a.temizle() }
        var kalan: Int64 = -1
        for _ in 0..<50 {
            kalan = try await konum()
            if kalan == 0 { break }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTAssertEqual(kalan, 0, "bilgisayardaki yarım dosya silinmedi")
        let bos = await MainActor.run { a.satirlar.isEmpty }
        XCTAssertTrue(bos)
    }

    /// Sırada iş varken ekran kendiliğinden kapanmaz; hepsi başlayınca yine kapanabilir.
    func testSiradaIsVarkenEkranKapanmaz() async throws {
        Aktarim.ayniAnda = 0 // hiçbiri başlamasın: hepsi sırada beklesin
        defer { Aktarim.ayniAnda = 32 }
        let a = Aktarim(ayar: .default)
        var dosyalar: [(URL, String)] = []
        for i in 0..<2 {
            let url = Aktarim.giden.appendingPathComponent(UUID().uuidString)
            try Self.ornek(10_000 + i).write(to: url)
            dosyalar.append((url, try Ozet.dosya(url)))
        }
        let sirada = await MainActor.run { () -> Bool in
            a.gonder(dosya: dosyalar[0].0, ad: "ekran0.bin", sha: dosyalar[0].1, tarih: nil, pcKlasor: klasor)
            return UIApplication.shared.isIdleTimerDisabled
        }
        XCTAssertTrue(sirada, "sırada iş varken ekran kapanabiliyor")
        let basladi = await MainActor.run { () -> Bool in
            Aktarim.ayniAnda = 32
            a.gonder(dosya: dosyalar[1].0, ad: "ekran1.bin", sha: dosyalar[1].1, tarih: nil, pcKlasor: klasor)
            return UIApplication.shared.isIdleTimerDisabled
        }
        XCTAssertFalse(basladi, "hepsi başladı: ekran kendiliğinden kapanabilmeli")
        let s = try await bitmesini(a, 2)
        XCTAssertTrue(s.allSatisfy { !$0.hatali }, s.map(\.yazi).joined(separator: ", "))
        let son = await MainActor.run { UIApplication.shared.isIdleTimerDisabled }
        XCTAssertFalse(son)
    }

    /// Bekleyen dosyalar ve geçmiş iCloud yedeğine girmez.
    func testYedegeGirmez() throws {
        for u in [Aktarim.giden, Aktarim.gelen, Aktarim.destek("Gecmis")] {
            XCTAssertEqual(try u.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, u.lastPathComponent)
        }
    }

    /// 0 baytlık dosya iki yönde de birebir.
    func testBosDosyaGiderVeGelir() async throws {
        let a = Aktarim(ayar: .default)
        let url = Aktarim.giden.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url)
        let sha = try Ozet.dosya(url)
        await MainActor.run { a.gonder(dosya: url, ad: "bos.txt", sha: sha, tarih: nil, pcKlasor: klasor) }
        let s = try await bitmesini(a, 1)
        XCTAssertFalse(s[0].hatali, s[0].yazi)
        let l = try await Sunucu.shared.liste(klasor)
        let o = try XCTUnwrap(l.ogeler.first { $0.ad == s[0].ad })
        XCTAssertEqual(o.boyut, 0)
        let geri = Aktarim(ayar: .default)
        try await geri.al([o], fotograflara: false)
        let g = try await bitmesini(geri, 1)
        XCTAssertFalse(g[0].hatali, g[0].yazi)
        XCTAssertEqual(try Data(contentsOf: belgeler.appendingPathComponent(g[0].ad)).count, 0)
    }

    /// Klasörler önce, adlar doğal sırada; çok öğede de doğru.
    func testSiralama() {
        let ogeler = (0..<20_000).map { Oge(ad: "IMG_\($0).JPG", yol: "/k/\($0)", klasor: $0 % 1000 == 0, boyut: 1, tarih: nil) }
        let s = KlasorEkrani.sirala(ogeler.shuffled(), kok: false)
        XCTAssertEqual(s.prefix(20).allSatisfy(\.klasor), true)
        XCTAssertEqual(s[20].ad, "IMG_1.JPG")
        XCTAssertEqual(s[21].ad, "IMG_2.JPG") // 2, 10'dan önce
        XCTAssertEqual(KlasorEkrani.sirala(ogeler, kok: true).map(\.yol), ogeler.map(\.yol))
    }

    /// Bilgisayar kapalıyken (hiç ilerleme yok) ekran sabaha kadar açık kalmaz.
    func testHareketYoksaEkranSerbest() async throws {
        Aktarim.ayniAnda = 0 // hiçbiri başlamasın: ilerleme olmaz
        Aktarim.hareketsizSinir = 1
        defer { Aktarim.ayniAnda = 32; Aktarim.hareketsizSinir = 120 }
        let a = Aktarim(ayar: .default)
        let url = Aktarim.giden.appendingPathComponent(UUID().uuidString)
        try Self.ornek(1000).write(to: url)
        let sha = try Ozet.dosya(url)
        let once = await MainActor.run { () -> Bool in
            a.gonder(dosya: url, ad: "durgun.bin", sha: sha, tarih: nil, pcKlasor: klasor)
            return UIApplication.shared.isIdleTimerDisabled
        }
        XCTAssertTrue(once)
        try await Task.sleep(nanoseconds: 2_500_000_000)
        let sonra = await MainActor.run { UIApplication.shared.isIdleTimerDisabled }
        XCTAssertFalse(sonra, "hiç ilerleme yokken ekran açık kalıyor")
        await MainActor.run { a.durdur() }
    }

    /// İnen dosya doğrulanırken ekran kapanmaz (büyük dosyada doğrulama yarıda kalmasın), bitince kapanabilir.
    func testDogrulanirkenEkranAcik() async throws {
        let a = Aktarim(ayar: .default)
        let ad = UUID().uuidString + ".bin"
        try Self.ornek(333_333).write(to: Aktarim.gelen.appendingPathComponent(ad))
        var g = Gorev(tur: .al, ad: "dogrulama.bin", kaynak: klasor + "/boyle-bir-dosya-yok.bin", klasor: "Dogrulama")
        g.inen = ad
        g.sha = try Ozet.dosya(Aktarim.gelen.appendingPathComponent(ad))
        let acik = await MainActor.run { () -> Bool in
            a.satirlariEkle([g])
            a.surdur(g)
            return UIApplication.shared.isIdleTimerDisabled
        }
        XCTAssertTrue(acik, "doğrulanırken ekran kapanabiliyor")
        let s = try await bitmesini(a, 1)
        XCTAssertFalse(s[0].hatali, s[0].yazi)
        let son = await MainActor.run { UIApplication.shared.isIdleTimerDisabled }
        XCTAssertFalse(son)
    }

    /// Fotoğraflar'dan hazırlanırken Durdur: satır durur, sonraki gönderim takılmadan biter.
    func testHazirlanirkenDurdurTakilmaz() async throws {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
            return XCTFail("sanal iPhone'da Fotoğraflar izni yok")
        }
        let jpeg = FileManager.default.temporaryDirectory.appendingPathComponent("IMG_0100.JPG")
        try UIGraphicsImageRenderer(size: CGSize(width: 1600, height: 1200)).jpegData(withCompressionQuality: 1) { c in
            for i in 0..<60 {
                UIColor(hue: CGFloat(i) / 60, saturation: 0.8, brightness: 0.9, alpha: 1).setFill()
                c.fill(CGRect(x: i * 27, y: (i * 37) % 1200, width: 300, height: 200))
            }
        }.write(to: jpeg)
        let eklenen = try await Fotograf.kaydet(jpeg, ad: "IMG_0100.JPG", video: false)
        let kimlik = try XCTUnwrap(eklenen)
        let a = Aktarim(ayar: .default)
        _ = await a.fotograflardan([kimlik], pcKlasor: klasor)
        await MainActor.run { a.durdur() }
        var s = try await bitmesini(a, 1, sure: 30)
        XCTAssertEqual(s[0].yazi, "Durduruldu")
        _ = await a.fotograflardan([kimlik], pcKlasor: klasor) // kuyruk takılmadıysa bu biter
        s = try await bitmesini(a, 2, sure: 60)
        XCTAssertFalse(s[0].hatali, s[0].yazi)
        let l = try await Sunucu.shared.liste(klasor)
        XCTAssertTrue(l.ogeler.contains { $0.ad == "IMG_0100.JPG" })
    }

    /// Yarıda kalmış Fotoğraflar gönderimi yeniden hazırlanınca olmayan "kalan kısım"dan değil, bilgisayara sorarak sürer.
    func testYenidenHazirlananFotografSurer() async throws {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
            return XCTFail("sanal iPhone'da Fotoğraflar izni yok")
        }
        let jpeg = FileManager.default.temporaryDirectory.appendingPathComponent("IMG_0200.JPG")
        try UIGraphicsImageRenderer(size: CGSize(width: 800, height: 600)).jpegData(withCompressionQuality: 1) { c in
            UIColor.orange.setFill(); c.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
        }.write(to: jpeg)
        let eklenen = try await Fotograf.kaydet(jpeg, ad: "IMG_0200.JPG", video: false)
        let kimlik = try XCTUnwrap(eklenen)
        let varlik = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [kimlik], options: nil).firstObject)
        let ad = "YARIM-\(UUID().uuidString.prefix(6)).JPG"
        var g = Gorev(tur: .gonder, ad: ad, kaynak: "", klasor: klasor)
        g.varlik = kimlik
        g.kaynakTuru = try XCTUnwrap(Fotograf.kaynaklar(varlik).first).0.type.rawValue
        g.konum = 10_000 // önceki açılışta bu kadarı gitmiş sayılıyordu; telefondaki kopyalar yok
        let dosya = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try JSONEncoder().encode([Satir(gorev: g, ad: g.ad)]).write(to: dosya)
        let a = await MainActor.run { Aktarim(ayar: .default, gecmis: dosya) }
        let s = try await bitmesini(a, 1, sure: 60)
        XCTAssertFalse(s[0].hatali, s[0].yazi)
        let l = try await Sunucu.shared.liste(klasor)
        XCTAssertTrue(l.ogeler.contains { $0.ad == ad })
    }

    /// Okunamayan geçmiş, inmiş ama doğrulanmamış dosyaları silmez; bozuk dosya kenara alınır (Fable 22).
    func testBozukGecmisBekleyenleriSilmez() async throws {
        let dosya = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try Data("bozuk{".utf8).write(to: dosya)
        let inen = Aktarim.gelen.appendingPathComponent("bekleyen-" + UUID().uuidString)
        try Data("x".utf8).write(to: inen)
        _ = await MainActor.run { Aktarim(ayar: .default, gecmis: dosya) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: inen.path), "bekleyen dosya silindi")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dosya.appendingPathExtension("bozuk").path), "bozuk geçmiş kenara alınmadı")
        try? FileManager.default.removeItem(at: inen)
    }

    /// Dosyalar'dan çoklu seçim: ilki kopyalanırken hepsi listede görünür, sonra hepsi gider.
    func testDosyalardanHepsiBastanListede() async throws {
        let a = Aktarim(ayar: .default)
        let urller = try (0..<3).map { i -> URL in
            let u = FileManager.default.temporaryDirectory.appendingPathComponent("coklu-\(UUID().uuidString.prefix(6))-\(i).bin")
            try Self.ornek(i == 0 ? 20_000_000 : 40_000).write(to: u)
            return u
        }
        let is_ = Task { await a.dosyalardan(urller, pcKlasor: klasor) }
        var ilk = 0
        for _ in 0..<200 where ilk == 0 {
            ilk = await MainActor.run { a.satirlar.count }
            if ilk == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        XCTAssertEqual(ilk, 3, "sırası gelmeyenler listede görünmüyor")
        await is_.value
        let s = try await bitmesini(a, 3)
        XCTAssertEqual(s.filter(\.hatali).map(\.yazi), [])
        let l = try await Sunucu.shared.liste(klasor)
        for u in urller { XCTAssertTrue(l.ogeler.contains { $0.ad == u.lastPathComponent }, u.lastPathComponent) }
    }

    /// Kaynak bozuksa (özet tutmuyor) dosya 3 denemeden sonra durur, sonsuz yeniden gönderilmez.
    func testBozukKaynakUcDenemedeDurur() async throws {
        let a = Aktarim(ayar: .default)
        let url = Aktarim.giden.appendingPathComponent(UUID().uuidString)
        try Self.ornek(50_000).write(to: url)
        await MainActor.run {
            a.gonder(dosya: url, ad: "bozuk-kaynak.bin", sha: String(repeating: "ab", count: 32), tarih: nil, pcKlasor: klasor)
        }
        let s = try await bitmesini(a, 1, sure: 120)
        XCTAssertTrue(s[0].hatali)
        XCTAssertEqual(s[0].yazi, "3 kez bozuk geldi")
        XCTAssertEqual(s[0].gorev.bozuk, 3)
        let l = try await Sunucu.shared.liste(klasor)
        XCTAssertFalse(l.ogeler.contains { $0.ad == "bozuk-kaynak.bin" })
    }

    /// Fotoğraflar'a eklenen dosya geri alındığında bayt bayt aynı mı; bilgisayara da aynı mı gidiyor.
    func testFotograflarBirebir() async throws {
        let izin = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard izin == .authorized else {
            return XCTFail("sanal iPhone'da Fotoğraflar izni verilmedi (\(izin.rawValue)); izin penceresinde takılmamak için durdu")
        }
        let gecici = FileManager.default.temporaryDirectory
        var dosyalar: [(URL, Bool)] = []

        let jpeg = gecici.appendingPathComponent("IMG_0001.JPG")
        try UIGraphicsImageRenderer(size: CGSize(width: 320, height: 240)).jpegData(withCompressionQuality: 0.92) { c in
            UIColor.systemTeal.setFill(); c.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
            UIColor.red.setFill(); c.fill(CGRect(x: 30, y: 40, width: 120, height: 80))
        }.write(to: jpeg)
        dosyalar.append((jpeg, false))

        let heic = gecici.appendingPathComponent("IMG_0002.HEIC")
        if let hedef = CGImageDestinationCreateWithURL(heic as CFURL, "public.heic" as CFString, 1, nil),
           let resim = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image(actions: { c in
               UIColor.orange.setFill(); c.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
           }).cgImage {
            CGImageDestinationAddImage(hedef, resim, nil)
            if CGImageDestinationFinalize(hedef) { dosyalar.append((heic, false)) }
        }

        let mov = gecici.appendingPathComponent("IMG_0003.MOV")
        try await videoYap(mov)
        dosyalar.append((mov, true))

        let a = Aktarim(ayar: .default)
        for (url, video) in dosyalar {
            let asil = try Ozet.dosya(url)
            let eklenen = try await Fotograf.kaydet(url, ad: url.lastPathComponent, video: video)
            let kimlik = try XCTUnwrap(eklenen)
            let varlik = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [kimlik], options: nil).firstObject)
            let (kaynak, ad) = try XCTUnwrap(Fotograf.kaynaklar(varlik).first { $0.0.type == (video ? .video : .photo) })
            XCTAssertEqual(ad, url.lastPathComponent)
            let (disari, sha) = try await Fotograf.disariAktar(kaynak, klasor: Aktarim.giden)
            XCTAssertEqual(sha, asil, "\(ad): Fotoğraflar dosyayı değiştirdi")
            XCTAssertEqual(try Ozet.dosya(disari), asil)
            await MainActor.run { a.gonder(dosya: disari, ad: ad, sha: sha, tarih: varlik.creationDate, pcKlasor: klasor) }
        }
        let s = try await bitmesini(a, dosyalar.count)
        XCTAssertTrue(s.allSatisfy { !$0.hatali }, s.map { "\($0.ad): \($0.yazi)" }.joined(separator: ", "))
        print("FOTOGRAF_DENEMESI: \(dosyalar.map(\.0.lastPathComponent)) birebir")

        // Geri yön: PC'deki fotoğraf telefona inince galeriye, aslı gibi
        let onceki = PHAsset.fetchAssets(with: .image, options: nil).count
        let l = try await Sunucu.shared.liste(klasor)
        let o = try XCTUnwrap(l.ogeler.first { $0.ad == "IMG_0001.JPG" })
        let geri = Aktarim(ayar: .default)
        try await geri.al([o], fotograflara: true)
        let g = try await bitmesini(geri, 1)
        XCTAssertFalse(g[0].hatali, g[0].yazi)
        XCTAssertTrue(g[0].yazi.hasSuffix("Fotoğraflar'da"), g[0].yazi)
        XCTAssertEqual(PHAsset.fetchAssets(with: .image, options: nil).count, onceki + 1)
        let son = PHAsset.fetchAssets(with: .image, options: { let p = PHFetchOptions(); p.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]; return p }())
        let yeni = try XCTUnwrap((0..<son.count).map { son.object(at: $0) }.last { v in Fotograf.kaynaklar(v).contains { $0.1 == "IMG_0001.JPG" } })
        let (kaynak, _) = try XCTUnwrap(Fotograf.kaynaklar(yeni).first { $0.0.type == .photo })
        let (_, sha) = try await Fotograf.disariAktar(kaynak, klasor: Aktarim.giden)
        XCTAssertEqual(sha, try Ozet.dosya(jpeg), "galeriye inen fotoğraf aslı gibi değil")
    }

    func videoYap(_ url: URL) async throws {
        try? FileManager.default.removeItem(at: url)
        let w = try AVAssetWriter(outputURL: url, fileType: .mov)
        let girdi = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        let uyarlayici = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: girdi, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64])
        w.add(girdi)
        XCTAssertTrue(w.startWriting())
        w.startSession(atSourceTime: .zero)
        for i in 0..<15 {
            while !girdi.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 10_000_000) }
            var kare: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(uyarlayici.pixelBufferPool), &kare)
            let k = try XCTUnwrap(kare)
            CVPixelBufferLockBaseAddress(k, [])
            memset(CVPixelBufferGetBaseAddress(k), Int32(i * 16), CVPixelBufferGetDataSize(k))
            CVPixelBufferUnlockBaseAddress(k, [])
            uyarlayici.append(k, withPresentationTime: CMTime(value: Int64(i), timescale: 15))
        }
        girdi.markAsFinished()
        await w.finishWriting()
        XCTAssertEqual(w.status, .completed, w.error?.localizedDescription ?? "")
    }

    func testDuzenlenmisFotoTekGider() {
        let g = Fotograf.gidecek
        XCTAssertEqual(g([.photo, .fullSizePhoto], false), [.fullSizePhoto])
        XCTAssertEqual(g([.photo, .alternatePhoto, .fullSizePhoto], false), [.fullSizePhoto]) // RAW eşi de gitmez
        XCTAssertEqual(g([.photo, .pairedVideo, .fullSizePhoto, .fullSizePairedVideo], true), [.fullSizePhoto, .fullSizePairedVideo])
        XCTAssertEqual(g([.photo, .pairedVideo, .fullSizePhoto], false), [.fullSizePhoto]) // Canlı kapatılmış
        XCTAssertEqual(g([.photo, .pairedVideo, .fullSizePhoto], true), [.pairedVideo, .fullSizePhoto])
        XCTAssertEqual(g([.video, .fullSizeVideo], false), [.fullSizeVideo])
        XCTAssertEqual(g([.photo, .pairedVideo], true), [.photo, .pairedVideo]) // düzenlenmemiş: aynen
        XCTAssertEqual(g([.photo, .alternatePhoto], false), [.photo, .alternatePhoto])
    }


    /// Başka uygulamadan açılan dosya ilk ekranın klasörüne gider; iOS'un Inbox kopyası silinir.
    func testAcilanDosyaGider() async throws {
        UserDefaults.standard.set(klasor, forKey: Aktarim.varsayilanAnahtari)
        defer { UserDefaults.standard.removeObject(forKey: Aktarim.varsayilanAnahtari) }
        let a = Aktarim(ayar: .default)
        let gelen = FileManager.default.temporaryDirectory.appendingPathComponent("Inbox-\(UUID().uuidString.prefix(6))/Inbox")
        try FileManager.default.createDirectory(at: gelen, withIntermediateDirectories: true)
        let u = gelen.appendingPathComponent("whatsapp-\(UUID().uuidString.prefix(6)).pdf")
        try Self.ornek(300_000).write(to: u)
        await a.acildi(u)
        let s = try await bitmesini(a, 1)
        XCTAssertEqual(s.filter(\.hatali).map(\.yazi), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: u.path), "Inbox kopyası kaldı")
        let l = try await Sunucu.shared.liste(klasor)
        XCTAssertTrue(l.ogeler.contains { $0.ad == u.lastPathComponent })
    }


    func testHizMetni() {
        XCTAssertNil(Aktarim.hizMetni(0, kalan: 1e6))
        XCTAssertEqual(Aktarim.hizMetni(4_200_000, kalan: 4_200_000 * 30), "4,2 MB/sn · 1 dk'dan az kaldı")
        XCTAssertEqual(Aktarim.hizMetni(25_000_000, kalan: 25_000_000 * 180), "25 MB/sn · 3 dk kaldı")
        XCTAssertEqual(Aktarim.hizMetni(50_000, kalan: 50_000 * 7500), "50 KB/sn · 2 sa 5 dk kaldı")
    }

    func testEnYeniUstte() {
        let o = { (ad: String, klasor: Bool, t: Double) in Oge(ad: ad, yol: "C:\\" + ad, klasor: klasor, boyut: 1, tarih: t) }
        let s = KlasorEkrani.sirala([o("a.jpg", false, 1), o("b.jpg", false, 3), o("K", true, 0), o("c.jpg", false, 2)], kok: false, yeni: true)
        XCTAssertEqual(s.map(\.ad), ["K", "b.jpg", "c.jpg", "a.jpg"]) // klasör yine üstte
    }

    /// Son dosyalar: deneme klasöründeki dosyalar yeniden eskiye gelir; klasör ve git projesi girmez.
    func testSonDosyalar() async throws {
        let l = try await Sunucu.shared.son()
        XCTAssertEqual(l.ad, "Son dosyalar")
        XCTAssertTrue(l.ogeler.contains { $0.ad == "not.txt" })
        XCTAssertFalse(l.ogeler.contains { $0.klasor })
        let t = l.ogeler.compactMap(\.tarih)
        XCTAssertEqual(t, t.sorted(by: >))
    }

    /// Adla arama: Türkçe harfsiz yazılan da bulunur; klasör de sonuç olabilir.
    func testAdlaArama() async throws {
        let l = try await Sunucu.shared.ara("NOT", yol: klasor)
        XCTAssertTrue(l.ogeler.contains { $0.ad == "not.txt" })
        let k = try await Sunucu.shared.ara("klasor", yol: klasor) // "Klasör"
        XCTAssertTrue(k.ogeler.contains { $0.ad == "Klasör" && $0.klasor })
        do {
            _ = try await Sunucu.shared.ara("n", yol: klasor)
            XCTFail("tek harfle aranmamalı")
        } catch {}
    }

    /// Metin önizleme: Not Defteri'nin UTF-16'sı, eski Türkçe kodlama, harfin ortasından kesilen uzun dosya.
    func testMetinOkuma() throws {
        let k = FileManager.default.temporaryDirectory.appendingPathComponent("metin-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: k, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: k) }
        func yaz(_ ad: String, _ d: Data) throws -> URL { let u = k.appendingPathComponent(ad); try d.write(to: u); return u }
        let utf16 = try yaz("u16.txt", Data([0xFF, 0xFE]) + "Şantiye ölçü".data(using: .utf16LittleEndian)!)
        XCTAssertEqual(MetinGorunum.oku(utf16).0, "Şantiye ölçü")
        let tr = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsLatin5.rawValue)))
        XCTAssertEqual(MetinGorunum.oku(try yaz("eski.txt", "Iğdır şube".data(using: tr)!)).0, "Iğdır şube")
        // sınırda "ş" (2 bayt) ikiye bölünür: yarım harf atılır, öncesi düzgün görünür
        let uzun = String(repeating: "a", count: MetinGorunum.siniri - 1) + String(repeating: "ş", count: 10)
        let (m, kesik) = MetinGorunum.oku(try yaz("uzun.txt", Data(uzun.utf8)))
        XCTAssertTrue(kesik)
        XCTAssertEqual(m.count, MetinGorunum.siniri - 1)
        XCTAssertEqual(MetinGorunum.oku(try yaz("kisa.txt", Data("merhaba".utf8))).1, false)
    }

    func testYeniCekilenler() {
        XCTAssertEqual(Fotograf.yeniCekilenler(sonra: .distantFuture).0, [])
        let (hepsi, enYeni) = Fotograf.yeniCekilenler(sonra: .distantPast)
        XCTAssertLessThanOrEqual(hepsi.count, PHAsset.fetchAssets(with: nil).count)
        XCTAssertEqual(Set(hepsi).count, hepsi.count)
        if !hepsi.isEmpty { XCTAssertEqual(Fotograf.yeniCekilenler(sonra: enYeni).0, []) } // en yeniden sonra yok
    }

    func testUstKlasor() {
        XCTAssertEqual(KlasorEkrani.ustKlasor("C:\\Users\\a\\Desktop\\teklif.pdf"), "C:\\Users\\a\\Desktop")
        XCTAssertEqual(KlasorEkrani.ustKlasor("D:\\cizim.dwg"), "D:\\")
        XCTAssertEqual(KlasorEkrani.ustKlasor("/tmp/a.txt"), "/tmp")
        XCTAssertNil(KlasorEkrani.ustKlasor("ad"))
    }

    func testSabitler() {
        var m = Sabitler.degistir("", ad: "Teklifler", yol: "C:\\Teklifler")
        m = Sabitler.degistir(m, ad: "Çizim", yol: "D:\\Çizim")
        XCTAssertEqual(Sabitler.coz(m).map(\.ad), ["Teklifler", "Çizim"])
        m = Sabitler.degistir(m, ad: "Teklifler", yol: "C:\\Teklifler") // ikinci kez: kaldırır
        XCTAssertEqual(Sabitler.coz(m), [Sabitler.Sabit(ad: "Çizim", yol: "D:\\Çizim")])
        XCTAssertEqual(Sabitler.coz("bozuk"), [])
    }


    /// Dosyalar'a alınan dosya Aktarımlar'dan açılır; Fotoğraflar'a giden ya da silinen için düğme çıkmaz.
    func testTelefondakiYer() throws {
        let belgeler = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let klasor = "yer-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(at: belgeler.appendingPathComponent(klasor), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: belgeler.appendingPathComponent(klasor)) }
        let u = belgeler.appendingPathComponent(klasor).appendingPathComponent("teklif (1).pdf")
        try Data("x".utf8).write(to: u)
        var s = Satir(gorev: Gorev(tur: .al, ad: "teklif.pdf", kaynak: "C:/teklif.pdf", klasor: klasor), ad: "teklif (1).pdf")
        s.bitti = true
        s.yazi = "Birebir doğrulandı ✓ · Dosyalar'da"
        XCTAssertEqual(Aktarim.telefondakiYer(s)?.standardizedFileURL, u.standardizedFileURL)
        s.yazi = "Birebir doğrulandı ✓ · Fotoğraflar'da"
        XCTAssertNil(Aktarim.telefondakiYer(s))
        s.yazi = "Birebir doğrulandı ✓ · Dosyalar'da"
        try FileManager.default.removeItem(at: u)
        XCTAssertNil(Aktarim.telefondakiYer(s))
    }

    /// Bilgisayarda "Gönder → Telefon" denen dosya uygulama açılınca kendiliğinden iner, listeden düşer.
    func testBilgisayardanGelenIner() async throws {
        // deneme sunucusu açılırken "gelen.txt"yi Gönder → Telefon listesine koydu
        let once = try await Sunucu.shared.bekleyen()
        XCTAssertEqual(once.map(\.ad), ["gelen.txt"])
        let a = Aktarim(ayar: .default)
        await a.bilgisayardanGelenleriAl()
        let s = try await bitmesini(a, 1)
        XCTAssertEqual(s.filter(\.hatali).map(\.yazi), [])
        let bekleyen = try await Sunucu.shared.bekleyen()
        XCTAssertEqual(bekleyen.map(\.ad), [], "alınan bilgisayarın listesinden düşmedi")
    }

    /// "Gönder → Telefon" dosyaları tek tek sıraya girer: alt çubuk hepsini bir parti sayar ("3 dosya geldi").
    func testPartiBirikir() async {
        let a = Aktarim(ayar: .default)
        let g = { (ad: String) in Gorev(tur: .al, ad: ad, kaynak: "C:\\deneme\\" + ad, klasor: "", fotograflara: false) }
        let (iki, bir) = await MainActor.run { () -> (Int, Int) in
            a.satirlariEkle([g("a.pdf")])
            a.satirlariEkle([g("b.pdf")], partiyeEkle: true)
            let iki = a.sonParti.count
            a.satirlariEkle([g("c.pdf")]) // yeni iş: yeni parti
            return (iki, a.sonParti.count)
        }
        XCTAssertEqual(iki, 2)
        XCTAssertEqual(bir, 1)
    }

}
