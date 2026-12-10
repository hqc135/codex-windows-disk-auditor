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
$testRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot ('.tmp-' + [guid]::NewGuid())))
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

    [void](New-Item -ItemType Directory -Path $history -Force)
    $foreign = Join-Path $history 'snapshot-foreign.json'
    [IO.File]::WriteAllText($foreign, '{}')
    [IO.File]::SetLastWriteTimeUtc($foreign, [DateTime]::UtcNow.AddYears(-2))
    [void](New-Item -ItemType HardLink -Path (Join-Path $data 'alias.bin') -Target (Join-Path $data 'duplicate-a.bin'))
    $junction = Join-Path $fixture 'linked-data'
    [void](New-Item -ItemType Junction -Path $junction -Target $data)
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

    $report = Get-Content -Raw -LiteralPath $first.ResultPath | ConvertFrom-Json
    Assert-True ($report.Summary.ReparsePointsSkipped -eq 1) 'junction must be skipped'
    Assert-True ($report.DuplicateGroups[0].Copies -eq 2) 'hard links must count once'
    Assert-True (Test-Path -LiteralPath $foreign) 'retain foreign old snapshot'
    $comparisonPath = Join-Path $output 'comparison.json'
    $comparison = & $compareScript `
        -CurrentSnapshot $second.SnapshotPath `
        -PreviousSnapshot $first.SnapshotPath `
        -OutputPath $comparisonPath `
        -DirectoryGrowthAlertBytes 1MB `
        -FileGrowthAlertBytes 1MB
    Assert-True (Test-Path -LiteralPath $comparison.OutputPath) 'comparison should exist'
    Assert-True ($comparison.DirectoryAlerts -gt 0) 'directory growth should trigger an alert'
    Assert-True ($comparison.FileAlerts -eq 0) 'first observation must not cause a growth alert'
    $diff = Get-Content -Raw -LiteralPath $comparisonPath | ConvertFrom-Json
    $newFile = $diff.LargestFileGrowth | Where-Object Path -like '*growth.bin'
    Assert-True ($newFile.FirstObserved -and $null -eq $newFile.GrowthBytes) 'missing baseline means unknown growth'

    $baseline = Get-Content -Raw -LiteralPath $first.SnapshotPath | ConvertFrom-Json
    Assert-True ($baseline.InventoryErrorCount -eq 0 -and $diff.LogicalBytesChange -eq 3MB) 'complete inventories support aggregate comparison'
    $baselinePath = Join-Path $output 'coverage-baseline.json'
    foreach ($coverage in 'partial', 'unknown') {
        if ($coverage -eq 'partial') { $baseline.InventoryErrorCount = 1 }
        else { $baseline.PSObject.Properties.Remove('InventoryErrorCount') }
        $baseline | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $baselinePath
        $comparisonResult = & $compareScript -CurrentSnapshot $second.SnapshotPath -PreviousSnapshot $baselinePath -DirectoryGrowthAlertBytes 1
        $coverageReport = Get-Content -LiteralPath $comparisonResult.OutputPath -Raw | ConvertFrom-Json
        Assert-True ($coverageReport.PreviousInventoryCoverage -eq $coverage -and $null -eq $coverageReport.LogicalBytesChange) 'missing or partial coverage must qualify aggregate growth'
        Assert-True ($coverageReport.DirectoryAlerts.Count -eq 0 -and $null -eq $coverageReport.LargestDirectoryGrowth[0].GrowthBytes) 'unverified aggregates must not alert'
        $matchedFile = $coverageReport.LargestFileGrowth | Where-Object Path -like '*duplicate-a.bin'
        Assert-True ($null -ne $matchedFile.GrowthBytes -and $matchedFile.GrowthBytes -eq 0) 'directly observed file sizes remain comparable'
    }

    $future = Get-Content -Raw -LiteralPath $second.SnapshotPath | ConvertFrom-Json
    $future.CreatedUtc = [DateTime]::UtcNow.AddDays(1).ToString('o')
    $future | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $history 'snapshot-future.json')
    $auto = & $compareScript -CurrentSnapshot $second.SnapshotPath
    $autoReport = Get-Content -Raw -LiteralPath $auto.OutputPath | ConvertFrom-Json
    Assert-True ($autoReport.PreviousAuditId -eq $first.AuditId) 'automatic baseline must be earlier and match root'
    $before = (Get-FileHash -LiteralPath $first.SnapshotPath).Hash
    $blocked = $false
    try { & $compareScript -CurrentSnapshot $second.SnapshotPath -OutputPath $first.SnapshotPath }
    catch { $blocked = $true }
    Assert-True ($blocked -and (Get-FileHash -LiteralPath $first.SnapshotPath).Hash -eq $before) 'comparison must preserve existing files'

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

    $falseManifest = Join-Path $testRoot 'false.json'
    $manifest.items[0].approved = 'false'
    $manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $falseManifest
    $rejected = & $cleanupScript -ManifestPath $falseManifest
    Assert-True ($rejected.RejectedOrFailed -eq 1) 'string false must be rejected'

    # Native disposition must preserve unreviewed additions, even after inventory.
    $lateDir = [IO.Directory]::CreateDirectory((Join-Path $fixture 'late-child-test'))
    $key = [DiskAudit.FileIdentity]::Read($lateDir.FullName).Key
    $lateFile = Join-Path $lateDir.FullName 'new.txt'
    [IO.File]::WriteAllText($lateFile, 'created after preflight')
    $blocked = $false
    try { [DiskAudit.FileIdentity]::DeleteReviewed($lateDir.FullName, $key, $true, 0, 0) }
    catch { $blocked = $true }
    Assert-True ($blocked -and (Test-Path -LiteralPath $lateFile)) 'late child must survive deletion'

    $receipt = Join-Path $output 'dry-run.json'
    $child = Join-Path $deleteTarget 'cache.tmp'
    $oldTime = [IO.File]::GetLastWriteTimeUtc($child)
    [IO.File]::SetLastWriteTimeUtc($child, $oldTime.AddDays(-1))
    # Supply a deterministic process inventory only inside the synthetic test scope.
    function Get-Process {
        [CmdletBinding()]
        param()
        Microsoft.PowerShell.Management\Get-Process -Id $PID
    }
    $changed = & $cleanupScript -ManifestPath $manifestPath -DryRunPath $receipt -Execute -ApprovalToken APPROVE_EXACT_TARGETS -Confirm:$false
    Assert-True ($changed.RejectedOrFailed -eq 1 -and (Test-Path -LiteralPath $child)) 'nested changes must invalidate preflight'
    [IO.File]::SetLastWriteTimeUtc($child, $oldTime)
    $blocked = $false
    try {
        & $cleanupScript -ManifestPath $manifestPath -DryRunPath $receipt -OutputPath $manifestPath -Execute -ApprovalToken APPROVE_EXACT_TARGETS -Confirm:$false
    } catch { $blocked = $true }
    Assert-True ($blocked -and (Test-Path -LiteralPath $child)) 'output collision must stop execution before deletion'
    $execution = & $cleanupScript `
        -ManifestPath $manifestPath `
        -OutputPath (Join-Path $output 'execute.json') `
        -DryRunPath $receipt `
        -Execute `
        -ApprovalToken 'APPROVE_EXACT_TARGETS' `
        -Confirm:$false
    Assert-True ($execution.Deleted -eq 1) 'approved exact target should be deleted'
    Assert-True (-not (Test-Path -LiteralPath $deleteTarget)) 'deleted target must be absent'

    $partialDir = [IO.Directory]::CreateDirectory((Join-Path $fixture 'partial'))
    foreach ($name in 'one.tmp', 'two.tmp') {
        [IO.File]::WriteAllText((Join-Path $partialDir.FullName $name), 'x')
    }
    $files = @($partialDir.GetFiles())
    $partialManifest = Join-Path $testRoot 'partial-manifest.json'
    $item = $manifest.items[0]
    $item.approved = $true
    $item.path = $partialDir.FullName
    $item.expectedLogicalBytes = 2
    $item.expectedLastWriteUtc = [IO.Directory]::GetLastWriteTimeUtc($item.path).ToString('o')
    $manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $partialManifest
    $preview = & $cleanupScript -ManifestPath $partialManifest
    $lock = [IO.File]::OpenRead($files[1].FullName)
    try {
        $partial = & $cleanupScript -ManifestPath $partialManifest -DryRunPath $preview.OutputPath -Execute -ApprovalToken APPROVE_EXACT_TARGETS -Confirm:$false
    } finally { $lock.Dispose() }
    $outcome = (Get-Content -Raw -LiteralPath $partial.OutputPath | ConvertFrom-Json).Items[0]
    Assert-True ($partial.RejectedOrFailed -eq 1 -and $outcome.Status -eq 'PartiallyDeleted') 'partial deletion must be reported as unsuccessful'
    Assert-True ($outcome.DeletedEntryCount -eq 1 -and $outcome.CompletedPaths[0] -eq $files[0].FullName) 'receipt must identify the completed deletion'
    Assert-True ((Test-Path -LiteralPath $files[1].FullName) -and -not (Test-Path -LiteralPath $files[0].FullName)) 'locked entry survives'

    foreach ($pathCase in @(
        @{ Path = [IO.Path]::GetPathRoot($fixture); Reason = 'protected root' }
        @{ Path = [IO.Directory]::GetParent([Environment]::GetFolderPath('UserProfile')).FullName; Reason = 'protected root' }
        @{ Path = $fixture.Substring(2); Reason = 'absolute' }
    )) {
        $item.path = $pathCase.Path
        $manifest | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $partialManifest
        $preview = & $cleanupScript -ManifestPath $partialManifest
        $outcome = (Get-Content -Raw -LiteralPath $preview.OutputPath | ConvertFrom-Json).Items[0]
        Assert-True ($outcome.Status -eq 'Rejected' -and $outcome.Reason.Contains($pathCase.Reason)) 'ambiguous and protected paths must fail before inventory'
    }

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
