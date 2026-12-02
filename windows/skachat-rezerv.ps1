# Забирает новые резервные копии с Яндекс Диска (папка «Приложения/Резерв») в
# папку «Резерв» на рабочем столе. Запускается планировщиком Windows при входе в систему
# и раз в день; вручную — двойным щелчком по «Скачать резерв сейчас» на рабочем столе.
# Журнал: %LOCALAPPDATA%\rezerv\zhurnal.txt
Import-Module (Join-Path $PSScriptRoot 'Rezerv.psm1') -Force
$paths = Get-RezervPaths
New-Item -ItemType Directory -Force -Path $paths.AppDir | Out-Null

try {
    $credential = Get-RezervCredential
    Write-RezervLog 'Начинаю скачивание копий'
    $stats = Sync-RezervFolder -RemotePath (Get-RezervRemoteFolder) -LocalPath $paths.Target -Credential $credential
    Write-RezervLog "Скачано файлов: $($stats.Downloaded), не скачалось: $($stats.Failed). Папка: $($paths.Target)"
    if ($stats.Failed -gt 0) { exit 1 }
    Send-RezervMark -Credential $credential
    exit 0
} catch {
    Write-RezervLog "ОШИБКА: $($_.Exception.Message) | $($_.ScriptStackTrace -replace '\r?\n', ' <- ')"
    exit 1
}
