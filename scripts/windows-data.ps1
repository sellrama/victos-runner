# VictOS - backup dan restore data Windows lewat penyimpanan panel. Di-dot-source oleh windows.ps1 dan final-windows.ps1.
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
if (-not ('System.IO.Compression.ZipFile' -as [type])) { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue }

$VictUser = 'VictOS'
$DataUrl = ([string]$env:CALLBACK_URL) -replace '/callback$', '/data'
$DataHdr = @{ Authorization = "Bearer $($env:SESSION_TOKEN)" }
$BackupOn = ($env:BACKUP -eq '1')
$BackupMb = 90
[void][int]::TryParse($env:BACKUP_MB, [ref]$BackupMb)
if ($BackupMb -le 0) { $BackupMb = 90 }
$script:DataLog = ''
$script:DataFp = ''

function Get-DataSources {
  return @(
    @{ n = 'victosdata'; p = 'C:\VictOSData' },
    @{ n = 'desktop';    p = "C:\Users\$VictUser\Desktop" },
    @{ n = 'documents';  p = "C:\Users\$VictUser\Documents" },
    @{ n = 'downloads';  p = "C:\Users\$VictUser\Downloads" },
    @{ n = 'pictures';   p = "C:\Users\$VictUser\Pictures" },
    @{ n = 'music';      p = "C:\Users\$VictUser\Music" },
    @{ n = 'videos';     p = "C:\Users\$VictUser\Videos" }
  )
}

# Sidik jari ringan: jumlah file, total ukuran, dan waktu tulis terakhir. Tidak pernah menghentikan sesi bila gagal.
function Get-DataFingerprint {
  $count = 0; $bytes = [long]0; $latest = [long]0
  foreach ($s in (Get-DataSources)) {
    if (-not (Test-Path -LiteralPath $s.p)) { continue }
    try {
      $stack = New-Object System.Collections.Generic.Stack[string]
      $stack.Push($s.p)
      while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try {
          $di = New-Object System.IO.DirectoryInfo($dir)
          foreach ($f in $di.GetFiles()) { $count++; $bytes += $f.Length; if ($f.LastWriteTimeUtc.Ticks -gt $latest) { $latest = $f.LastWriteTimeUtc.Ticks } }
          foreach ($d in $di.GetDirectories()) {
            if ($d.Name -in @('node_modules', '.venv', '.cache')) { continue }
            if ($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
            $stack.Push($d.FullName)
          }
        } catch { }
      }
    } catch { }
  }
  return "$count|$bytes|$latest"
}

function Restore-Data {
  if (-not $BackupOn) { $script:DataLog = 'backup dimatikan'; return }
  $tmp = Join-Path $env:RUNNER_TEMP 'victos-restore'
  $zip = "$tmp.zip"
  Remove-Item $zip -Force -ErrorAction SilentlyContinue
  Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
  $err = ''
  for ($a = 1; $a -le 3; $a++) {
    try {
      Invoke-WebRequest -Uri $DataUrl -Headers $DataHdr -OutFile $zip -TimeoutSec 600 -UseBasicParsing -ErrorAction Stop | Out-Null
      $err = ''; break
    } catch {
      $code = 0
      try { $code = [int]$_.Exception.Response.StatusCode } catch { }
      if ($code -eq 404) { $script:DataLog = 'belum ada data tersimpan'; return }
      $err = $_.Exception.Message
      Start-Sleep -Seconds (3 * $a)
    }
  }
  if ($err) { $script:DataLog = "restore gagal: $err"; return }
  try {
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmp)
    $files = 0
    foreach ($s in (Get-DataSources)) {
      $src = Join-Path $tmp $s.n
      if (-not (Test-Path -LiteralPath $src)) { continue }
      New-Item -ItemType Directory -Force -Path $s.p | Out-Null
      & robocopy.exe $src $s.p /E /XJ /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
      $files += @(Get-ChildItem -LiteralPath $src -Recurse -File -ErrorAction SilentlyContinue).Count
    }
    # Beri akun VictOS kepemilikan atas folder profilnya yang baru dipulihkan.
    & icacls.exe "C:\Users\$VictUser" /grant "${VictUser}:(OI)(CI)F" /T /C /Q 2>&1 | Out-Null
    $script:DataLog = "data dipulihkan ($files file)"
  } catch {
    $script:DataLog = "restore gagal: $($_.Exception.Message)"
  } finally {
    Remove-Item $zip -Force -ErrorAction SilentlyContinue
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
  }
}

function Backup-Data([bool]$Force = $false) {
  if (-not $BackupOn) { return }
  $fp = Get-DataFingerprint
  if (-not $Force -and $fp -eq $script:DataFp) { return }
  $stage = Join-Path $env:RUNNER_TEMP 'victos-stage'
  $zip = Join-Path $env:RUNNER_TEMP 'victos-backup.zip'
  try {
    Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item $zip -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    foreach ($s in (Get-DataSources)) {
      if (-not (Test-Path -LiteralPath $s.p)) { continue }
      & robocopy.exe $s.p (Join-Path $stage $s.n) /E /XJ /R:0 /W:0 /NFL /NDL /NJH /NJS /NP /MAX:52428800 /XD node_modules .venv .cache /XF *.tmp | Out-Null
    }
    $any = Get-ChildItem -LiteralPath $stage -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $any) { $script:DataLog = 'backup dilewati: tidak ada file'; return }
    [System.IO.Compression.ZipFile]::CreateFromDirectory($stage, $zip, [System.IO.Compression.CompressionLevel]::Optimal, $false)
    $size = (Get-Item $zip).Length
    if ($size -gt ([long]$BackupMb * 1MB)) { $script:DataLog = "backup dilewati: $([int]($size / 1MB)) MB melebihi batas $BackupMb MB"; return }
    $sha = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    $h = @{ Authorization = $DataHdr.Authorization; 'X-Archive-SHA256' = $sha }
    Invoke-RestMethod -Method Post -Uri $DataUrl -Headers $h -InFile $zip -ContentType 'application/zip' -TimeoutSec 600 -ErrorAction Stop | Out-Null
    $script:DataFp = $fp
    $script:DataLog = "backup tersimpan $([int]($size / 1KB)) KB pukul $(Get-Date -Format 'HH:mm:ss')"
  } catch {
    $script:DataLog = "backup gagal: $($_.Exception.Message)"
  } finally {
    Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item $zip -Force -ErrorAction SilentlyContinue
  }
}
