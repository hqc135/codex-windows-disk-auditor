[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$OutputPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-NativeCapture {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter()][string[]]$Arguments = @()
    )

    if (-not (Get-Command $FilePath -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{
            Available = $false
            ExitCode = $null
            Output = @()
        }
    }

    try {
        $output = @(& $FilePath @Arguments 2>&1 | ForEach-Object { $_.ToString() })
        return [pscustomobject]@{
            Available = $true
            ExitCode = $LASTEXITCODE
            Output = $output
        }
    } catch {
        return [pscustomobject]@{
            Available = $true
            ExitCode = $null
            Output = @($_.Exception.Message)
        }
    }
}

function Get-ExecutableFromCommandLine {
    param([Parameter()][AllowEmptyString()][string]$CommandLine)

    if ([string]::IsNullOrWhiteSpace($CommandLine)) {
        return $null
    }

    $expanded = [Environment]::ExpandEnvironmentVariables($CommandLine.Trim())
    if ($expanded.StartsWith('"')) {
        $closingQuote = $expanded.IndexOf('"', 1)
        if ($closingQuote -gt 1) {
            return $expanded.Substring(1, $closingQuote - 1)
        }
    }

    $exeMatch = [regex]::Match($expanded, '^[^"]*?\.exe', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($exeMatch.Success) {
        return $exeMatch.Value.Trim()
    }
    return ($expanded -split '\s+')[0]
}

$startedUtc = [DateTime]::UtcNow
$outputFull = [IO.Path]::GetFullPath($OutputPath)
$outputParent = [IO.Path]::GetDirectoryName($outputFull)
if ($outputParent) {
    [void](New-Item -ItemType Directory -Path $outputParent -Force)
}

$systemDrive = if ($env:SystemDrive) { $env:SystemDrive } else { 'C:' }
$logicalDisk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$systemDrive'" -ErrorAction SilentlyContinue
$pageFiles = @(
    Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue |
        Select-Object Name, AllocatedBaseSize, CurrentUsage, PeakUsage, TempPageFile
)

$structuralFiles = @(
    'pagefile.sys',
    'hiberfil.sys',
    'swapfile.sys',
    'MEMORY.DMP'
) | ForEach-Object {
    $path = Join-Path ($systemDrive + '\') $_
    $item = Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    [pscustomobject]@{
        Path = $path
        Exists = [bool]$item
        LogicalBytes = if ($item) { [long]$item.Length } else { $null }
        LastWriteUtc = if ($item) { $item.LastWriteTimeUtc.ToString('o') } else { $null }
    }
}

$installerRoots = @(
    'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData\*\Products\*\InstallProperties'
)
$registeredInstallerPackages = @(
    Get-ItemProperty $installerRoots -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalPackage } |
        ForEach-Object {
            [pscustomobject]@{
                DisplayName = $_.DisplayName
                DisplayVersion = $_.DisplayVersion
                LocalPackage = $_.LocalPackage
                Exists = Test-Path -LiteralPath $_.LocalPackage
            }
        }
)

$installerDirectory = Join-Path $env:windir 'Installer'
$installerMeasure = Get-ChildItem -LiteralPath $installerDirectory -Force -File -Recurse -ErrorAction SilentlyContinue |
    Measure-Object Length -Sum

$uninstallRoots = @(
    'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'Registry::HKEY_CURRENT_USER\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
)
$uninstallProducts = @(
    Get-ItemProperty $uninstallRoots -ErrorAction SilentlyContinue |
        Where-Object {
            $_ -and $_.PSObject.Properties['DisplayName'] -and $_.DisplayName
        } |
        Select-Object DisplayName, DisplayVersion, Publisher, InstallLocation, InstallDate, UninstallString, PSPath
)

$appxErrors = [Collections.Generic.List[string]]::new()
$appxPackages = @()
try {
    $appxPackages = @(
        Get-AppxPackage -AllUsers -ErrorAction Stop |
            Select-Object Name, PackageFullName, Version, Status, InstallLocation
    )
} catch {
    $appxErrors.Add($_.Exception.Message)
    try {
        $appxPackages = @(
            Get-AppxPackage -ErrorAction Stop |
                Select-Object Name, PackageFullName, Version, Status, InstallLocation
        )
    } catch {
        $appxErrors.Add($_.Exception.Message)
    }
}

$serviceRows = @(
    Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
        ForEach-Object {
            $exe = Get-ExecutableFromCommandLine $_.PathName
            $checkable = $exe -and [IO.Path]::IsPathRooted($exe) -and
                -not $exe.EndsWith('\svchost.exe', [StringComparison]::OrdinalIgnoreCase)
            [pscustomobject]@{
                Name = $_.Name
                DisplayName = $_.DisplayName
                State = $_.State
                StartMode = $_.StartMode
                PathName = $_.PathName
                Executable = $exe
                ExecutableMissing = if ($checkable) { -not (Test-Path -LiteralPath $exe) } else { $false }
            }
        }
)

$scheduledTaskErrors = [Collections.Generic.List[string]]::new()
$scheduledTaskRows = @()
try {
    $scheduledTaskRows = @(
        Get-ScheduledTask -ErrorAction Stop |
            ForEach-Object {
                $task = $_
                foreach ($action in @($task.Actions)) {
                    if (-not $action.Execute) {
                        continue
                    }
                    $expanded = [Environment]::ExpandEnvironmentVariables($action.Execute)
                    $checkable = [IO.Path]::IsPathRooted($expanded)
                    [pscustomobject]@{
                        TaskPath = $task.TaskPath
                        TaskName = $task.TaskName
                        State = $task.State
                        Execute = $expanded
                        Arguments = $action.Arguments
                        ExecutableMissing = if ($checkable) { -not (Test-Path -LiteralPath $expanded) } else { $false }
                    }
                }
            }
    )
} catch {
    $scheduledTaskErrors.Add($_.Exception.Message)
}

$sessionManager = Get-ItemProperty `
    -Path 'Registry::HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Session Manager' `
    -ErrorAction SilentlyContinue
$pendingRename = $null
if ($sessionManager -and $sessionManager.PSObject.Properties['PendingFileRenameOperations']) {
    $pendingRename = $sessionManager.PendingFileRenameOperations
}

$rebootSignals = [pscustomobject]@{
    ComponentBasedServicing = Test-Path 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
    WindowsUpdate = Test-Path 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    PendingFileRenameOperations = [bool]$pendingRename
}

$relevantServices = @(
    Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -match '^(wuauserv|bits|msiserver|InstallService|UsoSvc|TrustedInstaller)$'
        } |
        Select-Object Name, State, StartMode
)

