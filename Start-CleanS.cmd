@echo off
chcp 65001 >nul
rem Запуск CleanS двойным щелчком: агент сам запросит права администратора
start "" http://localhost:8787
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0agent\CleanS-Agent.ps1"
