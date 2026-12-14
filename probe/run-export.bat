@echo off
cd /d "%~dp0"
rem Re-run only the exporter against the existing snapshot.
rem Exports whitelisted groups (config.json) + group-files manifest, and
rem copies group files already downloaded locally into export\files\<group>\.
rem Nothing is downloaded from QQ servers.
if exist "python\python.exe" (
  "python\python.exe" qq_export.py --db snapshot --key-file key.txt --config config.json --out-dir export --collect-files-root auto
) else (
  python qq_export.py --db snapshot --key-file key.txt --config config.json --out-dir export --collect-files-root auto
)
pause
