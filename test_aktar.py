"""Kapı (kimlik + PIN), yol denetimi ve aktarma denemeleri.  python -m unittest test_aktar"""
import hashlib
import http.client
import json
import os
import shutil
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
import unittest
import zlib
from unittest import mock
from urllib.parse import quote, urlencode

import aktar

SAHIP = "ben@ornek.com"


class Temel(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.kok = os.path.join(self.tmp.name, "kök")
        # geçici klasör AppData\Local altında: denemede oraya yazılabilsin, öteki yasaklar kalsın
        yasak = [y for y in aktar.YAZMA_YASAK if not aktar._icinde(os.path.realpath(self.tmp.name), os.path.realpath(y))]
        p = mock.patch.object(aktar, "YAZMA_YASAK", yasak)
        p.start()
        self.addCleanup(p.stop)
        v = mock.patch.object(aktar, "VERI", os.path.join(self.tmp.name, "veri"))  # hata.log gerçek veri klasörüne yazılmasın
        v.start()
        self.addCleanup(v.stop)
        os.makedirs(os.path.join(self.kok, "alt klasör"))
        with open(os.path.join(self.kok, "ş.txt"), "w", encoding="utf-8") as f:
            f.write("merhaba")
        with open(os.path.join(self.kok, "alt klasör", "b.txt"), "w") as f:
            f.write("bbb")
        gizli = os.path.join(self.kok, "gizli.txt")
        open(gizli, "w").close()
        subprocess.run(["attrib", "+h", gizli], check=True)
        self.depo = aktar.Depo(os.path.join(self.tmp.name, "veri", "ayar.json"))
        self.depo.pin_koy("123456")
        self.sunucu = aktar.Sunucu(("127.0.0.1", 0), self.depo, sahip=lambda: SAHIP)
        threading.Thread(target=self.sunucu.serve_forever, daemon=True).start()

    def tearDown(self):
        self.sunucu.shutdown()
        self.sunucu.server_close()
        self.tmp.cleanup()

    def istek(self, yontem, yol, govde=None, kimlik=SAHIP, cerez=None, aktar_basligi=True, basliklar=None):
        b = dict(basliklar or {})
        if kimlik:
            b["Tailscale-User-Login"] = kimlik
        if aktar_basligi:
            b["X-Aktar"] = "1"
        if cerez:
            b["Cookie"] = "oturum=" + cerez
        if isinstance(govde, dict):
            govde = json.dumps(govde).encode()
        c = http.client.HTTPConnection("127.0.0.1", self.sunucu.server_address[1], timeout=10)
        c.request(yontem, yol, body=govde, headers=b)
        r = c.getresponse()
        return r.status, dict(r.getheaders()), r.read()

    def giris(self, pin="123456"):
        kod, b, _ = self.istek("POST", "/api/giris", {"pin": pin})
        self.assertEqual(kod, 200)
        return b["Set-Cookie"].split(";")[0].split("=", 1)[1]

    def yukle(self, c, ad, veri, klasor=None, sha=None, uc="/api/yukle", yontem="PUT", basliklar=None, **sorgu):
        q = urlencode({"klasor": klasor or self.kok, "ad": ad, **{k: str(v) for k, v in sorgu.items()}})
        b = {"X-SHA256": sha or hashlib.sha256(veri).hexdigest(), **(basliklar or {})}
        kod, _, govde = self.istek(yontem, f"{uc}?{q}", veri if yontem == "PUT" else None, cerez=c, basliklar=b)
        try:
            return kod, json.loads(govde)
        except ValueError:
            return kod, govde.decode()


class Kapi(Temel):
    def test_kimliksiz_istek_reddedilir(self):
        self.assertEqual(self.istek("GET", "/", kimlik=None)[0], 403)
        self.assertEqual(self.istek("GET", "/api/liste", kimlik=None)[0], 403)

    def test_baska_hesap_reddedilir(self):
        self.assertEqual(self.istek("GET", "/", kimlik="kuzen@ornek.com")[0], 403)
        self.assertEqual(self.istek("POST", "/api/giris", {"pin": "123456"}, kimlik="kuzen@ornek.com")[0], 403)

    def test_tailscale_kapaliysa_kimse_giremez(self):
        def kapali():
            raise OSError("tailscale yok")
        self.sunucu._sahip_fn = kapali
        self.assertEqual(self.istek("GET", "/")[0], 403)

    def test_web_sayfasi_yok_api_pin_ister(self):
        self.assertEqual(self.istek("GET", "/")[0], 404)  # eski web sürümü kaldırıldı
        self.assertEqual(self.istek("POST", "/api/zip", {"yollar": [self.kok]})[0], 401)
        self.assertEqual(self.istek("GET", "/api/liste")[0], 401)

    def test_veri_klasoru_telefona_kapali(self):
        c = self.giris()
        for uc in ("liste?yol=", "indir?yol=", "onizleme?yol=", "agac?yol="):
            hedef = aktar.VERI if uc in ("liste?yol=", "agac?yol=") else os.path.join(aktar.VERI, "ayar.json")
            self.assertEqual(self.istek("GET", "/api/" + uc + quote(hedef), cerez=c)[0], 403, uc)
        self.assertEqual(self.yukle(c, "x.txt", b"x", klasor=aktar.VERI)[0], 403)

    def test_calisabilecek_yere_dosya_konamaz(self):
        c = self.giris()
        with mock.patch.object(aktar, "YAZMA_YASAK", aktar.YAZMA_YASAK + [os.path.join(self.kok, "alt klasör")]):
            self.assertEqual(self.yukle(c, "x.bat", b"x", klasor=os.path.join(self.kok, "alt klasör"))[0], 403)
        self.assertFalse(os.path.exists(os.path.join(self.kok, "alt klasör", "x.bat")))
        self.assertEqual(self.yukle(c, "zz_deneme.py", b"x", klasor=aktar.KLASOR)[0], 403)  # programın kendisi
        self.assertFalse(os.path.exists(os.path.join(aktar.KLASOR, "zz_deneme.py")))
        if os.environ.get("APPDATA"):
            self.assertEqual(self.yukle(c, "a.pth", b"x", klasor=os.environ["APPDATA"])[0], 403)
        for ad in ("oyun.lnk", "OYUN.URL", "oyun.lnk. ", "oyun" + "a" * 191 + ".lnk" + " " * 8 + "z",
                   "oyun" + "a" * 191 + ".lnk." + " " * 12 + "z"):  # PC Kumanda masaüstü kısayollarını açar
            self.assertEqual(self.yukle(c, ad, b"x")[0], 403, ad)
        self.assertEqual(len([d for d in os.listdir(self.kok) if d.lower().startswith("oyun")]), 0)

    def test_baska_ad_ile_gelen_istek_reddedilir(self):
        kod, _, _ = self.istek("GET", "/api/liste", basliklar={"Host": "kotu-site.com"})
        self.assertEqual(kod, 403)  # DNS yeniden bağlama

    def test_aktar_basligi_olmadan_api_kapali(self):
        c = self.giris()
        self.assertEqual(self.istek("GET", "/api/liste", cerez=c, aktar_basligi=False)[0], 400)
        self.assertEqual(self.istek("POST", "/api/giris", {"pin": "123456"}, aktar_basligi=False)[0], 400)

    def test_sahte_oturum_gecmez(self):
        self.assertEqual(self.istek("GET", "/api/liste", cerez="uydurma")[0], 401)

    def test_dogru_pin_cerezi_guvenli(self):
        kod, b, _ = self.istek("POST", "/api/giris", {"pin": "123456"})
        self.assertEqual(kod, 200)
        for parca in ("HttpOnly", "Secure", "SameSite=Strict"):
            self.assertIn(parca, b["Set-Cookie"])

    def test_bes_yanlis_pinden_sonra_kilit(self):
        for _ in range(aktar.DENEME_HAKKI):
            self.assertEqual(self.istek("POST", "/api/giris", {"pin": "000000"})[0], 403)
        self.assertEqual(self.istek("POST", "/api/giris", {"pin": "123456"})[0], 429)

    def test_pin_degisince_oturumlar_duser(self):
        c = self.giris()
        self.assertEqual(self.istek("GET", "/api/liste", cerez=c)[0], 200)
        aktar.Depo(self.depo.yol).pin_koy("654321")  # PIN penceresi ayrı süreçte yazar
        self.assertEqual(self.istek("GET", "/api/liste", cerez=c)[0], 401)
        self.giris("654321")

    def test_dosya_dogrudan_acilamaz(self):
        # adres çubuğundan açılan indirme (başlıksız) sayfa olarak gösterilmez
        c = self.giris()
        yol = quote(os.path.join(self.kok, "ş.txt"))
        self.assertEqual(self.istek("GET", "/api/indir?yol=" + yol, cerez=c, aktar_basligi=False)[0], 400)


class Yollar(Temel):
    def test_gecersiz_yollar(self):
        c = self.giris()
        for yol in ("göreli\\yol", "\\\\sunucu\\paylasim", "//sunucu/p", "C:\\a\x00b"):
            self.assertIn(self.istek("GET", "/api/liste?yol=" + quote(yol), cerez=c)[0], (400, 403), yol)

    def test_ad_temizle(self):
        self.assertEqual(aktar.ad_temizle("..\\..\\Windows\\x.exe"), "x.exe")
        self.assertEqual(aktar.ad_temizle("../a.txt"), "a.txt")
        self.assertEqual(aktar.ad_temizle('a:b?"c.txt'), "a_b__c.txt")
        self.assertEqual(aktar.ad_temizle("CON.txt"), "_CON.txt")
        self.assertEqual(aktar.ad_temizle("nokta..."), "nokta")
        self.assertEqual(aktar.ad_temizle("a ."), "a")
        self.assertEqual(aktar.ad_temizle(" .gizli"), ".gizli")
        self.assertEqual(aktar.ad_temizle("foto" + aktar.PARCA), "foto" + aktar.PARCA + "_")
        nfd = unicodedata.normalize("NFD", "Teklif şöğüİ.pdf")
        self.assertEqual(aktar.ad_temizle(nfd), unicodedata.normalize("NFC", "Teklif şöğüİ.pdf"))
        for kotu in ("", "..", ".", "a/", None):
            self.assertIsNone(aktar.ad_temizle(kotu), kotu)


class Aktarma(Temel):
    def test_yerler_ve_liste(self):
        c = self.giris()
        v = json.loads(self.istek("GET", "/api/liste", cerez=c)[2])
        self.assertTrue(any(o["ad"].endswith("sürücüsü") for o in v["ogeler"]))
        v = json.loads(self.istek("GET", "/api/liste?yol=" + quote(self.kok), cerez=c)[2])
        adlar = {o["ad"] for o in v["ogeler"]}
        self.assertEqual(adlar, {"ş.txt", "alt klasör"})  # gizli dosya görünmez
        self.assertEqual(v["ust"], self.tmp.name)

    def test_indir(self):
        c = self.giris()
        kod, b, govde = self.istek("GET", "/api/indir?yol=" + quote(os.path.join(self.kok, "ş.txt")), cerez=c)
        self.assertEqual((kod, govde), (200, b"merhaba"))
        self.assertIn("filename*=UTF-8''%C5%9F.txt", b["Content-Disposition"])
        if os.name == "nt":  # bir kısmı kilitli dosya: cevapsız kapanmaz, 403 döner
            import msvcrt
            yol = os.path.join(self.kok, "kilitli.bin")
            with open(yol, "wb") as f:
                f.write(b"x" * 100)
            with open(yol, "r+b") as f:
                msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 50)
                try:
                    self.assertEqual(self.istek("GET", "/api/indir?yol=" + quote(yol), cerez=c)[0], 403)
                finally:
                    f.seek(0)
                    msvcrt.locking(f.fileno(), msvcrt.LK_UNLCK, 50)

    def test_ozetsiz_yukleme_kabul_edilmez(self):
        c = self.giris()
        self.assertEqual(self.yukle(c, "a.txt", b"x", sha="yok")[0], 400)
        self.assertFalse(os.path.exists(os.path.join(self.kok, "a.txt")))

    def test_yukle_ustune_yazmaz_klasor_disina_cikamaz(self):
        c = self.giris()
        kod, v = self.yukle(c, "ş.txt", b"yeni")
        self.assertEqual((kod, v["ad"]), (200, "ş (1).txt"))
        with open(os.path.join(self.kok, "ş.txt"), "rb") as f:
            self.assertEqual(f.read(), b"merhaba")
        kod, v = self.yukle(c, "..\\..\\kaçak.txt", b"x")
        self.assertEqual(v["ad"], "kaçak.txt")
        self.assertTrue(os.path.exists(os.path.join(self.kok, "kaçak.txt")))
        self.assertFalse(os.path.exists(os.path.join(self.tmp.name, "kaçak.txt")))
        self.assertFalse([a for a in os.listdir(self.kok) if a.endswith(aktar.PARCA)])

    def test_indir_ozet_ve_kaldigi_yerden(self):
        c = self.giris()
        yol = "/api/indir?yol=" + quote(os.path.join(self.kok, "ş.txt"))
        kod, b, govde = self.istek("GET", yol, cerez=c)
        self.assertEqual(b["X-SHA256"], hashlib.sha256(b"merhaba").hexdigest())
        self.assertEqual(b["Accept-Ranges"], "bytes")
        kod, b2, govde = self.istek("GET", yol, cerez=c, basliklar={"Range": "bytes=3-", "If-Range": b["ETag"]})
        self.assertEqual((kod, govde, b2["Content-Range"]), (206, b"haba", "bytes 3-6/7"))
        kod, _, govde = self.istek("GET", yol, cerez=c, basliklar={"Range": "bytes=3-", "If-Range": '"eski"'})
        self.assertEqual((kod, govde), (200, b"merhaba"))  # dosya değiştiyse baştan
        self.assertEqual(self.istek("GET", yol, cerez=c, basliklar={"Range": "bytes=5-2"})[0], 416)
        kod, _, govde = self.istek("GET", yol, cerez=c, basliklar={"Range": "bytes=0-0"})
        self.assertEqual((kod, govde), (206, b"m"))

    def test_nfd_adla_gelen_ikinci_kopya_olmaz(self):
        c, veri = self.giris(), b"teklif"
        ad = "Teklif şöğüİ.pdf"
        k1, v1 = self.yukle(c, unicodedata.normalize("NFC", ad), veri)
        k2, v2 = self.yukle(c, unicodedata.normalize("NFD", ad), veri)
        self.assertEqual((k1, k2, v2["ad"], v2["zatenVar"]), (200, 200, v1["ad"], True))
        self.assertEqual([a for a in os.listdir(self.kok) if a.startswith("Teklif")], [v1["ad"]])

    @unittest.skipUnless(os.name == "nt", "Windows izinleri")
    def test_agac_okunamayani_sayar(self):
        c, k, kul = self.giris(), os.path.join(self.kok, "kilitli"), os.environ["USERNAME"]
        os.mkdir(k)
        open(os.path.join(k, "gizlenen.txt"), "w").close()
        subprocess.run(["icacls", k, "/deny", f"{kul}:(RD)"], capture_output=True, check=True)
        try:
            v = json.loads(self.istek("GET", "/api/agac?yol=" + quote(self.kok), cerez=c)[2])
        finally:
            subprocess.run(["icacls", k, "/remove:d", kul], capture_output=True)
        self.assertEqual(v["atlanan"], 1)
        self.assertIn("kök/ş.txt", [d["goreli"] for d in v["dosyalar"]])

    @unittest.skipUnless(os.name == "nt", "Windows bağlantı noktası")
    def test_agac_kisayol_ve_bozuk_ad_sayilir_gizli_sayilmaz(self):
        c, hedef = self.giris(), os.path.join(self.tmp.name, "baska")
        os.makedirs(hedef, exist_ok=True)
        open(os.path.join(hedef, "x.txt"), "w").close()
        for ad in ("gorunur bag", "gizli bag"):
            subprocess.run(["cmd", "/c", "mklink", "/J", os.path.join(self.kok, ad), hedef], capture_output=True, check=True)
        aktar_gizle = __import__("ctypes").windll.kernel32.SetFileAttributesW
        aktar_gizle(os.path.join(self.kok, "gizli bag"), 0x2 | 0x4 | 0x10)  # gizli + sistem (+ klasör)
        open(os.path.join(self.kok, "bozuk\udc80.txt"), "w").close()
        v = json.loads(self.istek("GET", "/api/agac?yol=" + quote(self.kok), cerez=c)[2])
        self.assertEqual(v["atlanan"], 2)  # görünür bağ + bozuk ad
        self.assertNotIn("x.txt", " ".join(d["goreli"] for d in v["dosyalar"]))

    @unittest.skipUnless(os.name == "nt", "Windows paylaşımsız açma")
    def test_kilitli_ayni_adli_dosya_varken_ad_1_olur(self):
        import ctypes
        c, yol, veri = self.giris(), os.path.join(self.kok, "teklif.xlsx"), os.urandom(5000)
        with open(yol, "wb") as f:
            f.write(os.urandom(5000))
        k32 = ctypes.windll.kernel32
        k32.CreateFileW.restype = ctypes.c_void_p
        tut = k32.CreateFileW(yol, 0x80000000, 0, None, 3, 0, None)  # okuma, paylaşım yok (Excel açmış gibi)
        self.assertNotEqual(tut, ctypes.c_void_p(-1).value)
        try:
            kod, v = self.yukle(c, "teklif.xlsx", b"", sha=hashlib.sha256(veri).hexdigest(), uc="/api/yukle/durum",
                                yontem="GET", parca="8" * 32, toplam=len(veri))
            self.assertEqual((kod, v["konum"]), (200, 0))
            kod, v = self.yukle(c, "teklif.xlsx", veri, parca="8" * 32, konum=0, toplam=len(veri))
            self.assertEqual((kod, v["ad"]), (200, "teklif (1).xlsx"))
        finally:
            k32.CloseHandle(ctypes.c_void_p(tut))
        self.assertFalse([a for a in os.listdir(self.kok) if a.endswith(aktar.PARCA)])

    def test_yazilan_yarim_dosyayi_durum_silmez(self):
        yarim = os.path.join(self.kok, "9" * 32 + aktar.PARCA)
        with open(yarim, "wb") as f:
            f.write(b"x" * 1000)
        with aktar._suren_kilidi:
            aktar._suren.add(yarim)  # şu an gönderiliyor
        try:
            with mock.patch.object(aktar.os.path, "exists", return_value=False):  # "yok" gördükten hemen sonra yazıldı
                aktar.yazma_dene(self.kok, "9" * 32)
        finally:
            aktar._suren.discard(yarim)
        self.assertEqual(os.path.getsize(yarim), 1000)

    def test_veri_klasoru_listede_ve_agacta_yok(self):
        c, veri = self.giris(), os.path.join(self.kok, "veri")
        os.makedirs(veri)
        open(os.path.join(veri, "ayar.json"), "w").close()
        with mock.patch.object(aktar, "VERI", veri):
            agac = json.loads(self.istek("GET", "/api/agac?yol=" + quote(self.kok), cerez=c)[2])
            liste = json.loads(self.istek("GET", "/api/liste?yol=" + quote(self.kok), cerez=c)[2])
        self.assertNotIn("ayar.json", " ".join(d["goreli"] for d in agac["dosyalar"]))
        self.assertEqual(agac["atlanan"], 0)
        self.assertNotIn("veri", [o["ad"] for o in liste["ogeler"]])

    def test_ev_klasorundeki_ayar_dosyalarina_konamaz(self):
        c = self.giris()
        os.makedirs(os.path.join(self.kok, ".ssh"))
        with mock.patch.object(aktar, "ev_klasoru", return_value=os.path.realpath(self.kok)):
            self.assertEqual(self.yukle(c, ".bashrc", b"kotu")[0], 403)
            self.assertEqual(self.yukle(c, "authorized_keys", b"kotu", klasor=os.path.join(self.kok, ".ssh"))[0], 403)
            self.assertEqual(self.yukle(c, "iyi.txt", b"iyi", klasor=os.path.join(self.kok, "alt klasör"))[0], 200)
            self.assertEqual(self.yukle(c, "normal.txt", b"iyi")[0], 200)

    def test_bozuk_ayar_kalici_kilit_olmaz(self):
        for bozuk in (b"", b'{"pin": "ab', b"\0" * 200, b"[]"):
            with open(self.depo.yol, "wb") as f:
                f.write(bozuk)
            self.assertEqual(self.istek("POST", "/api/giris", {"pin": "123456"})[0], 409, bozuk[:10])  # PIN belirlenmemiş
            self.assertTrue(os.path.exists(self.depo.yol + ".bozuk"))
            aktar.Depo(self.depo.yol).pin_koy("5678")  # PIN penceresi
            self.giris("5678")
        self.assertIn("ayar.json bozuk", open(os.path.join(aktar.VERI, "hata.log"), encoding="utf-8").read())

    def test_ayar_iki_surecte_yazilinca_bozulmaz(self):
        kod = ("import sys; sys.path.insert(0, sys.argv[1]); import aktar\n"
               "for i in range(40): aktar.Depo(sys.argv[2]).pin_koy(str(1000 + i))")
        alt = subprocess.Popen([sys.executable, "-c", kod, os.path.dirname(aktar.__file__), self.depo.yol],
                               stderr=subprocess.PIPE, text=True)
        hatalar = []
        while alt.poll() is None:
            try:
                aktar.Depo(self.depo.yol).oturum_ac()
            except Exception as e:
                hatalar.append(repr(e))
        self.assertEqual((alt.returncode, hatalar), (0, []), alt.stderr.read()[-600:])
        with open(self.depo.yol, encoding="utf-8") as f:
            self.assertIn("pin", json.load(f))
        self.assertFalse([a for a in os.listdir(os.path.dirname(self.depo.yol)) if a.endswith(".tmp")])

    def test_hata_kaydi_buyuyunce_dondurulur(self):
        os.makedirs(aktar.VERI, exist_ok=True)
        with open(os.path.join(aktar.VERI, "hata.log"), "wb") as f:
            f.write(b"x" * ((1 << 20) + 10))
        aktar._hata_yaz("yeni")
        self.assertLess(os.path.getsize(os.path.join(aktar.VERI, "hata.log")), 1024)
        self.assertTrue(os.path.exists(os.path.join(aktar.VERI, "hata.eski.log")))

    def test_tarih_yazilamasa_da_dosya_kaydedilir(self):
        c, veri = self.giris(), b"eski taranmis"
        with mock.patch.object(aktar.os, "utime", side_effect=OSError(22, "tarih yok")):
            kod, v = self.yukle(c, "tarama.jpg", veri, parca="a" * 32, konum=0, toplam=len(veri),
                                basliklar={"X-Tarih": "100000000"})
        self.assertEqual(kod, 200, v)
        self.assertTrue(os.path.exists(os.path.join(self.kok, v["ad"])))
        self.assertFalse([a for a in os.listdir(self.kok) if a.endswith(aktar.PARCA)])
        self.assertFalse(os.path.exists(os.path.join(aktar.VERI, "hata.log")))

    def test_fat32_surucu_buyuk_dosyayi_bastan_reddeder(self):
        c, sha = self.giris(), "b" * 64
        durum = lambda n: self.yukle(c, "video.mov", b"", sha=sha, uc="/api/yukle/durum", yontem="GET",
                                     parca="c" * 32, toplam=n)
        with mock.patch.object(aktar, "bos_yer", return_value=1 << 50):
            with mock.patch.object(aktar, "surucu_turu", return_value="FAT32"):
                kod, v = durum(5 << 30)
                self.assertEqual(kod, 413, v)
                self.assertEqual(durum((4 << 30) - 1)[0], 200)
            with mock.patch.object(aktar, "surucu_turu", return_value="NTFS"):
                self.assertEqual(durum(5 << 30)[0], 200)
        self.assertIn(aktar.surucu_turu(self.kok).upper(), ("NTFS", "REFS", "FAT32", "EXFAT"))

    def test_bilgisayardan_telefona_gonder(self):
        c = self.giris()
        dosya, klasor = os.path.join(self.kok, "ş.txt"), os.path.join(self.kok, "alt klasör")
        ortam = {**os.environ, "AKTAR_VERI": aktar.VERI}  # sağ tık → Gönder → Telefon ayrı süreçtir
        subprocess.run([sys.executable, aktar.__file__, "--telefona", dosya, klasor, dosya,
                        os.path.join(self.kok, "yok.txt")], env=ortam, check=True, timeout=30)
        self.assertEqual(self.istek("GET", "/api/bekleyen")[0], 401)  # PIN'siz görünmez
        kod, _, v = self.istek("GET", "/api/bekleyen", cerez=c)
        self.assertEqual(kod, 200)
        v = json.loads(v)
        self.assertEqual([(o["ad"], o["klasor"]) for o in v["ogeler"]], [("ş.txt", False), ("alt klasör", True)])
        self.assertEqual(v["ogeler"][0]["boyut"], len("merhaba"))
        kod, _, _ = self.istek("DELETE", "/api/bekleyen?yol=" + quote(v["ogeler"][0]["yol"]), cerez=c)
        self.assertEqual(kod, 200)
        self.assertEqual([o["ad"] for o in json.loads(self.istek("GET", "/api/bekleyen", cerez=c)[2])["ogeler"]], ["alt klasör"])
        aktar.telefona_ekle([dosya])  # bilgisayarda silinen düşer, yenisi eklenir
        self.assertEqual(len(aktar.telefona_oku()), 2)
        # ağ sürücüsü ve programın veri klasörü telefona gidemez: eklenmez, sayısı döner (pencereyle söylenir)
        self.assertEqual(aktar.telefona_ekle([r"\\sunucu\paylasim\a.pdf", os.path.join(aktar.VERI, "ayar.json")]), 2)
        self.assertEqual(len(aktar.telefona_oku()), 2)
        # iki ayrı süreç aynı anda eklerken biri ötekinin eklediğini ezmez
        for i in range(6):
            open(os.path.join(self.kok, f"e{i}.txt"), "w").close()
        ss = [subprocess.Popen([sys.executable, aktar.__file__, "--telefona", os.path.join(self.kok, f"e{i}.txt")], env=ortam)
              for i in range(6)]
        for p in ss:
            self.assertEqual(p.wait(timeout=60), 0)
        self.assertEqual(len(aktar.telefona_oku()), 8)

    def test_parca_uzantili_ad_korunur(self):
        c = self.giris()
        k1, v1 = self.yukle(c, "foto" + aktar.PARCA, b"bir")
        k2, _ = self.yukle(c, "baska.txt", b"iki")
        self.assertEqual((k1, k2), (200, 200))
        self.assertTrue(os.path.exists(os.path.join(self.kok, v1["ad"])))
        liste = json.loads(self.istek("GET", "/api/liste?yol=" + quote(self.kok), cerez=c)[2])
        self.assertIn(v1["ad"], [o["ad"] for o in liste["ogeler"]])

    def test_agir_yuk_birebir(self):
        # 32 telefon işi aynı anda: 3 dilimde gönder (yarısı aynı adla), sonra indir ve kaldığı yerden indir
        c, hatalar = self.giris(), []

        def is_(i):
            try:
                veri, parca = os.urandom(2 << 20), f"{i:032x}"
                ad, n, sha = ("ayni.bin" if i % 2 else f"tek{i}.bin"), len(veri), hashlib.sha256(veri).hexdigest()
                for bas, son in ((0, n // 3), (n // 3, 2 * n // 3), (2 * n // 3, n)):
                    kod, v = self.yukle(c, ad, veri[bas:son], sha=sha, parca=parca, konum=bas, toplam=n)
                    assert kod == 200, (kod, v)
                yol = "/api/indir?yol=" + quote(os.path.join(self.kok, v["ad"]))
                kod, b, govde = self.istek("GET", yol, cerez=c)
                assert govde == veri and b["X-SHA256"] == sha, "indirme farklı"
                kod, _, govde = self.istek("GET", yol, cerez=c, basliklar={"Range": "bytes=1000-"})
                assert (kod, govde) == (206, veri[1000:]), "aralık farklı"
            except Exception as e:
                hatalar.append(repr(e))
        isler = [threading.Thread(target=is_, args=(i,)) for i in range(32)]
        [t.start() for t in isler]
        [t.join() for t in isler]
        self.assertEqual(hatalar, [])
        self.assertFalse([a for a in os.listdir(self.kok) if a.endswith(aktar.PARCA)])
        self.assertEqual(len([a for a in os.listdir(self.kok) if a.startswith("ayni")]), 16)

    def test_indirirken_kisalan_dosya_tamam_sayilmaz(self):
        c, yol = self.giris(), os.path.join(self.kok, "kisalan.bin")
        with open(yol, "wb") as f:
            f.write(os.urandom(40 << 20))
        h = http.client.HTTPConnection("127.0.0.1", self.sunucu.server_address[1], timeout=10)
        h.request("GET", "/api/indir?yol=" + quote(yol), headers={"Tailscale-User-Login": SAHIP, "X-Aktar": "1",
                                                                  "Cookie": "oturum=" + c})
        r = h.getresponse()
        r.read(1 << 20)
        with open(yol, "r+b") as f:
            f.truncate(2 << 20)
        with self.assertRaises(http.client.IncompleteRead):
            r.read()
        h.close()

    @unittest.skipUnless(os.name == "nt", "Windows")
    def test_uyanik_otuz_saniyede_bir(self):
        import ctypes
        aktar._son_uyanik[0] = 0.0
        with mock.patch.object(ctypes.windll.kernel32, "SetThreadExecutionState") as w:
            aktar.uyanik()
            aktar.uyanik()
        w.assert_called_once_with(1)

    def test_aktarim_surerken_bilgisayar_uyumaz(self):
        c = self.giris()
        with mock.patch.object(aktar, "uyanik") as u:
            self.yukle(c, "u.bin", b"x" * 1000)
            self.istek("GET", "/api/indir?yol=" + quote(os.path.join(self.kok, "ş.txt")), cerez=c)
        self.assertGreaterEqual(u.call_count, 2)

    def test_gezinirken_bilgisayar_uyumaz(self):
        c = self.giris()
        with mock.patch.object(aktar, "uyanik") as u:
            self.istek("GET", "/api/liste", cerez=c)
            self.assertEqual(u.call_count, 1)
            self.istek("GET", "/api/liste")  # PIN'siz istek bilgisayarı uyanık tutmaz
            self.assertEqual(u.call_count, 1)

    def test_agac(self):
        c = self.giris()
        v = json.loads(self.istek("GET", "/api/agac?yol=" + quote(self.kok), cerez=c)[2])
        self.assertEqual(sorted(d["goreli"] for d in v["dosyalar"]), ["kök/alt klasör/b.txt", "kök/ş.txt"])
        self.assertEqual(v["atlanan"], 0)

    def test_yukle_ozet_tarih_ve_tekrar(self):
        c = self.giris()
        veri = os.urandom(300_000)
        sha = hashlib.sha256(veri).hexdigest()
        yol = f"/api/yukle?klasor={quote(self.kok)}&ad=foto.heic"
        kod, _, govde = self.istek("PUT", yol, veri, cerez=c, basliklar={"X-SHA256": "0" * 64})
        self.assertEqual(kod, 422)  # bozuk gelen kaydedilmez
        self.assertFalse(os.path.exists(os.path.join(self.kok, "foto.heic")))
        for _ in range(2):  # ikinci gönderim (yeniden deneme) ikinci kopya yapmaz
            kod, _, govde = self.istek("PUT", yol, veri, cerez=c, basliklar={"X-SHA256": sha, "X-Tarih": "1600000000.5"})
            self.assertEqual((kod, json.loads(govde)["ad"], json.loads(govde)["sha256"]), (200, "foto.heic", sha))
        self.assertTrue(json.loads(govde)["zatenVar"])
        self.assertFalse(os.path.exists(os.path.join(self.kok, "foto (1).heic")))
        with open(os.path.join(self.kok, "foto.heic"), "rb") as f:
            self.assertEqual(f.read(), veri)
        self.assertAlmostEqual(os.path.getmtime(os.path.join(self.kok, "foto.heic")), 1600000000.5, places=3)

    def test_parca_parca_yukleme(self):
        c = self.giris()
        s = __import__("socket").create_connection(self.sunucu.server_address)
        s.sendall((f"PUT /api/yukle?klasor={quote(self.kok)}&ad=p.bin HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                   f"Tailscale-User-Login: {SAHIP}\r\nX-Aktar: 1\r\nCookie: oturum={c}\r\n"
                   f"X-SHA256: {hashlib.sha256(b'merhaba').hexdigest()}\r\n"
                   "Transfer-Encoding: chunked\r\n\r\n5\r\nmerha\r\n2\r\nba\r\n0\r\n\r\n").encode())
        yanit = b""
        while chunk := s.recv(4096):
            yanit += chunk
        s.close()
        self.assertIn(b"200", yanit.split(b"\r\n")[0])
        with open(os.path.join(self.kok, "p.bin"), "rb") as f:
            self.assertEqual(f.read(), b"merhaba")

    def test_yarim_yukleme_iz_birakmaz(self):
        c = self.giris()
        s = __import__("socket").create_connection(self.sunucu.server_address)
        s.sendall((f"PUT /api/yukle?klasor={quote(self.kok)}&ad=yarim.bin HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                   f"Tailscale-User-Login: {SAHIP}\r\nX-Aktar: 1\r\nCookie: oturum={c}\r\nX-SHA256: {'0' * 64}\r\n"
                   "Content-Length: 1000000\r\n\r\n").encode() + b"az veri")
        s.close()
        for _ in range(50):
            if not [a for a in os.listdir(self.kok) if a.endswith(aktar.PARCA) or a == "yarim.bin"]:
                break
            threading.Event().wait(0.1)
        self.assertEqual([a for a in os.listdir(self.kok) if a.endswith(aktar.PARCA) or a == "yarim.bin"], [])


def png(en, boy):
    """Küçük renkli PNG (önizleme denemesi için)."""
    ham = b"".join(b"\x00" + bytes(v for x in range(en) for v in (x * 4 % 256, y * 5 % 256, 120)) for y in range(boy))
    def parca(tur, veri):
        return struct.pack(">I", len(veri)) + tur + veri + struct.pack(">I", zlib.crc32(tur + veri))
    return (b"\x89PNG\r\n\x1a\n" + parca(b"IHDR", struct.pack(">IIBBBBB", en, boy, 8, 2, 0, 0, 0))
            + parca(b"IDAT", zlib.compress(ham)) + parca(b"IEND", b""))


class Surdurme(Temel):
    """Kopan yükleme kaldığı yerden sürer; yer yoksa, ad uzunsa açık cevap verir."""

    def yarim_gonder(self, c, ad, veri, kac, parca):
        s = socket.create_connection(self.sunucu.server_address)
        q = urlencode({"klasor": self.kok, "ad": ad, "parca": parca, "konum": 0, "toplam": len(veri)})
        s.sendall((f"PUT /api/yukle?{q} HTTP/1.1\r\nHost: 127.0.0.1\r\nTailscale-User-Login: {SAHIP}\r\nX-Aktar: 1\r\n"
                   f"Cookie: oturum={c}\r\nX-SHA256: {hashlib.sha256(veri).hexdigest()}\r\n"
                   f"Content-Length: {len(veri)}\r\n\r\n").encode() + veri[:kac])
        s.shutdown(socket.SHUT_WR)  # bağlantı koptu (gönderilen kısım ulaşsın; sert kapatma onu da düşürebilir)
        s.close()

    def durum(self, c, ad, veri, parca, sha=None):
        return self.yukle(c, ad, b"", sha=sha or hashlib.sha256(veri).hexdigest(), uc="/api/yukle/durum",
                          yontem="GET", parca=parca, toplam=len(veri))

    def bekle_konum(self, c, ad, veri, parca, istenen):
        for _ in range(100):
            kod, v = self.durum(c, ad, veri, parca)
            if kod == 200 and v["konum"] == istenen:
                return
            threading.Event().wait(0.05)
        self.fail(f"konum {istenen} olmadı: {v}")

    def test_kopan_yukleme_kaldigi_yerden_surer(self):
        c, veri, parca = self.giris(), os.urandom(700_000), "a" * 32
        self.yarim_gonder(c, "video.mov", veri, 300_000, parca)
        self.bekle_konum(c, "video.mov", veri, parca, 300_000)  # yazılan kısım kaldı
        self.assertFalse(os.path.exists(os.path.join(self.kok, "video.mov")))
        kod, v = self.yukle(c, "video.mov", veri[300_000:], sha=hashlib.sha256(veri).hexdigest(),
                            parca=parca, konum=300_000, toplam=len(veri), basliklar={"X-Tarih": "1600000000"})
        self.assertEqual((kod, v["ad"], v["konum"]), (200, "video.mov", len(veri)))
        with open(os.path.join(self.kok, "video.mov"), "rb") as f:
            self.assertEqual(f.read(), veri)
        self.assertAlmostEqual(os.path.getmtime(os.path.join(self.kok, "video.mov")), 1600000000, places=3)
        self.assertFalse([a for a in os.listdir(self.kok) if a.endswith(aktar.PARCA)])
        # cevap yolda kaybolsa: telefon yeniden sorar, dosyanın tamamlandığını öğrenir
        kod, v = self.durum(c, "video.mov", veri, "b" * 32)
        self.assertEqual((kod, v["konum"], v["ad"], v["zatenVar"]), (200, len(veri), "video.mov", True))

    def test_konum_tutmazsa_409_ve_dogru_konum(self):
        c = self.giris()
        kod, v = self.yukle(c, "a.bin", b"12345", parca="c" * 32, konum=3, toplam=8)
        self.assertEqual((kod, v["konum"]), (409, 0))

    def test_surdurulen_bozuksa_kaydedilmez_parca_silinir(self):
        c, veri, parca = self.giris(), os.urandom(200_000), "d" * 32
        self.yarim_gonder(c, "b.bin", veri, 100_000, parca)
        self.bekle_konum(c, "b.bin", veri, parca, 100_000)
        bozuk = bytes([veri[100_000] ^ 1]) + veri[100_001:]
        kod, _ = self.yukle(c, "b.bin", bozuk, sha=hashlib.sha256(veri).hexdigest(),
                            parca=parca, konum=100_000, toplam=len(veri))
        self.assertEqual(kod, 422)
        self.assertFalse(os.path.exists(os.path.join(self.kok, "b.bin")))
        self.bekle_konum(c, "b.bin", veri, parca, 0)  # baştan gönderilecek

    def test_parcasiz_kopan_yukleme_silinir(self):
        c, veri = self.giris(), os.urandom(200_000)
        s = socket.create_connection(self.sunucu.server_address)
        s.sendall((f"PUT /api/yukle?klasor={quote(self.kok)}&ad=e.bin HTTP/1.1\r\nHost: 127.0.0.1\r\n"
                   f"Tailscale-User-Login: {SAHIP}\r\nX-Aktar: 1\r\nCookie: oturum={c}\r\n"
                   f"X-SHA256: {hashlib.sha256(veri).hexdigest()}\r\nContent-Length: {len(veri)}\r\n\r\n").encode()
                  + veri[:1000])
        s.close()
        for _ in range(50):
            if not [a for a in os.listdir(self.kok) if a.endswith(aktar.PARCA)]:
                break
            threading.Event().wait(0.1)
        self.assertEqual([a for a in os.listdir(self.kok) if a.endswith(aktar.PARCA)], [])

    def test_yer_yoksa_acik_cevap(self):
        c = self.giris()
        with mock.patch.object(aktar, "bos_yer", lambda k: 10):
            kod, v = self.yukle(c, "buyuk.bin", b"x" * 100, parca="e" * 32, konum=0, toplam=100)
            self.assertEqual((kod, v), (507, aktar.YER_YOK))
            kod, v = self.durum(c, "buyuk.bin", b"x" * 100, "e" * 32)
            self.assertEqual((kod, v), (507, aktar.YER_YOK))
        self.assertFalse(os.path.exists(os.path.join(self.kok, "buyuk.bin")))

    def test_disk_hatasi_acik_cevap(self):
        hata = OSError(28, "No space left on device")
        self.assertEqual((aktar.dosya_hatasi(hata).kod, aktar.dosya_hatasi(hata).mesaj), (507, aktar.YER_YOK))
        self.assertEqual(aktar.dosya_hatasi(PermissionError(13, "x")).kod, 403)

    def test_cok_uzun_adin_uzantisi_kalir(self):
        for ad in ("a" * 234 + ".jpg", "b" * 203 + ".heic"):
            temiz = aktar.ad_temizle(ad)
            self.assertLessEqual(len(temiz), 200)
            self.assertEqual(os.path.splitext(temiz)[1], os.path.splitext(ad)[1])

    def test_buyuk_govdede_hata_cevabi_telefona_ulasir(self):
        c = self.giris()
        for _ in range(3):
            kod, v = self.yukle(c, "b.bin", b"x" * (8 << 20), klasor=os.path.join(self.kok, "yok"))
            self.assertEqual((kod, v), (404, "Klasör bulunamadı"))

    @unittest.skipUnless(os.name == "nt", "Windows izinleri")
    def test_yazilamayan_klasor_bastan_soylenir(self):
        c, k, kul = self.giris(), os.path.join(self.kok, "kilitli"), os.environ["USERNAME"]
        os.mkdir(k)
        subprocess.run(["icacls", k, "/deny", f"{kul}:(WD,AD)"], capture_output=True, check=True)
        try:
            kod, v = self.yukle(c, "a.bin", b"x" * 1000, klasor=k, uc="/api/yukle/durum", yontem="GET",
                                parca="f" * 32, toplam=1000)
            self.assertEqual((kod, v), (403, "Bu klasöre yazılamıyor"))
            kod, v = self.yukle(c, "a.bin", b"x" * (4 << 20), klasor=k, parca="f" * 32, konum=0, toplam=4 << 20)
            self.assertEqual((kod, v), (403, "Bu klasöre yazılamıyor"))
        finally:
            subprocess.run(["icacls", k, "/remove:d", kul], capture_output=True)

    def test_yarim_dosya_gezginde_gizli(self):
        if os.name != "nt":
            self.skipTest("Windows")
        c, veri, parca = self.giris(), os.urandom(300_000), "9" * 32
        self.yarim_gonder(c, "g.bin", veri, 100_000, parca)
        self.bekle_konum(c, "g.bin", veri, parca, 100_000)
        self.assertTrue(os.stat(os.path.join(self.kok, parca + aktar.PARCA)).st_file_attributes & stat.FILE_ATTRIBUTE_HIDDEN)
        kod, v = self.yukle(c, "g.bin", veri[100_000:], sha=hashlib.sha256(veri).hexdigest(),
                            parca=parca, konum=100_000, toplam=len(veri))
        self.assertEqual(kod, 200)
        self.assertFalse(os.stat(os.path.join(self.kok, "g.bin")).st_file_attributes & stat.FILE_ATTRIBUTE_HIDDEN)

    def test_uzun_ad_uzantisi_korunarak_kisalir(self):
        klasor = "C:\\" + "k" * 150
        ad = aktar.ad_sigdir(klasor, "u" * 190 + ".HEIC")
        self.assertTrue(ad.endswith(".HEIC"))
        self.assertLessEqual(len(klasor) + 1 + len(ad) + 6, 259)
        self.assertEqual(aktar.ad_sigdir(klasor, "kisa.jpg"), "kisa.jpg")
        with self.assertRaises(aktar.Hata):
            aktar.ad_sigdir("C:\\" + "k" * 230, "a.jpg")

    def test_bozuk_tarih_yok_sayilir(self):
        c = self.giris()
        for t in ("nan", "1e30", "abc"):
            kod, v = self.yukle(c, f"t{t}.bin", b"tarih", basliklar={"X-Tarih": t})
            self.assertEqual(kod, 200, t)

    def test_tam_gelen_yarim_dosyayi_durum_tamamlar(self):
        # bütün baytlar ulaşmış, cevap kaybolmuş: telefon sorunca bilgisayar dosyayı kendisi yerine koyar
        c, veri, parca = self.giris(), os.urandom(150_000), "7" * 32
        with open(os.path.join(self.kok, parca + aktar.PARCA), "wb") as f:
            f.write(veri)
        q = urlencode({"klasor": self.kok, "ad": "tam.bin", "parca": parca, "toplam": len(veri)})
        kod, _, govde = self.istek("GET", "/api/yukle/durum?" + q, cerez=c,
                                   basliklar={"X-SHA256": hashlib.sha256(veri).hexdigest(), "X-Tarih": "1600000000"})
        v = json.loads(govde)
        self.assertEqual((kod, v["ad"], v["sha256"], v["zatenVar"], v["konum"]),
                         (200, "tam.bin", hashlib.sha256(veri).hexdigest(), False, len(veri)))
        with open(os.path.join(self.kok, "tam.bin"), "rb") as f:
            self.assertEqual(f.read(), veri)
        self.assertAlmostEqual(os.path.getmtime(os.path.join(self.kok, "tam.bin")), 1600000000, places=3)
        self.assertFalse([a for a in os.listdir(self.kok) if a.endswith(aktar.PARCA)])
        # özeti tutmayan tam boy parça: silinir, baştan gönderilir
        with open(os.path.join(self.kok, "8" * 32 + aktar.PARCA), "wb") as f:
            f.write(b"y" * 1000)
        kod, v = self.durum(c, "bozuk.bin", b"x" * 1000, "8" * 32)
        self.assertEqual((kod, v), (200, {"konum": 0}))
        self.assertFalse([a for a in os.listdir(self.kok) if a.endswith(aktar.PARCA)])
        self.assertFalse(os.path.exists(os.path.join(self.kok, "bozuk.bin")))

    def test_tam_parca_ayni_anda_sorulunca_tek_dosya(self):
        # cevabı kaybolmuş tam yükleme: telefonun birkaç sorusu ve boş son dilimi aynı anda gelir
        c, veri, parca = self.giris(), os.urandom(3_000_000), "5" * 32
        with open(os.path.join(self.kok, parca + aktar.PARCA), "wb") as f:
            f.write(veri)
        sha, sonuclar = hashlib.sha256(veri).hexdigest(), []
        isler = [threading.Thread(target=lambda: sonuclar.append(self.durum(c, "yaris.bin", veri, parca))) for _ in range(4)]
        isler.append(threading.Thread(target=lambda: sonuclar.append(self.yukle(
            c, "yaris.bin", b"", sha=sha, parca=parca, konum=len(veri), toplam=len(veri)))))
        [t.start() for t in isler]
        [t.join() for t in isler]
        self.assertTrue(all(k in (200, 409) for k, _ in sonuclar), sonuclar)
        self.assertEqual(sorted(a for a in os.listdir(self.kok) if a.startswith("yaris")), ["yaris.bin"])
        self.assertFalse([a for a in os.listdir(self.kok) if a.endswith(aktar.PARCA)])
        with open(os.path.join(self.kok, "yaris.bin"), "rb") as f:
            self.assertEqual(f.read(), veri)
        self.assertEqual(self.durum(c, "yaris.bin", veri, parca)[1]["ad"], "yaris.bin")  # sonra sorulsa da aynı dosya

    def test_buyuk_kalan_yarim_dosya_silinir(self):
        # telefondaki dosya küçülmüşse bilgisayardaki daha uzun yarım dosya silinir, gönderim baştan başlar
        c, veri, parca = self.giris(), os.urandom(5), "7" * 32
        yarim = os.path.join(self.kok, parca + aktar.PARCA)
        with open(yarim, "wb") as f:
            f.write(os.urandom(10))
        kod, v = self.durum(c, "kucuk.bin", veri, parca)
        self.assertEqual((kod, v["konum"]), (200, 0))
        self.assertFalse(os.path.exists(yarim))
        kod, v = self.yukle(c, "kucuk.bin", veri, sha=hashlib.sha256(veri).hexdigest(), parca=parca, konum=0, toplam=5)
        self.assertEqual(kod, 200, v)

    def test_vazgecilen_yarim_dosya_silinir(self):
        c, veri, parca = self.giris(), os.urandom(200_000), "6" * 32
        self.yarim_gonder(c, "v.bin", veri, 50_000, parca)
        self.bekle_konum(c, "v.bin", veri, parca, 50_000)
        sil = lambda p: self.istek("DELETE", "/api/yukle?" + urlencode({"klasor": self.kok, "parca": p}), cerez=c)[0]
        yarim = os.path.join(os.path.realpath(self.kok), parca + aktar.PARCA)
        with aktar._suren_kilidi:
            aktar._suren.add(yarim)
        try:
            self.assertEqual(sil(parca), 409)  # şu an yazılıyor
        finally:
            aktar._suren.discard(yarim)
        self.assertEqual(sil(parca), 200)
        self.assertFalse(os.path.exists(yarim))
        self.assertEqual(sil("../ş.txt"), 400)
        self.assertEqual(sil("x" * 32), 400)
        self.assertTrue(os.path.exists(os.path.join(self.kok, "ş.txt")))
        self.assertEqual(self.istek("DELETE", "/api/yukle?" + urlencode({"klasor": self.kok, "parca": parca}))[0], 401)

    def test_varsayilan_klasor_ilk_gonderimde_olusur(self):
        c, hedef = self.giris(), os.path.join(self.tmp.name, "Masaüstü", "Telefondan")
        with mock.patch.object(aktar, "varsayilan_klasor", lambda: hedef):
            self.assertEqual(json.loads(self.istek("GET", "/api/liste", cerez=c)[2])["varsayilan"], hedef)
            kod, v = self.yukle(c, "ilk.jpg", b"jpg", klasor=hedef)
        self.assertEqual(kod, 200)
        self.assertTrue(os.path.isfile(os.path.join(hedef, "ilk.jpg")))
        self.assertEqual(self.yukle(c, "x.jpg", b"x", klasor=os.path.join(self.tmp.name, "yok"))[0], 404)


class Liste(Temel):
    def test_adla_arama(self):
        for goreli in ("Teklif ÖLÇÜ 2026.pdf", "alt klasör/İş planı.docx", "alt klasör/ölçüler", "node_modules/olcu.txt"):
            y = os.path.join(self.kok, *goreli.split("/"))
            if goreli.endswith("ölçüler"):
                os.makedirs(y)
            else:
                os.makedirs(os.path.dirname(y), exist_ok=True)
                open(y, "w").close()
        g = os.path.join(self.kok, "olcu gizli.txt")
        open(g, "w").close()
        subprocess.run(["attrib", "+h", g], check=True)
        ad = lambda sorgu: sorted(o["ad"] for o in aktar.ara([self.kok], sorgu)[0])
        self.assertEqual(ad("olcu"), ["Teklif ÖLÇÜ 2026.pdf", "ölçüler"])  # Türkçe harf, büyük/küçük farkı yok
        self.assertEqual(ad("is plani"), ["İş planı.docx"])
        self.assertEqual(ad("teklif 2026"), ["Teklif ÖLÇÜ 2026.pdf"])  # bütün kelimeler
        self.assertEqual(ad("yok"), [])
        self.assertTrue(aktar.ara([self.kok], "olcu", sure=-1)[1])
        self.assertEqual([len(x) if isinstance(x, list) else x for x in aktar.ara([self.kok], "olcu", en_cok=1)], [1, True])  # fazlası var
        c = self.giris()
        self.assertEqual(self.istek("GET", "/api/ara?q=olcu")[0], 401)
        self.assertEqual(self.istek("GET", "/api/ara?q=o", cerez=c)[0], 400)
        kod, _, govde = self.istek("GET", "/api/ara?q=olcu&yol=" + quote(self.kok), cerez=c)
        self.assertEqual((kod, len(json.loads(govde)["ogeler"])), (200, 2))
        self.assertEqual(self.istek("GET", "/api/ara?q=ayar&yol=" + quote(aktar.VERI), cerez=c)[0], 403)
        with mock.patch.object(aktar, "ev_yerleri", lambda: [{"ad": "K", "yol": self.kok, "klasor": True}]):
            kod, _, govde = self.istek("GET", "/api/ara?q=" + quote("iş"), cerez=c)
        self.assertEqual([o["ad"] for o in json.loads(govde)["ogeler"]], ["İş planı.docx"])

    def test_son_dosyalar(self):
        def yaz(goreli, gun_once=0, veri=b"x"):
            y = os.path.join(self.kok, *goreli.split("/"))
            os.makedirs(os.path.dirname(y), exist_ok=True)
            with open(y, "wb") as f:
                f.write(veri)
            t = time.time() - gun_once * 86400
            os.utime(y, (t, t))
            return y
        for y in ("ş.txt", "alt klasör/b.txt"):  # kurulumdaki dosyalar listeye girmesin
            os.utime(os.path.join(self.kok, y), (0, 0))
        yaz("teklif.pdf", 1)
        yaz("alt klasör/derin/ölçü.dwg", 0.5, b"dwg!")
        yaz("eski.pdf", 10)  # 7 günden eski
        yaz("kod.py")  # belge değil
        yaz("~$teklif.docx")  # Word'ün açıkken bıraktığı kilit dosyası
        yaz("proje/.git/HEAD")
        yaz("proje/resim.png")  # kod projesi (git klasörü olan yer) atlanır
        yaz("node_modules/a.png")
        yaz("mod/Proje.csproj")
        yaz("mod/Textures/doku.png")  # Visual Studio projesi de kod projesi
        yaz("Programlarım/p/rapor.pdf")
        g = yaz("gizli.pdf")
        subprocess.run(["attrib", "+h", g], check=True)
        yaz("package.json")  # kökte proje işareti: kök yine taranır (İndirilenler'e düşen dosya hepsini gizlemesin)
        # yeni yazılan dosyaların oluşma tarihi bugün: süzgeç değişme tarihiyle denenir
        with mock.patch.object(aktar, "_son_zaman", lambda st: st.st_mtime):
            ogeler, kesik = aktar.son_dosyalar([self.kok])
            self.assertEqual([o["ad"] for o in ogeler], ["ölçü.dwg", "teklif.pdf"])  # yeniden eskiye
            self.assertEqual((ogeler[0]["boyut"], kesik), (4, False))
            self.assertEqual(len(aktar.son_dosyalar([self.kok], en_cok=1)[0]), 1)
            self.assertTrue(aktar.son_dosyalar([self.kok], sure=-1)[1])  # süre dolunca kesik
            c = self.giris()
            self.assertEqual(self.istek("GET", "/api/son")[0], 401)
            with mock.patch.object(aktar, "son_kokleri", lambda: [self.kok]):
                kod, _, govde = self.istek("GET", "/api/son", cerez=c)
            d = json.loads(govde)
            self.assertEqual((kod, d["ad"], [o["ad"] for o in d["ogeler"]]), (200, "Son dosyalar", ["ölçü.dwg", "teklif.pdf"]))
        # eski tarihli dosya bugün buraya kopyalandı: oluşma tarihi yeni, listede bugünle görünür
        ogeler = {o["ad"]: o for o in aktar.son_dosyalar([self.kok])[0]}
        self.assertIn("eski.pdf", ogeler)
        self.assertGreater(ogeler["eski.pdf"]["tarih"], time.time() - 120)

    def test_bozuk_unicode_adli_dosya_listeyi_bozmaz(self):
        c = self.giris()
        try:
            open(os.path.join(self.kok, "bozuk\udc80.txt"), "w").close()
        except (OSError, UnicodeError):
            self.skipTest("bu dosya sistemi böyle ad kabul etmiyor")
        kod, _, govde = self.istek("GET", "/api/liste?yol=" + quote(self.kok), cerez=c)
        self.assertEqual(kod, 200)
        self.assertEqual({o["ad"] for o in json.loads(govde)["ogeler"]}, {"ş.txt", "alt klasör"})
        kod, _, govde = self.istek("GET", "/api/agac?yol=" + quote(self.kok), cerez=c)
        self.assertEqual(kod, 200)

    def test_onizleme(self):
        c = self.giris()
        with open(os.path.join(self.kok, "resim.png"), "wb") as f:
            f.write(png(64, 48))
        kod, b, govde = self.istek("GET", "/api/onizleme?boyut=160&yol=" + quote(os.path.join(self.kok, "resim.png")), cerez=c)
        self.assertEqual((kod, b["Content-Type"], govde[:2]), (200, "image/jpeg", b"\xff\xd8"))
        self.assertLess(len(govde), 50_000)
        kod, _, _ = self.istek("GET", "/api/onizleme?yol=" + quote(os.path.join(self.kok, "ş.txt")), cerez=c)
        self.assertEqual(kod, 404)  # belge: telefon kendi simgesini gösterir

    def test_onizleme_ayni_anda_en_cok_dort(self):
        c, yol = self.giris(), os.path.join(self.kok, "r.jpg")
        open(yol, "wb").close()
        suren, en_cok, kilit = [0], [0], threading.Lock()

        def yavas(y, b):
            with kilit:
                suren[0] += 1
                en_cok[0] = max(en_cok[0], suren[0])
            threading.Event().wait(0.2)
            with kilit:
                suren[0] -= 1
            return b"\xff\xd8jpeg"
        kodlar = []
        with mock.patch.object(aktar, "onizleme", yavas):
            isler = [threading.Thread(target=lambda: kodlar.append(
                self.istek("GET", "/api/onizleme?yol=" + quote(yol), cerez=c)[0])) for _ in range(16)]
            [t.start() for t in isler]
            [t.join() for t in isler]
        self.assertEqual(kodlar, [200] * 16)
        self.assertLessEqual(en_cok[0], 4)

    def test_vazgecilen_onizleme_yapilmaz(self):
        c, yol = self.giris(), os.path.join(self.kok, "v.jpg")
        open(yol, "wb").close()
        cagri, kilit = [0], threading.Lock()

        def yavas(y, b):
            with kilit:
                cagri[0] += 1
            threading.Event().wait(0.5)
            return b"\xff\xd8jpeg"
        istek = (f"GET /api/onizleme?yol={quote(yol)} HTTP/1.1\r\nHost: 127.0.0.1\r\nTailscale-User-Login: {SAHIP}\r\n"
                 f"X-Aktar: 1\r\nCookie: oturum={c}\r\n\r\n").encode()
        with mock.patch.object(aktar, "onizleme", yavas):
            bekleyen = [socket.create_connection(self.sunucu.server_address) for _ in range(4)]
            [s.sendall(istek) for s in bekleyen]
            threading.Event().wait(0.2)  # dördü sırayı aldı
            for _ in range(12):  # telefon kaydırıp geçti: istekler gelip hemen bırakıldı
                s = socket.create_connection(self.sunucu.server_address)
                s.sendall(istek)
                s.close()
            for s in bekleyen:
                s.settimeout(5)
                self.assertIn(b"200 OK", s.recv(1000))
                s.close()
            threading.Event().wait(1.5)
        self.assertEqual(cagri[0], 4)


class Dayaniklilik(Temel):
    """Fable 21: aylarca açık kalan bilgisayarda cevapsız kalan / biriken durumlar."""

    def test_okuma_hatasi_cevaplanir(self):
        c = self.giris()
        with mock.patch.object(aktar, "listele", side_effect=FileNotFoundError(2, "silindi")):
            self.assertEqual(self.istek("GET", "/api/liste?yol=" + quote(self.kok), cerez=c)[0], 403)
        with mock.patch.object(aktar, "open", create=True, side_effect=OSError(22, "çevrimdışı OneDrive")):
            self.assertEqual(self.istek("GET", "/api/indir?yol=" + quote(os.path.join(self.kok, "ş.txt")), cerez=c)[0], 403)

    def test_bozuk_uzunluk_400(self):
        self.assertEqual(self.istek("POST", "/api/giris", b"{}", basliklar={"Content-Length": "abc"})[0], 400)

    def test_tailscale_adi_bossa_saklanmaz(self):
        s = aktar.Sunucu.__new__(aktar.Sunucu)
        s._adlar = None
        with mock.patch.object(aktar, "tailscale_durum", return_value={"Self": {"DNSName": ""}}):
            self.assertEqual(s.adlar(), {"127.0.0.1", "localhost"})
        with mock.patch.object(aktar, "tailscale_durum", return_value={"Self": {"DNSName": "pc.ornek.test."}}):
            self.assertIn("pc.ornek.test", s.adlar())
        self.assertIn("pc.ornek.test", s._adlar)

    def test_disk_dolunca_gecici_ve_oturum_kalmaz(self):
        veri = os.path.dirname(self.depo.yol)
        once = dict(self.depo.d.get("oturumlar", {}))
        with mock.patch.object(aktar.json, "dump", side_effect=OSError(28, "dolu")):
            with self.assertRaises(OSError):
                self.depo.oturum_ac()
            with self.assertRaises(OSError):
                aktar.telefona_yaz([])
        self.assertEqual(self.depo.d.get("oturumlar", {}), once)
        self.assertEqual([a for a in os.listdir(veri) if a.endswith(".tmp")], [])

    def test_kilitli_dosya_ozet_kaydi_birikmez(self):
        yol = os.path.join(self.kok, "ş.txt")
        st = os.stat(yol)
        with mock.patch.object(aktar, "open", create=True, side_effect=PermissionError(13, "kilitli")):
            with self.assertRaises(OSError):
                aktar.dosya_ozeti(yol, st)
        self.assertNotIn((yol, st.st_size, st.st_mtime_ns), aktar._hesaplanan)

    def test_takilan_kucuk_resimler_sunucuyu_yeniden_actirir(self):
        c, yol = self.giris(), os.path.join(self.kok, "t.jpg")
        open(yol, "wb").close()
        dolu = threading.BoundedSemaphore(1)
        dolu.acquire()  # dört yer de takılı
        with mock.patch.object(aktar, "_onizleme_sirasi", dolu), mock.patch.object(aktar, "ONIZLEME_BEKLE", 0.01), \
                mock.patch.object(aktar, "_onizleme_takilma", [aktar.ONIZLEME_TAKILMA_SINIRI - 2]), \
                mock.patch.object(aktar.sys, "argv", ["aktar.py", "--cocuk"]), mock.patch.object(aktar.os, "_exit") as cik:
            self.assertEqual(self.istek("GET", "/api/onizleme?yol=" + quote(yol), cerez=c)[0], 503)
            cik.assert_not_called()  # bir kez dolu: bekler
            self.assertEqual(self.istek("GET", "/api/onizleme?yol=" + quote(yol), cerez=c)[0], 503)
            cik.assert_called_once_with(1)


class Bekci(unittest.TestCase):
    def test_coken_sunucu_yeniden_acilir_kopya_varsa_cikar(self):
        with tempfile.TemporaryDirectory() as t, socket.create_server(("127.0.0.1", 0)) as dinleyen:
            sayac = os.path.join(t, "sayac")
            betik = (f"import sys; f=open({sayac!r},'a+'); f.write('x'); f.seek(0); n=len(f.read()); "
                     f"sys.exit(1 if n < 3 else {aktar.ZATEN})")  # iki kez çöker, sonra "kapı dolu"
            with mock.patch.object(aktar, "_hata_yaz") as kayit:
                aktar.bekci([sys.executable, "-c", betik], dinleyen.getsockname()[1], bekle=0.01)
            with open(sayac) as f:
                self.assertEqual(f.read(), "xxx")
            self.assertEqual(kayit.call_count, 1)  # aynı sebeple üst üste çökme bir kez yazılır

    @unittest.skipUnless(os.name == "nt", "Windows süreçleri")
    def test_gercek_sunucu_oldurulunce_geri_gelir(self):
        with socket.create_server(("127.0.0.1", 0)) as s:
            kapi = s.getsockname()[1]
        t = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, t, True)
        ortam = {**os.environ, "AKTAR_VERI": t}
        bekci = subprocess.Popen([sys.executable, aktar.__file__, "--kapi", str(kapi)], env=ortam)

        def cocuklar():
            r = subprocess.run(["powershell", "-NoProfile", "-Command",
                                f"(Get-CimInstance Win32_Process -Filter 'ParentProcessId={bekci.pid}').ProcessId"],
                               capture_output=True, text=True)
            return [int(x) for x in r.stdout.split()]

        def cevap_var(sure):
            son = time.monotonic() + sure
            while time.monotonic() < son:
                if aktar._kapi_acik(kapi):
                    return True
                threading.Event().wait(0.2)
            return False
        try:
            self.assertTrue(cevap_var(15))
            threading.Event().wait(61)  # uzun yaşamış sunucu: 5 sn'de geri gelmeli
            for pid in cocuklar():
                subprocess.run(["taskkill", "/F", "/PID", str(pid)], capture_output=True)
            threading.Event().wait(1)
            self.assertTrue(cevap_var(15), "sunucu 15 sn'de yeniden açılmadı")
            ikinci = subprocess.run([sys.executable, aktar.__file__, "--kapi", str(kapi)], env=ortam, timeout=30)
            self.assertEqual(ikinci.returncode, 0)  # kopya varken ikinci hemen çıkar
            with open(os.path.join(t, "hata.log"), encoding="utf-8") as f:
                self.assertIn("Sunucu durdu", f.read())
        finally:
            kalan = cocuklar()
            bekci.kill()
            for pid in kalan:
                subprocess.run(["taskkill", "/F", "/PID", str(pid)], capture_output=True)
            bekci.wait()


if __name__ == "__main__":
    unittest.main()
