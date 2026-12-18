# Post-update component cleanup detection

[postupdatedetect.ps1](./postupdatedetect.ps1) detects when Windows component-store
cleanup using DISM ResetBase should run through Intune Remediations. It does not
run DISM or install updates.

## Behavior

- Tracks the Windows build and update revision (UBR).
- Defers cleanup when CBS or Windows Update reports a pending reboot.
- Logs pending file rename operations as advisory information only.
- Waits 24 hours after first observing a new build before requesting cleanup.
  This is not the update installation time. Missing or invalid timestamps restart
  the timer.
- Skips builds already recorded as cleaned.

| Exit code | Meaning |
| --- | --- |
| `0` | No remediation requested: already handled, deferred, initialized, or detection failed. Check output and logs for the reason. |
| `1` | Cleanup required; Intune should run the paired remediation script. |

## Deployment

1. Upload this script as the detection script in an Intune Remediations package.
2. Run as **SYSTEM** (logged-on credentials: **No**) in **64-bit PowerShell**.
3. Pair it with a remediation script that performs cleanup and records
   `LastResetBaseBuild` after successful cleanup.
4. Schedule recurring detection so deferred builds are checked again.

The paired remediation script is not included with this detector.
**DISM ResetBase prevents uninstalling updates incorporated into the reset base.**

## Configuration

Edit these settings near the top of the script:

| Setting | Default | Purpose |
| --- | --- | --- |
| `$MinimumBuildAgeHours` | `24` | Hours to wait after first observing a build. |
| `$InitializeWithoutCleanup` | `$false` | When enabled, first deployment marks the current build as handled without requesting cleanup. |

Registry state is stored at:

```text
HKLM:\SOFTWARE\TLB\IntuneRemediation\ComponentCleanup
```

- `LastResetBaseBuild`: build successfully cleaned or marked handled during initialization.
- `ObservedBuild`: most recently observed build.
- `ObservedBuildUtc`: UTC timestamp when the build was first observed.

The detection and remediation scripts must use the same state location and build format.

## Logging

Logs append to:

```text
%ProgramData%\Microsoft\IntuneManagementExtension\Logs\PostUpdateDetect.log
```

Entries include UTC timestamps, process IDs, script values, decisions, and errors.
The file is placed alongside IME logs for retrieval through Intune **Collect
diagnostics**; verify its inclusion in a collected device diagnostics archive.
There is no automatic log rotation.

For unexpected reboot deferrals, look for a `Checked reboot registry key` entry
with `"keyExists":true`. Only these flags block cleanup:

- `HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending`
- `HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired`

Application file rename operations do not block cleanup. Logging failures emit
warnings without changing detection decisions. Detection errors are reported and
exit with `0` to avoid requesting irreversible cleanup when detection is uncertain.
