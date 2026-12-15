# SPDX-License-Identifier: GPL-3.0-or-later
# Run with pwsh after package-windows.ps1. Exercise the packaged app, HTTP
# status and actual OSC bytes using only loopback, with no Swift on the PATH.
param([string]$Package)

$ErrorActionPreference = "Stop"
$loopback = [Net.IPAddress]::Loopback
if (!$Package) {
    $Package = if (Test-Path "$PSScriptRoot/TrigITWindows.exe") { $PSScriptRoot } else { "TrigIT-Windows" }
}

function Test-Dashboard {
    $start = [Diagnostics.ProcessStartInfo]::new((Resolve-Path "./TrigITDashboard.exe").Path)
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    foreach ($arg in @("--port", "0", "--artnet-port", "0", "--stdin-control", "--no-browser",
                       "--rehearsal", "--set", (Resolve-Path "./windows-spike-example.trigit").Path)) {
        $start.ArgumentList.Add($arg)
    }
    $hostProcess = [Diagnostics.Process]::Start($start)
    try {
        $line = $hostProcess.StandardOutput.ReadLineAsync()
        if (!$line.Wait(15000) -or $line.Result -notmatch '^READY (http://127\.0\.0\.1:\d+/)$') {
            throw "Dashboard did not start"
        }
        $base = $Matches[1]
        $headers = @{ "X-TrigIT" = "1" }
        $live = Invoke-RestMethod "$($base)api/status" -Headers $headers -NoProxy -TimeoutSec 3
        $access = Invoke-RestMethod "$($base)api/access" -Headers $headers -NoProxy -TimeoutSec 3
        if ($live.armed -or !$live.options.rehearsal -or $live.source -ne "file" -or $access.enabled) {
            throw "Unexpected initial dashboard state"
        }
        $hostProcess.StandardInput.Close()
        if (!$hostProcess.WaitForExit(5000) -or $hostProcess.ExitCode -ne 0) { throw "Dashboard did not stop" }
        Write-Output "Passed dashboard startup, local-only access, rehearsal and clean shutdown."
    } finally {
        if (!$hostProcess.HasExited) { $hostProcess.Kill(); $hostProcess.WaitForExit() }
        $hostProcess.Dispose()
    }
}

