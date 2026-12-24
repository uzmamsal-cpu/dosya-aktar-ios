"""Dosya Aktar: telefondan bu bilgisayarın dosyalarına bakma, telefona alma, telefondan ekleme.

Yalnız 127.0.0.1'i dinler. Dışarıdan tek yol `tailscale serve`: o, isteği yapan Tailscale hesabını
Tailscale-User-Login başlığına yazar (gelen sahte başlığı siler). Program yalnız bu PC'nin sahibinin
hesabını ve doğru PIN'i kabul eder. Telefon tarafı: ios/ (Dosya Aktar uygulaması).

  pythonw aktar.py         sunucuyu başlatır (Windows açılışında kendiliğinden); çökerse kendisi yeniden açar
  pythonw aktar.py --pin   PIN belirleme penceresi
  pythonw aktar.py --telefona DOSYA…   Gezgin'de sağ tık → Gönder → Telefon: telefon açılınca kendiliğinden alır
"""
import contextlib
import ctypes
import errno
import hashlib
import hmac
import json
import math
import mimetypes
import os
import re
import secrets
import select
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import unicodedata
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, urlparse

KAPI = 8797
KLASOR = os.path.dirname(os.path.abspath(__file__))
VERI = os.environ.get("AKTAR_VERI") or os.path.join(KLASOR, "veri")  # denemede başka klasör
TS = r"C:\Program Files\Tailscale\tailscale.exe"
OTURUM_SN = 90 * 86400
DENEME_HAKKI, KILIT_SN = 5, 15 * 60
PARCA = ".aktar-parca"  # yarım kalan yükleme; listede görünmez, telefon kaldığı yerden sürdürür
PARCA_OMRU = 7 * 86400  # sahipsiz kalan yarım yükleme bu kadar sonra silinir
YER_YOK = "Bilgisayarda yer kalmadı"
ZATEN = 3  # sunucu sürecinin çıkış kodu: kapı dolu, program zaten açık
GIZLI = stat.FILE_ATTRIBUTE_HIDDEN | stat.FILE_ATTRIBUTE_SYSTEM
AYRILMIS = {"CON", "PRN", "AUX", "NUL", *(f"COM{i}" for i in range(1, 10)), *(f"LPT{i}" for i in range(1, 10))}
# Telefondan dosya konamayan yerler: buraya konan dosya kendiliğinden çalışabilir (Başlangıç klasörü AppData'da,
# Python'un .pth dosyaları, PowerShell profili, bu programın kendisi, PC Kumanda'nın açabildiği programlar)
_BELGELER = os.path.join(os.path.expanduser("~"), "Documents")
YAZMA_YASAK = [KLASOR, os.path.join(os.path.expanduser("~"), "Desktop", "Programlarım"),
               os.path.join(_BELGELER, "WindowsPowerShell"), os.path.join(_BELGELER, "PowerShell")] + [
    os.environ[d] for d in ("APPDATA", "LOCALAPPDATA", "PROGRAMDATA", "SystemRoot", "ProgramFiles", "ProgramFiles(x86)")
    if os.environ.get(d)]
# Küçük resim yalnız fotoğraf/videoda (Gezgin'in belge eklentilerini sunucuda çalıştırmayalım)
ONIZLEME_UZANTI = {".jpg", ".jpeg", ".png", ".heic", ".heif", ".gif", ".tif", ".tiff", ".bmp", ".webp", ".dng",
                   ".mov", ".mp4", ".m4v", ".avi", ".mkv", ".wmv", ".3gp"}


class Hata(Exception):
    def __init__(self, kod, mesaj):
        super().__init__(mesaj)
        self.kod, self.mesaj = kod, mesaj


def _ozet(pin, tuz):
    return hashlib.pbkdf2_hmac("sha256", pin.encode(), bytes.fromhex(tuz), 200_000).hex()


def _h(jeton):
    return hashlib.sha256(jeton.encode()).hexdigest()


def _inatla(islev):
    """Windows, yerine yazılmakta olan dosyayı o an açtırmaz/yerine yazdırmaz (PIN penceresi ayrı süreç): ~1 sn yeniden dener."""
    for i in range(40):
        try:
            return islev()
        except PermissionError:
            if i == 39:
                raise
            time.sleep(0.025)


def _json_oku(yol):
    with open(yol, encoding="utf-8") as f:
        return json.load(f)


class Depo:
    """PIN özeti ve açık oturumlar (veri/ayar.json). PIN penceresi ayrı süreçte yazar; dosya değişince yeniden okunur."""

    def __init__(self, yol):
        self.yol, self.kilit, self.d, self.zaman = yol, threading.Lock(), {}, None

    def _tazele(self):
        try:
            z = os.stat(self.yol).st_mtime_ns
        except FileNotFoundError:
            self.d, self.zaman = {}, None
            return
        if z != self.zaman:
            try:
                self.d = _inatla(lambda: _json_oku(self.yol))
                if not isinstance(self.d, dict):
                    raise ValueError("ayar.json sözlük değil")
            except ValueError:  # yarım/bozuk (elektrik kesildi): kalıcı kilit olmasın, PIN yeniden belirlenir
                _hata_yaz("ayar.json bozuk: ayar.json.bozuk olarak saklandı, PIN yeniden belirlenmeli")
                try:
                    os.replace(self.yol, self.yol + ".bozuk")
                except OSError:
                    pass
                self.d, z = {}, None
            self.zaman = z

    def _yaz(self):
        os.makedirs(os.path.dirname(self.yol), exist_ok=True)
        gecici = f"{self.yol}.{os.getpid()}.tmp"  # PIN penceresi ayrı süreçte yazar: geçici dosyalar karışmasın
        try:  # disk dolarsa yarım geçici dosya veri klasöründe birikmesin
            with open(gecici, "w", encoding="utf-8") as f:
                json.dump(self.d, f)
                f.flush()
                os.fsync(f.fileno())  # elektrik kesilirse yarım dosya kalmasın
            _inatla(lambda: os.replace(gecici, self.yol))
        except OSError:
            _sil(gecici)
            raise
        self.zaman = os.stat(self.yol).st_mtime_ns

    def pin_var(self):
        with self.kilit:
            self._tazele()
            return "pin" in self.d

    def pin_koy(self, pin):
        tuz = secrets.token_hex(16)
        with self.kilit:
            self._tazele()
            self.d["pin"] = {"tuz": tuz, "ozet": _ozet(pin, tuz)}
            self.d["oturumlar"] = {}  # PIN değişince eski telefon oturumları düşer
            self._yaz()

    def pin_dogru(self, pin):
        with self.kilit:
            self._tazele()
            p = self.d.get("pin")
        return bool(p) and hmac.compare_digest(_ozet(pin, p["tuz"]), p["ozet"])

    def oturum_ac(self):
        jeton, simdi = secrets.token_urlsafe(32), time.time()
        with self.kilit:
            self._tazele()
            o = {k: v for k, v in self.d.get("oturumlar", {}).items() if v > simdi}
            o[_h(jeton)] = simdi + OTURUM_SN
            eski, self.d["oturumlar"] = self.d.get("oturumlar", {}), o
            try:
                self._yaz()
            except OSError:  # telefona verilemeyen oturum bellekte geçerli kalmasın
                self.d["oturumlar"] = eski
                raise
        return jeton

    def oturum_gecerli(self, jeton):
        if not jeton:
            return False
        with self.kilit:
            self._tazele()
            return self.d.get("oturumlar", {}).get(_h(jeton), 0) > time.time()


