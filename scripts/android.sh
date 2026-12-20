#!/usr/bin/env bash
# VictOS - Android. Berjalan setelah emulator boot.
# Layar: scrcpy -> x11vnc (password) -> noVNC + Cloudflared (browser) dan bore.pub (aplikasi VNC).
# Perintah dari panel: poll (allowlist).
set -uo pipefail
. "$(dirname "$0")/lib.sh"

PW=$(gen_pw); echo "::add-mask::$PW"
export DISPLAY=:99
Xvfb :99 -screen 0 1080x2400x24 >/dev/null 2>&1 &
sleep 2
adb wait-for-device

# Wallpaper VictOS (best effort, tidak menggagalkan sesi): buka gambar lewat intent,
# lalu tekan tombol "Set wallpaper" lewat uiautomator.
set_android_wallpaper() {
  local img="$ASSETS/victos-mobile.jpg"
  [ -f "$img" ] || return 1
  adb shell 'while [ "$(getprop sys.boot_completed)" != 1 ]; do sleep 1; done' 2>/dev/null
  adb push "$img" /sdcard/Pictures/VictOS.jpg >/dev/null 2>&1
  adb shell am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d file:///sdcard/Pictures/VictOS.jpg >/dev/null 2>&1
  adb shell am start -a android.intent.action.ATTACH_DATA -d file:///sdcard/Pictures/VictOS.jpg -t image/jpeg \
    --grant-read-uri-permission >/dev/null 2>&1
  local i x y
  for i in 1 2 3 4 5 6; do
    sleep 3
    adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1
    adb pull /sdcard/ui.xml /tmp/ui.xml >/dev/null 2>&1 || continue
    read -r x y < <(python3 - <<'PY'
import re, sys
import xml.etree.ElementTree as ET
want = re.compile(r'(set|apply|atur|jadikan).*(wallpaper|latar)|home and lock|home screen|layar utama|^ok$|^set$', re.I)
try:
    for n in ET.parse('/tmp/ui.xml').iter('node'):
        t = (n.get('text') or n.get('content-desc') or '').strip()
        if t and want.search(t) and n.get('clickable') == 'true':
            a, b, c, d = map(int, re.findall(r'\d+', n.get('bounds')))
            print((a + c) // 2, (b + d) // 2); break
except Exception:
    pass
PY
)
    [ -n "${x:-}" ] && adb shell input tap "$x" "$y" && x=""
  done
  adb shell input keyevent 3 >/dev/null 2>&1
}
set_android_wallpaper || true
scrcpy --no-audio --max-fps 30 -b 6M --window-borderless >/tmp/scrcpy.log 2>&1 &
sleep 3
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

declare -A KC=([back]=4 [home]=3 [recents]=187 [vol_up]=24 [vol_down]=25 [power]=26 [enter]=66 [del]=67)
LOOPN=0; post_log
while [ "$(date +%s)" -lt "$EXPIRES" ]; do
  LOOPN=$((LOOPN+1)); [ $((LOOPN % 15)) -eq 0 ] && post_log
  # bore putus -> sambung ulang (port bisa berubah) dan kabari panel
  if [ "$WATCH" = 1 ] && ! bore_alive; then
    start_bore 5900 "${VNC_PORT:-0}" && post "$(jq -nc --argjson c "$(conn_json vnc "" "$PW")" '{conn:$c}')"
  fi
  RESP=$(curl -fsS -m 10 "$BASE/poll" -H "$AUTH" 2>/dev/null || echo '{"cmds":[]}')
  while IFS= read -r c; do
    [ -z "$c" ] && continue
    case "$(jq -r .type <<<"$c")" in
      key)  k=$(jq -r .key <<<"$c"); [ -n "${KC[$k]:-}" ] && adb shell input keyevent "${KC[$k]}" ;;
      text) t=$(jq -r .text <<<"$c" | tr ' ' '\n' | tr -cd '[:alnum:]._@\n-' | paste -sd'\001' | sed 's/\x01/%s/g')
            [ -n "$t" ] && adb shell input text "$t" ;;
      open_url) adb shell am start -a android.intent.action.VIEW -d "$(jq -r .url <<<"$c")" >/dev/null ;;
      install)  id=$(jq -r .apk <<<"$c" | tr -cd 'a-f0-9')
                if curl -fsS -m 300 "$BASE/apk/$id" -H "$AUTH" -o /tmp/in.apk && adb install -r -g /tmp/in.apk >/tmp/inst.log 2>&1
                then post '{"message":"APK terpasang"}'; else post '{"message":"APK gagal dipasang"}'; fi ;;
    esac
  done < <(jq -c '.cmds[]?' <<<"$RESP")
  sleep 2
done
post '{"status":"ended"}'
