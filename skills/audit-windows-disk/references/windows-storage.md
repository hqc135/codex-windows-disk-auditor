# Windows storage interpretation

## Structural storage

Never classify these as ordinary junk:

- `pagefile.sys` and swap files;
- `hiberfil.sys`;
- System Restore and VSS storage;
- `WinSxS` and the component store;
- `C:\Windows\Installer`;
- DriverStore;
- active `WindowsApps` package locations;
- WSL, Hyper-V, Docker, and other VHD/VHDX files.

Measure them and explain supported tuning or cleanup operations.

## Supported evidence

- Use `DISM /Online /Cleanup-Image /AnalyzeComponentStore` for component-store analysis.
- Correlate Windows Installer files with registered `LocalPackage` values before calling anything orphaned.
- Correlate AppX directories with package `InstallLocation` values.
- Query VSS allocation before suggesting restore-point changes.
- Check Windows Update and installer activity before remediation.
- Treat last-access timestamps as weak evidence because Windows may disable or defer updates to them.

## Application data

Separate:

- executable/runtime files;
- user documents and databases;
- account/session state;
- reproducible caches;
- downloaded installers;
- logs and crash artifacts.

Deleting a cache may still disrupt an active process. Check process ownership and locks immediately before execution.

## Virtual disks

Logical content deleted inside a VHDX does not necessarily shrink the host file. Distinguish:

1. deleting guest content;
2. pruning images or distributions through supported tooling;
3. compacting the virtual disk;
4. deleting the virtual disk itself.

The fourth action is destructive user-data removal and must never be inferred from a request to free space.
