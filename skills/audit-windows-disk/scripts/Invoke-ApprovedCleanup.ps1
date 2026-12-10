[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$ManifestPath,

    [Parameter()]
    [string]$OutputPath,

    [string]$DryRunPath,

    [Parameter()]
    [switch]$Execute,

    [Parameter()]
    [string]$ApprovalToken
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-OptionalProperty {
    param(
        [Parameter(Mandatory)]$Object,
        [Parameter(Mandatory)][string]$Name,
        $Default = $null
    )

    $property = $Object.PSObject.Properties[$Name]
    if ($property) {
        return $property.Value
    }
    return $Default
}

if (-not ('DiskAudit.FileIdentity' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'FileIdentity.cs') }

function Get-TargetState {
    param([IO.FileSystemInfo]$RootItem)
    $pending = [Collections.Generic.Stack[IO.FileSystemInfo]]::new()
    $pending.Push($RootItem)
    $rows = [Collections.Generic.List[string]]::new()
    $entries = [Collections.Generic.List[object]]::new()
    $bytes = [long]0
    while ($pending.Count) {
        $entry = $pending.Pop()
        $identity = [DiskAudit.FileIdentity]::Read($entry.FullName)
        $length = 0
        if ($entry -is [IO.DirectoryInfo]) {
            foreach ($child in $entry.EnumerateFileSystemInfos()) { $pending.Push($child) }
        } else {
            $length = $entry.Length
            $bytes += $length
        }
        $entries.Add([pscustomobject]@{
            Path = $entry.FullName
            Key = $identity.Key
            Directory = $entry -is [IO.DirectoryInfo]
            Length = $length
            WriteTime = $entry.LastWriteTimeUtc.ToFileTimeUtc()
        })
        $rows.Add("$($entry.FullName)|$($identity.Key)|$length|$($entry.LastWriteTimeUtc.Ticks)|$($entry.Attributes)")
    }
    $rows.Sort([StringComparer]::Ordinal)
    $data = [Text.Encoding]::UTF8.GetBytes(($rows -join "`n"))
    [pscustomobject]@{ Entries = $entries; Bytes = $bytes; Digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($data)) }
}

