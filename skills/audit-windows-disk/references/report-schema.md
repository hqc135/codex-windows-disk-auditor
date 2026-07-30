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

Always run without `-Execute` first. Execution additionally requires:

```powershell
-Execute -ApprovalToken APPROVE_EXACT_TARGETS
```

The token is a deliberate command-line interlock, not a substitute for user approval.
