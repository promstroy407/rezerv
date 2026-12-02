# Установка скачивания резервных копий на компьютер владельца. Запуск:
#   powershell -ExecutionPolicy Bypass -File ustanovit.ps1
# Спрашивает логин Яндекса и пароль приложения «Файлы», проверяет их, хранит
# пароль зашифрованным средствами Windows и создаёт задачу в планировщике:
# при входе в систему (через 5 минут) и каждый день в 13:00.
# Повторный запуск безопасен: можно сменить пароль.
[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z0-9._@-]{1,100}$')]
    [string]$Login = 'elektrostroymariyel'
)

$ErrorActionPreference = 'Stop'
$source = $PSScriptRoot
Import-Module (Join-Path $source 'Rezerv.psm1') -Force
$paths = Get-RezervPaths
New-Item -ItemType Directory -Force -Path $paths.AppDir | Out-Null

Write-Output '==> Копирую программу'
foreach ($name in 'Rezerv.psm1', 'skachat-rezerv.ps1') {
    Copy-Item -Path (Join-Path $source $name) -Destination (Join-Path $paths.AppDir $name) -Force
}

Write-Output '==> Доступ к Яндекс Диску'
$keep = $false
if ((Test-Path $paths.ConfigFile) -and (Test-Path $paths.CredFile)) {
    $keep = (Read-Host 'Пароль уже сохранён. Ввести новый? [д/Н]') -notmatch '^(д|Д|да|Да|y|Y)$'
}
if ($keep) {
    Write-Output 'Оставляю сохранённый пароль.'
} else {
    Write-Output 'Нужен пароль приложения: id.yandex.ru -> Безопасность -> Пароли приложений -> Файлы (WebDAV).'
    $answer = Read-Host "Логин Яндекса [$Login]"
    if ($answer -ne '') {
        if ($answer -notmatch '^[A-Za-z0-9._@-]{1,100}$') { throw 'Логин — латиница, цифры, точка, дефис' }
        $Login = $answer
    }
    $secure = Read-Host 'Пароль приложения (ввод не виден)' -AsSecureString
    $credential = New-Object pscredential($Login, $secure)
    try {
        Get-DavListing -Path '/' -Credential $credential | Out-Null
    } catch {
        throw "Яндекс Диск не принял логин или пароль приложения: $($_.Exception.Message)"
    }
    @{ Login = $Login } | ConvertTo-Json | Set-Content -Path $paths.ConfigFile -Encoding UTF8
    $secure | ConvertFrom-SecureString | Set-Content -Path $paths.CredFile
    Write-Output 'Доступ проверен, пароль сохранён (зашифрован Windows).'
}

# Раньше копии лежали в C:\Users\<вы>\Резерв — переносим на рабочий стол.
if ((Test-Path -LiteralPath $paths.OldTarget) -and -not (Test-Path -LiteralPath $paths.Target)) {
    Move-Item -LiteralPath $paths.OldTarget -Destination $paths.Target
    Write-Output "Папка с копиями перенесена: $($paths.Target)"
}

Write-Output '==> Задача в планировщике'
$script = Join-Path $paths.AppDir 'skachat-rezerv.ps1'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`""
$atLogon = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$atLogon.Delay = 'PT5M'
$daily = New-ScheduledTaskTrigger -Daily -At '13:00'
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -RunOnlyIfNetworkAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Hours 3) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName 'Резерв — скачать копии' -Action $action -Trigger $atLogon, $daily `
    -Settings $settings -Description 'Скачивает резервные копии проектов с Яндекс Диска в папку Резерв' -Force | Out-Null
Write-Output 'Задача «Резерв — скачать копии» создана.'

Write-Output '==> Ярлык на рабочем столе'
$shell = New-Object -ComObject WScript.Shell
$link = $shell.CreateShortcut((Join-Path ([Environment]::GetFolderPath('Desktop')) 'Скачать резерв сейчас.lnk'))
$link.TargetPath = 'powershell.exe'
$link.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$script`""
$link.Save()

Write-Output '==> Первое скачивание'
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script
Write-Output "Готово. Копии — в папке $($paths.Target)"
