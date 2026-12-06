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

Describe 'Расшифровка копий (как openssl enc на серверах)' {
    BeforeAll {
        # Зашифровано на Linux: openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt,
        # пароль «тест-Пароль 1» (кириллица — проверяем UTF-8 как на серверах).
        $data = 'U2FsdGVkX1/gheWTCo4/POAQLEOftN9TwNkJ7YL0hJe/FbY5ey/s27vx3GydcKMSZ8aasJexoxIVM4UXxEAFproJ85UulXfLl7A9vkFtzAAF5QgdAOJ+t4xwMwZ5raT8'
        $check = 'U2FsdGVkX1/2obaLvy2X4mvzbHso8L+mcVsv9nb2UIOeZnZW0BoSHSgJjrG0CgpH'
        $right = ConvertTo-SecureString -String 'тест-Пароль 1' -AsPlainText -Force
        $wrong = ConvertTo-SecureString -String 'не тот' -AsPlainText -Force
        $root = Join-Path $TestDrive 'Резерв'
        New-Item -ItemType Directory -Force -Path (Join-Path $root 'es12/2026-12-06') | Out-Null
        $dbEnc = Join-Path $root 'es12/2026-12-06/db.sql.gz.enc'
        [IO.File]::WriteAllBytes($dbEnc, [Convert]::FromBase64String($data))
        $checkEnc = Join-Path $root 'proverka-parolya.enc'
        [IO.File]::WriteAllBytes($checkEnc, [Convert]::FromBase64String($check))
        Mock Write-RezervLog {} -ModuleName Rezerv
    }

    It 'расшифровывает файл с серверов' {
        $out = Join-Path $TestDrive 'odin.txt'
        Unprotect-RezervFile -Path $dbEnc -Destination $out -Password $right
        [IO.File]::ReadAllText($out, [Text.Encoding]::UTF8) | Should -Be "Проверка расшифровки: база и ключи.`n"
    }

    It 'с чужим паролем — понятная ошибка и никакого мусора' {
        $out = Join-Path $TestDrive 'chuzhoy.txt'
        { Unprotect-RezervFile -Path $dbEnc -Destination $out -Password $wrong } | Should -Throw
        Test-Path $out | Should -BeFalse
        Test-Path ($out + '.rasshifrovka') | Should -BeFalse
    }

    It 'проверяет пароль по проверочному файлу' {
        Test-RezervPassword -CheckFile $checkEnc -Password $right | Should -BeTrue
        Test-RezervPassword -CheckFile $checkEnc -Password $wrong | Should -BeFalse
    }

    It 'кладёт открытые копии рядом и не трогает их повторно' {
        $first = Expand-RezervCopies -LocalPath $root -Password $right
        $first.Opened | Should -Be 1
        $first.Failed | Should -Be 0
        Test-Path (Join-Path $root 'es12/2026-12-06/db.sql.gz') | Should -BeTrue
        Test-Path (Join-Path $root 'proverka-parolya') | Should -BeFalse
        (Expand-RezervCopies -LocalPath $root -Password $right).Opened | Should -Be 0
    }

    It 'считает сбои, если пароль не тот' {
        $other = Join-Path $TestDrive 'Другой'
        New-Item -ItemType Directory -Force -Path $other | Out-Null
        Copy-Item $dbEnc (Join-Path $other 'env.enc')
        $stats = Expand-RezervCopies -LocalPath $other -Password $wrong
        $stats.Failed | Should -Be 1
        Test-Path (Join-Path $other 'env') | Should -BeFalse
    }
}

Describe 'Test-RezervAccount' {
    It 'узнаёт Диск с копиями серверов' {
        $items = @(
            [pscustomobject]@{ Name = 'kod'; IsFolder = $true },
            [pscustomobject]@{ Name = 'es12'; IsFolder = $true },
            [pscustomobject]@{ Name = 'proverka-parolya.enc'; IsFolder = $false }
        )
        Test-RezervAccount -Items $items | Should -BeTrue
    }

    It 'замечает чужой аккаунт' {
        $items = @(
            [pscustomobject]@{ Name = 'es12'; IsFolder = $true },
            [pscustomobject]@{ Name = 'kompyuter'; IsFolder = $true }
        )
        Test-RezervAccount -Items $items | Should -BeFalse
        Test-RezervAccount -Items @() | Should -BeFalse
    }
}
