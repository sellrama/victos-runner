#!/usr/bin/env bash
# Fungsi bersama untuk android.sh dan linux.sh (di-source). Butuh: curl, jq, python3.
BORE_TAG="v0.5.1"
MIN="${SESSION_MINUTES:-300}"; [ "$MIN" -gt 340 ] && MIN=340
BASE="${CALLBACK_URL%/callback}"
AUTH="Authorization: Bearer $SESSION_TOKEN"
BHOST="bore.pub"; BPORT=""; BIP=""; BPID=""

post() { curl -fsS -m 20 -X POST "$CALLBACK_URL" -H "$AUTH" -H 'Content-Type: application/json' -d "$1" >/dev/null || true; }

# Password 8 karakter (batas protokol VNC klasik).
gen_pw() { head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 8; }

bore_ready() { grep -q 'listening at' /tmp/bore.log 2>/dev/null; }
bore_alive() { [ -n "$BPID" ] && kill -0 "$BPID" 2>/dev/null; }

# Daftar server tunnel TCP, dicoba berurutan. Bisa diganti lewat env TUNNEL_HOSTS (pisahkan dengan spasi),
# misalnya server bore milik sendiri. Terakhir selalu dicoba serveo.net (lewat SSH) sebagai cadangan.
TUNNEL_HOSTS="${TUNNEL_HOSTS:-bore.pub}"

install_bore() {
  command -v bore >/dev/null 2>&1 && return 0
  local t=""
  case "$(uname -s)-$(uname -m)" in
    Linux-x86_64)  t="x86_64-unknown-linux-musl" ;;
    Darwin-arm64)  t="aarch64-apple-darwin" ;;
    Darwin-x86_64) t="x86_64-apple-darwin" ;;
    *) return 1 ;;
  esac
  mkdir -p "$HOME/.bore-bin"
  curl -fsSL "https://github.com/ekzhang/bore/releases/download/$BORE_TAG/bore-$BORE_TAG-$t.tar.gz" | tar xz -C "$HOME/.bore-bin" || return 1
  export PATH="$HOME/.bore-bin:$PATH"
}

# Jalankan bore sekali ke server $BHOST. Argumen: port lokal, port remote (0/kosong = acak).
bore_once() {
  local lp="$1" want="${2:-0}" i
  : >/tmp/bore.log
  if [ "$want" = "0" ] || [ -z "$want" ]; then
    bore local "$lp" -l 127.0.0.1 --to "$BHOST" >/tmp/bore.log 2>&1 &
  else
    bore local "$lp" -l 127.0.0.1 --to "$BHOST" --port "$want" >/tmp/bore.log 2>&1 &
  fi
  BPID=$!
  for i in $(seq 1 15); do
    sleep 1
    bore_ready && return 0
    kill -0 "$BPID" 2>/dev/null || break
  done
  kill "$BPID" 2>/dev/null; BPID=""
  return 1
}

# Log diagnosa: dikirim ke panel bila semua tunnel gagal.
TUNNEL_LOG=""
tlog() { TUNNEL_LOG="$TUNNEL_LOG$1: $2; "; }
lastline() { tr -d '\r' </tmp/bore.log 2>/dev/null | grep -v '^\s*$' | tail -1 | cut -c1-80; }

# Cadangan lewat SSH tanpa akun. Argumen: label, regex hasil (host:port), lalu argumen ssh.
ssh_once() {
  local label="$1" re="$2" i; shift 2
  command -v ssh >/dev/null 2>&1 || { tlog "$label" "ssh tidak ada"; return 1; }
  : >/tmp/bore.log
  ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ServerAliveInterval=30 -o ExitOnForwardFailure=yes \
    -o LogLevel=ERROR "$@" >/tmp/bore.log 2>&1 &
  BPID=$!
  for i in $(seq 1 25); do
    sleep 1
    if grep -qE "$re" /tmp/bore.log 2>/dev/null; then return 0; fi
    kill -0 "$BPID" 2>/dev/null || break
  done
  tlog "$label" "$(lastline)"
  kill "$BPID" 2>/dev/null; BPID=""
  return 1
}


