[CmdletBinding()]
param(
    [Parameter()]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [string]$Root = 'C:\',

    [Parameter()]
    [string]$OutputDirectory = (Join-Path $PWD 'disk-audit-output'),

    [Parameter()]
    [string]$HistoryDirectory = (Join-Path $PWD 'disk-audit-history'),

    [Parameter()]
    [ValidateRange(1, 1048576)]
    [int]$LargeFileMB = 256,

    [Parameter()]
    [ValidateRange(1, 36500)]
    [int]$StaleDays = 365,

    [Parameter()]
    [ValidateRange(10, 1000)]
    [int]$TopCount = 100,

    [Parameter()]
    [ValidateRange(1, 1048576)]
    [int]$SnapshotDirectoryMinMB = 50,

    [Parameter()]
    [switch]$MeasureAllocatedSize,

    [Parameter()]
    [switch]$Quarterly,

    [Parameter()]
    [switch]$SkipSystemContext
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Convert-ToDisplayPath {
    param([Parameter(Mandatory)][string]$Path)

    $userProfilePath = [Environment]::GetFolderPath('UserProfile')
    if ($userProfilePath -and $Path.StartsWith($userProfilePath, [StringComparison]::OrdinalIgnoreCase)) {
        return '%USERPROFILE%' + $Path.Substring($userProfilePath.Length)
    }
    return $Path
}

function Add-LongValue {
    param(
        [Parameter(Mandatory)]$Dictionary,
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][long]$Value
    )

    if ($Dictionary.ContainsKey($Key)) {
        $Dictionary[$Key] = [long]$Dictionary[$Key] + $Value
    } else {
        $Dictionary[$Key] = $Value
    }
}

function Test-IsInsideRoot {
    param(
        [Parameter(Mandatory)][string]$Candidate,
        [Parameter(Mandatory)][string]$RootWithoutTrailingSeparator,
        [Parameter(Mandatory)][string]$RootPrefix
    )

    return $Candidate.Equals($RootWithoutTrailingSeparator, [StringComparison]::OrdinalIgnoreCase) -or
        $Candidate.StartsWith($RootPrefix, [StringComparison]::OrdinalIgnoreCase)
}

