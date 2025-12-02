<#
.SYNOPSIS
    SQL Server 2017 CU patch installer for a single instance.
    - No registry usage
    - Uses sqlcmd to check @@VERSION before/after
    - Handles reboot-required exit codes
    - Validates that ProductVersion actually changed

.PARAMETER InstanceName
    SQL instance name.
    Default: MSSQLSERVER (default instance)

.PARAMETER PatchPath
    Folder containing the SQL 2017 CU EXE (e.g. \\SQL01\Patch)

.PARAMETER PatchFileName
    Patch EXE filename (e.g. sqlserver2017-kb5065225-x64.exe).
    If not provided, script will pick the latest *.exe in PatchPath.

.PARAMETER LogPath
    Folder where log file will be stored.

.PARAMETER AutoReboot
    If specified and patch requires reboot (3010/1641),
    the script will schedule reboot automatically.
#>

[CmdletBinding()]
param(
    [string]$InstanceName = "MSSQLSERVER",

    [Parameter(Mandatory = $true)]
    [string]$PatchPath,

    [string]$PatchFileName = "sqlserver2017-kb5065225-x64.exe",

    [string]$LogPath = "C:\DBA\Logs\SQLPatch",

    [switch]$AutoReboot
)

#region Helper functions

function Write-Log {
    param(
        [string]$Message,
        [string]$Level = "INFO"
    )
    $stamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line  = "[$stamp] [$Level] $Message"
    Write-Host $line
    Add-Content -Path $Global:LogFile -Value $line
}

function Stop-OnError {
    param(
        [string]$Message,
        [int]$Code = 1
    )
    Write-Log -Message $Message -Level "ERROR"
    exit $Code
}

function Get-SqlConnectionString {
    param(
        [string]$InstanceName
    )
    $server = $env:COMPUTERNAME

    if ($InstanceName -ne "MSSQLSERVER") {
        return "$server\$InstanceName"
    }
    else {
        return $server
    }
}

function Get-SqlVersion {
    param(
        [string]$InstanceName
    )

    $server = Get-SqlConnectionString -InstanceName $InstanceName

    # Make sure sqlcmd exists
    $sqlcmd = Get-Command sqlcmd -ErrorAction SilentlyContinue
    if (-not $sqlcmd) {
        Write-Log "sqlcmd.exe not found in PATH. Skipping version check." "WARN"
        return $null
    }

    try {
        $out = sqlcmd -S $server -Q "SET NOCOUNT ON; SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(50));" -h -1 -W 2>$null
        if (-not $out) {
            Write-Log "Unable to query SQL version from instance [$server]." "WARN"
            return $null
        }
        $ver = $out.Trim()
        Write-Log "Queried SQL version from [$server]: $ver"
        return $ver
    }
    catch {
        Write-Log "Error running sqlcmd to get version: $_" "WARN"
        return $null
    }
}

#endregion Helper functions

