# rtkbd — kernel keyboard-filter keylogger (Windows 10/11 x64)

Minimal WDM upper filter that attaches above `\Device\KeyboardClass0`, taps
`IRP_MJ_READ` completions (`KEYBOARD_INPUT_DATA`), buffers scan codes in a
512-entry ring at `<= DISPATCH_LEVEL`, and lets a system worker thread append
them to `C:\ProgramData\Runtime\klog.txt` at `PASSIVE_LEVEL`.

Files in this folder:

| File | Purpose |
|---|---|
| `rtkbd.c` | Driver source (WDK `ntifs.h` / `ntddk.h` / `ntddkbd.h` / `ntstrsafe.h`). |
| `rtkbd.inf` | Minimal x64 INF: copies `rtkbd.sys` + creates demand-start service `rtkbd` (no UpperFilters). |
| `build.ps1` | Finds WDK `km` headers/libs + MSVC Build Tools, builds `rtkbd.sys` into this folder. |
| `sign.ps1` | Signs `rtkbd.sys` with a self-signed code-signing cert; `-Trust` imports it into `Root` + `TrustedPublisher` so DSE accepts it without test signing. |
| `load.ps1` | Admin loader: copy, `sc create/start/query`; `-TestSign`, `-Unload`. |

---

## How do I get a kernel driver?

### Option A — build your own (this driver)

1. **Prerequisites**
   - Visual Studio Build Tools 2022 with *Desktop development with C++* (MSVC x64 `cl.exe` / `link.exe`).
   - **Windows SDK + Windows Driver Kit (WDK)** for the same version. The WDK supplies
     `Include\<ver>\km\ntddk.h`, `wdm.h`, `ntddkbd.h` and `Lib\<ver>\km\x64\ntoskrnl.lib`,
     `hal.lib`, `wdmsec.lib`, `ntstrsafe.lib`. The plain Windows SDK is not enough.
     Install via Visual Studio Installer individual components, or see
     <https://learn.microsoft.com/windows-hardware/drivers/download-the-wdk>.
2. **Build**
   ```powershell
   cd stealth-rat\driver
   .\build.ps1        # prints what is missing (exit 2) if WDK km files are absent; otherwise builds rtkbd.sys
   ```
 3. **Sign** (creates a self-signed code-signing cert under `Cert:\CurrentUser\My`
    and runs `signtool`; **no elevation needed**):
    ```powershell
    .\sign.ps1          # signs rtkbd.sys
    .\sign.ps1 -Status  # report signing / trust / test-signing / Secure Boot / HVCI state
    ```
 4. **Trust the cert** (elevated; imports into `LocalMachine\Root` +
    `LocalMachine\TrustedPublisher`, which is what satisfies DSE):
    ```powershell
    .\sign.ps1 -Trust
    ```
    Reversible: `.\sign.ps1 -Untrust` removes it. Re-running `build.ps1` relinks the
    `.sys` from scratch and drops the signature.
 5. **Load**
    ```powershell
    .\load.ps1
    ```
 6. **Production signing** — self-signed/test-signing is fine for labs only. For
   normal Windows 10/11 x64 machines submit the driver for **attestation signing**
   through the Microsoft Partner Center (requires an EV code-signing certificate;
   upload a signed CAB; no HLK test logs are required for attestation). You get
   back a Microsoft-signed `rtkbd.sys` that loads without test signing. WHQL/HLK
   submission is only needed for special driver classes or Windows Update
   distribution.

### Option B — BYOVD (bring your own vulnerable driver)

Instead of building/ signing your own `.sys`, a signed but vulnerable driver
already trusted by Windows is loaded and abused from user mode for kernel
read/write primitives (then used to patch `g_CiOptions` DSE, manually map an
unsigned driver, or directly flip kernel structures).

- `RTCore64.sys` (MSI Afterburner) — arbitrary kernel read/write through its
  IOCTLs (CVE-2019-16098). Common in DSE-bypass scripts.