function Add-FileToDirectoryTotal {
    param(
        [Parameter(Mandatory)][string]$DirectoryPath,
        [Parameter(Mandatory)][long]$LogicalBytes,
        [Parameter(Mandatory)][long]$AllocatedBytes,
        [Parameter(Mandatory)]$LogicalDictionary,
        [Parameter(Mandatory)]$AllocatedDictionary,
        [Parameter(Mandatory)]$CountDictionary,
        [Parameter(Mandatory)][string]$RootWithoutTrailingSeparator,
        [Parameter(Mandatory)][string]$RootPrefix
    )

    $cursor = $DirectoryPath.TrimEnd('\')
    while ($cursor -and (Test-IsInsideRoot -Candidate $cursor -RootWithoutTrailingSeparator $RootWithoutTrailingSeparator -RootPrefix $RootPrefix)) {
        Add-LongValue -Dictionary $LogicalDictionary -Key $cursor -Value $LogicalBytes
        if ($AllocatedBytes -ge 0) {
            Add-LongValue -Dictionary $AllocatedDictionary -Key $cursor -Value $AllocatedBytes
        }
        Add-LongValue -Dictionary $CountDictionary -Key $cursor -Value 1

        if ($cursor.Equals($RootWithoutTrailingSeparator, [StringComparison]::OrdinalIgnoreCase)) {
            break
        }

        $parent = [IO.Directory]::GetParent($cursor)
        if ($null -eq $parent) {
            break
        }
        $cursor = $parent.FullName.TrimEnd('\')
    }
}

if ($MeasureAllocatedSize -and -not ('DiskAudit.NativeMethods' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace DiskAudit
{
    public static class NativeMethods
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetCompressedFileSizeW(
            string lpFileName,
            out uint lpFileSizeHigh
        );

        public static long GetAllocatedSize(string path)
        {
            uint high;
            uint low = GetCompressedFileSizeW(path, out high);
            int error = Marshal.GetLastWin32Error();
            if (low == 0xFFFFFFFF && error != 0)
            {
                throw new Win32Exception(error);
            }
            return ((long)high << 32) | low;
        }
    }
}
'@
}

$startedUtc = [DateTime]::UtcNow
$rootResolved = (Resolve-Path -LiteralPath $Root).Path
$rootTrimmed = $rootResolved.TrimEnd('\')
if ($rootTrimmed -match '^[A-Za-z]:$') {
    $rootPrefix = $rootTrimmed + '\'
} else {
    $rootPrefix = $rootTrimmed + '\'
}

$outputFull = [IO.Path]::GetFullPath($OutputDirectory)
$historyFull = [IO.Path]::GetFullPath($HistoryDirectory)
[void](New-Item -ItemType Directory -Path $outputFull -Force)
[void](New-Item -ItemType Directory -Path $historyFull -Force)

$directoryLogical = [Collections.Generic.Dictionary[string,long]]::new([StringComparer]::OrdinalIgnoreCase)
$directoryAllocated = [Collections.Generic.Dictionary[string,long]]::new([StringComparer]::OrdinalIgnoreCase)
$directoryFiles = [Collections.Generic.Dictionary[string,long]]::new([StringComparer]::OrdinalIgnoreCase)
$extensionStats = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
$stack = [Collections.Generic.Stack[string]]::new()
$stack.Push($rootResolved)

$largeFiles = [Collections.Generic.List[object]]::new()
$reparsePoints = [Collections.Generic.List[object]]::new()
$scanErrors = [Collections.Generic.List[object]]::new()
$staleLogicalBytes = [long]0
$staleFileCount = [long]0
$fileCount = [long]0
$directoryCount = [long]0
$logicalTotal = [long]0
$allocatedTotal = [long]0
$allocatedFailures = [long]0
$largeThreshold = [long]$LargeFileMB * 1MB
$staleBeforeUtc = [DateTime]::UtcNow.AddDays(-$StaleDays)

$enumerationOptions = [IO.EnumerationOptions]::new()
$enumerationOptions.AttributesToSkip = [IO.FileAttributes]0
$enumerationOptions.IgnoreInaccessible = $true
$enumerationOptions.RecurseSubdirectories = $false
$enumerationOptions.ReturnSpecialDirectories = $false

while ($stack.Count -gt 0) {
    $directoryPath = $stack.Pop()
    $directoryCount++

    try {
        $directoryInfo = [IO.DirectoryInfo]::new($directoryPath)
        $entries = $directoryInfo.EnumerateFileSystemInfos('*', $enumerationOptions)
        foreach ($entry in $entries) {
            try {
                $isReparse = ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0
                if ($entry -is [IO.DirectoryInfo]) {
                    if ($isReparse) {
                        if ($reparsePoints.Count -lt 500) {
                            $reparsePoints.Add([pscustomobject]@{
                                Path = $entry.FullName
                                DisplayPath = Convert-ToDisplayPath $entry.FullName
                                LastWriteUtc = $entry.LastWriteTimeUtc.ToString('o')
                            })
                        }
                        continue
                    }
                    $stack.Push($entry.FullName)
                    continue
                }

                if (-not ($entry -is [IO.FileInfo])) {
                    continue
                }

                $fileCount++
                $logical = [long]$entry.Length
                $allocated = [long]-1
                if ($MeasureAllocatedSize) {
                    try {
                        $allocated = [DiskAudit.NativeMethods]::GetAllocatedSize($entry.FullName)
                        $allocatedTotal += $allocated
                    } catch {
                        $allocatedFailures++
                    }
                }

                $logicalTotal += $logical
                Add-FileToDirectoryTotal `
                    -DirectoryPath $entry.DirectoryName `
                    -LogicalBytes $logical `
                    -AllocatedBytes $allocated `
                    -LogicalDictionary $directoryLogical `
                    -AllocatedDictionary $directoryAllocated `
                    -CountDictionary $directoryFiles `
                    -RootWithoutTrailingSeparator $rootTrimmed `
                    -RootPrefix $rootPrefix

                $extension = [IO.Path]::GetExtension($entry.Name)
                if ([string]::IsNullOrWhiteSpace($extension)) {
                    $extension = '[no extension]'
                } else {
                    $extension = $extension.ToLowerInvariant()
                }
                if (-not $extensionStats.ContainsKey($extension)) {
                    $extensionStats[$extension] = [pscustomobject]@{
                        Extension = $extension
                        Files = [long]0
                        LogicalBytes = [long]0
                    }
                }
                $extensionStats[$extension].Files = [long]$extensionStats[$extension].Files + 1
                $extensionStats[$extension].LogicalBytes = [long]$extensionStats[$extension].LogicalBytes + $logical

                if ($entry.LastWriteTimeUtc -lt $staleBeforeUtc) {
                    $staleFileCount++
                    $staleLogicalBytes += $logical
                }

                if ($logical -ge $largeThreshold) {
                    $largeFiles.Add([pscustomobject]@{
                        Path = $entry.FullName
                        DisplayPath = Convert-ToDisplayPath $entry.FullName
                        LogicalBytes = $logical
                        AllocatedBytes = if ($allocated -ge 0) { $allocated } else { $null }
                        LastWriteUtc = $entry.LastWriteTimeUtc.ToString('o')
                        Extension = $extension
                    })
                }
            } catch {
                if ($scanErrors.Count -lt 500) {
                    $scanErrors.Add([pscustomobject]@{
                        Path = $entry.FullName
                        Error = $_.Exception.Message
                    })
                }
            }
        }
    } catch {
        if ($scanErrors.Count -lt 500) {
            $scanErrors.Add([pscustomobject]@{
                Path = $directoryPath
                Error = $_.Exception.Message
            })
        }
    }
}

$directoryRows = foreach ($pair in $directoryLogical.GetEnumerator()) {
    $allocatedValue = $null
    if ($directoryAllocated.ContainsKey($pair.Key)) {
        $allocatedValue = [long]$directoryAllocated[$pair.Key]
    }
    [pscustomobject]@{
        Path = $pair.Key
        DisplayPath = Convert-ToDisplayPath $pair.Key
        LogicalBytes = [long]$pair.Value
        AllocatedBytes = $allocatedValue
        Files = if ($directoryFiles.ContainsKey($pair.Key)) { [long]$directoryFiles[$pair.Key] } else { [long]0 }
    }
}

$topDirectories = @($directoryRows | Sort-Object LogicalBytes -Descending | Select-Object -First $TopCount)
$topFiles = @($largeFiles | Sort-Object LogicalBytes -Descending | Select-Object -First $TopCount)
$topExtensions = @($extensionStats.Values | Sort-Object LogicalBytes -Descending | Select-Object -First 50)

$duplicateGroups = @()
if ($Quarterly) {
    $sameSizeGroups = @($largeFiles | Group-Object LogicalBytes | Where-Object Count -gt 1)
    $duplicateRows = [Collections.Generic.List[object]]::new()
    foreach ($sizeGroup in $sameSizeGroups) {
        foreach ($file in $sizeGroup.Group) {
            try {
                $hash = (Get-FileHash -LiteralPath $file.Path -Algorithm SHA256).Hash
                $duplicateRows.Add([pscustomobject]@{
                    Hash = $hash
                    Path = $file.Path
                    DisplayPath = $file.DisplayPath
                    LogicalBytes = $file.LogicalBytes
                })
            } catch {
                if ($scanErrors.Count -lt 500) {
                    $scanErrors.Add([pscustomobject]@{
                        Path = $file.Path
                        Error = "Hash failed: $($_.Exception.Message)"
                    })
                }
            }
        }
    }

    $duplicateGroups = @(
        $duplicateRows |
            Group-Object Hash |
            Where-Object Count -gt 1 |
            ForEach-Object {
                [pscustomobject]@{
                    Hash = $_.Name
                    Copies = $_.Count
                    LogicalBytesEach = [long]$_.Group[0].LogicalBytes
                    PotentialDuplicateBytes = [long](($_.Count - 1) * $_.Group[0].LogicalBytes)
                    Files = @($_.Group | Select-Object Path, DisplayPath)
                }
            } |
            Sort-Object PotentialDuplicateBytes -Descending
    )
}

$hardLinkCandidates = @()
if ($Quarterly) {
    $hardLinkCandidates = @(
        foreach ($file in ($topFiles | Select-Object -First 30)) {
            try {
                $links = @(& fsutil hardlink list $file.Path 2>$null | Where-Object { $_ -match '^\\' })
                if ($links.Count -gt 1) {
                    [pscustomobject]@{
                        Path = $file.Path
                        DisplayPath = $file.DisplayPath
                        LinkCount = $links.Count
                        Links = $links
                    }
                }
            } catch {
                continue
            }
        }
    )
}

$volume = $null
$rootObject = Get-Item -LiteralPath $rootResolved
if ($rootObject.PSDrive) {
    $driveLetter = $rootObject.PSDrive.Name
    $logicalDisk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$driveLetter`:'" -ErrorAction SilentlyContinue
    if ($logicalDisk) {
        $volume = [pscustomobject]@{
            DeviceId = $logicalDisk.DeviceID
            SizeBytes = [long]$logicalDisk.Size
            FreeBytes = [long]$logicalDisk.FreeSpace
            UsedBytes = [long]($logicalDisk.Size - $logicalDisk.FreeSpace)
            FileSystem = $logicalDisk.FileSystem
            VolumeName = $logicalDisk.VolumeName
        }
    }
}

$timestamp = $startedUtc.ToString('yyyyMMddTHHmmssfffZ')
$auditId = "audit-$timestamp"
$snapshotPath = Join-Path $historyFull "snapshot-$timestamp.json"
$resultPath = Join-Path $outputFull "$auditId.json"

$snapshotDirectories = @(
    $directoryRows |
        Where-Object {
            $_.LogicalBytes -ge ([long]$SnapshotDirectoryMinMB * 1MB) -or
            $_.Path.Equals($rootTrimmed, [StringComparison]::OrdinalIgnoreCase)
        } |
        Sort-Object Path |
        Select-Object Path, DisplayPath, LogicalBytes, AllocatedBytes, Files
)

$snapshot = [pscustomobject]@{
    SchemaVersion = 1
    AuditId = $auditId
    CreatedUtc = $startedUtc.ToString('o')
    Root = $rootResolved
    Volume = $volume
    FileCount = $fileCount
    DirectoryCount = $directoryCount
    LogicalBytes = $logicalTotal
    AllocatedBytes = if ($MeasureAllocatedSize) { $allocatedTotal } else { $null }
    Directories = $snapshotDirectories
    LargeFiles = @($topFiles)
}
$snapshot | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $snapshotPath -Encoding UTF8

$systemContextPath = $null
if (-not $SkipSystemContext -and $env:SystemDrive) {
    $systemRoot = [IO.Path]::GetFullPath($env:SystemDrive + '\').TrimEnd('\')
    if ($rootTrimmed.Equals($systemRoot, [StringComparison]::OrdinalIgnoreCase)) {
        $contextScript = Join-Path $PSScriptRoot 'Get-WindowsStorageContext.ps1'
        if (Test-Path -LiteralPath $contextScript) {
            $systemContextPath = Join-Path $outputFull "$auditId-system-context.json"
            & $contextScript -OutputPath $systemContextPath
        }
    }
}

$result = [pscustomobject]@{
    SchemaVersion = 1
    AuditId = $auditId
    StartedUtc = $startedUtc.ToString('o')
    FinishedUtc = [DateTime]::UtcNow.ToString('o')
    Root = $rootResolved
    Options = [pscustomobject]@{
        LargeFileMB = $LargeFileMB
        StaleDays = $StaleDays
        TopCount = $TopCount
        SnapshotDirectoryMinMB = $SnapshotDirectoryMinMB
        MeasureAllocatedSize = [bool]$MeasureAllocatedSize
        Quarterly = [bool]$Quarterly
    }
    Volume = $volume
    Summary = [pscustomobject]@{
        FileCount = $fileCount
        DirectoryCount = $directoryCount
        LogicalBytes = $logicalTotal
        AllocatedBytes = if ($MeasureAllocatedSize) { $allocatedTotal } else { $null }
        AllocatedBytesMayDoubleCountHardLinks = [bool]$MeasureAllocatedSize
        AllocatedMeasurementFailures = $allocatedFailures
        StaleFileCount = $staleFileCount
        StaleLogicalBytes = $staleLogicalBytes
        ReparsePointsSkipped = $reparsePoints.Count
        RecordedErrors = $scanErrors.Count
    }
    TopDirectories = $topDirectories
    TopFiles = $topFiles
    TopExtensions = $topExtensions
    DuplicateGroups = $duplicateGroups
    HardLinkCandidates = $hardLinkCandidates
    ReparsePoints = @($reparsePoints)
    Errors = @($scanErrors)
    SnapshotPath = $snapshotPath
    SystemContextPath = $systemContextPath
}
$result | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $resultPath -Encoding UTF8

$historyCutoff = [DateTime]::UtcNow.AddMonths(-12)
Get-ChildItem -LiteralPath $historyFull -Filter 'snapshot-*.json' -File -ErrorAction SilentlyContinue |
    Where-Object LastWriteTimeUtc -lt $historyCutoff |
    ForEach-Object {
        Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
    }

[pscustomobject]@{
    AuditId = $auditId
    ResultPath = $resultPath
    SnapshotPath = $snapshotPath
    SystemContextPath = $systemContextPath
    FileCount = $fileCount
    DirectoryCount = $directoryCount
    LogicalBytes = $logicalTotal
    FreeBytes = if ($volume) { $volume.FreeBytes } else { $null }
}
