# Risk policy

Use evidence, not path-name intuition. A large directory is not automatically junk.

## Risk classes

### Low

Data is disposable, reproducible, unregistered, and inactive. Examples include completed crash dumps, expired temporary files, package-manager download caches, and abandoned staging directories with no active registration.

Require:

- an exact path;
- no active owning process;
- no active installer or update;
- evidence that the data is reproducible or no longer referenced.

### Medium

Deletion may cause a redownload, reset local state, remove rollback data, or make an old application version harder to repair. Examples include browser caches, development runtimes, application caches, old installers, and Docker build cache.

Explain the recovery path and request explicit approval.

### High

Deletion can break boot, updates, repair, uninstall, device features, user data, or virtual machines. Examples include Windows Installer cache, DriverStore, component store, active AppX packages, registry hives, user profiles, WSL distributions, and VHDX files.

Do not directly delete these paths. Use the supported product or system operation, or propose a configuration change with its tradeoffs.

## Evidence hierarchy

Prefer evidence in this order:

1. Active registration and runtime state.
2. Supported vendor or Windows cleanup interface.
3. Exact file ownership, timestamps, and process handles.
4. Month-over-month growth.
5. Path naming and common conventions.

Path naming alone is insufficient for a destructive recommendation.

## Approval boundary

Approval is scoped to the numbered candidates in the current report. It expires if:

- the target path changes;
- the target becomes active;
- an update or installer starts;
- measured size or identity changes materially;
- the user gives a new request that changes scope.

Run a dry-run manifest immediately before execution.
