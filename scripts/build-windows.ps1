<#
.SYNOPSIS
  Builds udiff for Windows into dist\udiff and the setup program dist\udiff-<version>-windows-x64-setup.exe.
.EXAMPLE
  .\scripts\build-windows.ps1 -Install
#>
param(
    [string]$QtDir = $env:UDIFF_QT_DIR,          # e.g. C:\Qt\6.11.1\mingw_64
    [ValidateSet('release', 'debug')][string]$Configuration = 'release',
    [switch]$Test,                               # Also run the Swift and GUI tests
    [switch]$Install                             # Install for the current user afterwards
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
Set-Location $root

function Invoke-Tool { $tool, $rest = $args; & $tool @rest; if ($LASTEXITCODE) { throw "$tool failed with exit code $LASTEXITCODE" } }

# --- Tools ---
if (-not (Get-Command swift -ErrorAction SilentlyContinue)) {
    # The Swift installer updates the user environment; pick it up without needing a new terminal.
    $env:Path += ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
    if (-not $env:SDKROOT) { $env:SDKROOT = [Environment]::GetEnvironmentVariable('SDKROOT', 'User') }
}
if (-not (Get-Command swift -ErrorAction SilentlyContinue)) { throw 'Swift not found. Install it with: winget install Swift.Toolchain' }

if (-not $QtDir) {
    $QtDir = Get-ChildItem 'C:\Qt\6.*\mingw_64' -Directory -ErrorAction SilentlyContinue |
        Sort-Object { [version]$_.Parent.Name } | Select-Object -Last 1 -ExpandProperty FullName
}
if (-not $QtDir -or -not (Test-Path "$QtDir\bin\windeployqt.exe")) { throw 'Qt 6.8+ (MinGW 64-bit) not found. Pass -QtDir or set UDIFF_QT_DIR.' }
$qtTools = Join-Path (Split-Path (Split-Path $QtDir)) 'Tools'
$mingw = Get-ChildItem "$qtTools\mingw*_64\bin" -Directory -ErrorAction SilentlyContinue | Select-Object -Last 1 -ExpandProperty FullName
$env:Path = (@("$QtDir\bin", $mingw, "$qtTools\Ninja", "$qtTools\CMake_64\bin") | Where-Object { $_ }) -join ';' | ForEach-Object { "$_;$env:Path" }

$makensis = (Get-Command makensis -ErrorAction SilentlyContinue).Source, "${env:ProgramFiles(x86)}\NSIS\makensis.exe" |
    Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
if (-not $makensis) { throw 'NSIS not found. Install it with: winget install NSIS.NSIS' }

# --- Build ---
Write-Host "Building Swift engine and CLI ($Configuration)..."
Invoke-Tool swift build -c $Configuration
$swiftBin = (swift build -c $Configuration --show-bin-path | Select-Object -Last 1).Trim()

Write-Host 'Building Qt window...'
$guiBuild = "$root\.build\windows-$Configuration"
Invoke-Tool cmake -S windows -B $guiBuild -G Ninja "-DCMAKE_BUILD_TYPE=Release" "-DCMAKE_CXX_COMPILER=g++" `
    "-DCMAKE_PREFIX_PATH=$($QtDir -replace '\\', '/')" "-DUDIFF_SWIFT_BIN=$($swiftBin -replace '\\', '/')"
Invoke-Tool cmake --build $guiBuild

if ($Test) {
    Invoke-Tool swift test --parallel
    $savedPath = $env:Path
    $env:Path = "$swiftBin;$env:Path"
    Invoke-Tool "$guiBuild\gui-test.exe"
    $env:Path = $savedPath
}

# --- Package ---
$out = "$root\dist\udiff"
if (Test-Path $out) { Remove-Item $out -Recurse -Force }
New-Item -ItemType Directory -Force $out | Out-Null
Copy-Item "$swiftBin\udiff.exe", "$swiftBin\UDiffBridge.dll", "$guiBuild\udiff-gui.exe" $out
Invoke-Tool windeployqt --release --no-translations --no-system-d3d-compiler --no-opengl-sw --no-system-dxc-compiler --skip-plugin-types 'tls,networkinformation,generic' "$out\udiff-gui.exe" | Out-Null

# Swift and Visual C++ runtime DLLs: only those actually needed, found by following imports.
$swiftExe = (Get-Command swift).Source
$readobj = Join-Path (Split-Path $swiftExe) 'llvm-readobj.exe'
$swiftRoot = $swiftExe -replace '\\Toolchains\\.*$', ''
$runtime = Get-ChildItem "$swiftRoot\Runtimes\*\usr\bin" -Directory | Sort-Object { [version]$_.Parent.Parent.Name } | Select-Object -Last 1 -ExpandProperty FullName
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vs = & $vswhere -latest -products * -property installationPath
$crt = Get-ChildItem "$vs\VC\Redist\MSVC\*\x64\Microsoft.VC*.CRT" -Directory | Select-Object -Last 1 -ExpandProperty FullName
if (-not $crt) { throw 'Visual C++ redistributable files not found in Visual Studio.' }
$queue = [Collections.Generic.Queue[string]]::new()
"$out\udiff.exe", "$out\UDiffBridge.dll" | ForEach-Object { $queue.Enqueue($_) }
while ($queue.Count) {
    foreach ($line in & $readobj --needed-libs $queue.Dequeue()) {
        $name = $line.Trim()
        if ($name -notlike '*.dll' -or (Test-Path "$out\$name")) { continue }
        $source = "$runtime\$name", "$crt\$name" | Where-Object { Test-Path $_ } | Select-Object -First 1
        if ($source) { Copy-Item $source $out; $queue.Enqueue("$out\$name") } # otherwise it's part of Windows
    }
}

Copy-Item 'windows\install.ps1', 'skills\udiff\SKILL.md' $out
$version = (Select-String 'current = "([^"]+)"' 'Sources\UDiffCore\Version.swift').Matches[0].Groups[1].Value
Set-Content "$out\VERSION" $version -Encoding ascii
$setup = "$root\dist\udiff-$version-windows-x64-setup.exe"
Invoke-Tool $makensis /V2 /WX "/DVERSION=$version" "/DNUMERIC_VERSION=$($version -replace '-.*').0" "/DSOURCE=$out" "/DOUTPUT=$setup" "$root\windows\installer.nsi"
Write-Host ("Built {0} ({1:N0} MB)" -f $setup, ((Get-Item $setup).Length / 1MB))

if ($Install) {
    if ((Start-Process $setup /S -Wait -PassThru).ExitCode) { throw "Installing failed. Run $setup to see why." }
    Write-Host 'Installed. Open a new terminal and run: udiff'
}
