import CryptoKit
import Foundation
import Security

/// Bilgisayardaki Dosya Aktar programıyla konuşma. Adres yalnız Tailscale'den açılır; program ayrıca
/// Tailscale hesabına ve PIN'e bakar. PIN'den sonra gelen oturum anahtarı Anahtarlık'ta durur.
enum Sabit {
    static var sunucu: String {
        // __SUNUCU__: bulutta derlerken gizli ayardan yazılır (depo herkese açık, bilgisayarın adresi depoda durmaz)
        ProcessInfo.processInfo.environment["DOSYA_AKTAR_SUNUCU"] ?? "https://__SUNUCU__:8797"
    }
}

struct Oge: Decodable, Identifiable, Hashable {
    let ad: String
    let yol: String
    let klasor: Bool
    let boyut: Int64?
    let tarih: Double?
    var id: String { yol }
}

struct Liste: Decodable {
    let yol: String
    let ad: String
    let ogeler: [Oge]
    let varsayilan: String? // ilk ekrandan gönderilenlerin gittiği klasör (Masaüstü › Telefondan)
    var kesik: Bool? = nil // arama / son dosyalar süre dolduğu için yarıda kaldı
}

struct Agac: Decodable {
    let dosyalar: [AgacDosya]
    let atlanan: Int?
}

struct AgacDosya: Decodable {
    let yol: String
    let goreli: String
    let boyut: Int64
    let tarih: Double
}

enum SunucuHatasi: LocalizedError {
    case pinGerekli, ulasilamadi(String), mesaj(String)
    var errorDescription: String? {
        switch self {
        case .pinGerekli: return "PIN gerekli"
        case .ulasilamadi(let neden): return neden
        case .mesaj(let m): return m
        }
    }

    /// Hangisi kapalı: Tailscale'se kullanıcı yolda açar; bilgisayar ya da programsa boşuna denemez.
    static func baglantiYok(_ e: Error? = nil, kod: Int = 0) -> SunucuHatasi {
        if [502, 503, 504].contains(kod) { return .ulasilamadi("Bilgisayardaki Dosya Aktar kapalı") } // Tailscale var, program yok
        switch (e as? URLError)?.code {
        case .cannotFindHost?, .dnsLookupFailed?: return .ulasilamadi("Telefonda Tailscale kapalı") // bilgisayarın adı yalnız Tailscale'de çözülür
        case .notConnectedToInternet?: return .ulasilamadi("Telefonda internet yok")
        default: return .ulasilamadi("Bilgisayar kapalı ya da uykuda")
        }
    }
}

