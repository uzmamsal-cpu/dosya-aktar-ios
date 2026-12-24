import CryptoKit
import Foundation
import Photos

/// SHA-256: gönderilen ve alınan her dosya bununla karşılaştırılır (1 bayt bile farklıysa kabul edilmez).
enum Ozet {
    static func hex(_ d: SHA256.Digest) -> String { d.map { String(format: "%02x", $0) }.joined() }

    static func dosya(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var s = SHA256()
        while true {
            let d = try autoreleasepool { try h.read(upToCount: 4 << 20) } ?? Data()
            if d.isEmpty { break }
            s.update(data: d)
        }
        return hex(s.finalize())
    }

    /// Kopyalarken aynı anda özet çıkarır: dosya bir kez okunur (daha az ısınma).
    static func kopyala(_ kaynak: URL, _ hedef: URL) throws -> String {
        let oku = try FileHandle(forReadingFrom: kaynak)
        defer { try? oku.close() }
        FileManager.default.createFile(atPath: hedef.path, contents: nil)
        let yaz = try FileHandle(forWritingTo: hedef)
        defer { try? yaz.close() }
        var s = SHA256()
        while true {
            let d = try autoreleasepool { try oku.read(upToCount: 4 << 20) } ?? Data()
            if d.isEmpty { break }
            s.update(data: d)
            try yaz.write(contentsOf: d)
        }
        return hex(s.finalize())
    }
}

enum Fotograf {
    static let sonGonderimAnahtari = "yeniCekilenlerTarihi"
    static let adayAnahtari = "yeniCekilenlerAday" // gönderim hatasız bitince sonGonderim olur
    static let pcdenGelenAnahtari = "pcdenGelenFotolar"
    private static let pcdenKilit = NSLock()

    /// Bilgisayardan alınıp Fotoğraflar'a konanlar: "Yeni çekilenler" onları geri göndermesin.
    static func pcdenGeldi(_ kimlik: String) {
        pcdenKilit.lock() // birlikte biten doğrulamalar aynı anda yazar: biri kaybolup geri gönderilmesin
        defer { pcdenKilit.unlock() }
        let l = UserDefaults.standard.stringArray(forKey: pcdenGelenAnahtari) ?? []
        UserDefaults.standard.set(Array((l + [kimlik]).suffix(5000)), forKey: pcdenGelenAnahtari)
    }

    /// "Yeni çekilenler": verilen tarihten sonra çekilen fotoğraf/videolar (eskiden yeniye) ve en yenisinin tarihi.
    static func yeniCekilenler(sonra: Date) -> ([String], Date) {
        let s = PHFetchOptions()
        // ileri tarihli (saati yanlış makineden gelen) fotoğraf tarihi geleceğe taşıyıp sonrakileri gizlemesin
        s.predicate = NSPredicate(format: "creationDate > %@ AND creationDate <= %@", sonra as NSDate, Date() as NSDate)
        s.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        var kimlikler: [String] = [], enYeni = sonra
        let pcden = Set(UserDefaults.standard.stringArray(forKey: pcdenGelenAnahtari) ?? [])
        PHAsset.fetchAssets(with: s).enumerateObjects { a, _, _ in
            guard !pcden.contains(a.localIdentifier) else { return }
            kimlikler.append(a.localIdentifier)
            if let d = a.creationDate, d > enYeni { enYeni = d }
        }
        return (kimlikler, enYeni)
    }

    /// Son "Yeni çekilenler" gönderiminden beri; ilk kez basılınca bugün çekilenler.
    static var sonGonderim: Date {
        UserDefaults.standard.object(forKey: sonGonderimAnahtari) as? Date ?? Calendar.current.startOfDay(for: Date())
    }
    /// Fotoğraflar'daki dosyalar: çekilen fotoğraf/video, Canlı Fotoğraf'ın videosu, RAW+JPEG'in ikincisi;
    /// düzenlendiyse yalnız düzenlenmiş hâli (kullanıcı kararı). Hiçbiri yeniden kodlanmaz.
    static let alinacak: [PHAssetResourceType] = [.photo, .video, .audio, .alternatePhoto, .pairedVideo,
                                                  .fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo]

    /// Düzenlenmiş hâl varsa aslı (ve RAW eşi) gitmez; Canlı kapatıldıysa eski video da gitmez.
    static func gidecek(_ turler: [PHAssetResourceType], canli: Bool) -> [PHAssetResourceType] {
        let t = Set(turler), duzenli = t.contains(.fullSizePhoto)
        return turler.filter { k in
            switch k {
            case .photo, .alternatePhoto: return !duzenli
            case .video: return !t.contains(.fullSizeVideo)
            case .pairedVideo: return !t.contains(.fullSizePairedVideo) && (canli || !duzenli)
            default: return true
            }
        }
    }

