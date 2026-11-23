@echo off
rem  capture-boot.cmd -- DOUBLE-CLICK THIS FILE.
rem  1. it closes the vendor programmer if it still holds COM5
rem  2. it listens on COM5 at 115200 for 20 s
rem  3. switch the node's 24 V OFF and back ON while it says "listening"
rem  everything the node prints is saved to:
rem      D:\Projects\Autinor\tools\out\boot.txt
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0capture-boot.ps1"