# Gateway FRP milik sendiri (VPS dengan frps). Dipakai bila FRP_HOST diisi di panel. Hasil: BHOST, BPORT, BPID.
FRP_VER="0.72.0"
start_frp() {
  local lp="$1" d="$HOME/frpc" t="frp_${FRP_VER}_linux_amd64" i
  [ -n "${FRP_TOKEN:-}" ] && [ -n "${FRP_REMOTE_PORT:-}" ] || { tlog frp "konfigurasi tidak lengkap"; return 1; }
  mkdir -p "$d"
  if [ ! -x "$d/frpc" ]; then
    curl -fsSL -o "$d/frp.tgz" "https://github.com/fatedier/frp/releases/download/v${FRP_VER}/$t.tar.gz" || { tlog frp "gagal unduh"; return 1; }
    curl -fsSL -o "$d/sums.txt" "https://github.com/fatedier/frp/releases/download/v${FRP_VER}/frp_sha256_checksums.txt" 2>/dev/null || true
    if [ -s "$d/sums.txt" ]; then
      want=$(grep " $t.tar.gz\$" "$d/sums.txt" | cut -d' ' -f1)
      [ -z "$want" ] || [ "$(sha256sum "$d/frp.tgz" | cut -d' ' -f1)" = "$want" ] || { tlog frp "checksum tidak cocok"; return 1; }
    fi
    tar xzf "$d/frp.tgz" -C "$d" --strip-components=1 || { tlog frp "ekstrak gagal"; return 1; }
  fi
  cat >"$d/frpc.toml" <<TOML
serverAddr = "$FRP_HOST"
serverPort = ${FRP_PORT:-7000}
auth.method = "token"
auth.token = "$FRP_TOKEN"
transport.tls.enable = true
log.to = "console"
log.level = "info"
[[proxies]]
name = "victos-${GITHUB_RUN_ID:-$$}-$lp"
type = "tcp"
localIP = "127.0.0.1"
localPort = $lp
remotePort = $FRP_REMOTE_PORT
transport.useEncryption = true
TOML
  : >/tmp/bore.log
  "$d/frpc" -c "$d/frpc.toml" >/tmp/bore.log 2>&1 &
  BPID=$!
  for i in $(seq 1 30); do
    sleep 1
    if grep -q "start proxy success" /tmp/bore.log 2>/dev/null; then BHOST="$FRP_HOST"; BPORT="$FRP_REMOTE_PORT"; return 0; fi
    kill -0 "$BPID" 2>/dev/null || break
  done
  tlog frp "$(lastline)"
  kill "$BPID" 2>/dev/null; BPID=""
  return 1
}

