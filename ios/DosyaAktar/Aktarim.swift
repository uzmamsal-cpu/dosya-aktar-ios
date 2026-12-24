import Foundation
import Photos
import UIKit
import UserNotifications

/// Bir dosyanın aktarımı. Arka plan görevinin açıklamasında ve geçmiş dosyasında saklanır:
/// uygulama kapanıp açılsa da iş bilinir, yarım kalan kaldığı yerden sürer.
struct Gorev: Codable, Equatable {
    enum Tur: String, Codable { case gonder, al }
    var kimlik = UUID().uuidString
    var tur: Tur
    var ad: String
    var kaynak: String       // gonder: Giden klasöründeki dosya ("" = henüz hazırlanmadı) · al: bilgisayardaki yol
    var klasor: String       // gonder: bilgisayardaki hedef klasör · al: telefonda Belgeler altındaki klasör ("" = kök)
    var sha: String?
    var tarih: Double?
    var fotograflara = false
    var deneme = 0
    // gonder: bilgisayar yarım kalan dosyayı tutar, telefon nerede kaldığını sorup oradan sürdürür
    var parca = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    var boyut: Int64 = 0
    var konum: Int64 = 0     // bu gönderimin başladığı yer
    var sorgu = false        // bu görev yalnız "nerede kaldı" diye soruyor
    // Fotoğraflar'dan gelen: hazırlanmadan uygulama kapanırsa yeniden hazırlanabilsin
    var varlik: String?
    var kaynakTuru: Int?
    var inen: String?        // al: Gelen klasörüne inmiş, henüz doğrulanmamış dosya (kapanırsa yeniden inmez)
    var bozuk = 0            // üst üste bozuk gelme sayısı: bozuk kaynak sonsuz yeniden gönderilmesin
}

extension Gorev {
    /// Eski sürümün kaydında olmayan alanlar varsayılanla dolar (geçmiş ve süren işler kaybolmasın).
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        self.init(tur: try c.decode(Tur.self, forKey: .tur), ad: try c.decode(String.self, forKey: .ad),
                  kaynak: try c.decode(String.self, forKey: .kaynak), klasor: try c.decode(String.self, forKey: .klasor))
        kimlik = try c.decode(String.self, forKey: .kimlik)
        sha = try c.decodeIfPresent(String.self, forKey: .sha)
        tarih = try c.decodeIfPresent(Double.self, forKey: .tarih)
        fotograflara = try c.decodeIfPresent(Bool.self, forKey: .fotograflara) ?? false
        deneme = try c.decodeIfPresent(Int.self, forKey: .deneme) ?? 0
        parca = try c.decodeIfPresent(String.self, forKey: .parca) ?? parca
        boyut = try c.decodeIfPresent(Int64.self, forKey: .boyut) ?? 0
        konum = try c.decodeIfPresent(Int64.self, forKey: .konum) ?? 0
        sorgu = try c.decodeIfPresent(Bool.self, forKey: .sorgu) ?? false
        varlik = try c.decodeIfPresent(String.self, forKey: .varlik)
        kaynakTuru = try c.decodeIfPresent(Int.self, forKey: .kaynakTuru)
        inen = try c.decodeIfPresent(String.self, forKey: .inen)
        bozuk = try c.decodeIfPresent(Int.self, forKey: .bozuk) ?? 0
    }
}

// Geçmiş dosyasında saklanır: yeni alan eklenirse Optional olmalı (yoksa eski geçmiş çözülemez, silinir).
struct Satir: Identifiable, Equatable, Codable {
    var gorev: Gorev
    var ad: String
    var oran: Double = 0
    var yazi = "Sırada"
    var bitti = false
    var hatali = false
    var id: String { gorev.kimlik }
    var tur: Gorev.Tur { gorev.tur }
}

enum AktarimHatasi: Error { case bozuk, yok }

/// iOS'tan kısa ek süre: ekran kilitlenince telefondaki iş (hazırlama, doğrulama) yarıda kesilmesin.
/// Süre dolarsa düzgünce bırakılır (bırakılmazsa iOS uygulamayı kapatır); iş uygulama açılınca sürer.
final class ArkaPlan {
    private var kimlik = UIBackgroundTaskIdentifier.invalid
    init(_ ad: String) {
        kimlik = UIApplication.shared.beginBackgroundTask(withName: ad) { self.bitir() }
    }
    func bitir() {
        guard kimlik != .invalid else { return }
        UIApplication.shared.endBackgroundTask(kimlik)
        kimlik = .invalid
    }
}

/// Aktarımlar iOS'un arka plan aktarım servisiyle yapılır: ekran kilitlense, uygulamadan çıkılsa da sürer;
/// dosya hiçbir zaman belleğe alınmaz (GB'lık video da olur). Kopan aktarım iki yönde de kaldığı yerden sürer.
final class Aktarim: NSObject, ObservableObject {
    static let shared = Aktarim(ayar: {
        let c = URLSessionConfiguration.background(withIdentifier: "com.dosyaaktar.app.aktarim")
        c.isDiscretionary = false
        c.sessionSendsLaunchEvents = true
        c.httpMaximumConnectionsPerHost = 4
        c.timeoutIntervalForRequest = 600 // bilgisayar büyük dosyanın özetini çıkarırken beklenir
        c.timeoutIntervalForResource = 7 * 86400
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        return c
    }(), gecmis: destek("Gecmis").appendingPathComponent("aktarimlar.json"))

