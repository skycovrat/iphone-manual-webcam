@echo off
rem Tethercam: stop Windows from throttling the app while its window is minimized.
chcp 65001 >nul
net session >nul 2>&1
if errorlevel 1 (
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)
set "EXE=%ProgramFiles%\Tethercam\tethercam-agent.exe"
if not exist "%EXE%" (
  echo Не найден файл: "%EXE%"
  pause
  exit /b 1
)
powercfg /powerthrottling disable /path "%EXE%"
if errorlevel 1 (
  echo Команда не выполнилась, см. сообщение выше.
) else (
  echo Готово. Закройте Tethercam через значок в трее и запустите снова.
)
echo.
echo Отменить: powercfg /powerthrottling reset /path "%EXE%"
pause
