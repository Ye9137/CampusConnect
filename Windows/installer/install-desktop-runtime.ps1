param([ValidateSet('x64', 'arm64')][string]$RuntimeArch = 'x64')
$ErrorActionPreference = 'Stop'

function Get-DesktopRuntimeRoots([string]$Architecture) {
    # Use explicit registry views: the setup executable itself is 32 bit.
    foreach ($view in @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)) {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
        try {
            $key = $base.OpenSubKey("SOFTWARE\dotnet\Setup\InstalledVersions\$Architecture")
            if ($null -ne $key) {
                try {
                    $location = [string]$key.GetValue('InstallLocation', '')
                    if ($location) { $location }
                } finally { $key.Dispose() }
            }
        } finally { $base.Dispose() }
    }
    # SDK/zip deployments may have no registry entry. Use the architecture-specific
    # machine location too; PATH and DOTNET_ROOT could name a different runtime.
    $programFiles = [Environment]::GetFolderPath('ProgramFiles')
    if ($env:ProgramW6432) { $programFiles = $env:ProgramW6432 }
    if ($Architecture -eq 'x64' -and $env:PROCESSOR_ARCHITECTURE -eq 'ARM64') {
        Join-Path $programFiles 'dotnet\x64'
    } else {
        Join-Path $programFiles 'dotnet'
    }
}

function Test-DesktopRuntime([string]$Architecture, [version]$Minimum) {
    foreach ($root in @(Get-DesktopRuntimeRoots $Architecture | Select-Object -Unique)) {
        $directory = Join-Path $root 'shared\Microsoft.WindowsDesktop.App'
        foreach ($folder in @(Get-ChildItem -LiteralPath $directory -Directory -ErrorAction SilentlyContinue)) {
            $version = $null
            if (-not [version]::TryParse($folder.Name, [ref]$version)) { continue }
            # .NET major/minor versions do not replace the requested 10.0 runtime.
            if ($version.Major -eq $Minimum.Major -and $version.Minor -eq $Minimum.Minor -and $version -ge $Minimum -and
                (Test-Path -LiteralPath (Join-Path $folder.FullName 'System.Windows.Forms.dll')) -and
                (Test-Path -LiteralPath (Join-Path $root "shared\Microsoft.NETCore.App\$version\coreclr.dll"))) {
                return $true
            }
        }
    }
    return $false
}

if ($MyInvocation.InvocationName -ne '.') {
    $metadata = Get-Content (Join-Path $PSScriptRoot 'desktop-runtime.json') -Raw | ConvertFrom-Json
    if (Test-DesktopRuntime $RuntimeArch ([version]$metadata.version)) { exit 0 }
    exit 1
}
