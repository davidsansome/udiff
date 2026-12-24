<#
.SYNOPSIS
  Installs udiff for the current user (no administrator rights needed), or removes it with -Uninstall.
  The setup program built from installer.nsi runs this.
#>
# Runs in Windows PowerShell 5.1, which misreads UTF-8 without a BOM: keep this file ASCII.
param(
    [string]$Destination = "$env:LOCALAPPDATA\Programs\udiff",
    [string]$HomeDirectory = $env:USERPROFILE,   # Where agent skills go
    [string]$RegistryRoot = $(if ($env:UDIFF_SETUP_REGISTRY) { $env:UDIFF_SETUP_REGISTRY } else { 'HKCU:' }), # Overridden when testing
    [string]$StartMenu = "$env:APPDATA\Microsoft\Windows\Start Menu\Programs",
    [switch]$Uninstall
)
$ErrorActionPreference = 'Stop'
$mu = [char]0x3BC, [char]0xB5   # Greek letter mu, and the micro sign many keyboards type
$skills = "$HomeDirectory\.claude\skills\udiff", "$HomeDirectory\.gemini\config\skills\udiff"
$shortcut = "$StartMenu\$($mu[0])diff.lnk"
$classes = "$RegistryRoot\Software\Classes"
$uninstallKey = "$RegistryRoot\Software\Microsoft\Windows\CurrentVersion\Uninstall\udiff"

