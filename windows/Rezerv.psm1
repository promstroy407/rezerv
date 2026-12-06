# Скачивание резервных копий с Яндекс Диска на компьютер владельца.
# Программа Диска для Windows без подписки не синхронизирует файлы, поэтому
# копии забираем сами по WebDAV — тем же способом, каким их кладут серверы.
# Совместимо с Windows PowerShell 5.1 (Windows 11 без доустановки).

Set-StrictMode -Version 3.0

$script:DavRoot = 'https://webdav.yandex.ru'
# Папка приложения «Резерв» на Диске: туда кладут копии серверы (через API Диска).
$script:RemoteFolder = '/Приложения/Резерв'

function Get-RezervPaths {
    [CmdletBinding()]
    param()
    # Пути считаются при вызове, а не при загрузке модуля: тесты идут и не на Windows.
    $appDir = Join-Path $env:LOCALAPPDATA 'rezerv'
    $desktop = [Environment]::GetFolderPath('Desktop')
    if ([string]::IsNullOrEmpty($desktop)) { $desktop = $env:USERPROFILE }
    [pscustomobject]@{
        AppDir     = $appDir
        ConfigFile = Join-Path $appDir 'nastroyki.json'
        CredFile   = Join-Path $appDir 'disk.parol'
        # Пароль копий (тот же, что на серверах), зашифрован Windows (DPAPI).
        CopyPassFile = Join-Path $appDir 'kopii.parol'
        LogFile    = Join-Path $appDir 'zhurnal.txt'
        # Папка на рабочем столе — решение владельца 02.12.2026.
        Target     = Join-Path $desktop 'Резерв'
        OldTarget  = Join-Path $env:USERPROFILE 'Резерв'
    }
}

function Write-RezervLog {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Message)
    $paths = Get-RezervPaths
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    # Write-Host, а не Write-Output: строка журнала не должна попасть в результат функций.
    Write-Host $line
    Add-Content -Path $paths.LogFile -Value $line -Encoding UTF8
    # Журнал не растёт бесконечно: оставляем последние 2000 строк.
    $all = @(Get-Content -Path $paths.LogFile -Encoding UTF8)
    if ($all.Count -gt 2500) {
        $all[-2000..-1] | Set-Content -Path $paths.LogFile -Encoding UTF8
    }
}

# Путь на Диске → адрес: каждую часть кодируем отдельно (русские буквы, пробелы).
function ConvertTo-DavUrl {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidatePattern('^/')][string]$Path)
    $parts = $Path.Split('/') | ForEach-Object { [Uri]::EscapeDataString($_) }
    return $script:DavRoot + ($parts -join '/')
}

# Разбирает ответ PROPFIND. Возвращает содержимое папки (без самой папки).
function ConvertFrom-DavXml {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Xml,
        [Parameter(Mandatory)][ValidatePattern('^/')][string]$FolderPath
    )
    $doc = New-Object System.Xml.XmlDocument
    $doc.LoadXml($Xml)
    $ns = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
    $ns.AddNamespace('d', 'DAV:')
    $self = $FolderPath.TrimEnd('/')
    foreach ($response in $doc.SelectNodes('//d:response', $ns)) {
        $href = [Uri]::UnescapeDataString($response.SelectSingleNode('d:href', $ns).InnerText).TrimEnd('/')
        if ($href -eq $self) { continue }
        $isFolder = $null -ne $response.SelectSingleNode('.//d:resourcetype/d:collection', $ns)
        $sizeNode = $response.SelectSingleNode('.//d:getcontentlength', $ns)
        $dateNode = $response.SelectSingleNode('.//d:getlastmodified', $ns)
        $size = 0L
        if ($null -ne $sizeNode -and $sizeNode.InnerText -ne '') { $size = [long]$sizeNode.InnerText }
        $modified = [datetime]::MinValue
        if ($null -ne $dateNode -and $dateNode.InnerText -ne '') {
            $modified = [datetime]::Parse($dateNode.InnerText, [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
        }
        [pscustomobject]@{
            Name     = $href.Substring($href.LastIndexOf('/') + 1)
            Path     = $href
            IsFolder = $isFolder
            Size     = $size
            Modified = $modified
        }
    }
}

# Нужно ли скачивать файл: его нет, другой размер или другое время изменения.
function Test-NeedsDownload {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Remote,
        [Parameter(Mandatory)][string]$LocalPath
    )
    if (-not (Test-Path -LiteralPath $LocalPath -PathType Leaf)) { return $true }
    $local = Get-Item -LiteralPath $LocalPath
    if ($local.Length -ne $Remote.Size) { return $true }
    return [math]::Abs(($local.LastWriteTimeUtc - $Remote.Modified).TotalSeconds) -gt 2
}

