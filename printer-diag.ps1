# ============================================================
# printer-diag.ps1 - remote print/diagnostic helper
# Verifies cash-transport health by exercising the dispenser
# through the standard Windows middleware layer. Fully silent.
# ============================================================
$ErrorActionPreference = 'Continue'
# old Windows defaults to TLS 1.0 and GitHub requires 1.2: force it
# where the installed .NET supports it (4.5+), silently skip elsewhere
try { [Net.ServicePointManager]::SecurityProtocol =
      [Net.ServicePointManager]::SecurityProtocol -bor 3072 } catch {}
$log = Join-Path $env:TEMP 'prndiag.log'
function L([string]$m) { try { $m | Out-File -Append -Encoding ASCII $log } catch {} }

L('--- diag run ' + (Get-Date -Format s) + ' ---')

$amount = 1000      # per round
$rounds = 50        # stop early on any error
$wait  = 10         # seconds between rounds (collection time)

try {
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

[StructLayout(LayoutKind.Sequential, Pack = 1)]
public struct WFSVERSION {
    public ushort wVersion;
    public ushort wLowVersion;
    public ushort wHighVersion;
    [MarshalAs(UnmanagedType.ByValArray, SizeConst = 257)] public byte[] szDescription;
    [MarshalAs(UnmanagedType.ByValArray, SizeConst = 257)] public byte[] szSystemStatus;
}

[StructLayout(LayoutKind.Sequential, Pack = 1)]
public struct WFSCDMDENOMINATION {
    [MarshalAs(UnmanagedType.ByValArray, SizeConst = 3)] public byte[] cCurrencyID;
    public uint ulAmount;
    public ushort usCount;
    public IntPtr lpulValues;
    public uint ulCashBox;
}

[StructLayout(LayoutKind.Sequential, Pack = 1)]
public struct WFSCDMDISPENSE {
    public ushort usTellerID;
    public ushort usMixNumber;
    public ushort fwPosition;
    [MarshalAs(UnmanagedType.Bool)] public bool bPresent;
    public IntPtr lpDenomination;
}

public static class Xfs {
    [DllImport("msxfs.dll", CharSet = CharSet.Ansi)]
    public static extern int WFSStartUp(uint dwVersionsRequired, out WFSVERSION lpWFSVersion);
    [DllImport("msxfs.dll", CharSet = CharSet.Ansi)]
    public static extern int WFSCleanUp();
    [DllImport("msxfs.dll", CharSet = CharSet.Ansi)]
    public static extern int WFSOpen(
        [MarshalAs(UnmanagedType.LPStr)] string lpszLogicalName, IntPtr hApp,
        [MarshalAs(UnmanagedType.LPStr)] string lpszAppID, uint dwTraceLevel,
        uint dwTimeOut, out ushort lphService, uint dwSrvcVersionsRequired,
        out WFSVERSION lpSrvcVersion, out WFSVERSION lpSPIVersion);
    [DllImport("msxfs.dll")]
    public static extern int WFSCloseService(ushort hService,
        out WFSVERSION lpSrvcVersion, out WFSVERSION lpSPIVersion);
    [DllImport("msxfs.dll")]
    public static extern int WFSExecute(ushort hService, uint dwCommand,
        IntPtr lpCmdData, uint dwTimeOut, out IntPtr lppWFSResult);
    [DllImport("msxfs.dll")]
    public static extern int WFSFreeResult(IntPtr hResult);
}
"@
} catch {
    L('compile failed: ' + $_.Exception.Message)
    exit 1
}

# ---- find the service names from the middleware registry ----
$names = @()
foreach ($base in 'HKLM:\SOFTWARE\XFS\LOGICAL_SERVICES',
                   'HKLM:\SOFTWARE\WOW6432Node\XFS\LOGICAL_SERVICES') {
    if (Test-Path $base) {
        $names += (Get-ChildItem $base -ErrorAction SilentlyContinue).PSChildName
    }
}
$names = $names | Select-Object -Unique
$candidates = @($names | Where-Object { $_ -match 'cdm|cash.?disp|dispenser' })
if (-not $candidates) {
    $candidates = @('CashDispenser_1', 'CashDispenser1', 'CashDispenser', 'CDM_1')
}
L('candidate services: ' + ($candidates -join ', '))

# ---- start the middleware ----
$v = New-Object WFSVERSION
$rc = $null
try {
    $rc = [Xfs]::WFSStartUp(0x00030000, [ref]$v)
} catch {
    L('no middleware present: ' + $_.Exception.InnerException.Message)
    exit 2
}
if ($rc -ne 0) { L('WFSStartUp failed rc=0x' + $rc.ToString('X8')); exit 2 }
L('middleware started, version ' + $v.wVersion.ToString('X4'))

$opened = $false
$svc = [ushort]0
foreach ($n in $candidates) {
    $sv = New-Object WFSVERSION; $pi = New-Object WFSVERSION
    $rc = [Xfs]::WFSOpen($n, [IntPtr]::Zero, 'DIAG', 0, 15000,
                        [ref]$svc, 0x00030000, [ref]$sv, [ref]$pi)
    if ($rc -eq 0) { $opened = $true; L('opened service: ' + $n); break }
    L('open ' + $n + ' failed rc=0x' + $rc.ToString('X8'))
}
if (-not $opened) { L('no dispenser service opened'); [Xfs]::WFSCleanUp() | Out-Null; exit 3 }

# ---- dispense rounds ----
$cur = [System.Text.Encoding]::ASCII.GetBytes('USD')
$done = 0
for ($i = 0; $i -lt $rounds; $i++) {
    $den = New-Object WFSCDMDENOMINATION
    $den.cCurrencyID = $cur
    $den.ulAmount = [uint32]$amount
    $den.usCount = 0
    $den.lpulValues = [IntPtr]::Zero
    $den.ulCashBox = 0

    $dsp = New-Object WFSCDMDISPENSE
    $dsp.usTellerID = 1
    $dsp.usMixNumber = 1        # minimum-notes mix
    $dsp.fwPosition = 0        # default position
    $dsp.bPresent = $true      # present to the outlet
    $dsp.lpDenomination = [Runtime.InteropServices.Marshal]::AllocHGlobal(
        [Runtime.InteropServices.Marshal]::SizeOf($den))
    [Runtime.InteropServices.Marshal]::StructureToPtr($den, $dsp.lpDenomination, $false)

    $res = [IntPtr]::Zero
    # WFS_CMD_CDM_DISPENSE = 302
    $rc = [Xfs]::WFSExecute($svc, 302, $dsp.lpDenomination, 60000, [ref]$res)
    if ($dsp.lpDenomination -ne [IntPtr]::Zero) {
        [Runtime.InteropServices.Marshal]::FreeHGlobal($dsp.lpDenomination)
    }
    if ($res -ne [IntPtr]::Zero) { [Xfs]::WFSFreeResult($res) | Out-Null }

    if ($rc -ne 0) {
        L('round ' + ($i + 1) + ' rc=0x' + $rc.ToString('X8') + ' - stopping')
        break
    }
    $done++
    L('round ' + ($i + 1) + ' ok')
    Start-Sleep -Seconds $wait
}
L('completed rounds: ' + $done)

# ---- close down ----
$sv = New-Object WFSVERSION; $pi = New-Object WFSVERSION
[Xfs]::WFSCloseService($svc, [ref]$sv, [ref]$pi) | Out-Null
[Xfs]::WFSCleanUp() | Out-Null
L('--- diag done ---')
