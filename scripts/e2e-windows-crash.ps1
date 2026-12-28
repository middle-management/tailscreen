# Says why the app died in a call on Windows, for `e2e-calls.sh`.
#   setup <folder>   have Windows keep a crash's memory there. Changes the
#                    machine's settings, so only for a throwaway one.
#   watch <file>     note each app's exit code, until killed
#   report <folder>  print what Windows recorded, and every thread's stack
# The memory itself is never uploaded: it can hold the job's token.
param([string]$What, [string]$Path)
$name = 'tailscreen'

switch ($What) {
    'setup' {
        $reports = 'HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting'
        $key = "$reports\LocalDumps\$name.exe"
        New-Item -Force $key | Out-Null
        New-ItemProperty -Force $reports Disabled -Value 0 -PropertyType DWord | Out-Null
        New-ItemProperty -Force $reports DontShowUI -Value 1 -PropertyType DWord | Out-Null
        New-ItemProperty -Force $key DumpFolder -Value $Path -PropertyType ExpandString | Out-Null
        New-ItemProperty -Force $key DumpType -Value 2 -PropertyType DWord | Out-Null
    }
    'watch' {
        $seen = @{}
        while ($true) {
            foreach ($app in Get-Process $name -ErrorAction SilentlyContinue) {
                # Opening the handle now is what makes the exit code readable later.
                if (-not $seen.ContainsKey($app.Id)) { $null = $app.Handle; $seen[$app.Id] = $app }
            }
            foreach ($id in @($seen.Keys)) {
                if ($seen[$id] -and $seen[$id].HasExited) {
                    $code = '{0:X8}' -f $seen[$id].ExitCode
                    Add-Content $Path "$(Get-Date -Format o) process $id exited with 0x$code"
                    $seen[$id] = $null
                }
            }
            Start-Sleep -Milliseconds 200
        }
    }
    'report' {
        # The report is written after the app is gone.
        for ($i = 0; $i -lt 20 -and (Get-Process WerFault -ErrorAction SilentlyContinue); $i++) {
            Start-Sleep 1
        }
        Get-WinEvent -ErrorAction SilentlyContinue -FilterHashtable @{
            LogName = 'Application'; StartTime = (Get-Date).AddMinutes(-3)
            ProviderName = 'Application Error', 'Windows Error Reporting'
        } | ForEach-Object { "--- $($_.TimeCreated.ToString('o')) $($_.ProviderName)"; $_.Message }
        $dump = Get-ChildItem $Path -Filter "$name*.dmp" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime | Select-Object -Last 1
        if (-not $dump) { "no crash dump in $Path"; return }
        $cdb = "${env:ProgramFiles(x86)}\Windows Kits\10\Debuggers\x64\cdb.exe"
        if (Test-Path $cdb) {
            "--- cdb $($dump.Name)"
            & $cdb -z $dump.FullName -y (Split-Path $env:TAILSCREEN_BIN) -c '!analyze -v; .ecxr; kn 60; ~*kn 40; q'
        } else { "no cdb at $cdb" }
        if (Get-Command lldb -ErrorAction SilentlyContinue) {
            "--- lldb $($dump.Name)"
            & lldb -b -c $dump.FullName -o 'bt' -o 'bt all' $env:TAILSCREEN_BIN 2>&1
        } else { 'no lldb' }
        Remove-Item $dump.FullName
    }
}