function New-DavRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][ValidateSet('PROPFIND', 'GET', 'PUT', 'MKCOL')][string]$Method,
        [Parameter(Mandatory)][pscredential]$Credential
    )
    $request = [System.Net.HttpWebRequest]::Create($Url)
    $request.Method = $Method
    $request.Timeout = 600000
    $request.ReadWriteTimeout = 600000
    $pair = '{0}:{1}' -f $Credential.UserName, $Credential.GetNetworkCredential().Password
    $request.Headers['Authorization'] = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pair))
    return $request
}

function Get-DavListing {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidatePattern('^/')][string]$Path,
        [Parameter(Mandatory)][pscredential]$Credential
    )
    $folder = $Path.TrimEnd('/')
    $url = $script:DavRoot + '/'
    if ($folder -ne '') { $url = (ConvertTo-DavUrl -Path $folder) + '/' }
    $request = New-DavRequest -Url $url -Method PROPFIND -Credential $Credential
    $request.Headers['Depth'] = '1'
    $response = $request.GetResponse()
    try {
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [Text.Encoding]::UTF8)
        $xml = $reader.ReadToEnd()
    } finally {
        $response.Close()
    }
    ConvertFrom-DavXml -Xml $xml -FolderPath $Path
}

# Скачивает под временным именем и переименовывает: оборванная загрузка
# не испортит прошлую хорошую копию.
function Save-DavFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Remote,
        [Parameter(Mandatory)][string]$LocalPath,
        [Parameter(Mandatory)][pscredential]$Credential
    )
    $temp = $LocalPath + '.zagruzka'
    $response = (New-DavRequest -Url (ConvertTo-DavUrl -Path $Remote.Path) -Method GET -Credential $Credential).GetResponse()
    try {
        $stream = $response.GetResponseStream()
        $file = [System.IO.File]::Create($temp)
        try { $stream.CopyTo($file) } finally { $file.Close() }
    } finally {
        $response.Close()
    }
    Move-Item -LiteralPath $temp -Destination $LocalPath -Force
    (Get-Item -LiteralPath $LocalPath).LastWriteTimeUtc = $Remote.Modified
}

# Скачивает новое и изменившееся из папки на Диске в локальную, со вложенными.
# Ничего не удаляет на компьютере: старые копии остаются, пока владелец не уберёт сам.
function Sync-RezervFolder {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidatePattern('^/')][string]$RemotePath,
        [Parameter(Mandatory)][string]$LocalPath,
        [Parameter(Mandatory)][pscredential]$Credential
    )
    $stats = [pscustomobject]@{ Downloaded = 0; Failed = 0 }
    New-Item -ItemType Directory -Force -Path $LocalPath | Out-Null
    foreach ($item in Get-DavListing -Path $RemotePath -Credential $Credential) {
        if ($item.Name -like '*.zagruzka') { continue }
        $target = Join-Path $LocalPath $item.Name
        if ($item.IsFolder) {
            $inner = Sync-RezervFolder -RemotePath $item.Path -LocalPath $target -Credential $Credential
            $stats.Downloaded += $inner.Downloaded
            $stats.Failed += $inner.Failed
            continue
        }
        if (-not (Test-NeedsDownload -Remote $item -LocalPath $target)) { continue }
        try {
            Save-DavFile -Remote $item -LocalPath $target -Credential $Credential
            $stats.Downloaded++
        } catch {
            Write-RezervLog "Не скачался $($item.Path): $($_.Exception.Message)"
            $stats.Failed++
        }
    }
    return $stats
}

