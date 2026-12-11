# Build-Exe.ps1 - сборка CleanS.exe из агента и интерфейса (PS2EXE).
# Используется GitHub Actions; можно запускать и локально: pwsh -File .\scripts\Build-Exe.ps1 -Version 0.1.0
param([string]$Version = '0.1.0')
$ErrorActionPreference = 'Stop'

# Корень проекта и папка результата
$Root = Split-Path $PSScriptRoot -Parent
$Out = Join-Path $Root 'dist'
New-Item -ItemType Directory -Force $Out | Out-Null

# Версия для свойств exe в формате a.b.c.d
$v = ($Version -replace '^v', '') -replace '[^\d.].*$', ''
while ($v.Split('.').Count -lt 4) { $v += '.0' }

# Интерфейс встраивается в агент как Base64, чтобы exe был одним файлом
$ui = [Convert]::ToBase64String([IO.File]::ReadAllBytes("$Root\ui\index.html"))
$src = [IO.File]::ReadAllText("$Root\agent\CleanS-Agent.ps1", [Text.Encoding]::UTF8)
if ($src -notmatch '#CLEANS_EMBEDDED_UI#') { throw 'В агенте нет метки встраивания интерфейса' }
$src = $src.Replace('#CLEANS_EMBEDDED_UI#', "`$UiEmbedded = '$ui'")
$tmp = Join-Path $Out 'CleanS-Agent.embedded.ps1'
# UTF-8 с BOM, иначе кириллица в exe будет испорчена
[IO.File]::WriteAllText($tmp, $src, (New-Object Text.UTF8Encoding $true))

# Сборка: x64 обязательно (32-битный процесс не видит настоящие wsl.exe и diskpart), права администратора запрашиваются манифестом
Install-Module -Name ps2exe -Scope CurrentUser -Force -Confirm:$false
Import-Module ps2exe
Invoke-PS2EXE -InputFile $tmp -OutputFile "$Out\CleanS.exe" -x64 -requireAdmin `
    -title 'CleanS' -product 'CleanS' -description 'Очистка диска C и сжатие виртуальных дисков WSL' `
    -company 'Godween69' -copyright 'MIT License' -version $v
Remove-Item $tmp -Force

# Контрольная сумма для проверки скачанного файла
$h = (Get-FileHash "$Out\CleanS.exe" -Algorithm SHA256).Hash.ToLower()
"$h  CleanS.exe" | Set-Content "$Out\CleanS.exe.sha256" -Encoding ASCII
Write-Host "Готово: $Out\CleanS.exe (SHA256 $h)"