function Set-UserPath([bool]$Include) {
    # Edited raw so entries such as %USERPROFILE%\bin stay unexpanded.
    if (-not (Test-Path "$RegistryRoot\Environment")) { New-Item "$RegistryRoot\Environment" -Force | Out-Null }
    $key = Get-Item "$RegistryRoot\Environment"
    $old = [string]$key.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
    $kind = if ($key.GetValueNames() -contains 'Path') { $key.GetValueKind('Path') } else { 'ExpandString' }
    $entries = @($old -split ';' | Where-Object { $_ -and $_.TrimEnd('\') -ne $Destination.TrimEnd('\') })
    # Last, so the bundled DLLs never take priority over another program's.
    if ($Include) { $entries += $Destination }
    $new = $entries -join ';'
    if ($new -eq $old) { return }
    Set-ItemProperty "$RegistryRoot\Environment" Path $new -Type $kind
    # Setting any variable this way tells running programs to reload the environment.
    [Environment]::SetEnvironmentVariable('UDIFF_INSTALL_REFRESH', $null, 'User')
}

function Remove-Aside([string]$Path) {
    # A running program's files can't be deleted, but they can be renamed out of the way.
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $aside = "$Path.$([guid]::NewGuid().ToString('N')).udiff-old"
    Move-Item -LiteralPath $Path $aside
    Remove-Item -LiteralPath $aside -Force -ErrorAction SilentlyContinue
}

function Read-InstalledFiles {
    if (-not (Test-Path "$Destination\installed-files.txt")) { return }
    # A blank or ".." entry would point at something other than one of our files.
    Get-Content "$Destination\installed-files.txt" -Encoding UTF8 | Where-Object { $_.Trim() -and $_ -notmatch '\.\.' }
}

function Remove-Leftovers {
    Get-ChildItem $Destination -Recurse -File -Filter '*.udiff-old' -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

if ($Uninstall) {
    if (-not (Test-Path "$Destination\udiff.exe") -or -not (Test-Path "$Destination\installed-files.txt")) { throw "udiff is not installed in $Destination" }
    Set-UserPath $false
    foreach ($ext in '.diff', '.patch') { Remove-ItemProperty "$classes\$ext\OpenWithProgids" 'udiff.patch' -ErrorAction SilentlyContinue }
    foreach ($key in "$classes\udiff.patch", $uninstallKey) { if (Test-Path $key) { Remove-Item $key -Recurse } }
    foreach ($file in @($shortcut) + ($skills | ForEach-Object { "$_\SKILL.md" })) { Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue }
    foreach ($dir in $skills) { if ((Test-Path $dir) -and -not (Get-ChildItem $dir -Force)) { Remove-Item $dir } }
    # Only files this installer put there, in case the folder holds anything else.
    foreach ($name in Read-InstalledFiles) { Remove-Aside "$Destination\$name" }
    Remove-Item "$Destination\installed-files.txt"
    Remove-Leftovers
    Get-ChildItem $Destination -Recurse -Directory | Sort-Object { $_.FullName.Length } -Descending |
        Where-Object { -not (Get-ChildItem $_.FullName -Force) } | Remove-Item
    if (-not (Get-ChildItem $Destination -Force)) { Remove-Item $Destination -ErrorAction SilentlyContinue }
    Write-Host 'udiff has been removed. Saved reviews were kept.'
    return
}

$source = $PSScriptRoot
if (-not (Test-Path "$source\udiff-gui.exe")) { throw "Run the udiff setup program instead of this script." }
if ([IO.Path]::GetFullPath($source).TrimEnd('\') -eq [IO.Path]::GetFullPath($Destination).TrimEnd('\')) {
    throw 'This copy of udiff is already installed. To update, run a newer setup program.'
}
Write-Host "Installing udiff to $Destination..."
New-Item -ItemType Directory -Force $Destination | Out-Null
Remove-Leftovers
$previous = Read-InstalledFiles
$installed = foreach ($file in Get-ChildItem $source -Recurse -File) {
    $name = $file.FullName.Substring($source.Length + 1)
    $target = "$Destination\$name"
    New-Item -ItemType Directory -Force (Split-Path $target) | Out-Null
    # Copy fully first, so each file is only missing for the instant between two renames.
    Copy-Item -LiteralPath $file.FullName "$target.new"
    Unblock-File -LiteralPath "$target.new"
    Remove-Aside $target
    Move-Item -LiteralPath "$target.new" $target
    $name
}
$aliases = foreach ($m in $mu) {
    [IO.File]::WriteAllText("$Destination\${m}diff.cmd", "@`"%~dp0udiff.exe`" %*`r`n")
    "${m}diff.cmd"
}
$installed = @($installed) + $aliases
$previous | Where-Object { $_ -and $installed -notcontains $_ } | ForEach-Object { Remove-Aside "$Destination\$_" }
$installed | Set-Content "$Destination\installed-files.txt" -Encoding UTF8

foreach ($dir in $skills) {
    New-Item -ItemType Directory -Force $dir | Out-Null
    Copy-Item "$source\SKILL.md" "$dir\SKILL.md"
}
Set-UserPath $true

# The shortcut API can't save a name containing mu, so rename it afterwards.
New-Item -ItemType Directory -Force $StartMenu | Out-Null
$link = (New-Object -ComObject WScript.Shell).CreateShortcut("$StartMenu\udiff-setup.lnk")
$link.TargetPath = "$Destination\udiff-gui.exe"
$link.WorkingDirectory = $HomeDirectory
$link.Save()
Move-Item -LiteralPath "$StartMenu\udiff-setup.lnk" $shortcut -Force

# Offer udiff under "Open with" for patches without taking over the default.
New-Item "$classes\udiff.patch\shell\open\command" -Force | Out-Null
Set-ItemProperty "$classes\udiff.patch" '(default)' 'Patch file'
Set-ItemProperty "$classes\udiff.patch\shell\open\command" '(default)' "`"$Destination\udiff-gui.exe`" `"%1`""
foreach ($ext in '.diff', '.patch') {
    if (-not (Test-Path "$classes\$ext\OpenWithProgids")) { New-Item "$classes\$ext\OpenWithProgids" -Force | Out-Null }
    Set-ItemProperty "$classes\$ext\OpenWithProgids" 'udiff.patch' ''
}

New-Item $uninstallKey -Force | Out-Null
$details = @{
    DisplayName = "$($mu[0])diff"; DisplayVersion = "$(Get-Content "$source\VERSION")"; Publisher = 'udiff'
    DisplayIcon = "$Destination\udiff-gui.exe"; InstallLocation = $Destination
    UninstallString = "`"$Destination\uninstall.exe`""; QuietUninstallString = "`"$Destination\uninstall.exe`" /S"
}
foreach ($name in $details.Keys) { Set-ItemProperty $uninstallKey $name $details[$name] }
Set-ItemProperty $uninstallKey EstimatedSize ([int]((Get-ChildItem $source -Recurse -File | Measure-Object Length -Sum).Sum / 1KB)) -Type DWord
Set-ItemProperty $uninstallKey NoModify 1 -Type DWord
Set-ItemProperty $uninstallKey NoRepair 1 -Type DWord

Write-Host 'Installed. Open a new terminal and run: udiff'
