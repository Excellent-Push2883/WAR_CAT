@echo off
setlocal
cd /d "%~dp0"
echo ==================================================
echo   Executing WAR_CAT  (PharmCAT, native Java - no Docker)
echo ==================================================
echo.
wsl echo ok >nul 2>&1
if %errorlevel% neq 0 ( echo WSL not available. Open Ubuntu once, then retry. & pause & exit /b 1 )
if not exist "%~dp0WAR_CAT.sh" ( echo ERROR: WAR_CAT.sh not found here. & pause & exit /b 1 )
echo Running inside WSL... first run installs Java + PharmCAT and downloads references.
echo --------------------------------------------------------
wsl bash "./WAR_CAT.sh"
echo --------------------------------------------------------
echo Finished. Press any key to close.
pause >nul
