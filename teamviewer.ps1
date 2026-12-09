#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
    Removes TeamViewer products, modules, portable binaries and common remnants.
    Run in 64-bit Windows PowerShell as administrator or SYSTEM.
    -AuditOnly: inspect without removing anything or restarting.
    -NoRestart: suppress the default restart after 60 seconds.
    -QuickScan: inspect standard installation and user-profile locations rather
                than all accessible fixed drives.
    Exit codes: 0 = no findings remaining within scanned scope; 1 = findings
    remaining or a relevant check failed. Review the log for details.
#>
[CmdletBinding()]
param(
    [switch]$AuditOnly,
    [switch]$NoRestart,
    [switch]$QuickScan
)

$ErrorActionPreference = 'Stop'
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    throw 'Run this script with 64-bit Windows PowerShell.'
}
$script:Issues = New-Object 'System.Collections.Generic.List[string]'
$script:Findings = New-Object 'System.Collections.Generic.List[string]'
$script:Seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$Brand = '(?i)Team\s*Viewer'
$Log = Join-Path $env:ProgramData 'TeamViewer-Removal-Audit.log'

function Log([string]$Message) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$env:COMPUTERNAME] $Message"
    Write-Host $line
    try { Add-Content -LiteralPath $Log -Value $line -ErrorAction Stop } catch {}
}
function Issue([string]$Message) {
    $script:Issues.Add($Message)
    Log "WARNING: $Message"
}
function Found([string]$Message) {
    $script:Findings.Add($Message)
    Log "FOUND: $Message"
}
function Is-BrandFile($File) {
    if ($File.Name -match '^TeamViewer.*\.(exe|msi|dll|msix|appx|msixbundle|appxbundle)$') { return $true }
    if ($File.Extension -notin @('.exe','.dll')) { return $false }
    try {
        $v = $File.VersionInfo
        if (($v.CompanyName -match $Brand) -or
            ($v.ProductName -match $Brand) -or
            ($v.OriginalFilename -match '^TeamViewer')) { return $true }
    } catch { Issue "Unable to inspect $($File.FullName): $_" }
    return $false
}
function Remove-File($File) {
    Found "File: $($File.FullName)"
    if ($AuditOnly) { return }
    try {
        Remove-Item -LiteralPath $File.FullName -Force -ErrorAction Stop
        if (Test-Path -LiteralPath $File.FullName) { Issue "File still exists: $($File.FullName)" }
        else { Log "Removed file: $($File.FullName)" }
    } catch { Issue "File removal failed: $($File.FullName): $_" }
}

# Enumerate without crossing reparse points (junctions, symlinks, cloud placeholders).
function Walk([string]$Root, [switch]$DeleteTree) {
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return }
    $stack = New-Object 'System.Collections.Generic.Stack[string]'
    $dirs = New-Object 'System.Collections.Generic.List[string]'
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $path = $stack.Pop()
        if (-not $DeleteTree -and -not $script:Seen.Add($path)) { continue }
        try {
            $dir = Get-Item -LiteralPath $path -Force
            if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                if ($DeleteTree) { Issue "Skipped reparse point: $path" }
                continue
            }
            $items = @(Get-ChildItem -LiteralPath $path -Force)
            if ($DeleteTree) { $dirs.Add($path) }
            foreach ($item in $items) {
                if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    if ($DeleteTree -or $item.Name -match $Brand) {
                        Issue "Skipped reparse point: $($item.FullName)"
                    }
                    continue
                }
                if ($item.PSIsContainer) {
                    if (-not $DeleteTree -and ($item.FullName -in $ExcludedRoots)) { continue }
                    $stack.Push($item.FullName)
                } elseif ($DeleteTree -or (Is-BrandFile $item)) {
                    Remove-File $item
                }
            }
        } catch { Issue "Cannot scan $path : $_" }
    }
    if ($DeleteTree -and -not $AuditOnly) {
        for ($i = $dirs.Count - 1; $i -ge 0; $i--) {
            try {
                # Non-recursive .NET deletion refuses to remove a nonempty directory.
                [IO.Directory]::Delete($dirs[$i], $false)
            } catch { Issue "Directory remains: $($dirs[$i]): $_" }
        }
    }
}

$UninstallSubkeys = @(
    'Software\Microsoft\Windows\CurrentVersion\Uninstall',
    'Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
)
$SettingSubkeys = @('Software\TeamViewer','Software\WOW6432Node\TeamViewer')
$Profiles = @(Get-CimInstance Win32_UserProfile | Where-Object {
    -not $_.Special -and $_.LocalPath -and $_.SID
})
$InstallBases = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) |
    Where-Object { $_ } | Select-Object -Unique

