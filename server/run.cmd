@echo off
cd /d "%~dp0"
set PYTHONIOENCODING=utf-8
set PYTHONUTF8=1
chcp 65001 >nul

if not exist .venv (
  py -3 -m venv .venv
)

.\.venv\Scripts\python.exe -m pip install -r requirements.txt
if errorlevel 1 exit /b 1
.\.venv\Scripts\python.exe app.py
