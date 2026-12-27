@echo off
setlocal
cd /d "%~dp0"
where py >nul 2>nul
if %ERRORLEVEL%==0 (
    py -3 "%~dp0panel\switchitup_panel.py" %*
) else (
    python "%~dp0panel\switchitup_panel.py" %*
)
if %ERRORLEVEL% NEQ 0 (
    echo.
    echo Switchitup Panel exited with an error. Make sure Python 3 is installed.
    pause
)