def tailscale_durum():
    r = subprocess.run([TS, "status", "--json"], capture_output=True, timeout=15,
                       creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    return json.loads(r.stdout)


def sahip_bul():
    d = tailscale_durum()
    return d["User"][str(d["Self"]["UserID"])]["LoginName"]


def suruculer():
    """Sabit ve çıkarılabilir yerel sürücüler; ağ sürücüsü yok."""
    if os.name != "nt":
        return ["/"]  # yalnız buluttaki iPhone denemesi (Mac) için
    return [s for s in os.listdrives() if ctypes.windll.kernel32.GetDriveTypeW(s) in (2, 3)]


_ozetler, _hesaplanan, _ozet_kilidi = {}, {}, threading.Lock()


def dosya_ozeti(yol, st):
    """SHA-256; aynı dosya (boyut + değişme zamanı) için bir kez hesaplanır. Aynı dosyayı aynı anda
    isteyen ikinci istek (telefonun yeniden denemesi) diski ikinci kez okumaz, birincinin sonucunu bekler."""
    anahtar = (yol, st.st_size, st.st_mtime_ns)
    with _ozet_kilidi:
        if anahtar in _ozetler:
            return _ozetler[anahtar]
        kilit = _hesaplanan.setdefault(anahtar, threading.Lock())
    with kilit:
        with _ozet_kilidi:
            if anahtar in _ozetler:
                return _ozetler[anahtar]
        try:
            with open(yol, "rb") as f:
                ozet = hashlib.file_digest(f, "sha256").hexdigest()
            with _ozet_kilidi:
                if len(_ozetler) > 5000:
                    _ozetler.clear()
                _ozetler[anahtar] = ozet
        finally:  # kilitli dosyada da (okuma hatası) kayıt kalmasın
            with _ozet_kilidi:
                _hesaplanan.pop(anahtar, None)
    return ozet


def varsayilan_klasor():
    """Telefonda ilk ekrandan (klasör seçmeden) gönderilenler buraya gider; ilk gönderimde oluşur."""
    return os.path.join(os.path.expanduser("~"), "Desktop", "Telefondan")


def ev_yerleri():
    ev = os.path.expanduser("~")
    adlar = [("Masaüstü", "Desktop"), ("Belgeler", "Documents"), ("İndirilenler", "Downloads"), ("Resimler", "Pictures")]
    # gerçek yol: bağlantı noktasıyla başka yere giden Masaüstü'nde de veri klasörü denetimi doğru çalışsın
    return [{"ad": ad, "yol": os.path.realpath(os.path.join(ev, k)), "klasor": True}
            for ad, k in adlar if os.path.isdir(os.path.join(ev, k))]


def yerler():
    return ev_yerleri() + [{"ad": f"{s[0]}: sürücüsü", "yol": s, "klasor": True} for s in suruculer()]


def _icinde(yol, kok):
    yol, kok = os.path.normcase(yol), os.path.normcase(kok).rstrip("\\/")
    return yol == kok or yol.startswith(kok + os.sep)


def yol_dogrula(yol):
    """Telefondan gelen yol: mutlak, yerel bir sürücüde olmalı (ağ yolu, göreli yol yok).
    Programın kendi veri klasörü (PIN özeti, oturumlar) telefona hiç açılmaz."""
    if not yol or "\x00" in yol or not os.path.isabs(yol) or yol.startswith(("\\\\", "//")):
        raise Hata(400, "Geçersiz yol")
    gercek = os.path.realpath(yol)
    if gercek.startswith("\\\\") or not any(gercek.upper().startswith(s.upper()) for s in suruculer()) \
            or _icinde(gercek, os.path.realpath(VERI)):
        raise Hata(403, "Bu yola izin yok")
    return gercek


def gizli(st):
    return bool(getattr(st, "st_file_attributes", 0) & GIZLI)


def _gonderilebilir(ad):
    """Bozuk Unicode adı (eşsiz vekil harf) telefona yazılamaz; o tek dosya atlanır, liste bozulmaz."""
    try:
        ad.encode("utf-8")
        return True
    except UnicodeEncodeError:
        return False


def _veri_yolu():
    return os.path.normcase(os.path.realpath(VERI))


def surucu_turu(klasor):
    """Klasörün sürücüsündeki dosya sistemi (NTFS, FAT32, exFAT …); öğrenilemezse ''."""
    if os.name != "nt":
        return ""
    ad = ctypes.create_unicode_buffer(32)
    kok = os.path.splitdrive(klasor)[0] + "\\"
    return ad.value if ctypes.windll.kernel32.GetVolumeInformationW(kok, None, 0, None, None, None, ad, 32) else ""


def ev_klasoru():
    return os.path.realpath(os.path.expanduser("~"))


def nokta_yasak(klasor, ad):
    """Ev klasöründeki ayar dosyaları/klasörleri (.bashrc, .ssh, .claude …): oraya konan dosya program çalıştırabilir."""
    ev, k = os.path.normcase(ev_klasoru()), os.path.normcase(klasor)
    if k == ev:
        return ad.startswith(".")
    return k.startswith(ev + os.sep) and k[len(ev) + 1:].split(os.sep)[0].startswith(".")


def listele(klasor):
    ogeler, veri = [], _veri_yolu()
    with os.scandir(klasor) as it:
        for e in it:
            try:
                st = e.stat()
                if gizli(st) or e.name.endswith(PARCA) or not _gonderilebilir(e.name) \
                        or os.path.normcase(e.path) == veri:  # programın kendi veri klasörü görünmez
                    continue
                dizin = e.is_dir()
                ogeler.append({"ad": e.name, "yol": e.path, "klasor": dizin,
                               "boyut": 0 if dizin else st.st_size, "tarih": int(st.st_mtime)})
            except OSError:
                continue
    return ogeler


# "Son dosyalar": kullanıcının kaydettiği belge, resim, çizim; program ve kod klasörleri gürültü yapmasın diye atlanır
SON_UZANTI = set(("pdf doc docx xls xlsx ppt pptx odt ods odp rtf txt csv dwg dxf jpg jpeg png heic heif gif webp "
                  "tif tiff bmp dng mp4 mov m4v avi mkv mp3 m4a wav zip rar 7z pages numbers key").split())
SON_ATLA = {"node_modules", "__pycache__", "venv", ".venv", "site-packages", "Programlarım"}
PROJE_ISARET = {".git", "package.json", "project.godot", "pubspec.yaml", "Cargo.toml", "pyproject.toml"}


def _proje_mi(girdiler):
    """Kod projesi klasörü (git, Visual Studio, Node, Godot…): içindeki resim/metin kullanıcının belgesi değildir."""
    return any(e.name in PROJE_ISARET or e.name.lower().endswith((".sln", ".csproj")) for e in girdiler)


def son_kokleri():
    ev = os.path.expanduser("~")
    return [os.path.realpath(os.path.join(ev, k)) for k in ("Desktop", "Documents", "Downloads") if os.path.isdir(os.path.join(ev, k))]


def _tara(kokler, sure, bulunca, atla=(), proje_atla=False):
    """Klasör ağaçlarındaki görünür öğeler için bulunca(e, st, klasor_mu). Gizli/sistem öğe, kısayol bağı,
    programın veri klasörü atlanır. proje_atla: git klasörü olan yer (kod projesi) hiç gezilmez.
    `sure` saniyede durur (çok büyük disk PC'yi yormasın); yarıda kaldıysa True döner."""
    bitis, veri = time.monotonic() + sure, _veri_yolu()
    yigin, koksel = list(reversed(kokler)), set(kokler)
    while yigin:
        if time.monotonic() > bitis:
            return True
        y = yigin.pop()
        try:
            girdiler = list(os.scandir(y))
        except OSError:
            continue
        if proje_atla and y not in koksel and _proje_mi(girdiler):  # İndirilenler'e düşen package.json hepsini gizlemesin
            continue
        for e in girdiler:
            try:
                st = e.stat(follow_symlinks=False)  # Windows'ta klasör okunurken gelir, ayrıca diske gidilmez
                if gizli(st) or e.is_symlink() or e.is_junction() or os.path.normcase(e.path) == veri \
                        or e.name.endswith(PARCA) or not _gonderilebilir(e.path):
                    continue
                dizin = e.is_dir(follow_symlinks=False)
                if dizin and e.name not in atla:
                    yigin.append(e.path)
                bulunca(e, st, dizin)
            except OSError:
                continue
    return False


def _oge(e, st, dizin):
    return {"ad": e.name, "yol": e.path, "klasor": dizin, "boyut": 0 if dizin else st.st_size, "tarih": int(st.st_mtime)}


def _son_zaman(st):
    """Değişme ya da oluşma tarihi (hangisi yeniyse): kopyalanan/indirilen dosyanın değişme tarihi eski kalır."""
    return max(st.st_mtime, getattr(st, "st_birthtime", 0))


def son_dosyalar(kokler, gun=7, en_cok=100, sure=3.0):
    """Son `gun` günde değişen ya da buraya gelen (kopyalanan, indirilen, zipten çıkan) belge/resim/çizim,
    yeniden eskiye; yarıda kaldıysa kesik=True."""
    sinir, bulunan = time.time() - gun * 86400, []

    def bulunca(e, st, dizin):
        t = _son_zaman(st)
        if not dizin and t >= sinir and os.path.splitext(e.name)[1][1:].lower() in SON_UZANTI \
                and not e.name.startswith("~$"):
            bulunan.append({**_oge(e, st, dizin), "tarih": int(t)})
    kesik = _tara(kokler, sure, bulunca, SON_ATLA, proje_atla=True)
    bulunan.sort(key=lambda o: -o["tarih"])
    return bulunan[:en_cok], kesik


def sade(metin):
    """Aramada büyük/küçük harf ve Türkçe harf farkı yok: "olcu" "Ölçü"yü, "is" "İŞ"i bulur."""
    m = unicodedata.normalize("NFKD", metin.replace("ı", "i").replace("I", "i").lower())
    return "".join(c for c in m if not unicodedata.combining(c))


def ara(kokler, sorgu, en_cok=100, sure=3.0):
    """Adında sorgudaki bütün kelimeler geçen dosya ve klasörler, yeniden eskiye; yarıda kaldıysa kesik=True."""
    kelimeler, bulunan = sade(sorgu).split(), []

    def bulunca(e, st, dizin):
        ad = sade(e.name)
        if all(k in ad for k in kelimeler):
            bulunan.append(_oge(e, st, dizin))
    kesik = _tara(kokler, sure, bulunca, {"node_modules", "__pycache__"})
    bulunan.sort(key=lambda o: -o["tarih"])
    return bulunan[:en_cok], kesik or len(bulunan) > en_cok  # hepsi gösterilmediyse telefon söyler


_telefona_kilidi = threading.Lock()


def _telefona_yolu():
    return os.path.join(VERI, "telefona.json")


def telefona_oku():
    """Bilgisayardan telefona gönderilmeyi bekleyen yollar (Gönder → Telefon)."""
    try:
        d = _inatla(lambda: _json_oku(_telefona_yolu()))
    except (OSError, ValueError):
        return []
    return [y for y in d if isinstance(y, str)] if isinstance(d, list) else []


def telefona_yaz(yollar):
    os.makedirs(VERI, exist_ok=True)
    yol = _telefona_yolu()
    gecici = f"{yol}.{os.getpid()}.tmp"
    try:
        with open(gecici, "w", encoding="utf-8") as f:
            json.dump(yollar, f, ensure_ascii=False)
        _inatla(lambda: os.replace(gecici, yol))
    except OSError:
        _sil(gecici)
        raise


@contextlib.contextmanager
def _telefona_kilit():
    """Süreçler arası kilit: sağ tık → Gönder süreci ile sunucu (telefon aldı, sil) aynı anda yazıp birbirini ezmesin."""
    os.makedirs(VERI, exist_ok=True)
    with _telefona_kilidi, open(os.path.join(VERI, "telefona.kilit"), "a+b") as f:
        if os.name == "nt":
            import msvcrt
            f.seek(0)
            for _ in range(100):  # en çok ~5 sn bekler
                try:
                    msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
                    break
                except OSError:
                    time.sleep(0.05)
            else:
                raise OSError("telefona.json kilitli")
            try:
                yield
            finally:
                f.seek(0)
                msvcrt.locking(f.fileno(), msvcrt.LK_UNLCK, 1)
        else:  # buluttaki Mac denemesi
            import fcntl
            fcntl.flock(f, fcntl.LOCK_EX)
            try:
                yield
            finally:
                fcntl.flock(f, fcntl.LOCK_UN)


def telefona_ekle(yollar):
    """Gönder → Telefon. Telefonun alamayacağı yerdekiler (ağ sürücüsü, programın veri klasörü) eklenmez;
    kaç tanesinin eklenmediği döner."""
    reddedilen = 0
    with _telefona_kilit():
        liste = [y for y in telefona_oku() if os.path.exists(y)]  # bu arada silinenler düşer
        for y in yollar:
            try:
                g = yol_dogrula(os.path.abspath(y))
            except Hata:
                reddedilen += 1
                continue
            if os.path.exists(g) and g not in liste:
                liste.append(g)
        telefona_yaz(liste[-500:])
    return reddedilen


def dolas(kok, atlanan=None):
    """Klasördeki dosyalar; gizli dosyalar, kısayol bağları ve bağlantı noktaları atlanır (döngü olmasın).
    Görünür olup alınamayan her şey (izin yok, yol çok uzun, kısayol klasör, bozuk ad) `atlanan[0]`'a sayılır:
    telefon eksik kaldığını söyler. Gizli/sistem öğeler (Belgeler'deki "Müziğim" bağları gibi) sayılmaz."""
    atlanan = atlanan if atlanan is not None else [0]
    yigin, veri = [kok], _veri_yolu()
    while yigin:
        try:
            girdiler = list(os.scandir(yigin.pop()))
        except OSError:
            atlanan[0] += 1
            continue
        for e in girdiler:
            try:
                if gizli(e.stat(follow_symlinks=False)) or os.path.normcase(e.path) == veri:
                    continue  # gizli/sistem öğeler ve programın kendi veri klasörü sayılmadan geçilir
                if e.is_symlink() or e.is_junction() or not _gonderilebilir(e.path):
                    atlanan[0] += 1
                    continue
                if e.is_dir(follow_symlinks=False):
                    yigin.append(e.path)
                elif e.is_file(follow_symlinks=False) and not e.name.endswith(PARCA):
                    yield e.path
            except OSError:
                atlanan[0] += 1
                continue


def ad_temizle(ad):
    """Telefondan gelen dosya adı: yalnız ad kalır, klasöre çıkamaz, Windows'un kabul etmediği harfler '_' olur."""
    # iPhone adı ayrık harflerle (NFD) yollayabilir: Windows'ta aynı görünen ikinci dosya olmasın
    ad = unicodedata.normalize("NFC", (ad or "").replace("\\", "/").split("/")[-1])
    ad = re.sub(r'[<>:"|?*\x00-\x1f]', "_", ad).strip().rstrip(" .")
    if len(ad) > 200:  # uzantı korunarak kısalır (yoksa dosya açılmaz görünür)
        kok, uzanti = os.path.splitext(ad)
        uzanti = uzanti[:12].rstrip(" .")  # Windows sondaki boşluğu atar: ".lnk   " → ".lnk"
        ad = kok[:200 - len(uzanti)].rstrip(" .") + uzanti
    if not ad or ad in (".", ".."):
        return None
    if ad.split(".")[0].upper() in AYRILMIS:
        ad = "_" + ad
    if ad.endswith(PARCA):  # yarım dosya sanılıp gizlenmesin, sonra silinmesin
        ad += "_"
    return ad


def ad_sigdir(klasor, ad):
    """Windows'un 260 harflik yol sınırı: ad sığmıyorsa uzantısı korunarak kısaltılır."""
    if not ad:
        raise Hata(400, "Dosya adı geçersiz")
    yer = 259 - len(klasor) - 1 - 6  # "\" ve olası " (99)" eki
    if yer < 12 or len(klasor) + 1 + 32 + len(PARCA) > 259:  # yarım dosya da sığmalı
        raise Hata(400, "Bu klasörün yolu çok uzun; daha üstteki bir klasöre gönderin")
    if len(ad) <= yer:
        return ad
    kok, uzanti = os.path.splitext(ad)
    uzanti = uzanti[:12].rstrip(" .")  # Windows sondaki boşluğu atar: ".lnk   " → ".lnk"
    return kok[:yer - len(uzanti)].rstrip(" .") + uzanti


def benzersiz(klasor, ad):
    kok, uzanti = os.path.splitext(ad)
    aday, i = ad, 1
    while os.path.exists(os.path.join(klasor, aday)):
        aday, i = f"{kok} ({i}){uzanti}", i + 1
    return aday


def ayni_dosya(klasor, ad, boyut, sha):
    """Aynı içerik bu adla (ya da "ad (1)" diye) zaten varsa onun adı: yeniden denemede ikinci kopya olmasın."""
    kok, uzanti = os.path.splitext(ad)
    aday = ad
    for i in range(1, 100):
        yol = os.path.join(klasor, aday)
        try:
            st = os.stat(yol)
        except OSError:
            return None
        try:
            if stat.S_ISREG(st.st_mode) and st.st_size == boyut and dosya_ozeti(yol, st) == sha:
                return aday
        except OSError:
            pass  # başka program kilitlemiş, okunamıyor: aynısı sayılmaz, gelen "ad (1)" olur
        aday = f"{kok} ({i}){uzanti}"
    return None


def bos_yer(klasor):
    try:
        return shutil.disk_usage(klasor).free - (64 << 20)  # disk ağzına kadar dolmasın
    except OSError as e:  # USB bellek çekildi: telefon cevapsız kalıp boşuna denemesin
        raise dosya_hatasi(e)


def dosya_hatasi(e):
    """Diskteki hata telefona açık bir cevap olur (bağlantıyı cevapsız kesince telefon boşuna yeniden yollar)."""
    w = getattr(e, "winerror", None)
    if isinstance(e, PermissionError):
        return Hata(403, "Bu klasöre yazılamıyor")
    if e.errno == errno.ENOSPC or w in (39, 112):
        return Hata(507, YER_YOK)
    if e.errno == errno.ENAMETOOLONG or w in (3, 206):
        return Hata(400, "Dosya adı ya da klasör yolu çok uzun")
    _hata_yaz()
    return Hata(500, "Bilgisayar dosyayı yazamadı")


def _sil(yol):
    try:
        os.remove(yol)
    except OSError:
        pass


_suren, _suren_kilidi = set(), threading.Lock()  # şu an yazılan yarım dosyalar


def eski_parcalari_sil(klasor):
    """Telefonun bir daha sürdürmediği yarım yüklemeler (yer kaplamasın)."""
    sinir = time.time() - PARCA_OMRU
    try:
        with os.scandir(klasor) as it:
            for e in it:
                if e.name.endswith(PARCA) and e.path not in _suren and e.stat().st_mtime < sinir:
                    _sil(e.path)
    except OSError:
        pass


def gizle(yol, gizli_olsun=True):
    """Yarım dosya Gezgin'de görünmesin; tamamlanınca görünür olur."""
    if os.name == "nt":
        ctypes.windll.kernel32.SetFileAttributesW(yol, stat.FILE_ATTRIBUTE_HIDDEN if gizli_olsun else stat.FILE_ATTRIBUTE_NORMAL)


def yazma_dene(klasor, parca):
    """Klasöre yazılabiliyor mu: yazılamıyorsa telefon boşuna MB'larca veri göndermesin, sebebi baştan öğrensin."""
    yol = os.path.join(klasor, parca + PARCA)
    with _suren_kilidi:  # kilit içinde: o an yazılan yarım dosya "denemeden kalan" sanılıp silinmesin
        if yol in _suren:
            return  # yazılıyor: klasör yazılabilir demek
        vardi = os.path.exists(yol)
        try:
            with open(yol, "ab"):
                pass
            if not vardi:
                _sil(yol)
        except OSError as e:
            raise dosya_hatasi(e)


_son_uyanik = [0.0]


def uyanik():
    """Aktarım sürerken bilgisayar (pilde) uykuya geçmesin: Windows'un boşta sayacı sıfırlanır, kalıcı ayar değişmez."""
    simdi = time.monotonic()
    if os.name == "nt" and simdi - _son_uyanik[0] > 30:
        _son_uyanik[0] = simdi
        ctypes.windll.kernel32.SetThreadExecutionState(1)  # ES_SYSTEM_REQUIRED


def ek_basligi(ad):
    yedek = re.sub(r"[^A-Za-z0-9._ -]", "_", ad)
    return f"attachment; filename=\"{yedek}\"; filename*=UTF-8''{quote(ad)}"


# ---------- küçük resim (Windows Gezgini'nin kendi önizlemesi) ----------

class _GUID(ctypes.Structure):
    _fields_ = [("a", ctypes.c_uint32), ("b", ctypes.c_uint16), ("c", ctypes.c_uint16), ("d", ctypes.c_ubyte * 8)]


class _BOYUT(ctypes.Structure):
    _fields_ = [("cx", ctypes.c_long), ("cy", ctypes.c_long)]


_gdiplus, _gdiplus_kilidi = None, threading.Lock()
_onizleme_sirasi = threading.BoundedSemaphore(4)  # hızlı kaydırmada bilgisayar onlarca video birden çözmesin
ONIZLEME_BEKLE, ONIZLEME_TAKILMA_SINIRI = 30, 10
_onizleme_takilma = [0]


def _onizleme_takildi():
    """Sıra üst üste doluysa dört küçük resim çağrısı takılmış (bozuk eklenti): bekçi sunucuyu yeniden açsın."""
    _onizleme_takilma[0] += 1
    if _onizleme_takilma[0] >= ONIZLEME_TAKILMA_SINIRI and "--cocuk" in sys.argv:
        _hata_yaz("Küçük resimler takıldı, sunucu yeniden açılıyor")
        os._exit(1)


def _guid(s):
    g = _GUID()
    ctypes.oledll.ole32.CLSIDFromString(s, ctypes.byref(g))
    return g


def _gdiplus_ac():
    global _gdiplus
    with _gdiplus_kilidi:
        if _gdiplus is None:
            class Girdi(ctypes.Structure):
                _fields_ = [("surum", ctypes.c_uint32), ("geri", ctypes.c_void_p), ("a", ctypes.c_int), ("b", ctypes.c_int)]
            jeton = ctypes.c_size_t()
            if ctypes.windll.gdiplus.GdiplusStartup(ctypes.byref(jeton), ctypes.byref(Girdi(1, None, 0, 0)), None):
                raise OSError("GDI+ açılamadı")
            _gdiplus = ctypes.windll.gdiplus
    return _gdiplus


def onizleme(yol, boyut):
    """Gezgin'deki küçük resim (fotoğraf, HEIC, video karesi) JPEG olarak; Windows çıkaramıyorsa None.
    Dosyanın kendisi gitmez: telefon bakmak için birkaç KB alır. Windows bunları kendi önbelleğinde tutar."""
    if os.name != "nt":
        return None
    ole32 = ctypes.windll.ole32
    com = ole32.CoInitializeEx(None, 2)  # tek iş parçacıklı daire: Gezgin eklentileri bunu ister
    fabrika, tablo, hbm, resim, gecici = ctypes.c_void_p(), None, ctypes.c_void_p(), ctypes.c_void_p(), None
    try:
        ctypes.oledll.shell32.SHCreateItemFromParsingName(
            yol, None, ctypes.byref(_guid("{BCC18B79-BA16-442F-80C4-8A59C30C463B}")), ctypes.byref(fabrika))
        tablo = ctypes.cast(fabrika, ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p))).contents
        resim_al = ctypes.WINFUNCTYPE(ctypes.HRESULT, ctypes.c_void_p, _BOYUT, ctypes.c_int,
                                      ctypes.POINTER(ctypes.c_void_p))(tablo[3])  # IShellItemImageFactory::GetImage
        resim_al(fabrika, _BOYUT(boyut, boyut), 0x8, ctypes.byref(hbm))  # SIIGBF_THUMBNAILONLY: simge değil
        g = _gdiplus_ac()
        if g.GdipCreateBitmapFromHBITMAP(hbm, None, ctypes.byref(resim)):
            return None
        fd, gecici = tempfile.mkstemp(suffix=".jpg")
        os.close(fd)
        if g.GdipSaveImageToFile(resim, gecici, ctypes.byref(_guid("{557CF401-1A04-11D3-9A73-0000F81EF32E}")), None):
            return None
        with open(gecici, "rb") as f:
            return f.read()
    except OSError:
        return None
    finally:
        if resim:
            ctypes.windll.gdiplus.GdipDisposeImage(resim)
        if hbm:
            ctypes.windll.gdi32.DeleteObject(hbm)
        if tablo is not None:
            ctypes.WINFUNCTYPE(ctypes.c_ulong, ctypes.c_void_p)(tablo[2])(fabrika)  # Release
        if gecici:
            _sil(gecici)
        if com in (0, 1):
            ole32.CoUninitialize()


