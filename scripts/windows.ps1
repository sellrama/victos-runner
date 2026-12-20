# VictOS - Windows: aktifkan Remote Desktop (RDP) dan buka lewat bore.pub. Berjalan di runner windows (pwsh).
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$boreTag = 'v0.5.1'
$min = [Math]::Min([int]($(if ([string]::IsNullOrWhiteSpace($env:SESSION_MINUTES)) { '300' } else { $env:SESSION_MINUTES })), 340)
$callback = $env:CALLBACK_URL
$hdr = @{ Authorization = "Bearer $($env:SESSION_TOKEN)" }
$want = $env:VNC_PORT
$user = 'runneradmin'
$borePath = Join-Path $env:RUNNER_TEMP 'bore\bore.exe'
$script:ip = ''
$script:tunHost = 'bore.pub'
$hosts = if ($env:TUNNEL_HOSTS) { $env:TUNNEL_HOSTS -split '\s+' } else { @('bore.pub') }

function Send-Post($obj) {
  try {
    Invoke-RestMethod -Method Post -Uri $callback -Headers $hdr -ContentType 'application/json' `
      -Body ($obj | ConvertTo-Json -Depth 6 -Compress) -TimeoutSec 20 | Out-Null
  } catch {}
}

# Password acak 18 karakter, selalu memenuhi aturan kompleksitas Windows.
$chars = (48..57) + (65..90) + (97..122) | ForEach-Object { [char]$_ }
$pw = (-join (1..14 | ForEach-Object { $chars | Get-Random })) + 'aA1#'
Write-Host "::add-mask::$pw"

# --- Aktifkan RDP ---
Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name 'fDenyTSConnections' -Value 0
Enable-NetFirewallRule -DisplayGroup 'Remote Desktop' -ErrorAction SilentlyContinue
New-NetFirewallRule -DisplayName 'VictOS RDP' -Direction Inbound -Protocol TCP -LocalPort 3389 -Action Allow -ErrorAction SilentlyContinue | Out-Null
Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name 'UserAuthentication' -Value 0
# Cegah RDP terputus: tanpa batas idle/koneksi, keepalive aktif, satu pengguna boleh punya banyak sesi, tanpa lock layar atau sleep.
Set-ItemProperty -Path 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name 'fSingleSessionPerUser' -Value 0
$tsp = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
New-Item -Path $tsp -Force | Out-Null
foreach ($k in 'MaxIdleTime','MaxDisconnectionTime','MaxConnectionTime') { Set-ItemProperty -Path $tsp -Name $k -Value 0 -Type DWord }
Set-ItemProperty -Path $tsp -Name 'KeepAliveEnable' -Value 1 -Type DWord
Set-ItemProperty -Path $tsp -Name 'KeepAliveInterval' -Value 1 -Type DWord
Set-ItemProperty -Path $tsp -Name 'fResetBroken' -Value 0 -Type DWord
$pers = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization'
New-Item -Path $pers -Force | Out-Null
Set-ItemProperty -Path $pers -Name 'NoLockScreen' -Value 1 -Type DWord
& powercfg /change standby-timeout-ac 0
& powercfg /change monitor-timeout-ac 0
& powercfg /change disk-timeout-ac 0
& powercfg /hibernate off
Set-Service -Name TermService -StartupType Automatic
Restart-Service -Name TermService -Force
for ($i = 0; $i -lt 30; $i++) { if (Get-NetTCPConnection -LocalPort 3389 -State Listen -ErrorAction SilentlyContinue) { break }; Start-Sleep -Seconds 1 }
Set-LocalUser -Name $user -Password (ConvertTo-SecureString $pw -AsPlainText -Force)
Add-LocalGroupMember -Group 'Remote Desktop Users' -Member $user -ErrorAction SilentlyContinue

# --- Wallpaper VictOS: salin ke lokasi tetap, tulis registri (dikunci lewat policy) dan terapkan ---
try {
  $wpDir = 'C:\Windows\Web\Wallpaper\VictOS'
  New-Item -ItemType Directory -Force -Path $wpDir | Out-Null
  $wp = Join-Path $wpDir 'victos.jpg'
  Copy-Item -Force (Join-Path $env:GITHUB_WORKSPACE 'assets\victos-desktop.jpg') $wp
  $desk = 'HKCU:\Control Panel\Desktop'
  Set-ItemProperty -Path $desk -Name Wallpaper -Value $wp
  Set-ItemProperty -Path $desk -Name WallpaperStyle -Value '10'
  Set-ItemProperty -Path $desk -Name TileWallpaper -Value '0'
  $pol = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Policies\System'
  New-Item -Path $pol -Force | Out-Null
  Set-ItemProperty -Path $pol -Name Wallpaper -Value $wp
  Set-ItemProperty -Path $pol -Name WallpaperStyle -Value '10'
  $ts = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
  New-Item -Path $ts -Force | Out-Null
  Set-ItemProperty -Path $ts -Name fNoRemoteDesktopWallpaper -Value 0 -Type DWord
  Add-Type -TypeDefinition 'using System.Runtime.InteropServices; public class VictosWp { [DllImport("user32.dll", CharSet=CharSet.Auto)] public static extern int SystemParametersInfo(int a, int b, string c, int d); }'
  [void][VictosWp]::SystemParametersInfo(20, 0, $wp, 3)
  & rundll32.exe user32.dll, UpdatePerUserSystemParameters 1, True
} catch { Write-Host "Wallpaper VictOS gagal: $_" }

# --- bore.pub ---
function Install-Bore {
  if (Test-Path $borePath) { return }
  $dir = Split-Path $borePath
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $zip = Join-Path $env:RUNNER_TEMP 'bore.zip'
  Invoke-WebRequest -UseBasicParsing -Uri "https://github.com/ekzhang/bore/releases/download/$boreTag/bore-$boreTag-x86_64-pc-windows-msvc.zip" -OutFile $zip
  Expand-Archive -Path $zip -DestinationPath $dir -Force
}

function Invoke-BoreOnce($port, $srv) {
  $out = Join-Path $env:RUNNER_TEMP 'bore.out'
  $err = Join-Path $env:RUNNER_TEMP 'bore.err'
  Remove-Item $out, $err -ErrorAction SilentlyContinue
  $boreArgs = @('local', '3389', '-l', '127.0.0.1', '--to', $srv)
  if ($port -and $port -ne '0') { $boreArgs += @('--port', "$port") }
  $env:NO_COLOR = '1'
  $p = Start-Process -FilePath $borePath -ArgumentList $boreArgs -RedirectStandardOutput $out -RedirectStandardError $err -PassThru -WindowStyle Hidden
  for ($i = 0; $i -lt 15; $i++) {
    Start-Sleep -Seconds 1
    $txt = (Get-Content $out, $err -Raw -ErrorAction SilentlyContinue) -join "`n"
    if ($txt -match ('listening at ' + [regex]::Escape($srv) + ':(\d+)')) { return @{ proc = $p; port = [int]$Matches[1] } }
    if ($p.HasExited) { break }
  }
  if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
  return $null
}

