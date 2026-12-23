# Dosya Aktar kurulumu: Windows açılınca başlar, Masaüstüne "Dosya Aktar PIN" kısayolu ve sağ tık "Gönder" menüsüne "Telefon" koyar,
# programı başlatır ve Tailscale'de yayınlar (bu son adım yönetici izni ister, "Evet" deyin).
$ErrorActionPreference = "Stop"
$klasor = $PSScriptRoot
$pyw = (Get-Command pythonw).Source
$ws = New-Object -ComObject WScript.Shell
function Kisayol($yol, $arg) {
    $k = $ws.CreateShortcut($yol)
    $k.TargetPath = $pyw
    $k.Arguments = $arg
    $k.WorkingDirectory = $klasor
    $k.Save()
}
$aktar = "`"$klasor\aktar.py`""
Kisayol "$([Environment]::GetFolderPath('Startup'))\Dosya Aktar.lnk" $aktar
Kisayol "$([Environment]::GetFolderPath('Desktop'))\Dosya Aktar PIN.lnk" "$aktar --pin"
# Gezgin'de sağ tık → Gönder → Telefon: telefon açılınca kendiliğinden alır
Kisayol "$([Environment]::GetFolderPath('SendTo'))\Telefon (Dosya Aktar).lnk" "$aktar --telefona"
Start-Process $pyw -ArgumentList $aktar -WorkingDirectory $klasor
Start-Process "C:\Program Files\Tailscale\tailscale.exe" -Verb RunAs -WindowStyle Hidden `
    -ArgumentList "serve --bg --https=8797 http://127.0.0.1:8797"
"Kuruldu. Masaüstündeki 'Dosya Aktar PIN' ile PIN belirleyin."
