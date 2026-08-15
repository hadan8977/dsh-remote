@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0"

if exist "url.txt" (
  set /p DSH_URL=<"url.txt"
  goto :open
)

:ask
echo.
echo ================================================
echo   首次使用：请输入你的 DSH 远程网址
echo   例如：https://xxxx.trycloudflare.com
echo ================================================
set /p DSH_URL=网址:
if "%DSH_URL%"=="" goto :ask
> "url.txt" echo %DSH_URL%

:open
echo.
echo 正在打开: %DSH_URL%
echo 提示：首次使用会看到配对页，输入服务器终端显示的配对码即可。
start "" "%DSH_URL%"
endlocal
