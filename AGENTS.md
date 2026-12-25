# AGENTS.md

Engineering guidelines for coding agents working on **Lean11**.

## 1. Project Overview

- **Purpose**: Dual-mode PowerShell 5.1+ optimizer for Windows 11:
  - **Image mode** (default): customizes an official Windows 11 ISO offline via DISM (`boot.wim` + `install.wim`/`install.esd`) and builds `lean11.iso`.
  - **Debloat mode**: cleans removable AppX bloat, OneDrive (unless `-SkipOneDrive`), promotional Start Menu shortcuts, registry policies, and telemetry tasks on a live Windows 11 PC (supports `-WhatIf` dry-run).
- **Repository**: `carlosrabelo-ai/lean11` (branch `master`)
- **License**: MIT (`Copyright (c) 2026 Carlos Rabelo`)

## 2. Repository Layout

- `lean11.ps1` — Main script and all helper functions. Supports dot-sourcing (skips main execution when `$script:Lean11IsDotSourced` is true) so pure helpers can be unit-tested without Admin privileges or an ISO.
- `autounattend.xml` — Reference OOBE unattend template in the repo root. **Never overwrite or delete it**; Image mode generates its own `autounattend.xml` inside `lean11_work\`.
- `tests/lean11.Tests.ps1` — Pester 5+ unit tests for pure helpers and policies (no Admin rights or Windows 11 ISO required).
- `.github/workflows/ci.yml` — GitHub Actions CI running `xmllint` (Ubuntu) plus `Invoke-Pester` and `PSScriptAnalyzer` (Windows).
- `README.md` / `README-PT.md` — Bilingual documentation (must stay in sync).
- `LICENSE` — MIT license text.

## 3. Architecture & Single Sources of Truth

- **Package Policy**:
  - `$Script:PackageCategories` defines **removal targets** only.
  - `$Script:DefaultKeepPackages` (`Microsoft.Paint`, `Microsoft.MSPaint`, `Microsoft.ScreenSketch`) is always preserved and merged with user-supplied `-KeepPackages`.
  - Core apps (Terminal, Store, Defender, Windows Update, Edge, Sticky Notes, Calculator, Camera, codecs, OEM GPU/audio) stay by omission — do not add them to `$Script:PackageCategories`.
- **Registry Policy**:
  - `$Script:RegistryOptimizations` is the single source of truth for both modes.
  - **Image mode** loads offline hives into `$Script:LoadedRegistryHives` via `Mount-RegistryHives`, writes via `[Microsoft.Win32.Registry]` (`RegistryKey.SetValue`) to avoid PS 5.1 native quoting issues, skips any hive not loaded (e.g., `zNTUSER` when processing `boot.wim`), runs `[gc]::Collect()` + `[gc]::WaitForPendingFinalizers()` before `reg unload`, and dismounts only hives it loaded.
  - **Debloat mode** iterates `$Script:DebloatRegistryCategories` (`TelemetryDisable`, `SponsoredAppsDisable`, `MiscOptimizations`) and maps each entry through `ConvertTo-LiveRegistryDefinition` (`zNTUSER` -> `HKCU`, `zSOFTWARE` -> `HKLM\SOFTWARE`, `zSYSTEM` `ControlSet001\*` -> `HKLM\SYSTEM\CurrentControlSet\*`, `zDEFAULT` -> `HKU\.DEFAULT`).
- **Start Menu Cleanup**:
  - `$Script:StartMenuShortcutPatterns` targets promotional/Store shortcuts only. Never add broad wildcards like `Office*`, `Outlook*`, `OneNote*`, or `Microsoft 365*` that would delete desktop Office shortcuts.
  - `Remove-StartMenuShortcuts` must honor `-KeepPackages`.
- **Image Selection & Export**:
  - `Resolve-WindowsImageIndex` handles `-ImageIndex`, single-edition auto-selection, `$Script:EsdConverted`, and `-NonInteractive` validation.
  - `Dismount-AndExport-Image` handles `-Compression`:
    - `Recovery` (default): exports via `/Compress:recovery` to `sources\install.esd`.
    - `Max`: exports via `/Compress:max` to `sources\install.wim`.

## 4. PowerShell 5.1+ Rules & Common Pitfalls

- **Compatibility**: Keep syntax compatible with Windows PowerShell 5.1+ (no PS 7-only operators such as `??`, `?.`, or ternary `?:`).
- **Scope**: Reference `$Script:Config`, `$Script:Paths`, and script-level state explicitly (`$Script:...`) rather than relying on unqualified lookups.
- **Pipeline & Types**:
  - Wrap collection outputs with `@(...)` or unary comma `,$value` where empty arrays or `[byte[]]` would otherwise unroll or become `$null`.
  - `(Get-Volume).DriveLetter` returns `[char]` — cast to `[string]` before calling string methods.
  - Resolve relative ISO paths (`Resolve-Path`) before calling `Mount-DiskImage`, and dismount cleanly on validation failures and cleanup.
- **String Interpolation & Variables**:
  - Always use `${var}` before `_` inside double-quoted strings (e.g., `"${Pattern}_*"`, never `"$Pattern_*"`).
  - Never overwrite PowerShell automatic variables (`$Error`, `$Input`, `$Matches`, etc.).
- **Native Tools & Network**:
  - Check `$LASTEXITCODE` after native commands (`dism`, `reg`, `schtasks.exe`, `oscdimg.exe`, `takeown`, `icacls`).
  - Pass `-UseBasicParsing` and `-ErrorAction Stop` to `Invoke-WebRequest`.
  - Pass `-ErrorAction Stop` to registry and DISM cmdlets inside `try/catch` blocks.
- **User Flags & Security**:
  - Split comma-separated tokens in `-KeepPackages` (required after `-File` auto-elevation).
  - Honor `-KeepPackages` (packages, shortcuts, Copilot/Teams/Outlook/DevHome policies), `-SkipOneDrive` (both modes: uninstall/Run cleanup + `DisableFileSyncNGSC`), `-KeepWorkDir` (Image mode: preserve scratch/mount dirs), `-WhatIf` (Debloat dry-run), and `-NonInteractive` (fail closed on missing/ambiguous inputs; skip `Read-Host` and `Clear-Host`).
  - Keep `Test-OscdimgIntegrity` (PE TimeDateStamp/SizeOfImage + Microsoft Authenticode check).
  - Write generated `autounattend.xml` as UTF-8 without BOM, and never generate blank-password admin accounts.

## 5. Testing & Verification

- **On Windows** (requires Pester 5+):
  ```powershell
  Invoke-Pester -Path .\tests
  ```
- **On Linux/macOS without `pwsh`**:
  - Validate `autounattend.xml` with `xmllint --noout autounattend.xml`.
  - Run structural checks (balanced `()`, `[]`, `{}`, strings, and here-strings) on `lean11.ps1` and `tests/lean11.Tests.ps1`, and state explicitly that `Invoke-Pester` still needs to run on Windows.
- Keep pure logic in dot-sourceable helper functions covered by `tests/lean11.Tests.ps1`.

## 6. Documentation & Repository Hygiene

- Keep `README.md` and `README-PT.md` synchronized whenever parameters, examples, URLs, or behavior change.
- Keep `$Script:Config.RemoteScriptUrl` in `lean11.ps1` aligned with `https://raw.githubusercontent.com/carlosrabelo-ai/lean11/master/lean11.ps1`.
- Never commit scratch/build artifacts (`lean11_work/`, `lean11_mount/`, `lean11.iso`, `oscdimg.exe`, `*.log`).
