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

# Hora peninsular española y reinicio diario.
ln -sfn /usr/share/zoneinfo/Europe/Madrid /etc/localtime
printf '%s\n' 'Europe/Madrid' > /etc/timezone
enable_svc systemd-timesyncd.service

cat > /etc/systemd/system/gavi-daily-reboot.service << 'EOF'
[Unit]
Description=Reinicio diario de Gavi Burger

[Service]
Type=oneshot
Environment=TZ=Europe/Madrid
# Si NTP adelanta el reloj y se salta las 08:00, omite ese reinicio.
ExecCondition=/bin/sh -c 'test "$(/usr/bin/date +%%H:%%M)" = 08:00'
ExecStart=/usr/bin/systemctl --no-block reboot
EOF

cat > /etc/systemd/system/gavi-daily-reboot.timer << 'EOF'
[Unit]
Description=Reinicio diario a las 08:00 (hora peninsular española)

[Timer]
OnCalendar=*-*-* 08:00:00 Europe/Madrid
AccuracySec=1s
Persistent=false
WakeSystem=false

[Install]
WantedBy=timers.target
EOF
enable_svc gavi-daily-reboot.timer timers.target

# Configuración persistente de cada equipo
install -d -m 0755 /etc/gavi
if [ ! -e /etc/gavi/pantalla.txt ]; then
    if [ -s /usr/share/gavi/defaults/pantalla.txt ]; then
        install -m 0644 /usr/share/gavi/defaults/pantalla.txt /etc/gavi/pantalla.txt
    else
        printf '%s\n' 'Pantalla 1' > /etc/gavi/pantalla.txt
    fi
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
    file = NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False)
    temporary = Path(file.name)
    try:
        with file:
            file.write(content)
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
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument("--install", nargs=2, type=Path, metavar=("MEDIO", "DESTINO"))
    args = parser.parse_args()
    if args.install:
        medium, root = args.install
        directory = medium / "gavi"
        if directory.is_dir() and not directory.is_symlink():
            apply_config(directory, False, root=root, use_defaults=False)
        return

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

def apply_config(directory, live, root=Path("/"), use_defaults=True):
    print(f"Gavi: configuración desde {directory}")
    defaults = Path("/usr/share/gavi/defaults")
    def supplied(name):
        path = directory / name
        return path.exists() and path.lstat().st_size > 0
    target = RUNTIME if live else root / "etc/gavi"
    profile = WIFI_PROFILE if live else root / "etc/NetworkManager/system-connections" / WIFI_PROFILE.name
    imported = False
    try:
        source = directory if supplied("pantalla.txt") else defaults
        if source != defaults or (use_defaults and (live or not (target / "pantalla.txt").exists())):
            screen = read_line(source / "pantalla.txt").strip()
            write_file(target / "pantalla.txt", screen + "\n", 0o644)
            imported = source != defaults
    except FileNotFoundError:
        pass
    except (OSError, ValueError):
        print("Gavi USB: revisa pantalla.txt; se usará la configuración local.")

    try:
        source = directory if supplied("wifi-nombre.txt") or supplied("wifi-clave.txt") else defaults
        if source != defaults or use_defaults:
            ssid = read_line(source / "wifi-nombre.txt")
            password = read_line(source / "wifi-clave.txt")
            write_file(profile, wifi_profile(ssid, password), 0o600)
            print("Gavi: perfil Wi-Fi preparado para NetworkManager")
            imported = imported or source != defaults
    except FileNotFoundError:
        if (directory / "wifi-nombre.txt").exists() or (directory / "wifi-clave.txt").exists():
            print("Gavi USB: configura los dos archivos de Wi-Fi.")
    except (OSError, ValueError):
        print("Gavi USB: revisa los archivos de Wi-Fi.")

    if imported and not live:
        write_file(target / "imported", "ok\n", 0o600)


if __name__ == "__main__":
    main()
PYEOF
chmod 0755 /usr/local/bin/gavi-usb-config

# El instalador extrae la imagen original. Importa los datos del medio en el
# disco destino después de la extracción, antes del primer arranque.
python3 - << 'PYEOF'
from pathlib import Path

installer = Path("/usr/libexec/linuxlive/install-to-disk")
text = installer.read_text()
anchor = 'wait "$copy" || die "copying the system failed"\n'
hook = '/usr/local/bin/gavi-usb-config --install "$(dirname "$(dirname "$squashfs")")" "$target"\n'
if text.count(anchor) != 1:
    raise SystemExit("No se encontró el punto de importación en el instalador de LinuxLive")