class Sunucu(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 128  # kaydırırken onlarca küçük resim birden istenir: 5'lik sıra bağlantı reddediyordu
    allow_reuse_address = False  # Windows'ta açıkken ikinci kopya aynı kapıyı alamasın

    def __init__(self, adres, depo, sahip=sahip_bul):
        super().__init__(adres, Isleyici)
        self.depo, self._sahip_fn, self._sahip, self._adlar = depo, sahip, None, None
        self.hatalar, self.kilit_bitis, self.kilit = 0, 0.0, threading.Lock()

    def sahip(self):
        if self._sahip is None:
            try:
                self._sahip = self._sahip_fn()
            except Exception:
                return None  # Tailscale kapalıysa kimse giremez
        return self._sahip

    def adlar(self):
        """İsteğin Host'u olabilecek adlar: bu PC'nin Tailscale adı ve kendisi."""
        if self._adlar is None:
            try:
                ad = tailscale_durum()["Self"]["DNSName"].lower().rstrip(".")
            except Exception:
                ad = ""
            if not ad:  # Tailscale daha açılıyor: ad gelene kadar saklanmaz (yoksa program kapanana dek 403)
                return {"127.0.0.1", "localhost"}
            self._adlar = {"127.0.0.1", "localhost", ad}
        return self._adlar


class Isleyici(BaseHTTPRequestHandler):
    server_version = "DosyaAktar"
    sys_version = ""
    timeout = 300  # 5 dk hiç veri gelmeyen (ölü) bağlantı bırakılır

    def log_message(self, *a):  # pythonw'da stderr yok
        pass

    # ---------- cevaplar ----------
    def _gonder(self, kod, govde=b"", tur="text/plain; charset=utf-8", basliklar=()):
        if isinstance(govde, str):
            govde = govde.encode()
        self.send_response(kod)
        self.send_header("Content-Type", tur)
        self.send_header("Content-Length", str(len(govde)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        for k, v in basliklar:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(govde)

    def _json(self, veri, kod=200, basliklar=()):
        self._gonder(kod, json.dumps(veri, ensure_ascii=False), "application/json; charset=utf-8", basliklar)

    # ---------- kapı ----------
    def _kimlik_tamam(self):
        # Host: yerel bir sitenin DNS yeniden bağlama hilesiyle 127.0.0.1'e istek atması engellenir
        host = self.headers.get("Host", "").lower().rsplit(":", 1)[0].rstrip(".").strip("[]")
        if host not in self.server.adlar():
            return False
        giris, sahip = self.headers.get("Tailscale-User-Login", ""), self.server.sahip()
        return bool(giris and sahip) and hmac.compare_digest(giris.lower().encode(), sahip.lower().encode())

    def _cerez(self):
        for parca in self.headers.get("Cookie", "").split(";"):
            k, _, v = parca.strip().partition("=")
            if k == "oturum":
                return v
        return None

    def _isle(self):
        try:
            if not self._kimlik_tamam():
                raise Hata(403, "Yalnız sahibinin Tailscale cihazlarından açılır.")
            u = urlparse(self.path)
            if not u.path.startswith("/api/"):
                raise Hata(404, "Yok")
            # Başka siteden gelen istek bu başlığı koyamaz (tarayıcı ön soruşturma yapar, biz izin vermeyiz)
            if self.headers.get("X-Aktar") != "1":
                raise Hata(400, "Eksik başlık")
            q = {k: v[0] for k, v in parse_qs(u.query).items()}
            if (self.command, u.path) == ("POST", "/api/giris"):
                return self._giris()
            if not self.server.depo.oturum_gecerli(self._cerez()):
                raise Hata(401, "PIN gerekli")
            uyanik()  # telefonda gezinirken (müşteriyle konuşurken) bilgisayar uyuyup sonraki dokunuş boşa gitmesin
            yol = {("GET", "/api/liste"): self._liste, ("GET", "/api/indir"): self._indir,
                   ("GET", "/api/agac"): self._agac, ("GET", "/api/onizleme"): self._onizleme,
                   ("PUT", "/api/yukle"): self._yukle, ("DELETE", "/api/yukle"): self._parca_sil,
                   ("GET", "/api/yukle/durum"): self._yukle_durum, ("GET", "/api/bekleyen"): self._bekleyen,
                   ("DELETE", "/api/bekleyen"): self._bekleyen_sil,
                   ("GET", "/api/son"): self._son, ("GET", "/api/ara"): self._ara}.get((self.command, u.path))
            if not yol:
                raise Hata(404, "Yok")
            yol(q)
        except Hata as h:
            self.close_connection = True  # gövdenin okunmayan kısmı sonraki istek sanılmasın
            try:
                self._gonder(h.kod, h.mesaj)
                self._oyalan()
            except OSError:
                pass  # telefon cevabı beklemeden kapattı
        except OSError:
            pass  # telefon vazgeçti / bağlantı koptu
        except Exception:
            _hata_yaz()
            try:
                self._gonder(500, "Bilgisayarda hata oluştu")
            except Exception:
                pass

    do_GET = do_POST = do_PUT = do_DELETE = _isle

    def _oyalan(self):
        """Gövde okunmadan cevap verildiyse: bağlantı hemen kapanırsa (RST) telefon cevabı okuyamaz, yalnız
        "bağlantı koptu" görür ve boşuna yeniden dener. Yazma yönü kapatılır, gelen kısa süre okunup atılır."""
        if self.command != "PUT":
            return
        self.wfile.flush()
        self.connection.shutdown(socket.SHUT_WR)
        self.connection.settimeout(1)
        son = time.monotonic() + 10
        while time.monotonic() < son and self.rfile.read1(1 << 16):
            pass

    def _istemci_gitti(self):
        """Karşı taraf bağlantıyı kapattı mı (okunacak bir şey var görünüp okuyunca boş geliyorsa)."""
        try:
            hazir, _, _ = select.select([self.connection], [], [], 0)
            return bool(hazir) and self.connection.recv(1, socket.MSG_PEEK) == b""
        except OSError:
            return True

    def _govde_json(self, sinir=1 << 20):
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            n = 0
        if n <= 0 or n > sinir:
            raise Hata(400, "Geçersiz istek")
        try:
            return json.loads(self.rfile.read(n))
        except ValueError:
            raise Hata(400, "Geçersiz istek")

    # ---------- uçlar ----------
    def _giris(self):
        s = self.server
        pin = str(self._govde_json(4096).get("pin", ""))
        with s.kilit:
            if time.monotonic() < s.kilit_bitis:  # saat ileri/geri alınsa da 15 dk
                raise Hata(429, "Çok fazla yanlış deneme. 15 dakika sonra deneyin.")
            if not s.depo.pin_var():
                raise Hata(409, "PIN belirlenmemiş. Bilgisayarda “Dosya Aktar PIN” kısayolunu açın.")
            if not s.depo.pin_dogru(pin):
                s.hatalar += 1
                if s.hatalar >= DENEME_HAKKI:
                    s.hatalar, s.kilit_bitis = 0, time.monotonic() + KILIT_SN
                raise Hata(403, "PIN yanlış")
            s.hatalar = 0
        try:
            jeton = s.depo.oturum_ac()
        except OSError:  # disk dolu / yazılamıyor: cevapsız kalmasın
            raise Hata(507, YER_YOK)
        self._json({"tamam": True}, basliklar=[("Set-Cookie",
                   f"oturum={jeton}; Path=/; Max-Age={OTURUM_SN}; HttpOnly; Secure; SameSite=Strict")])

    def _liste(self, q):
        if not q.get("yol"):
            return self._json({"yol": "", "ust": None, "ad": "Bilgisayar", "ogeler": yerler(),
                               "varsayilan": varsayilan_klasor()})
        klasor = yol_dogrula(q["yol"])
        if not os.path.isdir(klasor):
            raise Hata(404, "Klasör bulunamadı")
        try:
            ogeler = listele(klasor)
        except OSError:  # izin yok, bu arada silindi, çevrimdışı OneDrive…: cevapsız kalmasın
            raise Hata(403, "Bu klasör açılamıyor")
        ust = os.path.dirname(klasor)
        self._json({"yol": klasor, "ust": "" if ust == klasor else ust,
                    "ad": os.path.basename(klasor) or klasor, "ogeler": ogeler})

    def _son(self, q):
        ogeler, kesik = son_dosyalar(son_kokleri())
        self._json({"yol": "", "ust": None, "ad": "Son dosyalar", "ogeler": ogeler, "kesik": kesik})

    def _ara(self, q):
        sorgu = (q.get("q") or "").strip()
        if len(sorgu) < 2 or len(sorgu) > 100:
            raise Hata(400, "En az 2 harf yazın")
        if q.get("yol"):
            kokler = [yol_dogrula(q["yol"])]
            if not os.path.isdir(kokler[0]):
                raise Hata(404, "Klasör bulunamadı")
        else:  # ilk ekran: Masaüstü, Belgeler, İndirilenler, Resimler (bütün disk değil)
            kokler = [y["yol"] for y in ev_yerleri()]
        ogeler, kesik = ara(kokler, sorgu)
        self._json({"yol": "", "ust": None, "ad": "Arama", "ogeler": ogeler, "kesik": kesik})

    def _bekleyen(self, q):
        """Bilgisayardan telefona gönderilenler: telefon açılınca bunları kendiliğinden alır."""
        ogeler = []
        for y in telefona_oku():
            try:
                g = yol_dogrula(y)
                st = os.stat(g)
            except (Hata, OSError):
                continue
            dizin = stat.S_ISDIR(st.st_mode)
            ogeler.append({"ad": os.path.basename(g), "yol": g, "klasor": dizin,
                           "boyut": 0 if dizin else st.st_size, "tarih": int(st.st_mtime)})
        self._json({"ogeler": ogeler})

    def _bekleyen_sil(self, q):
        """Telefon sıraya aldı: listeden düşer."""
        y = os.path.normcase(q.get("yol", ""))
        with _telefona_kilit():
            telefona_yaz([v for v in telefona_oku() if os.path.normcase(v) != y])
        self._json({})

    def _onizleme(self, q):
        yol = yol_dogrula(q.get("yol", ""))
        if not os.path.isfile(yol):
            raise Hata(404, "Dosya bulunamadı")
        if os.path.splitext(yol)[1].lower() not in ONIZLEME_UZANTI:
            raise Hata(404, "Önizleme yok")
        try:
            boyut = max(32, min(2048, int(q.get("boyut", "256"))))
        except ValueError:
            raise Hata(400, "Geçersiz boyut")
        # takılan bir küçük resim eklentisi sırayı tutarsa istekler sonsuza dek birikmesin
        if not _onizleme_sirasi.acquire(timeout=ONIZLEME_BEKLE):
            _onizleme_takildi()
            raise Hata(503, "Önizleme sırası dolu")  # telefon bunu geçici sayar, sonra yine dener
        _onizleme_takilma[0] = 0
        try:
            if self._istemci_gitti():  # sırayı beklerken telefon vazgeçti (kaydırıp geçti): boşuna çözülmesin
                raise ConnectionError("istemci gitti")
            jpeg = onizleme(yol, boyut)
        finally:
            _onizleme_sirasi.release()
        if not jpeg:
            raise Hata(404, "Önizleme yok")
        self._gonder(200, jpeg, "image/jpeg")

    def _indir(self, q):
        """Dosya olduğu gibi gider. X-SHA256: telefon aldığını bununla karşılaştırır.
        Range: bağlantı koparsa kaldığı yerden devam (iPhone arka plan indirmesi kullanır)."""
        yol = yol_dogrula(q.get("yol", ""))
        if not os.path.isfile(yol):
            raise Hata(404, "Dosya bulunamadı")
        try:
            f = open(yol, "rb")
        except OSError:  # kilitli, çevrimdışı OneDrive dosyası, uygulama kısayolu…: cevapsız kalmasın
            raise Hata(403, "Dosya açılamıyor (başka programda açık olabilir)")
        with f:
            st = os.fstat(f.fileno())
            try:
                ozet = dosya_ozeti(yol, st)
            except OSError:  # bir kısmı başka programca kilitli: cevapsız kapanırsa telefon dakikalarca dener
                raise Hata(403, "Dosya okunamıyor (başka programda açık olabilir)")
            if os.stat(yol).st_mtime_ns != st.st_mtime_ns:
                raise Hata(409, "Dosya şu an değişiyor, biraz sonra deneyin")
            etiket, toplam = f'"{st.st_size:x}-{st.st_mtime_ns:x}"', st.st_size
            bas, son, kod = 0, toplam - 1, 200
            aralik = self.headers.get("Range")
            if aralik and self.headers.get("If-Range", etiket) == etiket:
                m = re.fullmatch(r"bytes=(\d+)-(\d*)", aralik.strip())
                if not m or int(m[1]) >= toplam:
                    raise Hata(416, "Geçersiz aralık")
                bas, son, kod = int(m[1]), min(int(m[2]), toplam - 1) if m[2] else toplam - 1, 206
                if son < bas:
                    raise Hata(416, "Geçersiz aralık")
            ad = os.path.basename(yol)
            self.send_response(kod)
            self.send_header("Content-Type", mimetypes.guess_type(ad)[0] or "application/octet-stream")
            self.send_header("Content-Length", str(son - bas + 1))
            if kod == 206:
                self.send_header("Content-Range", f"bytes {bas}-{son}/{toplam}")
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("ETag", etiket)
            self.send_header("X-SHA256", ozet)
            self.send_header("X-Tarih", repr(st.st_mtime))
            self.send_header("Content-Disposition", ek_basligi(ad))
            self.send_header("Content-Security-Policy", "sandbox")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            f.seek(bas)
            kalan = son - bas + 1
            while kalan > 0:
                parca = f.read(min(kalan, 1 << 20))
                if not parca:
                    break
                self.wfile.write(parca)
                kalan -= len(parca)
                uyanik()

    def _agac(self, q):
        """Klasördeki bütün dosyalar (alt klasörler dahil); iPhone klasörü dosya dosya, yapısını koruyarak indirir."""
        kok = yol_dogrula(q.get("yol", ""))
        if not os.path.isdir(kok):
            raise Hata(404, "Klasör bulunamadı")
        taban, dosyalar, atlanan = os.path.dirname(kok), [], [0]
        for yol in dolas(kok, atlanan):
            try:
                st = os.stat(yol)
            except OSError:
                atlanan[0] += 1
                continue
            dosyalar.append({"yol": yol, "goreli": os.path.relpath(yol, taban).replace("\\", "/"),
                             "boyut": st.st_size, "tarih": st.st_mtime})
            if len(dosyalar) > 50000:
                raise Hata(413, "Klasörde çok fazla dosya var")
        self._json({"dosyalar": dosyalar, "atlanan": atlanan[0]})

    def _govde_parcalari(self):
        """Yükleme gövdesi: Content-Length ile ya da parça parça (chunked) gelir."""
        if "chunked" in self.headers.get("Transfer-Encoding", "").lower():
            while True:
                satir = self.rfile.readline(100)
                if not satir:  # bağlantı kapandı: kopma sayılır, yazılan kısım kalır (400 sayılıp silinmesin)
                    raise ConnectionError("yarım")
                try:
                    n = int(satir.split(b";")[0], 16)
                except ValueError:
                    raise Hata(400, "Geçersiz istek")
                if n == 0:
                    while self.rfile.readline(1000).strip():
                        pass  # son başlıklar
                    return
                while n > 0:
                    parca = self.rfile.read(min(n, 1 << 20))
                    if not parca:
                        raise ConnectionError("yarım")
                    n -= len(parca)
                    yield parca
                self.rfile.readline(10)
        try:
            kalan = int(self.headers.get("Content-Length", ""))
        except ValueError:
            raise Hata(411, "Uzunluk gerekli")
        while kalan > 0:
            parca = self.rfile.read(min(kalan, 1 << 20))
            if not parca:
                raise ConnectionError("yarım")
            kalan -= len(parca)
            yield parca

    def _yukleme_bilgisi(self, q):
        """Hedef klasör, temiz ad, parça kimliği, toplam boyut, başlangıç konumu ve beklenen özet."""
        klasor = yol_dogrula(q.get("klasor", ""))
        if any(_icinde(klasor, os.path.realpath(b)) for b in YAZMA_YASAK):
            raise Hata(403, "Bu klasöre telefondan dosya konamaz")
        if not os.path.isdir(klasor):
            if os.path.normcase(klasor) != os.path.normcase(varsayilan_klasor()):
                raise Hata(404, "Klasör bulunamadı")
            try:
                os.makedirs(klasor, exist_ok=True)
            except OSError as e:
                raise dosya_hatasi(e)
        ad = ad_sigdir(klasor, ad_temizle(q.get("ad")))
        if nokta_yasak(klasor, ad):
            raise Hata(403, "Bu klasöre telefondan dosya konamaz")
        if ad.lower().endswith((".lnk", ".url")):  # PC Kumanda masaüstündeki kısayolları telefondan açar
            raise Hata(403, "Kısayol dosyası gönderilemez")
        beklenen = (self.headers.get("X-SHA256") or "").lower()
        if not re.fullmatch(r"[0-9a-f]{64}", beklenen):
            raise Hata(400, "Özet eksik ya da geçersiz")
        parca = q.get("parca") or None
        if parca is not None and not re.fullmatch(r"[0-9a-f]{32}", parca):
            raise Hata(400, "Geçersiz istek")
        try:
            toplam = int(q["toplam"]) if "toplam" in q else None
            konum = int(q.get("konum", "0"))
        except ValueError:
            raise Hata(400, "Geçersiz istek")
        if (parca and toplam is None) or (toplam is not None and not 0 <= konum <= toplam):
            raise Hata(400, "Geçersiz istek")
        if toplam is not None and toplam > 0xFFFFFFFF and surucu_turu(klasor).upper() == "FAT32":
            raise Hata(413, "Bu sürücü (FAT32) 4 GB'tan büyük dosya almaz")  # telefon baştan öğrensin, 4 GB boşa gitmesin
        return klasor, ad, parca, toplam, konum, beklenen

    def _tarih(self):
        try:
            t = float(self.headers.get("X-Tarih", "nan"))
        except ValueError:
            return None
        return t if math.isfinite(t) and 0 < t < 4.1e9 else None  # bozuk tarih yok sayılır, dosya yine kaydedilir

    def _yukle(self, q):
        """Telefondan gelen dosya. Bütün dosyanın SHA-256'sı X-SHA256'ya eşit değilse kaydedilmez (422).
        parca + konum + toplam verilirse bağlantı koptuğunda yazılan kısım kalır; telefon /api/yukle/durum
        ile nerede kaldığını sorup oradan sürdürür. X-Tarih: dosyanın asıl tarihi PC'deki dosyaya yazılır."""
        klasor, ad, parca, toplam, konum, beklenen = self._yukleme_bilgisi(q)
        self.connection.settimeout(60)  # sessiz kopan yükleme parçayı 5 dk kilitlemesin; devamı durumla sürer
        kalici = parca is not None  # parçasız (tek seferde) gönderimde kopan yükleme silinir
        gecici = os.path.join(klasor, (parca or secrets.token_hex(16)) + PARCA)
        with _suren_kilidi:
            if gecici in _suren:
                raise Hata(409, "Bu dosya zaten gönderiliyor")
            _suren.add(gecici)
        try:
            mevcut = os.path.getsize(gecici) if os.path.exists(gecici) else 0
            if konum != mevcut:
                self.close_connection = True
                self._json({"konum": mevcut}, 409)
                return self._oyalan()
            if konum == 0:
                eski_parcalari_sil(klasor)
            if toplam is not None and toplam - konum > bos_yer(klasor):
                raise Hata(507, YER_YOK)
            ozet, yazilan = (hashlib.sha256() if konum == 0 else None), konum
            try:
                f = open(gecici, "ab")
                if konum == 0:
                    gizle(gecici)
            except OSError as e:
                raise dosya_hatasi(e)
            try:
                with f:
                    for p in self._govde_parcalari():
                        yazilan += len(p)
                        if toplam is not None and yazilan > toplam:
                            raise Hata(400, "Dosya beklenenden büyük geldi")
                        try:
                            f.write(p)
                        except OSError as e:
                            raise dosya_hatasi(e)
                        if ozet:
                            ozet.update(p)
                        uyanik()
                    if toplam is not None and yazilan < toplam:
                        return self._json({"konum": yazilan})  # bu parça alındı, devamı ayrı gelecek
                    try:
                        f.flush()
                        os.fsync(f.fileno())  # elektrik kesilse de "tamam" denen dosya diskte olsun
                    except OSError as e:
                        raise dosya_hatasi(e)
            except Hata:
                _sil(gecici)
                raise
            except OSError:  # bağlantı koptu: parçalı yüklemede yazılan kısım sonraki deneme için kalır
                if not kalici:
                    _sil(gecici)
                raise
            try:
                if ozet:
                    gercek = ozet.hexdigest()
                else:  # kaldığı yerden sürdü: bütün dosyanın özeti baştan çıkarılır
                    with open(gecici, "rb") as g:
                        gercek = hashlib.file_digest(g, "sha256").hexdigest()
                if gercek != beklenen:
                    _sil(gecici)
                    raise Hata(422, "Dosya bozuk geldi, yeniden gönderilmeli")
                son, zaten = self._tamamla(klasor, ad, gecici, yazilan, gercek)
            except OSError as e:
                raise dosya_hatasi(e)
        finally:
            with _suren_kilidi:
                _suren.discard(gecici)
        self._json({"ad": son, "sha256": gercek, "zatenVar": zaten, "konum": yazilan})

    def _tamamla(self, klasor, ad, gecici, boyut, gercek):
        """Özeti doğrulanmış yarım dosya yerine konur. Döner: son ad, aynısı zaten var mıydı."""
        tarih = self._tarih()
        if tarih is not None:
            try:
                os.utime(gecici, (tarih, tarih))
            except OSError:
                pass  # sürücü bu tarihi tutamıyor (FAT: 1980 öncesi): dosya yine kaydedilir
        son = ayni_dosya(klasor, ad, boyut, gercek)
        if son is not None:  # yeniden deneme: aynısı zaten var, ikinci kopya yapılmaz
            _sil(gecici)
            return son, True
        while True:  # aynı adda başka dosya varsa üstüne yazmaz: "ad (1).uzantı"
            son = benzersiz(klasor, ad)
            try:
                gizle(gecici, False)
                os.rename(gecici, os.path.join(klasor, son))
                return son, False
            except FileExistsError:
                continue

    def _yukle_durum(self, q):
        """Kopan yükleme nerede kaldı. Dosya zaten tamamlandıysa (cevabı yolda kaybolduysa) onu söyler."""
        klasor, ad, parca, toplam, _, beklenen = self._yukleme_bilgisi(q)
        if not parca:
            raise Hata(400, "Geçersiz istek")
        gecici = os.path.join(klasor, parca + PARCA)
        mevcut = os.path.getsize(gecici) if os.path.exists(gecici) else 0
        yazma_dene(klasor, parca)
        if mevcut > toplam:  # dosya telefonda değişip küçülmüş (fotoğraf düzenlendi): yarım dosya işe yaramaz
            with _suren_kilidi:
                if gecici not in _suren:
                    try:
                        os.remove(gecici)
                        mevcut = 0
                    except OSError:
                        pass
        if mevcut == 0:
            var = ayni_dosya(klasor, ad, toplam, beklenen)
            if var:
                return self._json({"konum": toplam, "ad": var, "sha256": beklenen, "zatenVar": True})
        elif mevcut == toplam:  # bütün baytlar gelmiş, cevap yolda kaybolmuş: telefon boş gönderim yapmasın
            sonuc = self._yarimi_bitir(klasor, ad, gecici, toplam, beklenen)
            if sonuc:
                return self._json(sonuc)
            mevcut = os.path.getsize(gecici) if os.path.exists(gecici) else 0
        if toplam - mevcut > bos_yer(klasor):
            raise Hata(507, YER_YOK)
        self._json({"konum": mevcut})

    def _yarimi_bitir(self, klasor, ad, gecici, toplam, beklenen):
        """Tam boydaki yarım dosya: özeti tutuyorsa yerine konur; tutmuyorsa silinir, baştan gönderilir."""
        with _suren_kilidi:
            if gecici in _suren:
                return None  # şu an yazılıyor; telefon konumu öğrenir, birazdan yeniden sorar
            _suren.add(gecici)
        try:
            if not os.path.exists(gecici) or os.path.getsize(gecici) != toplam:
                return None
            with open(gecici, "rb") as g:
                gercek = hashlib.file_digest(g, "sha256").hexdigest()
            if gercek != beklenen:
                _sil(gecici)
                return None
            son, zaten = self._tamamla(klasor, ad, gecici, toplam, gercek)
            return {"ad": son, "sha256": gercek, "zatenVar": zaten, "konum": toplam}
        except OSError as e:
            raise dosya_hatasi(e)
        finally:
            with _suren_kilidi:
                _suren.discard(gecici)

    def _parca_sil(self, q):
        """Telefon vazgeçti (Temizle): bilgisayarda bekleyen yarım dosyası silinir. Yalnız yarım dosyalar silinebilir."""
        klasor = yol_dogrula(q.get("klasor", ""))
        if not re.fullmatch(r"[0-9a-f]{32}", q.get("parca", "")):
            raise Hata(400, "Geçersiz istek")
        gecici = os.path.join(klasor, q["parca"] + PARCA)
        with _suren_kilidi:  # kilit içinde: silinirken aynı parçaya yazma başlamasın
            if gecici in _suren:
                raise Hata(409, "Bu dosya şu an gönderiliyor")
            _sil(gecici)
        self._json({"tamam": True})


def _hata_yaz(mesaj=None):
    try:
        os.makedirs(VERI, exist_ok=True)
        kayit = os.path.join(VERI, "hata.log")
        if os.path.exists(kayit) and os.path.getsize(kayit) > 1 << 20:  # sınırsız büyümesin
            os.replace(kayit, os.path.join(VERI, "hata.eski.log"))
        with open(kayit, "a", encoding="utf-8") as f:
            f.write(time.strftime("%Y-%m-%d %H:%M:%S ") + (mesaj or traceback.format_exc()) + "\n")
    except OSError:
        pass


def _kapi_acik(kapi):
    try:
        socket.create_connection(("127.0.0.1", kapi), timeout=2).close()
        return True
    except OSError:
        return False


def bekci(komut, kapi, bekle=5):
    """Sunucu ayrı süreçte çalışır; çökerse (ör. bir küçük resim eklentisi süreci düşürürse) birkaç saniye
    sonra yeniden açılır. Kapıda başka bir kopya cevap veriyorsa çıkar."""
    onceki = None
    while True:
        bas = time.monotonic()
        kod = subprocess.call(komut, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        if kod == ZATEN and _kapi_acik(kapi):
            return
        uzun = time.monotonic() - bas > 60
        if kod != onceki or uzun:  # hemen ölüp duruyorsa hata.log her seferinde büyümesin
            _hata_yaz(f"Sunucu durdu (kod {kod}), yeniden açılıyor")
        onceki = kod
        time.sleep(bekle if uzun else bekle * 6)  # hemen ölüyorsa daha seyrek dene


def pin_penceresi():
    import tkinter as tk
    from tkinter import messagebox, simpledialog

    kok = tk.Tk()
    kok.withdraw()
    pin = simpledialog.askstring("Dosya Aktar", "Telefon için yeni PIN (4–8 rakam):", show="•", parent=kok)
    if pin is None:
        return
    if not re.fullmatch(r"\d{4,8}", pin):
        messagebox.showerror("Dosya Aktar", "PIN 4–8 rakam olmalı.", parent=kok)
        return
    if simpledialog.askstring("Dosya Aktar", "PIN'i tekrar yazın:", show="•", parent=kok) != pin:
        messagebox.showerror("Dosya Aktar", "İki PIN aynı değil.", parent=kok)
        return
    Depo(os.path.join(VERI, "ayar.json")).pin_koy(pin)
    messagebox.showinfo("Dosya Aktar", "PIN kaydedildi. Telefonda Dosya Aktar uygulamasını açıp girin.", parent=kok)


def main():
    if "--pin" in sys.argv:
        return pin_penceresi()
    if "--telefona" in sys.argv:
        try:
            reddedilen = telefona_ekle(sys.argv[sys.argv.index("--telefona") + 1:])
            mesaj = f"{reddedilen} öğe telefona gönderilemez (ağ sürücüsü ya da program klasörü)." if reddedilen else ""
        except OSError:
            mesaj = "Şu an eklenemedi, birazdan yeniden deneyin."
        if mesaj and os.name == "nt":  # pythonw: konsol yok, öne gelen kısa pencereyle söylenir
            ctypes.windll.user32.MessageBoxW(0, mesaj, "Dosya Aktar", 0x30 | 0x10000 | 0x40000)
        return 0
    kapi = int(sys.argv[sys.argv.index("--kapi") + 1]) if "--kapi" in sys.argv else KAPI
    if "--cocuk" not in sys.argv:
        return bekci([sys.executable, os.path.abspath(__file__), "--cocuk", "--kapi", str(kapi)], kapi)
    try:
        sunucu = Sunucu(("127.0.0.1", kapi), Depo(os.path.join(VERI, "ayar.json")))
    except OSError:
        sys.exit(ZATEN)
    eski_parcalari_sil(varsayilan_klasor())  # o klasöre bir daha yükleme gelmese de eski yarımlar kalmasın
    try:
        sunucu.serve_forever()
    except Exception:
        _hata_yaz()  # sebep kaybolmasın; bekçi yeniden açar
        raise


if __name__ == "__main__":
    main()