# start_bore PORT_LOKAL [PORT_REMOTE]: tiap server di TUNNEL_HOSTS dicoba (port tetap dulu, lalu acak),
# kalau semua gagal dicoba serveo.net. Hasil: BHOST, BPORT, BIP terisi. Return 1 kalau semua tunnel gagal.
start_bore() {
  local lp="$1" want="${2:-0}" h ok=0 hp prev="$BPORT"
  [ "$want" = "0" ] && [ -n "$prev" ] && [ "$BHOST" != "serveo.net" ] && want="$prev"   # port sama agar klien tidak perlu ganti alamat
  export NO_COLOR=1
  [ -n "$BPID" ] && kill "$BPID" 2>/dev/null
  BPID=""; BPORT=""; TUNNEL_LOG=""
  if [ -n "${FRP_HOST:-}" ] && start_frp "$lp"; then
    ok=1
  elif install_bore; then
    for h in $TUNNEL_HOSTS; do
      BHOST="$h"
      local try got=0
      for try in 1 2 3; do
        if [ "$try" = 1 ] && [ "$want" != "0" ] && [ -n "$want" ]; then bore_once "$lp" "$want" && { got=1; break; }; fi
        bore_once "$lp" 0 && { got=1; break; }
        sleep 2
      done
      [ "$got" = 1 ] || { tlog "$h" "$(lastline)"; continue; }
      BPORT=$(grep -o "$BHOST:[0-9]*" /tmp/bore.log | head -1 | cut -d: -f2); ok=1; break
    done
  else
    tlog bore "gagal unduh"
  fi
  if [ "$ok" = 0 ]; then
    if ssh_once serveo.net 'serveo\.net:[0-9]+' -R "$((20000 + RANDOM % 40000)):127.0.0.1:$lp" serveo.net; then
      BHOST="serveo.net"; BPORT=$(grep -oE 'serveo\.net:[0-9]+' /tmp/bore.log | head -1 | cut -d: -f2); ok=1
    elif ssh_once pinggy 'tcp://[a-z0-9.-]+:[0-9]+' -tt -p 443 -R "0:127.0.0.1:$lp" tcp@a.pinggy.io; then
      hp=$(grep -oE 'tcp://[a-z0-9.-]+:[0-9]+' /tmp/bore.log | head -1 | sed 's#tcp://##')
      BHOST="${hp%%:*}"; BPORT="${hp##*:}"; ok=1
    fi
  fi
  [ "$ok" = 1 ] || return 1
  BIP=$(python3 -c "import socket;print(socket.gethostbyname('$BHOST'))" 2>/dev/null || true)
  [ -n "$BPORT" ]
}

# conn_json PROTO USER PASSWORD -> objek koneksi untuk panel.
conn_json() {
  jq -nc --arg p "$1" --arg h "$BHOST" --arg ip "$BIP" --arg port "$BPORT" --arg u "$2" --arg pw "$3" \
    '{proto:$p,host:$h,ip:$ip,port:($port|tonumber),user:$u,pw:$pw}'
}

# Direktori aset wallpaper VictOS di repo runner (hasil checkout).
ASSETS="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/assets"

# creds_json USER PASSWORD -> kredensial yang selalu dikirim ke panel (juga saat tunnel TCP gagal).
creds_json() { jq -nc --arg u "$1" --arg pw "$2" '{user:$u,pw:$pw}'; }


# ---------------------------------------------------------------------------
# Backup dan restore data lewat penyimpanan panel (arsip zip per akun dan OS).
# DATA_SOURCES berisi "nama|folder". Dipakai linux.sh, android.sh, final-linux.sh.
# ---------------------------------------------------------------------------
BACKUP="${BACKUP:-0}"; BACKUP_MB="${BACKUP_MB:-90}"
DATA_URL="$BASE/data"; DATALOG=""; DATA_FP_FILE=/tmp/victos-data.fp
DATA_EXCLUDES=(--exclude=node_modules --exclude=.venv --exclude=.cache --exclude='*.tmp')

# data_fetch: unduh arsip dan ekstrak ke /tmp/victos-restore. Return 0 bila ada data, 2 bila belum ada, 1 bila gagal.
data_fetch() {
  local code z=/tmp/victos-data-dl.zip
  rm -rf /tmp/victos-restore "$z"; mkdir -p /tmp/victos-restore
  code=$(curl -sS -m 600 -o "$z" -w '%{http_code}' "$DATA_URL" -H "$AUTH" 2>/dev/null) || { DATALOG="restore gagal: tidak terhubung ke panel"; return 1; }
  [ "$code" = 404 ] && { DATALOG="belum ada data tersimpan"; return 2; }
  [ "$code" = 200 ] || { DATALOG="restore gagal: HTTP $code"; return 1; }
  unzip -q -o "$z" -d /tmp/victos-restore || { DATALOG="restore gagal: arsip rusak"; return 1; }
  rm -f "$z"; return 0
}

