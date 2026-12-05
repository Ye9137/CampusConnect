param(
    [Parameter(Mandatory=$true)][string]$Installer,
    [Parameter(Mandatory=$true)][string]$Target
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$process = Start-Process -FilePath $Installer -PassThru
$child = $null
function Wait-WizardControl([string]$Name, [Windows.Automation.ControlType]$Type, [int]$Timeout = 30) {
    $condition = [Windows.Automation.AndCondition]::new(
        [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, $Name),
        [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty, $Type)
    )
    $deadline = [DateTime]::UtcNow.AddSeconds($Timeout)
    do {
        if ($process.HasExited) { throw "Setup exited before showing ${Name}: $($process.ExitCode)" }
        if (!$script:child -or $script:child.HasExited) {
            $match = Get-CimInstance Win32_Process -Filter "Name='CampusConnect.Setup.exe' AND ParentProcessId=$($process.Id)" |
                Select-Object -First 1
            if ($match) { $script:child = Get-Process -Id $match.ProcessId -ErrorAction SilentlyContinue }
        }
        if ($script:child) {
            $script:child.Refresh()
            if ($script:child.MainWindowHandle -ne [IntPtr]::Zero) {
                try {
                    $root = [Windows.Automation.AutomationElement]::FromHandle($script:child.MainWindowHandle)
                    $control = $root.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
                    if ($control -and !$control.Current.IsOffscreen -and $control.Current.IsEnabled) { return $control }
                } catch [Windows.Automation.ElementNotAvailableException] {
                    # WebView2 can replace its accessibility tree during route transitions.
                }
            }
        }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "The WebView2 setup did not display ${Name}."
}
function Click-WizardButton([string]$Name, [int]$Timeout = 30) {
    $button = Wait-WizardControl $Name ([Windows.Automation.ControlType]::Button) $Timeout
    $button.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
try {
    Click-WizardButton '继续'
    $directory = Wait-WizardControl '安装目录' ([Windows.Automation.ControlType]::Edit)
    $value = $directory.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    $value.SetValue($Target)
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while ($value.Current.Value -ne $Target -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 100
    }
    if ($value.Current.Value -ne $Target) {
        throw "The wizard did not accept the custom directory. Actual: [$($value.Current.Value)]"
    }
    Click-WizardButton '安装'
    Click-WizardButton '完成' 90
    if (!$process.WaitForExit(15000) -or $process.ExitCode -ne 0) { throw 'Interactive installation failed.' }
    Write-Host 'PASS: WebView2 wizard selected the custom directory and completed setup.'
} finally {
    if ($child -and !$child.HasExited) { $child.Kill() }
    if (!$process.HasExited) { $process.Kill() }
}
