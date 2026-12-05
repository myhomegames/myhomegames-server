#Requires -Version 5.1
# Encoding: UTF-8 with BOM (required for Windows PowerShell 5.1 string parsing).
# MyHomeGames Server - Windows system tray launcher (no console window).
# Started from the runtime folder (e.g. after MyHomeGames-*-win-x64.exe from the zip unpacks here).

$ErrorActionPreference = "Stop"

# Script folder + error log (resolve early so failures can be written to file)
$ScriptDir = $PSScriptRoot
if (-not $ScriptDir) {
  $ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
$TrayErrorLog = if ($ScriptDir) {
  Join-Path $ScriptDir "MyHomeGames-Server-Tray-errors.log"
} else {
  Join-Path $env:TEMP "MyHomeGames-Server-Tray-errors.log"
}
# WindowsApps is not writable. Keep the tray log next to the other package data.
if ($ScriptDir -and $ScriptDir -match '\\WindowsApps\\') {
  $logDir = Join-Path $env:LOCALAPPDATA "MyHomeGames"
  if (-not $logDir) { $logDir = $env:TEMP }
  try {
    if (-not (Test-Path -LiteralPath $logDir)) {
      New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    }
    $TrayErrorLog = Join-Path $logDir "MyHomeGames-Server-Tray-errors.log"
  } catch {}
}

function Write-TrayErrorLog {
  param(
    [Parameter(Mandatory = $true)][string]$Section,
    [Parameter(Mandatory = $true)][string]$Detail
  )
  try {
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $nl = [Environment]::NewLine
    $block = "==== $ts ====$nl[$Section]$nl$Detail$nl$nl"
    Add-Content -LiteralPath $TrayErrorLog -Value $block -Encoding utf8 -ErrorAction SilentlyContinue
  } catch {}
}

try {
  Add-Type -AssemblyName System.Windows.Forms
  Add-Type -AssemblyName System.Drawing
} catch {
  $full = $_.Exception.ToString()
  if ($_.ScriptStackTrace) { $full = $full + [Environment]::NewLine + $_.ScriptStackTrace }
  Write-TrayErrorLog -Section "WinForms load" -Detail $full
  [Console]::Error.WriteLine("MyHomeGames tray: WinForms load failed: $($_.Exception.Message)")
  exit 1
}

# Hide the PowerShell host window so only the NotifyIcon is visible (not a taskbar app).
try {
  Add-Type -Namespace MyHomeGamesTray -Name Native -MemberDefinition @"
    [System.Runtime.InteropServices.DllImport("user32.dll")]
    public static extern bool ShowWindow(System.IntPtr hWnd, int nCmdShow);
    [System.Runtime.InteropServices.DllImport("kernel32.dll")]
    public static extern System.IntPtr GetConsoleWindow();
"@ -ErrorAction Stop
  $consoleHwnd = [MyHomeGamesTray.Native]::GetConsoleWindow()
  if ($consoleHwnd -ne [IntPtr]::Zero) {
    [void][MyHomeGamesTray.Native]::ShowWindow($consoleHwnd, 0)
  }
  $mainHwnd = (Get-Process -Id $PID).MainWindowHandle
  if ($mainHwnd -and $mainHwnd -ne [IntPtr]::Zero) {
    [void][MyHomeGamesTray.Native]::ShowWindow($mainHwnd, 0)
  }
} catch {}

if (-not $ScriptDir) {
  Write-TrayErrorLog -Section "Script directory" -Detail "PSScriptRoot and MyInvocation.MyCommand.Path were empty."
  [Console]::Error.WriteLine("MyHomeGames: could not resolve script directory (PSScriptRoot empty).")
  exit 1
}

function Read-DotEnv([string]$path) {
  $h = @{}
  if (-not (Test-Path $path)) { return $h }
  Get-Content -LiteralPath $path -ErrorAction SilentlyContinue | ForEach-Object {
    $line = $_.Trim()
    if ($line -eq "" -or $line.StartsWith("#")) { return }
    $i = $line.IndexOf("=")
    if ($i -lt 1) { return }
    $k = $line.Substring(0, $i).Trim()
    $v = $line.Substring($i + 1).Trim()
    $h[$k] = $v
  }
  return $h
}

$exeNames = @(
  "myhomegames-server-win-x64.exe",
  "myhomegames-server-node18-win-x64.exe",
  "myhomegames-server.exe"
)
$serverExe = $null
foreach ($n in $exeNames) {
  $p = Join-Path $ScriptDir $n
  if (Test-Path -LiteralPath $p) {
    $serverExe = $p
    break
  }
}

if (-not $serverExe) {
  $errMsg = "Server executable not found in:`n$ScriptDir`n`nExpected one of:`n" + ($exeNames -join "`n") + "`n`nDelete this runtime folder and run MyHomeGames-*-win-x64.exe again (extract it from MyHomeGames-*-win-x64.zip if needed), or copy the server .exe here."
  [Console]::Error.WriteLine("MyHomeGames tray: $errMsg")
  [System.Windows.Forms.MessageBox]::Show(
    $errMsg,
    "MyHomeGames Server",
    [System.Windows.Forms.MessageBoxButtons]::OK,
    [System.Windows.Forms.MessageBoxIcon]::Error
  ) | Out-Null
  exit 1
}

$envPath = Join-Path $ScriptDir ".env"
if (-not (Test-Path -LiteralPath $envPath)) {
  # MSIX cannot carry an extensionless .env (no content type). The package uses this name.
  $envPath = Join-Path $ScriptDir "MyHomeGames.env"
}
$envMap = Read-DotEnv $envPath

$httpsOn = ($envMap["HTTPS_ENABLED"] -eq "true")
$httpsPort = if ($envMap["HTTPS_PORT"]) { $envMap["HTTPS_PORT"] } else { "41440" }
$httpPort = if ($envMap["HTTP_PORT"]) { $envMap["HTTP_PORT"] } else { if ($envMap["PORT"]) { $envMap["PORT"] } else { "4000" } }
$apiBase = $envMap["API_BASE"]
if (-not $apiBase) {
  if ($httpsOn) {
    $apiBase = "https://localhost:$httpsPort"
  } else {
    $apiBase = "http://localhost:$httpPort"
  }
}
$frontendUrl = $envMap["FRONTEND_URL"]
if (-not $frontendUrl) {
  $frontendUrl = $apiBase
}

$infoPath = Join-Path $ScriptDir "server-info.json"
$aboutText = "MyHomeGames Server"
if (Test-Path -LiteralPath $infoPath) {
  try {
    $j = Get-Content -LiteralPath $infoPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $lines = @("MyHomeGames Server")
    if ($j.version) { $lines += "Version: $($j.version)" }
    if ($j.buildDate) { $lines += "Build: $($j.buildDate)" }
    if ($j.creator) { $lines += "Creator: $($j.creator)" }
    if ($j.community) { $lines += "Community: $($j.community)" }
    if ($j.website) { $lines += "Website: $($j.website)" }
    $lines += ""
    $lines += "API: $apiBase"
    $aboutText = $lines -join [Environment]::NewLine
  } catch {
    $aboutText = "MyHomeGames Server`n`nAPI: $apiBase"
  }
} else {
  $aboutText = "MyHomeGames Server`n`nAPI: $apiBase"
}

function Test-LocalPortOpen([string]$Port) {
  $client = $null
  try {
    $client = New-Object System.Net.Sockets.TcpClient
    $iar = $client.BeginConnect("127.0.0.1", [int]$Port, $null, $null)
    if (-not $iar.AsyncWaitHandle.WaitOne(400)) {
      return $false
    }
    $client.EndConnect($iar)
    return $true
  } catch {
    return $false
  } finally {
    if ($client) { try { $client.Close() } catch {} }
  }
}

function Find-ListeningPid([string]$Port) {
  try {
    $c = Get-NetTCPConnection -LocalPort ([int]$Port) -State Listen -ErrorAction SilentlyContinue |
      Select-Object -First 1
    if ($c -and $c.OwningProcess) { return [int]$c.OwningProcess }
  } catch {}
  try {
    $lines = & netstat.exe -ano -p tcp 2>$null
    foreach ($line in $lines) {
      if ($line -notmatch 'LISTENING') { continue }
      if ($line -notmatch ":$Port\s+") { continue }
      if ($line -match '(\d+)\s*$') { return [int]$Matches[1] }
    }
  } catch {}
  return 0
}

# Start server process without a console window.
# The MSIX entry point starts the server itself and sets MYGAMES_SERVER_PID.
# PowerShell cannot execute other files under WindowsApps (access denied).
$global:ServerProcess = $null
$global:OwnsServerProcess = $false
if ($env:MYGAMES_SERVER_PID) {
  $serverPid = 0
  if ([int]::TryParse($env:MYGAMES_SERVER_PID, [ref]$serverPid) -and $serverPid -gt 0) {
    try {
      $global:ServerProcess = Get-Process -Id $serverPid -ErrorAction Stop
    } catch {
      $full = $_.Exception.ToString()
      if ($_.ScriptStackTrace) { $full = $full + [Environment]::NewLine + $_.ScriptStackTrace }
      Write-TrayErrorLog -Section "Could not attach to server process" -Detail $full
      # Fall through: maybe the HTTP port is already answering from another PID.
    }
  }
}

if (-not $global:ServerProcess -and (Test-LocalPortOpen $httpPort)) {
  $listenPid = Find-ListeningPid $httpPort
  if ($listenPid -gt 0) {
    try {
      $global:ServerProcess = Get-Process -Id $listenPid -ErrorAction Stop
    } catch {
      Write-TrayErrorLog -Section "Port open but PID attach failed" -Detail $_.Exception.ToString()
    }
  }
}

if (-not $global:ServerProcess) {
  if (Test-LocalPortOpen $httpPort) {
    # Server already answering but we could not resolve a PID (still show tray).
    Write-TrayErrorLog -Section "Tray without process handle" -Detail "Port $httpPort is open; tray will not manage the process lifecycle."
  } else {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $serverExe
    $psi.WorkingDirectory = $ScriptDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $false
    $psi.RedirectStandardError = $false

    try {
      $global:ServerProcess = [System.Diagnostics.Process]::Start($psi)
      $global:OwnsServerProcess = $true
    } catch {
      $full = $_.Exception.ToString()
      if ($_.ScriptStackTrace) { $full = $full + [Environment]::NewLine + $_.ScriptStackTrace }
      Write-TrayErrorLog -Section "Could not start server process" -Detail $full
      $em = "Could not start server: $($_.Exception.Message)"
      [Console]::Error.WriteLine("MyHomeGames tray: $em")
      [System.Windows.Forms.MessageBox]::Show(
        ($em + "`n`nFull details saved to:`n$TrayErrorLog"),
        "MyHomeGames Server",
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error
      ) | Out-Null
      exit 1
    }
  }
}

function New-TrayIcon {
  # NotifyIcon stays invisible if Icon is null/invalid — always return a real icon.
  $trayIconPath = Join-Path $ScriptDir "MyHomeGames-Tray.png"
  if (Test-Path -LiteralPath $trayIconPath) {
    try {
      $bmp = [System.Drawing.Bitmap]::FromFile((Resolve-Path -LiteralPath $trayIconPath).Path)
      $hIcon = $bmp.GetHicon()
      $fromHandle = [System.Drawing.Icon]::FromHandle($hIcon)
      # Clone so the icon survives after we free the HICON / dispose the bitmap.
      $cloned = [System.Drawing.Icon]$fromHandle.Clone()
      $fromHandle.Dispose()
      $bmp.Dispose()
      try {
        Add-Type -Namespace MyHomeGamesTray -Name IconNative -MemberDefinition @"
          [System.Runtime.InteropServices.DllImport("user32.dll", SetLastError=true)]
          public static extern bool DestroyIcon(System.IntPtr hIcon);
"@ -ErrorAction SilentlyContinue
        [void][MyHomeGamesTray.IconNative]::DestroyIcon($hIcon)
      } catch {}
      return $cloned
    } catch {
      Write-TrayErrorLog -Section "Tray PNG icon" -Detail $_.Exception.ToString()
    }
  }
  try {
    $extracted = [System.Drawing.Icon]::ExtractAssociatedIcon($serverExe)
    if ($extracted) { return $extracted }
  } catch {}
  return [System.Drawing.SystemIcons]::Application.Clone()
}

$notifyIcon = New-Object System.Windows.Forms.NotifyIcon
$global:TrayIcon = New-TrayIcon
$notifyIcon.Icon = $global:TrayIcon
$notifyIcon.Text = "MyHomeGames Server - running"
$notifyIcon.Visible = $true

# --- Start with Windows (default ON; tray checkbox can disable) ---
$AutostartPrefPath = Join-Path $env:LOCALAPPDATA "MyHomeGames\autostart.enabled"
$StartupLnkPath = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs\Startup\MyHomeGames Server.lnk"
$StableLauncher = Join-Path $env:LOCALAPPDATA "MyHomeGames\MyHomeGames.exe"

function Get-AutostartPreferred {
  if (-not (Test-Path -LiteralPath $AutostartPrefPath)) { return $true }
  try {
    $v = (Get-Content -LiteralPath $AutostartPrefPath -Raw -ErrorAction Stop).Trim()
    return ($v -ne "0")
  } catch {
    return $true
  }
}

function Get-AutostartShortcutTarget {
  if ($StableLauncher -and (Test-Path -LiteralPath $StableLauncher)) {
    return @{ TargetPath = $StableLauncher; Arguments = ""; WorkingDirectory = (Split-Path -Parent $StableLauncher) }
  }
  # MSIX / packaged: launch via AppsFolder AUMID when possible
  try {
    $pkg = Get-AppxPackage -Name "lucastancapiano.myhomegames-server" -ErrorAction SilentlyContinue |
      Select-Object -First 1
    if ($pkg -and $pkg.PackageFamilyName) {
      $aumid = "$($pkg.PackageFamilyName)!Server"
      return @{
        TargetPath = (Join-Path $env:WINDIR "explorer.exe")
        Arguments = "shell:AppsFolder\$aumid"
        WorkingDirectory = $env:WINDIR
      }
    }
  } catch {}
  return $null
}

function Set-AutostartEnabled([bool]$Enabled) {
  $prefDir = Split-Path -Parent $AutostartPrefPath
  try {
    if (-not (Test-Path -LiteralPath $prefDir)) {
      New-Item -ItemType Directory -Force -Path $prefDir | Out-Null
    }
    Set-Content -LiteralPath $AutostartPrefPath -Value ($(if ($Enabled) { "1" } else { "0" })) -NoNewline -Encoding ascii
  } catch {
    Write-TrayErrorLog -Section "Autostart preference" -Detail $_.Exception.ToString()
  }

  if (-not $Enabled) {
    try {
      if (Test-Path -LiteralPath $StartupLnkPath) {
        Remove-Item -LiteralPath $StartupLnkPath -Force -ErrorAction SilentlyContinue
      }
    } catch {}
    return
  }

  $target = Get-AutostartShortcutTarget
  if (-not $target) {
    Write-TrayErrorLog -Section "Autostart shortcut" -Detail "No stable launcher or MSIX package found for Startup shortcut."
    return
  }
  try {
    $startupDir = Split-Path -Parent $StartupLnkPath
    if (-not (Test-Path -LiteralPath $startupDir)) {
      New-Item -ItemType Directory -Force -Path $startupDir | Out-Null
    }
    $w = New-Object -ComObject WScript.Shell
    $s = $w.CreateShortcut($StartupLnkPath)
    $s.TargetPath = $target.TargetPath
    $s.Arguments = $target.Arguments
    $s.WorkingDirectory = $target.WorkingDirectory
    $s.Description = "MyHomeGames Server"
    if ($target.TargetPath -like "*.exe") {
      $s.IconLocation = "$($target.TargetPath),0"
    }
    $s.Save()
  } catch {
    Write-TrayErrorLog -Section "Autostart shortcut" -Detail $_.Exception.ToString()
  }
}

# Apply preference on every tray start (first run defaults to ON).
Set-AutostartEnabled (Get-AutostartPreferred)

$menu = New-Object System.Windows.Forms.ContextMenuStrip

$itemOpenWeb = New-Object System.Windows.Forms.ToolStripMenuItem("Open web app")
$itemOpenWeb.add_Click({
  try { Start-Process $frontendUrl } catch {}
})
[void]$menu.Items.Add($itemOpenWeb)

$itemOpenApi = New-Object System.Windows.Forms.ToolStripMenuItem("Open API (browser)")
$itemOpenApi.add_Click({
  try { Start-Process $apiBase } catch {}
})
[void]$menu.Items.Add($itemOpenApi)

[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$itemAutostart = New-Object System.Windows.Forms.ToolStripMenuItem("Start with Windows")
$itemAutostart.CheckOnClick = $true
$itemAutostart.Checked = Get-AutostartPreferred
$itemAutostart.add_Click({
  Set-AutostartEnabled $itemAutostart.Checked
})
[void]$menu.Items.Add($itemAutostart)

[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

$itemAbout = New-Object System.Windows.Forms.ToolStripMenuItem("About...")
$itemAbout.add_Click({
  [System.Windows.Forms.MessageBox]::Show(
    $aboutText,
    "About MyHomeGames Server",
    [System.Windows.Forms.MessageBoxButtons]::OK,
    [System.Windows.Forms.MessageBoxIcon]::Information
  ) | Out-Null
})
[void]$menu.Items.Add($itemAbout)

$itemExit = New-Object System.Windows.Forms.ToolStripMenuItem("Quit server")
$itemExit.add_Click({
  try {
    if ($global:ServerProcess -and -not $global:ServerProcess.HasExited) {
      Stop-Process -Id $global:ServerProcess.Id -Force -ErrorAction SilentlyContinue
    } else {
      $listenPid = Find-ListeningPid $httpPort
      if ($listenPid -gt 0) {
        Stop-Process -Id $listenPid -Force -ErrorAction SilentlyContinue
      }
    }
  } catch {}
  $notifyIcon.Visible = $false
  if ($global:TrayIcon) {
    try { $global:TrayIcon.Dispose() } catch {}
  }
  $notifyIcon.Dispose()
  if ($global:AppContext) {
    $global:AppContext.ExitThread()
  } else {
    [System.Windows.Forms.Application]::Exit()
  }
})
[void]$menu.Items.Add($itemExit)

$notifyIcon.ContextMenuStrip = $menu

$notifyIcon.add_DoubleClick({
  try { Start-Process $frontendUrl } catch {}
})

# Balloon after the message loop is alive (immediate ShowBalloonTip is often dropped).
$balloonTimer = New-Object System.Windows.Forms.Timer
$balloonTimer.Interval = 600
$balloonTimer.add_Tick({
  $balloonTimer.Stop()
  $balloonTimer.Dispose()
  try {
    $notifyIcon.Visible = $true
    $notifyIcon.ShowBalloonTip(
      4000,
      "MyHomeGames Server",
      "Running. API: $apiBase",
      [System.Windows.Forms.ToolTipIcon]::Info
    )
  } catch {}
})
$balloonTimer.Start()

# Exit tray if server process exits on its own (only when we track a process handle).
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 2000
$timer.add_Tick({
  if ($global:ServerProcess -and $global:ServerProcess.HasExited) {
    $timer.Stop()
    $notifyIcon.ShowBalloonTip(
      5000,
      "MyHomeGames Server",
      "Server process ended.",
      [System.Windows.Forms.ToolTipIcon]::Warning
    )
    $notifyIcon.Text = "MyHomeGames Server - stopped"
  }
})
$timer.Start()

$global:AppContext = New-Object System.Windows.Forms.ApplicationContext
[System.Windows.Forms.Application]::Run($global:AppContext)
