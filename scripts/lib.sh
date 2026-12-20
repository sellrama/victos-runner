#!/usr/bin/env bash
# Fungsi bersama untuk android.sh, linux.sh, macos.sh (di-source). Butuh: curl, jq, python3.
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

# start_bore PORT_LOKAL [PORT_REMOTE]: tiap server di TUNNEL_HOSTS dicoba (port tetap dulu, lalu acak),
# kalau semua gagal dicoba serveo.net. Hasil: BHOST, BPORT, BIP terisi. Return 1 kalau semua tunnel gagal.
start_bore() {
  local lp="$1" want="${2:-0}" h ok=0 hp prev="$BPORT"
  [ "$want" = "0" ] && [ -n "$prev" ] && [ "$BHOST" != "serveo.net" ] && want="$prev"   # port sama agar klien tidak perlu ganti alamat
  export NO_COLOR=1
  [ -n "$BPID" ] && kill "$BPID" 2>/dev/null
  BPID=""; BPORT=""; TUNNEL_LOG=""
  if install_bore; then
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

# start_web PORT_VNC: noVNC + websockify + cloudflared untuk layar di browser. Hasil: variabel WEBURL.
# Dipakai macOS. (Linux dan Android memakai alur yang sama di skripnya sendiri.)
WEBLOG=""
start_web() {
  local vp="${1:-5900}" i cf
  WEBURL=""; WEBLOG=""
  if ! python3 -c 'import websockify' 2>/dev/null; then
    pip3 install --quiet --break-system-packages websockify >/dev/null 2>&1 || pip3 install --quiet --user websockify >/dev/null 2>&1 \
      || python3 -m pip install --quiet --break-system-packages websockify >/dev/null 2>&1
  fi
  python3 -c 'import websockify' 2>/dev/null || { WEBLOG="websockify gagal dipasang; "; return 1; }
  mkdir -p "$HOME/novnc"
  curl -fsSL https://github.com/novnc/noVNC/archive/refs/tags/v1.5.0.tar.gz | tar xz -C "$HOME/novnc" --strip-components=1 || { WEBLOG="noVNC gagal diunduh; "; return 1; }
  ln -sf vnc.html "$HOME/novnc/index.html"
  nohup python3 -m websockify --heartbeat 25 --web="$HOME/novnc" 6080 "127.0.0.1:$vp" >/tmp/ws.log 2>&1 &
  for i in $(seq 1 15); do nc -z 127.0.0.1 6080 2>/dev/null && break; sleep 1; done
  nc -z 127.0.0.1 6080 2>/dev/null || { WEBLOG="websockify tidak aktif: $(tail -c 80 /tmp/ws.log | tr '\n' ' '); "; return 1; }
  case "$(uname -s)-$(uname -m)" in
    Darwin-arm64) cf="cloudflared-darwin-arm64.tgz" ;;
    Darwin-x86_64) cf="cloudflared-darwin-amd64.tgz" ;;
    *) WEBLOG="OS tidak didukung; "; return 1 ;;
  esac
  curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/$cf" | tar xz -C "$HOME/novnc" || { WEBLOG="cloudflared gagal diunduh; "; return 1; }
  nohup "$HOME/novnc/cloudflared" tunnel --no-autoupdate --url http://localhost:6080 >/tmp/cf.log 2>&1 &
  for i in $(seq 1 40); do
    WEBURL=$(grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' /tmp/cf.log | head -1)
    [ -n "$WEBURL" ] && return 0; sleep 2
  done
  WEBLOG="cloudflared tidak memberi URL; "
  return 1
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

# Log diagnosa yang dikirim berkala ke panel. Skrip OS dapat menambah baris lewat fungsi diag_extra.
diag_text() {
  {
    echo "tunnel: ${BHOST:-?}:${BPORT:-?} hidup=$(bore_alive && echo ya || echo tidak) | ${TUNNEL_LOG}"
    echo "[tunnel]"; tail -n 3 /tmp/bore.log 2>/dev/null
    echo "[web]"; tail -n 2 /tmp/ws.log 2>/dev/null; tail -n 2 /tmp/cf.log 2>/dev/null
    if type diag_extra >/dev/null 2>&1; then echo "[os]"; diag_extra 2>&1; fi
  } | tr -d '\r' | tail -c 1400
}
post_log() { post "$(jq -nc --arg l "$(diag_text)" '{log:$l}')"; }
