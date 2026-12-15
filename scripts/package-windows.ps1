# SPDX-License-Identifier: GPL-3.0-or-later
# Packages the Windows spike into TrigIT-Windows/: the .exe plus the Swift
# runtime DLLs it loads, so it runs on a PC without a Swift toolchain, and its
# guide. Run after `swift build -c release --product TrigITWindows`. CI and the
# release workflow both use it.

$ErrorActionPreference = "Stop"
$out = "TrigIT-Windows"
$dashboard = "ffgl-plugin\build\windows-dashboard"
cmake -S ffgl-plugin -B $dashboard -A x64
if ($LASTEXITCODE -ne 0) { throw "Dashboard configuration failed" }
cmake --build $dashboard --config Release --target TrigITDashboard --parallel 3
if ($LASTEXITCODE -ne 0) { throw "Dashboard build failed" }
New-Item -ItemType Directory $out | Out-Null
cmake --install $dashboard --config Release --prefix "$PWD\$out"
if ($LASTEXITCODE -ne 0) { throw "Dashboard packaging failed" }
$bin = swift build -c release --show-bin-path
Copy-Item "$bin\TrigITWindows.exe" $out
$runtime = Split-Path (where.exe swiftCore.dll | Select-Object -First 1)
Write-Output "Swift runtime: $runtime"
Copy-Item "$runtime\*.dll" $out
Copy-Item docs\windows-spike.md, docs\windows-spike-example.trigit, LICENSE, NOTICE $out
Copy-Item scripts\Rehearse.cmd, scripts\Dashboard.cmd $out
Copy-Item scripts\smoke-windows.ps1 "$out\Test-Preview.ps1"
Get-ChildItem $out | Format-Table Name, Length
