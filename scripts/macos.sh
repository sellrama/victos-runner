#!/usr/bin/env bash
# VictOS - macOS (eksperimental): aktifkan Screen Sharing/VNC bawaan, buat user admin baru, buka lewat bore.pub.
# Runner macOS tidak punya display fisik, jadi gambar bisa kosong/hitam. Login pakai username + password dari panel.
set -uo pipefail
. "$(dirname "$0")/lib.sh"

command -v jq >/dev/null 2>&1 || brew install jq
PW=$(gen_pw); echo "::add-mask::$PW"
MACUSER="victos"

sudo sysadminctl -addUser "$MACUSER" -fullName "VictOS" -password "$PW" -admin >/tmp/adduser.log 2>&1 || cat /tmp/adduser.log

K=/System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/Resources/kickstart
sudo "$K" -activate -configure -allowAccessFor -allUsers -privs -all -clientopts -setmenuextra -menuextra yes >/tmp/kickstart.log 2>&1 || true
sudo "$K" -configure -clientopts -setvnclegacy -vnclegacy yes -clientopts -setvncpw -vncpw "$PW" -restart -agent >>/tmp/kickstart.log 2>&1 || true
cat /tmp/kickstart.log

# Cara yang terbukti di runner hosted: tulis password VNC legacy (VNCSettings.txt) lalu muat daemon screensharing.
VNCENC=$(printf '%s' "$PW" | perl -we 'BEGIN { @k = unpack "C*", pack "H*", "1734516E8BA8C5E2FF1C39567390ADCA" }; $_ = <>; chomp; s/^(.{8}).*/$1/; @p = unpack "C*", $_; foreach (@k) { printf "%02X", $_ ^ (shift @p || 0) }; print "\n"')
echo "$VNCENC" | sudo tee /Library/Preferences/com.apple.VNCSettings.txt >/dev/null
sudo "$K" -configure -access -on -users "$MACUSER" -privs -all -restart -agent >>/tmp/kickstart.log 2>&1 || true
sudo launchctl load -w /System/Library/LaunchDaemons/com.apple.screensharing.plist >>/tmp/kickstart.log 2>&1 || \
  sudo launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.screensharing.plist >>/tmp/kickstart.log 2>&1 || true

