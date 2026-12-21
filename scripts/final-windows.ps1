# VictOS - backup terakhir. Dijalankan dengan if: always(), jadi tetap jalan saat sesi dihentikan dari panel.
. (Join-Path $PSScriptRoot 'windows-data.ps1')
Backup-Data $true
Write-Host $script:DataLog
