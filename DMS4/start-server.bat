@echo off
set /p GEMINI_KEY=Enter Gemini API key: 
powershell -ExecutionPolicy Bypass -File "%~dp0server.ps1" -ApiKey "%GEMINI_KEY%"
