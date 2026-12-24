import Photos
import PDFKit
import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct AnaEkran: View {
    @State private var girisli = Sunucu.shared.oturum != nil
    @Environment(\.scenePhase) private var evre
    @State private var denemeDurumu = ""
    @ObservedObject private var aktarim = Aktarim.shared

    var body: some View {
        Group {
            if girisli { Gezgin() } else { GirisEkrani { girisli = true; Aktarim.shared.pinGirildi() } }
        }
        .overlay(alignment: .top) {
            if !denemeDurumu.isEmpty { Text(denemeDurumu).accessibilityIdentifier("izinDurumu") }
        }
        .onChange(of: evre) { e in // bilgisayarda "Gönder → Telefon" denenler açılınca iner
            if e == .active, girisli { Task { await Aktarim.shared.bilgisayardanGelenleriAl() } }
        }
        .onChange(of: girisli) { g in if g { Task { await Aktarim.shared.bilgisayardanGelenleriAl() } } }
        .onChange(of: aktarim.pinGerekli) { gerekli in
            guard gerekli else { return }
            Sunucu.shared.cikis()
            girisli = false
            aktarim.pinGerekli = false
        }
        .task {
            #if DEBUG // yalnız bulut denemesi: ekran görüntüsü için kendiliğinden giriş/çıkış
            let ortam = ProcessInfo.processInfo.environment
            if ortam["DOSYA_AKTAR_CIKIS"] != nil { Sunucu.shared.cikis(); girisli = false }
            if let pin = ortam["DOSYA_AKTAR_PIN"], !girisli, (try? await Sunucu.shared.giris(pin: pin)) != nil { girisli = true }
            if ortam["DOSYA_AKTAR_IZIN"] != nil {
                denemeDurumu = "izin:\((await PHPhotoLibrary.requestAuthorization(for: .readWrite)).rawValue)"
            }
            #endif
            // kapalı uygulama açılınca (oturum kayıtlı): evre/giriş değişmeyebilir, bekleyenler burada da sorulur
            if girisli { await Aktarim.shared.bilgisayardanGelenleriAl() }
        }
    }
}

struct GirisEkrani: View {
    let girdi: () -> Void
    @State private var pin = ""
    @State private var hata = ""
    @State private var bekliyor = false

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "arrow.up.arrow.down.circle.fill").font(.system(size: 72)).foregroundStyle(.blue)
            Text("Dosya Aktar").font(.largeTitle.bold())
            SecureField("PIN", text: $pin)
                .keyboardType(.numberPad)
                .textContentType(.password)
                .multilineTextAlignment(.center)
                .font(.title2)
                .padding()
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            Button {
                Task { await gir() }
            } label: {
                Text("Gir").font(.headline).frame(maxWidth: .infinity).padding(8)
            }
            .buttonStyle(.borderedProminent)
            .disabled(pin.count < 4 || bekliyor)
            Text(hata).foregroundStyle(.red).multilineTextAlignment(.center)
            Spacer()
            Spacer()
        }
        .padding(32)
    }

    func gir() async {
        bekliyor = true
        defer { bekliyor = false }
        do {
            try await Sunucu.shared.giris(pin: pin)
            girdi()
        } catch {
            hata = error.localizedDescription
        }
    }
}

struct Gezgin: View {
    @ObservedObject private var aktarim = Aktarim.shared
    @State private var yol: [String] = {
        #if DEBUG
        if let y = ProcessInfo.processInfo.environment["DOSYA_AKTAR_YOL"] { return [y] }
        #endif
        return []
    }()

    var body: some View {
        NavigationStack(path: $yol) {
            KlasorEkrani(yol: "")
                .navigationDestination(for: String.self) { KlasorEkrani(yol: $0) }
        }
        .environment(\.klasoruAc) { yol.append($0) }
        .safeAreaInset(edge: .bottom, spacing: 0) { AktarimCubugu() }
        .alert(aktarim.uyari ?? "", isPresented: Binding(get: { aktarim.uyari != nil }, set: { if !$0 { aktarim.uyari = nil } })) {
            Button("Tamam") {}
        }
    }
}

/// Son dosyalar / arama sonucunda "Klasörünü aç": gezginin yoluna eklenir.
private struct KlasoruAcAnahtari: EnvironmentKey { static let defaultValue: (String) -> Void = { _ in } }
extension EnvironmentValues {
    var klasoruAc: (String) -> Void {
        get { self[KlasoruAcAnahtari.self] }
        set { self[KlasoruAcAnahtari.self] = newValue }
    }
}

struct KlasorEkrani: View {
    let yol: String
    @Environment(\.klasoruAc) private var klasoruAc
    @State private var liste: Liste?
    @State private var hata: String?
    @State private var secili: Set<String> = []
    @State private var nereden = false
    @State private var fotoSec = false
    @State private var dosyaSec = false
    @State private var uyari: String?
    @State private var yeniler: ([String], Date)? // "Yeni çekilenler" onayı bekleyen
    @State private var buyukAlim: Aktarim.Alinacak? // büyük klasör indirme onayı bekleyen
    @State private var bakilan: Oge?
    @State private var belge: Oge? // PDF, Word… kaydetmeden bakılan
    @State private var siralanmis: [Oge] = [] // bir kez sıralanır: büyük klasörde her dokunuşta yeniden sıralanmasın
    @AppStorage("yeniUstte") private var yeniUstte = false
    @AppStorage("sabitler") private var sabitlerMetni = ""
    @State private var aranan = ""
    @State private var bulunan: [Oge]? // nil: arama yok
    @State private var aramaKesik = false

    static let sonYol = "son:" // "Son dosyalar" ekranı (bilgisayardaki bir yol değil)
    static let turkce = ["Desktop": "Masaüstü", "Documents": "Belgeler", "Downloads": "İndirilenler", "Pictures": "Resimler"]

