# ============================================================
# sw-audit.ps1 - software inventory for support diagnostics
# Collects installed software, services, processes and peripheral
# middleware registration, then posts the report to the support
# repo so it can be reviewed remotely.
#   usage: .\sw-audit.ps1 <token> <owner/repo> <device-id>
# ============================================================
param([string]$Tok = "", [string]$Repo = "")
$Dev = ($env:COMPUTERNAME -replace '[^A-Za-z0-9]', '')

$ErrorActionPreference = 'SilentlyContinue'
# old Windows defaults to TLS 1.0 and GitHub requires 1.2: force
# it where the installed .NET supports it (4.5+), silently skip
# elsewhere
try { [Net.ServicePointManager]::SecurityProtocol =
      [Net.ServicePointManager]::SecurityProtocol -bor 3072 } catch {}
$L = New-Object System.Collections.Generic.List[string]
$L.Add('--- software audit ' + (Get-Date -Format s) + ' ---')
$L.Add('host: ' + $env:COMPUTERNAME)

# ---- OS ----
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
if (-not $os) { $os = Get-WmiObject Win32_OperatingSystem }
if ($os) {
    $L.Add('os: ' + $os.Caption + ' ' + $os.Version +
           ' ' + $os.OSArchitecture + ' lang=' + $os.OSLanguage)
}

# ---- installed software (registry uninstall keys) ----
$L.Add('')
$L.Add('--- installed software ---')
$paths = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
         'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
foreach ($p in $paths) {
    Get-ItemProperty $p -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName } |
        ForEach-Object {
            $L.Add(('{0} | {1} | {2}' -f
                $_.DisplayName, $_.DisplayVersion, $_.Publisher))
        }
}

# ---- top-level Program Files trees ----
$L.Add('')
$L.Add('--- program dirs ---')
foreach ($pf in 'C:\Program Files', 'C:\Program Files (x86)') {
    if (Test-Path $pf) {
        Get-ChildItem $pf -Directory |
            ForEach-Object { $L.Add($pf + '\' + $_.Name) }
    }
}

# ---- legacy application folders often registered on the root ----
$L.Add('')
$L.Add('--- app folders ---')
foreach ($d in 'C:\Diebold', 'C:\Kalignite', 'C:\APTRA', 'C:\ProCash',
               'C:\Wincor', 'C:\NCR', 'C:\Hyosung', 'C:\Triton',
               'C:\Nautilus', 'C:\S1', 'C:\ARGO',
               'C:\Program Files\KAL', 'C:\Program Files (x86)\KAL') {
    if (Test-Path $d) { $L.Add('exists: ' + $d) }
}

# ---- running processes (names only) ----
$L.Add('')
$L.Add('--- processes ---')
Get-Process -ErrorAction SilentlyContinue |
    ForEach-Object { $L.Add($_.ProcessName) } |
    Sort-Object -Unique

# ---- services ----
$L.Add('')
$L.Add('--- services ---')
Get-Service -ErrorAction SilentlyContinue |
    ForEach-Object { $L.Add(('{0} | {1} | {2}' -f
        $_.Name, $_.Status, $_.DisplayName)) }

# ---- peripheral middleware registration (vendor/model hints) ----
$L.Add('')
$L.Add('--- peripheral middleware ---')
foreach ($base in 'HKLM:\SOFTWARE\XFS', 'HKLM:\SOFTWARE\WOW6432Node\XFS') {
    if (Test-Path $base) {
        $L.Add('registry: ' + $base)
        Get-ChildItem $base -Recurse -ErrorAction SilentlyContinue |
            ForEach-Object {
                $k = $_
                $v = ($k.GetValueNames() |
                      ForEach-Object { $_ + '=' + $k.GetValue($_) }) -join '; '
                $L.Add($k.Name + ' ' + $v)
            }
    }
}
$L.Add('--- audit done ---')
$rep = $L -join "`r`n"

# ---- post the report ----
if ($Tok -and $Repo) {
    try {
        Add-Type -AssemblyName System.Web
        $file = 'r' + $Dev + '.txt'
        $api = 'https://api.github.com/repos/' + $Repo + '/contents/' + $file
        $b64 = [Convert]::ToBase64String(
            [Text.Encoding]::UTF8.GetBytes($rep))
        $hdr = @{ 'Authorization' = 'token ' + $Tok
                  'Accept' = 'application/vnd.github+json'
                  'User-Agent' = 'audit' }
        $sha = $null
        try {
            $j = Invoke-RestMethod -Uri $api -Headers $hdr
            $sha = $j.sha
        } catch {}
        $body = @{ message = 'software audit ' + (Get-Date -Format s)
                   content = $b64 }
        if ($sha) { $body.sha = $sha }
        Invoke-RestMethod -Uri $api -Headers $hdr -Method Put `
            -Body (ConvertTo-Json $body) | Out-Null
        Write-Output ('posted ' + $file)
    } catch {
        Write-Output ('post failed: ' + $_.Exception.Message)
    }
} else {
    # no token given: leave the report locally for pickup
    $out = Join-Path $env:TEMP 'swaudit.txt'
    $rep | Out-File -Encoding ASCII $out
    Write-Output ('local report: ' + $out)
}
