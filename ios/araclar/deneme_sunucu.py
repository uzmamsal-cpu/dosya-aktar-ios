"""Bulutta (Mac) iPhone denemesi için aynı aktar.py: HTTPS, PIN 2468, kimlik kapısı açık (tailscale serve yok).
Kullanım: python3 deneme_sunucu.py <sertifika.pem> <anahtar.pem>"""
import os
import ssl
import struct
import subprocess
import sys
import tempfile
import zlib

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
import aktar  # noqa: E402

KLASOR = "/tmp/dosya-aktar-deneme"


def ornek(n):  # iPhone testindeki AktarimTestleri.ornek ile aynı formül
    return bytes((i * 31 + (i >> 8)) & 0xFF for i in range(n))


os.makedirs(os.path.join(KLASOR, "Klasör", "alt"), exist_ok=True)
os.makedirs(os.path.join(KLASOR, "Klasör", "kilitli"), exist_ok=True)
os.chmod(os.path.join(KLASOR, "Klasör", "kilitli"), 0)  # okunamayan alt klasör: indirmede "alınamadı" sayılır
with open(os.path.join(KLASOR, "rastgele.bin"), "wb") as f:
    f.write(ornek(5_000_123))
os.utime(os.path.join(KLASOR, "rastgele.bin"), (1_700_000_000, 1_700_000_000))
with open(os.path.join(KLASOR, "Klasör", "alt", "ş.txt"), "w", encoding="utf-8") as f:
    f.write("şçğüöı")
with open(os.path.join(KLASOR, "Klasör", "b+c&d.txt"), "w", encoding="utf-8") as f:
    f.write("artı ve")


def png(en, boy):  # renkli deneme resmi
    ham = b"".join(b"\x00" + bytes(v for x in range(en) for v in (x * 255 // en, y * 255 // boy, 160)) for y in range(boy))
    def parca(tur, veri):
        return struct.pack(">I", len(veri)) + tur + veri + struct.pack(">I", zlib.crc32(tur + veri))
    return (b"\x89PNG\r\n\x1a\n" + parca(b"IHDR", struct.pack(">IIBBBBB", en, boy, 8, 2, 0, 0, 0))
            + parca(b"IDAT", zlib.compress(ham)) + parca(b"IEND", b""))


with open(os.path.join(KLASOR, "resim.png"), "wb") as f:
    f.write(png(400, 300))


def pdf():  # tek sayfalık deneme belgesi (önizlemeyle açılması denenir)
    nes = [b"<< /Type /Catalog /Pages 2 0 R >>", b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
           b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 200] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
           None, b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"]
    akis = b"BT /F1 24 Tf 40 100 Td (Dosya Aktar) Tj ET"
    nes[3] = b"<< /Length %d >>\nstream\n" % len(akis) + akis + b"\nendstream"
    cikti, yerler = b"%PDF-1.4\n", []
    for i, n in enumerate(nes, 1):
        yerler.append(len(cikti))
        cikti += b"%d 0 obj\n" % i + n + b"\nendobj\n"
    xref = len(cikti)
    cikti += b"xref\n0 %d\n0000000000 65535 f \n" % (len(nes) + 1) + b"".join(b"%010d 00000 n \n" % y for y in yerler)
    return cikti + b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(nes) + 1, xref)


with open(os.path.join(KLASOR, "belge.pdf"), "wb") as f:
    f.write(pdf())
with open(os.path.join(KLASOR, "gelen.txt"), "w", encoding="utf-8") as f:
    f.write("bilgisayardan telefona")
aktar.telefona_ekle([os.path.join(KLASOR, "gelen.txt")])  # sağ tık → Gönder → Telefon denemesi
def docx(metin):  # en küçük Word belgesi (önizlemeyle açılması denenir)
    import zipfile
    yol = os.path.join(KLASOR, "teklif.docx")
    with zipfile.ZipFile(yol, "w") as z:
        z.writestr("[Content_Types].xml", '<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>')
        z.writestr("_rels/.rels", '<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>')
        z.writestr("word/document.xml", '<?xml version="1.0" encoding="UTF-8"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>' + metin + '</w:t></w:r></w:p></w:body></w:document>')


docx("Teklif: 2 adet çamaşır makinesi")
with open(os.path.join(KLASOR, "not.txt"), "w", encoding="utf-8") as f:
    f.write("Dosya Aktar deneme notu\nŞantiye ölçüleri: 4,20 x 3,15 m\n")


def mac_onizleme(yol, boyut):
    """Windows Gezgini'nin küçük resmi yerine Mac'in kendi araçları (yalnız fotoğraf/video, Windows'taki gibi)."""
    if os.path.splitext(yol)[1].lower() not in (".jpg", ".jpeg", ".png", ".heic", ".heif", ".gif", ".tif", ".tiff",
                                                 ".mov", ".mp4", ".m4v"):
        return None
    with tempfile.TemporaryDirectory() as d:
        kaynak = yol
        if yol.lower().endswith((".mov", ".mp4", ".m4v")):
            subprocess.run(["qlmanage", "-t", "-s", str(boyut), "-o", d, yol], capture_output=True, timeout=60)
            kareler = [os.path.join(d, a) for a in os.listdir(d)]
            if not kareler:
                return None
            kaynak = kareler[0]
        cikti = os.path.join(d, "k.jpg")
        subprocess.run(["sips", "-Z", str(boyut), "-s", "format", "jpeg", kaynak, "--out", cikti],
                       capture_output=True, timeout=60)
        if not os.path.exists(cikti):
            return None
        with open(cikti, "rb") as f:
            return f.read()


aktar.onizleme = mac_onizleme

aktar.Isleyici._kimlik_tamam = lambda self: True
depo = aktar.Depo("/tmp/dosya-aktar-veri/ayar.json")
depo.pin_koy("2468")
sunucu = aktar.Sunucu(("127.0.0.1", 8797), depo, sahip=lambda: "deneme")
baglam = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
baglam.load_cert_chain(sys.argv[1], sys.argv[2])
sunucu.socket = baglam.wrap_socket(sunucu.socket, server_side=True)
print("deneme sunucusu hazır", flush=True)
sunucu.serve_forever()