# data_push STAGE: zip isi folder STAGE lalu unggah ke panel.
data_push() {
  local stage="$1" out=/tmp/victos-data-up.zip size sha code
  find "$stage" -type f -size +50M -delete 2>/dev/null
  [ -n "$(find "$stage" -type f -print -quit)" ] || { DATALOG="backup dilewati: tidak ada file"; return 0; }
  rm -f "$out"; (cd "$stage" && zip -qr "$out" .) || { DATALOG="backup gagal: zip"; return 1; }
  size=$(stat -c%s "$out"); [ "$size" -le $((BACKUP_MB * 1024 * 1024)) ] || { DATALOG="backup dilewati: $((size / 1048576)) MB melebihi batas $BACKUP_MB MB"; return 1; }
  sha=$(sha256sum "$out" | cut -d' ' -f1)
  code=$(curl -sS -m 600 -o /dev/null -w '%{http_code}' -X POST "$DATA_URL" -H "$AUTH" -H "Content-Type: application/zip" -H "X-Archive-SHA256: $sha" --data-binary "@$out" 2>/dev/null) || code=000
  [ "$code" = 200 ] || { DATALOG="backup gagal: HTTP $code"; return 1; }
  DATALOG="backup tersimpan $((size / 1024)) KB pukul $(date +%H:%M:%S)"; return 0
}

data_fingerprint() {
  local s d
  for s in "${DATA_SOURCES[@]}"; do d="${s#*|}"; [ -d "$d" ] && find "$d" -type f -not -path '*/node_modules/*' -printf '%p %s %T@\n' 2>/dev/null; done | sort | sha256sum | cut -d' ' -f1
}

# Linux: folder pengguna dan VictOSData.
linux_data_sources() {
  DATA_SOURCES=("victosdata|$HOME/VictOSData" "desktop|$HOME/Desktop" "documents|$HOME/Documents" "downloads|$HOME/Downloads" "pictures|$HOME/Pictures" "music|$HOME/Music" "videos|$HOME/Videos")
}

linux_data_restore() {
  [ "$BACKUP" = 1 ] || return 0
  local s n d rc
  data_fetch; rc=$?
  [ "$rc" = 0 ] || return 0
  for s in "${DATA_SOURCES[@]}"; do n="${s%%|*}"; d="${s#*|}"; [ -d "/tmp/victos-restore/$n" ] && { mkdir -p "$d"; cp -a "/tmp/victos-restore/$n/." "$d/"; }; done
  DATALOG="data dipulihkan ($(du -sh /tmp/victos-restore | cut -f1))"
  rm -rf /tmp/victos-restore
}

# linux_data_backup [force]
linux_data_backup() {
  [ "$BACKUP" = 1 ] || return 0
  local fp s n d stage=/tmp/victos-stage
  fp=$(data_fingerprint)
  if [ "${1:-}" != force ] && [ "$fp" = "$(cat "$DATA_FP_FILE" 2>/dev/null)" ]; then return 0; fi
  rm -rf "$stage"; mkdir -p "$stage"
  for s in "${DATA_SOURCES[@]}"; do
    n="${s%%|*}"; d="${s#*|}"; [ -d "$d" ] || continue
    mkdir -p "$stage/$n"; (cd "$d" && tar cf - "${DATA_EXCLUDES[@]}" . 2>/dev/null) | tar xf - -C "$stage/$n"
  done
  data_push "$stage" && echo "$fp" >"$DATA_FP_FILE"
  rm -rf "$stage"
}

# Log diagnosa yang dikirim berkala ke panel. Skrip OS dapat menambah baris lewat fungsi diag_extra.
diag_text() {
  {
    echo "tunnel: ${BHOST:-?}:${BPORT:-?} hidup=$(bore_alive && echo ya || echo tidak) | ${TUNNEL_LOG}"
    echo "backup: ${DATALOG:-menunggu}"
    echo "[tunnel]"; tail -n 3 /tmp/bore.log 2>/dev/null
    echo "[web]"; tail -n 2 /tmp/ws.log 2>/dev/null; tail -n 2 /tmp/cf.log 2>/dev/null
    if type diag_extra >/dev/null 2>&1; then echo "[os]"; diag_extra 2>&1; fi
  } | tr -d '\r' | tail -c 1400
}
post_log() { post "$(jq -nc --arg l "$(diag_text)" '{log:$l}')"; }
