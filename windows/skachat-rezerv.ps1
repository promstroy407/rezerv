# Забирает новые резервные копии с Яндекс Диска (папка «Приложения/Резерв») в
# папку «Резерв» на рабочем столе. Запускается планировщиком Windows при входе в систему
# и раз в день; вручную — двойным щелчком по «Скачать резерв сейчас» на рабочем столе.
# Рядом с каждым .enc кладёт открытый файл (без .enc) — решение владельца 06.12.2026.
# Журнал: %LOCALAPPDATA%\rezerv\zhurnal.txt
# Сначала — свежая версия программы с GitHub (как на серверах): владельцу
# не нужно ничего переустанавливать. Нет связи — работаем старой версией.
$raw = 'https://raw.githubusercontent.com/promstroy407/rezerv/main/windows'
foreach ($name in 'Rezerv.psm1', 'skachat-rezerv.ps1') {
    try {
        $temp = Join-Path $PSScriptRoot "$name.novyy"
        Invoke-WebRequest -Uri "$raw/$name" -OutFile $temp -UseBasicParsing -TimeoutSec 60
        if ((Get-Item $temp).Length -gt 0) { Move-Item -LiteralPath $temp -Destination (Join-Path $PSScriptRoot $name) -Force }
    } catch {
        Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue
    }
}
Import-Module (Join-Path $PSScriptRoot 'Rezerv.psm1') -Force
$paths = Get-RezervPaths
New-Item -ItemType Directory -Force -Path $paths.AppDir | Out-Null

try {
    $credential = Get-RezervCredential
    Write-RezervLog 'Начинаю скачивание копий'
    $stats = Sync-RezervFolder -RemotePath (Get-RezervRemoteFolder) -LocalPath $paths.Target -Credential $credential
    Write-RezervLog "Скачано файлов: $($stats.Downloaded), не скачалось: $($stats.Failed). Папка: $($paths.Target)"
    if ($stats.Failed -gt 0) { exit 1 }
    # Открытые копии рядом с зашифрованными — чтобы развернуть проекты без пароля.
    $password = Get-RezervCopyPassword
    if ($null -eq $password) {
        Write-RezervLog 'Пароль копий не сохранён — копии остаются только зашифрованными. Запустите ustanovit.ps1.'
    } else {
        $opened = Expand-RezervCopies -LocalPath $paths.Target -Password $password
        Write-RezervLog "Расшифровано файлов: $($opened.Opened), не расшифровалось: $($opened.Failed)"
        if ($opened.Failed -gt 0) { exit 1 }
    }
    Send-RezervMark -Credential $credential
    exit 0
} catch {
    Write-RezervLog "ОШИБКА: $($_.Exception.Message) | $($_.ScriptStackTrace -replace '\r?\n', ' <- ')"
    exit 1
}
