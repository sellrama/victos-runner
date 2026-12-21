#!/usr/bin/env bash
# VictOS - backup terakhir. Dijalankan dengan if: always(), jadi tetap jalan saat sesi dihentikan dari panel.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
linux_data_sources
linux_data_backup force
echo "$DATALOG"
