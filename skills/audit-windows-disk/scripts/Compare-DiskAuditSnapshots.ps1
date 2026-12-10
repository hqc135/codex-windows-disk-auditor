[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$CurrentSnapshot,

    [Parameter()]
    [string]$PreviousSnapshot,

    [Parameter()]
    [string]$OutputPath,

    [Parameter()]
    [long]$DirectoryGrowthAlertBytes = 2GB,

    [Parameter()]
    [long]$FileGrowthAlertBytes = 1GB
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$currentFull = (Resolve-Path -LiteralPath $CurrentSnapshot).Path
$current = Get-Content -LiteralPath $currentFull -Raw | ConvertFrom-Json
$currentTime = [DateTimeOffset]$current.CreatedUtc
if ($PreviousSnapshot) {
    $previous = Get-Content -LiteralPath $PreviousSnapshot -Raw | ConvertFrom-Json
} else {
    $previous = $null
    $historyDirectory = Split-Path -Parent $currentFull
    foreach ($entry in Get-ChildItem -LiteralPath $historyDirectory -Filter 'snapshot-*.json' -File) {
        if ($entry.FullName -eq $currentFull -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
        try {
            $candidate = Get-Content -LiteralPath $entry.FullName -Raw | ConvertFrom-Json
            if ($candidate.SchemaVersion -ne 1 -or $candidate.Root -ne $current.Root) { continue }
            $time = [DateTimeOffset]$candidate.CreatedUtc
            if ($time -lt $currentTime -and ($null -eq $previous -or $time -gt [DateTimeOffset]$previous.CreatedUtc)) {
                $previous = $candidate
            }
        } catch { continue }
    }
    if ($null -eq $previous) { throw 'No earlier snapshot for this root was found.' }
}
if ([DateTimeOffset]$previous.CreatedUtc -ge $currentTime) { throw 'Baseline must predate the current snapshot.' }
if ($current.SchemaVersion -ne 1 -or $previous.SchemaVersion -ne 1) {
    throw 'Unsupported snapshot schema version.'
}
if (-not $current.Root.Equals($previous.Root, [StringComparison]::OrdinalIgnoreCase)) {
    throw "Snapshot roots do not match: '$($current.Root)' and '$($previous.Root)'."
}

function Get-InventoryCoverage {
    param($Snapshot)

    $count = $Snapshot.PSObject.Properties['InventoryErrorCount']
    if ($null -eq $count -or ($count.Value -isnot [long] -and $count.Value -isnot [int]) -or $count.Value -lt 0) {
        return 'unknown'
    }
    if ($count.Value -gt 0) { return 'partial' }
    return 'complete'
}

$currentCoverage = Get-InventoryCoverage $current
$previousCoverage = Get-InventoryCoverage $previous
$compareTotals = $currentCoverage -eq 'complete' -and $previousCoverage -eq 'complete'

$previousDirectories = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($directory in @($previous.Directories)) {
    $previousDirectories[$directory.Path] = $directory
}

$directoryChanges = @(
    foreach ($directory in @($current.Directories)) {
        $previousBytes = $null
        $isNew = -not $previousDirectories.ContainsKey($directory.Path)
        if (-not $isNew) {
            $previousBytes = [long]$previousDirectories[$directory.Path].LogicalBytes
        }
        $growth = if ($compareTotals -and -not $isNew) { [long]$directory.LogicalBytes - $previousBytes }
        [pscustomobject]@{
            Path = $directory.Path
            DisplayPath = $directory.DisplayPath
            PreviousLogicalBytes = $previousBytes
            CurrentLogicalBytes = [long]$directory.LogicalBytes
            GrowthBytes = $growth
            GrowthPercent = if ($null -ne $growth -and $previousBytes -gt 0) {
                [math]::Round(($growth / $previousBytes) * 100, 1)
            } else { $null }
            FirstObserved = $isNew
            Alert = $null -ne $growth -and $growth -ge $DirectoryGrowthAlertBytes
        }
    }
)

$previousFiles = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($file in @($previous.LargeFiles)) {
    $previousFiles[$file.Path] = $file
}

$fileChanges = @(
    foreach ($file in @($current.LargeFiles)) {
        $previousBytes = $null
        $isNew = -not $previousFiles.ContainsKey($file.Path)
        if (-not $isNew) {
            $previousBytes = [long]$previousFiles[$file.Path].LogicalBytes
        }
        $growth = if (-not $isNew) { [long]$file.LogicalBytes - $previousBytes }
        [pscustomobject]@{
            Path = $file.Path
            DisplayPath = $file.DisplayPath
            PreviousLogicalBytes = $previousBytes
            CurrentLogicalBytes = [long]$file.LogicalBytes
            GrowthBytes = $growth
            GrowthPercent = if ($null -ne $growth -and $previousBytes -gt 0) {
                [math]::Round(($growth / $previousBytes) * 100, 1)
            } else { $null }
            FirstObserved = $isNew
            Alert = -not $isNew -and $growth -ge $FileGrowthAlertBytes
        }
    }
)

$freeGrowth = $null
if ($current.Volume -and $previous.Volume) {
    $freeGrowth = [long]$current.Volume.FreeBytes - [long]$previous.Volume.FreeBytes
}

$result = [pscustomobject]@{
    SchemaVersion = 1
    Root = $current.Root
    CurrentAuditId = $current.AuditId
    PreviousAuditId = $previous.AuditId
    CurrentCreatedUtc = $current.CreatedUtc
    PreviousCreatedUtc = $previous.CreatedUtc
    FreeSpaceChangeBytes = $freeGrowth
    CurrentInventoryCoverage = $currentCoverage
    PreviousInventoryCoverage = $previousCoverage
    LogicalBytesChange = if ($compareTotals) { [long]$current.LogicalBytes - [long]$previous.LogicalBytes }
    DirectoryAlerts = @(
        $directoryChanges |
            Where-Object Alert |
            Sort-Object GrowthBytes -Descending
    )
    FileAlerts = @(
        $fileChanges |
            Where-Object Alert |
            Sort-Object GrowthBytes -Descending
    )
    LargestDirectoryGrowth = @(
        $directoryChanges |
            Sort-Object GrowthBytes -Descending |
            Select-Object -First 100
    )
    LargestFileGrowth = @(
        $fileChanges |
            Sort-Object GrowthBytes -Descending |
            Select-Object -First 100
    )
}

if (-not $OutputPath) {
    $OutputPath = Join-Path (Split-Path -Parent $currentFull) "comparison-$([guid]::NewGuid()).json"
}
$outputFull = [IO.Path]::GetFullPath($OutputPath)
$outputParent = Split-Path -Parent $outputFull
if ($outputParent) {
    [void](New-Item -ItemType Directory -Path $outputParent -Force)
}
$result | ConvertTo-Json -Depth 8 | Out-File -NoClobber -LiteralPath $outputFull -Encoding UTF8

[pscustomobject]@{
    OutputPath = $outputFull
    DirectoryAlerts = $result.DirectoryAlerts.Count
    FileAlerts = $result.FileAlerts.Count
    FreeSpaceChangeBytes = $freeGrowth
}
