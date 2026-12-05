$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'install-desktop-runtime.ps1')
$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('CampusConnect runtime tests ' + [guid]::NewGuid().ToString('N'))
$script:roots = @{x64 = (Join-Path $sandbox 'x64'); arm64 = (Join-Path $sandbox 'arm64')}
function Get-DesktopRuntimeRoots([string]$Architecture) { $script:roots[$Architecture] }
function Add-Runtime([string]$Version, [string]$Arch = 'x64', [switch]$NoCore) {
    $desktop = Join-Path $script:roots[$Arch] "shared\Microsoft.WindowsDesktop.App\$Version"
    New-Item -ItemType Directory -Path $desktop -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $desktop 'System.Windows.Forms.dll') 'fixture'
    if (-not $NoCore) {
        $core = Join-Path $script:roots[$Arch] "shared\Microsoft.NETCore.App\$Version"
        New-Item -ItemType Directory -Path $core -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $core 'coreclr.dll') 'fixture'
    }
}
function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
try {
    $minimum = [version]'10.0.14'
    Assert (-not (Test-DesktopRuntime 'x64' $minimum)) 'Missing runtime was accepted.'
    foreach ($version in @('8.0.30', '9.0.20', '11.0.0', '10.0.14-preview.1', '10.0.13')) { Add-Runtime $version }
    Assert (-not (Test-DesktopRuntime 'x64' $minimum)) 'An incompatible major, preview or old patch was accepted.'
    Add-Runtime '10.0.14' -Arch arm64
    Assert (-not (Test-DesktopRuntime 'x64' $minimum)) 'Wrong architecture was accepted.'
    Add-Runtime '10.0.14' -NoCore
    Assert (-not (Test-DesktopRuntime 'x64' $minimum)) 'Desktop-only partial installation was accepted.'
    Add-Runtime '10.0.14'
    Assert (Test-DesktopRuntime 'x64' $minimum) 'Compatible runtime was not detected.'
    Add-Runtime '10.0.15'
    Remove-Item -LiteralPath (Join-Path $script:roots.x64 'shared\Microsoft.WindowsDesktop.App\10.0.14') -Recurse -Force
    Assert (Test-DesktopRuntime 'x64' $minimum) 'A newer compatible patch was not detected.'
    Write-Host 'PASS: runtime architecture, integrity and patch checks.'
} finally {
    Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}