    var baslik: String {
        guard let l = liste else { return yol.isEmpty ? "Bilgisayar" : son ? "Son dosyalar" : kisaAd(yol) }
        return Self.turkce[l.ad] ?? l.ad
    }

    /// Dosyanın bulunduğu klasör: "C:\\a\\b.pdf" → "C:\\a", "C:\\b.pdf" → "C:\\".
    static func ustKlasor(_ y: String) -> String? {
        guard let i = y.lastIndex(where: { $0 == "\\" || $0 == "/" }) else { return nil }
        let ust = String(y[..<i])
        return ust.hasSuffix(":") ? ust + "\\" : ust.isEmpty ? "/" : ust
    }

    /// Windows yolunun son parçası (liste gelmeden başlıkta bütün yol görünmesin).
    func kisaAd(_ y: String) -> String {
        let ad = y.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? y
        return Self.turkce[ad] ?? ad
    }
    var son: Bool { yol == Self.sonYol }
    var klasorde: Bool { !yol.isEmpty && !son }
    var secilebilir: Bool { !yol.isEmpty || bulunan != nil } // ilk ekranda yalnız arama sonucu seçilir
    var gorunen: [Oge] { bulunan ?? siralanmis }

    /// Telefondan gönderilenlerin gideceği klasör: açık klasör, ilk ekranda Masaüstü › Telefondan.
    var hedef: String? { yol.isEmpty ? liste?.varsayilan : son ? nil : yol }

