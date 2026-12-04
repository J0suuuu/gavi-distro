#!/bin/bash
set -eu

install -d /etc/systemd/system /usr/local/bin

enable_svc() {
    local svc="$1"
    local target="${2:-multi-user.target}"
    local path=""
    for d in /etc/systemd/system /lib/systemd/system /usr/lib/systemd/system; do
        [ -f "$d/$svc" ] && { path="$d/$svc"; break; }
    done
    [ -z "$path" ] && { echo "AVISO: $svc no encontrado"; return 0; }
    mkdir -p "/etc/systemd/system/${target}.wants"
    ln -sf "$path" "/etc/systemd/system/${target}.wants/${svc}"
}

# Configuración persistente de cada equipo
install -d -m 0755 /etc/gavi
if [ ! -e /etc/gavi/pantalla.txt ]; then
    printf '%s\n' 'Pantalla 1' > /etc/gavi/pantalla.txt
fi

# Importa la configuración del medio live en cada arranque.
cat > /usr/local/bin/gavi-usb-config << 'PYEOF'
#!/usr/bin/python3
import os
import re
import stat
from pathlib import Path
from tempfile import NamedTemporaryFile

MEDIA = (Path("/cdrom"), Path("/run/live/medium"), Path("/isodevice"))
RUNTIME = Path("/run/gavi")
WIFI_PROFILE = Path("/run/NetworkManager/system-connections/gavi-usb.nmconnection")


def read_line(path):
    if not stat.S_ISREG(path.lstat().st_mode):
        raise ValueError("Se esperaba un archivo de texto normal")
    with path.open(encoding="utf-8-sig") as file:
        value = file.read(4097).rstrip("\r\n")
    if not value.strip() or len(value) > 4096 or any(ord(char) < 32 for char in value):
        raise ValueError("Se esperaba una sola línea de texto")
    return value


def write_file(path, content, mode):
    path.parent.mkdir(parents=True, exist_ok=True)
    with NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as file:
        temporary = Path(file.name)
        try:
            file.write(content)
            file.flush()
            temporary.chmod(mode)
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def wifi_profile(ssid, password):
    encoded_ssid = ssid.encode("utf-8")
    if len(encoded_ssid) > 32:
        raise ValueError("SSID demasiado largo")
    if not (8 <= len(password.encode("utf-8")) <= 63 or re.fullmatch(r"[0-9a-fA-F]{64}", password)):
        raise ValueError("Clave WPA fuera de rango")
    ssid_bytes = "".join(f"{byte};" for byte in encoded_ssid)
    psk = password.replace("\\", "\\\\").replace(" ", "\\s")
    return f"""[connection]
id=Gavi USB WiFi
uuid=14d66ac8-549d-46c1-8c7c-de322dae0d1e
type=wifi
autoconnect=true
autoconnect-priority=100
autoconnect-retries=0

[wifi]
mode=infrastructure
ssid={ssid_bytes}

[wifi-security]
key-mgmt=wpa-psk
psk={psk}

[ipv4]
method=auto

[ipv6]
method=auto
"""


def main():
    directory = next(
        (medium / "gavi" for medium in MEDIA
         if os.path.ismount(medium) and (medium / "gavi").is_dir()
         and not (medium / "gavi").is_symlink()),
        None,
    )
    live = "boot=casper" in Path("/proc/cmdline").read_text().split()
    if directory is not None:
        apply_config(directory, live)
        return
    if not live and Path("/etc/gavi/imported").exists():
        return
    if not live:
        import subprocess
        from tempfile import TemporaryDirectory
        subprocess.run(["udevadm", "settle", "--timeout=10"])
        for device in Path("/dev/disk/by-id").glob("usb-*"):
            with TemporaryDirectory(dir="/run") as mount:
                result = subprocess.run(["mount", "-o", "ro,nodev,nosuid,noexec", device, mount])
                if result.returncode:
                    continue
                try:
                    folder = Path(mount) / "gavi"
                    if folder.is_dir() and not folder.is_symlink() and (folder / "pantalla.txt").is_file():
                        apply_config(folder, False)
                        return
                finally:
                    subprocess.run(["umount", mount], check=True)

    defaults = Path("/usr/share/gavi/defaults")
    if defaults.is_dir() and (live or not Path("/etc/NetworkManager/system-connections/gavi-usb.nmconnection").exists()):
        apply_config(defaults, live)

