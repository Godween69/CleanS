clear
# Install-Autostart.ps1 - запускать агент CleanS при входе в Windows (с правами администратора).
# Установить: powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Install-Autostart.ps1
# Убрать:     powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Install-Autostart.ps1 -Remove

$Remove = $args -contains '-Remove'
$Name = 'CleanS-Agent'

# Для регистрации задачи нужны права администратора
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" $($args -join ' ')"
    exit
}

if ($Remove) {
    Unregister-ScheduledTask -TaskName $Name -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "Автозапуск '$Name' удалён." -ForegroundColor Green
    exit
}

# Путь к агенту считается от расположения этого скрипта
$agent = Join-Path (Split-Path $PSScriptRoot -Parent) 'agent\CleanS-Agent.ps1'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$agent`""
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
# Наивысшие права: агенту нужен доступ администратора без окна UAC
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Highest
Register-ScheduledTask -TaskName $Name -Action $action -Trigger $trigger -Principal $principal -Force | Out-Null
Write-Host "Автозапуск '$Name' установлен: агент стартует при входе в Windows." -ForegroundColor Green
