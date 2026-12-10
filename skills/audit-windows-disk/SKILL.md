---
name: audit-windows-disk
description: Perform evidence-driven, read-only Windows and NTFS disk audits, compare storage growth over time, classify cleanup candidates by risk, and execute only explicitly approved exact-target cleanups with safety checks. Use when a user asks what is filling a Windows drive, wants a deep C drive or AppData scan, needs large/stale/cache/installer/VHDX analysis, wants a recurring disk audit, or asks to safely reclaim disk space without breaking normal use.
---

# Audit Windows Disk

Audit first, recommend second, and mutate only after explicit approval. Prefer deterministic PowerShell inventory over sending large file lists into model context.

## Workflow

1. Confirm the target volume and whether the request is audit-only or includes approved remediation.
2. Run `scripts/Invoke-WindowsDiskAudit.ps1` to create a compact JSON inventory and history snapshot.
3. On the system drive, run `scripts/Get-WindowsStorageContext.ps1` to correlate component store, AppX, MSI, services, scheduled tasks, restore storage, page files, hibernation, WSL, Docker, and VHDX data.
4. If a prior snapshot exists, run `scripts/Compare-DiskAuditSnapshots.ps1`.
5. Read `references/risk-policy.md`, then produce a short, numbered report. Do not pad the report with trivial caches.
6. Ask the user which numbered items to process.
7. Only after explicit approval, create a cleanup manifest using `references/report-schema.md`. Run `scripts/Invoke-ApprovedCleanup.ps1` without `-Execute` first.
8. Revalidate registrations, active processes, update state, and exact targets immediately before execution.
9. Execute only approved manifest entries, then rerun relevant checks and report actual reclaimed space.

## Audit commands

Use a normal monthly audit:

```powershell
& "$PSScriptRoot/scripts/Invoke-WindowsDiskAudit.ps1" `
  -Root C:\ `
  -OutputDirectory .\disk-audit-output `
  -HistoryDirectory .\disk-audit-history
```

For a quarterly deep pass, add `-Quarterly -MeasureAllocatedSize`. Quarterly mode hashes only large duplicate candidates and inspects hard-link counts; never hash every file.

For a non-system synthetic tree or test fixture, add `-SkipSystemContext`.

## Safety rules

- Treat every scheduled run as read-only. A schedule may generate reports and request approval; it must not clean automatically.
- Ordinary scans collect metadata. Quarterly duplicate detection reads large same-size candidates locally to hash them.
- Do not follow reparse points, junctions, or symbolic links during recursive scans.
- Never infer approval from frustration, low free space, or prior cleanups. Require exact item IDs for the current report.
- Never delete a drive root, volume mount point, user profile root, Windows root, Program Files root, ProgramData root, or an unresolved path.
- Prefer a product's registered uninstaller over deleting its program directory.
- Classify page files, hibernation, restore points, component store, DriverStore, active AppX packages, and VHDX files as structural storage, not junk.
- Stop remediation when Windows Update, an installer, a build, or a target-owning process is active. Report the conflict.
- Preserve an execution manifest and verification result. A backup is optional and must not be assumed.

## Reporting

Lead with current capacity, free space, and growth since the prior snapshot. Separate:

- confirmed disposable data;
- likely cleanup candidates requiring approval;
- structural storage that can be tuned with tradeoffs;
- unknowns requiring more evidence.

For every numbered candidate include exact local path, logical and allocated size when available, last activity, evidence, expected reclaim, rebuildability, functional impact, risk, and recommendation. Redact usernames in any public or shared report, while keeping exact paths only in the local manifest.

Read `references/windows-storage.md` when interpreting Windows-specific stores. Read `references/report-schema.md` before generating or executing a cleanup manifest.

## Recurring audits

Use a dedicated history directory. Report owned snapshots older than 12 months for explicit cleanup approval. Leave unrelated and unverified history files alone. Label missing baselines as first observed, and disclose skipped links, errors and partial coverage. Alert on:

- less than 30 GiB free;
- a directory growing by more than 2 GiB when both logical inventories completed without recorded enumeration errors;
- a file growing by more than 1 GiB;
- a cache growing by more than 100 percent;
- a new large VHDX, model, repair snapshot, or crash artifact.

Perform enhanced checks in March, June, September, and December. If the host is busy or permissions are insufficient, reduce intensity, record the coverage gap, and do not bypass security controls.

For partial inventories or older snapshots with unknown coverage, report aggregate growth as unavailable. Individual files observed in both scans and volume free-space readings remain comparable.
