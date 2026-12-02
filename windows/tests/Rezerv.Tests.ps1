BeforeAll {
    Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'Rezerv.psm1') -Force
}

Describe 'ConvertTo-DavUrl' {
    It 'кодирует русские буквы и пробелы по частям пути' {
        ConvertTo-DavUrl -Path '/Резерв/КАК РАЗВЕРНУТЬ.txt' |
            Should -Be 'https://webdav.yandex.ru/%D0%A0%D0%B5%D0%B7%D0%B5%D1%80%D0%B2/%D0%9A%D0%90%D0%9A%20%D0%A0%D0%90%D0%97%D0%92%D0%95%D0%A0%D0%9D%D0%A3%D0%A2%D0%AC.txt'
    }
}

Describe 'ConvertFrom-DavXml' {
    BeforeAll {
        $xml = @'
<?xml version="1.0" encoding="utf-8"?>
<d:multistatus xmlns:d="DAV:">
 <d:response><d:href>/%D0%A0%D0%B5%D0%B7%D0%B5%D1%80%D0%B2/</d:href>
  <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response>
 <d:response><d:href>/%D0%A0%D0%B5%D0%B7%D0%B5%D1%80%D0%B2/es12/</d:href>
  <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype>
  <d:getlastmodified>Wed, 02 Dec 2026 01:15:00 GMT</d:getlastmodified></d:prop></d:propstat></d:response>
 <d:response><d:href>/%D0%A0%D0%B5%D0%B7%D0%B5%D1%80%D0%B2/%D0%9A%D0%90%D0%9A%20%D0%A0%D0%90%D0%97%D0%92%D0%95%D0%A0%D0%9D%D0%A3%D0%A2%D0%AC.txt</d:href>
  <d:propstat><d:prop><d:resourcetype/><d:getcontentlength>2048</d:getcontentlength>
  <d:getlastmodified>Wed, 02 Dec 2026 01:20:05 GMT</d:getlastmodified></d:prop></d:propstat></d:response>
</d:multistatus>
'@
        $items = @(ConvertFrom-DavXml -Xml $xml -FolderPath '/Резерв')
    }

    It 'пропускает саму папку' {
        $items.Count | Should -Be 2
    }

    It 'узнаёт папки' {
        ($items | Where-Object Name -EQ 'es12').IsFolder | Should -BeTrue
        ($items | Where-Object Name -EQ 'es12').Path | Should -Be '/Резерв/es12'
    }

    It 'читает имя, размер и время файла' {
        $file = $items | Where-Object { -not $_.IsFolder }
        $file.Name | Should -Be 'КАК РАЗВЕРНУТЬ.txt'
        $file.Size | Should -Be 2048
        $file.Modified | Should -Be ([datetime]::new(2026, 12, 2, 1, 20, 5, [DateTimeKind]::Utc))
    }
}

Describe 'Test-NeedsDownload' {
    BeforeAll {
        $remote = [pscustomobject]@{ Size = 5; Modified = [datetime]::new(2026, 12, 2, 1, 0, 0, [DateTimeKind]::Utc) }
        $path = Join-Path $TestDrive 'db.sql.gz.enc'
    }

    It 'качает, если файла нет' {
        Test-NeedsDownload -Remote $remote -LocalPath $path | Should -BeTrue
    }

    It 'не качает тот же файл второй раз' {
        Set-Content -Path $path -Value 'abcd' -NoNewline
        Add-Content -Path $path -Value 'e' -NoNewline
        (Get-Item $path).LastWriteTimeUtc = $remote.Modified
        Test-NeedsDownload -Remote $remote -LocalPath $path | Should -BeFalse
    }

    It 'качает, если файл на Диске изменился' {
        $newer = [pscustomobject]@{ Size = 5; Modified = $remote.Modified.AddHours(1) }
        Test-NeedsDownload -Remote $newer -LocalPath $path | Should -BeTrue
        $bigger = [pscustomobject]@{ Size = 6; Modified = $remote.Modified }
        Test-NeedsDownload -Remote $bigger -LocalPath $path | Should -BeTrue
    }
}

Describe 'Get-RezervCredential' {
    BeforeAll {
        $env:LOCALAPPDATA = $TestDrive
        $env:USERPROFILE = $TestDrive
        $dir = Join-Path $TestDrive 'rezerv'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        '{ "Login": "elektrostroymariyel" }' | Set-Content -Path (Join-Path $dir 'nastroyki.json')
        # Так файл пароля пишет установка: Set-Content дописывает перевод строки.
        'ZASHIFROVANO' | Set-Content -Path (Join-Path $dir 'disk.parol')
        Mock ConvertTo-SecureString -ModuleName Rezerv {
            $secure = New-Object System.Security.SecureString
            'x'.ToCharArray() | ForEach-Object { $secure.AppendChar($_) }
            return $secure
        }
    }

    It 'читает пароль без перевода строки в конце файла' {
        $credential = Get-RezervCredential
        $credential.UserName | Should -Be 'elektrostroymariyel'
        Should -Invoke ConvertTo-SecureString -ModuleName Rezerv -Times 1 -Exactly -ParameterFilter { $String -eq 'ZASHIFROVANO' }
    }
}

Describe 'Get-RezervPaths' {
    It 'кладёт копии в папку «Резерв» на рабочем столе' {
        $env:LOCALAPPDATA = $TestDrive
        $env:USERPROFILE = $TestDrive
        $desktop = [Environment]::GetFolderPath('Desktop')
        if ([string]::IsNullOrEmpty($desktop)) { $desktop = $TestDrive }
        (Get-RezervPaths).Target | Should -Be (Join-Path $desktop 'Резерв')
    }
}