$script:tunLog = ''
$script:lastPort = $null
function Add-TunLog($label, $file) {
  $t = ''
  try { $t = ((Get-Content $file -ErrorAction SilentlyContinue) | Where-Object { $_.Trim() } | Select-Object -Last 1) } catch {}
  if ($t.Length -gt 80) { $t = $t.Substring(0, 80) }
  $script:tunLog += "${label}: $t; "
}

# Cadangan lewat OpenSSH tanpa akun (serveo.net, pinggy.io). Mengembalikan @{proc; host; port}.
function Invoke-SshOnce($label, $re, $sshArgs) {
  $ssh = Get-Command ssh.exe -ErrorAction SilentlyContinue
  if (-not $ssh) { $script:tunLog += "${label}: ssh tidak ada; "; return $null }
  $out = Join-Path $env:RUNNER_TEMP 'ssh.out'
  $err = Join-Path $env:RUNNER_TEMP 'ssh.err'
  Remove-Item $out, $err -ErrorAction SilentlyContinue
  $base = @('-o','StrictHostKeyChecking=no','-o','UserKnownHostsFile=NUL','-o','ServerAliveInterval=30','-o','ExitOnForwardFailure=yes','-o','LogLevel=ERROR')
  $p = Start-Process -FilePath $ssh.Source -PassThru -WindowStyle Hidden -RedirectStandardOutput $out -RedirectStandardError $err -ArgumentList ($base + $sshArgs)
  for ($i = 0; $i -lt 25; $i++) {
    Start-Sleep -Seconds 1
    $txt = (Get-Content $out, $err -Raw -ErrorAction SilentlyContinue) -join "`n"
    if ($txt -match $re) { return @{ proc = $p; host = $Matches[1]; port = [int]$Matches[2] } }
    if ($p.HasExited) { break }
  }
  Add-TunLog $label $err
  if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
  return $null
}

