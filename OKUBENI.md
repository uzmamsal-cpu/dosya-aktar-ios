# Dosya Aktar

Yoldayken iPhone'dan bilgisayardaki dosyalara bakma, telefona alma ve telefondan bilgisayara gönderme.
Tailscale üzerinden çalışır; mobil veride de olur (bilgisayar açıkken).

## Kurulum (bilgisayar)
1. `kur.ps1` dosyasına sağ tık → PowerShell ile çalıştır. Yönetici izni sorulunca "Evet".
2. Masaüstündeki **Dosya Aktar PIN** → 4–8 rakamlı PIN belirleyin.

## Telefon (iPhone)
1. Tailscale açık olsun.
2. `DosyaAktar.ipa` → Signulous'a yükle → kur (yeni sürüm eskisinin üstüne kurulur, geçmiş kalır).
3. İlk açılışta PIN'i girin (90 gün hatırlar).

- **Telefona al:** seç → Telefona al. Fotoğraf/video Fotoğraflar'a, diğerleri Dosyalar › Dosya Aktar'a.
- **Bakmak:** fotoğraf/videoya dokun → büyük açılır; iki parmakla ya da çift dokunarak büyüt, sağa/sola kaydırınca sonraki.
  PDF, Word, Excel'e dokun → telefona kaydetmeden açılır.
- **Sırala:** klasörde sağ üstteki üç nokta → Ada göre / En yeni üstte.
- **Son dosyalar:** ilk ekranın başında. Masaüstü, Belgeler, İndirilenler'de son 7 günde kaydedilen belge, resim, çizim (en çok 100). Programlarım ve kod klasörleri girmez.
- **Ara:** listeyi aşağı çekince üstte arama kutusu. Klasörde ve alt klasörlerinde adla arar ("olcu" yazınca "Ölçü" de bulunur). Sonuçta dosyaya basılı tut → Klasörünü aç.
- **Yeni çekilenler:** Telefondan gönder → Yeni çekilenler: son gönderimden beri çekilen fotoğraf/videolar tek seferde gider (ilk sefer bugün çekilenler).
- **Başa sabitle:** klasörde üç nokta → Başa sabitle (ya da ilk ekranda klasöre basılı tut). Sabitlenenler ilk ekranda görünür.
- **Telefondan gönder:** klasöre gir → Telefondan gönder (ilk ekranda: Masaüstü › Telefondan).
  Aynı adda dosya varsa üstüne yazmaz, "ad (1)" olur. Düzenlenmiş fotoğrafın yalnız düzenlenmiş hâli gider.
- **Bilgisayardan telefona:** dosyaya sağ tık → Gönder → Telefon (Dosya Aktar). Telefonda uygulama açılınca kendiliğinden iner.
- **Bakarken paylaş:** PDF, Word, DWG, zip, fotoğraf… dokununca açılır, altta Paylaş → telefona almadan WhatsApp'a, Mail'e gönderilir.
- Tek dosya gelince alttaki çubuk "teklif.pdf geldi" der; dokununca dosya açılır (sağdaki ok bütün liste). Birkaç dosya gelince "3 dosya geldi" der.
- Bilgisayara bağlanamazsa hangisinin kapalı olduğunu söyler: "Telefonda Tailscale kapalı", "Bilgisayar kapalı ya da uykuda" ya da "Bilgisayardaki Dosya Aktar kapalı".
- **Alınanı paylaş:** Aktarımlar'da Dosyalar'a inen satıra dokun → bak, Paylaş ile WhatsApp'a, Mail'e gönder.
- **Başka uygulamadan:** WhatsApp, Mail… → Paylaş → Dosya Aktar → bilgisayarda Masaüstü › Telefondan.
- Her dosya SHA-256 ile birebir karşılaştırılır; tutmayan kaydedilmez, yeniden gönderilir.
- Bağlantı koparsa ya da uygulama kapanırsa aktarım kaldığı yerden sürer.
- Sırada dosya varken ekran kendiliğinden kapanmaz (kilitli telefonda iOS aktarımı yavaşlatır).
- Klasörde okunamayan (izin yok, yol çok uzun) bir şey varsa telefon kaç öğe alınamadığını söyler.
- 200 dosyadan ya da 1 GB'tan büyük klasör inmeden önce telefon "412 dosya, 3,2 GB indirilsin mi?" diye sorar.
- Durdur'dan sonra Yeniden dene, yarım inen dosyayı kaldığı yerden sürdürür.
- Aktarım sürerken bilgisayar (pildeyken de) uykuya geçmez.
- Altta hız ve kalan süre yazar; uygulama kapalıyken bitince bildirim gelir. Telefon ısınırsa aktarım yavaşlatılır.

## Güvenlik
- Program yalnız bu bilgisayarın içinden (127.0.0.1) dinler; dışarıya tek kapı Tailscale.
- Tailscale isteği yapan hesabı söyler; program yalnız bu bilgisayarın sahibinin hesabını kabul eder
  (Tailscale'de paylaşılan biri ya da başka hesap giremez). Ayrıca PIN şart; 5 yanlışta 15 dk kilit.
- Silme, yeniden adlandırma yok. Gizli/sistem dosyaları ve programın kendi `veri` klasörü görünmez.
- Telefonda bekleyen dosyalar ve geçmiş iCloud yedeğine girmez.
- Başlangıç klasörüne ve Programlarım klasörüne telefondan dosya, hiçbir yere kısayol (.lnk, .url) konamaz. PIN değişince bütün telefon oturumları düşer.
- Program çökerse kendisi birkaç saniyede yeniden açılır (`veri\hata.log`'a yazar).

Deneme: `python -m unittest test_aktar` · iPhone: GitHub Actions (sanal iPhone'da aynı aktar.py'ye karşı)