installer.write_text(text.replace(anchor, anchor + hook))
PYEOF

cat > /etc/systemd/system/gavi-usb-config.service << 'EOF'
[Unit]
Description=Importa configuración Gavi del USB live
After=local-fs.target systemd-udevd.service
Before=NetworkManager.service linuxlive-kiosk.service reboot-agent.service gavi-net-watchdog.service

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
from pathlib import Path
from urllib.parse import urlencode

SCREEN_PATH = Path("/etc/gavi/pantalla.txt")
USB_SCREEN_PATH = Path("/run/gavi/pantalla.txt")
HOME_URL = "https://gaviburger.com/index.php"

def read_screen(path):
    screen = path.read_text(encoding="utf-8-sig").strip()
    if not screen or len(screen.splitlines()) != 1:
        raise ValueError(f"{path}: escribe un nombre de pantalla en una sola línea")
    return screen

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("name", "url"))
    args = parser.parse_args()
    try:
        screen = read_screen(USB_SCREEN_PATH)
    except FileNotFoundError:
        screen = read_screen(SCREEN_PATH)
    url = f"{HOME_URL}?{urlencode({'screen': screen})}"
    if args.mode == "name":
        print(screen)
    else:
        print(url)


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
#!/usr/bin/python3
import json
import subprocess
import time
from urllib.parse import urlencode
from urllib.request import Request, urlopen

API = "https://gaviburger.com/api.php"
SCREEN = subprocess.check_output(["/usr/local/bin/gavi-screen", "name"], text=True).strip()


def log(message):
    print(f"[reboot-agent] {message}", flush=True)


def api(action, timeout=5, **parameters):
    query = urlencode({"action": action, "screen": SCREEN, "_": time.time_ns(), **parameters})
    request = Request(f"{API}?{query}", headers={
        "User-Agent": "RebootAgent/1.1",
        "Cache-Control": "no-cache",
    })
    with urlopen(request, timeout=timeout) as response:
        return json.load(response)


log(f"Pantalla: {SCREEN}")
while True:
    try:
        try:
            api("ping_reboot")
        except (OSError, ValueError) as error:
            log(f"Ping fallido: {error}")
        order = api("get_reboot")
        requested_at = order.get("requested_at")
        if order.get("pending") is True and requested_at:
            result = api("cancel_reboot", timeout=3, requested_at=requested_at)
            if result.get("ok") is not True:
                raise ValueError(f"La API no confirmó la retirada de la orden {requested_at}")
            remaining = api("get_reboot")
            if remaining.get("error") or (
                remaining.get("pending") is True
                and str(remaining.get("requested_at")) == str(requested_at)
            ):
                raise ValueError(f"No se pudo verificar la retirada de la orden {requested_at}")
            log(f"Orden {requested_at} retirada de la cola")
            subprocess.run([
                "/usr/bin/systemd-run", "--on-active=20s",
                "--timer-property=AccuracySec=1s", "--",
                "/usr/bin/systemctl", "--no-block", "reboot", "-i",
            ], check=True, timeout=5)
            log(f"Reinicio programado para la orden {requested_at}")
            time.sleep(25)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        log(f"Error procesando la orden: {error}")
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
# 7. MODO DE PANTALLA Y ROTACIÓN EN LA SESIÓN WAYLAND DEL KIOSCO
# ============================================================
cat > /usr/local/bin/gavi-display-rotation << 'PYEOF'
#!/usr/bin/python3
import json
import subprocess
import sys
import time
from pathlib import Path
from tempfile import NamedTemporaryFile
from urllib.request import Request, urlopen

URL = "https://gaviburger.com/orientacion.json"
STATE = Path("/var/lib/gavi-display-rotation/orientation.json")
TRANSFORMS = {
    "normal": "normal", "horizontal": "normal", "0": "normal",
    "vertical": "90", "izquierda": "90", "90": "90",
    "invertida": "180", "180": "180",
    "derecha": "270", "270": "270",
}


