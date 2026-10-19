@echo off
cd /d "%~dp0"
call npm install capstone-wasm --no-audit --no-fund > install.log 2>&1
echo EXIT=%ERRORLEVEL%>> install.log