function Test-ReparseInAncestry {
    param([Parameter(Mandatory)][string]$Path)

    $cursor = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    while ($cursor) {
        if (($cursor.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            return $true
        }
        $parentPath = Split-Path -Parent $cursor.FullName
        if (-not $parentPath -or $parentPath -eq $cursor.FullName) {
            break
        }
        $cursor = Get-Item -LiteralPath $parentPath -Force -ErrorAction Stop
    }
    return $false
}

function Test-ProtectedTarget {
    param([Parameter(Mandatory)][string]$Path)

    $absolute = [IO.Path]::GetFullPath($Path)
    $candidate = $absolute.TrimEnd('\')
    $exactRoots = @(
        [IO.Path]::GetPathRoot($absolute),
        $env:windir,
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:ProgramData,
        [Environment]::GetFolderPath('UserProfile'),
        [Environment]::GetFolderPath('Desktop'),
        [Environment]::GetFolderPath('MyDocuments')
    ) | Where-Object { $_ } | ForEach-Object { [IO.Path]::GetFullPath($_).TrimEnd('\') }

    foreach ($root in $exactRoots) {
        if ($candidate.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or
            $root.StartsWith($candidate + '\', [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    $protectedTrees = @(
        (Join-Path $env:windir 'System32'),
        (Join-Path $env:windir 'SysWOW64'),
        (Join-Path $env:windir 'WinSxS'),
        (Join-Path $env:windir 'Installer'),
        (Join-Path $env:windir 'servicing'),
        (Join-Path $env:windir 'Boot'),
        (Join-Path $env:ProgramFiles 'WindowsApps')
    )
    foreach ($tree in $protectedTrees) {
        $treeFull = [IO.Path]::GetFullPath($tree).TrimEnd('\')
        if (
            $candidate.Equals($treeFull, [StringComparison]::OrdinalIgnoreCase) -or
            $candidate.StartsWith($treeFull + '\', [StringComparison]::OrdinalIgnoreCase)
        ) {
            return $true
        }
    }

    $protectedLeafNames = @(
        'pagefile.sys',
        'hiberfil.sys',
        'swapfile.sys',
        'bootmgr',
        'ntldr',
        'bootnxt'
    )
    return $protectedLeafNames -contains [IO.Path]::GetFileName($candidate).ToLowerInvariant()
}

$manifestFull = (Resolve-Path -LiteralPath $ManifestPath).Path
$startedUtc = [DateTime]::UtcNow
$manifestBytes = [IO.File]::ReadAllBytes($manifestFull)
$manifestDigest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($manifestBytes))
$manifest = [Text.Encoding]::UTF8.GetString($manifestBytes).TrimStart([char]0xFEFF) | ConvertFrom-Json
if (-not (Get-OptionalProperty $manifest 'reportId')) { throw 'Missing reportId.' }
if ((Get-OptionalProperty -Object $manifest -Name 'schemaVersion') -ne 1) {
    throw 'Unsupported or missing cleanup manifest schemaVersion.'
}

$items = @(Get-OptionalProperty -Object $manifest -Name 'items' -Default @())
if ($items.Count -eq 0) {
    throw 'The cleanup manifest contains no items.'
}

if ($Execute -and $ApprovalToken -cne 'APPROVE_EXACT_TARGETS') {
    throw 'Execution requires -ApprovalToken APPROVE_EXACT_TARGETS.'
}

if ($Execute) {
    if (-not $DryRunPath) { throw 'Supply the successful preflight report with -DryRunPath.' }
    $receipt = Get-Content -Raw -LiteralPath $DryRunPath | ConvertFrom-Json
    if ($receipt.Mode -cne 'dry-run' -or $receipt.ManifestDigest -cne $manifestDigest -or
        $receipt.ReportId -cne $manifest.reportId -or $receipt.Items.Count -ne $items.Count -or
        @($receipt.Items | Where-Object Status -ne 'DryRunReady').Count) { throw 'Preflight does not match this manifest.' }
}

if (-not $OutputPath) {
    $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffffffZ')
    $OutputPath = Join-Path (Split-Path -Parent $manifestFull) "cleanup-$stamp.json"
}
$outputFull = [IO.Path]::GetFullPath($OutputPath)
$outputParent = Split-Path -Parent $outputFull
if ($outputParent) {
    [void](New-Item -ItemType Directory -Path $outputParent -Force)
}

$busyProcesses = @(
    Get-Process -ErrorAction SilentlyContinue |
        Where-Object {
            $_.ProcessName -match '^(msiexec|TrustedInstaller|TiWorker|MoUsoCoreWorker|setuphost)$'
        } |
        Select-Object ProcessName, Id
)
if ($Execute -and $busyProcesses.Count -gt 0) {
    throw "An installer or Windows servicing process is active: $($busyProcesses.ProcessName -join ', ')."
}

$processExecutables = @(
    Get-Process -ErrorAction SilentlyContinue |
        ForEach-Object {
            try {
                if ($_.Path) {
                    [pscustomobject]@{
                        ProcessName = $_.ProcessName
                        Id = $_.Id
                        Path = [IO.Path]::GetFullPath($_.Path)
                    }
                }
            } catch {
                continue
            }
        }
)

$freeBefore = @{}
foreach ($drive in Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue) {
    $freeBefore[$drive.DeviceID] = [long]$drive.FreeSpace
}

# Reserve and hold the receipt destination before performing any deletions.
$outputStream = [IO.File]::Open($outputFull, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
try {
    $results = [Collections.Generic.List[object]]::new()
    foreach ($item in $items) {
        $id = [string](Get-OptionalProperty -Object $item -Name 'id' -Default '[missing]')
        $approved = (Get-OptionalProperty -Object $item -Name 'approved' -Default $false)
        $path = [string](Get-OptionalProperty -Object $item -Name 'path' -Default '')
        $kind = [string](Get-OptionalProperty -Object $item -Name 'kind' -Default '')
        $status = 'Rejected'
        $reason = $null
        $deletedCount = 0
        $state = $null
        $measuredBytes = $null
        $lastWriteUtc = $null

        try {
            if ($approved -isnot [bool] -or -not $approved) {
                throw 'Item is not approved.'
            }
            if ($kind -notin @('file', 'directory')) {
                throw "Unsupported kind '$kind'."
            }
            if ([string]::IsNullOrWhiteSpace($path) -or -not [IO.Path]::IsPathFullyQualified($path)) {
                throw 'Path must be absolute.'
            }
            if ($path.Replace('/', '\') -match '^\\\\[?.]\\') { throw 'Use a standard filesystem path.' }
            if ([Management.Automation.WildcardPattern]::ContainsWildcardCharacters($path)) {
                throw 'Wildcards are not allowed.'
            }

            $fullPath = [IO.Path]::GetFullPath($path)
            if (-not (Test-Path -LiteralPath $fullPath)) {
                throw 'Target no longer exists.'
            }
            if (Test-ProtectedTarget -Path $fullPath) {
                throw 'Target is a protected root or critical system tree.'
            }
            if (Test-ReparseInAncestry -Path $fullPath) {
                throw 'Target or an ancestor is a reparse point.'
            }

            $targetItem = Get-Item -LiteralPath $fullPath -Force
            if ($kind -eq 'file' -and $targetItem.PSIsContainer) {
                throw 'Manifest kind is file but target is a directory.'
            }
            if ($kind -eq 'directory' -and -not $targetItem.PSIsContainer) {
                throw 'Manifest kind is directory but target is a file.'
            }

            $lastWriteUtc = $targetItem.LastWriteTimeUtc.ToString('o')
            $expectedLastWrite = Get-OptionalProperty -Object $item -Name 'expectedLastWriteUtc'
            if (-not $expectedLastWrite) { throw "Missing expectedLastWriteUtc." }
            if ($expectedLastWrite) {
                $expectedDate = if ($expectedLastWrite -is [DateTime]) {
                    $expectedLastWrite.ToUniversalTime()
                } else {
                    [DateTime]::Parse(
                        [string]$expectedLastWrite,
                        [Globalization.CultureInfo]::InvariantCulture,
                        [Globalization.DateTimeStyles]::RoundtripKind
                    ).ToUniversalTime()
                }
                if ($targetItem.LastWriteTimeUtc.Ticks -ne $expectedDate.Ticks) {
                    throw 'Target last-write time changed after approval.'
                }
            }

            $state = Get-TargetState $targetItem
            $measuredBytes = $state.Bytes
            $expectedBytesValue = Get-OptionalProperty -Object $item -Name 'expectedLogicalBytes'
            if ($null -eq $expectedBytesValue -or $measuredBytes -ne [long]$expectedBytesValue) {
                throw 'Target size differs or expectedLogicalBytes is missing.'
            }
            if ($id -eq '[missing]' -or [string]::IsNullOrWhiteSpace($id)) { throw 'Missing item ID.' }
            if ($Execute) {
                $prior = @($receipt.Items | Where-Object { $_.Id -ceq $id -and $_.Path -ceq $path })
                if ($prior.Count -ne 1 -or $prior[0].Digest -cne $state.Digest) { throw 'Target changed since preflight.' }
            }

            $pathPrefix = $fullPath.TrimEnd('\') + '\'
            $owningProcesses = @(
                $processExecutables |
                    Where-Object {
                        $_.Path.Equals($fullPath, [StringComparison]::OrdinalIgnoreCase) -or
                        $_.Path.StartsWith($pathPrefix, [StringComparison]::OrdinalIgnoreCase)
                    }
            )
            if ($owningProcesses.Count -gt 0) {
                throw "An executable inside the target is active: $($owningProcesses.ProcessName -join ', ')."
            }

            $status = if ($Execute) { 'ReadyToExecute' } else { 'DryRunReady' }
            $reason = 'All manifest and safety checks passed.'

            if ($Execute -and $PSCmdlet.ShouldProcess($fullPath, "Delete approved $kind")) {
                # Reverse parent-before-child inventory order. Never enumerate new children for deletion.
                for ($index = $state.Entries.Count - 1; $index -ge 0; $index--) {
                    $entry = $state.Entries[$index]
                    if (Test-ReparseInAncestry -Path $entry.Path) { throw 'Entry ancestry changed.' }
                    [DiskAudit.FileIdentity]::DeleteReviewed($entry.Path, $entry.Key, $entry.Directory, $entry.Length, $entry.WriteTime)
                    $deletedCount++
                }
                if (Test-Path -LiteralPath $fullPath) {
                    throw 'Delete returned but the target still exists.'
                }
                $status = 'Deleted'
                $reason = 'Exact approved target deleted.'
            }
        } catch {
            $status = if ($deletedCount) { 'PartiallyDeleted' } elseif ($Execute) { 'Failed' } else { 'Rejected' }
            $reason = $_.Exception.Message
        }

        $results.Add([pscustomobject]@{
            Id = $id
            Path = $path
            Kind = $kind
            Status = $status
            Reason = $reason
            DeletedEntryCount = $deletedCount
            CompletedPaths = if ($status -eq 'PartiallyDeleted') {
                Write-Output -NoEnumerate -InputObject @($state.Entries.GetRange(($state.Entries.Count - $deletedCount), $deletedCount).Path)
            } else { $null }
            Digest = if ($state) { $state.Digest } else { $null }
            MeasuredLogicalBytes = $measuredBytes
            LastWriteUtc = $lastWriteUtc
        })
    }

    $freeAfter = @{}
    foreach ($drive in Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue) {
        $freeAfter[$drive.DeviceID] = [long]$drive.FreeSpace
    }
    $driveChanges = @(
        foreach ($deviceId in $freeAfter.Keys) {
            [pscustomobject]@{
                DeviceId = $deviceId
                FreeBeforeBytes = if ($freeBefore.ContainsKey($deviceId)) { $freeBefore[$deviceId] } else { $null }
                FreeAfterBytes = $freeAfter[$deviceId]
                ChangeBytes = if ($freeBefore.ContainsKey($deviceId)) {
                    [long]$freeAfter[$deviceId] - [long]$freeBefore[$deviceId]
                } else { $null }
            }
        }
    )

    $result = [pscustomobject]@{
        SchemaVersion = 1
        ManifestDigest = $manifestDigest
        ManifestPath = $manifestFull
        ReportId = Get-OptionalProperty -Object $manifest -Name 'reportId'
        Mode = if ($Execute) { 'execute' } else { 'dry-run' }
        StartedUtc = $startedUtc.ToString('o')
        FinishedUtc = [DateTime]::UtcNow.ToString('o')
        Items = @($results)
        DriveChanges = $driveChanges
        BusyServicingProcesses = $busyProcesses
    }
    $data = [Text.Encoding]::UTF8.GetBytes(($result | ConvertTo-Json -Depth 8))
    $outputStream.Write($data, 0, $data.Length)
} finally {
    $outputStream.Dispose()
}

[pscustomobject]@{
    OutputPath = $outputFull
    Mode = $result.Mode
    Deleted = @($results | Where-Object Status -eq 'Deleted').Count
    DryRunReady = @($results | Where-Object Status -eq 'DryRunReady').Count
    RejectedOrFailed = @($results | Where-Object { $_.Status -in @('Rejected', 'Failed', 'PartiallyDeleted') }).Count
}