final class Sunucu {
    static let shared = Sunucu()
    private(set) var oturum: String? = Anahtarlik.oku()
    private let akis: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.timeoutIntervalForRequest = 30
        return URLSession(configuration: c)
    }()

    /// Sorgu değerleri elle kodlanır: URLComponents "+", "&" ve "=" harflerini kodlamaz, dosya adı bozulur.
    static func kodla(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))!
    }

    func istek(_ yol: String, _ sorgu: [(String, String)] = [], yontem: String = "GET") -> URLRequest {
        if oturum == nil { oturum = Anahtarlik.oku() } // ilk kilit açılmadan başladıysa Anahtarlık o an okunamamıştı
        let s = sorgu.map { "\($0.0)=\(Self.kodla($0.1))" }.joined(separator: "&")
        var r = URLRequest(url: URL(string: Sabit.sunucu + yol + (s.isEmpty ? "" : "?" + s))!)
        r.httpMethod = yontem
        r.setValue("1", forHTTPHeaderField: "X-Aktar")
        if let o = oturum { r.setValue("oturum=\(o)", forHTTPHeaderField: "Cookie") }
        return r
    }

    func veri(_ r: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let d: Data, y: URLResponse
        do { (d, y) = try await akis.data(for: r) } catch { throw SunucuHatasi.baglantiYok(error) }
        guard let h = y as? HTTPURLResponse else { throw SunucuHatasi.baglantiYok() }
        if h.statusCode == 401 { throw SunucuHatasi.pinGerekli }
        if [502, 503, 504].contains(h.statusCode) { throw SunucuHatasi.baglantiYok(kod: h.statusCode) } // program kapalı ya da yeniden açılıyor
        guard (200..<300).contains(h.statusCode) else {
            throw SunucuHatasi.mesaj(String(data: d, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? "Hata \(h.statusCode)")
        }
        return (d, h)
    }

    func giris(pin: String) async throws {
        var r = istek("/api/giris", yontem: "POST")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONEncoder().encode(["pin": pin])
        let (_, h) = try await veri(r)
        guard let cerez = h.value(forHTTPHeaderField: "Set-Cookie"),
              let jeton = cerez.split(separator: ";").first?.split(separator: "=", maxSplits: 1).last else {
            throw SunucuHatasi.mesaj("Giriş yapılamadı")
        }
        oturum = String(jeton)
        Anahtarlik.yaz(oturum)
    }

    func cikis() {
        oturum = nil
        Anahtarlik.yaz(nil)
    }

    func liste(_ yol: String) async throws -> Liste {
        try JSONDecoder().decode(Liste.self, from: try await veri(istek("/api/liste", [("yol", yol)])).0)
    }

    /// Masaüstü, Belgeler, İndirilenler'de son 7 günde değişen dosyalar (yeniden eskiye).
    func son() async throws -> Liste {
        try JSONDecoder().decode(Liste.self, from: try await veri(istek("/api/son")).0)
    }

    /// Adla arama: klasörde ve alt klasörlerinde (ilk ekranda Masaüstü, Belgeler, İndirilenler, Resimler).
    func ara(_ sorgu: String, yol: String) async throws -> Liste {
        try JSONDecoder().decode(Liste.self, from: try await veri(istek("/api/ara", [("q", sorgu), ("yol", yol)])).0)
    }

    /// Bilgisayarda sağ tık → Gönder → Telefon ile gönderilenler.
    func bekleyen() async throws -> [Oge] {
        struct Y: Decodable { let ogeler: [Oge] }
        return try JSONDecoder().decode(Y.self, from: try await veri(istek("/api/bekleyen")).0).ogeler
    }

    /// Telefon sıraya aldı: bilgisayardaki bekleyenler listesinden düşer.
    func bekleyenSil(_ yol: String) async throws {
        _ = try await veri(istek("/api/bekleyen", [("yol", yol)], yontem: "DELETE"))
    }

    static let bakmaSiniri: Int64 = 100 << 20 // bundan büyük belge önizlemeyle açılmaz (bellek), telefona alınır

    /// Kaydetmeden bakmak için (PDF, Word…): geçici klasöre kendi adıyla iner, birebir doğrulanır.
    /// Bir önceki bakılan silinir: telefonda yer tutmaz.
    func bakmaIcin(_ o: Oge) async throws -> URL {
        let (d, h) = try await veri(istek("/api/indir", [("yol", o.yol)]))
        if let beklenen = h.value(forHTTPHeaderField: "X-SHA256")?.lowercased(), Ozet.hex(SHA256.hash(data: d)) != beklenen {
            throw SunucuHatasi.mesaj("Dosya bozuk geldi, yeniden deneyin")
        }
        let klasor = FileManager.default.temporaryDirectory.appendingPathComponent("Bakilan")
        try? FileManager.default.removeItem(at: klasor)
        try FileManager.default.createDirectory(at: klasor, withIntermediateDirectories: true)
        let url = klasor.appendingPathComponent(o.ad)
        try d.write(to: url)
        return url
    }

    /// Bilgisayarın (Gezgin'in) küçük resmi, JPEG. Önizlemesi olmayan dosyada hata.
    func onizleme(_ yol: String, boyut: Int) async throws -> Data {
        try await veri(istek("/api/onizleme", [("yol", yol), ("boyut", String(boyut))])).0
    }

    /// Vazgeçilen gönderimin bilgisayarda bekleyen yarım dosyası silinir. Ulaşamazsa bilgisayar 7 gün sonra kendisi siler.
    func parcaSil(klasor: String, parca: String) {
        akis.dataTask(with: istek("/api/yukle", [("klasor", klasor), ("parca", parca)], yontem: "DELETE")).resume()
    }

    /// Klasördeki bütün dosyalar; `atlanan`: okunamayan (izin yok, yol çok uzun) öğe sayısı.
    func agac(_ yol: String) async throws -> Agac {
        try JSONDecoder().decode(Agac.self, from: try await veri(istek("/api/agac", [("yol", yol)])).0)
    }
}

/// Oturum anahtarı: telefon kilitliyken de (arka planda aktarım sürerken) okunabilsin, başka cihaza yedeklenmesin.
enum Anahtarlik {
    private static let sorgu: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: "oturum"]

    static func oku() -> String? {
        var q = sorgu
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var sonuc: AnyObject?
        if SecItemCopyMatching(q as CFDictionary, &sonuc) == errSecSuccess, let d = sonuc as? Data {
            return String(data: d, encoding: .utf8)
        }
        return UserDefaults.standard.string(forKey: "oturum")
    }

    static func yaz(_ deger: String?) {
        SecItemDelete(sorgu as CFDictionary)
        UserDefaults.standard.removeObject(forKey: "oturum")
        guard let deger else { return }
        var q = sorgu
        q[kSecValueData as String] = Data(deger.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        if SecItemAdd(q as CFDictionary, nil) != errSecSuccess {
            UserDefaults.standard.set(deger, forKey: "oturum") // imzasız deneme ortamında Anahtarlık yoksa
        }
    }
}