- `gdrv.sys` (Gigabyte utility driver) — arbitrary physical-memory read/write.
- `KProcessHacker.sys` (Process Hacker / System Informer) — signed, open source,
  process/VM read-write primitives; less "vulnerable" than abusable.

Tradeoffs: Microsoft's Vulnerable Driver Blocklist and HVCI/Device Guard block
several known versions on updated Windows 11; EDR products flag the known
drivers and their IOCTL patterns; you are dependent on a specific driver version
and service state. Usually combined with a user-mode mapper (e.g. kdmapper-style)
which is its own detection surface.

### Option C — existing open-source projects / search terms

- `daem0nc0re/VectorKernel` — kernel driver collection including `GetKeyStroke`,
  which attaches to `\Device\KeyboardClass0` and logs `KEYBOARD_INPUT_DATA`
  (closest reference implementation to `rtkbd.c`).
- Process Hacker / System Informer (`KProcessHacker`) — signed, open-source kernel
  driver with process/VM helpers.
- Cheat Engine `DBK` driver — open-source signed driver in the Cheat Engine repo.
- ReactOS — readable open-source reimplementation of `kbdclass`, `win32k` input, etc.
- Microsoft `Windows-driver-samples` — official `kbfiltr` keyboard filter sample
  (shows the proper PnP class-filter/`UpperFilters` + `AddDevice` approach).

Search terms: `Windows kernel keylogger driver github KeyboardClass0`,
`IoAttachDeviceToDeviceStack KeyboardClass0 IRP_MJ_READ completion`,
`kbfiltr keyboard filter driver`, `BYOVD vulnerable driver blocklist list`,
`kdmapper manual map`, `DKOM PsActiveProcessHead PatchGuard`,
`hook NtQuerySystemInformation hide process`.

---

## Load / unload commands

`load.ps1` (elevated):

```powershell
.\load.ps1              # copy rtkbd.sys -> System32\drivers, sc create/start/query rtkbd
.\load.ps1 -TestSign    # bcdedit /set testsigning on (reboot before loading) - fallback only
.\load.ps1 -Unload      # sc stop + sc delete rtkbd, removes installed .sys
.\sign.ps1              # sign rtkbd.sys with a self-signed cert (no elevation)
.\sign.ps1 -Trust       # elevated: trust that cert so DSE accepts the driver
.\sign.ps1 -Untrust     # elevated: remove it again
.\sign.ps1 -Status      # signing / trust / test-signing / Secure Boot / HVCI state
```

Manual equivalent (elevated):

```powershell
New-Item -ItemType Directory -Force C:\ProgramData\Runtime | Out-Null
Copy-Item .\rtkbd.sys C:\Windows\System32\drivers\rtkbd.sys -Force
sc.exe create rtkbd type= kernel binPath= System32\drivers\rtkbd.sys start= demand
sc.exe start rtkbd
sc.exe query rtkbd
# unload:
sc.exe stop rtkbd
sc.exe delete rtkbd
```

INF alternative to `sc create` (from this folder, elevated):

```powershell
rundll32.exe setupapi.dll,InstallHinfSection DefaultInstall 132 .\rtkbd.inf
sc.exe start rtkbd
```

---

## Log file: path + format

- Path: `C:\ProgramData\Runtime\klog.txt` (kernel path `\??\C:\ProgramData\Runtime\klog.txt`).
  The directory must exist before keys arrive; `load.ps1` creates it. The worker
  thread retries `ZwCreateFile` whenever a batch is pending, and appends
  (`FILE_OPEN_IF` + `FILE_APPEND_DATA`), flushing after every batch of up to 64
  entries.