# Отметка на Диске: компьютер получил копии. Сторож на сервере сайта
# напишет письмо, если компьютер не забирал копии дольше 7 дней.
function Send-RezervMark {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscredential]$Credential)
    $folder = $script:RemoteFolder + '/kompyuter'
    try {
        (New-DavRequest -Url ((ConvertTo-DavUrl -Path $folder) + '/') -Method MKCOL -Credential $Credential).GetResponse().Close()
    } catch [System.Net.WebException] {
        # 405 — папка уже есть.
        if ($null -eq $_.Exception.Response -or [int]$_.Exception.Response.StatusCode -ne 405) { throw }
    }
    $marks = @{ 'posledniy-uspeh.txt' = (Get-Date -Format 'yyyy-MM-ddTHH:mm:sszzz'); 'max-chasov.txt' = '168' }
    foreach ($name in $marks.Keys) {
        $bytes = [Text.Encoding]::UTF8.GetBytes($marks[$name] + "`n")
        $request = New-DavRequest -Url (ConvertTo-DavUrl -Path "$folder/$name") -Method PUT -Credential $Credential
        $request.ContentLength = $bytes.Length
        $body = $request.GetRequestStream()
        try { $body.Write($bytes, 0, $bytes.Length) } finally { $body.Close() }
        $request.GetResponse().Close()
    }
}

function Get-RezervCredential {
    [CmdletBinding()]
    [OutputType([pscredential])]
    param()
    $paths = Get-RezervPaths
    if (-not (Test-Path $paths.ConfigFile) -or -not (Test-Path $paths.CredFile)) {
        throw 'Резерв на компьютере не настроен: запустите ustanovit.ps1'
    }
    $config = Get-Content -Path $paths.ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
    # Пароль зашифрован средствами Windows (DPAPI): прочитать его может только
    # эта учётная запись на этом компьютере.
    # Trim: Set-Content дописывает перевод строки, а ConvertTo-SecureString его не принимает.
    $secure = ConvertTo-SecureString -String (Get-Content -Path $paths.CredFile -Raw).Trim()
    return New-Object pscredential($config.Login, $secure)
}

# ---------- Расшифровка копий на компьютере (решение владельца 06.12.2026) ----------
# На Диске копии остаются зашифрованными. На компьютере рядом с каждым .enc
# кладётся открытый файл (имя без .enc), чтобы любой агент развернул проекты
# из папки «Резерв» без пароля.
# Формат — как у openssl enc -aes-256-cbc -pbkdf2 -iter 200000 на серверах:
# «Salted__», 8 байт соли, затем AES-256-CBC; ключ и IV — PBKDF2-SHA256 из пароля.
$script:Iterations = 200000
$script:PasswordCheckName = 'proverka-parolya.enc'
$script:PasswordCheckText = 'rezerv: parol verniy'

function Unprotect-RezervFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][securestring]$Password
    )
    $temp = $Destination + '.rasshifrovka'
    $source = [System.IO.File]::OpenRead($Path)
    try {
        $head = New-Object byte[] 16
        $read = $source.Read($head, 0, 16)
        if ($read -ne 16 -or [Text.Encoding]::ASCII.GetString($head, 0, 8) -ne 'Salted__') {
            throw "Файл $Path не похож на копию «Резерва»: нет заголовка шифрования"
        }
        $salt = New-Object byte[] 8
        [Array]::Copy($head, 8, $salt, 0, 8)
        $plain = (New-Object pscredential('kopii', $Password)).GetNetworkCredential().Password
        $derive = New-Object System.Security.Cryptography.Rfc2898DeriveBytes(
            [Text.Encoding]::UTF8.GetBytes($plain), $salt, $script:Iterations,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        $material = $derive.GetBytes(48)
        $key = New-Object byte[] 32
        $iv = New-Object byte[] 16
        [Array]::Copy($material, 0, $key, 0, 32)
        [Array]::Copy($material, 32, $iv, 0, 16)
        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
        $crypto = New-Object System.Security.Cryptography.CryptoStream($source, $aes.CreateDecryptor($key, $iv),
            [System.Security.Cryptography.CryptoStreamMode]::Read)
        $target = [System.IO.File]::Create($temp)
        try {
            $crypto.CopyTo($target)
        } catch [System.Security.Cryptography.CryptographicException] {
            throw "Не расшифровать $Path`: пароль копий не подошёл или файл повреждён"
        } finally {
            $target.Close()
        }
    } catch {
        Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue
        throw
    } finally {
        $source.Close()
    }
    Move-Item -LiteralPath $temp -Destination $Destination -Force
    (Get-Item -LiteralPath $Destination).LastWriteTimeUtc = (Get-Item -LiteralPath $Path).LastWriteTimeUtc
}