# Izin Screen Recording dan Accessibility untuk agen Screen Sharing. Tanpa ini VNC bawaan macOS menampilkan layar hitam.
TCC="/Library/Application Support/com.apple.TCC/TCC.db"; TCCERR=""
for svc in kTCCServiceScreenCapture kTCCServiceAccessibility kTCCServicePostEvent kTCCServiceListenEvent; do
  for cl in com.apple.screensharing.agent com.apple.screensharing.MessagesAgent com.apple.RemoteDesktop com.apple.RemoteDesktop.agent com.apple.ScreenSharing \
            /System/Library/CoreServices/RemoteManagement/screensharingd /System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/MacOS/ARDAgent; do
    ct=0; case "$cl" in /*) ct=1 ;; esac
    out=$(sudo sqlite3 "$TCC" "INSERT OR REPLACE INTO access (service,client,client_type,auth_value,auth_reason,auth_version,indirect_object_identifier,flags,last_modified) VALUES ('$svc','$cl',$ct,2,4,1,'UNUSED',0,strftime('%s','now'));" 2>&1) || { [ -z "$TCCERR" ] && TCCERR="$(echo "$out" | head -1 | cut -c1-90)"; }
  done
done
# Reload agent dengan launchctl kickstart (lebih andal daripada killall saja di macOS 15/26), lalu restart ARD agent.
sudo launchctl kickstart -k system/com.apple.screensharing >>/tmp/kickstart.log 2>&1 || true
sudo killall screensharingd ScreensharingAgent >/dev/null 2>&1 || true
sudo "$K" -restart -agent >>/tmp/kickstart.log 2>&1 || true

VMRES="/Library/Application Support/VMware Tools/vmware-resolutionSet"
[ -x "$VMRES" ] && "$VMRES" 1920 1080 || true

# Cegah layar mati atau terkunci (penyebab umum layar hitam), lalu bangunkan display.
sudo pmset -a displaysleep 0 sleep 0 disablesleep 1 >/dev/null 2>&1 || true
nohup caffeinate -dimsu >/dev/null 2>&1 &
caffeinate -u -t 3 >/dev/null 2>&1 || true
defaults -currentHost write com.apple.screensaver idleTime 0 >/dev/null 2>&1 || true
sudo defaults write /Library/Preferences/com.apple.screensaver loginWindowIdleTime 0 >/dev/null 2>&1 || true
sudo killall ScreenSaverEngine >/dev/null 2>&1 || true

diag_extra() {
  echo "console user: $(stat -f%Su /dev/console 2>/dev/null)"
  if screencapture -x /tmp/s.png 2>/dev/null; then echo "screencapture: $(stat -f%z /tmp/s.png) byte (kecil berarti hitam)"; else echo "screencapture gagal"; fi
  system_profiler SPDisplaysDataType 2>/dev/null | grep -E "Resolution|Display Type|Online|Main Display" | head -4 | tr -s ' ' | tr '\n' ';'
  echo; echo "tcc: ${TCCERR:-ok}"; echo "5900: $(nc -z 127.0.0.1 5900 && echo terbuka || echo tertutup)"
}

# Wallpaper VictOS (best effort): runner dan akun victos.
WPDIR="/Users/Shared/VictOS"; sudo mkdir -p "$WPDIR" && sudo cp "$ASSETS/victos-desktop.jpg" "$WPDIR/victos.jpg" && sudo chmod -R a+rX "$WPDIR"
osascript -e 'tell application "System Events" to tell every desktop to set picture to "/Users/Shared/VictOS/victos.jpg"' >/dev/null 2>&1 || true
sudo -u "$MACUSER" osascript -e 'tell application "System Events" to tell every desktop to set picture to "/Users/Shared/VictOS/victos.jpg"' >/dev/null 2>&1 || true

UP=0
for i in $(seq 1 40); do nc -z 127.0.0.1 5900 && { UP=1; break; }; sleep 1; done
[ "$UP" = 0 ] && { post "$(jq -nc --argjson cr "$(creds_json "$MACUSER" "$PW")" --arg m "Screen Sharing macOS tidak aktif (port 5900 tertutup). $(tail -c 120 /tmp/kickstart.log | tr '\n' ' ')" '{status:"error",message:$m,creds:$cr}')"; exit 1; }

WATCH=0; start_bore 5900 "${VNC_PORT:-0}" && WATCH=1
WEBURL=""; start_web 5900 || true
if [ "$WATCH" = 0 ] && [ -z "$WEBURL" ]; then
  post "$(jq -nc --arg m "semua tunnel gagal. ${TUNNEL_LOG:0:150}" '{status:"error",message:$m}')"; exit 1
fi


# Pratinjau layar (tanpa kontrol) sebagai cadangan bila VNC bawaan tetap hitam: tangkapan layar tiap detik, disajikan lewat server noVNC yang sama.
if [ -n "$WEBURL" ]; then
  cat > "$HOME/novnc/shot.html" <<'HTML'
<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>VictOS preview</title>
<body style="margin:0;background:#000"><img id="i" alt="" style="width:100%;height:100vh;object-fit:contain">
<script>var i=document.getElementById('i');function t(){i.src='shot.jpg?'+Date.now()}i.onload=function(){setTimeout(t,800)};i.onerror=function(){setTimeout(t,2000)};t()</script>
HTML
  ( while true; do
      screencapture -x -t jpg "$HOME/novnc/shot.tmp.jpg" 2>/dev/null && sips -Z 1440 "$HOME/novnc/shot.tmp.jpg" >/dev/null 2>&1 && mv -f "$HOME/novnc/shot.tmp.jpg" "$HOME/novnc/shot.jpg"
      sleep 1
    done ) >/dev/null 2>&1 &
fi

EXPIRES=$(( $(date +%s) + MIN*60 ))
CONN=null; [ "$WATCH" = 1 ] && CONN=$(conn_json vnc "$MACUSER" "$PW")
WEB=""; [ -n "$WEBURL" ] && WEB="$WEBURL/vnc.html?autoconnect=1&resize=scale&reconnect=1&reconnect_delay=1500&password=$PW"
post "$(jq -nc --arg url "$WEB" --argjson exp "$EXPIRES" --argjson c "$CONN" --argjson cr "$(creds_json "$MACUSER" "$PW")" --arg m "macOS eksperimental, layar bisa kosong. ${WEBLOG:0:80} ${TUNNEL_LOG:0:100}" \
  '{status:"ready",expires_at:$exp,conn:$c,creds:$cr,message:$m} + (if $url != "" then {url:$url} else {} end)')"
echo "Session ready"

LOOPN=0; post_log
while [ "$(date +%s)" -lt "$EXPIRES" ]; do
  LOOPN=$((LOOPN+1)); [ $((LOOPN % 6)) -eq 0 ] && post_log
  if [ "$WATCH" = 1 ] && ! bore_alive; then
    start_bore 5900 "${VNC_PORT:-0}" && post "$(jq -nc --argjson c "$(conn_json vnc "$MACUSER" "$PW")" '{conn:$c}')"
  fi
  sleep 5
done
post '{"status":"ended"}'