def apply_config(directory, live):
    print(f"Gavi: configuración desde {directory}")
    defaults = Path("/usr/share/gavi/defaults")
    def supplied(name):
        path = directory / name
        return path.exists() and path.lstat().st_size > 0
    target = RUNTIME if live else Path("/etc/gavi")
    profile = WIFI_PROFILE if live else Path("/etc/NetworkManager/system-connections") / WIFI_PROFILE.name
    screen_ok = False
    try:
        source = directory if supplied("pantalla.txt") else defaults
        screen = read_line(source / "pantalla.txt").strip()
        write_file(target / "pantalla.txt", screen + "\n", 0o644)
        screen_ok = True
    except FileNotFoundError:
        pass
    except (OSError, ValueError):
        print("Gavi USB: revisa pantalla.txt; se usará la configuración local.")

    try:
        source = directory if supplied("wifi-nombre.txt") or supplied("wifi-clave.txt") else defaults
        ssid = read_line(source / "wifi-nombre.txt")
        password = read_line(source / "wifi-clave.txt")
        write_file(profile, wifi_profile(ssid, password), 0o600)
        print("Gavi: perfil Wi-Fi preparado para NetworkManager")
        if screen_ok and not live and directory != defaults:
            write_file(target / "imported", "ok\n", 0o600)
    except FileNotFoundError:
        if (directory / "wifi-nombre.txt").exists() or (directory / "wifi-clave.txt").exists():
            print("Gavi USB: configura los dos archivos de Wi-Fi.")
    except (OSError, ValueError):
        print("Gavi USB: revisa los archivos de Wi-Fi.")


if __name__ == "__main__":
    main()
PYEOF
chmod 0755 /usr/local/bin/gavi-usb-config

cat > /etc/systemd/system/gavi-usb-config.service << 'EOF'
[Unit]
Description=Importa configuración Gavi del USB live
After=local-fs.target systemd-udevd.service
Before=NetworkManager.service linuxlive-kiosk.service reboot-agent.service gavi-net-watchdog.service keep-displays-1080p.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/gavi-usb-config
RemainAfterExit=yes
EOF
enable_svc gavi-usb-config.service NetworkManager.service
enable_svc gavi-usb-config.service linuxlive-kiosk.service
enable_svc gavi-usb-config.service reboot-agent.service

cat > /usr/local/bin/gavi-screen << 'PYEOF'
#!/usr/bin/python3
import argparse
import json
from pathlib import Path
from urllib.parse import urlencode

SCREEN_PATH = Path("/etc/gavi/pantalla.txt")
USB_SCREEN_PATH = Path("/run/gavi/pantalla.txt")
HOME_URL = "https://gaviburger.com/index.php"

def read_screen(path):
    screen = path.read_text(encoding="utf-8").strip()
    if not screen or len(screen.splitlines()) != 1:
        raise ValueError(f"{path}: escribe un nombre de pantalla en una sola línea")
    return screen

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("name", "url", "firefox"))
    args = parser.parse_args()
    try:
        screen = read_screen(USB_SCREEN_PATH)
    except FileNotFoundError:
        screen = read_screen(SCREEN_PATH)
    url = f"{HOME_URL}?{urlencode({'screen': screen})}"
    if args.mode == "name":
        print(screen)
    elif args.mode == "url":
        print(url)
    else:
        directory = Path("/var/lib/flatpak/extension/org.mozilla.firefox.systemconfig")
        for arch in sorted(directory.iterdir()) if directory.is_dir() else ():
            policy = arch / "stable/policies/policies.json"
            if policy.is_file():
                data = json.loads(policy.read_text(encoding="utf-8"))
                policies = data.setdefault("policies", {})
                policies.setdefault("Preferences", {})["browser.sessionstore.resume_from_crash"] = {
                    "Value": False, "Status": "locked"
                }
                policies["Homepage"] = {
                    "URL": url, "Locked": True, "StartPage": "homepage"
                }
                updated = json.dumps(data, ensure_ascii=False, indent=2) + "\n"
                if updated != policy.read_text(encoding="utf-8"):
                    temporary = policy.with_suffix(".tmp")
                    temporary.write_text(updated, encoding="utf-8")
                    temporary.chmod(0o644)
                    temporary.replace(policy)
                return
        raise FileNotFoundError("No se encontró la política de Firefox Flatpak")