- One line per scan-code event:
  ```
  <tick> <MAKE|BREAK> [E0+|E1+]<hex-scan-code> unit=<n>
  ```
  Example:
  ```
  143267891234 MAKE 1E unit=0
  143267945678 BREAK 1E unit=0
  143268001122 MAKE E0+47 unit=0
  ```
  - `<tick>` is `KeQueryInterruptTime()` (100 ns units since boot; not wall clock).
  - `E0+` / `E1+` marks extended scan codes (`KEY_E0` / `KEY_E1` in `Flags`).
  - `<hex-scan-code>` is the Set-1 make code (`KEYBOARD_INPUT_DATA.MakeCode`);
    translating to characters needs a layout/keymap table (not included).
  - Ring holds 512 entries; when full the oldest entry is overwritten. No
    dropped-count line is emitted.

---

## Limits and caveats

- **Invisible in Task Manager**: rtkbd is a kernel filter, not a user-mode
  process. It has no PID, no image in Task Manager's Processes/Details tabs, and
  no user-mode thread. It is visible as the kernel service `rtkbd`
  (`sc query rtkbd`, `driverquery`), with `rtkbd.sys` on disk, an `UpperFilters`-free
  service key under `HKLM\SYSTEM\CurrentControlSet\Services\rtkbd`, and the
  plaintext `klog.txt`.
- **Hiding a process/PID from Task Manager / Resource Monitor is separate work**:
  those tools enumerate processes via `NtQuerySystemInformation(SystemProcessInformation)`.
  Hiding a process requires either hooking/patching `NtQuerySystemInformation`
  (kernel inline hook/trampoline filtering your entry) or removing the
  `EPROCESS` from `PsActiveProcessHead` (DKOM). On x64, **PatchGuard** (Kernel
  Patch Protection) checks `PsActiveProcessHead`/critical structures and can
  bugcheck (`CRITICAL_STRUCTURE_CORRUPTION`, 0x109) when an unlink is detected;
  a `NtQuerySystemInformation` hook is not a PatchGuard-protected structure but
  can conflict with HVCI / Kernel CET shadow stacks. Neither is implemented here.
- **Signing and DSE**: Windows 10/11 x64 refuses a kernel driver whose signature
  is not rooted in a trusted store ("Windows cannot verify the digital signature
  for ...", error 577, stop `0xC0000428`). Three ways out, best first:
  1. `sign.ps1 -Trust` — self-signed cert into `Root` + `TrustedPublisher`. No
     reboot, no Test Mode watermark, and no `testsigning` flag for an EDR to read.
     Preferred here because this machine runs **VBS/HVCI**, and HVCI is stricter
     about unsigned code than about a trusted self-signed cert.
  2. `load.ps1 -TestSign` — sets `bcdedit /set testsigning on`. Reboot required;
     prints a "Test Mode" watermark; Secure Boot can reject it outright.
  3. Attestation signing via Microsoft Partner Center (EV cert) — zero host
     changes, but needs Partner Center access.
  `bcdedit /enum` and `Confirm-SecureBootUEFI` both need elevation; `sign.ps1
  -Status` degrades gracefully when run unelevated.
- **Unload can wait for a keypress**: the driver uses
  `IoSetCompletionRoutineEx`, which keeps a non-PnP driver from unloading while
  a completion routine it registered is still pending. A forwarded keyboard
  `READ` can stay pending in `kbdclass` indefinitely; `sc stop rtkbd` /
  `.\load.ps1 -Unload` may sit in `STOP_PENDING` until the next keypress lets
  that READ complete and `DriverUnload` run. Press a key (or reboot) if that
  happens.
- **On-demand attach timing**: `sc start` attaches after boot. If `klog.txt`
  stays empty, confirm `sc query rtkbd` is `RUNNING` and `kbdclass` is loaded;
  the filter only sees READs delivered to its device. Pre-logon (secure desktop)
  capture only works if the driver is already attached before win32k opens the
  keyboard device (this INF is a plain service, not an `UpperFilters` boot-time
  filter; adding `AddDevice` + `UpperFilters = rtkbd` would be the production
  improvement, deliberately not included here).
- **No keymap / no wall-clock timestamps**: raw scan-code lines only.
- **Authorized use only**: kernel keylogging is sensitive. Use on machines you
  own or are permitted to monitor.
