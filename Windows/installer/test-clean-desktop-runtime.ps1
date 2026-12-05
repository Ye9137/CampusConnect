# Only run on a disposable CI machine: remove the machine Desktop 10.0 runtime
# to verify that setup can direct users to the prerequisite.
param([Parameter(Mandatory=$true)][string]$Installer)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_OS -ne 'Windows') {
    throw 'This destructive prerequisite test is restricted to disposable Windows CI runners.'
}
$Installer = (Resolve-Path $Installer).Path
. (Join-Path $PSScriptRoot 'install-desktop-runtime.ps1')
$metadata = Get-Content (Join-Path $PSScriptRoot 'desktop-runtime.json') -Raw | ConvertFrom-Json
$minimum = [version]$metadata.version
$roots = @(Get-DesktopRuntimeRoots 'x64' | Select-Object -Unique)
foreach ($key in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                  'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')) {
    foreach ($entry in @(Get-ItemProperty $key -ErrorAction SilentlyContinue)) {
        if ($entry.DisplayName -notmatch '^Microsoft Windows Desktop Runtime - 10\.0\.\d+ \(x64\)$') { continue }
        if ($entry.WindowsInstaller -eq 1 -and $entry.PSChildName -match '^\{[0-9a-fA-F-]+\}$') {
            # SDKs may register the Desktop MSI without a bundle quiet command.
            $path = Join-Path $env:WINDIR 'System32\msiexec.exe'
            $arguments = "/x $($entry.PSChildName) /qn /norestart"
        } else {
            $command = $entry.QuietUninstallString
            if (-not $command) { $command = $entry.UninstallString }
            if ($command -notmatch '^"([^"]+\.exe)"\s+(.*)$') {
                throw "Cannot silently remove Desktop Runtime: $($entry.DisplayName); command: $command"
            }
            $path = $Matches[1]
            $arguments = $Matches[2] + ' /quiet /norestart'
        }
        $process = Start-Process $path -ArgumentList $arguments -Wait -PassThru
        if ($process.ExitCode -notin @(0, 3010, 1605)) { throw "Desktop Runtime removal failed: $($process.ExitCode)" }
    }
}
# Hosted images also install SDK/runtime ZIPs without uninstall registration.
foreach ($root in $roots) {
    $directory = Join-Path $root 'shared\Microsoft.WindowsDesktop.App'
    foreach ($folder in @(Get-ChildItem $directory -Directory -ErrorAction SilentlyContinue)) {
        if ($folder.Name -match '^10\.0\.\d+$') { Remove-Item $folder.FullName -Recurse -Force }
    }
}
if (Test-DesktopRuntime 'x64' $minimum) { throw 'Clean-machine prerequisite was not established.' }
Write-Host 'CONFIRMED: no compatible .NET Desktop 10.0 runtime is available before setup.'
$target = Join-Path ([IO.Path]::GetTempPath()) ('CampusConnect clean runtime ' + [guid]::NewGuid().ToString('N'))
try {
    # WebView2 is already installed on the runner. No runtime download is needed.
    $process = Start-Process $Installer -ArgumentList "/S /SKIPWEBVIEW2 /D=$target" -Wait -PassThru
    if ($process.ExitCode -ne 3) { throw "Expected missing-runtime exit code 3, received $($process.ExitCode)." }
    if (Test-Path (Join-Path $target 'CampusConnect.exe')) { throw 'Unexpected partial installation.' }
    if (Test-DesktopRuntime 'x64' $minimum) { throw 'Setup modified the shared runtime.' }
    Write-Host 'PASS: missing runtime stops setup before deploying app files.'
} finally {
    if (Test-Path $target) { Remove-Item -LiteralPath $target -Recurse -Force }
}