if __name__ == "__main__":
    main()
PYEOF
chmod 0755 /usr/local/bin/gavi-screen

# ============================================================
# 2. LÍMITE DE CPU
# ============================================================
cat > /etc/systemd/system/gavi-cpu-limit.service << 'EOF'
[Unit]
Description=Gavi Burger - limite CPU intel_pstate
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'if [ -f /sys/devices/system/cpu/intel_pstate/max_perf_pct ]; then echo 65 > /sys/devices/system/cpu/intel_pstate/max_perf_pct; fi'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
enable_svc gavi-cpu-limit.service

# ============================================================
# 3. SSH
# ============================================================
enable_svc ssh.service


# ============================================================
# 5. AGENTE DE REINICIO
# ============================================================
cat > /usr/local/bin/reboot-agent.py << 'PYEOF'
#!/usr/bin/env python3
import json, time, os, sys, subprocess
import urllib.request, urllib.parse

API = "https://gaviburger.com/api.php"
SCREEN = subprocess.check_output(["/usr/local/bin/gavi-screen", "name"], text=True).strip()
STATE_FILE = "/var/lib/reboot-agent-state"
BOOT_FILE = "/var/lib/reboot-agent-boot"

def log(m): print(f"[reboot-agent] {m}", flush=True)

def api(action):
    q = urllib.parse.urlencode({"action": action, "screen": SCREEN})
    req = urllib.request.Request(API + "?" + q + "&_=" + str(time.time_ns()), headers={"User-Agent": "RebootAgent/1.0", "Cache-Control": "no-cache"})
    with urllib.request.urlopen(req, timeout=15) as r:
        return json.loads(r.read().decode())

def last():
    try:
        return open(STATE_FILE).read().strip() if os.path.exists(STATE_FILE) else None
    except Exception:
        return None

def save(v):
    try:
        open(STATE_FILE, "w").write(str(v))
    except Exception as e:
        log(f"error guardando estado: {e}")

def force_reboot():
    log("=== INICIANDO SECUENCIA DE REINICIO ===")
    subprocess.run(["systemd-run", "--on-active=7s", "systemctl", "reboot", "-i"], check=True)


boot_ts = str(int(time.time()))
try:
    prev_boot = open(BOOT_FILE).read().strip() if os.path.exists(BOOT_FILE) else "0"
    open(BOOT_FILE, "w").write(boot_ts)
    log(f"Boot detectado: {boot_ts} (anterior: {prev_boot})")
    try:
        if int(boot_ts) - int(prev_boot) < 10:
            log("Posible bucle detectado, esperando 60s..."); time.sleep(60)
    except Exception: pass
except Exception: pass

log(f"Arrancando agente para pantalla: '{SCREEN}'")
while True:
    try:
        try:
            api("ping_reboot")
        except Exception as exc:
            log(f"Ping fallido: {exc}")
        s = api("get_reboot")
        pend = s.get("pending", False); rat = s.get("requested_at")
        log(f"Estado API -> pending={pend}, requested_at={rat}")
        if pend and rat and str(rat) != str(last()):
            log(f"¡NUEVA ORDEN! ({rat}). Cancelando y reiniciando...")
            force_reboot()
            save(rat)
            try:
                q = urllib.parse.urlencode({"action": "cancel_reboot", "screen": SCREEN})
                req = urllib.request.Request(API + "?" + q + "&_=" + str(time.time_ns()), headers={"User-Agent": "RebootAgent/1.0", "Cache-Control": "no-cache"})
                with urllib.request.urlopen(req, timeout=5) as r: log(f"cancel_reboot: {r.read().decode()}")
            except Exception as e: log(f"Error cancelando: {e}")
            time.sleep(30)
    except Exception as e:
        log(f"error de conexion: {e}")
    time.sleep(5)
