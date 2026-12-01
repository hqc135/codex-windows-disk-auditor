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
if (-not $PreviousSnapshot) {
    $historyDirectory = Split-Path -Parent $currentFull
    $previousCandidate = Get-ChildItem -LiteralPath $historyDirectory -Filter 'snapshot-*.json' -File |
        Where-Object FullName -ne $currentFull |
        Sort-Object LastWriteTimeUtc -Descending |
        Select-Object -First 1
    if (-not $previousCandidate) {
        throw 'No previous snapshot was found.'
    }
    $PreviousSnapshot = $previousCandidate.FullName
}

$previousFull = (Resolve-Path -LiteralPath $PreviousSnapshot).Path
$current = Get-Content -LiteralPath $currentFull -Raw | ConvertFrom-Json
$previous = Get-Content -LiteralPath $previousFull -Raw | ConvertFrom-Json

if ($current.SchemaVersion -ne 1 -or $previous.SchemaVersion -ne 1) {
    throw 'Unsupported snapshot schema version.'
}
if (-not $current.Root.Equals($previous.Root, [StringComparison]::OrdinalIgnoreCase)) {
    throw "Snapshot roots do not match: '$($current.Root)' and '$($previous.Root)'."
}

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
        $growth = if (-not $isNew) { [long]$directory.LogicalBytes - $previousBytes }
        [pscustomobject]@{
            Path = $directory.Path
            DisplayPath = $directory.DisplayPath
            PreviousLogicalBytes = $previousBytes
            CurrentLogicalBytes = [long]$directory.LogicalBytes
            GrowthBytes = $growth
            GrowthPercent = if ($previousBytes -gt 0) {
                [math]::Round(($growth / $previousBytes) * 100, 1)
            } else { $null }
            FirstObserved = $isNew
            Alert = -not $isNew -and $growth -ge $DirectoryGrowthAlertBytes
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
            GrowthPercent = if ($previousBytes -gt 0) {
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
    LogicalBytesChange = [long]$current.LogicalBytes - [long]$previous.LogicalBytes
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
    $OutputPath = Join-Path (Split-Path -Parent $currentFull) "comparison-$($previous.AuditId)-to-$($current.AuditId).json"
}
$outputFull = [IO.Path]::GetFullPath($OutputPath)
$outputParent = Split-Path -Parent $outputFull
if ($outputParent) {
    [void](New-Item -ItemType Directory -Path $outputParent -Force)
}
$result | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $outputFull -Encoding UTF8

[pscustomobject]@{
    OutputPath = $outputFull
    DirectoryAlerts = $result.DirectoryAlerts.Count
    FileAlerts = $result.FileAlerts.Count
    FreeSpaceChangeBytes = $freeGrowth
}
