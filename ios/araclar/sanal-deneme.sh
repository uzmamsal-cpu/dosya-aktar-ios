#!/bin/bash
# Bulutta (GitHub Actions, Mac): deneme sunucusu (aynı aktar.py, HTTPS) + sanal iPhone'da testler + ekran görüntüleri.
# Uygulama sahte bir bilgisayar adıyla derlenir (iphone.yml); o ad bu Mac'e yönlendirilir.
set -uo pipefail
mkdir -p deneme
CIHAZ=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
d = json.load(sys.stdin)["devices"]
for k in sorted((k for k in d if ".iOS-" in k), key=lambda k: [int(x) for x in k.split(".iOS-")[1].split("-")], reverse=True):
    tel = [x for x in d[k] if x["name"].startswith("iPhone")]
    if tel: print(tel[0]["udid"]); break')
echo "Sanal iPhone: $CIHAZ"
# Takılan xcodebuild (bulut aksaklığı, deneme hiç başlamıyor) bütün saati yemesin: süre dolunca kapatılır
sureli() { perl -e 'alarm shift; exec @ARGV' "$@"; }
xcrun simctl boot "$CIHAZ"; xcrun simctl bootstatus "$CIHAZ" -b
# Bazen açılış yarıda kalıyor (bootstatus "Finished" ama cihaz yok sayılıyor): silinip bir kez daha açılır
if ! xcrun simctl list devices | grep "$CIHAZ" | grep -q Booted; then
  echo "Sanal iPhone açılmadı, silinip yeniden açılıyor"
  xcrun simctl shutdown "$CIHAZ"; xcrun simctl erase "$CIHAZ"; xcrun simctl boot "$CIHAZ"; xcrun simctl bootstatus "$CIHAZ" -b
fi

AD=bilgisayar.deneme.test
T=$(mktemp -d); OSSL="$(brew --prefix openssl@3)/bin/openssl"
$OSSL req -x509 -newkey rsa:2048 -nodes -keyout $T/ca.key -out $T/ca.pem -days 30 -subj "/CN=Deneme CA" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign"
$OSSL req -newkey rsa:2048 -nodes -keyout $T/srv.key -out $T/srv.csr -subj "/CN=$AD"
printf "subjectAltName=DNS:$AD\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n" > $T/ext.txt
$OSSL x509 -req -in $T/srv.csr -CA $T/ca.pem -CAkey $T/ca.key -CAcreateserial -out $T/srv.pem -days 30 -extfile $T/ext.txt
xcrun simctl keychain "$CIHAZ" add-root-cert $T/ca.pem
echo "127.0.0.1 $AD" | sudo tee -a /etc/hosts >/dev/null

python3 ios/araclar/deneme_sunucu.py $T/srv.pem $T/srv.key > deneme/sunucu.txt 2>&1 &
SUNUCU=$!
for i in $(seq 30); do curl -s --cacert $T/ca.pem -o /dev/null https://$AD:8797/ && break; sleep 1; done
curl -s --cacert $T/ca.pem -o /dev/null -w "sunucu: %{http_code}\n" https://$AD:8797/

# Fotoğraflar izni uygulama kurulduktan sonra verilebiliyor: önce derle + kur, izin ver, sonra dene
xcodebuild build-for-testing -project ios/DosyaAktar.xcodeproj -scheme DosyaAktar -destination "id=$CIHAZ" \
  -derivedDataPath build/sim -quiet || exit 1
xcrun simctl install "$CIHAZ" build/sim/Build/Products/Debug-iphonesimulator/DosyaAktar.app
xcrun simctl privacy "$CIHAZ" grant photos com.dosyaaktar.app
xcrun simctl privacy "$CIHAZ" grant photos-add com.dosyaaktar.app
# Yeni iOS'ta Fotoğraflar okuma izni simctl ile verilemiyor: arayüz denemesi izin penceresinde "Tam Erişim"e basar
# Bazen sınayıcı hiç açılmıyor (bulut aksaklığı): izin verilmeden fotoğraf testleri kırmızı olmasın, bir kez daha denenir
for KAC in 1 2; do
  sureli 420 xcodebuild test-without-building -project ios/DosyaAktar.xcodeproj -scheme DosyaAktar -destination "id=$CIHAZ" \
    -derivedDataPath build/sim -only-testing:DosyaAktarUITests/IzinTesti -resultBundlePath deneme/izin$KAC.xcresult \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 180 \
    2>&1 | tee deneme/izin.txt | grep --line-buffered -E "error:|Test Case|Executed"
  grep -q "testFotograflarIzni\]' passed" deneme/izin.txt && break
  echo "İzin denemesi olmadı ($KAC), sanal iPhone yeniden açılıp bir daha"
  xcrun simctl shutdown "$CIHAZ"; xcrun simctl boot "$CIHAZ"; xcrun simctl bootstatus "$CIHAZ" -b
