$ErrorActionPreference = 'Stop'
$dir = $PSScriptRoot
Set-Location $dir
Write-Host 'STEP 1: download embeddable Python 3.12.8'
Invoke-WebRequest -Uri 'https://www.python.org/ftp/python/3.12.8/python-3.12.8-embed-amd64.zip' -OutFile 'python-embed.zip'
Write-Host 'STEP 2: expand'
Expand-Archive -Path 'python-embed.zip' -DestinationPath 'python' -Force
Write-Host 'STEP 3: enable site in python312._pth'
(Get-Content 'python\python312._pth') -replace '#import site','import site' | Set-Content 'python\python312._pth'
Write-Host 'STEP 4: get-pip'
Invoke-WebRequest -Uri 'https://bootstrap.pypa.io/get-pip.py' -OutFile 'python\get-pip.py'
& '.\python\python.exe' 'python\get-pip.py'
Write-Host 'STEP 5: pip install sqlcipher3-wheels'
& '.\python\python.exe' -m pip install sqlcipher3-wheels
Write-Host 'STEP 6: version check'
& '.\python\python.exe' --version
Write-Host 'PYTHON READY'
