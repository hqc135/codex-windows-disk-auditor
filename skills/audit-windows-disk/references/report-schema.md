# Report and cleanup manifest schema

## Candidate report

Each candidate must contain:

```json
{
  "id": "C01",
  "category": "confirmed-disposable",
  "path": "C:\\example\\cache",
  "displayPath": "%USERPROFILE%\\example\\cache",
  "logicalBytes": 0,
  "allocatedBytes": null,
  "lastActivityUtc": "2026-01-01T00:00:00Z",
  "evidence": ["No active process", "No registered package points here"],
  "rebuildable": true,
  "impact": "The application may redownload cached data.",
  "risk": "low",
  "recommendation": "delete"
}
```

Use `null` when allocated size cannot be measured. Do not present logical size as actual reclaimed space.

## Cleanup manifest

`Invoke-ApprovedCleanup.ps1` accepts this structure:

```json
{
  "schemaVersion": 1,
  "reportId": "audit-20260101T120000Z",
  "createdUtc": "2026-01-01T12:00:00Z",
  "items": [
    {
      "id": "C01",
      "path": "C:\\example\\cache",
      "kind": "directory",
      "approved": true,
      "expectedLogicalBytes": 1234,
      "expectedLastWriteUtc": "2026-01-01T00:00:00Z",
      "risk": "low",
      "reason": "Reproducible inactive cache"
    }
  ]
}
```

Paths must be absolute, literal paths without wildcards. `kind` must be `file` or `directory`. The executor rejects broad protected roots even when listed as approved.

Use PowerShell 7.2 or later. Run preflight with `-OutputPath .\dry-run.json`. Store the receipt and manifest in a trusted local directory. Use a fresh output path for each run. Approval requires a JSON boolean, item ID, report ID, exact size and UTC write time. Execution rechecks file identity and directory membership against the receipt. Execution additionally requires:

```powershell
-Execute -DryRunPath .\dry-run.json -ApprovalToken APPROVE_EXACT_TARGETS
```

The token is a deliberate command-line interlock, not a substitute for user approval.

If deletion stops after removing some entries, the receipt records `PartiallyDeleted`, `DeletedEntryCount`, and the exact `CompletedPaths`. Inspect what remains and prepare a new manifest and preflight before retrying.