done

# Takılan deneme en fazla 5 dk sürer (izin penceresi vb. yüzünden 45 dk beklenmesin)
sureli 900 xcodebuild test-without-building -project ios/DosyaAktar.xcodeproj -scheme DosyaAktar -destination "id=$CIHAZ" \
  -derivedDataPath build/sim -only-testing:DosyaAktarTests -resultBundlePath deneme/testler.xcresult \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 300 -maximum-test-execution-time-allowance 300 \
  2>&1 | tee deneme/testler.txt | grep --line-buffered -E "error:|Test Case|Executed|FOTOGRAF_DENEMESI|failed"
SONUC=${PIPESTATUS[0]}

# Küçük resimler ve önizleme ekranı (testlerin bıraktığı fotoğraflarla)
sureli 1080 xcodebuild test-without-building -project ios/DosyaAktar.xcodeproj -scheme DosyaAktar -destination "id=$CIHAZ" \
  -derivedDataPath build/sim -only-testing:DosyaAktarUITests/OnizlemeTesti -resultBundlePath deneme/onizleme.xcresult \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 720 -maximum-test-execution-time-allowance 720 \
  2>&1 | tee deneme/onizleme.txt | grep --line-buffered -E "error:|Test Case|Executed"
[ "${PIPESTATUS[0]}" -ne 0 ] && SONUC=1
xcrun xcresulttool export attachments --path deneme/onizleme.xcresult --output-path deneme/ekran || true

# Bilgisayardan gelen dosya + ilk ekran: fiyat.pdf sağ tık → Gönder → Telefon gibi listeye konur, uygulama açılınca iner
cp /tmp/dosya-aktar-deneme/belge.pdf /tmp/dosya-aktar-deneme/fiyat.pdf
python3 -c 'import aktar; print("eklenmeyen:", aktar.telefona_ekle(["/tmp/dosya-aktar-deneme/fiyat.pdf"]))'
sureli 420 xcodebuild test-without-building -project ios/DosyaAktar.xcodeproj -scheme DosyaAktar -destination "id=$CIHAZ" \
  -derivedDataPath build/sim -only-testing:DosyaAktarUITests/GelenTesti -resultBundlePath deneme/gelen.xcresult \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 300 -maximum-test-execution-time-allowance 300 \
  2>&1 | tee deneme/gelen.txt | grep --line-buffered -E "error:|Test Case|Executed"
[ "${PIPESTATUS[0]}" -ne 0 ] && SONUC=1
xcrun xcresulttool export attachments --path deneme/gelen.xcresult --output-path deneme/ekran-gelen || true

# Ekran görüntüleri (testten kalan uygulama sanal iPhone'da kurulu)
APP=com.dosyaaktar.app
SIMCTL_CHILD_DOSYA_AKTAR_CIKIS=1 xcrun simctl launch "$CIHAZ" $APP; sleep 6
xcrun simctl io "$CIHAZ" screenshot deneme/1-pin.png; xcrun simctl terminate "$CIHAZ" $APP
SIMCTL_CHILD_DOSYA_AKTAR_PIN=2468 xcrun simctl launch "$CIHAZ" $APP; sleep 6
xcrun simctl io "$CIHAZ" screenshot deneme/2-bilgisayar.png; xcrun simctl terminate "$CIHAZ" $APP
SIMCTL_CHILD_DOSYA_AKTAR_YOL=/tmp/dosya-aktar-deneme xcrun simctl launch "$CIHAZ" $APP; sleep 6
xcrun simctl io "$CIHAZ" screenshot deneme/3-klasor.png

kill $SUNUCU
echo "--- PC'ye gelenler"; ls -la /tmp/dosya-aktar-deneme
exit $SONUC
