@echo off
REM Starts the toolkit. Run as the account you want to use, or use "Sign in..." in the app.
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0ServerUpgradeToolkit.ps1"
