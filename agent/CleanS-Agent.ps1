clear
# CleanS-Agent.ps1 - хост-агент CleanS (https://github.com/Godween69/CleanS).
# Выполняет очистку Windows и WSL, сжимает виртуальные диски VHDX.
# Слушает порт 8787: отдаёт API и тот же веб-интерфейс (http://localhost:8787).
# Запуск: powershell -NoProfile -ExecutionPolicy Bypass -File .\agent\CleanS-Agent.ps1

$ErrorActionPreference = 'Continue'
$Port = if ($env:CLEANS_PORT) { [int]$env:CLEANS_PORT } else { 8787 }
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Нужны права администратора. Перезапускаю с повышением...' -ForegroundColor Yellow
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit
}
$Host.UI.RawUI.WindowTitle = 'CleanS agent'
# Корень проекта и папка данных агента (токен, итог последнего запуска)
$IsExe = -not $PSScriptRoot
# Корень: папка с exe или родитель папки agent при запуске из исходников
$Root = if ($IsExe) { Split-Path -Parent ([Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) } else { Split-Path $PSScriptRoot -Parent }
$Data = "$env:ProgramData\CleanS"; New-Item -ItemType Directory -Force $Data | Out-Null
# Папка данных доступна только администраторам и SYSTEM (там лежит токен)
icacls $Data /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' | Out-Null
$tf = "$Data\agent.token"
# Токен создаётся один раз: 32 случайных байта (криптостойкий генератор)
if (-not (Test-Path $tf)) {
    $b = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
    (($b | ForEach-Object { $_.ToString('x2') }) -join '') | Set-Content $tf -Encoding ASCII
}
$Token = (Get-Content $tf -Raw).Trim()
# Токен попадает в .env для docker compose; остальные строки .env сохраняются
if (Test-Path "$Root\docker-compose.yml") {
    $envf = "$Root\.env"; $keep = @()
    if (Test-Path $envf) { $keep = @(Get-Content $envf | Where-Object { $_ -notmatch '^CLEANS_TOKEN=' }) }
    ($keep + "CLEANS_TOKEN=$Token") | Set-Content $envf -Encoding ASCII
}
$LastFile = "$Data\last-job.json"
# Встроенный интерфейс: при сборке exe вместо следующей строки подставляется index.html в Base64
#CLEANS_EMBEDDED_UI#

# ---------------- Движок (работает в отдельном runspace) ----------------
# Движок: выполняется в отдельном runspace, чтобы HTTP-сервер не блокировался
$Engine = {
    $ErrorActionPreference = 'Continue'
    # Строка в общий журнал (его читает интерфейс)
    function Log($m, $l = 'info') { [void]$S.log.Add(@{ t = (Get-Date).ToString('HH:mm:ss'); l = $l; m = [string]$m }) }
    # Размер в человекочитаемом виде
    function Fmt([double]$b) { if ($b -ge 1GB) { '{0:N2} ГБ' -f ($b / 1GB) } else { '{0:N0} МБ' -f ($b / 1MB) } }
    # Свободно на диске C, байт
    function Free { (Get-PSDrive -Name C).Free }
    # Путь подпадает под шаблон-исключение?
    function Test-Ex($p, $ex) { foreach ($e in $ex) { if ($e -and $p -like $e) { return $true } }; $false }
    # Файлы папки старше N дней (0 = все), кроме исключений
    function Get-Files($path, $days, $ex) {
        if (-not (Test-Path -LiteralPath $path)) { return @() }
        $cut = (Get-Date).AddDays(-[double]$days)
        @(Get-ChildItem -LiteralPath $path -Recurse -Force -File -ErrorAction SilentlyContinue |
            Where-Object { ($days -le 0 -or $_.LastWriteTime -lt $cut) -and -not (Test-Ex $_.FullName $ex) })
    }
    # Дистрибутивы WSL из реестра: имя и путь к ext4.vhdx
    function Get-Distros {
        $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
        if (Test-Path $k) {
            foreach ($x in Get-ChildItem $k) {
                $p = Get-ItemProperty $x.PSPath
                if ($p.DistributionName -and $p.BasePath) {
                    $b = $p.BasePath -replace '^\\\\\?\\', ''
                    [pscustomobject]@{ Name = $p.DistributionName; Vhdx = (Join-Path $b 'ext4.vhdx') }
                }
            }
        }
    }
    # Выполнить shell-скрипт в дистрибутиве от root (через временный файл с ASCII-путём)
    function Wsl($d, $body) {
        $tmp = "C:\Windows\Temp\cleans_wsl_$PID.sh"
        [IO.File]::WriteAllText($tmp, ($body -replace "`r`n", "`n"), (New-Object Text.UTF8Encoding $false))
        $o = [Console]::OutputEncoding
        try {
            [Console]::OutputEncoding = [Text.Encoding]::UTF8
            (& wsl.exe -d $d -u root -- sh "/mnt/c/Windows/Temp/cleans_wsl_$PID.sh" 2>&1) | ForEach-Object { ("$_" -replace "`0", '') }
        } finally { [Console]::OutputEncoding = $o; Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
    }
    # Команда пункта WSL; каждая сама проверяет, что нужная утилита установлена
    function Wsl-Cmd($k, $p, $ex) {
        $apt = 'command -v apt-get >/dev/null 2>&1 || { echo "apt не найден"; exit 0; }; '
        switch ($k) {
            'apt'     { $apt + 'apt-get clean; apt-get autoclean; echo ok' }
            'journal' { 'command -v journalctl >/dev/null 2>&1 || { echo "journalctl не найден"; exit 0; }; journalctl --vacuum-size=' + [int]$p.keepMB + 'M 2>&1 | tail -2' }
            'tmp'     {
                $x = (@($ex | Where-Object { $_ -like '/*' } | ForEach-Object { " -not -path '" + ($_ -replace "'", '') + "'" })) -join ''
                "find /tmp /var/tmp -xdev -mindepth 1 -mtime +$([math]::Max(1,[int]$p.days))$x -delete 2>/dev/null; echo ok"
            }
            'pip'     { 'rm -rf /root/.cache/pip /home/*/.cache/pip; echo ok' }
            'npm'     { 'rm -rf /root/.npm/_cacache /home/*/.npm/_cacache; echo ok' }
            'autorm'  { $apt + 'apt-get autoremove -y' }
            'docker'  { 'docker system prune -f' }
            'dockerall' { 'docker system prune -a -f' }
            'fstrim'  { 'fstrim -av 2>&1 || echo "fstrim не поддерживается - не критично"' }
        }
    }

    # Каталог пунктов Windows: путь, срок по умолчанию, риск, подсказки
    $W = @(
        @{ id = 'win-usertemp'; title = 'Временные файлы пользователя'; path = $env:TEMP; days = 3; risk = 'safe'; on = $true
           info = 'Папка %TEMP%: следы установщиков и приложений.'; effect = 'Удаляются файлы старше выбранного срока. Свежие файлы, которые может использовать запущенная программа, остаются.' },
        @{ id = 'win-wintemp'; title = 'Временные файлы Windows'; path = "$env:windir\Temp"; days = 3; risk = 'safe'; on = $true
           info = 'Системная папка C:\Windows\Temp.'; effect = 'Удаляются файлы старше выбранного срока. Занятые файлы пропускаются.' },
        @{ id = 'win-wu'; title = 'Кэш обновлений Windows'; path = "$env:windir\SoftwareDistribution\Download"; svc = @('wuauserv', 'bits'); days = 0; risk = 'safe'; on = $true
           info = 'Скачанные, но уже установленные (или недокачанные) файлы Центра обновления.'; effect = 'Службы обновления остановятся на время очистки и запустятся снова. Нужные файлы Windows скачает заново.' },
        @{ id = 'win-do'; title = 'Кэш оптимизации доставки'; path = "$env:windir\ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache"; svc = @('dosvc'); days = 0; risk = 'safe'; on = $true
           info = 'Фрагменты обновлений, которые Windows может раздавать другим компьютерам.'; effect = 'Кэш удаляется, при необходимости наполняется снова.' },
        @{ id = 'win-wer'; title = 'Отчёты об ошибках (WER)'; path = "$env:ProgramData\Microsoft\Windows\WER"; days = 7; risk = 'safe'; on = $true
           info = 'Отчёты о сбоях программ.'; effect = 'Удаляются отчёты старше выбранного срока. Свежие остаются для диагностики.' },
        @{ id = 'win-crash'; title = 'Дампы падений приложений'; path = "$env:LOCALAPPDATA\CrashDumps"; days = 7; risk = 'safe'; on = $true
           info = 'Дампы памяти упавших программ, обычно сотни МБ.'; effect = 'Удаляются дампы старше выбранного срока. Если вы отлаживаете падение, увеличьте срок.' }
    )
    # Каталог пунктов WSL (создаётся для каждого дистрибутива)
    $WK = @(
        @{ k = 'apt'; t = 'Кэш пакетов apt'; risk = 'safe'; on = $true; info = 'Скачанные .deb-файлы в /var/cache/apt.'; effect = 'Установленные программы не затрагиваются. Пакеты при необходимости скачаются снова.' },
        @{ k = 'journal'; t = 'Системные журналы (journald)'; risk = 'safe'; on = $true; p = @{ key = 'keepMB'; label = 'оставить, МБ'; val = 100; min = 10 }
           info = 'Журналы systemd в /var/log/journal.'; effect = 'Журнал урезается до выбранного размера, остаются самые свежие записи.' },
        @{ k = 'tmp'; t = 'Временные файлы /tmp и /var/tmp'; risk = 'safe'; on = $true; p = @{ key = 'days'; label = 'старше, дн.'; val = 3; min = 1 }
           info = 'Временные файлы Linux.'; effect = 'Удаляются файлы старше выбранного срока. Размер в списке посчитан для 3 дней.' },
        @{ k = 'pip'; t = 'Кэш pip'; risk = 'safe'; on = $false; info = 'Кэш скачанных Python-пакетов (~/.cache/pip).'; effect = 'Работа проектов не ломается, но пакеты при следующей установке скачаются заново.' },
        @{ k = 'npm'; t = 'Кэш npm'; risk = 'safe'; on = $false; info = 'Кэш Node.js-пакетов (~/.npm/_cacache).'; effect = 'Пакеты при следующей установке скачаются заново.' },
        @{ k = 'autorm'; t = 'Ненужные зависимости (apt autoremove)'; risk = 'caution'; on = $false; info = 'Пакеты, которые ставились как зависимости и больше никому не нужны.'; effect = 'Иногда в список попадает то, что вы используете вручную. Число пакетов показано справа.' },
        @{ k = 'docker'; t = 'Docker: остановленные контейнеры, висячие образы, сети'; risk = 'caution'; on = $false; info = 'docker system prune -f.'; effect = 'Удаляются остановленные контейнеры, образы без тегов и неиспользуемые сети. Тома не затрагиваются.' },
        @{ k = 'dockerall'; t = 'Docker: ВСЕ неиспользуемые образы'; risk = 'danger'; on = $false; info = 'docker system prune -a -f.'; effect = 'Удаляются все образы, которые не использует ни один контейнер. Их придётся скачивать или собирать заново. Тома не затрагиваются.' },
        @{ k = 'fstrim'; t = 'fstrim: подготовить диск к сжатию'; risk = 'safe'; on = $true; info = 'Сообщает виртуальному диску, какие блоки свободны.'; effect = 'Данные не меняются. Без этого шага сжатие VHDX освободит меньше места.' }
    )
    # Разведка внутри WSL: печатает размеры как ключ=значение, ничего не удаляет
    $ScanSh = @'
s(){ du -sbc "$@" 2>/dev/null | tail -1 | cut -f1; }
echo "apt=$(s /var/cache/apt)"
echo "journal=$(s /var/log/journal)"
echo "tmp=$(find /tmp /var/tmp -xdev -type f -mtime +3 -printf '%s\n' 2>/dev/null | awk '{s+=$1}END{print s+0}')"
echo "pip=$(s /root/.cache/pip /home/*/.cache/pip)"
echo "npm=$(s /root/.npm/_cacache /home/*/.npm/_cacache)"
if command -v apt-get >/dev/null 2>&1; then echo "autorm=$(apt-get -s autoremove 2>/dev/null | grep -c '^Remove')"; fi
if command -v docker >/dev/null 2>&1; then echo "docker=$(docker system df --format '{{.Type}}: {{.Reclaimable}}' 2>/dev/null | tr '\n' ';')"; fi
echo "used=$(df -B1 / | awk 'NR==2{print $3}')"
'@

    # Сканирование: собирает каталог пунктов с размерами и список VHDX
    function Do-Scan {
        Log 'Сканирую Windows…'
        $cat = New-Object Collections.ArrayList
        foreach ($t in $W) {
            $f = @(Get-Files $t.path $t.days @())
            $h = @{ id = $t.id; group = 'Windows'; type = 'dir'; title = $t.title; path = $t.path; svc = $t.svc; risk = $t.risk; on = $t.on; info = $t.info; effect = $t.effect
                    size = [double]($f | Measure-Object Length -Sum).Sum; param = @{ key = 'days'; label = 'старше, дн.'; val = $t.days; min = 0 } }
            [void]$cat.Add($h)
        }
        $rs = 0
        try { $bin = (New-Object -ComObject Shell.Application).NameSpace(10); foreach ($i in $bin.Items()) { $rs += [double]$i.Size } } catch {}
        [void]$cat.Add(@{ id = 'win-recycle'; group = 'Windows'; type = 'recycle'; title = 'Корзина'; risk = 'caution'; on = $false; size = $rs
            info = 'Удалённые файлы всех дисков.'; effect = 'Файлы из корзины восстановить будет нельзя.' })
        [void]$cat.Add(@{ id = 'win-dism'; group = 'Windows'; type = 'dism'; title = 'Хранилище компонентов (DISM)'; risk = 'safe'; on = $true; size = $null; hint = 'несколько минут'
            info = 'Старые версии системных компонентов в WinSxS.'; effect = 'Стандартная безопасная очистка Windows. Может идти несколько минут.' })
        [void]$cat.Add(@{ id = 'win-dismreset'; group = 'Windows'; type = 'dismreset'; title = 'DISM + ResetBase'; risk = 'danger'; on = $false; size = $null; hint = 'долго'
            info = 'Дополнительное сжатие хранилища компонентов.'; effect = 'Освободит больше места, но установленные обновления Windows нельзя будет откатить.' })
        if (Test-Path 'C:\Windows.old') { Log 'Найдена C:\Windows.old - удаляйте через Параметры → Система → Память → Временные файлы.' 'warn' }

        # Виртуальные диски для сжатия: дистрибутивы и Docker Desktop
        $vh = @()
        foreach ($d in @(Get-Distros | Where-Object { $_.Name -notmatch '^docker-desktop' })) {
            Log "Сканирую WSL: $($d.Name)…"
            $m = @{}
            foreach ($l in (Wsl $d.Name $ScanSh)) { if ($l -match '^(\w+)=(.*)$') { $m[$Matches[1]] = $Matches[2] } }
            if ($m.Count -eq 0) { Log "Не удалось прочитать $($d.Name) (дистрибутив не запускается?)" 'warn'; continue }
            foreach ($w in $WK) {
                if ($w.k -eq 'autorm' -and -not $m.ContainsKey('autorm')) { continue }
                if ($w.k -like 'docker*' -and -not $m.docker) { continue }
                $h = @{ id = "wsl|$($d.Name)|$($w.k)"; group = "WSL · $($d.Name)"; type = 'wsl'; key = $w.k; distro = $d.Name; title = $w.t; risk = $w.risk; on = $w.on; info = $w.info; effect = $w.effect; param = $w.p; size = $null }
                if ($m[$w.k] -match '^\d+$') { $h.size = [double]$m[$w.k] }
                if ($w.k -eq 'autorm') { $h.hint = "$($m.autorm) пакетов" }
                if ($w.k -like 'docker*') { $h.hint = 'Docker'; $h.info += " Сейчас: $($m.docker)" }
                [void]$cat.Add($h)
            }
        }
        foreach ($d in @(Get-Distros | Where-Object { $_.Name -notmatch '^docker-desktop' })) { if (Test-Path -LiteralPath $d.Vhdx) { $vh += @{ label = $d.Name; path = $d.Vhdx; size = (Get-Item -LiteralPath $d.Vhdx).Length } } }
        foreach ($p in @("$env:LOCALAPPDATA\Docker\wsl\disk\docker_data.vhdx", "$env:LOCALAPPDATA\Docker\wsl\data\ext4.vhdx")) {
            if (Test-Path -LiteralPath $p) { $vh += @{ label = 'Docker Desktop'; path = $p; size = (Get-Item -LiteralPath $p).Length } }
        }
        $S.catalog = $cat; $S.vhdx = $vh
        Log "Готово: найдено пунктов $($cat.Count), виртуальных дисков $($vh.Count)." 'ok'
    }

    # Выполнить один пункт (в пробном режиме только сообщить)
    function Do-Item($it, $p, $ex, $dry) {
        switch ($it.type) {
            'dir' {
                $wex = @($ex | Where-Object { $_ -notlike '/*' })
                $f = @(Get-Files $it.path $p.days $wex)
                $sz = [double]($f | Measure-Object Length -Sum).Sum
                if ($dry) { Log ("[пробно] {0}: {1} файлов, {2}" -f $it.title, $f.Count, (Fmt $sz)); return }
                $run = @()
                if ($it.svc) { $run = @($it.svc | Where-Object { (Get-Service $_ -ErrorAction SilentlyContinue).Status -eq 'Running' }); $run | ForEach-Object { Stop-Service $_ -Force -ErrorAction SilentlyContinue } }
                $f | Remove-Item -Force -ErrorAction SilentlyContinue
                if ($p.days -le 0) {
                    Get-ChildItem -LiteralPath $it.path -Recurse -Force -Directory -ErrorAction SilentlyContinue | Sort-Object FullName -Descending |
                        Where-Object { -not (Get-ChildItem -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue) } | Remove-Item -Force -ErrorAction SilentlyContinue
                }
                $run | ForEach-Object { Start-Service $_ -ErrorAction SilentlyContinue }
                Log ("{0}: удалено ~{1}" -f $it.title, (Fmt $sz)) 'ok'
            }
            'recycle' { if ($dry) { Log "[пробно] $($it.title): очистка корзины" } else { Clear-RecycleBin -Force -ErrorAction SilentlyContinue; Log 'Корзина очищена' 'ok' } }
            { $_ -in 'dism', 'dismreset' } {
                if ($dry) { Log "[пробно] $($it.title)"; return }
                $a = @('/Online', '/Cleanup-Image', '/StartComponentCleanup'); if ($it.type -eq 'dismreset') { $a += '/ResetBase' }
                Log "$($it.title): запущено, это может занять несколько минут…"
                & dism.exe @a 2>&1 | Where-Object { $_ -and $_ -notmatch '^\[' } | ForEach-Object { Log "  $_" }
                Log "$($it.title): готово" 'ok'
            }
            'wsl' {
                if ($dry) { Log ("[пробно] {0} ({1})" -f $it.title, $it.distro); return }
                Wsl $it.distro (Wsl-Cmd $it.key $p $ex) | Where-Object { $_ } | ForEach-Object { Log "  $_" }
                Log ("{0} ({1}): готово" -f $it.title, $it.distro) 'ok'
            }
        }
    }

    # Основной сценарий: пункты по очереди, затем сжатие VHDX
    function Do-Run {
        $dry = [bool]$Req.dry; $ex = @($Req.excludes | Where-Object { $_ }); $f0 = Free
        $sel = @($Req.items); $cp = @($Req.compact); $tot = [math]::Max(1, $sel.Count + $cp.Count); $i = 0
        Log $(if ($dry) { 'Пробный режим: ничего не удаляется.' } else { 'Запуск очистки.' })
        foreach ($r in $sel) {
            if ($S.cancel) { Log 'Остановлено пользователем.' 'warn'; break }
            $it = @($S.catalog | Where-Object { $_.id -eq $r.id }) | Select-Object -First 1
            if (-not $it) { continue }
            $S.label = $it.title; $S.progress = [int](100 * $i / $tot); $i++
            try { Do-Item $it @{ days = [int]$r.days; keepMB = [int]$r.keepMB } $ex $dry } catch { Log "Ошибка: $($_.Exception.Message)" 'err' }
        }
        if ($cp.Count -gt 0 -and -not $S.cancel) {
            if ($dry) { Log ('[пробно] будут сжаты: ' + ($cp -join '; ')) }
            else {
                Log 'wsl --shutdown: останавливаю все WSL и Docker Desktop (контейнер интерфейса тоже остановится).' 'warn'
                # Пока WSL работает, файл VHDX занят
                wsl.exe --shutdown; Start-Sleep -Seconds 8
                foreach ($path in $cp) {
                    if (@($S.vhdx | ForEach-Object { $_.path }) -notcontains $path) { Log "Пропущено: неизвестный диск $path" 'warn'; continue }
                    $S.label = "Сжатие: $path"; $S.progress = [int](100 * $i / $tot); $i++
                    $before = (Get-Item -LiteralPath $path).Length
                    Log ("Сжимаю {0} (было {1})…" -f $path, (Fmt $before))
                    # diskpart плохо работает с кириллицей в пути - заходим через junction с ASCII-именем
                    $link = 'C:\cleans_link'; $dp = 'C:\Windows\Temp\cleans_compact.txt'
                    if (Test-Path $link) { cmd.exe /c rmdir "$link" | Out-Null }
                    New-Item -ItemType Junction -Path $link -Target (Split-Path $path -Parent) | Out-Null
                    $vp = Join-Path $link (Split-Path $path -Leaf)
                    @("select vdisk file=`"$vp`"", 'attach vdisk readonly', 'compact vdisk', 'detach vdisk', 'exit') | Set-Content $dp -Encoding ASCII
                    diskpart.exe /s $dp | Where-Object { $_.Trim() } | ForEach-Object { Log "  $_" }
                    # Страховка: отсоединить диск, даже если сжатие упало
                    @("select vdisk file=`"$vp`"", 'detach vdisk', 'exit') | Set-Content $dp -Encoding ASCII
                    diskpart.exe /s $dp 2>&1 | Out-Null
                    Remove-Item $dp -Force -ErrorAction SilentlyContinue; cmd.exe /c rmdir "$link" | Out-Null
                    $after = (Get-Item -LiteralPath $path).Length
                    Log ("Результат: {0} → {1} (освобождено {2})" -f (Fmt $before), (Fmt $after), (Fmt ($before - $after))) 'ok'
                }
                if ($Req.restart) { foreach ($d in @(Get-Distros | Where-Object { $_.Name -notmatch '^docker-desktop' })) { Start-Process wsl.exe -ArgumentList '-d', $d.Name, '-e', 'true' -WindowStyle Hidden } ; Log 'WSL запущен снова.' }
            }
        }
        $S.progress = 100; $f1 = Free
        $S.result = @{ dry = $dry; before = $f0; after = $f1; freed = ($f1 - $f0); at = (Get-Date).ToString('dd.MM.yyyy HH:mm') }
        Log ("Итого освобождено на C: {0}. Свободно: {1}" -f (Fmt ($f1 - $f0)), (Fmt $f1)) 'ok'
        @{ result = $S.result; log = @($S.log.ToArray() | Select-Object -Last 300) } | ConvertTo-Json -Depth 6 | Set-Content $LastFile -Encoding UTF8
    }

    # Крупнейшие каталоги внутри дистрибутива
    function Do-Top {
        $d = [string]$Req.distro
        if (@(Get-Distros | ForEach-Object { $_.Name }) -notcontains $d) { Log 'Неизвестный дистрибутив' 'err'; return }
        Log "Крупнейшие каталоги в ${d}:"
        Wsl $d 'du -xh / --max-depth=2 2>/dev/null | sort -rh | head -25' | ForEach-Object { Log "  $_" 'out' }
    }

    # Точка входа движка: режим берётся из запроса
    try { switch ($Req.mode) { 'scan' { Do-Scan } 'run' { Do-Run } 'top' { Do-Top } } } catch { Log $_.Exception.Message 'err' }
    $S.status = 'idle'; $S.label = ''
}

# ---------------- Состояние и HTTP ----------------
# Общее состояние: статус, журнал, каталог, результат (читают и HTTP, и движок)
$S = [hashtable]::Synchronized(@{ status = 'idle'; kind = ''; label = ''; progress = 0; cancel = $false
    log = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList)); catalog = (New-Object Collections.ArrayList); vhdx = @(); result = $null })
if (Test-Path $LastFile) { try { $S.result = (Get-Content $LastFile -Raw | ConvertFrom-Json).result } catch {} }

# Объект в компактный JSON
function J($o) { ConvertTo-Json -InputObject $o -Depth 8 -Compress }
# Отправить ответ клиенту
function Send($c, $code, $body, $type = 'application/json; charset=utf-8') {
    $b = if ($body -is [byte[]]) { $body } else { [Text.Encoding]::UTF8.GetBytes([string]$body) }
    $c.Response.StatusCode = $code; $c.Response.ContentType = $type; $c.Response.Headers['Cache-Control'] = 'no-store'
    $c.Response.OutputStream.Write($b, 0, $b.Length); $c.Response.Close()
}
# Запуск задачи в отдельном runspace; одновременно выполняется только одна
function Start-Work($req) {
    if ($S.status -eq 'running') { return $false }
    $S.status = 'running'; $S.kind = $req.mode; $S.cancel = $false; $S.progress = 0; $S.log.Clear()
    $rs = [runspacefactory]::CreateRunspace(); $rs.ApartmentState = 'STA'; $rs.Open()
    $rs.SessionStateProxy.SetVariable('S', $S); $rs.SessionStateProxy.SetVariable('Req', $req); $rs.SessionStateProxy.SetVariable('LastFile', $LastFile)
    $ps = [powershell]::Create(); $ps.Runspace = $rs; [void]$ps.AddScript($Engine.ToString()); [void]$ps.BeginInvoke()
    return $true
}

# HTTP-сервер
$L = New-Object Net.HttpListener
$L.Prefixes.Add("http://+:$Port/")
try { $L.Start() } catch { Write-Host "Не удалось занять порт $Port : $($_.Exception.Message)" -ForegroundColor Red; Read-Host 'Enter'; exit 1 }
Write-Host "CleanS agent запущен." -ForegroundColor Green
Write-Host "  Интерфейс из агента:  http://localhost:$Port"
if (-not $IsExe) { Write-Host "  Интерфейс в контейнере: cd `"$Root`"; docker compose up -d  ->  http://localhost:8080" }
Write-Host '  Окно не закрывайте. Остановка: Ctrl+C.' -ForegroundColor DarkGray

# Цикл запросов: сначала проверки безопасности, затем маршруты
while ($L.IsListening) {
    $c = $L.GetContext()
    try {
        $r = $c.Request; $path = $r.Url.AbsolutePath
        # Защита: допустимый Host (против DNS-rebinding)
        if ($r.Headers['Host'] -notmatch '^(localhost|127\.0\.0\.1|host\.docker\.internal)(:\d+)?$') { Send $c 403 '{"error":"host"}'; continue }
        # Защита: запрос не с localhost - нужен токен
        if (-not [Net.IPAddress]::IsLoopback($r.RemoteEndPoint.Address) -and $r.Headers['X-CleanS-Token'] -ne $Token) { Send $c 401 '{"error":"token"}'; continue }
        # Защита от CSRF: чужой сайт не может добавить свой заголовок без CORS-проверки
        if ($r.HttpMethod -eq 'POST' -and $r.Headers['X-CleanS'] -ne '1') { Send $c 403 '{"error":"header"}'; continue }
        $body = $null
        if ($r.HasEntityBody) { $body = (New-Object IO.StreamReader($r.InputStream, [Text.Encoding]::UTF8)).ReadToEnd() | ConvertFrom-Json }
        switch -Regex ("$($r.HttpMethod) $path") {
            '^GET /$' {
                [byte[]]$html = if ($UiEmbedded) { [Convert]::FromBase64String($UiEmbedded) } else { [IO.File]::ReadAllBytes("$Root\ui\index.html") }
                Send $c 200 $html 'text/html; charset=utf-8'
            }
            '^GET /api/job$' {
                $arr = @($S.log.ToArray()); $since = [int]$r.QueryString['since']
                Send $c 200 (J @{ status = $S.status; kind = $S.kind; label = $S.label; progress = $S.progress; logTotal = $arr.Count; log = @($arr | Select-Object -Skip $since) })
            }
            '^GET /api/catalog$' {
                $d = Get-PSDrive -Name C
                Send $c 200 (J @{ free = $d.Free; total = ($d.Used + $d.Free); catalog = @($S.catalog.ToArray()); vhdx = @($S.vhdx); result = $S.result })
            }
            '^POST /api/scan$' { if (Start-Work @{ mode = 'scan' }) { Send $c 200 '{"ok":true}' } else { Send $c 409 '{"error":"busy"}' } }
            '^POST /api/top$'  { if (Start-Work @{ mode = 'top'; distro = $body.distro }) { Send $c 200 '{"ok":true}' } else { Send $c 409 '{"error":"busy"}' } }
            '^POST /api/run$'  {
                $req = @{ mode = 'run'; dry = [bool]$body.dry; excludes = @($body.excludes); items = @($body.items); compact = @($body.compact); restart = [bool]$body.restart }
                if (Start-Work $req) { Send $c 200 '{"ok":true}' } else { Send $c 409 '{"error":"busy"}' }
            }
            '^POST /api/cancel$' { $S.cancel = $true; Send $c 200 '{"ok":true}' }
            default { Send $c 404 '{"error":"not found"}' }
        }
    } catch { try { Send $c 500 (J @{ error = $_.Exception.Message }) } catch {} }
}