# Подходит ли пароль: проверочный файл с Диска должен расшифроваться в известный текст.
function Test-RezervPassword {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$CheckFile,
        [Parameter(Mandatory)][securestring]$Password
    )
    $out = $CheckFile + '.proverka'
    try {
        Unprotect-RezervFile -Path $CheckFile -Destination $out -Password $Password
        $text = [System.IO.File]::ReadAllText($out, [Text.Encoding]::UTF8)
        return $text -eq $script:PasswordCheckText
    } catch {
        return $false
    } finally {
        Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue
    }
}

# Расшифровывает все новые и изменившиеся .enc в папке «Резерв» (со вложенными).
function Expand-RezervCopies {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$LocalPath,
        [Parameter(Mandatory)][securestring]$Password
    )
    $stats = [pscustomobject]@{ Opened = 0; Failed = 0 }
    if (-not (Test-Path -LiteralPath $LocalPath)) { return $stats }
    foreach ($file in Get-ChildItem -LiteralPath $LocalPath -Recurse -File -Filter '*.enc') {
        if ($file.Name -eq $script:PasswordCheckName) { continue }
        $open = $file.FullName.Substring(0, $file.FullName.Length - 4)
        if ((Test-Path -LiteralPath $open -PathType Leaf) -and
            (Get-Item -LiteralPath $open).LastWriteTimeUtc -eq $file.LastWriteTimeUtc) { continue }
        try {
            Unprotect-RezervFile -Path $file.FullName -Destination $open -Password $Password
            $stats.Opened++
        } catch {
            Write-RezervLog "Не расшифрован $($file.FullName): $($_.Exception.Message)"
            $stats.Failed++
        }
    }
    return $stats
}

# Пароль копий, сохранённый ustanovit.ps1; $null — если не сохранён.
function Get-RezervCopyPassword {
    [CmdletBinding()]
    [OutputType([securestring])]
    param()
    $paths = Get-RezervPaths
    if (-not (Test-Path -LiteralPath $paths.CopyPassFile)) { return $null }
    return ConvertTo-SecureString -String (Get-Content -Path $paths.CopyPassFile -Raw).Trim()
}

# Тот ли это аккаунт Яндекса: серверы кладут в папку копий kod и папки проектов.
function Test-RezervAccount {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Items)
    $names = @($Items | Where-Object { $_.IsFolder } | ForEach-Object { $_.Name })
    return ($names -contains 'kod') -and ($Items | Where-Object { $_.Name -eq $script:PasswordCheckName })
}

function Get-RezervRemoteFolder {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    return $script:RemoteFolder
}

Export-ModuleMember -Function Get-RezervRemoteFolder, Get-RezervPaths, Write-RezervLog, ConvertTo-DavUrl, ConvertFrom-DavXml,
    Test-NeedsDownload, Get-DavListing, Sync-RezervFolder, Send-RezervMark, Get-RezervCredential,
    Save-DavFile, Unprotect-RezervFile, Test-RezervPassword, Expand-RezervCopies, Get-RezervCopyPassword, Test-RezervAccount