def get_transform(screen):
    request = Request(f"{URL}?_={time.time_ns()}", headers={"Cache-Control": "no-cache"})
    with urlopen(request, timeout=5) as response:
        data = json.loads(response.read().decode("utf-8-sig"))
    if not isinstance(data, dict):
        raise ValueError("Se esperaba un objeto JSON con las pantallas")
    normalized = {name.strip().casefold(): value for name, value in data.items()}
    value = data.get(screen, normalized.get(screen.casefold(), normalized.get("default", "normal")))
    transform = TRANSFORMS.get(str(value).strip().casefold())
    if transform is None:
        raise ValueError(f"Orientación desconocida para {screen}: {value!r}")
    return transform


def configure_displays(transform):
    report = subprocess.check_output(["wlr-randr"], text=True, timeout=10)
    outputs = {}
    for line in report.splitlines():
        if line and not line[0].isspace():
            name = line.split(maxsplit=1)[0]
            outputs[name] = []
        elif line.strip() and outputs:
            outputs[name].append(line.strip())
    command = ["wlr-randr"]
    for name, properties in outputs.items():
        options = []
        if "Enabled: yes" not in properties:
            options.append("--on")
        if "Position: 0,0" not in properties:
            options.extend(["--pos", "0,0"])
        if not any(line.startswith("Scale: ") and float(line.split()[1]) == 1
                   for line in properties):
            options.extend(["--scale", "1"])
        if transform is not None and f"Transform: {transform}" not in properties:
            options.extend(["--transform", transform])
        modes = [line for line in properties if line.startswith("1920x1080 px")]
        if modes and not any("current" in mode for mode in modes):
            options.extend(["--mode", "1920x1080"])
        if options:
            command.extend(["--output", name, *options])
    if len(command) > 1:
        subprocess.run(command, check=True, timeout=10)


def refresh_displays(screen, transform):
    try:
        configure_displays(transform)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"No se pudieron configurar las pantallas de {screen}: {error}",
              file=sys.stderr, flush=True)
        return False
    return True


def read_saved_transform(screen):
    try:
        saved = json.loads(STATE.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if isinstance(saved, dict) and saved.get("screen") == screen:
        transform = saved.get("transform")
        if transform in TRANSFORMS.values():
            return transform
    return None


def save_transform(screen, transform):
    with NamedTemporaryFile(mode="w", encoding="utf-8", dir=STATE.parent,
                            delete=False) as file:
        temporary = Path(file.name)
        try:
            json.dump({"screen": screen, "transform": transform}, file)
            file.close()
            temporary.replace(STATE)
        finally:
            temporary.unlink(missing_ok=True)


def main(screen):
    saved = transform = read_saved_transform(screen)
    while True:
        configured = refresh_displays(screen, transform)
        try:
            requested = get_transform(screen)
        except (OSError, ValueError) as error:
            print(f"Orientación de {screen}: {error}", file=sys.stderr, flush=True)
        else:
            if requested != transform:
                transform = requested
                configured = refresh_displays(screen, transform)
        if configured and transform is not None and transform != saved:
            try:
                save_transform(screen, transform)
            except OSError as error:
                print(f"No se pudo guardar la orientación de {screen}: {error}",
                      file=sys.stderr, flush=True)
            else:
                saved = transform
        time.sleep(60 if configured and transform is not None else 10)


if __name__ == "__main__":
    main(sys.argv[1])
PYEOF
chmod 0755 /usr/local/bin/gavi-display-rotation

# Cage invoca este programa con el socket Wayland de la sesión.
# La URL dinámica se pasa a Firefox sin reescribir las políticas de la ISO.
cat > /usr/local/bin/gavi-kiosk-app << 'EOF'
#!/bin/sh
set -eu
screen=$(/usr/local/bin/gavi-screen name)
url=$(/usr/local/bin/gavi-screen url)
/usr/local/bin/gavi-display-rotation "$screen" &
rotation_pid=$!
trap 'kill "$rotation_pid" 2>/dev/null || true' EXIT
flatpak run --nosocket=wayland --socket=x11 org.mozilla.firefox --kiosk "$url"
EOF
chmod 0755 /usr/local/bin/gavi-kiosk-app

install -d /etc/systemd/system/linuxlive-kiosk.service.d
cat > /etc/systemd/system/linuxlive-kiosk.service.d/10-gavi-kiosk.conf << 'EOF'
[Service]
StateDirectory=gavi-display-rotation
ExecStart=
ExecStart=/usr/bin/cage -d -s -- /usr/local/bin/gavi-kiosk-app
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
