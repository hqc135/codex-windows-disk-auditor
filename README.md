# Codex Windows Disk Auditor

An evidence-driven Codex Skill for deep Windows disk audits, month-over-month growth analysis, risk-ranked cleanup recommendations, and exact-target remediation only after explicit approval.

It is intentionally not a one-click cleaner.

## Why

Large Windows storage consumers are often hidden several levels below `AppData`, `ProgramData`, application package stores, installer caches, virtual disks, repair snapshots, or development tooling. Deleting by path name alone can break application repair, Windows Update, drivers, or user data.

This project uses a safer workflow:

1. inventory the filesystem without following reparse points;
2. correlate findings with Windows registrations and runtime state;
3. distinguish disposable data from structural storage;
4. present numbered candidates with evidence and impact;
5. wait for explicit approval;
6. dry-run and revalidate exact targets;
7. execute only the approved manifest and verify the result.

## Install

Copy the skill directory into your Codex skills directory:

```powershell
Copy-Item -Recurse `
  .\skills\audit-windows-disk `
  "$env:USERPROFILE\.codex\skills\audit-windows-disk"
```

Restart Codex if the skill is not discovered immediately.

## Use

Ask Codex:

```text
Use $audit-windows-disk to deeply audit C: and show me numbered cleanup
candidates. Do not delete anything until I approve exact item IDs.
```

The deterministic scanner can also run standalone:

```powershell
.\skills\audit-windows-disk\scripts\Invoke-WindowsDiskAudit.ps1 `
  -Root C:\ `
  -OutputDirectory .\disk-audit-output `
  -HistoryDirectory .\disk-audit-history
```

For a quarterly deep pass:

```powershell
.\skills\audit-windows-disk\scripts\Invoke-WindowsDiskAudit.ps1 `
  -Root C:\ `
  -OutputDirectory .\disk-audit-output `
  -HistoryDirectory .\disk-audit-history `
  -Quarterly `
  -MeasureAllocatedSize
```

Quarterly mode hashes only large same-size candidates. It does not hash every file.

## Safety model

- Scheduled audits are report-only.
- Ordinary scans read metadata. Quarterly duplicate detection reads candidate file contents locally to compute hashes.
- Junctions, symbolic links, and other reparse points are not traversed.
- System storage such as WinSxS, Installer, DriverStore, restore points, page files, and VHDX files is reported as structural storage.
- Cleanup requires a current manifest, `approved: true` per item, a dry run, and an explicit execution interlock.
- The executor rejects broad roots, critical Windows trees, wildcards, changed targets, reparse ancestry, active executables, and active servicing processes.
- No telemetry is collected.

Review the generated local JSON before sharing it because exact paths can contain usernames or application names.

## Development

Run the synthetic end-to-end test:

```powershell
.\tests\Test-SyntheticAudit.ps1
```

Validate the Skill structure with the `quick_validate.py` script distributed with Codex's Skill Creator.

## License

MIT
