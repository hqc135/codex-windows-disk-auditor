[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-True {
    param(
        [Parameter(Mandatory)][bool]$Condition,
        [Parameter(Mandatory)][string]$Message
    )
    if (-not $Condition) {
        throw "Assertion failed: $Message"
    }
}

$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$testRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '.tmp'))
$expectedPrefix = [IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\') + '\'
if (-not $testRoot.StartsWith($expectedPrefix, [StringComparison]::OrdinalIgnoreCase)) {
    throw "Test path safety check failed: $testRoot"
}

if (Test-Path -LiteralPath $testRoot) {
    Remove-Item -LiteralPath $testRoot -Recurse -Force
}
[void](New-Item -ItemType Directory -Path $testRoot)

try {
    $fixture = Join-Path $testRoot 'fixture'
    $output = Join-Path $testRoot 'output'
    $history = Join-Path $testRoot 'history'
    $cache = Join-Path $fixture 'cache'
    $data = Join-Path $fixture 'data'
    [void](New-Item -ItemType Directory -Path $cache, $data -Force)

    $duplicateBytes = [byte[]]::new(2MB)
    [Random]::new(42).NextBytes($duplicateBytes)
    [IO.File]::WriteAllBytes((Join-Path $data 'duplicate-a.bin'), $duplicateBytes)
    [IO.File]::WriteAllBytes((Join-Path $data 'duplicate-b.bin'), $duplicateBytes)
    [IO.File]::WriteAllBytes((Join-Path $cache 'old-cache.bin'), [byte[]]::new(1MB))
    (Get-Item -LiteralPath (Join-Path $cache 'old-cache.bin')).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-500)

    $auditScript = Join-Path $repoRoot 'skills\audit-windows-disk\scripts\Invoke-WindowsDiskAudit.ps1'
    $compareScript = Join-Path $repoRoot 'skills\audit-windows-disk\scripts\Compare-DiskAuditSnapshots.ps1'
    $cleanupScript = Join-Path $repoRoot 'skills\audit-windows-disk\scripts\Invoke-ApprovedCleanup.ps1'

    $first = & $auditScript `
        -Root $fixture `
        -OutputDirectory $output `
        -HistoryDirectory $history `
        -LargeFileMB 1 `
        -TopCount 50 `
        -SnapshotDirectoryMinMB 1 `
        -Quarterly `
        -MeasureAllocatedSize `
        -SkipSystemContext
    Assert-True (Test-Path -LiteralPath $first.ResultPath) 'first audit result should exist'
    Assert-True (Test-Path -LiteralPath $first.SnapshotPath) 'first snapshot should exist'

    [IO.File]::WriteAllBytes((Join-Path $data 'growth.bin'), [byte[]]::new(3MB))
    $second = & $auditScript `
        -Root $fixture `
        -OutputDirectory $output `
        -HistoryDirectory $history `
        -LargeFileMB 1 `
        -TopCount 50 `
        -SnapshotDirectoryMinMB 1 `
        -Quarterly `
        -MeasureAllocatedSize `
        -SkipSystemContext
    Assert-True (Test-Path -LiteralPath $second.ResultPath) 'second audit result should exist'

    $comparisonPath = Join-Path $output 'comparison.json'
    $comparison = & $compareScript `
        -CurrentSnapshot $second.SnapshotPath `
        -PreviousSnapshot $first.SnapshotPath `
        -OutputPath $comparisonPath `
        -DirectoryGrowthAlertBytes 1MB `
        -FileGrowthAlertBytes 1MB
    Assert-True (Test-Path -LiteralPath $comparison.OutputPath) 'comparison should exist'
    Assert-True ($comparison.DirectoryAlerts -gt 0) 'directory growth should trigger an alert'
    Assert-True ($comparison.FileAlerts -gt 0) 'file growth should trigger an alert'

    $deleteTarget = Join-Path $fixture 'delete-me'
    [void](New-Item -ItemType Directory -Path $deleteTarget)
    [IO.File]::WriteAllText((Join-Path $deleteTarget 'cache.tmp'), 'disposable')
    $deleteInfo = Get-Item -LiteralPath $deleteTarget
    $deleteSize = (
        Get-ChildItem -LiteralPath $deleteTarget -File -Recurse |
            Measure-Object Length -Sum
    ).Sum

    $manifestPath = Join-Path $testRoot 'manifest.json'
    $manifest = [pscustomobject]@{
        schemaVersion = 1
        reportId = 'synthetic-test'
        createdUtc = [DateTime]::UtcNow.ToString('o')
        items = @(
            [pscustomobject]@{
                id = 'T01'
                path = $deleteTarget
                kind = 'directory'
                approved = $true
                expectedLogicalBytes = [long]$deleteSize
                expectedLastWriteUtc = $deleteInfo.LastWriteTimeUtc.ToString('o')
                risk = 'low'
                reason = 'Synthetic disposable directory'
            }
        )
    }
    $manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $manifestPath -Encoding UTF8

    $dryRun = & $cleanupScript -ManifestPath $manifestPath -OutputPath (Join-Path $output 'dry-run.json')
    $dryRunDetails = Get-Content -LiteralPath (Join-Path $output 'dry-run.json') -Raw
    Assert-True ($dryRun.DryRunReady -eq 1) "approved target should pass dry-run. Result: $dryRunDetails"
    Assert-True (Test-Path -LiteralPath $deleteTarget) 'dry-run must not delete the target'

    $execution = & $cleanupScript `
        -ManifestPath $manifestPath `
        -OutputPath (Join-Path $output 'execute.json') `
        -Execute `
        -ApprovalToken 'APPROVE_EXACT_TARGETS' `
        -Confirm:$false
    Assert-True ($execution.Deleted -eq 1) 'approved exact target should be deleted'
    Assert-True (-not (Test-Path -LiteralPath $deleteTarget)) 'deleted target must be absent'

    $protectedManifestPath = Join-Path $testRoot 'protected-manifest.json'
    [pscustomobject]@{
        schemaVersion = 1
        reportId = 'protected-test'
        createdUtc = [DateTime]::UtcNow.ToString('o')
        items = @(
            [pscustomobject]@{
                id = 'T02'
                path = $env:windir
                kind = 'directory'
                approved = $true
                risk = 'high'
                reason = 'Must be rejected'
            }
        )
    } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $protectedManifestPath -Encoding UTF8
    $protected = & $cleanupScript `
        -ManifestPath $protectedManifestPath `
        -OutputPath (Join-Path $output 'protected-dry-run.json')
    Assert-True ($protected.RejectedOrFailed -eq 1) 'Windows root must be rejected'

    [pscustomobject]@{
        Passed = $true
        AuditFiles = $second.FileCount
        AuditDirectories = $second.DirectoryCount
        DirectoryGrowthAlerts = $comparison.DirectoryAlerts
        FileGrowthAlerts = $comparison.FileAlerts
        CleanupDryRunReady = $dryRun.DryRunReady
        CleanupDeleted = $execution.Deleted
        ProtectedTargetRejected = $protected.RejectedOrFailed
    } | ConvertTo-Json
} finally {
    $resolvedTestRoot = [IO.Path]::GetFullPath($testRoot)
    if (
        (Test-Path -LiteralPath $resolvedTestRoot) -and
        $resolvedTestRoot.StartsWith($expectedPrefix, [StringComparison]::OrdinalIgnoreCase)
    ) {
        Remove-Item -LiteralPath $resolvedTestRoot -Recurse -Force
    }
}