function Test-Preview([bool]$DryRun) {
    $id = [Guid]::NewGuid().ToString("N")
    $fixture = "smoke-$id.trigit"
    $report = "smoke-$id.txt"
    $osc = [Net.Sockets.UdpClient]::new([Net.IPEndPoint]::new($loopback, 0))
    $udp = [Net.Sockets.UdpClient]::new()
    $app = $null
    try {
        # Isolate the test from show ports and any edits to the example's Destination.
        $example = Get-Content -Raw windows-spike-example.trigit | ConvertFrom-Json
        if ($example.set.destinations.Count -ne 1) { throw "Expected one example Destination" }
        $example.set.destinations[0].host = '127.0.0.1'
        $example.set.destinations[0].port = $osc.Client.LocalEndPoint.Port
        $example | ConvertTo-Json -Depth 20 | Set-Content -Encoding utf8 $fixture

        $probe = [Net.Sockets.UdpClient]::new([Net.IPEndPoint]::new($loopback, 0))
        $artPort = $probe.Client.LocalEndPoint.Port
        $probe.Dispose()
        $listener = [Net.Sockets.TcpListener]::new($loopback, 0)
        $listener.Start()
        $uiPort = $listener.LocalEndpoint.Port
        $listener.Stop()
        $url = "http://127.0.0.1:$uiPort"
        $arguments = @($fixture, '--duration', '7', '--report', $report, '--no-browser',
                       '--ui-port', $uiPort, '--artnet-port', $artPort)
        if ($DryRun) { $arguments += '--dry-run' }
        $app = Start-Process ./TrigITWindows.exe -PassThru -NoNewWindow -ArgumentList $arguments

        $clock = [Diagnostics.Stopwatch]::StartNew()
        do {
            if ($app.HasExited) { throw "Preview exited during startup ($($app.ExitCode))" }
            try {
                $status = Invoke-RestMethod "$url/status" -NoProxy -TimeoutSec 2
                break
            } catch {
                if ($clock.Elapsed.TotalSeconds -gt 30) { throw }
                Start-Sleep -Milliseconds 100
            }
        } while ($true)
        if ($status.dryRun -ne $DryRun -or $status.fired -ne 0) { throw "Unexpected initial status" }
        $page = Invoke-WebRequest "$url/" -NoProxy -TimeoutSec 2
        if ($page.Content -notmatch 'fetch\("/status"') { throw "Missing UI page" }

        # Cross Song 1's start at 00:00:10:00 with 30 fps ArtTimeCode.
        $clock.Restart()
        for ($n = 0; $n -lt 60; $n++) {
            $f = 270 + $n
            $packet = [byte[]](0x41, 0x72, 0x74, 0x2D, 0x4E, 0x65, 0x74, 0, 0, 0x97, 0, 14, 0, 0,
                               ($f % 30), [math]::Floor($f / 30), 0, 0, 3)
            [void]$udp.Send($packet, $packet.Length, '127.0.0.1', $artPort)
            $remaining = ($n + 1) * 1000 / 30 - $clock.Elapsed.TotalMilliseconds
            if ($remaining -gt 0) { Start-Sleep -Milliseconds $remaining }
        }
        $status = Invoke-RestMethod "$url/status" -NoProxy -TimeoutSec 2
        if ($status.fired -ne 1 -or !$status.songs[0].current -or $status.recentFires[0].song -ne 'Song 1' -or
            $status.failedSends -ne 0 -or $status.skipped -ne 0 -or $status.doubleFires -ne 0 -or $status.missed -ne 0) {
            throw "Unexpected status $($status | ConvertTo-Json -Depth 5)"
        }
        $expected = if ($DryRun) { 0 } else { 1 }
        if ($status.sent -ne $expected -or $status.suppressed -ne (1 - $expected)) { throw "Incorrect OSC counts" }
        if (!$app.WaitForExit(30000) -or $app.ExitCode -ne 0) { throw "Preview failed to finish cleanly" }
        if (!$DryRun) {
            if (!$osc.Available) { throw "No OSC received" }
            $remote = [Net.IPEndPoint]::new([Net.IPAddress]::Any, 0)
            $bytes = $osc.Receive([ref]$remote)
            # /trigit/song, padded to four-byte boundaries, type tag ,i and big-endian Int32(1).
            $expectedBytes = [Text.Encoding]::ASCII.GetBytes('/trigit/song') + @(0,0,0,0,44,105,0,0,0,0,0,1)
            if (($bytes -join ',') -ne ($expectedBytes -join ',')) { throw "Unexpected OSC datagram" }
        }
        if ($osc.Available) { throw "Unexpected OSC output (dry run or duplicate send)" }
        $text = Get-Content -Raw $report
        Write-Output $text
        if ($text -notmatch 'Songs fired: 1 ' -or $text -notmatch "OSC sends: $expected sent, 0 failed" -or
            ($DryRun -and $text -notmatch 'Dry run: 1 OSC send suppressed')) { throw "Incorrect timing report" }
    } finally {
        if ($app -and !$app.HasExited) { $app.Kill(); $app.WaitForExit() }
        $udp.Dispose()
        $osc.Dispose()
        Remove-Item $fixture, $report -ErrorAction SilentlyContinue
    }
}

$oldPath = $env:Path
Push-Location $Package
try {
    if ($IsWindows) { $env:Path = "$env:SystemRoot\System32;$env:SystemRoot" }
    ./TrigITWindows.exe --help
    if ($LASTEXITCODE -ne 0) { throw "Preview could not start" }
    Test-Dashboard
    Test-Preview -DryRun $true
    Test-Preview -DryRun $false
    Write-Output "Passed both checks. Dry run sent nothing. Live playback sent exactly one correct OSC packet to this PC."
} finally {
    $env:Path = $oldPath
    Pop-Location
}