# Tiap server di TUNNEL_HOSTS dicoba (port tetap dulu, lalu acak). Kalau gagal: serveo.net, lalu pinggy.io.
function Start-Bore {
  $r = $null; $script:tunLog = ''
  try { Install-Bore } catch { $script:tunLog += 'bore: gagal unduh; ' }
  if (Test-Path $borePath) {
    foreach ($h in $hosts) {
      $script:tunHost = $h
      $wantNow = if ($want -and $want -ne '0') { $want } elseif ($script:lastPort) { $script:lastPort } else { $null }
      for ($try = 0; $try -lt 3 -and -not $r; $try++) {
        if ($wantNow -and $try -eq 0) { $r = Invoke-BoreOnce $wantNow $h }
        if (-not $r) { $r = Invoke-BoreOnce '0' $h }
        if (-not $r) { Start-Sleep -Seconds 2 }
      }
      if ($r) { break }
      Add-TunLog $h (Join-Path $env:RUNNER_TEMP 'bore.err')
    }
  }
  if (-not $r) {
    $rp = Get-Random -Minimum 20000 -Maximum 60000
    $s = Invoke-SshOnce 'serveo' '(serveo\.net):(\d+)' @('-R',"${rp}:127.0.0.1:3389",'serveo.net')
    if (-not $s) { $s = Invoke-SshOnce 'pinggy' 'tcp://([a-z0-9.-]+):(\d+)' @('-tt','-p','443','-R','0:127.0.0.1:3389','tcp@a.pinggy.io') }
    if ($s) { $script:tunHost = $s.host; $r = @{ proc = $s.proc; port = $s.port } }
  }
  if ($r) {
    $script:lastPort = $r.port
    try {
      $script:ip = ([System.Net.Dns]::GetHostAddresses($script:tunHost) | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1).IPAddressToString
    } catch { $script:ip = '' }
  }
  return $r
}

function Get-Conn($port) {
  return @{ proto = 'rdp'; host = $script:tunHost; ip = $script:ip; port = $port; user = $user; pw = $pw }
}

# --- Layar di browser (best effort): TightVNC + noVNC + Cloudflared ---
$webUrl = ''
$script:webLog = ''
function Wait-Port($port, $sec) {
  for ($i = 0; $i -lt $sec; $i++) {
    if (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue) { return $true }
    Start-Sleep -Seconds 1
  }
  return $false
}
function Start-WebView {
  $vpw = -join (1..8 | ForEach-Object { $chars | Get-Random })
  Write-Host "::add-mask::$vpw"
  # Install TightVNC (MSI langsung dari choco), password VNC dan kontrol diisi lewat properti MSI.
  $inst = "SET_USEVNCAUTHENTICATION=1 VALUE_OF_USEVNCAUTHENTICATION=1 SET_PASSWORD=1 VALUE_OF_PASSWORD=$vpw SET_USECONTROLAUTHENTICATION=1 VALUE_OF_USECONTROLAUTHENTICATION=1 SET_CONTROLPASSWORD=1 VALUE_OF_CONTROLPASSWORD=$vpw SET_ALLOWLOOPBACK=1 VALUE_OF_ALLOWLOOPBACK=1 SET_LOOPBACKONLY=1 VALUE_OF_LOOPBACKONLY=1"
  choco install tightvnc -y --no-progress --installargs "$inst" | Out-Null
  Start-Service -Name tvnserver -ErrorAction SilentlyContinue
  if (-not (Wait-Port 5900 30)) {
    $svc = Get-Service tvnserver -ErrorAction SilentlyContinue
    $script:webLog += "TightVNC tidak aktif (service: $($svc.Status)); "
    return ''
  }
  python -m pip install --quiet websockify | Out-Null
  $nv = Join-Path $env:RUNNER_TEMP 'novnc'
  New-Item -ItemType Directory -Force -Path $nv | Out-Null
  $tgz = Join-Path $env:RUNNER_TEMP 'novnc.tar.gz'
  Invoke-WebRequest -UseBasicParsing -Uri 'https://github.com/novnc/noVNC/archive/refs/tags/v1.5.0.tar.gz' -OutFile $tgz
  tar -xzf $tgz -C $nv --strip-components=1
  $cf = Join-Path $env:RUNNER_TEMP 'cloudflared.exe'
  Invoke-WebRequest -UseBasicParsing -Uri 'https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe' -OutFile $cf
  Start-Process -FilePath python -ArgumentList @('-m','websockify','--heartbeat','25','--web',$nv,'6080','127.0.0.1:5900') -WindowStyle Hidden `
    -RedirectStandardOutput (Join-Path $env:RUNNER_TEMP 'ws.out') -RedirectStandardError (Join-Path $env:RUNNER_TEMP 'ws.err') | Out-Null
  if (-not (Wait-Port 6080 20)) { $script:webLog += 'websockify tidak aktif; '; return '' }
  $cfo = Join-Path $env:RUNNER_TEMP 'cf.out'; $cfe = Join-Path $env:RUNNER_TEMP 'cf.err'
  Start-Process -FilePath $cf -ArgumentList @('tunnel','--no-autoupdate','--protocol','http2','--edge-ip-version','4','--url','http://localhost:6080') -WindowStyle Hidden `
    -RedirectStandardOutput $cfo -RedirectStandardError $cfe | Out-Null
  for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Seconds 2
    $txt = (Get-Content $cfo, $cfe -Raw -ErrorAction SilentlyContinue) -join "`n"
    if ($txt -match 'https://[a-z0-9-]+\.trycloudflare\.com') {
      return "$($Matches[0])/vnc.html?autoconnect=1&resize=scale&reconnect=1&reconnect_delay=1500&password=$vpw"
    }
  }
  $script:webLog += 'cloudflared tidak memberi URL; '
  return ''
}
try { $webUrl = Start-WebView } catch { $script:webLog += "error: $_; "; Write-Host "Layar browser gagal: $_"; $webUrl = '' }

