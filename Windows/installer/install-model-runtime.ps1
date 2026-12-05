param([ValidateSet('x64', 'arm64')][string]$RuntimeArch = 'x64')
$ErrorActionPreference = 'Stop'

function Test-ModelRuntime {
    foreach ($view in @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)) {
      $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
      try {
        $key = $baseKey.OpenSubKey("SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\$RuntimeArch")
        if ($null -eq $key) { continue }
        try {
            $version = [version](([string]$key.GetValue('Version', '0.0')) -replace '^[vV]', '')
            if ($key.GetValue('Installed', 0) -eq 1 -and $version -ge [version]'14.44.35211.0') { return $true }
        } finally { $key.Dispose() }
      } finally { $baseKey.Dispose() }
    }
    return $false
}

if (Test-ModelRuntime) { exit 0 }
exit 1
