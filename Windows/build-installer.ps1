param([ValidateSet('win-x64', 'win-arm64')][string]$Runtime = 'win-x64')
$ErrorActionPreference = 'Stop'
& (Join-Path $PSScriptRoot 'build.ps1') -Runtime $Runtime
$compiler = Get-Command makensis.exe -ErrorAction SilentlyContinue
if ($compiler) { $makensis = $compiler.Source }
else {
    $makensis = Join-Path ${env:ProgramFiles(x86)} 'NSIS/makensis.exe'
    if (-not (Test-Path $makensis)) { throw 'Install NSIS from https://nsis.sourceforge.io/Download and try again.' }
}
$setupUi = Join-Path $PSScriptRoot "work/setup-ui-$Runtime"
dotnet publish (Join-Path $PSScriptRoot 'installer/glass/CampusConnect.Setup.csproj') -c Release -r $Runtime --self-contained false -o $setupUi
if ($LASTEXITCODE -ne 0) { throw 'Installer interface build failed.' }
python (Join-Path $PSScriptRoot 'installer/build.py') --runtime $Runtime --makensis $makensis --setup-ui (Join-Path $setupUi 'CampusConnect.Setup.exe')
if ($LASTEXITCODE -ne 0) { throw 'Installer build failed.' }