    static let giden = destek("Giden")
    static let gelen = destek("Gelen")
    static let fotoUzanti: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "gif", "tif", "tiff", "dng", "webp"]
    static let videoUzanti: Set<String> = ["mov", "mp4", "m4v"]
    static var ayniAnda = 32 // en çok bu kadar arka plan görevi birden; binlercesi iOS'u yorar, telefonu ısıtır
    static var dilim: Int64 = 256 << 20 // kopan gönderim bu boyda parçalarla sürer: telefonda az yer, kısa kopyalama
    static var hareketsizSinir: TimeInterval = 120 // bu kadar hiç ilerleme yoksa: ekran serbest, satırda "Bilgisayar bekleniyor"
    static let denemeHakki = 12 // bekleme 2, 4 … 60 sn: toplam ~8 dk (bilgisayar kopan bağlantıyı 5 dk'da bırakır)

    @Published private(set) var satirlar: [Satir] = [] { didSet { ekraniAyarla() } }
    @Published private(set) var sonParti: Set<String> = [] // son eklenen iş(ler)
    @Published var pinGerekli = false
    /// Hangi ekranda olursa olsun gösterilecek uyarı (klasör ekranından çıkılsa da kaybolmaz).
    @Published var uyari: String?
    @Published var hizYazisi: String?          // "4,2 MB/sn · 3 dk kaldı" (aktarım sürerken)
    @Published var sicak = false               // telefon ısındı: aynı anda az iş
    private var sonBayt: [String: Int64] = [:] // iş başına son bilinen bayt (hız için)
    private var hizBaslangic = Date()
    private var biriken: Int64 = 0
    private var hiz: Double = 0                // bayt/sn, yumuşatılmış
    private var bitenTamam = 0, bitenHatali = 0 // bildirim için: son bildirimden beri
    var arkaPlanBitti: (() -> Void)?

    // Bu değişkenlere yalnız ana iş parçacığında dokunulur (oturumun temsilci kuyruğu .main).
    private var oturum: URLSession!
    private let gecmis: URL?
    private var temizlemeYok = false // geçmiş okunamadı: bekleyen dosyalar sahipsiz sanılıp silinmesin
    private var kayitKapali = false // telefon kilidi hiç açılmadan okunamadı: üzerine boş liste yazılmasın
    private let yazmaKuyrugu = DispatchQueue(label: "aktarim.gecmis", qos: .utility)
    private var dizin: [String: Int] = [:]     // iş kimliği → satır sırası
    private var kayit: [Int: Gorev] = [:]      // canlı görev → iş
    private var canli: [String: Int] = [:]     // iş kimliği → canlı görev
    private var sira: [Gorev] = []             // başlamayı bekleyenler (sondan alınır)
    private var hazirlanacak: [Gorev] = []     // Fotoğraflar'dan dışarı alınacaklar
    private var hazirlaniyor = false { didSet { ekraniAyarla() } }
    private var durdurulan: Set<String> = []
    private var durdurulanDevam: [String: Data] = [:] // Durdur'da yarım kalan indirme: Yeniden dene kaldığı yerden sürer
    private var kusak = 0                      // Durdur'a her basışta artar: o an hazırlanan seçimin kalanı da durur
    private var yerelIs: Set<String> = [] { didSet { ekraniAyarla() } } // telefonda hazırlanan/doğrulanan (canlı görevi yok ama sürüyor)
    private var sonHareket = Date()            // son ilerleme, bitiş ya da yeni iş
    private var denetci: Timer?
    private let acilis = Date()
    private var yanitlar: [Int: Data] = [:]
    private var inenler: [Int: (URL, String?, Double?)] = [:]
    private var kayitBekliyor = false

    static func destek(_ ad: String) -> URL {
        var u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(ad, isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        var d = URLResourceValues()
        d.isExcludedFromBackup = true // bekleyen kopyalar, dosya adları ve PC yolları iCloud yedeğine girmesin
        try? u.setResourceValues(d)
        return u
    }

    /// Telefonda hazırlanıp gönderilmeyi bekleyen kopyalar: çok video seçilince telefon dolmasın diye sınırlanır.
    private var bekleyenBayt: Int64 { (sira + kayit.values).filter { $0.tur == .gonder }.reduce(0) { $0 + $1.boyut } }
    static let bekleyenSiniri: Int64 = 2 << 30

    static func boyut(_ u: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    init(ayar: URLSessionConfiguration, gecmis: URL? = nil) {
        self.gecmis = gecmis
        super.init()
        if let gecmis {
            if let veri = try? Data(contentsOf: gecmis) {
                if let s = try? JSONDecoder().decode([Satir].self, from: veri) { satirlar = s } else { // biçim bozuk: kenara
                    try? FileManager.default.moveItem(at: gecmis, to: gecmis.appendingPathExtension("bozuk"))
                    temizlemeYok = true
                }
            } else if FileManager.default.fileExists(atPath: gecmis.path) {
                temizlemeYok = true
                kayitKapali = true
            }
            dizinKur()
            // İnmiş ama doğrulanmadan kalmış dosya yeniden inmez, açılınca doğrulanır; sahipsiz kalan silinir
            let bekleyen = Set(satirlar.filter { !$0.bitti }.compactMap(\.gorev.inen))
            for u in (try? FileManager.default.contentsOfDirectory(at: Self.gelen, includingPropertiesForKeys: nil)) ?? []
            where !temizlemeYok && !bekleyen.contains(u.lastPathComponent) {
                try? FileManager.default.removeItem(at: u)
            }
            _ = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                                   queue: .main) { [weak self] _ in self?.kaydet() }
        }
        oturum = URLSession(configuration: ayar, delegate: self, delegateQueue: .main)
        _ = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil,
                                               queue: .main) { [weak self] _ in self?.siradakiler() } // soğuyunca sıra hızlanır
        oturum.getAllTasks { gorevler in // uygulama yeniden açıldıysa süren aktarımlar listeye geri gelir
            DispatchQueue.main.async {
                for t in gorevler where t.state != .completed {
                    guard let g = Self.gorev(t) else { continue }
                    self.kayit[t.taskIdentifier] = g
                    self.canli[g.kimlik] = t.taskIdentifier
                    self.satirlariEkle([g])
                }
                // Önce iOS'un "uygulama kapanınca iptal ettim" haberleri işlensin, sonra sahipsiz kalanlar sürdürülür
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.yarimKalanlariSurdur() }
            }
        }
    }

    private static func gorev(_ t: URLSessionTask) -> Gorev? {
        t.taskDescription.flatMap { try? JSONDecoder().decode(Gorev.self, from: Data($0.utf8)) }
    }

    // MARK: - Liste ve geçmiş

    /// partiyeEkle: "Gönder → Telefon" dosyaları tek tek gelir; alt çubuk hepsini bir parti saysın.
    func satirlariEkle(_ gorevler: [Gorev], yazi: String = "Sırada", partiyeEkle: Bool = false) {
        bildirimIzni()
        let yeni = gorevler.filter { dizin[$0.kimlik] == nil }.map { Satir(gorev: $0, ad: $0.ad, yazi: yazi) }
        guard !yeni.isEmpty else { return }
        hareket()
        if partiyeEkle { sonParti.formUnion(yeni.map(\.id)) } else { sonParti = Set(yeni.map(\.id)) } // tek dosya geldiyse alt çubuk adını söyler
        satirlar.insert(contentsOf: yeni.reversed(), at: 0)
        dizinKur()
        kayitPlanla()
    }

    private func dizinKur() {
        dizin = Dictionary(satirlar.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private func satir(_ id: String) -> Satir? {
        dizin[id].flatMap { $0 < satirlar.count && satirlar[$0].id == id ? satirlar[$0] : nil }
    }

    private func guncelle(_ id: String, kaydet: Bool = true, _ degis: (inout Satir) -> Void) {
        guard let i = dizin[id], i < satirlar.count, satirlar[i].id == id else { return }
        var s = satirlar[i]
        degis(&s)
        if s != satirlar[i] {
            satirlar[i] = s
            if kaydet { kayitPlanla() }
        }
    }

    /// Telefonda yer bitti mi, yoksa dosya mı okunamadı: kullanıcıya doğru yazı.
    static func okumaHatasi(_ error: Error) -> String { yerHatasi(error as NSError) ? "Telefonda yer kalmadı" : "Dosya okunamadı" }

    static func yerHatasi(_ e: NSError) -> Bool {
        if (e.domain == NSCocoaErrorDomain && e.code == NSFileWriteOutOfSpaceError) || (e.domain == NSPOSIXErrorDomain && e.code == Int(ENOSPC)) {
            return true
        }
        if let alt = e.userInfo[NSUnderlyingErrorKey] as? NSError, yerHatasi(alt) { return true }
        if e.domain == NSURLErrorDomain && [NSURLErrorCannotCreateFile, NSURLErrorCannotWriteToFile].contains(e.code) {
            let bos = (try? URL(fileURLWithPath: NSTemporaryDirectory())
                .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? nil
            return (bos ?? .max) < 50 << 20
        }
        return false
    }

    /// İşin çerezi şimdiki oturumunki değilse (arada PIN yeniden girildi) 401 yeni oturumu düşürmemeli.
    static func eskiOturum(_ cerez: String?, simdiki: String?) -> Bool {
        guard let simdiki, let cerez else { return false } // çerezi bilinmiyorsa PIN sorulur (beklemesiz döngü olmasın)
        return cerez != "oturum=\(simdiki)"
    }

    /// Bilgisayardan al; olmazsa (klasör çok büyük, bağlantı yok) hangi ekranda olunursa olunsun söylenir.
    private var gelenlerSoruluyor = false

    /// Bilgisayarda "Gönder → Telefon" denenler: uygulama açılınca kendiliğinden iner (fotoğraf/video Fotoğraflar'a).
    func bilgisayardanGelenleriAl() async {
        guard await MainActor.run(body: { () -> Bool in
            guard !gelenlerSoruluyor else { return false }
            gelenlerSoruluyor = true
            return true
        }) else { return }
        defer { Task { @MainActor in gelenlerSoruluyor = false } }
        // Önceki açılışta sıraya alınıp bilgisayardaki listeden silinemeyenler: önce silinir, yeniden inmez
        var silinecek = Set(UserDefaults.standard.stringArray(forKey: Self.silinecekAnahtari) ?? [])
        for y in silinecek where (try? await Sunucu.shared.bekleyenSil(y)) != nil { silinecek.remove(y) }
        UserDefaults.standard.set(Array(silinecek), forKey: Self.silinecekAnahtari)
        guard let gelen = try? await Sunucu.shared.bekleyen(), !gelen.isEmpty else { return }
        var hatalar: [String] = []
        var partiyeEkle = false
        for o in gelen where !silinecek.contains(o.yol) { // tek tek: biri alınamazsa ötekiler yine iner
            let k = await MainActor.run { kusak }
            do {
                _ = try await al([o], fotograflara: true, partiyeEkle: partiyeEkle)
                partiyeEkle = true
                guard await MainActor.run(body: { kusak }) == k else { return } // Durdur: listede kalır, sonra iner
            } catch SunucuHatasi.pinGerekli {
                await MainActor.run { pinGerekli = true }
                return
            } catch SunucuHatasi.mesaj(let m) { // bilgisayar nedenini söyledi (çok büyük klasör, silinmiş…): yine denenmez
                hatalar.append("\(o.ad): \(m)")
            } catch {
                return // bağlantı yok: listede kalır, sonraki açılışta iner
            }
            if (try? await Sunucu.shared.bekleyenSil(o.yol)) == nil { // sıraya alındı: bir daha inmesin
                silinecek.insert(o.yol)
                UserDefaults.standard.set(Array(silinecek), forKey: Self.silinecekAnahtari)
            }
        }
        if !hatalar.isEmpty { let m = hatalar.joined(separator: "\n"); await MainActor.run { uyari = m } }
    }

    static let silinecekAnahtari = "silinecekBekleyenler"

    /// Telefona alınıp Dosyalar'a konan dosya (Aktarımlar'da dokununca açılır / paylaşılır). Fotoğraflar'dakiler için nil.
    static func telefondakiYer(_ s: Satir) -> URL? {
        guard s.tur == .al, s.bitti, !s.hatali, s.yazi.contains("Dosyalar'da") else { return nil }
        let belgeler = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let klasor = s.gorev.klasor.split(separator: "/").filter { $0 != ".." && $0 != "." }
            .reduce(belgeler) { $0.appendingPathComponent(String($1), isDirectory: true) }
        let u = klasor.appendingPathComponent(s.ad)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    func alVeUyar(_ ogeler: [Oge], fotograflara: Bool) async {
        if let a = await alinacaklarVeUyar(ogeler, fotograflara: fotograflara) { await kuyrugaAl(a) }
    }

    /// Hata olursa söyler (PIN ya da uyarı), nil döner.
    func alinacaklarVeUyar(_ ogeler: [Oge], fotograflara: Bool) async -> Alinacak? {
        do { return try await alinacaklar(ogeler, fotograflara: fotograflara) } catch {
            await MainActor.run {
                if case SunucuHatasi.pinGerekli = error { pinGerekli = true } else { uyari = error.localizedDescription }
            }
            return nil
        }
    }

    /// Geçmiş dosyası en çok saniyede bir yazılır (ilerleme yüzdesi yazdırmaz: boşuna ısınmasın).
    /// Çok büyük klasör inerken (2000+ satır) aralık uzar: her saniye megabaytlarca yazıp telefonu ısıtmasın.
    static func kayitAraligi(_ satir: Int) -> TimeInterval { min(30, max(1, Double(satir) / 2000)) }

    private func kayitPlanla() {
        guard gecmis != nil, !kayitBekliyor else { return }
        kayitBekliyor = true
        let arka = ArkaPlan("kayit") // kilitli telefonda iOS uygulamayı kayıttan önce uyutmasın (biten iş yeniden inmesin)
        // arka planda iOS uygulamayı her an uyutabilir: aralık uzatılmaz (biten iş yeniden inip "ad (1)" olmasın)
        let aralik = UIApplication.shared.applicationState == .active ? Self.kayitAraligi(satirlar.count) : 1
        DispatchQueue.main.asyncAfter(deadline: .now() + aralik) { self.kaydet(); arka.bitir() }
    }

    func kaydet() {
        kayitBekliyor = false
        guard let gecmis, !kayitKapali else { return }
        var basarili = 0 // başarıyla bitenlerin en yeni 2000'i; olmayanlar ve sürenler hep kalır
        let tutulan = satirlar.filter { s in
            guard s.bitti && !s.hatali else { return true }
            basarili += 1
            return basarili <= 2000
        }
        let arka = ArkaPlan("kayit")
        yazmaKuyrugu.async {
            try? JSONEncoder().encode(tutulan).write(to: gecmis, options: .atomic)
            DispatchQueue.main.async { arka.bitir() }
        }
    }

    /// Sırada ya da telefonda hazırlanan iş varken ekran kendiliğinden kapanmaz: kilitli telefonda iOS yeni
    /// aktarımları geciktirir, Fotoğraflar'dan hazırlama durur. Hepsi başlayınca ekran yine kendiliğinden kapanır;
    /// 2 dk hiç ilerleme yoksa da (bilgisayar kapalı) kapanır, ekran boşuna açık kalmaz.
    var ekranAcikKalmali: Bool {
        if hazirlaniyor || !yerelIs.isEmpty { return true }
        // 2 GB sınırında bekleyen hazırlık da sayılır ama bilgisayar kapalıysa ekran pil bitene dek açık kalmasın
        return !(sira.isEmpty && hazirlanacak.isEmpty) && Date().timeIntervalSince(sonHareket) < Self.hareketsizSinir
    }

    private func hareket() { sonHareket = Date() }

    private func ekraniAyarla() {
        let acik = ekranAcikKalmali
        if UIApplication.shared.isIdleTimerDisabled != acik { UIApplication.shared.isIdleTimerDisabled = acik }
        let gerek = acik || !kayit.isEmpty || !sira.isEmpty
        if gerek, denetci == nil {
            denetci = Timer.scheduledTimer(withTimeInterval: min(30, Self.hareketsizSinir / 2), repeats: true) { [weak self] _ in
                self?.durgunluk()
            }
        } else if !gerek {
            denetci?.invalidate()
            denetci = nil
        }
    }

    /// Uzun süredir hiç ilerleme yok: arka plan aktarımı bilgisayar açılana kadar hata vermeden bekler. Satırda yazar.
    private func durgunluk() {
        if Date().timeIntervalSince(sonHareket) >= Self.hareketsizSinir {
            for g in kayit.values { guncelle(g.kimlik, kaydet: false) { $0.yazi = "Bilgisayar bekleniyor" } }
        }
        ekraniAyarla()
    }

    /// Bitenleri listeden kaldırır; olmayanların telefonda bekleyen dosyası da silinir.
    func temizle() {
        for s in satirlar where s.bitti && s.hatali {
            gidenSil(s.gorev)
            if s.tur == .gonder && !s.gorev.kaynak.isEmpty { Sunucu.shared.parcaSil(klasor: s.gorev.klasor, parca: s.gorev.parca) }
        }
        satirlar.removeAll { $0.bitti }
        durdurulanDevam.removeAll() // silinen satırların yarım indirmesi sürdürülmeyecek
        dizinKur()
        kayitPlanla()
    }

    func durdur() {
        kusak += 1
        // "Durduruldu" hatalı sayılmaz: Yeni çekilenler tarihi ilerlemesin, kalanlar bir dahakinde yine sorulsun
        UserDefaults.standard.removeObject(forKey: Fotograf.adayAnahtari)
        durdurulan.formUnion(satirlar.filter { !$0.bitti }.map(\.id))
        let bekleyen = sira + hazirlanacak
        sira.removeAll()
        hazirlanacak.removeAll()
        for g in bekleyen { bitir(g, hata: "Durduruldu") }
        Fotograf.iptal()
        oturum.getAllTasks { gorevler in
            for t in gorevler {
                guard let d = t as? URLSessionDownloadTask, let g = Self.gorev(t), g.tur == .al else { t.cancel(); continue }
                d.cancel { veri in // shortcut: yalnız bellekte; uygulama kapanırsa Yeniden dene baştan indirir
                    guard let veri else { return }
                    DispatchQueue.main.async { self.durdurulanDevam[g.kimlik] = veri }
                }
            }
        }
    }

    /// Olmayanları baştan değil, kaldıkları yerden yeniden başlatır.
    func yenidenDene() {
        sonParti = Set(satirlar.filter(\.hatali).map(\.id)) // alt çubuk yeni gelenin değil, denenenlerin adını söylesin
        for s in satirlar where s.hatali { surdur(s.gorev) }
    }

    /// PIN yeniden girildi: oturum düştüğü için duranlar kendiliğinden sürer.
    func pinGirildi() {
        for s in satirlar where s.hatali && s.yazi == "PIN gerekli" { surdur(s.gorev) }
        let b = bekleyenAcilan
        bekleyenAcilan = []
        for u in b { Task { await acildi(u) } }
    }

    private var bekleyenAcilan: [URL] = [] // PIN'den önce açılan dosyalar: girişten sonra gider

    /// Başka uygulamadan "Dosya Aktar'a kopyala" (WhatsApp, Mail eki…): bilgisayarda Masaüstü › Telefondan'a gider.
    func acildi(_ url: URL) async {
        var hedef = UserDefaults.standard.string(forKey: Self.varsayilanAnahtari)
        if hedef == nil {
            do { hedef = try await Sunucu.shared.liste("").varsayilan }
            catch SunucuHatasi.pinGerekli { return await MainActor.run { bekleyenAcilan.append(url); pinGerekli = true } }
            catch {}
        }
        guard let hedef else {
            if url.path.contains("/Inbox/") { try? FileManager.default.removeItem(at: url) } // Dosyalar'da kopyası kalmasın
            return await MainActor.run { uyari = "Bilgisayara ulaşılamadı; dosyayı yeniden gönderin" }
        }
        await dosyalardan([url], pcKlasor: hedef)
        if url.path.contains("/Inbox/") { try? FileManager.default.removeItem(at: url) } // iOS'un bıraktığı kopya yer tutmasın
    }

    static let varsayilanAnahtari = "varsayilanKlasor" // ilk ekranın gönderim klasörü (Masaüstü › Telefondan)

    /// Kapanınca yarım kalanlar: canlı görevi olmayan, sırada da beklemeyen her iş kaldığı yerden sürer.
    private func yarimKalanlariSurdur() {
        guard gecmis != nil else { return }
        let kullanilan = Set(satirlar.map(\.gorev.kaynak).filter { !$0.isEmpty })
        for u in (try? FileManager.default.contentsOfDirectory(at: Self.giden, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let ad = u.lastPathComponent
            let tarih = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantFuture
            if !temizlemeYok && tarih < acilis && !kullanilan.contains(ad) && !kullanilan.contains((ad as NSString).deletingPathExtension) {
                try? FileManager.default.removeItem(at: u) // önceki açılıştan sahipsiz kalmış geçici dosya yer tutmasın
            }
        }
        let bekleyen = Set((sira + hazirlanacak).map(\.kimlik)).union(yerelIs)
        for s in satirlar where !s.bitti && canli[s.id] == nil && !bekleyen.contains(s.id) {
            surdur(s.gorev)
        }
    }

    /// İşi kaldığı yerden yeniden kurar: indirme baştan (iOS devam verisi yoksa), gönderme bilgisayarda kalan
    /// kısımdan, Fotoğraflar'dan gelen ama hazırlanmamış olan yeniden hazırlanarak.
    func surdur(_ g: Gorev) {
        var g = g
        g.deneme = 0
        g.bozuk = 0
        hareket()
        durdurulan.remove(g.kimlik)
        let dosya = Self.giden.appendingPathComponent(g.kaynak)
        if g.tur == .al {
            if let inen = g.inen, FileManager.default.fileExists(atPath: Self.gelen.appendingPathComponent(inen).path) {
                return dogrulaVeYerlestir(g) // inmişti, doğrulanmadan kalmış: yeniden inmez
            }
            g.inen = nil
            g.sorgu = false
            sirayaKoy(g)
        } else if !g.kaynak.isEmpty && FileManager.default.fileExists(atPath: dosya.path) {
            g.sorgu = true
            sirayaKoy(g)
        } else if g.sha != nil {
            g.sorgu = true // telefondaki kopya yok: belki gitmişti (cevap/geçmiş kaybolmuş), önce bilgisayara sorulur
            sirayaKoy(g)
        } else {
            kaynakYok(g)
        }
    }

    /// Gönderilecek kopya telefonda yok ve bilgisayarda da tamamı yok: Fotoğraflar'dan geleni yeniden hazırlanır.
    private func kaynakYok(_ g: Gorev) {
        var g = g
        g.sorgu = false
        if g.varlik != nil {
            g.kaynak = ""
            guncelle(g.kimlik) { $0.gorev = g; $0.bitti = false; $0.hatali = false; $0.yazi = "Hazırlanacak" }
            hazirlanacak.append(g)
            hazirla()
        } else {
            guncelle(g.kimlik) { $0.gorev = g; $0.bitti = true; $0.hatali = true; $0.yazi = "Yarım kaldı, yeniden seçin" }
            siradakiler() // görev bitişinden de gelinir: boşalan yere sıradaki geçsin
        }
    }

    private func sirayaKoy(_ g: Gorev) {
        guncelle(g.kimlik) { $0.gorev = g; $0.bitti = false; $0.hatali = false; $0.yazi = "Sırada" }
        sira.append(g)
        siradakiler()
    }

    private func siradakiler() {
        let s = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        if s != sicak { sicak = s } // her çağrıda ekran yeniden çizilmesin
        let sinir = sicak ? 2 : Self.ayniAnda // ısınınca yeni iş az başlar, soğuyunca (bildirimle) yine çoğalır
        while kayit.count < sinir, let g = sira.popLast() { baslat(g) }
        hazirla() // gönderilen azaldıysa bekleyen fotoğraf hazırlığı sürer (yerelIs'i hepsiBitti'den önce doldurur)
        ekraniAyarla()
        if sira.isEmpty, kayit.isEmpty, yerelIs.isEmpty { hepsiBitti() }
    }

    /// Hepsi bitti: arka plandaysa bildirim, hız yazısı silinir.
    private func hepsiBitti() {
        if hizYazisi != nil { hizYazisi = nil }
        hiz = 0
        sonBayt = [:]
        let (t, h) = (bitenTamam, bitenHatali)
        bitenTamam = 0
        bitenHatali = 0
        if let aday = UserDefaults.standard.object(forKey: Fotograf.adayAnahtari) as? Date { // "Yeni çekilenler" partisi
            // olmayan sayısı bellekte: uygulama arada kapandıysa listedeki olmayan fotoğraflara da bakılır
            if h == 0 && t > 0 && !satirlar.contains(where: { $0.hatali && $0.gorev.varlik != nil }) {
                UserDefaults.standard.set(aday, forKey: Fotograf.sonGonderimAnahtari)
            }
            UserDefaults.standard.removeObject(forKey: Fotograf.adayAnahtari)
        }
        guard t + h > 0, UIApplication.shared.applicationState != .active else { return }
        let i = UNMutableNotificationContent()
        i.title = h == 0 ? "Aktarım bitti" : "Aktarım bitti, \(h) dosya olmadı"
        i.body = "\(t) dosya birebir doğrulandı"
        i.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "bitti", content: i, trigger: nil))
    }

    /// Bildirim izni ilk aktarımda bir kez sorulur (açılışta değil). Denemede sorulmaz: pencere ekranı kapatmasın.
    private func bildirimIzni() {
        guard !UserDefaults.standard.bool(forKey: "bildirimSoruldu"),
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        UserDefaults.standard.set(true, forKey: "bildirimSoruldu")
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func hizMetni(_ bps: Double, kalan: Double) -> String? {
        guard bps > 1000 else { return nil }
        let mb = bps / 1_000_000
        let h = mb >= 10 ? String(format: "%.0f MB/sn", mb)
            : mb >= 0.1 ? String(format: "%.1f MB/sn", mb).replacingOccurrences(of: ".", with: ",")
            : String(format: "%.0f KB/sn", bps / 1000)
        let sn = kalan / bps
        let k = sn < 60 ? "1 dk'dan az" : sn < 3600 ? "\(Int((sn / 60).rounded())) dk" : "\(Int(sn / 3600)) sa \(Int(sn.truncatingRemainder(dividingBy: 3600) / 60)) dk"
        return "\(h) · \(k) kaldı"
    }

    // MARK: - Başlatma

    /// Telefondan bilgisayara. Dosya Giden klasöründe hazır, özeti biliniyor. Ana iş parçacığında çağrılır.
    func gonder(dosya: URL, ad: String, sha: String, tarih: Date?, pcKlasor: String) {
        var g = Gorev(tur: .gonder, ad: ad, kaynak: dosya.lastPathComponent, klasor: pcKlasor, sha: sha,
                      tarih: tarih?.timeIntervalSince1970)
        g.boyut = Self.boyut(dosya)
        satirlariEkle([g])
        sira.append(g)
        siradakiler()
    }

    /// Bilgisayardan telefona. Klasörler dosya dosya, klasör yapısı korunarak iner.
    /// Döner: klasörlerde okunamadığı için alınamayan öğe sayısı (kullanıcıya söylenir).
    @discardableResult
    func al(_ ogeler: [Oge], fotograflara: Bool, partiyeEkle: Bool = false) async throws -> Int {
        let a = try await alinacaklar(ogeler, fotograflara: fotograflara)
        await kuyrugaAl(a, partiyeEkle: partiyeEkle)
        return a.atlanan
    }

    /// Bilgisayardan alınacaklar (klasörlerin içi bilgisayardan sorulur): büyükse kuyruğa eklemeden önce sorulabilsin.
    struct Alinacak {
        var gorevler: [Gorev]
        var atlanan: Int
        var bayt: Int64
        var kusak: Int? // nil: kullanıcı onayladı, arada Durdur'a basılmış olsa da eklenir
        var buyuk: Bool { gorevler.count > 200 || bayt > 1 << 30 }
    }

    func alinacaklar(_ ogeler: [Oge], fotograflara: Bool) async throws -> Alinacak {
        let k = await MainActor.run { kusak }
        var a = Alinacak(gorevler: [], atlanan: 0, bayt: 0, kusak: k)
        for o in ogeler {
            if o.klasor {
                let agac = try await Sunucu.shared.agac(o.yol)
                a.atlanan += agac.atlanan ?? 0
                for d in agac.dosyalar {
                    a.gorevler.append(Gorev(tur: .al, ad: (d.goreli as NSString).lastPathComponent, kaynak: d.yol,
                                            klasor: (d.goreli as NSString).deletingLastPathComponent, fotograflara: false)) // klasör Dosyalar'da bir arada kalır
                    a.bayt += d.boyut
                }
            } else {
                a.gorevler.append(Gorev(tur: .al, ad: o.ad, kaynak: o.yol, klasor: "", fotograflara: fotograflara))
                a.bayt += o.boyut ?? 0
            }
        }
        return a
    }

    func kuyrugaAl(_ a: Alinacak, partiyeEkle: Bool = false) async {
        await MainActor.run {
            guard a.kusak == nil || kusak == a.kusak else { return } // klasör listelenirken Durdur'a basıldı
            satirlariEkle(a.gorevler, partiyeEkle: partiyeEkle)
            sira.append(contentsOf: a.gorevler.reversed())
            siradakiler()
            if a.atlanan > 0 { uyari = "\(a.atlanan) öğe alınamadı (kısayol, uzun yol ya da izin yok)" }
        }
    }

    /// Fotoğraflar'dan seçilenler: her biri aslı gibi dışarı alınır (sırayla, telefon ısınmasın), sonra gider.
    /// yeniTarih: "Yeni çekilenler" partisi; hepsi hatasız gidince son gönderim tarihi olur (hepsiBitti).
    func fotograflardan(_ kimlikler: [String], pcKlasor: String, yeniTarih: Date? = nil) async -> String? {
        let k = await MainActor.run { kusak }
        var varliklar: [PHAsset] = []
        PHAsset.fetchAssets(withLocalIdentifiers: kimlikler, options: nil).enumerateObjects { a, _, _ in varliklar.append(a) }
        var liste: [Gorev] = []
        var kaynaksiz = 0
        for a in varliklar {
            let kaynaklar = Fotograf.kaynaklar(a)
            if kaynaklar.isEmpty { kaynaksiz += 1 } // sessizce düşmesin: kullanıcıya söylenir
            for (k, ad) in kaynaklar {
                var g = Gorev(tur: .gonder, ad: ad, kaynak: "", klasor: pcKlasor, tarih: a.creationDate?.timeIntervalSince1970)
                g.varlik = a.localIdentifier
                g.kaynakTuru = k.type.rawValue
                liste.append(g)
            }
        }
        let hepsi = liste
        await MainActor.run {
            guard kusak == k else { return } // listelenirken Durdur'a basıldı
            satirlariEkle(hepsi, yazi: "Hazırlanacak")
            hazirlanacak.append(contentsOf: hepsi)
            // hazirla() yerelIs'i doldurmadan hepsiBitti çalışamaz: aday bu partiyle birlikte konur
            if let yeniTarih, !hepsi.isEmpty { UserDefaults.standard.set(yeniTarih, forKey: Fotograf.adayAnahtari) }
            hazirla()
        }
        return Self.fotoUyarisi(izinsiz: kimlikler.count - varliklar.count, kaynaksiz: kaynaksiz)
    }

    static func fotoUyarisi(izinsiz: Int, kaynaksiz: Int) -> String? {
        let satirlar = [izinsiz > 0 ? "Bazı fotoğraflara izin yok. Ayarlar › Dosya Aktar › Fotoğraflar › Tüm Fotoğraflar" : nil,
                        kaynaksiz > 0 ? "\(kaynaksiz) fotoğraf alınamadı" : nil].compactMap { $0 }
        return satirlar.isEmpty ? nil : satirlar.joined(separator: "\n")
    }

    /// Sıradaki fotoğrafı Fotoğraflar'dan dışarı alır; bitince hemen gönderilir, sonra sıradaki.
    /// Uygulama kapanırsa kalanlar geçmişte "Hazırlanacak" durur, açılınca sürer.
    private func hazirla() {
        guard !hazirlaniyor, !hazirlanacak.isEmpty, bekleyenBayt < Self.bekleyenSiniri else { return }
        hazirlaniyor = true
        let g = hazirlanacak.removeFirst()
        yerelIs.insert(g.kimlik)
        guncelle(g.kimlik) { $0.yazi = "Hazırlanıyor" }
        let arka = ArkaPlan("hazirla")
        Task {
            let sonuc = await Self.disariAl(g)
            await MainActor.run {
                self.hazirlaniyor = false
                self.yerelIs.remove(g.kimlik)
                switch sonuc {
                case .success(let h):
                    self.guncelle(h.kimlik) { $0.gorev = h }
                    if self.durdurulan.remove(h.kimlik) != nil { self.bitir(h, hata: "Durduruldu") }
                    else { self.sira.append(h); self.siradakiler() }
                case .failure(let e):
                    let durdu = self.durdurulan.remove(g.kimlik) != nil
                    self.bitir(g, hata: durdu ? "Durduruldu" : Self.yerHatasi(e as NSError) ? "Telefonda yer kalmadı" : "Fotoğraflar'dan alınamadı")
                }
                arka.bitir()
                self.hazirla()
            }
        }
    }

    private static func disariAl(_ g: Gorev) async -> Result<Gorev, Error> {
        guard let v = g.varlik, let a = PHAsset.fetchAssets(withLocalIdentifiers: [v], options: nil).firstObject,
              let k = Fotograf.kaynaklar(a).first(where: { $0.0.type.rawValue == g.kaynakTuru }) else {
            return .failure(AktarimHatasi.yok)
        }
        do {
            let (url, sha) = try await Fotograf.disariAktar(k.0, klasor: giden)
            var h = g
            h.kaynak = url.lastPathComponent
            h.sha = sha
            h.boyut = boyut(url)
            return .success(h)
        } catch {
            return .failure(error)
        }
    }

    /// Dosyalar uygulamasından seçilenler: kopyalanırken özeti çıkarılır, sonra gider.
    func dosyalardan(_ urller: [URL], pcKlasor: String) async {
        let k = await MainActor.run { kusak }
        let gorevler = urller.map { Gorev(tur: .gonder, ad: $0.lastPathComponent, kaynak: "", klasor: pcKlasor) }
        // hepsi baştan listede: kopyalarken uygulama kapanırsa sırası gelmeyenler sessizce kaybolmasın
        await MainActor.run { satirlariEkle(gorevler, yazi: "Hazırlanacak") }
        for (u, h) in zip(urller, gorevler) {
            // gönderilmeyi bekleyenler sınırı aştıysa kopyalamadan önce biraz gönderilsin (telefon dolmasın)
            while await MainActor.run(body: { kusak == k && bekleyenBayt >= Self.bekleyenSiniri }) {
                try? await Task.sleep(for: .seconds(2))
            }
            guard await MainActor.run(body: { kusak }) == k else { // Durdur: kalanlar hazırlanmaz
                await MainActor.run { bitir(h, hata: "Durduruldu") }
                continue
            }
            let arka = await MainActor.run { () -> ArkaPlan in
                guncelle(h.kimlik) { $0.yazi = "Hazırlanıyor" }
                yerelIs.insert(h.kimlik)
                return ArkaPlan("kopyala") // büyük dosya kopyalanırken ekran kilitlenirse yarıda kalmasın
            }
            defer { Task { @MainActor in arka.bitir() } }
            let erisim = u.startAccessingSecurityScopedResource()
            let hedef = Self.giden.appendingPathComponent(UUID().uuidString)
            do {
                let sha = try Ozet.kopyala(u, hedef)
                let tarih = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                var g = h
                g.kaynak = hedef.lastPathComponent
                g.sha = sha
                g.tarih = tarih?.timeIntervalSince1970
                g.boyut = Self.boyut(hedef)
                let hazir = g
                await MainActor.run {
                    yerelIs.remove(hazir.kimlik)
                    guncelle(hazir.kimlik) { $0.gorev = hazir }
                    if durdurulan.remove(hazir.kimlik) != nil { bitir(hazir, hata: "Durduruldu") }
                    else { sira.append(hazir); siradakiler() }
                }
            } catch {
                try? FileManager.default.removeItem(at: hedef) // yarım kopya telefonda yer tutmasın
                let yazi = Self.okumaHatasi(error)
                await MainActor.run { yerelIs.remove(h.kimlik); bitir(h, hata: yazi) }
            }
            if erisim { u.stopAccessingSecurityScopedResource() }
        }
    }

    private func yuklemeSorgusu(_ g: Gorev) -> [(String, String)] {
        [("klasor", g.klasor), ("ad", g.ad), ("parca", g.parca), ("toplam", String(g.boyut))]
    }

    private func baslat(_ g: Gorev, devam: Data? = nil, gecikme: TimeInterval = 0) {
        // Durdur'dan sonra yolda kalan bir cevap (yeniden deneme) işi yeniden başlatmasın
        if durdurulan.remove(g.kimlik) != nil { return bitir(g, hata: "Durduruldu") }
        var g = g
        if g.tur == .gonder && g.boyut == 0 { g.boyut = Self.boyut(Self.giden.appendingPathComponent(g.kaynak)) }
        if g.tur == .gonder && !g.sorgu && g.konum > 0
            && !FileManager.default.fileExists(atPath: Self.giden.appendingPathComponent(g.kaynak + ".devam").path) {
            g.sorgu = true // kalan kısmın kopyası yok (Fotoğraflar'dan yeniden hazırlandı): önce nerede kaldığı sorulur
        }
        let t: URLSessionTask
        switch g.tur {
        case .gonder where g.sorgu: // arka planda yalnız indirme/yükleme görevi olur: soru da indirme görevi
            var r = Sunucu.shared.istek("/api/yukle/durum", yuklemeSorgusu(g))
            r.setValue(g.sha, forHTTPHeaderField: "X-SHA256")
            if let tarih = g.tarih { r.setValue(String(tarih), forHTTPHeaderField: "X-Tarih") } // tam gelmişse bilgisayar yerine koyar
            t = oturum.downloadTask(with: r)
        case .gonder:
            var r = Sunucu.shared.istek("/api/yukle", yuklemeSorgusu(g) + [("konum", String(g.konum))], yontem: "PUT")
            r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            r.setValue(g.sha, forHTTPHeaderField: "X-SHA256")
            if let tarih = g.tarih { r.setValue(String(tarih), forHTTPHeaderField: "X-Tarih") }
            t = oturum.uploadTask(with: r, fromFile: Self.giden.appendingPathComponent(g.konum > 0 ? g.kaynak + ".devam" : g.kaynak))
        case .al:
            t = (devam ?? durdurulanDevam.removeValue(forKey: g.kimlik)).map { oturum.downloadTask(withResumeData: $0) }
                ?? oturum.downloadTask(with: Sunucu.shared.istek("/api/indir", [("yol", g.kaynak)]))
        }
        t.taskDescription = String(data: try! JSONEncoder().encode(g), encoding: .utf8)
        if gecikme > 0 { t.earliestBeginDate = Date().addingTimeInterval(gecikme) }
        kayit[t.taskIdentifier] = g
        canli[g.kimlik] = t.taskIdentifier
        guncelle(g.kimlik) { $0.gorev = g }
        t.resume()
    }

    // MARK: - Sonuç

    /// Geçici sorunlarda bekleyip yeniden dener; gönderme bilgisayarda kalan kısımdan sürer.
    private func tekrar(_ g: Gorev, devam: Data? = nil, _ neden: String, yazi: String? = nil) {
        guard g.deneme < Self.denemeHakki else { return bitir(g, hata: neden) }
        var g = g
        g.deneme += 1
        if g.tur == .gonder { g.sorgu = true }
        let gosterilen = yazi ?? "\(neden), yeniden denenecek"
        guncelle(g.kimlik) { $0.gorev = g; $0.yazi = gosterilen }
        baslat(g, devam: devam, gecikme: Double(min(60, 1 << g.deneme))) // 2, 4, 8 … 60 sn
    }

    /// Bozuk gelme üst üste 3 kez olursa durur: kaynak bozuksa dosya boşuna defalarca gitmesin.
    private func bozukGeldi(_ g: Gorev) {
        var g = g
        g.bozuk += 1
        guard g.bozuk < 3 else { return bitir(g, hata: "3 kez bozuk geldi") }
        tekrar(g, "Bozuk geldi")
    }

    /// Bilgisayardan beklenen cevap gelmedi. 200 gelip cevap okunamadıysa dosya ulaşmış olabilir: durum sorulur.
    private func olmadi(_ g: Gorev, _ kod: Int, _ mesaj: String) {
        if kod == 200 { tekrar(g, "Bilgisayarın cevabı okunamadı", yazi: "Bilgisayarla eşleniyor") }
        else if Self.geciciMi(kod) { tekrar(g, Self.neden(kod, mesaj)) }
        else { bitir(g, hata: mesaj) }
    }

    private func bitir(_ g: Gorev, hata: String?, yer: String? = nil, ad: String? = nil) {
        hareket()
        // olmayanın dosyası "Yeniden dene" için kalır; Fotoğraflar'dan gelenin kopyası silinir (yeniden hazırlanır, telefon dolmaz)
        if g.tur == .gonder, hata == nil || g.varlik != nil { gidenSil(g) }
        if hata == nil { bitenTamam += 1 } else if hata != "Durduruldu" { bitenHatali += 1 }
        sonBayt[g.kimlik] = nil
        guncelle(g.kimlik) {
            $0.gorev = g
            if let ad { $0.ad = ad }
            $0.bitti = true
            $0.hatali = hata != nil
            $0.yazi = hata ?? ("Birebir doğrulandı ✓" + (yer.map { " · \($0)" } ?? ""))
            if hata == nil { $0.oran = 1 }
        }
        siradakiler()
    }

    private func gidenSil(_ g: Gorev) {
        guard !g.kaynak.isEmpty else { return }
        try? FileManager.default.removeItem(at: Self.giden.appendingPathComponent(g.kaynak))
        try? FileManager.default.removeItem(at: Self.giden.appendingPathComponent(g.kaynak + ".devam"))
    }

    /// Bilgisayar dosyanın `konum`a kadarını almış: sıradaki dilim ayrı bir dosyaya kopyalanır, oradan gönderilir.
    private func devamEt(_ g: Gorev, _ konum: Int64) {
        var g = g
        g.sorgu = false
        g.konum = min(max(konum, 0), g.boyut)
        let hazir = g
        guncelle(g.kimlik) { $0.gorev = hazir; $0.yazi = hazir.konum > 0 ? "Kaldığı yerden sürüyor" : "Sırada" }
        guard g.konum > 0 else { return baslat(hazir) }
        let kaynak = Self.giden.appendingPathComponent(g.kaynak)
        let kalan = Self.giden.appendingPathComponent(g.kaynak + ".devam")
        let arka = ArkaPlan("devam")
        yerelIs.insert(g.kimlik)
        Task.detached(priority: .utility) {
            var hata: String?
            do {
                try Self.kalaniKopyala(kaynak, kalan, hazir.konum, min(hazir.boyut - hazir.konum, Self.dilim))
            } catch {
                hata = Self.okumaHatasi(error)
            }
            let sonuc = hata
            await MainActor.run {
                self.yerelIs.remove(hazir.kimlik)
                if self.durdurulan.remove(hazir.kimlik) != nil { self.bitir(hazir, hata: "Durduruldu") }
                else if let sonuc { self.bitir(hazir, hata: sonuc) } else { self.baslat(hazir) }
                arka.bitir()
            }
        }
    }

    static func kalaniKopyala(_ kaynak: URL, _ hedef: URL, _ konum: Int64, _ uzunluk: Int64) throws {
        let oku = try FileHandle(forReadingFrom: kaynak)
        defer { try? oku.close() }
        try oku.seek(toOffset: UInt64(konum))
        FileManager.default.createFile(atPath: hedef.path, contents: nil)
        let yaz = try FileHandle(forWritingTo: hedef)
        defer { try? yaz.close() }
        var kalan = uzunluk
        while kalan > 0 {
            let d = try autoreleasepool { try oku.read(upToCount: Int(min(kalan, 4 << 20))) } ?? Data()
            if d.isEmpty { break }
            try yaz.write(contentsOf: d)
            kalan -= Int64(d.count)
        }
    }

    /// İnen dosya (görevde: Gelen'deki adı, bilgisayarın özeti ve tarihi) doğrulanıp yerine konur.
    private func dogrulaVeYerlestir(_ g: Gorev) {
        let dosya = Self.gelen.appendingPathComponent(g.inen ?? "-")
        guncelle(g.kimlik) { $0.gorev = g; $0.bitti = false; $0.hatali = false; $0.yazi = "Doğrulanıyor"; $0.oran = 1 }
        yerelIs.insert(g.kimlik)
        let arka = ArkaPlan("dogrula")
        let beklenen = g.sha, tarih = g.tarih
        Task.detached(priority: .utility) {
            let sonuc: Result<(ad: String, yer: String), Error>
            do {
                guard let beklenen, try Ozet.dosya(dosya) == beklenen.lowercased() else { throw AktarimHatasi.bozuk }
                if let tarih {
                    try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: tarih)], ofItemAtPath: dosya.path)
                }
                sonuc = .success(try await Self.yerlestir(dosya, g))
            } catch {
                sonuc = .failure(error)
            }
            await MainActor.run {
                self.yerelIs.remove(g.kimlik)
                self.durdurulan.remove(g.kimlik) // inmiş dosya durdurulmaz, yerine konur
                switch sonuc {
                case .success(let v):
                    self.bitir(g, hata: nil, yer: v.yer, ad: v.ad)
                case .failure(let e):
                    try? FileManager.default.removeItem(at: dosya)
                    var h = g
                    h.inen = nil
                    switch e as? AktarimHatasi {
                    case .bozuk: self.bozukGeldi(h)
                    case .yok: // Fotoğraflar dosyayı alıp reddetti: yeniden inen Dosyalar'a konur, 12 kez inmez
                        h.fotograflara = false
                        self.tekrar(h, "Fotoğraflar almadı")
                    case nil: self.bitir(h, hata: e.localizedDescription)
                    }
                }
                arka.bitir()
            }
        }
    }

    /// Doğrulanmış dosyayı yerine koyar: fotoğraf/video Fotoğraflar'a, gerisi Dosyalar'a. Döner: ad ve nereye kondu.
    static func yerlestir(_ dosya: URL, _ g: Gorev) async throws -> (ad: String, yer: String) {
        var yer = "Dosyalar'da"
        let uzanti = (g.ad as NSString).pathExtension.lowercased()
        let video = videoUzanti.contains(uzanti)
        if g.fotograflara && (video || fotoUzanti.contains(uzanti)) {
            do {
                if let kimlik = try await Fotograf.kaydet(dosya, ad: g.ad, video: video, tasi: true) { // kopya değil taşıma: daha az yazma, ısınma
                    Fotograf.pcdenGeldi(kimlik)
                }
                return (g.ad, "Fotoğraflar'da")
            } catch {
                yer = "Fotoğraflar almadı, Dosyalar'da" // izin yok ya da biçim kabul edilmedi
                guard FileManager.default.fileExists(atPath: dosya.path) else { throw AktarimHatasi.yok }
            }
        }
        let belgeler = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let parcalar = g.klasor.split(separator: "/").filter { $0 != ".." && $0 != "." }
        let klasor = parcalar.reduce(belgeler) { $0.appendingPathComponent(String($1), isDirectory: true) }
        try FileManager.default.createDirectory(at: klasor, withIntermediateDirectories: true)
        for _ in 0..<5 { // aynı adlı iki dosya aynı anda yerleşirse (ör. aramadan iki klasörden) biri bir sonraki adı alır
            let hedef = benzersiz(klasor, g.ad)
            do {
                try FileManager.default.moveItem(at: dosya, to: hedef)
                return (hedef.lastPathComponent, yer)
            } catch CocoaError.fileWriteFileExists {
                continue
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    static func benzersiz(_ klasor: URL, _ ad: String) -> URL {
        let kok = (ad as NSString).deletingPathExtension, uz = (ad as NSString).pathExtension
        var aday = klasor.appendingPathComponent(ad)
        var i = 1
        while FileManager.default.fileExists(atPath: aday.path) {
            aday = klasor.appendingPathComponent(uz.isEmpty ? "\(kok) (\(i))" : "\(kok) (\(i)).\(uz)")
            i += 1
        }
        return aday
    }

    /// Kalıcı değil, geçici sorun: bağlantı, bilgisayardaki program kapalı (Tailscale 502 verir) vb.
    static func geciciMi(_ kod: Int) -> Bool { kod == 0 || kod == 408 || (kod >= 500 && kod != 507) }

    static func neden(_ kod: Int, _ mesaj: String) -> String {
        [502, 503, 504].contains(kod) ? "Bilgisayardaki Dosya Aktar yanıt vermiyor" : kod == 0 ? "Bağlantı koptu" : mesaj
    }
}

struct YuklemeYaniti: Decodable {
    let konum: Int64
    let ad: String?
    let sha256: String?
}

extension Aktarim: URLSessionDataDelegate, URLSessionDownloadDelegate {
    func urlSession(_ s: URLSession, task: URLSessionTask, didSendBodyData _: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard let g = kayit[task.taskIdentifier] else { return }
        ilerle(g, g.konum + totalBytesSent, max(g.boyut, g.konum + totalBytesExpectedToSend))
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let g = kayit[downloadTask.taskIdentifier], !g.sorgu else { return }
        ilerle(g, totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ s: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        guard let g = kayit[task.taskIdentifier] else { return }
        guncelle(g.kimlik, kaydet: false) { $0.yazi = "Bağlantı bekleniyor" }
    }

    private func ilerle(_ g: Gorev, _ n: Int64, _ toplam: Int64) {
        hareket()
        guard toplam > 0 else { return }
        let oran = (Double(n) / Double(toplam) * 100).rounded() / 100 // %1 adım: ekran boşuna çizilmez
        guncelle(g.kimlik, kaydet: false) { $0.oran = oran; $0.yazi = g.tur == .gonder ? "Gönderiliyor" : "Alınıyor" }
        biriken += max(0, n - (sonBayt[g.kimlik] ?? n)) // ilk haber (kaldığı yer) hıza sayılmaz
        sonBayt[g.kimlik] = n
        let gecen = Date().timeIntervalSince(hizBaslangic)
        guard gecen >= 2 else { return } // 2 sn'de bir: yazı titremesin
        let anlik = Double(biriken) / gecen
        hiz = hiz == 0 || gecen > 10 ? anlik : hiz * 0.7 + anlik * 0.3
        biriken = 0
        hizBaslangic = Date()
        let kalan = satirlar.filter { !$0.bitti }.reduce(0.0) { $0 + Double(max($1.gorev.boyut, 0)) * (1 - $1.oran) }
        hizYazisi = Self.hizMetni(hiz, kalan: kalan)
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        yanitlar[dataTask.taskIdentifier, default: Data()].append(data)
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo yer: URL) {
        guard let h = downloadTask.response as? HTTPURLResponse else { return }
        let g = kayit[downloadTask.taskIdentifier] ?? Self.gorev(downloadTask)
        if (200..<300).contains(h.statusCode), g?.sorgu != true {
            // Fotoğraflar türü uzantıdan anlar: geçici dosya asıl uzantıyı taşır
            let hedef = Self.gelen.appendingPathComponent(UUID().uuidString).appendingPathExtension(((g?.ad ?? "") as NSString).pathExtension)
            guard (try? FileManager.default.moveItem(at: yer, to: hedef)) != nil else { return }
            inenler[downloadTask.taskIdentifier] = (hedef, h.value(forHTTPHeaderField: "X-SHA256"),
                                                    h.value(forHTTPHeaderField: "X-Tarih").flatMap(Double.init))
        } else {
            yanitlar[downloadTask.taskIdentifier] = try? Data(contentsOf: yer) // hata yazısı ya da "nerede kaldı" cevabı
        }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError hata: Error?) {
        let bilinen = kayit.removeValue(forKey: task.taskIdentifier)
        guard var g = bilinen ?? Self.gorev(task) else { return }
        let yanit = yanitlar.removeValue(forKey: task.taskIdentifier)
        let inen = inenler.removeValue(forKey: task.taskIdentifier)
        if canli[g.kimlik] == task.taskIdentifier {
            canli[g.kimlik] = nil
        } else if bilinen == nil {
            if canli[g.kimlik] != nil || satir(g.kimlik)?.bitti == true || yerelIs.contains(g.kimlik) {
                // Önceki açılıştan kalma haber: iş zaten yeniden başladı ya da bitti
                if let inen { try? FileManager.default.removeItem(at: inen.0) }
                return siradakiler()
            }
            satirlariEkle([g]) // uygulama arka planda yeniden açıldı, liste henüz yüklenmedi
        }
        let kod = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        let mesaj = yanit.flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty || $0.count > 300 ? nil : $0 } ?? "Hata \(kod)"

        if let e = hata as NSError? {
            if e.code == NSURLErrorCancelled, durdurulan.remove(g.kimlik) != nil { return bitir(g, hata: "Durduruldu") }
            // İndirme ilerledi ve kaldığı yerden sürecek: hak yenilenir (gönderimde bilgisayardaki konum ilerleyince)
            if g.tur == .al, e.userInfo[NSURLSessionDownloadTaskResumeData] != nil, task.countOfBytesReceived > 1 << 20 { g.deneme = 0 }
            if g.tur == .al, Self.yerHatasi(e) { return bitir(g, hata: "Telefonda yer kalmadı") } // denemek boşuna
            // Kopan bağlantı ya da iOS'un iptali (uygulama kapatıldı): kaldığı yerden sürer
            let kapandi = e.code == NSURLErrorCancelled
            return tekrar(g, devam: e.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
                          kapandi ? "Yarım kaldı" : "Bağlantı koptu", yazi: kapandi ? "Kaldığı yerden sürecek" : nil)
        }
        if kod == 401 {
            if Self.eskiOturum(task.originalRequest?.value(forHTTPHeaderField: "Cookie"), simdiki: Sunucu.shared.oturum) {
                return surdur(g) // PIN yeniden girilmiş; bu, eski oturumla başlamış işin cevabı
            }
            pinGerekli = true
            return bitir(g, hata: "PIN gerekli")
        }
        switch g.tur {
        case .gonder where g.sorgu:
            guard kod == 200, let y = yanit, let j = try? JSONDecoder().decode(YuklemeYaniti.self, from: y) else {
                return olmadi(g, kod, mesaj)
            }
            if let ad = j.ad, j.sha256 == g.sha { return bitir(g, hata: nil, ad: ad) } // önceden tamamlanmış, cevabı kaybolmuş
            if g.kaynak.isEmpty || !FileManager.default.fileExists(atPath: Self.giden.appendingPathComponent(g.kaynak).path) {
                return kaynakYok(g)
            }
            if j.konum > g.konum { g.deneme = 0 } // bilgisayara yeni kısım ulaşmış: hak yenilenir
            devamEt(g, j.konum)
        case .gonder:
            if kod == 409 { return tekrar(g, "Bilgisayarla eşleniyor") }
            if kod == 422 { return bozukGeldi(g) }
            guard kod == 200, let y = yanit, let j = try? JSONDecoder().decode(YuklemeYaniti.self, from: y) else {
                return olmadi(g, kod, mesaj)
            }
            if let ad = j.ad { return j.sha256 == g.sha ? bitir(g, hata: nil, ad: ad) : tekrar(g, "Bilgisayarla eşleniyor") }
            guard j.konum > g.konum else { return tekrar(g, "Bilgisayarla eşleniyor") }
            g.deneme = 0
            devamEt(g, j.konum) // bu dilim alındı, sıradaki
        case .al:
            guard let inen else {
                return (200..<300).contains(kod) ? tekrar(g, "Telefona yazılamadı") : olmadi(g, kod, mesaj)
            }
            g.inen = inen.0.lastPathComponent
            g.sha = inen.1
            g.tarih = inen.2
            dogrulaVeYerlestir(g)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            self.kaydet()
            self.arkaPlanBitti?()
            self.arkaPlanBitti = nil
        }
    }
}