    static func kaynaklar(_ varlik: PHAsset) -> [(PHAssetResource, String)] {
        let hepsi = PHAssetResource.assetResources(for: varlik).filter { alinacak.contains($0.type) }
        let secilen = Set(gidecek(hepsi.map(\.type), canli: varlik.mediaSubtypes.contains(.photoLive)))
        let duzenli: [PHAssetResourceType] = [.fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo]
        let asil = hepsi.first { $0.type == .photo || $0.type == .video }?.originalFilename ?? "dosya"
        return hepsi.filter { secilen.contains($0.type) }.map { k in
            guard duzenli.contains(k.type) else { return (k, k.originalFilename) }
            // Düzenlenmiş hâl tek gider: aslının adıyla (IMG_1234), kendi uzantısıyla (Fotoğraflar adı FullSizeRender verir)
            let ust = (k.type == .fullSizePairedVideo ? hepsi.first { $0.type == .pairedVideo }?.originalFilename : nil) ?? asil
            let kok = (ust as NSString).deletingPathExtension
            let uzanti = (k.originalFilename as NSString).pathExtension
            return (k, uzanti.isEmpty ? kok : kok + "." + uzanti)
        }
    }

    // Süren dışarı alma (sırayla, en çok bir tane): Durdur'a basılınca iptal edilir, iCloud'dan inen video beklenmez
    private static let kilit = NSLock()
    private static var suren: (sahip: ObjectIdentifier, istek: PHAssetResourceDataRequestID, bitir: (Error?) -> Void)?

    static func iptal() {
        kilit.lock()
        let s = suren
        suren = nil
        kilit.unlock()
        guard let s else { return }
        PHAssetResourceManager.default().cancelDataRequest(s.istek)
        s.bitir(CancellationError()) // Fotoğraflar iptal haberini vermese de sıradakiler takılmasın
    }

    /// Fotoğraflar'dan bayt bayt dışarı alır, yazarken özetini çıkarır. iCloud'daysa aslını indirir.
    static func disariAktar(_ kaynak: PHAssetResource, klasor: URL) async throws -> (URL, String) {
        let hedef = klasor.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: hedef.path, contents: nil)
        let yaz = try FileHandle(forWritingTo: hedef)
        final class Durum { var ozet = SHA256(); var hata: Error?; var bitti = false }
        let d = Durum()
        let ayar = PHAssetResourceRequestOptions()
        ayar.isNetworkAccessAllowed = true
        do {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let bitir: (Error?) -> Void = { e in // devam en çok bir kez: iptal ya da Fotoğraflar'ın haberi
                    kilit.lock()
                    let ilk = !d.bitti
                    d.bitti = true
                    if suren?.sahip == ObjectIdentifier(d) { suren = nil }
                    kilit.unlock()
                    guard ilk else { return }
                    if let e { c.resume(throwing: e) } else { c.resume() }
                }
                let istek = PHAssetResourceManager.default().requestData(for: kaynak, options: ayar, dataReceivedHandler: { veri in
                    guard d.hata == nil else { return }
                    do { try yaz.write(contentsOf: veri); d.ozet.update(data: veri) } catch {
                        d.hata = error // telefon doldu: iCloud'dan inen videonun kalanı boşuna beklenmesin
                        kilit.lock()
                        let s = suren
                        kilit.unlock()
                        if let s, s.sahip == ObjectIdentifier(d) { PHAssetResourceManager.default().cancelDataRequest(s.istek) }
                        try? yaz.close()
                        bitir(error) // iptal haberi gelmese de beklenmez; asıl neden (yer yok) söylenir
                    }
                }, completionHandler: { e in
                    try? yaz.close()
                    bitir(d.hata ?? e) // yazma hatası (telefon dolu) iptal haberinden önce gelir
                })
                kilit.lock()
                if !d.bitti { suren = (ObjectIdentifier(d), istek, bitir) }
                kilit.unlock()
            }
        } catch {
            try? yaz.close()
            try? FileManager.default.removeItem(at: hedef)
            throw error
        }
        return (hedef, Ozet.hex(d.ozet.finalize()))
    }

    /// Dosyayı Fotoğraflar'a olduğu gibi ekler (yeniden kodlanmaz), adı korunur. tasi: dosya kopyalanmaz, taşınır.
    /// Döner: yeni öğenin kimliği.
    @discardableResult
    static func kaydet(_ dosya: URL, ad: String, video: Bool, tasi: Bool = false) async throws -> String? {
        final class Kutu { var kimlik: String? }
        let k = Kutu()
        try await PHPhotoLibrary.shared().performChanges {
            let r = PHAssetCreationRequest.forAsset()
            let o = PHAssetResourceCreationOptions()
            o.originalFilename = ad
            o.shouldMoveFile = tasi
            r.addResource(with: video ? .video : .photo, fileURL: dosya, options: o)
            k.kimlik = r.placeholderForCreatedAsset?.localIdentifier
        }
        return k.kimlik
    }
}