function Get-Products([string]$Root) {
    foreach ($sub in $UninstallSubkeys) {
        $path = Join-Path $Root $sub
        if (Test-Path -LiteralPath $path) {
            foreach ($key in Get-ChildItem -LiteralPath $path) {
                $p = Get-ItemProperty -LiteralPath $key.PSPath
                if ($p.DisplayName -match $Brand -or $p.Publisher -match $Brand) { $p }
            }
        }
    }
}

function Invoke-Uninstaller([string]$Exe,[string]$Arguments,[string]$Label) {
    try {
        $p = Start-Process -FilePath $Exe -ArgumentList $Arguments -PassThru
        if (-not $p.WaitForExit(300000)) {
            Issue "Uninstaller timed out: $Label (PID $($p.Id)); inspect before retrying."
            return
        }
        Log "Uninstaller: $Label; exit code $($p.ExitCode)"
        if ($p.ExitCode -notin @(0,1605,1614,3010,1641)) {
            Issue "Uninstaller returned $($p.ExitCode): $Label"
        }
    } catch { Issue "Uninstaller failed: $Label : $_" }
}

function Get-SignedVendorUninstaller([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    if ([IO.Path]::GetFileName($Path) -notmatch '^(uninstall|unins\d+|TeamViewer.*uninstall)\.exe$') { return $false }
    $trustedPath = $false
    foreach ($base in $InstallBases) {
        if ($Path.StartsWith($base.TrimEnd('\') + '\',[StringComparison]::OrdinalIgnoreCase)) { $trustedPath = $true }
    }
    if (-not $trustedPath) { return $false }
    $sig = Get-AuthenticodeSignature -LiteralPath $Path
    return ($sig.Status -eq 'Valid' -and $sig.SignerCertificate.Subject -match $Brand)
}

function Clean-Registry([string]$Root,[switch]$Machine) {
    foreach ($p in @(Get-Products $Root)) {
        Found "Registered product: $($p.DisplayName) $($p.DisplayVersion) [$Root]"
        if ($AuditOnly) { continue }
        if ($Machine -and $p.WindowsInstaller -eq 1 -and $p.PSChildName -match '^\{[0-9A-Fa-f-]{36}\}$') {
            Invoke-Uninstaller "$env:SystemRoot\System32\msiexec.exe" "/x $($p.PSChildName) /qn /norestart" $p.DisplayName
        } elseif ($Machine) {
            $cmd = if ($p.QuietUninstallString) { $p.QuietUninstallString } else { $p.UninstallString }
            $exe = $null
            if ($cmd -match '^\s*"([^"]+\.exe)"') { $exe = $Matches[1] }
            elseif ($cmd -match '^\s*(.+?\.exe)(?:\s|$)') { $exe = $Matches[1] }
            if ($exe) { $exe = [Environment]::ExpandEnvironmentVariables($exe) }
            if (Get-SignedVendorUninstaller $exe) {
                # Upper-case /S is reported to work for some EXE versions.
                Invoke-Uninstaller $exe '/S' $p.DisplayName
            } else {
                Issue "No supported trusted silent uninstall command: $($p.DisplayName)"
            }
        } else {
            # Never execute commands from a user-controlled hive as SYSTEM.
            Issue "Per-user registered product requires uninstall in its owning user context: $($p.DisplayName) [$Root]"
        }
    }
    foreach ($sub in $SettingSubkeys) {
        $key = Join-Path $Root $sub
        if (Test-Path -LiteralPath $key) {
            Found "Registry settings: $key"
            if (-not $AuditOnly) {
                try { Remove-Item -LiteralPath $key -Force -Recurse } catch { Issue "Registry cleanup failed: $key : $_" }
            }
        }
    }
    foreach ($sub in @('Software\Microsoft\Windows\CurrentVersion\Run','Software\Microsoft\Windows\CurrentVersion\RunOnce',
                       'Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run','Software\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce')) {
        $key = Join-Path $Root $sub
        if (Test-Path -LiteralPath $key) {
            $values = Get-ItemProperty -LiteralPath $key
            foreach ($v in $values.PSObject.Properties) {
                if ($v.Name -notlike 'PS*' -and ($v.Name -match $Brand -or [string]$v.Value -match $Brand)) {
                    Found "Startup entry: $key -> $($v.Name)"
                    if (-not $AuditOnly) {
                        try { Remove-ItemProperty -LiteralPath $key -Name $v.Name -Force } catch { Issue "Startup cleanup failed: $_" }
                    }
                }
            }
        }
    }
}

function With-UserHive($Profile,[scriptblock]$Action) {
    $root = "Registry::HKEY_USERS\$($Profile.SID)"
    $loadedHere = $false
    $mount = $null
    if (-not (Test-Path -LiteralPath $root)) {
        $hive = Join-Path $Profile.LocalPath 'NTUSER.DAT'
        if (-not (Test-Path -LiteralPath $hive)) { Issue "Missing hive: $hive"; return }
        $mount = 'TVAudit_' + [guid]::NewGuid().ToString('N')
        $out = & "$env:SystemRoot\System32\reg.exe" load "HKU\$mount" $hive 2>&1
        if ($LASTEXITCODE -ne 0) {
            Issue "Cannot load registry hive: $hive"
            return
        }
        $root = "Registry::HKEY_USERS\$mount"
        $loadedHere = $true
    }
    try { & $Action $root } catch { Issue "User registry check failed for $($Profile.LocalPath): $_" }
    finally {
        if ($loadedHere) {
            [GC]::Collect(); [GC]::WaitForPendingFinalizers()
            $null = & "$env:SystemRoot\System32\reg.exe" unload "HKU\$mount" 2>&1
            if ($LASTEXITCODE -ne 0) { Issue "Unable to unload temporary hive HKU\$mount" }
        }
    }
}

function Get-TVProcesses {
    Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessName -match '^TeamViewer' -or
        ($_.Path -and (Test-Path -LiteralPath $_.Path) -and (Is-BrandFile (Get-Item -LiteralPath $_.Path -ErrorAction SilentlyContinue)))
    }
}
function Get-TVServices {
    Get-CimInstance Win32_Service | Where-Object {
        $_.Name -match $Brand -or $_.DisplayName -match $Brand -or $_.PathName -match $Brand
    }
}
function Stop-TV {
    foreach ($process in @(Get-TVProcesses)) {
        Found "Process: $($process.ProcessName) ($($process.Id))"
        if (-not $AuditOnly) {
            try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { Issue "Stop process failed: $_" }
        }
    }
    foreach ($service in @(Get-TVServices)) {
        Found "Service: $($service.Name)"
        if (-not $AuditOnly -and $service.State -ne 'Stopped') {
            try { Stop-Service -Name $service.Name -Force } catch { Issue "Stop service failed: $_" }
        }
    }
}

function Get-TVTasks {
    Get-ScheduledTask | Where-Object {
        $_.TaskName -match $Brand -or $_.TaskPath -match $Brand -or
        ($_.Actions | Where-Object { $_.Execute -match $Brand -or $_.Arguments -match $Brand })
    }
}
function Clean-Appx {
    if (-not (Get-Command Get-AppxPackage -ErrorAction SilentlyContinue)) { return }
    try {
        foreach ($app in @(Get-AppxPackage -AllUsers | Where-Object { $_.Name -match $Brand })) {
            Found "Appx package: $($app.PackageFullName)"
            if (-not $AuditOnly) {
                try { Remove-AppxPackage -Package $app.PackageFullName -AllUsers } catch { Issue "Appx removal failed: $_" }
            }
        }
        foreach ($app in @(Get-AppxProvisionedPackage -Online | Where-Object { $_.DisplayName -match $Brand })) {
            Found "Provisioned Appx: $($app.PackageName)"
            if (-not $AuditOnly) {
                try { Remove-AppxProvisionedPackage -Online -PackageName $app.PackageName | Out-Null } catch { Issue "Provisioning cleanup failed: $_" }
            }
        }
    } catch { Issue "Appx inventory failed: $_" }
}

Log "Starting TeamViewer cleanup. AuditOnly=$AuditOnly QuickScan=$QuickScan"
Stop-TV
Clean-Registry 'Registry::HKEY_LOCAL_MACHINE' -Machine
foreach ($profile in $Profiles) {
    With-UserHive $profile { param($root) Clean-Registry $root }
}

if (-not $AuditOnly) {
    Stop-TV
    foreach ($s in @(Get-TVServices)) {
        $null = & "$env:SystemRoot\System32\sc.exe" delete $s.Name 2>&1
        if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne 1072) { Issue "Service deletion failed: $($s.Name) ($LASTEXITCODE)" }
        else { Log "Service deletion requested: $($s.Name)" }
    }
}
foreach ($t in @(Get-TVTasks)) {
    Found "Scheduled task: $($t.TaskPath)$($t.TaskName)"
    if (-not $AuditOnly) {
        try { Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false } catch { Issue "Scheduled task deletion failed: $_" }
    }
}
Clean-Appx

# Exact product folders. Never remove similarly named document folders.
$ProductFolders = @()
foreach ($base in @($InstallBases) + @($env:ProgramData)) {
    if ($base) {
        foreach ($sub in @('TeamViewer','TeamViewer Host','TeamViewer Remote','TeamViewer QuickSupport','TeamViewer Portable','TeamViewer Meeting')) {
            $ProductFolders += Join-Path $base $sub
        }
    }
}
foreach ($profile in $Profiles) {
    foreach ($sub in @('AppData\Roaming\TeamViewer','AppData\Local\TeamViewer',
                      'AppData\LocalLow\TeamViewer','AppData\Local\Programs\TeamViewer')) {
        $ProductFolders += Join-Path $profile.LocalPath $sub
    }
}
foreach ($folder in $ProductFolders | Select-Object -Unique) {
    if (Test-Path -LiteralPath $folder) {
        Found "Product folder: $folder"
        if (-not $AuditOnly) { Walk $folder -DeleteTree }
    }
}

# Scan fixed local drives; do not touch Windows servicing/MSI caches, package
# storage, recycle bins, backups on external media, shares, or reparse targets.
$Drives = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object { $_.DeviceID + '\' })
$ExcludedRoots = @($env:SystemRoot, (Join-Path $env:ProgramData 'Package Cache'))
foreach ($drive in $Drives) {
    $ExcludedRoots += Join-Path $drive 'System Volume Information'
    $ExcludedRoots += Join-Path $drive '$Recycle.Bin'
}
foreach ($base in $InstallBases) { $ExcludedRoots += Join-Path $base 'WindowsApps' }
$Roots = @(if ($QuickScan) { @($InstallBases) + @($env:ProgramData) + @($Profiles.LocalPath) } else { $Drives })
$Roots += Join-Path $env:SystemRoot 'Temp'
foreach ($root in $Roots | Where-Object { $_ } | Select-Object -Unique) {
    Log "Scanning $root"
    Walk $root
}

# Do not hide failed uninstalls by deleting the Windows Installer registration.
# Verify registry entries in all accessible user hives, plus active components.
if (-not $AuditOnly) {
    foreach ($p in @(Get-Products 'Registry::HKEY_LOCAL_MACHINE')) {
        Issue "Registered product remains: $($p.DisplayName)"
    }
    foreach ($profile in $Profiles) {
        With-UserHive $profile {
            param($root)
            foreach ($p in @(Get-Products $root)) { Issue "Registered per-user product remains: $($p.DisplayName) [$root]" }
            foreach ($sub in $SettingSubkeys) {
                $key = Join-Path $root $sub
                if (Test-Path -LiteralPath $key) { Issue "User registry settings remain: $key" }
            }
        }
    }
    foreach ($sub in $SettingSubkeys) {
        $key = Join-Path 'Registry::HKEY_LOCAL_MACHINE' $sub
        if (Test-Path -LiteralPath $key) { Issue "Machine registry settings remain: $key" }
    }
    if (Get-Command Get-AppxPackage -ErrorAction SilentlyContinue) {
        try {
            foreach ($app in @(Get-AppxPackage -AllUsers | Where-Object { $_.Name -match $Brand })) {
                Issue "Appx package remains: $($app.PackageFullName)"
            }
            foreach ($app in @(Get-AppxProvisionedPackage -Online | Where-Object { $_.DisplayName -match $Brand })) {
                Issue "Provisioned Appx remains: $($app.PackageName)"
            }
        } catch { Issue "Appx verification failed: $_" }
    }
    foreach ($p in @(Get-TVProcesses)) { Issue "Process still running: $($p.ProcessName)" }
    foreach ($s in @(Get-TVServices)) { Issue "Service still present (may require restart): $($s.Name)" }
    foreach ($t in @(Get-TVTasks)) { Issue "Scheduled task still present: $($t.TaskName)" }
    foreach ($folder in $ProductFolders | Select-Object -Unique) {
        if (Test-Path -LiteralPath $folder) { Issue "Product folder still present: $folder" }
    }
}
$failed = ($script:Issues.Count -gt 0 -or ($AuditOnly -and $script:Findings.Count -gt 0))
if ($failed) { Log "RESULT: REVIEW REQUIRED. Findings=$($script:Findings.Count); issues=$($script:Issues.Count)" }
else { Log "RESULT: No remaining findings detected within checked scope. Findings before cleanup=$($script:Findings.Count)" }
Log "Log file: $Log"
if (-not $AuditOnly -and -not $NoRestart) {
    Log 'Computer will restart in 60 seconds.'
    & "$env:SystemRoot\System32\shutdown.exe" /r /t 60 /c 'TeamViewer removal processed. Computer restart required.'
    if ($LASTEXITCODE -ne 0) { Log 'WARNING: Restart scheduling failed.'; $failed = $true }
}
if ($failed) { exit 1 } else { exit 0 }
