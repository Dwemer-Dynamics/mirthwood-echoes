[CmdletBinding()]
param(
  [string]$Package,
  [string]$Distro = 'ReignServer',
  [string]$GameDir,
  # Install the server and companion without Mirthwood. Reinstall later with the game to attach it.
  [switch]$NoGame,
  [string]$SaveDir = "$env:USERPROFILE\AppData\LocalLow\Bad Ridge Games\Mirthwood\SaveData"
)
$ErrorActionPreference='Stop'
if(!$Package){
  $Package=if(Test-Path -LiteralPath (Join-Path $PSScriptRoot 'app\bundle\manifest.json')){$PSScriptRoot}else{Join-Path (Split-Path $PSScriptRoot) '.work\Mirthwood-Echoes-Server'}
}
if($NoGame -and $GameDir){throw 'Choose either -GameDir or -NoGame.'}
if($GameDir -and !(Test-Path -LiteralPath (Join-Path $GameDir 'Mirthwood.exe') -PathType Leaf)){throw "Mirthwood.exe was not found in $GameDir."}
if(!$GameDir -and !$NoGame){
  # Optional discovery: exactly one Steam installation attaches the game. None or several install without it.
  $steam=(Get-ItemProperty -Path 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
  $libraries=@()
  if($steam){
    $libraries=@($steam)
    $vdfPath=Join-Path $steam 'steamapps\libraryfolders.vdf'
    if(Test-Path -LiteralPath $vdfPath -PathType Leaf){
      $libraries+=@([regex]::Matches((Get-Content -LiteralPath $vdfPath -Raw),'"path"\s+"([^"]+)"')|ForEach-Object{ $_.Groups[1].Value.Replace('\\','\') })
    }
  }
  $found=@($libraries | ForEach-Object { [IO.Path]::GetFullPath((Join-Path $_ 'steamapps\common\Mirthwood')) } | Where-Object { Test-Path -LiteralPath (Join-Path $_ 'Mirthwood.exe') -PathType Leaf } | Sort-Object -Unique)
  if($found.Count -eq 1){$GameDir=$found[0]}
  elseif($found.Count -gt 1){Write-Warning ('Several Mirthwood installations were found, so none was chosen. Supply -GameDir to attach one: '+($found -join '; '))}
  else{Write-Output 'Mirthwood is not installed. Installing the Echoes server without the game.'}
}
function Mounted([string]$value){
  $full=[IO.Path]::GetFullPath($value)
  if($full -notmatch '^([a-zA-Z]):\\'){throw "A local drive is required for $full"}
  '/mnt/'+$Matches[1].ToLowerInvariant()+'/'+$full.Substring(3).Replace('\','/')
}
$manifestPath=Join-Path $Package 'app\bundle\manifest.json'
if(!(Test-Path -LiteralPath $manifestPath)){throw 'Build or extract the Mirthwood: Echoes server package first.'}
$manifest=Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
if($manifest.id -ne 'mirthwood-echoes' -or $manifest.name -cne 'Mirthwood: Echoes'){throw 'This package does not identify itself as Mirthwood: Echoes.'}
# Packages before release channels carry neither field and are Main releases of their numeric version.
# A field that is present must be a string, as in the validator and the DwemerDistro launcher; JSON null or an array is invalid.
$fields=@($manifest.PSObject.Properties.Name)
# Assign directly: an if-expression would unroll a one-element array into a string.
$channel='main'; if($fields -ccontains 'channel'){$channel=$manifest.channel}
$release=$manifest.version; if($fields -ccontains 'release'){$release=$manifest.release}
if($manifest.version -isnot [string] -or $channel -isnot [string] -or $release -isnot [string] -or
   $manifest.version -cnotmatch '^[0-9]+\.[0-9]+\.[0-9]+\z' -or
   -not (($channel -ceq 'main' -and $release -ceq $manifest.version) -or
         ($channel -ceq 'beta' -and $release -cmatch ('^'+[regex]::Escape($manifest.version)+'-beta\.[1-9][0-9]*\z')))){
  throw 'The package release channel or version is invalid.'
}
$displayName=$manifest.name
$launcherRoot=Join-Path $env:LOCALAPPDATA 'MirthwoodEchoes\Play'
$legacyRoot=Join-Path $env:LOCALAPPDATA 'MirthwoodAI\Play'
$desktop=[Environment]::GetFolderPath('DesktopDirectory')
$programs=[Environment]::GetFolderPath('Programs')
$startMenuLink=Join-Path $programs 'Mirthwood Echoes.lnk'
$explorer=Join-Path $env:WINDIR 'explorer.exe'
# Leave synced desktops alone. The Start menu is local, and can also be the target of a Public Desktop shortcut.
$oneDriveAccounts=Get-ChildItem -LiteralPath 'HKCU:\Software\Microsoft\OneDrive\Accounts' -ErrorAction SilentlyContinue |
  ForEach-Object {$_.GetValue('UserFolder')}
$syncedDesktop=@($env:OneDrive,$env:OneDriveConsumer,$env:OneDriveCommercial)+@($oneDriveAccounts) | Where-Object {
  $_ -and ($desktop -eq $_.TrimEnd('\') -or $desktop.StartsWith($_.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase))
} | Select-Object -First 1
# A browser-capable distro gets an Internet Shortcut to the loopback page. A systemd distro keeps the companion shortcut.
# The installed helper's capabilities report decides; the companion files are deployed in both cases.
$webAddress='http://127.0.0.1:17841/'
$webLink=Join-Path $desktop 'Mirthwood Echoes.url'
$companionLink=Join-Path $desktop 'Mirthwood Echoes.lnk'
$previousLink=Join-Path $desktop 'Play Mirthwood - Echoes.lnk'
$legacyLink=Join-Path $desktop 'Play Mirthwood AI.lnk'
$shell=New-Object -ComObject WScript.Shell
# True when a file is $name in $root or in one of its generation folders.
function Test-Generated([string]$file,[string]$root,[string]$name){
  if(!$file -or [IO.Path]::GetFileName($file) -ne $name){return $false}
  try{$dir=[IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($file))}catch{return $false}
  return $dir -eq $root -or ([IO.Path]::GetDirectoryName($dir) -eq $root -and [IO.Path]::GetFileName($dir) -match '^[0-9A-F]{24}$')
}
function Test-PlayLink([string]$path,[string]$root,[string]$exe){
  if(!(Test-Path -LiteralPath $path -PathType Leaf)){return $false}
  Test-Generated $shell.CreateShortcut($path).TargetPath $root $exe
}
function Test-CompanionLink([string]$path){
  (Test-PlayLink $path $launcherRoot 'Mirthwood.Echoes.Play.exe') -or (Test-PlayLink $path $legacyRoot 'Mirthwood.Play.exe')
}
# An Echoes Internet Shortcut opens the page and takes its icon from an Echoes launcher generation.
function Test-WebLink([string]$path){
  if(!(Test-Path -LiteralPath $path -PathType Leaf)){return $false}
  $lines=@(Get-Content -LiteralPath $path)
  $icons=@($lines | Where-Object { $_ -clike 'IconFile=*' })
  ($lines -ccontains "URL=$webAddress") -and $icons.Count -eq 1 -and (Test-Generated $icons[0].Substring(9) $launcherRoot 'mirthwood-echoes.ico')
}
$sourceRoot=(Get-Item -LiteralPath (Join-Path $Package 'launcher')).FullName
$iconName='mirthwood-echoes.ico'
$sourceIcon=Join-Path $sourceRoot $iconName
if(!(Test-Path -LiteralPath $sourceIcon -PathType Leaf)){throw 'The Echoes package is missing its desktop shortcut icon.'}
$iconHash=(Get-FileHash -LiteralPath $sourceIcon).Hash
$linuxPackage=Mounted $Package
# Windows PowerShell drops an empty native argument, so an absent game is an explicit token.
$linuxGame=if($GameDir){Mounted $GameDir}else{'--no-game'}
wsl.exe -d $Distro -u root --exec /bin/sh "$linuxPackage/install-service.sh" $linuxPackage $linuxGame (Mounted $SaveDir)
if($LASTEXITCODE){throw 'The server update failed.'}
# Ask the installed helper which runtime this distro supports. Nothing on the desktop changes until the report is valid.
$capabilityText=@(wsl.exe -d $Distro -u root --exec /usr/bin/python3 -I -B /opt/mirthwood-echoes/current/echoes-runtime.py capabilities) -join "`n"
$capabilityCode=$LASTEXITCODE
$capabilities=$null
if(!$capabilityCode){try{$capabilities=$capabilityText | ConvertFrom-Json}catch{$capabilities=$null}}
if(!$capabilities -or $capabilities.application -cne 'mirthwood-echoes' -or ($capabilities.contract -isnot [int] -and $capabilities.contract -isnot [long]) -or $capabilities.contract -ne 1 -or
   $capabilities.web -isnot [bool] -or $capabilities.systemd -isnot [bool]){
  throw "The server was installed, but its runtime capabilities report could not be read (exit $capabilityCode). The desktop shortcut was left unchanged. Run Update-Server.ps1 again."
}
$browser=$capabilities.web -and !$capabilities.systemd
if($browser){$link=$webLink;$otherLink=$companionLink}else{$link=$companionLink;$otherLink=$webLink}
$sourceFiles=@(Get-ChildItem -LiteralPath $sourceRoot -File -Recurse | Where-Object Extension -notin @('.pdb','.xml') | Sort-Object FullName)
$fileHashes=($sourceFiles | ForEach-Object { $_.FullName.Substring($sourceRoot.Length+1)+':'+(Get-FileHash -LiteralPath $_.FullName).Hash }) -join '|'
$sha=[Security.Cryptography.SHA256]::Create()
try{$generation=([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Distro+$fileHashes)))).Replace('-','').Substring(0,24)}finally{$sha.Dispose()}
$launch=Join-Path $launcherRoot $generation
[IO.Directory]::CreateDirectory($launch) | Out-Null
foreach($f in $sourceFiles){
  $out=Join-Path $launch $f.FullName.Substring($sourceRoot.Length+1)
  [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($out))|Out-Null
  if(!(Test-Path -LiteralPath $out) -or (Get-FileHash -LiteralPath $f.FullName).Hash -ne (Get-FileHash -LiteralPath $out).Hash){
    $staged=$out+'.new'
    [IO.File]::Copy($f.FullName,$staged,$true)
    if(Test-Path -LiteralPath $out){[IO.File]::Replace($staged,$out,$null)}else{[IO.File]::Move($staged,$out)}
  }
}
[IO.File]::WriteAllText((Join-Path $launch 'distro.txt'),$Distro)
$icon=Join-Path $launch $iconName
if((Get-FileHash -LiteralPath $icon).Hash -ne $iconHash){throw 'Could not verify the installed Echoes shortcut icon.'}
$exe=Join-Path $launch 'Mirthwood.Echoes.Play.exe'
$iconLocation="$icon,0"
# Public Desktop links can use this icon without depending on a generation that the updater may retire.
$menuIcon=Join-Path $launcherRoot $iconName
if(!(Test-Path -LiteralPath $menuIcon) -or (Get-FileHash -LiteralPath $menuIcon).Hash -ne $iconHash){
  [IO.File]::Copy($icon,$menuIcon,$true)
}
$menuIconLocation="$menuIcon,0"
$menuTarget=if($browser){$explorer}else{$exe}
$menuArgs=if($browser){$webAddress}else{''}
if(Test-Path -LiteralPath $startMenuLink){
  $prior=$shell.CreateShortcut($startMenuLink)
  $ownedBrowser=$prior.TargetPath -ieq $explorer -and $prior.Arguments -ceq $webAddress -and
    (Test-Generated ($prior.IconLocation -replace ',0$','') $launcherRoot $iconName)
  if(!(Test-CompanionLink $startMenuLink) -and !$ownedBrowser){
    throw "The server was installed, but a different shortcut already uses $startMenuLink."
  }
}
$menuShortcut=$shell.CreateShortcut($startMenuLink)
$menuShortcut.TargetPath=$menuTarget
$menuShortcut.Arguments=$menuArgs
$menuShortcut.WorkingDirectory=$launch
$menuShortcut.IconLocation=$menuIconLocation
$menuShortcut.Description="Open $displayName."
$menuShortcut.Save()
$savedMenu=$shell.CreateShortcut($startMenuLink)
if(!(Test-Path -LiteralPath $startMenuLink -PathType Leaf) -or $savedMenu.TargetPath -ine $menuTarget -or
   $savedMenu.Arguments -cne $menuArgs -or $savedMenu.IconLocation -ine $menuIconLocation){
  throw 'Could not verify the Echoes Start menu shortcut.'
}

if(!$syncedDesktop){
if((Test-Path -LiteralPath $link) -and !$(if($browser){Test-WebLink $link}else{Test-CompanionLink $link})){
  throw "The server was installed, but a different shortcut already uses $link. Move it and run Update-Server.ps1 again."
}
function Test-SavedShortcut{
  if($browser){return (Test-WebLink $link) -and [IO.File]::ReadAllText($link) -ceq $webShortcut}
  $saved=$shell.CreateShortcut($link)
  $saved.TargetPath -eq $exe -and $saved.IconLocation -eq $iconLocation -and (Test-Path -LiteralPath $exe)
}
if($browser){
  # An Internet Shortcut is an INI file; UTF-16 keeps any profile path in the icon location intact.
  $webShortcut="[InternetShortcut]`r`nURL=$webAddress`r`nIconFile=$icon`r`nIconIndex=0`r`n"
  [IO.File]::WriteAllText($link,$webShortcut,[Text.Encoding]::Unicode)
}else{
  $shortcut=$shell.CreateShortcut($link)
  $shortcut.TargetPath=$exe
  $shortcut.WorkingDirectory=$launch
  $shortcut.IconLocation=$iconLocation
  $shortcut.Arguments=''
  $shortcut.Description="Open $displayName."
  $shortcut.Save()
}
if(!(Test-SavedShortcut)){throw 'Could not verify the Echoes desktop shortcut.'}
# Explorer supports a literal display label in the folder's LocalizedFileNames table.
# The profile API updates only this shortcut's entry and preserves other desktop customizations.
if(!('EchoesDesktopLabel' -as [type])){
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class EchoesDesktopLabel {
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
  public static extern bool WritePrivateProfileString(string section,string key,string value,string path);
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
  public static extern uint GetPrivateProfileString(string section,string key,string fallback,StringBuilder value,uint size,string path);
  [DllImport("shell32.dll", CharSet=CharSet.Unicode)]
  public static extern void SHChangeNotify(int change,uint flags,string first,IntPtr second);
}
'@
}
$ini=Join-Path $desktop 'desktop.ini'
if(!(Test-Path -LiteralPath $ini)){[IO.File]::WriteAllText($ini,'',[Text.Encoding]::Unicode)}
$attrs=[IO.File]::GetAttributes($ini)
try {
  if($attrs.HasFlag([IO.FileAttributes]::ReadOnly)){[IO.File]::SetAttributes($ini,$attrs -bxor [IO.FileAttributes]::ReadOnly)}
  if(![EchoesDesktopLabel]::WritePrivateProfileString('LocalizedFileNames',[IO.Path]::GetFileName($link),$displayName,$ini)){throw 'Could not set the shortcut display name.'}
}finally{[IO.File]::SetAttributes($ini,$attrs -bor [IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System)}
$desktopInfo=Get-Item -LiteralPath $desktop -Force
$desktopInfo.Attributes=$desktopInfo.Attributes -bor [IO.FileAttributes]::ReadOnly
[EchoesDesktopLabel]::SHChangeNotify(0x2000,5,$link,[IntPtr]::Zero)
[EchoesDesktopLabel]::SHChangeNotify(0x1000,5,$desktop,[IntPtr]::Zero)
# Completion depends on the saved label and shortcut, not on Explorer refreshing its cache.
$savedLabel=New-Object Text.StringBuilder 512
[void][EchoesDesktopLabel]::GetPrivateProfileString('LocalizedFileNames',[IO.Path]::GetFileName($link),'',$savedLabel,512,$ini)
if($savedLabel.ToString() -cne $displayName){throw 'Could not verify the saved shortcut display name.'}
if(!(Get-Item -LiteralPath $desktop -Force).Attributes.HasFlag([IO.FileAttributes]::ReadOnly)){throw 'Could not mark the desktop folder for its display names.'}
if(!(Test-SavedShortcut) -or (Get-FileHash -LiteralPath $icon).Hash -ne $iconHash){throw 'Could not verify the Echoes desktop shortcut.'}
try{$item=(New-Object -ComObject Shell.Application).Namespace($desktop).ParseName([IO.Path]::GetFileName($link))}catch{$item=$null}
if(!$item -or $item.Name -cne $displayName){Write-Host "The desktop label is saved; Explorer will show $displayName after it refreshes."}
if(Test-PlayLink $previousLink $launcherRoot 'Mirthwood.Echoes.Play.exe'){Remove-Item -LiteralPath $previousLink}
# Retire the other Echoes shortcut this updater created, with its label; leave any other file alone.
if($(if($browser){Test-CompanionLink $otherLink}else{Test-WebLink $otherLink})){
  Remove-Item -LiteralPath $otherLink
  [void][EchoesDesktopLabel]::WritePrivateProfileString('LocalizedFileNames',[IO.Path]::GetFileName($otherLink),$null,$ini)
  [EchoesDesktopLabel]::SHChangeNotify(0x1000,5,$desktop,[IntPtr]::Zero)
}
if(Test-PlayLink $legacyLink $legacyRoot 'Mirthwood.Play.exe'){Remove-Item -LiteralPath $legacyLink}
} else {
  Write-Output 'The Echoes shortcut is in the Start menu because the personal Desktop is synced with OneDrive.'
  if((Test-CompanionLink $companionLink) -or (Test-WebLink $webLink) -or
     (Test-PlayLink $previousLink $launcherRoot 'Mirthwood.Echoes.Play.exe') -or
     (Test-PlayLink $legacyLink $legacyRoot 'Mirthwood.Play.exe')){
    Write-Warning 'An older Echoes shortcut is still on the synced Desktop. Use Mirthwood Echoes in the Start menu.'
  }
}
# Old launchers are generated files. Verify the foundation installer's fingerprints
# before retiring them, and leave any independently added files or running copy alone.
if((Test-Path -LiteralPath $legacyRoot -PathType Container) -and !(Get-Process -Name Mirthwood.Play -ErrorAction SilentlyContinue)){
  $legacyRootInfo=Get-Item -LiteralPath $legacyRoot
  if(!$legacyRootInfo.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)){
    $oldDirs=@($legacyRootInfo)+@(Get-ChildItem -LiteralPath $legacyRoot -Directory | Where-Object Name -match '^[0-9A-F]{24}$')
    foreach($dir in $oldDirs){
      if($dir.Attributes.HasFlag([IO.FileAttributes]::ReparsePoint)){continue}
      $settingsFile=Join-Path $dir.FullName 'distro.txt'
      $oldFiles=@(Get-ChildItem -LiteralPath $dir.FullName -File | Where-Object Name -in @('Mirthwood.Play.deps.json','Mirthwood.Play.dll','Mirthwood.Play.exe','Mirthwood.Play.runtimeconfig.json') | Sort-Object Name)
      if($oldFiles.Count -ne 4 -or !(Test-Path -LiteralPath $settingsFile -PathType Leaf)){continue}
      $hashes=($oldFiles | ForEach-Object { (Get-FileHash -LiteralPath $_.FullName).Hash }) -join ''
      $digestInput=if($dir.FullName -eq $legacyRoot){$hashes}else{[IO.File]::ReadAllText($settingsFile).Trim()+$hashes}
      $hasher=[Security.Cryptography.SHA256]::Create()
      try{$digest=([BitConverter]::ToString($hasher.ComputeHash([Text.Encoding]::UTF8.GetBytes($digestInput)))).Replace('-','')}finally{$hasher.Dispose()}
      $managed=if($dir.FullName -eq $legacyRoot){$digest -eq '11D404F3B0DA4165A1719C1AB9CAAA68C0B0A662EBEDD2F2ED64C89A33B99F1F'}else{$dir.Name -eq $digest.Substring(0,24)}
      if(!$managed){continue}
      foreach($file in $oldFiles){Remove-Item -LiteralPath $file.FullName}
      Remove-Item -LiteralPath $settingsFile
      if($dir.FullName -ne $legacyRoot -and !(Get-ChildItem -LiteralPath $dir.FullName -Force)){[IO.Directory]::Delete($dir.FullName,$false)}
    }
    if(!(Get-ChildItem -LiteralPath $legacyRoot -Force)){
      [IO.Directory]::Delete($legacyRoot,$false)
      $oldApp=[IO.Path]::GetDirectoryName($legacyRoot)
      if(!(Get-ChildItem -LiteralPath $oldApp -Force)){[IO.Directory]::Delete($oldApp,$false)}
    }
  }
}
# Remove only an old installer-created generation with no running launcher.
$running=@(Get-Process -Name Mirthwood.Echoes.Play -ErrorAction SilentlyContinue | ForEach-Object { $_.Path })
$generations=@(Get-ChildItem -LiteralPath $launcherRoot -Directory | Where-Object { $_.Name -cmatch '^[0-9A-F]{24}$' -and $_.FullName -ne $launch } | Sort-Object LastWriteTimeUtc -Descending)
foreach($old in @($generations | Select-Object -Skip 1)){
  $resolved=[IO.Path]::GetFullPath($old.FullName)
  if($old.Attributes -band [IO.FileAttributes]::ReparsePoint){continue}
  if([IO.Path]::GetDirectoryName($resolved) -ne [IO.Path]::GetFullPath($launcherRoot)){throw 'Unexpected launcher generation path.'}
  if($running -contains (Join-Path $resolved 'Mirthwood.Echoes.Play.exe')){continue}
  Remove-Item -LiteralPath $resolved -Recurse -Force
}
Write-Output "Start menu shortcut: Mirthwood Echoes"
if(!$syncedDesktop){Write-Output "Desktop shortcut: $displayName"}
