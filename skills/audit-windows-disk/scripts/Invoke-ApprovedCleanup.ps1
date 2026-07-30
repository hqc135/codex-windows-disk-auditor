[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$ManifestPath,

    [Parameter()]
    [string]$OutputPath,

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

function Get-LogicalSize {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][ValidateSet('file', 'directory')][string]$Kind
    )

    if ($Kind -eq 'file') {
        return [long](Get-Item -LiteralPath $Path -Force).Length
    }

    $measure = Get-ChildItem -LiteralPath $Path -Force -File -Recurse -ErrorAction SilentlyContinue |
        Measure-Object Length -Sum
    return [long]$measure.Sum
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
        $cursor = Get-Item -LiteralPath $parentPath -Force -ErrorAction SilentlyContinue
    }
    return $false
}

function Test-ProtectedTarget {
    param([Parameter(Mandatory)][string]$Path)

    $candidate = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $exactRoots = @(
        [IO.Path]::GetPathRoot($candidate),
        $env:windir,
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:ProgramData,
        [Environment]::GetFolderPath('UserProfile'),
        [Environment]::GetFolderPath('Desktop'),
        [Environment]::GetFolderPath('MyDocuments')
    ) | Where-Object { $_ } | ForEach-Object { [IO.Path]::GetFullPath($_).TrimEnd('\') }

    foreach ($root in $exactRoots) {
        if ($candidate.Equals($root, [StringComparison]::OrdinalIgnoreCase)) {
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
$manifest = Get-Content -LiteralPath $manifestFull -Raw | ConvertFrom-Json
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

if (-not $OutputPath) {
    $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ')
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

$results = [Collections.Generic.List[object]]::new()
foreach ($item in $items) {
    $id = [string](Get-OptionalProperty -Object $item -Name 'id' -Default '[missing]')
    $approved = [bool](Get-OptionalProperty -Object $item -Name 'approved' -Default $false)
    $path = [string](Get-OptionalProperty -Object $item -Name 'path' -Default '')
    $kind = [string](Get-OptionalProperty -Object $item -Name 'kind' -Default '')
    $status = 'Rejected'
    $reason = $null
    $measuredBytes = $null
    $lastWriteUtc = $null

    try {
        if (-not $approved) {
            throw 'Item is not approved.'
        }
        if ($kind -notin @('file', 'directory')) {
            throw "Unsupported kind '$kind'."
        }
        if ([string]::IsNullOrWhiteSpace($path) -or -not [IO.Path]::IsPathRooted($path)) {
            throw 'Path must be absolute.'
        }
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
            if ([math]::Abs(($targetItem.LastWriteTimeUtc - $expectedDate).TotalSeconds) -gt 2) {
                throw 'Target last-write time changed after approval.'
            }
        }

        $measuredBytes = Get-LogicalSize -Path $fullPath -Kind $kind
        $expectedBytesValue = Get-OptionalProperty -Object $item -Name 'expectedLogicalBytes'
        if ($null -ne $expectedBytesValue) {
            $expectedBytes = [long]$expectedBytesValue
            $tolerance = [math]::Max(10MB, [math]::Abs($expectedBytes) * 0.05)
            if ([math]::Abs($measuredBytes - $expectedBytes) -gt $tolerance) {
                throw 'Target size changed materially after approval.'
            }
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
            if ($kind -eq 'file') {
                [IO.File]::Delete($fullPath)
            } else {
                [IO.Directory]::Delete($fullPath, $true)
            }
            if (Test-Path -LiteralPath $fullPath) {
                throw 'Delete returned but the target still exists.'
            }
            $status = 'Deleted'
            $reason = 'Exact approved target deleted.'
        }
    } catch {
        $status = if ($Execute) { 'Failed' } else { 'Rejected' }
        $reason = $_.Exception.Message
    }

    $results.Add([pscustomobject]@{
        Id = $id
        Path = $path
        Kind = $kind
        Status = $status
        Reason = $reason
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
    ManifestPath = $manifestFull
    ReportId = Get-OptionalProperty -Object $manifest -Name 'reportId'
    Mode = if ($Execute) { 'execute' } else { 'dry-run' }
    StartedUtc = $startedUtc.ToString('o')
    FinishedUtc = [DateTime]::UtcNow.ToString('o')
    Items = @($results)
    DriveChanges = $driveChanges
    BusyServicingProcesses = $busyProcesses
}
$result | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $outputFull -Encoding UTF8

[pscustomobject]@{
    OutputPath = $outputFull
    Mode = $result.Mode
    Deleted = @($results | Where-Object Status -eq 'Deleted').Count
    DryRunReady = @($results | Where-Object Status -eq 'DryRunReady').Count
    RejectedOrFailed = @($results | Where-Object { $_.Status -in @('Rejected', 'Failed') }).Count
}
