@echo off
rem Double-click to set up tablet screens. It asks for administrator permission once.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Setup-Tablets.ps1" %*