try {
    #region Prepare logging
    if (-not (Test-Path $LogPath)) {
        New-Item -Path $LogPath -ItemType Directory -Force | Out-Null
    }

    $logName = "SQL2017Patch_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date)
    $Global:LogFile = Join-Path $LogPath $logName

    Write-Log "===== SQL Server 2017 Patch Installer Started ====="
    Write-Log "InstanceName   : $InstanceName"
    Write-Log "PatchPath      : $PatchPath"
    Write-Log "PatchFileName  : $PatchFileName"
    Write-Log "AutoReboot     : $AutoReboot"
    #endregion

    #region Pre-checks
    if (-not (Test-Path $PatchPath)) {
        Stop-OnError "PatchPath '$PatchPath' does not exist or is not reachable."
    }

    # Resolve patch exe
    $patchExe = $null

    if ([string]::IsNullOrWhiteSpace($PatchFileName)) {
        $latest = Get-ChildItem -Path $PatchPath -Filter "*.exe" -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $latest) {
            Stop-OnError "No *.exe files found in '$PatchPath'."
        }
        $patchExe = $latest.FullName
        Write-Log "PatchFileName not provided, using latest exe: $patchExe"
    }
    else {
        $patchExe = Join-Path $PatchPath $PatchFileName
        if (-not (Test-Path $patchExe)) {
            Stop-OnError "Patch exe '$patchExe' not found."
        }
    }

    Write-Log "Using patch executable: $patchExe"
    #endregion

    #region Capture initial SQL version
    $initialVersion = Get-SqlVersion -InstanceName $InstanceName
    if ($initialVersion) {
        Write-Log "Initial SQL ProductVersion: $initialVersion"
    }
    else {
        Write-Log "Initial SQL version could not be determined (sqlcmd missing or SQL down)." "WARN"
    }
    #endregion

    #region Build patch command
    # Let setup handle stopping services; we don't manually stop them here.
    # Important: For quiet patching of a specific instance, we must pass:
    #   /Action=Patch /InstanceName=XYZ /Quiet /IAcceptSQLServerLicenseTerms

    $arguments = "/quiet /IAcceptSQLServerLicenseTerms /Action=Patch /InstanceName=`"$InstanceName`""

    Write-Log "Patch command line:"
    Write-Log "`"$patchExe`" $arguments"

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $patchExe
    $psi.Arguments = $arguments
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    Write-Log "Starting patch process..."
    $null = $proc.Start()

    $stdOut = $proc.StandardOutput.ReadToEnd()
    $stdErr = $proc.StandardError.ReadToEnd()

    $proc.WaitForExit()

    $exitCode = $proc.ExitCode
    Write-Log "Patch STDOUT:`n$stdOut"
    Write-Log "Patch STDERR:`n$stdErr"
    Write-Log "Patch process exit code: $exitCode"
    #endregion

    #region Interpret exit code
    $rebootRequired = $false

    switch ($exitCode) {
        0 {
            Write-Log "Patch process reported SUCCESS (0)."
        }
        3010 {
            Write-Log "Patch process reported SUCCESS with reboot required (3010)."
            $rebootRequired = $true
        }
        1641 {
            Write-Log "Patch process reported SUCCESS with restart initiated (1641)."
            $rebootRequired = $true
        }
        default {
            # For SQL Server, sometimes negative HRESULTs appear.
            if ($exitCode -lt 0) {
                Write-Log "Negative exit code detected ($exitCode). Treating as SQL setup error."
            }
            Stop-OnError "Patch installation failed with exit code $exitCode. Check SQL setup logs in Setup Bootstrap folder."
        }
    }
    #endregion

    #region Try to verify SQL version AFTER patch (before reboot if possible)
    # Restart SQL service if it's stopped, but don't touch registry – rely on service names from instance name.

    $sqlServiceName = if ($InstanceName -eq "MSSQLSERVER") { "MSSQLSERVER" } else { "MSSQL`$$InstanceName" }

    $svc = Get-Service -Name $sqlServiceName -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Running') {
        Write-Log "SQL service '$sqlServiceName' is not running. Attempting to start..."
        try {
            Start-Service -Name $sqlServiceName -ErrorAction Stop
            $svc.WaitForStatus('Running','00:05:00')
            Write-Log "SQL service '$sqlServiceName' started."
        }
        catch {
            Write-Log "Failed to start SQL service '$sqlServiceName': $_" "WARN"
        }
    }

    Start-Sleep -Seconds 10

    $finalVersion = Get-SqlVersion -InstanceName $InstanceName
    if ($finalVersion) {
        Write-Log "Final SQL ProductVersion (pre-reboot check): $finalVersion"

        if ($initialVersion -and ($finalVersion -eq $initialVersion) -and (-not $rebootRequired)) {
            # Version didn't change and no reboot requested → patch likely did nothing
            Stop-OnError "SQL ProductVersion did not change and no reboot was requested. Patch may not have been applied."
        }
        else {
            Write-Log "Version check indicates patch may have been applied (or pending reboot)."
        }
    }
    else {
        Write-Log "Final SQL version could not be determined. SQL may be down or reboot pending." "WARN"
    }
    #endregion

    #region Handle reboot
    if ($rebootRequired) {
        if ($AutoReboot) {
            Write-Log "Reboot is required and AutoReboot is ON. Rebooting in 30 seconds..."
            shutdown.exe /r /t 30 /c "SQL Server 2017 CU patch – automated reboot"
            Write-Log "Exiting with code 0 after scheduling reboot."
            exit 0
        }
        else {
            Write-Log "Reboot is required. AutoReboot is OFF. Please reboot this server manually." "WARN"
            # Exit with 3010 so upstream tools can detect reboot-needed state
            exit 3010
        }
    }
    #endregion

    Write-Log "===== SQL Server 2017 Patch Installer Completed Successfully ====="
    exit 0
}
catch {
    Stop-OnError "Unexpected error in script: $_" 99
}
