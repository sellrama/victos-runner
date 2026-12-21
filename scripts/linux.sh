#!/usr/bin/env bash
# VictOS - Linux: desktop XFCE di Xvfb -> x11vnc (password) -> noVNC + Cloudflared (browser) dan bore.pub (aplikasi VNC).
set -uo pipefail
. "$(dirname "$0")/lib.sh"
linux_data_sources
linux_data_restore   # data tersimpan dari panel dipulihkan sebelum sesi dinyatakan siap

PW=$(gen_pw); echo "::add-mask::$PW"
sudo apt-get update -y
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  xfce4 xfce4-terminal dbus-x11 xvfb x11vnc novnc websockify fonts-dejavu-core jq
curl -fsSL -o cloudflared https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64
chmod +x cloudflared && sudo mv cloudflared /usr/local/bin/

export DISPLAY=:99
Xvfb :99 -screen 0 1920x1080x24 >/tmp/xvfb.log 2>&1 &
sleep 2
eval "$(dbus-launch --sh-syntax)"; export DBUS_SESSION_BUS_ADDRESS
startxfce4 >/tmp/xfce.log 2>&1 &
sleep 6

# Wallpaper VictOS: salin ke lokasi tetap, tulis ke semua properti backdrop xfdesktop, lalu muat ulang.
WP=/usr/share/backgrounds/victos.jpg
sudo mkdir -p /usr/share/backgrounds && sudo cp "$ASSETS/victos-desktop.jpg" "$WP" 2>/dev/null || WP="$ASSETS/victos-desktop.jpg"
set_wallpaper() {
  local p
  for p in $(xfconf-query -c xfce4-desktop -l 2>/dev/null | grep -E '/(last-image|image-path)$'); do
    xfconf-query -c xfce4-desktop -p "$p" -s "$WP" 2>/dev/null
  done
  for m in monitor0 monitorscreen monitorVNC-0 monitorXVFB-0 monitorXVFB; do
    xfconf-query -c xfce4-desktop -p "/backdrop/screen0/$m/workspace0/last-image" -n -t string -s "$WP" 2>/dev/null
    xfconf-query -c xfce4-desktop -p "/backdrop/screen0/$m/workspace0/image-style" -n -t int -s 5 2>/dev/null
  done
  xfdesktop --reload 2>/dev/null
}
set_wallpaper || true
x11vnc -storepasswd "$PW" /tmp/vncpass >/dev/null 2>&1
x11vnc -display :99 -forever -shared -rfbauth /tmp/vncpass -rfbport 5900 -localhost -quiet >/tmp/vnc.log 2>&1 &
websockify --heartbeat 25 --web=/usr/share/novnc 6080 localhost:5900 >/tmp/ws.log 2>&1 &
sleep 2
cloudflared tunnel --no-autoupdate --url http://localhost:6080 >/tmp/cf.log 2>&1 &

URL=""
for i in $(seq 1 40); do
  URL=$(grep -o 'https://[a-z0-9-]*\.trycloudflare\.com' /tmp/cf.log | head -1)
  [ -n "$URL" ] && break; sleep 2
done

WATCH=0
if start_bore 5900 "${VNC_PORT:-0}"; then WATCH=1; fi
if [ -z "$URL" ] && [ "$WATCH" = 0 ]; then post '{"status":"error","message":"tunnel gagal (cloudflared dan bore.pub)"}'; exit 1; fi

EXPIRES=$(( $(date +%s) + MIN*60 ))
CONN=null; [ "$WATCH" = 1 ] && CONN=$(conn_json vnc "" "$PW")
WEB=""; [ -n "$URL" ] && WEB="$URL/vnc.html?autoconnect=1&resize=scale&reconnect=1&reconnect_delay=1500&password=$PW"
MSG=""; [ "$WATCH" = 0 ] && MSG="Tunnel IP:port gagal, gunakan layar browser. ${TUNNEL_LOG:0:150}"
post "$(jq -nc --arg url "$WEB" --argjson exp "$EXPIRES" --argjson c "$CONN" --argjson cr "$(creds_json '' "$PW")" --arg m "$MSG" \
  '{status:"ready",expires_at:$exp,conn:$c,creds:$cr} + (if $url != "" then {url:$url} else {} end) + (if $m != "" then {message:$m} else {} end)')"
echo "Session ready"

LOOPN=0; post_log
while [ "$(date +%s)" -lt "$EXPIRES" ]; do
  LOOPN=$((LOOPN+1)); [ $((LOOPN % 6)) -eq 0 ] && post_log
  [ $((LOOPN % 60)) -eq 0 ] && linux_data_backup
  if [ "$WATCH" = 1 ] && ! bore_alive; then
    start_bore 5900 "${VNC_PORT:-0}" && post "$(jq -nc --argjson c "$(conn_json vnc "" "$PW")" '{conn:$c}')"
  fi
  sleep 5
done
linux_data_backup force
post_log
post '{"status":"ended"}'
