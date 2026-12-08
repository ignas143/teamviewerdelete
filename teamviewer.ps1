#Requires -RunAsAdministrator

$ErrorActionPreference = "Continue"

Write-Output "Starting TeamViewer removal..."

# 1. Stop TeamViewer processes
Get-Process -ErrorAction SilentlyContinue |
    Where-Object { $_.ProcessName -match '^TeamViewer' } |
    Stop-Process -Force -ErrorAction SilentlyContinue

# 2. Stop TeamViewer services
$Services = Get-Service | Where-Object {
    $_.Name -match '^TeamViewer' -or
    $_.DisplayName -match '^TeamViewer'
}

$Services | Stop-Service -Force -ErrorAction SilentlyContinue

# 3. Detect installed TeamViewer products
$RegistryPaths = @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*"
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
    "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*"
)

$Programs = Get-ItemProperty $RegistryPaths -ErrorAction SilentlyContinue |
    Where-Object {
        $_.DisplayName -match 'TeamViewer' -or
        $_.Publisher -match 'TeamViewer'
    }

# 4. Uninstall registered products
foreach ($Program in $Programs) {

    Write-Output "Uninstalling $($Program.DisplayName)"

    try {
        if ($Program.WindowsInstaller -eq 1 -and
            $Program.PSChildName -match '^\{[0-9A-Fa-f-]{36}\}$') {

            $Result = Start-Process "msiexec.exe" `
                -ArgumentList "/x $($Program.PSChildName) /qn /norestart" `
                -Wait -PassThru

        } elseif ($Program.QuietUninstallString -match '^"([^"]+)"\s*(.*)$') {

            $Result = Start-Process -FilePath $Matches[1] `
                -ArgumentList $Matches[2] -Wait -PassThru

        } elseif ($Program.UninstallString -match '^"([^"]+)"\s*(.*)$') {

            $Result = Start-Process -FilePath $Matches[1] `
                -ArgumentList "$($Matches[2]) /S" `
                -Wait -PassThru

        } else {
            Write-Warning "Unsupported uninstall command."
            continue
        }

        Write-Output "Uninstall exit code: $($Result.ExitCode)"

    } catch {
        Write-Warning $_
    }
}

# 5. Remove remaining TeamViewer processes
Get-Process -ErrorAction SilentlyContinue |
    Where-Object { $_.ProcessName -match '^TeamViewer' } |
    Stop-Process -Force -ErrorAction SilentlyContinue

# 6. Delete remaining services
Get-Service | Where-Object {
    $_.Name -match '^TeamViewer' -or
    $_.DisplayName -match '^TeamViewer'
} | ForEach-Object {
    sc.exe delete $_.Name
}

# 7. Remove scheduled tasks
Get-ScheduledTask -ErrorAction SilentlyContinue |
    Where-Object {
        $_.TaskName -match 'TeamViewer' -or
        $_.TaskPath -match 'TeamViewer'
    } |
    Unregister-ScheduledTask -Confirm:$false

# 8. Remove installation folders
$Folders = @(
    "$env:ProgramFiles\TeamViewer"
    "${env:ProgramFiles(x86)}\TeamViewer"
    "$env:ProgramData\TeamViewer"
)

foreach ($Folder in $Folders) {
    if (Test-Path -LiteralPath $Folder) {
        Write-Output "Removing $Folder"
        Remove-Item -LiteralPath $Folder -Recurse -Force
    }
}

# 9. Remove TeamViewer data from user profiles
$Profiles = Get-CimInstance Win32_UserProfile |
    Where-Object { -not $_.Special -and $_.LocalPath }

foreach ($Profile in $Profiles) {

    $UserFolders = @(
        "$($Profile.LocalPath)\AppData\Roaming\TeamViewer"
        "$($Profile.LocalPath)\AppData\Local\TeamViewer"
        "$($Profile.LocalPath)\AppData\LocalLow\TeamViewer"
    )

    foreach ($Folder in $UserFolders) {
        if (Test-Path -LiteralPath $Folder) {
            Remove-Item -LiteralPath $Folder -Recurse -Force
        }
    }

    # Remove named TeamViewer portable executables
    foreach ($Location in @("Desktop", "Downloads")) {
        $Path = Join-Path $Profile.LocalPath $Location

        if (Test-Path -LiteralPath $Path) {
            Get-ChildItem -LiteralPath $Path `
                -Filter "TeamViewer*.exe" -File -Recurse `
                -ErrorAction SilentlyContinue |
                Remove-Item -Force
        }
    }
}

# 10. Remove TeamViewer registry settings
$RegistryKeys = @(
    "HKLM:\SOFTWARE\TeamViewer"
    "HKLM:\SOFTWARE\WOW6432Node\TeamViewer"
    "HKCU:\SOFTWARE\TeamViewer"
)

foreach ($Key in $RegistryKeys) {
    if (Test-Path -LiteralPath $Key) {
        Remove-Item -LiteralPath $Key -Recurse -Force
    }
}

# 11. Clean loaded user registry hives
Get-ChildItem Registry::HKEY_USERS |
    Where-Object {
        $_.PSChildName -match '^S-1-5-21-'
    } |
    ForEach-Object {
        $Key = "$($_.PSPath)\Software\TeamViewer"

        if (Test-Path -LiteralPath $Key) {
            Remove-Item -LiteralPath $Key -Recurse -Force
        }
    }

# 12. Verify remaining installations
$Remaining = Get-ItemProperty $RegistryPaths `
    -ErrorAction SilentlyContinue |
    Where-Object {
        $_.DisplayName -match 'TeamViewer' -or
        $_.Publisher -match 'TeamViewer'
    }

if ($Remaining) {
    Write-Warning "Some registered TeamViewer products remain."
    $Remaining | Select-Object DisplayName, DisplayVersion
} else {
    Write-Output "No registered TeamViewer products remain."
}

# 13. Restart computer
Write-Output "Computer will restart in 60 seconds."

shutdown.exe /r /t 60 /c "TeamViewer removal completed. Computer restart required."