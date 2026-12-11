# gavi_burger

Your distro kit from linuxlive.com: the spec that describes gavi_burger
and its art.

    linuxlive.yaml          the spec
    assets/                 wallpaper and logo
    scripts/                your scripts (build, first-boot, first-login)

Your scripts run as root: while the image is built, at
the first start of an installed system, or at each user's first login. Read
them through before you share the distro; the Library reviews every line.

## Build it in your own GitHub (no Linux needed)

1. Open https://github.com/Eric-Ness/linuxlive-distro, click "Use this
   template", then "Create a new repository". Keep it public: builds are
   free and the ISO can be downloaded.
2. In your new repository choose "Add file", then "Upload files", and drop
   in everything from this kit except this README (linuxlive.yaml and its
   folders). They replace the template's example. Commit.
3. Open the Actions tab. The build takes about 20 minutes for Ubuntu and 40
   for Fedora; it boots the ISO five ways and checks it against your spec.
4. Open the finished run and download "iso-gavi-burger" under Artifacts: a zip
   with gavi-burger.iso and its checksum.

## Or build it on your own Linux machine

Building locally needs root, podman, QEMU and a few ISO tools; see
https://docs.linuxlive.com/spec/building-locally/ for the full list.

    git clone https://github.com/Eric-Ness/linuxlive
    cd linuxlive
    python -m pip install -r requirements.txt
    python -m linuxlive validate ../gavi-burger/linuxlive.yaml
    python -m linuxlive compile ../gavi-burger/linuxlive.yaml -o build/ctx
    sudo podman build -t localhost/gavi-burger build/ctx
    sudo bash scripts/assemble-iso.sh build/ctx localhost/gavi-burger build/gavi-burger.iso

## Configurar el USB desde Windows y arrancar sin persistencia

Graba la ISO de esta versión. En Rufus, usa el modo ISO si está disponible.
La unidad de arranque debe ser escribible y mostrar la carpeta `casper`.
A su lado, crea la carpeta `gavi` con estos archivos:

| Archivo | Contenido en una sola línea |
| --- | --- |
| `gavi/pantalla.txt` | `Pantalla 1` o el nombre exacto del panel |
| `gavi/wifi-nombre.txt` | Nombre exacto de la red Wi-Fi |
| `gavi/wifi-clave.txt` | Clave de la red WPA personal |

Guárdalos como texto UTF-8, sin comillas. Comprueba en el Explorador de
Windows que no terminen en `.txt.txt`. La ISO importa los tres archivos en
cada arranque live, también sin persistencia. El perfil Wi-Fi se crea en
memoria. La clave del USB queda en texto plano.

Si la unidad está en solo lectura (por ejemplo, una imagen grabada en DD
con ISO9660), vuelve a grabar la ISO con un método que deje escribible la
partición de arranque. Otros volúmenes del USB no se examinan.

Si omites `pantalla.txt`, se usa `/etc/gavi/pantalla.txt`, que tiene
`Pantalla 1` por defecto. Puedes editar ese archivo con `sudoedit` en un
sistema instalado o en un live con persistencia. Si el USB incluye un nombre,
ese nombre tiene prioridad en modo live. Comprueba la URL activa con
`/usr/local/bin/gavi-screen url`. Para SSH, configura una cuenta local con tu
clave pública o una contraseña propia.

## Then boot it

Put the ISO on a USB stick and start a PC from it: https://linuxlive.com/learn/
If something goes wrong: https://docs.linuxlive.com/help/failed-builds/

## Show where it came from

Paste this into your repository's README for a "Built with linuxlive" badge:

    [![Built with linuxlive](https://linuxlive.com/badge.svg)](https://linuxlive.com/)