function Get-DiagText {
  $l = @()
  $alive = if ($b -and -not $b.proc.HasExited) { 'ya' } else { 'tidak' }
  $l += "tunnel: $($script:tunHost):$(if ($b) { $b.port }) hidup=$alive | $($script:tunLog)"
  $est = (Get-NetTCPConnection -LocalPort 3389 -State Established -ErrorAction SilentlyContinue | Measure-Object).Count
  $l += "rdp tersambung: $est | sesi: " + ((quser 2>&1) -join ' / ')
  $l += "tvnserver: " + (Get-Service tvnserver -ErrorAction SilentlyContinue).Status
  foreach ($f in 'bore.err','ssh.err','ws.err') {
    $pth = Join-Path $env:RUNNER_TEMP $f
    if (Test-Path $pth) { $l += "[$f] " + ((Get-Content $pth -Tail 4 -ErrorAction SilentlyContinue) -join ' ') }
  }
  $cfp = Join-Path $env:RUNNER_TEMP 'cf.err'
  if (Test-Path $cfp) { $l += '[cf] ' + ((Select-String -Path $cfp -Pattern 'ERR|WRN' -ErrorAction SilentlyContinue | Select-Object -Last 3 | ForEach-Object { $_.Line.Substring([Math]::Min(100,$_.Line.Length)) }) -join ' ') }
  $t = ($l -join "`n"); if ($t.Length -gt 1400) { $t = $t.Substring($t.Length - 1400) }
  return $t
}

$b = Start-Bore
if (-not $b -and -not $webUrl) {
  Send-Post @{ status = 'error'; message = ('semua tunnel gagal. ' + $script:tunLog); creds = @{ user = $user; pw = $pw } }
  exit 1
}

$expires = [int64]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) + ($min * 60)
$ready = @{ status = 'ready'; expires_at = $expires; creds = @{ user = $user; pw = $pw } }
if ($b) { $ready.conn = (Get-Conn $b.port) }
$ready.message = if ($b) { 'Layar browser memakai TightVNC dan bersifat eksperimental. Untuk kontrol penuh gunakan RDP.' } else { 'Tunnel IP:port gagal. ' + $script:tunLog }
if (-not $webUrl) { $ready.message = ([string]$ready.message + ' Layar browser: ' + $script:webLog) }
if ($webUrl) { $ready.url = $webUrl }
Send-Post $ready
Write-Host 'Session ready'
Send-Post @{ log = (Get-DiagText) }
$tick = 0

while ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -lt $expires) {
  Start-Sleep -Seconds 5
  $tick++
  if ($tick % 6 -eq 0) { Send-Post @{ log = (Get-DiagText) } }
  if ($b -and $b.proc.HasExited) {
    $nb = Start-Bore
    if ($nb) { $b = $nb; Send-Post @{ conn = (Get-Conn $b.port) } }
  }
}
Send-Post @{ status = 'ended' }