PYEOF
chmod +x /usr/local/bin/reboot-agent.py

cat > /etc/systemd/system/reboot-agent.service << 'EOF'
[Unit]
Description=Gavi Burger Reboot Agent
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/bin/reboot-agent.py
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
enable_svc reboot-agent.service

# ============================================================
# 6. REINICIO DEL KIOSCO AL RECUPERAR RED Y CADA DOS HORAS
# ============================================================
# Limpieza por si quedara el servicio viejo de alguna build anterior
rm -f /etc/systemd/system/graphical.target.wants/firefox-refresh.service
rm -f /etc/systemd/system/firefox-refresh.service

cat > /usr/local/bin/gavi-net-watchdog.sh << 'EOF'
#!/bin/bash
SITE=$(/usr/local/bin/gavi-screen url) || exit 1
last="unknown"
next_refresh=$((SECONDS + 7200))

while true; do
    if curl -fsS -o /dev/null -m 6 "$SITE"; then net=up; else net=down; fi

    if [ "$net" = up ] && { [ "$last" = down ] || [ "$SECONDS" -ge "$next_refresh" ]; }; then
        if systemctl try-restart linuxlive-kiosk.service; then
            next_refresh=$((SECONDS + 7200))
        else
            net=down
        fi
    fi

    last="$net"
    sleep 30
done
EOF
chmod +x /usr/local/bin/gavi-net-watchdog.sh

cat > /etc/systemd/system/gavi-net-watchdog.service << 'EOF'
[Unit]
Description=Gavi network watchdog (sesion limpia + recovery de red)
After=network-online.target linuxlive-kiosk.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/gavi-net-watchdog.sh
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
enable_svc gavi-net-watchdog.service multi-user.target

# ============================================================
# 7. PANTALLAS 1080p + ROTACIÓN DINÁMICA DESDE JSON (CADA 60s)
# ============================================================
cat > /usr/local/bin/gavi-mutter.py << 'PYEOF'
import sys
from gi.repository import Gio, GLib

rotation = {"normal": 0, "90": 1, "180": 2, "270": 3}[sys.argv[1]]
name = "org.gnome.Mutter.DisplayConfig"
bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)

def call(method, args):
    return bus.call_sync(name, "/org/gnome/Mutter/DisplayConfig", name,
                         method, args, None, Gio.DBusCallFlags.NONE, 10000, None).unpack()

serial, monitors, logical, props = call("GetCurrentState", None)
modes = {spec[0]: next((m for m in available if m[-1].get("is-current")), None)
         for spec, available, _ in monitors}
if any(group[3] != rotation for group in logical):
    layout = []
    x = 0
    for _, _, scale, _, primary, specs, _ in sorted(logical, key=lambda g: g[:2]):
        outputs = [(spec[0], modes[spec[0]][0], {}) for spec in specs]
        layout.append((x, 0, scale, rotation, primary, outputs))
        mode = modes[specs[0][0]]
        width = mode[2] if rotation % 2 else mode[1]
        x += round(width / scale) if props.get("layout-mode", 1) == 1 else width
    call("ApplyMonitorsConfig", GLib.Variant("(uua(iiduba(ssa{sv}))a{sv})",
                                             (serial, 1, layout, {})))
PYEOF

cat > /usr/local/bin/keep-displays-1080p.sh << 'EOF'
#!/bin/bash
KUSER=linuxlive-kiosk