$dism = Invoke-NativeCapture -FilePath 'dism.exe' -Arguments @('/Online', '/Cleanup-Image', '/AnalyzeComponentStore', '/English')
$vss = Invoke-NativeCapture -FilePath 'vssadmin.exe' -Arguments @('list', 'shadowstorage', "/for=$systemDrive")
$power = Invoke-NativeCapture -FilePath 'powercfg.exe' -Arguments @('/a')
$wsl = Invoke-NativeCapture -FilePath 'wsl.exe' -Arguments @('--list', '--verbose')

$docker = [pscustomobject]@{
    Available = [bool](Get-Command docker.exe -ErrorAction SilentlyContinue)
    DesktopRunning = [bool](Get-Process -Name 'Docker Desktop' -ErrorAction SilentlyContinue)
    SystemDf = $null
}
if ($docker.Available -and $docker.DesktopRunning) {
    $docker.SystemDf = Invoke-NativeCapture -FilePath 'docker.exe' -Arguments @('system', 'df', '--verbose')
}

$result = [pscustomobject]@{
    SchemaVersion = 1
    StartedUtc = $startedUtc.ToString('o')
    FinishedUtc = [DateTime]::UtcNow.ToString('o')
    IsElevated = (
        [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    Volume = if ($logicalDisk) {
        [pscustomobject]@{
            DeviceId = $logicalDisk.DeviceID
            SizeBytes = [long]$logicalDisk.Size
            FreeBytes = [long]$logicalDisk.FreeSpace
            FileSystem = $logicalDisk.FileSystem
        }
    } else { $null }
    StructuralFiles = $structuralFiles
    PageFiles = $pageFiles
    ComponentStore = $dism
    ShadowStorage = $vss
    PowerCapabilities = $power
    Installer = [pscustomobject]@{
        Directory = $installerDirectory
        LogicalBytes = [long]$installerMeasure.Sum
        FileCount = $installerMeasure.Count
        RegisteredLocalPackages = $registeredInstallerPackages.Count
        MissingRegisteredLocalPackages = @($registeredInstallerPackages | Where-Object { -not $_.Exists })
        RegisteredPackages = $registeredInstallerPackages
    }
    UninstallProducts = $uninstallProducts
    Appx = [pscustomobject]@{
        Packages = $appxPackages
        Errors = @($appxErrors)
    }
    Services = [pscustomobject]@{
        MissingExecutable = @($serviceRows | Where-Object ExecutableMissing)
        RelevantUpdateAndInstallerServices = $relevantServices
    }
    ScheduledTasks = [pscustomobject]@{
        MissingExecutable = @($scheduledTaskRows | Where-Object ExecutableMissing)
        Errors = @($scheduledTaskErrors)
    }
    RebootPending = $rebootSignals
    Wsl = $wsl
    Docker = $docker
}

$result | ConvertTo-Json -Depth 12 | Out-File -NoClobber -LiteralPath $outputFull -Encoding UTF8

[pscustomobject]@{
    OutputPath = $outputFull
    IsElevated = $result.IsElevated
    AppxPackages = $appxPackages.Count
    InstallerPackages = $registeredInstallerPackages.Count
    MissingInstallerPackages = @($registeredInstallerPackages | Where-Object { -not $_.Exists }).Count
    MissingServiceExecutables = @($serviceRows | Where-Object ExecutableMissing).Count
    MissingTaskExecutables = @($scheduledTaskRows | Where-Object ExecutableMissing).Count
}