    var body: some View {
        List {
            if let hata { Text(hata).foregroundStyle(.red) }
            if liste == nil && hata == nil { ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden) }
            if son && liste?.kesik == true && bulunan == nil {
                Text("Bilgisayarda çok dosya var, hepsine bakılamadı").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(gorunen) { satir($0) }
            if bulunan?.isEmpty == true { Text("Bulunamadı").foregroundStyle(.secondary) }
            if bulunan != nil && aramaKesik { Text("Hepsi gösterilmedi: daha uzun yazın ya da bir alt klasörde arayın").font(.caption).foregroundStyle(.secondary) }
            if bulunan == nil, liste?.ogeler.isEmpty == true { Text(son ? "Son 7 günde kaydedilen dosya yok" : "Klasör boş").foregroundStyle(.secondary) }
        }
        .listStyle(.plain)
        .navigationTitle(baslik)
        .navigationBarTitleDisplayMode(.inline)
        .task { await yukle() }
        .searchable(text: $aranan, prompt: yol.isEmpty || son ? "Masaüstü, Belgeler… içinde ara" : "Bu klasörde ara")
        .autocorrectionDisabled()
        .task(id: aranan) { await aramaYap() }
        .refreshable { await yukle() }
        .safeAreaInset(edge: .bottom, spacing: 0) { if (hedef != nil && aranan.isEmpty) || !secili.isEmpty { islemler } }
        .toolbar {
            if klasorde {
                Menu {
                    Picker("Sırala", selection: $yeniUstte) {
                        Text("Ada göre").tag(false)
                        Text("En yeni üstte").tag(true)
                    }
                    let sabit = Sabitler.coz(sabitlerMetni).contains { $0.yol == yol }
                    Button { sabitlerMetni = Sabitler.degistir(sabitlerMetni, ad: baslik, yol: yol) } label: {
                        Label(sabit ? "Baştan kaldır" : "Başa sabitle", systemImage: sabit ? "pin.slash" : "pin")
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("Seçenekler")
            }
        }
        .onChange(of: yeniUstte) { y in if let l = liste { siralanmis = Self.sirala(l.ogeler, kok: !klasorde, yeni: y) } }
        .onChange(of: sabitlerMetni) { _ in if yol.isEmpty, let l = liste { siralanmis = ilkEkran(l.ogeler) } }
        .confirmationDialog("Telefondan gönder", isPresented: $nereden) {
            Button("Yeni çekilenler") { Task { await yeniCekilenler() } }
            Button("Fotoğraflar'dan") { Task { await fotoIzni() } }
            Button("Dosyalar'dan") { dosyaSec = true }
        }
        .alert(buyukAlim.map { "\($0.gorevler.count) dosya, \(boyutYazi($0.bayt)) indirilsin mi?" } ?? "",
               isPresented: Binding(get: { buyukAlim != nil }, set: { if !$0 { buyukAlim = nil } }), presenting: buyukAlim) { a in
            Button("İndir") { var b = a; b.kusak = nil; Task { await Aktarim.shared.kuyrugaAl(b) } }
            Button("Vazgeç", role: .cancel) {}
        }
        .alert("\(yeniler?.0.count ?? 0) yeni fotoğraf/video gönderilsin mi?",
               isPresented: Binding(get: { yeniler != nil }, set: { if !$0 { yeniler = nil } }), presenting: yeniler) { y in
            Button("Gönder") {
                guard let hedef else { return }
                // tarih ancak hepsi hatasız gidince ilerler (Aktarim.hepsiBitti); yarım kalırsa bir dahakinde yine sorulur
                Task { uyari = await Aktarim.shared.fotograflardan(y.0, pcKlasor: hedef, yeniTarih: y.1) }
            }
            Button("Vazgeç", role: .cancel) {}
        } message: { _ in
            Text(Fotograf.sonGonderim.formatted(date: .abbreviated, time: .shortened) + " sonrası çekilenler")
        }
        .sheet(isPresented: $fotoSec) {
            FotoSecici { kimlikler in
                guard !kimlikler.isEmpty else { return }
                guard let hedef else { return }
                Task { uyari = await Aktarim.shared.fotograflardan(kimlikler, pcKlasor: hedef) }
            }
            .ignoresSafeArea()
        }
        .fileImporter(isPresented: $dosyaSec, allowedContentTypes: [.item], allowsMultipleSelection: true) { sonuc in
            if case .success(let urller) = sonuc, let hedef { Task { await Aktarim.shared.dosyalardan(urller, pcKlasor: hedef) } }
        }
        .sheet(item: $bakilan) { o in
            // sağa/sola kaydırınca klasördeki öteki fotoğraflar (dokunulanın çevresinde en çok 50'şer)
            let medya = gorunen.filter { Onizlemeler.shared.resimli($0) }
            let i = medya.firstIndex(of: o) ?? 0
            Onizleme(ogeler: medya.isEmpty ? [o] : Array(medya[max(0, i - 50)...min(medya.count - 1, i + 50)]), ilk: o) { al([$0]) }
        }
        .sheet(item: $belge) { o in BelgeEkrani(oge: o) { al([o]) } }
        .alert(uyari ?? "", isPresented: Binding(get: { uyari != nil }, set: { if !$0 { uyari = nil } })) {
            Button("Tamam") {}
        }
    }

    /// Klasörler önce, adlar Finder gibi (2 < 10). İlk ekranın (Masaüstü, sürücüler) sırası korunur.
    static func sirala(_ ogeler: [Oge], kok: Bool, yeni: Bool = false) -> [Oge] {
        kok ? ogeler : ogeler.sorted {
            if $0.klasor != $1.klasor { return $0.klasor }
            if yeni, ($0.tarih ?? 0) != ($1.tarih ?? 0) { return ($0.tarih ?? 0) > ($1.tarih ?? 0) }
            return $0.ad.localizedStandardCompare($1.ad) == .orderedAscending
        }
    }

    @ViewBuilder func satir(_ o: Oge) -> some View {
        let icerik = HStack(spacing: 12) {
            if o.yol == Self.sonYol {
                Image(systemName: "clock.fill").font(.title2).foregroundStyle(.orange).frame(width: 44)
            } else if o.klasor {
                Image(systemName: yol.isEmpty && Sabitler.coz(sabitlerMetni).contains { $0.yol == o.yol } ? "pin.circle.fill" : "folder.fill")
                    .font(.title2).foregroundStyle(.blue).frame(width: 44)
            } else {
                KucukResim(oge: o)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(o.ad).lineLimit(1).truncationMode(.middle)
                if let alt = altYazi(o) { Text(alt).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            if secilebilir {
                Button { degistir(o.yol) } label: {
                    Image(systemName: secili.contains(o.yol) ? "checkmark.circle.fill" : "circle").font(.title2)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(secili.contains(o.yol) ? "Seçimi kaldır" : "Seç")
            }
        }
        .padding(.vertical, 6)
        if o.klasor {
            NavigationLink(value: o.yol) { icerik }
                .contextMenu {
                    if o.yol != Self.sonYol {
                        let sabit = Sabitler.coz(sabitlerMetni).contains { $0.yol == o.yol }
                        Button { sabitlerMetni = Sabitler.degistir(sabitlerMetni, ad: o.ad, yol: o.yol) } label: {
                            Label(sabit ? "Baştan kaldır" : "Başa sabitle", systemImage: sabit ? "pin.slash" : "pin")
                        }
                    }
                }
        } else {
            // Resmi olan dosyaya dokununca büyük açılır; diğerleri dokununca seçilir
            icerik.contentShape(Rectangle()).onTapGesture {
                if Onizlemeler.shared.resimli(o) { bakilan = o } else if belgeMi(o) { belge = o } else if secilebilir { degistir(o.yol) }
            }
            .contextMenu {
                if son || bulunan != nil, let ust = Self.ustKlasor(o.yol) {
                    Button { klasoruAc(ust) } label: { Label("Klasörünü aç", systemImage: "folder") }
                }
            }
        }
    }

    var islemler: some View {
        VStack(spacing: 4) {
            if yol.isEmpty && secili.isEmpty { Text("Masaüstü › Telefondan klasörüne").font(.caption).foregroundStyle(.secondary) }
            if secili.isEmpty {
                Button { nereden = true } label: {
                    Label("Telefondan gönder", systemImage: "arrow.up").font(.headline).frame(maxWidth: .infinity).padding(8)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button { al(seciliOgeler) } label: {
                    Label("Telefona al (\(secili.count))", systemImage: "arrow.down").font(.headline).frame(maxWidth: .infinity).padding(8)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    /// Seçilenler (arama sonucundan da seçilebilir); aynı dosya iki kez inmesin.
    var seciliOgeler: [Oge] {
        var gorulen = Set<String>()
        return ((bulunan ?? []) + (liste?.ogeler ?? [])).filter { secili.contains($0.yol) && gorulen.insert($0.yol).inserted }
    }

    func aramaYap() async {
        let q = aranan.trimmingCharacters(in: .whitespaces)
        guard q.count >= 2 else {
            if bulunan != nil { secili.formIntersection((liste?.ogeler ?? []).map(\.yol)) } // görünmeyen seçili kalmasın
            bulunan = nil
            return
        }
        try? await Task.sleep(nanoseconds: 600_000_000) // yazarken her harfte bilgisayar taranmasın
        guard !Task.isCancelled else { return }
        do {
            let l = try await Sunucu.shared.ara(q, yol: son ? "" : yol)
            guard !Task.isCancelled else { return }
            bulunan = l.ogeler
            aramaKesik = l.kesik ?? false
            hata = nil
            secili.formIntersection((l.ogeler + (liste?.ogeler ?? [])).map(\.yol)) // görünmeyen seçili kalmasın
        } catch {
            if !Task.isCancelled { hataGoster(error) }
        }
    }

    func degistir(_ y: String) {
        if secili.contains(y) { secili.remove(y) } else { secili.insert(y) }
    }

    /// Fotoğraf/video galeriye, diğer dosyalar ve klasörler Dosyalar'a iner.
    func al(_ ogeler: [Oge]) {
        secili.subtract(ogeler.map(\.yol))
        let medya = ogeler.contains { o in
            let u = (o.ad as NSString).pathExtension.lowercased()
            return !o.klasor && (Aktarim.fotoUzanti.contains(u) || Aktarim.videoUzanti.contains(u))
        }
        Task {
            if medya { _ = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
            guard let a = await Aktarim.shared.alinacaklarVeUyar(ogeler, fotograflara: true) else { return }
            if a.buyuk && ogeler.contains(where: \.klasor) { buyukAlim = a } // mobil veride yanlışlıkla dev klasör inmesin
            else { await Aktarim.shared.kuyrugaAl(a) }
        }
    }

    func yeniCekilenler() async {
        let izin = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard izin == .authorized else { // sınırlı izinde yeni çekilenler görünmez
            uyari = "Bunun için Tüm Fotoğraflar izni gerekir. Ayarlar › Dosya Aktar › Fotoğraflar › Tüm Fotoğraflar"
            return
        }
        let y = Fotograf.yeniCekilenler(sonra: Fotograf.sonGonderim)
        if y.0.isEmpty { uyari = "Son gönderimden beri yeni fotoğraf yok" } else { yeniler = y }
    }

    func fotoIzni() async {
        let izin = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        if izin == .authorized || izin == .limited { fotoSec = true }
        else { uyari = "Fotoğraflar izni kapalı. Ayarlar › Dosya Aktar › Fotoğraflar › Tüm Fotoğraflar" }
    }

    func yukle() async {
        do {
            let l = son ? try await Sunucu.shared.son() : try await Sunucu.shared.liste(yol)
            if let v = l.varsayilan { UserDefaults.standard.set(v, forKey: Aktarim.varsayilanAnahtari) }
            siralanmis = yol.isEmpty ? ilkEkran(l.ogeler) : Self.sirala(l.ogeler, kok: son, yeni: yeniUstte)
            secili.formIntersection((l.ogeler + (bulunan ?? [])).map(\.yol)) // bilgisayarda silinen seçili kalmasın (düğmedeki sayı doğru olsun)
            liste = l
            hata = nil
        } catch {
            hataGoster(error)
        }
    }

    /// İlk ekran: Son dosyalar, başa sabitlenen klasörler, sonra Masaüstü, Belgeler, sürücüler.
    func ilkEkran(_ yerler: [Oge]) -> [Oge] {
        let sabitler = Sabitler.coz(sabitlerMetni).map { Oge(ad: $0.ad, yol: $0.yol, klasor: true, boyut: nil, tarih: nil) }
        let kalan = yerler.filter { y in !sabitler.contains { $0.yol == y.yol } } // aynı satır iki kez olmasın
        return [Oge(ad: "Son dosyalar", yol: Self.sonYol, klasor: true, boyut: nil, tarih: nil)] + sabitler + kalan
    }

    func hataGoster(_ e: Error) {
        if case SunucuHatasi.pinGerekli = e { Aktarim.shared.pinGerekli = true } else { hata = e.localizedDescription }
    }

    func altYazi(_ o: Oge) -> String? {
        if o.yol == Self.sonYol { return "Son 7 günde kaydedilenler" }
        if son || bulunan != nil, let t = o.tarih { // hangi klasörde, ne zaman (saatiyle): "dün kaydettiğim teklif"
            let klasor = o.yol.split(whereSeparator: { $0 == "\\" || $0 == "/" }).dropLast().last.map { Self.turkce[String($0)] ?? String($0) }
            let d = Date(timeIntervalSince1970: t) // son yarım yıl: gün ay saat (yılbaşında da); eski: gün ay yıl
            let zaman = d > Date.now.addingTimeInterval(-180 * 86400)
                ? d.formatted(.dateTime.day().month(.abbreviated).hour().minute()) : d.formatted(.dateTime.day().month(.abbreviated).year())
            let boyut = o.klasor ? nil : boyutYazi(o.boyut ?? 0)
            return [klasor, boyut, zaman].compactMap { $0 }.joined(separator: " · ")
        }
        let tarih = o.tarih.map { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .omitted) }
        if o.klasor { return tarih }
        let boyut = boyutYazi(o.boyut ?? 0)
        return [boyut, tarih].compactMap { $0 }.joined(separator: " · ")
    }
}

/// İlk ekranın başına sabitlenen klasörler; telefonda saklanır (ad + bilgisayardaki yol).
enum Sabitler {
    struct Sabit: Codable, Equatable { let ad: String; let yol: String }

    static func coz(_ metin: String) -> [Sabit] {
        (try? JSONDecoder().decode([Sabit].self, from: Data(metin.utf8))) ?? []
    }

    /// Sabit değilse sona ekler, sabitse kaldırır.
    static func degistir(_ metin: String, ad: String, yol: String) -> String {
        var l = coz(metin)
        if l.contains(where: { $0.yol == yol }) { l.removeAll { $0.yol == yol } } else { l.append(Sabit(ad: ad, yol: yol)) }
        return String(decoding: (try? JSONEncoder().encode(l)) ?? Data("[]".utf8), as: UTF8.self)
    }
}

struct AktarimCubugu: View {
    @ObservedObject private var a = Aktarim.shared
    @State private var acik = false
    @State private var acilan: URL? // tek dosya geldiyse doğrudan açılır (bakılır, paylaşılır)

    var body: some View {
        let suren = a.satirlar.filter { !$0.bitti }
        let hatali = a.satirlar.filter(\.hatali).count
        let parti = a.satirlar.filter { a.sonParti.contains($0.id) }
        // son iş tek dosyaydı ve Dosyalar'a indi: çubuk adını söyler, dokununca o dosya açılır
        let tamam = suren.isEmpty && hatali == 0 && a.uyari == nil
        let tek = tamam && parti.count == 1
            ? parti.first.flatMap { s in Aktarim.telefondakiYer(s).map { (ad: s.ad, url: $0) } } : nil
        let gelen = tamam && parti.count > 1 && parti.allSatisfy { $0.tur == .al } ? parti.count : nil // "3 dosya geldi"
        if !a.satirlar.isEmpty {
            HStack(spacing: 0) {
                Button { // dosya bu arada Dosyalar'dan silinmiş olabilir: o zaman liste açılır
                    if let tek, FileManager.default.fileExists(atPath: tek.url.path) { acilan = tek.url } else { acik = true }
                } label: {
                    HStack(spacing: 10) {
                        let eksik = hatali > 0 || a.uyari != nil // uyarı penceresi kapatılana kadar "hepsi" denmez
                        Image(systemName: !suren.isEmpty ? "arrow.up.arrow.down.circle"
                              : eksik ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                            .foregroundStyle(!suren.isEmpty ? Color.blue : eksik ? Color.orange : Color.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(!suren.isEmpty ? "\(suren.count) aktarım sürüyor" + (hatali > 0 ? " · \(hatali) olmadı" : "")
                                 : hatali > 0 ? "\(hatali) aktarım olmadı" : a.uyari ?? tek.map { "\($0.ad) geldi" } ?? gelen.map { "\($0) dosya geldi" } ?? "Hepsi birebir doğrulandı")
                                .lineLimit(1).truncationMode(.middle)
                            if !suren.isEmpty, let alt = a.sicak ? "Telefon ısındı, yavaşlatıldı" : a.hizYazisi {
                                Text(alt).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer()
                        if !suren.isEmpty {
                            ProgressView(value: suren.map(\.oran).reduce(0, +) / Double(suren.count)).frame(width: 90)
                        }
                    }
                    .padding(.leading)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .sheet(item: Binding(get: { acilan.map(Acilan.init) }, set: { acilan = $0?.url })) { TelefondakiDosya(url: $0.url) }
                Button { acik = true } label: { // bütün liste
                    Image(systemName: "chevron.up").foregroundStyle(.secondary)
                        .padding(.horizontal).padding(.vertical, 12).contentShape(Rectangle())
                }
                .accessibilityLabel("Aktarımlar")
            }
            .buttonStyle(.plain)
            .background(.bar)
            .sheet(isPresented: $acik) { AktarimListesi() }
        }
    }
}

struct AktarimListesi: View {
    @ObservedObject private var a = Aktarim.shared
    @Environment(\.dismiss) private var kapat
    @State private var durdurSor = false
    @State private var acilan: URL? // telefona alınan dosya: bakılır, paylaşılır (WhatsApp, Mail…)

    var body: some View {
        NavigationStack {
            List(a.satirlar) { s in
                HStack(spacing: 12) {
                    Image(systemName: s.tur == .gonder ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                        .font(.title2)
                        .foregroundStyle(s.hatali ? Color.red : s.bitti ? Color.green : Color.blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.ad).lineLimit(1).truncationMode(.middle)
                        Text(s.yazi).font(.caption).foregroundStyle(s.hatali ? Color.red : Color.secondary)
                    }
                    Spacer()
                    if !s.bitti { ProgressView(value: s.oran).frame(width: 70) }
                    if let u = Aktarim.telefondakiYer(s) {
                        Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityLabel("Aç")
                            .onTapGesture { acilan = u }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { if let u = Aktarim.telefondakiYer(s) { acilan = u } }
            }
            .listStyle(.plain)
            .sheet(item: Binding(get: { acilan.map(Acilan.init) }, set: { acilan = $0?.url })) { TelefondakiDosya(url: $0.url) }
            .navigationTitle("Aktarımlar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if a.satirlar.contains(where: { !$0.bitti }) { Button("Durdur", role: .destructive) { durdurSor = true } }
                }
                ToolbarItem(placement: .primaryAction) { Button("Temizle") { a.temizle() } }
                ToolbarItemGroup(placement: .bottomBar) {
                    let hatali = a.satirlar.filter(\.hatali).count
                    if hatali > 0 { Button("Yeniden dene (\(hatali))") { a.yenidenDene() } }
                    Spacer()
                    Button("Kapat") { kapat() }
                }
            }
            .confirmationDialog("Süren aktarımlar durdurulsun mu?", isPresented: $durdurSor, titleVisibility: .visible) {
                Button("Durdur", role: .destructive) { a.durdur() }
            }
        }
    }
}

func simge(_ ad: String) -> String {
    let u = (ad as NSString).pathExtension.lowercased()
    if Aktarim.fotoUzanti.contains(u) { return "photo" }
    if Aktarim.videoUzanti.contains(u) || ["avi", "mkv", "wmv"].contains(u) { return "film" }
    switch u {
    case "pdf": return "doc.richtext"
    case "xls", "xlsx", "csv": return "tablecells"
    case "doc", "docx", "txt", "rtf": return "doc.text"
    case "zip", "rar", "7z": return "doc.zipper"
    case "mp3", "m4a", "wav", "aac", "opus": return "music.note"
    case "dwg", "dxf": return "pencil.and.ruler"
    default: return "doc"
    }
}

/// Bilgisayarın verdiği küçük resimler (Windows Gezgini'ndeki gibi). Dosyanın kendisi inmez, birkaç KB gelir.
final class Onizlemeler {
    static let shared = Onizlemeler()
    private let onbellek: NSCache<NSString, UIImage> = { // iş parçacığı güvenli; bellek azalınca kendini boşaltır
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 64 << 20 // küçük resimler ~64 MB civarı (NSCache bunu kesin uygulamaz, bellek azalınca boşaltır)
        return c
    }()
    private let yok = NSCache<NSString, NSNumber>()

    private func anahtar(_ o: Oge, _ boyut: Int) -> String { "\(o.yol)|\(o.boyut ?? 0)|\(o.tarih ?? 0)|\(boyut)" }

    func hazir(_ o: Oge, _ boyut: Int) -> UIImage? { onbellek.object(forKey: anahtar(o, boyut) as NSString) }

    func koy(_ r: UIImage, _ o: Oge, _ boyut: Int) {
        onbellek.setObject(r, forKey: anahtar(o, boyut) as NSString, cost: Int(r.size.width * r.size.height * r.scale * r.scale) * 4)
    }

    /// Fotoğraf/video ve bilgisayar "önizleme yok" dememiş: dokununca büyük açılır (küçük resim gelmeden de)
    func resimli(_ o: Oge) -> Bool { Self.medya(o.ad) && yok.object(forKey: anahtar(o, 160) as NSString) == nil }

    /// Bilgisayar yalnız fotoğraf/videonun küçük resmini verir; diğerleri simgeyle görünür.
    static func medya(_ ad: String) -> Bool {
        let u = (ad as NSString).pathExtension.lowercased()
        return Aktarim.fotoUzanti.contains(u) || Aktarim.videoUzanti.contains(u) || ["bmp", "avi", "mkv", "wmv", "3gp"].contains(u)
    }

    func resim(_ o: Oge, _ boyut: Int) async -> UIImage? {
        guard Self.medya(o.ad) else { return nil }
        let k = anahtar(o, boyut)
        if let r = onbellek.object(forKey: k as NSString) { return r }
        guard yok.object(forKey: k as NSString) == nil else { return nil }
        do {
            guard let r = UIImage(data: try await Sunucu.shared.onizleme(o.yol, boyut: boyut)) else { throw SunucuHatasi.mesaj("") }
            if boyut <= 160 { koy(r, o, boyut) } // büyük önizleme (~8 MB) tutulmaz: çok fotoğrafa bakınca bellek dolmasın
            return r
        } catch SunucuHatasi.ulasilamadi {
            return nil // bağlantı yok: sonra yeniden sorulur
        } catch SunucuHatasi.pinGerekli {
            return nil // oturum düştü: PIN girilince yeniden sorulur
        } catch {
            yok.setObject(1, forKey: k as NSString) // önizlemesi yok: bir daha sorulmaz, simge kalır
            return nil
        }
    }
}

func videoMu(_ ad: String) -> Bool { Aktarim.videoUzanti.contains((ad as NSString).pathExtension.lowercased()) }

struct KucukResim: View {
    let oge: Oge
    @State private var resim: UIImage?

    var body: some View {
        ZStack {
            if let resim {
                Image(uiImage: resim).resizable().scaledToFill()
                if videoMu(oge.ad) {
                    Image(systemName: "play.circle.fill").font(.title3).foregroundStyle(.white).shadow(radius: 2)
                }
            } else {
                Image(systemName: simge(oge.ad)).font(.title2).foregroundStyle(.secondary)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: oge.id) { resim = await Onizlemeler.shared.resim(oge, 160) }
    }
}

/// Dokunulan fotoğraf/video büyük görünür; istenirse telefona alınır.
/// Fotoğraf önizlemesi: sağa/sola kaydırınca sonraki fotoğraf; altta görünenin "Telefona al"ı.
struct Onizleme: View {
    let ogeler: [Oge]
    let al: (Oge) -> Void
    @State private var suan: String
    @State private var hazirlanan: String? // paylaşmak için inen fotoğrafın kimliği
    @State private var paylasmaHatasi: String?
    @State private var paylasma: Task<Void, Never>?
    @Environment(\.dismiss) private var kapat

    init(ogeler: [Oge], ilk: Oge, al: @escaping (Oge) -> Void) {
        self.ogeler = ogeler
        self.al = al
        _suan = State(initialValue: ilk.id)
    }

    var oge: Oge? { ogeler.first { $0.id == suan } }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                TabView(selection: $suan) {
                    ForEach(ogeler) { o in OnizlemeResmi(oge: o, gorunen: o.id == suan).tag(o.id) }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                if let paylasmaHatasi { Text(paylasmaHatasi).font(.caption).foregroundStyle(.red) }
                else if let oge, videoMu(oge.ad) { Text("Videoyu izlemek için telefona alın").font(.caption).foregroundStyle(.secondary) }
                HStack(spacing: 12) {
                    if let oge, (oge.boyut ?? 0) <= Sunucu.bakmaSiniri { // telefona kaydetmeden WhatsApp'a, Mail'e…
                        Button { paylas(oge) } label: {
                            Label(hazirlanan == oge.id ? "İniyor…" : "Paylaş", systemImage: "square.and.arrow.up")
                                .font(.headline).frame(maxWidth: .infinity).padding(8)
                        }
                        .buttonStyle(.bordered)
                        .disabled(hazirlanan != nil)
                    }
                    Button { if let oge { al(oge) }; kapat() } label: {
                        Label("Telefona al", systemImage: "arrow.down").font(.headline).frame(maxWidth: .infinity).padding(8)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding()
            .navigationTitle(oge?.ad ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Kapat") { kapat() } } }
            .onChange(of: suan) { _ in paylasmaHatasi = nil }
            .onDisappear { paylasma?.cancel() } // kapatılınca paylaşım sayfası boşuna açılmasın
        }
    }

    /// Asıl fotoğraf geçici olarak iner (birebir doğrulanır), iOS paylaşım sayfası açılır.
    func paylas(_ o: Oge) {
        hazirlanan = o.id
        paylasmaHatasi = nil
        paylasma = Task { @MainActor in
            do {
                let url = try await Sunucu.shared.bakmaIcin(o)
                if !Task.isCancelled { paylasimSayfasi(url) }
            } catch { if !Task.isCancelled { paylasmaHatasi = error.localizedDescription } }
            hazirlanan = nil
        }
    }
}

/// iOS paylaşım sayfası, en üstteki ekranın üstünde (ShareLink dosyayı baştan ister; burada dokununca iner).
@MainActor func paylasimSayfasi(_ url: URL) {
    let pencere = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    guard var ust = pencere?.rootViewController else { return }
    while let p = ust.presentedViewController, !p.isBeingDismissed { ust = p }
    let sayfa = UIActivityViewController(activityItems: [url], applicationActivities: nil)
    sayfa.popoverPresentationController?.sourceView = ust.view
    ust.present(sayfa, animated: true)
}

struct OnizlemeResmi: View {
    let oge: Oge
    let gorunen: Bool
    @State private var resim: UIImage?
    @State private var yok = false

    init(oge: Oge, gorunen: Bool) {
        self.oge = oge
        self.gorunen = gorunen
        _resim = State(initialValue: Onizlemeler.shared.hazir(oge, 160)) // büyüğü gelene kadar küçüğü
    }

    var body: some View {
        Group {
            if let resim, videoMu(oge.ad) {
                Image(uiImage: resim).resizable().scaledToFit().overlay {
                    Image(systemName: "play.circle.fill").font(.system(size: 56)).foregroundStyle(.white).shadow(radius: 4)
                }
            } else if let resim {
                YakinlasanResim(resim: resim, gorunen: gorunen) // iki parmakla ya da çift dokunarak büyür
            } else if yok {
                Image(systemName: simge(oge.ad)).font(.system(size: 64)).foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: oge.id) {
            if let b = await Onizlemeler.shared.resim(oge, 1600) { resim = b } else { yok = resim == nil }
        }
    }
}

/// Telefonda kaydetmeden bakılabilen belgeler (Dosyalar'ın önizlemesiyle açılır).
func belgeMi(_ o: Oge) -> Bool {
    let u = (o.ad as NSString).pathExtension.lowercased()
    let sinir = OfisGorunum.onizlenmeyen.contains(u) ? 25 << 20 : Sunucu.bakmaSiniri // büyük zip boşuna inmesin: dokununca seçilir
    return (o.boyut ?? 0) <= sinir && ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "csv", "rtf",
        "pages", "numbers", "key", "htm", "html", "md", "json", "xml", "log", "dwg", "dxf", "zip", "rar", "7z"].contains(u)
}

/// "Sıfır KB" yerine "0 bayt": hep rakam.
func boyutYazi(_ b: Int64) -> String { boyutYazici.string(fromByteCount: b) }
private let boyutYazici: ByteCountFormatter = {
    let f = ByteCountFormatter()
    f.countStyle = .file
    f.allowsNonnumericFormatting = false
    return f
}()

/// PDF, Word, Excel…: geçici olarak iner (birebir doğrulanır), telefona kaydedilmeden açılır.
struct BelgeEkrani: View {
    let oge: Oge
    let al: () -> Void
    @State private var dosya: URL?
    @State private var hata: String?
    @Environment(\.dismiss) private var kapat

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Group {
                    if let dosya {
                        VStack(spacing: 4) {
                            Bakici(url: dosya)
                            Text(OfisGorunum.onizlenmeyen.contains(dosya.pathExtension.lowercased())
                                 ? "Önizlemesi yok. Paylaş ile gönderin." : "Yalnız bakılıyor, telefona kaydedilmedi")
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("belgeAcik")
                        }
                    } else if let hata {
                        Text(hata).foregroundStyle(.red).multilineTextAlignment(.center)
                    } else {
                        ProgressView(oge.boyut.map { "Açılıyor… \(boyutYazi($0))" } ?? "Açılıyor…") // mobil veride bekleme anlaşılsın
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack(spacing: 12) {
                    if let dosya { // teklifi müşteriye: telefona almadan doğrudan WhatsApp'a, Mail'e…
                        ShareLink(item: dosya) {
                            Label("Paylaş", systemImage: "square.and.arrow.up").font(.headline).frame(maxWidth: .infinity).padding(8)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button { al(); kapat() } label: {
                        Label("Telefona al", systemImage: "arrow.down").font(.headline).frame(maxWidth: .infinity).padding(8)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal)
            }
            .padding(.bottom)
            .navigationTitle(oge.ad)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Kapat") { kapat() } } }
            .task {
                do { dosya = try await Sunucu.shared.bakmaIcin(oge) } catch { hata = error.localizedDescription }
            }
        }
    }
}

struct Acilan: Identifiable { let url: URL; var id: String { url.path } }

/// Telefona alınmış dosya: bakılır, "Paylaş" ile WhatsApp'a, Mail'e… gönderilir.
struct TelefondakiDosya: View {
    let url: URL
    @Environment(\.dismiss) private var kapat

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Bakici(url: url).frame(maxWidth: .infinity, maxHeight: .infinity)
                ShareLink(item: url) {
                    Label("Paylaş", systemImage: "square.and.arrow.up").font(.headline).frame(maxWidth: .infinity).padding(8)
                }
                .buttonStyle(.borderedProminent)
                .padding(.horizontal)
            }
            .padding(.bottom)
            .navigationTitle(url.lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Kapat") { kapat() } } }
        }
    }
}

/// PDF Apple'ın PDF görüntüleyicisiyle; düz metin yazı olarak; web sayfası WebKit'le;
/// Word, Excel… Apple'ın tam ekran önizlemesiyle (gömülü önizleme Office belgesini boş gösteriyordu).
struct Bakici: View {
    let url: URL
    var body: some View {
        switch url.pathExtension.lowercased() {
        case "pdf": PDFGorunum(url: url)
        case "txt", "csv", "md", "json", "xml", "log": MetinGorunum(url: url)
        case "htm", "html": WebGorunum(url: url)
        default: OfisGorunum(url: url)
        }
    }
}

struct OfisGorunum: View {
    let url: URL
    @State private var acik: URL?
    static let onizlenmeyen: Set<String> = ["dwg", "dxf", "zip", "rar", "7z"] // Apple'ın önizlemesi boş sayfa açardı
    var body: some View {
        let ofis = !Self.onizlenmeyen.contains(url.pathExtension.lowercased()) // Word, Excel, fotoğraf, ses, video…
        VStack(spacing: 16) {
            Image(systemName: simge(url.lastPathComponent)).font(.system(size: 64)).foregroundStyle(.secondary)
            if ofis { Button("Belgeyi aç") { acik = url }.buttonStyle(.bordered) }
            else { Text(url.lastPathComponent).font(.headline).multilineTextAlignment(.center).padding(.horizontal) }
        }
        .onAppear { if ofis { acik = url } }
        .quickLookPreview($acik)
    }
}

struct MetinGorunum: View {
    let url: URL
    @State private var metin: (String, Bool)?
    var body: some View {
        ScrollView {
            if case let (m, kesik)? = metin {
                if kesik { Text("Dosya uzun, başı gösteriliyor").font(.caption).foregroundStyle(.secondary).padding(.top) }
                Text(m).font(.body).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
            } else {
                ProgressView().padding(.top, 40)
            }
        }
        .task { metin = Self.oku(url) } // her çizimde yeniden okunmasın
    }

    static let siniri = 256 << 10 // daha uzun tek yazı ekranı dondurur

    /// Kodlama: BOM'lu UTF-16 (Not Defteri "Unicode"), UTF-8, yoksa Windows'un Türkçe kodlaması.
    /// Uzun dosyanın başı gösterilir (kesik = true); UTF-8 harfin ortasından kesilmez.
    static func oku(_ url: URL) -> (String, Bool) {
        guard let h = try? FileHandle(forReadingFrom: url), var d = try? h.read(upToCount: siniri + 1) else { return ("", false) }
        try? h.close()
        let kesik = d.count > siniri
        if kesik { d = d.prefix(siniri) }
        if d.starts(with: [0xFF, 0xFE]) || d.starts(with: [0xFE, 0xFF]) {
            if d.count % 2 == 1 { d = d.dropLast() }
            // kesim iki parçalı harfin (emoji) ortasına geldiyse yarısı atılır
            return (String(data: d, encoding: .utf16) ?? String(data: d.dropLast(2), encoding: .utf16) ?? "", kesik)
        }
        for kirp in 0...3 where d.count >= kirp { // kesilen son harfin yarım baytları atılır
            if let m = String(data: d.dropLast(kirp), encoding: .utf8) { return (m, kesik) }
            if !kesik { break }
        }
        let tr = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsLatin5.rawValue)))
        return (String(data: d, encoding: tr) ?? String(decoding: d, as: UTF8.self), kesik)
    }
}

struct WebGorunum: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> WKWebView {
        let ayar = WKWebViewConfiguration()
        ayar.defaultWebpagePreferences.allowsContentJavaScript = false // bakmak için betik gerekmez
        let w = WKWebView(frame: .zero, configuration: ayar)
        w.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        return w
    }
    func updateUIView(_ w: WKWebView, context: Context) {}
}

struct PDFGorunum: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true // sayfa ekrana sığar, iki parmakla büyür
        v.document = PDFDocument(url: url)
        return v
    }
    func updateUIView(_ v: PDFView, context: Context) {}
}

/// Önizlemedeki fotoğraf: iki parmakla büyür (5 kata kadar), çift dokununca yakınlaşır / eski hâline döner.
struct YakinlasanResim: UIViewRepresentable {
    let resim: UIImage
    var gorunen = true
    func makeUIView(context: Context) -> ResimKaydirma { ResimKaydirma() }
    func updateUIView(_ v: ResimKaydirma, context: Context) {
        v.resim.image = resim
        v.accessibilityIdentifier = gorunen ? "buyukResim" : nil // kaydırmadaki komşu sayfalar karışmasın
    }
}

final class ResimKaydirma: UIScrollView, UIScrollViewDelegate {
    let resim = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 5
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        resim.contentMode = .scaleAspectFit
        addSubview(resim)
        let cift = UITapGestureRecognizer(target: self, action: #selector(ciftDokunma(_:)))
        cift.numberOfTapsRequired = 2
        addGestureRecognizer(cift)
        isAccessibilityElement = true
        accessibilityLabel = "Fotoğraf"
        accessibilityValue = "1.0"
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        if zoomScale == 1 { // büyütülmemişken resim ekrana sığar
            resim.frame = CGRect(origin: .zero, size: bounds.size)
            contentSize = bounds.size
        }
    }

    func viewForZooming(in _: UIScrollView) -> UIView? { resim }
    func scrollViewDidZoom(_: UIScrollView) { accessibilityValue = String(format: "%.1f", zoomScale) }

    @objc private func ciftDokunma(_ g: UITapGestureRecognizer) {
        if zoomScale > 1 { return setZoomScale(1, animated: true) }
        let p = g.location(in: resim), en = bounds.width / 2.5, boy = bounds.height / 2.5
        zoom(to: CGRect(x: p.x - en / 2, y: p.y - boy / 2, width: en, height: boy), animated: true)
    }
}

/// Fotoğraflar seçici. Kimlikler alınır; dosyalar sonra Fotoğraflar'dan aslıyla (yeniden kodlanmadan) çekilir.
struct FotoSecici: UIViewControllerRepresentable {
    let bitti: ([String]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var c = PHPickerConfiguration(photoLibrary: .shared())
        c.selectionLimit = 0
        c.preferredAssetRepresentationMode = .current
        let p = PHPickerViewController(configuration: c)
        p.delegate = context.coordinator
        return p
    }

    func updateUIViewController(_ p: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Koordinator { Koordinator(bitti) }

    final class Koordinator: NSObject, PHPickerViewControllerDelegate {
        let bitti: ([String]) -> Void
        init(_ b: @escaping ([String]) -> Void) { bitti = b }
        func picker(_ p: PHPickerViewController, didFinishPicking sonuclar: [PHPickerResult]) {
            p.dismiss(animated: true)
            bitti(sonuclar.compactMap(\.assetIdentifier))
        }
    }
}