get_rotation() {
    python3 -c '
import urllib.request, json, sys
screen_name = sys.argv[1] if len(sys.argv) > 1 else "default"
try:
    with urllib.request.urlopen("https://gaviburger.com/orientacion.json", timeout=5) as r:
        data = json.loads(r.read().decode())
    data = {k.strip().casefold(): v for k, v in data.items()}
    o = data.get(screen_name.strip().casefold(), data.get("default", "normal")).lower().strip()
    if o in ["vertical","90"]: print("90")
    elif o in ["invertida","180"]: print("180")
    elif o in ["izquierda"]: print("90")
    elif o in ["derecha","270"]: print("270")
    else: print("normal")
except Exception as exc: sys.exit(str(exc))
' "$1"
}

while true; do
    if id "$KUSER" >/dev/null 2>&1; then
        XRD=/run/user/$(id -u "$KUSER")
        for socket in "$XRD"/wayland-*; do
            [ -S "$socket" ] || continue
            WLD=${socket##*/}
            break
        done
        if [ -z "${WLD:-}" ] || [ ! -S "$XRD/$WLD" ]; then
            unset WLD
            sleep 10
            continue
        fi
        SCREEN_NAME=$(/usr/local/bin/gavi-screen name) || exit 1
        if new_rotation=$(get_rotation "$SCREEN_NAME"); then
            ROTATION=$new_rotation
        fi
        if [ -z "${ROTATION:-}" ]; then
            sleep 10
            continue
        fi
        echo "$SCREEN_NAME: rotación $ROTATION"
        if pgrep -u "$KUSER" -x gnome-shell >/dev/null; then
            runuser -u "$KUSER" -- env XDG_RUNTIME_DIR="$XRD" DBUS_SESSION_BUS_ADDRESS="unix:path=$XRD/bus" /usr/bin/python3 /usr/local/bin/gavi-mutter.py "$ROTATION"
            sleep 60
            continue
        fi
        for connector in /sys/class/drm/card*-HDMI-A-*/status; do
            [ -r "$connector" ] && read -r status < "$connector" && [ "$status" = connected ] || continue
            output=${connector%/status}
            output=${output#*/card}
            output=${output#*-}
            timeout 10s runuser -u "$KUSER" -- env XDG_RUNTIME_DIR="$XRD" WAYLAND_DISPLAY="$WLD" \
                wlr-randr --output "$output" --mode 1920x1080 --pos 0,0 --transform "$ROTATION" ||
                timeout 10s runuser -u "$KUSER" -- env XDG_RUNTIME_DIR="$XRD" WAYLAND_DISPLAY="$WLD" \
                    wlr-randr --output "$output" --transform "$ROTATION"
        done
    fi
    sleep 60
done
EOF
chmod +x /usr/local/bin/keep-displays-1080p.sh

cat > /etc/systemd/system/keep-displays-1080p.service << 'EOF'
[Unit]
Description=Keep displays at 1080p with dynamic rotation (continuous)
After=linuxlive-kiosk.service

[Service]
Type=simple
ExecStart=/usr/local/bin/keep-displays-1080p.sh
Restart=always
RestartSec=10

[Install]
WantedBy=graphical.target
EOF
enable_svc keep-displays-1080p.service graphical.target

# Aplica la política antes del arranque inicial y de cada reinicio del kiosco.
install -d /etc/systemd/system/linuxlive-kiosk.service.d
cat > /etc/systemd/system/linuxlive-kiosk.service.d/10-gavi-firefox.conf << 'EOF'
[Service]
ExecStartPre=+/usr/local/bin/gavi-screen firefox
EOF

# ============================================================
# 9. SUPRIMIR PROMPT "REMOVE INSTALLATION MEDIUM" via drop-in
# ============================================================
mkdir -p /etc/systemd/system/casper.service.d
cat > /etc/systemd/system/casper.service.d/override.conf << 'EOF'
[Service]
StandardInput=null
StandardOutput=journal
StandardError=journal
EOF

mkdir -p /etc/systemd/system/systemd-logind.service.d
cat > /etc/systemd/system/systemd-logind.service.d/reboot.conf << 'EOF'
[Service]
Environment=SYSTEMD_LOG_LEVEL=info
EOF

# ============================================================
# 10. WATCHDOG DE PANTALLA NEGRA (reinicia si se queda colgada)
# ============================================================
cat > /usr/local/bin/kiosk-watchdog.sh << 'WDEOF'
#!/usr/bin/env bash
# kiosk-watchdog: reinicia si la pantalla se queda del color "malo" (negro por defecto)
# en dos capturas seguidas separadas INTERVALO segundos.
#   --test     : 1 captura, dice el % y si reiniciaria
#   --colores  : lista los colores de la pantalla
set -uo pipefail
export HOME="${HOME:-/root}"        # systemd NO define HOME: sin esto el servicio muere

INTERVALO="${INTERVALO:-120}"
UMBRAL="${UMBRAL:-99.0}"
FUZZ="${FUZZ:-5}"
COLOR="${COLOR:-#000000}"
GRACIA="${GRACIA:-240}"
MIN_UPTIME="${MIN_UPTIME:-600}"
SIMULAR="${SIMULAR:-0}"
CADA="${CADA:-10}"
[ "$CADA" -ge 1 ] 2>/dev/null || CADA=10
MODO="${1:-loop}"

DIR=$(mktemp -d /run/kiosk-watchdog.XXXXXXXX) || exit 1
trap 'rm -rf -- "$DIR"' EXIT
log(){ printf '%s %s\n' "$(date '+%F %T')" "$*"; }

if command -v magick >/dev/null 2>&1; then IM=(magick); IMI=(magick import)
elif command -v convert >/dev/null 2>&1; then IM=(convert); IMI=(import)
else log "FALTA ImageMagick"; exit 1; fi

entorno(){
  local s t uid f d
  if systemctl is-active --quiet linuxlive-kiosk.service && uid=$(id -u linuxlive-kiosk); then
    STYPE=wayland
    export XDG_RUNTIME_DIR="/run/user/$uid"
    return 0
  fi
  SID=""; STYPE=""
  for s in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{print $1}'); do
    [ "$(loginctl show-session "$s" -p Remote --value 2>/dev/null)" = "no" ] || continue
    [ "$(loginctl show-session "$s" -p Class  --value 2>/dev/null)" = "user" ] || continue
    t="$(loginctl show-session "$s" -p Type --value 2>/dev/null)"
    case "$t" in x11|wayland) SID="$s"; STYPE="$t"; break ;; esac
  done
  [ -n "$SID" ] || return 1
  uid="$(loginctl show-session "$SID" -p User --value)"
  d="$(loginctl show-session "$SID" -p Display --value)"
  export XDG_RUNTIME_DIR="/run/user/$uid"
  export DISPLAY="${d:-:0}"
  for f in "/run/user/$uid/gdm/Xauthority" /run/user/$uid/.mutter-Xwaylandauth.* "$HOME/.Xauthority"; do
    [ -r "$f" ] && export XAUTHORITY="$f" && break
  done
  return 0
}

captura(){
  local OUT="$1" socket
  rm -f "$OUT"
  if [ "$STYPE" = wayland ]; then
    for socket in "$XDG_RUNTIME_DIR"/wayland-*; do
      [ -S "$socket" ] || continue
      WAYLAND_DISPLAY="${socket##*/}" timeout 20s grim "$OUT" >/dev/null 2>&1 && [ -s "$OUT" ] && return 0
      rm -f "$OUT"
    done
    return 1
  fi
  timeout 20s scrot -o "$OUT" >/dev/null 2>&1 && [ -s "$OUT" ] && return 0
  timeout 20s "${IMI[@]}" -window root "$OUT" >/dev/null 2>&1 && [ -s "$OUT" ] && return 0
  return 1
}

medir(){
  local p
  captura "$1" || return 1
  p="$("${IM[@]}" "$1" -fuzz ${FUZZ}% +transparent "$COLOR" -alpha extract -format '%[fx:mean*100]' info: 2>/dev/null)" || return 1
  [ -n "$p" ] || return 1
  echo "$p"
}
supera(){ awk -v p="$1" -v u="$UMBRAL" 'BEGIN{exit !(p>=u)}'; }

if [ "$MODO" = "--colores" ]; then
  entorno || { echo "No hay sesion grafica local."; exit 1; }
  captura "$DIR/colores.png" || { echo "Captura fallida."; exit 2; }
  T="$("${IM[@]}" "$DIR/colores.png" -format '%[fx:w*h]' info:)"
  echo "== TOP 10 colores exactos =="
  "${IM[@]}" "$DIR/colores.png" -alpha off -depth 8 -format %c histogram:info:- \
   | sed 's/^ *//' | sort -rn | head -10 \
   | awk -v t="$T" '{c=$1+0; sub(/^[^:]*:[ ]*/,""); printf "%10d %6.2f%%  %s\n", c, c*100/t, $0}'
  echo "== 8 dominantes =="
  "${IM[@]}" "$DIR/colores.png" -alpha off -resize 200x200! -colors 8 -depth 8 -format %c histogram:info:- \
   | sed 's/^ *//' | sort -rn \
   | awk '{c=$1+0; sub(/^[^:]*:[ ]*/,""); printf "%10d %6.2f%%  %s\n", c, c*100/40000, $0}'
  exit 0
fi

if [ "$MODO" = "--test" ] || [ "$MODO" = "test" ]; then
  entorno || { echo "No hay sesion grafica local."; exit 1; }
  P="$(medir "$DIR/test.png")" || { echo "Captura fallida."; exit 2; }
  echo "Pixeles ${COLOR}: ${P}%   (umbral: ${UMBRAL}%)"
  if supera "$P"; then echo "VEREDICTO: MALA -> reiniciaria"; else echo "VEREDICTO: normal -> NO reinicia"; fi
  exit 0
fi

log "=== watchdog iniciado | color ${COLOR} | umbral ${UMBRAL}% | intervalo ${INTERVALO}s | simular=${SIMULAR} ==="
sleep "$GRACIA"
N=0
while :; do
  entorno || { log "Sin sesion grafica; reintento en 30s"; sleep 30; continue; }
  if ! P1="$(medir "$DIR/1.png")"; then log "Captura 1 fallida (no reinicio)"; sleep "$INTERVALO"; continue; fi
  if supera "$P1"; then
    log "AVISO: pantalla ${COLOR} (${P1}%). Recompruebo en ${INTERVALO}s..."
    sleep "$INTERVALO"
    if entorno && P2="$(medir "$DIR/2.png")" && supera "$P2"; then
      UP=$(awk '{print int($1)}' /proc/uptime)
      if [ "$UP" -lt "$MIN_UPTIME" ]; then
        log "Mala (${P2}%) pero uptime ${UP}s < ${MIN_UPTIME}s -> NO reinicio (anti-bucle)"
      elif [ "$SIMULAR" = "1" ]; then
        log "SIMULACION: reiniciaria ahora (${P1}% / ${P2}%)"
      else
        log "CONFIRMADO (${P1}% / ${P2}%) -> REINICIANDO"
        sync
        systemctl reboot -i
        sleep 120
      fi
    else
      log "Segunda captura normal o fallida (${P2:-fallo}) -> no reinicio"
    fi
  else
    N=$((N+1)); [ $((N%CADA)) -eq 0 ] && log "OK (${P1}% ${COLOR})"
  fi
  sleep "$INTERVALO"
done
WDEOF
chmod +x /usr/local/bin/kiosk-watchdog.sh

cat > /etc/systemd/system/kiosk-watchdog.service << 'EOF'
[Unit]
Description=Gavi Burger - watchdog de pantalla negra (reinicia si se queda colgada)
After=linuxlive-kiosk.service
PartOf=linuxlive-kiosk.service

[Service]
Type=simple
ExecStart=/usr/local/bin/kiosk-watchdog.sh
Restart=always
RestartSec=30
Nice=10
Environment=HOME=/root
Environment=COLOR="#000000"
Environment=UMBRAL=99.0
Environment=INTERVALO=120
Environment=GRACIA=240
Environment=MIN_UPTIME=600

[Install]
WantedBy=linuxlive-kiosk.service
EOF
enable_svc kiosk-watchdog.service linuxlive-kiosk.service

echo "build.sh completado correctamente"
exit 0
