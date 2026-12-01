#!/usr/bin/env bash
# instalar.sh -- descarga una version FIJA de protocol-runners, verifica sus sumas SHA-256 y ejecuta el alta.
#
# Ubuntu x86_64 vacio (solo necesita curl, que viene de serie):
#   curl -fsSL https://raw.githubusercontent.com/jjballestas/protocol-runners/v1.0.0/instalar.sh | sudo bash -s -- \
#     --repo https://github.com/OWNER/REPO --desde 9 --n 2 --etiqueta equipo2
# Ver el plan sin cambiar nada (no necesita sudo): anade --seco al final.
# Solo instalar las herramientas (p. ej. para el mantenimiento), sin alta:  ... | sudo bash -s -- --solo-instalar
#
# Instala en /opt/runners-herramientas y deja los comandos alta-runners y mantenimiento-runners en /usr/local/sbin.
set -euo pipefail
export LC_ALL=C

VERSION="v1.0.0"
ORIGEN="${PROTOCOL_RUNNERS_ORIGEN:-https://raw.githubusercontent.com/jjballestas/protocol-runners/$VERSION}"
DESTINO="/opt/runners-herramientas"
FICHEROS="alta-runners.sh mantenimiento-runners.sh"

die() { echo "ERROR: $*" >&2; exit 1; }
command -v curl >/dev/null || die "falta curl (sudo apt-get install -y curl)"
command -v sha256sum >/dev/null || die "falta sha256sum"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
echo "== protocol-runners $VERSION"
echo "   origen: $ORIGEN"
for f in SHA256SUMS $FICHEROS; do
  curl -fsSL --retry 3 -o "$tmp/$f" "$ORIGEN/$f" || die "no se pudo descargar $f"
done
for f in $FICHEROS; do
  esperada=$(awk -v f="$f" '{n=$2; sub(/^\*/, "", n); if (n == f) print $1}' "$tmp/SHA256SUMS")
  real=$(sha256sum "$tmp/$f" | awk '{print $1}')
  [ -n "$esperada" ] && [ "$esperada" = "$real" ] || die "la suma SHA-256 de $f no coincide: no se ejecuta nada"
done
echo "   sumas SHA-256 verificadas"

SECO=0; SOLO=0
for a in "$@"; do
  [ "$a" = "--seco" ] && SECO=1
  [ "$a" = "--solo-instalar" ] && SOLO=1
done

if [ "$SECO" -eq 1 ]; then
  rc=0; bash "$tmp/alta-runners.sh" "$@" || rc=$?
  exit "$rc"
fi

[ "$(id -u)" -eq 0 ] || die "para instalar hay que ejecutarlo con sudo (o anade --seco para ver el plan)"
install -d -m 755 "$DESTINO"
for f in $FICHEROS; do install -m 755 "$tmp/$f" "$DESTINO/$f"; done
install -m 644 "$tmp/SHA256SUMS" "$DESTINO/SHA256SUMS"
echo "$VERSION" > "$DESTINO/VERSION"
ln -sf "$DESTINO/alta-runners.sh" /usr/local/sbin/alta-runners
ln -sf "$DESTINO/mantenimiento-runners.sh" /usr/local/sbin/mantenimiento-runners
echo "   instalado en $DESTINO (comandos: alta-runners, mantenimiento-runners)"

if [ "$SOLO" -eq 1 ]; then exit 0; fi
rc=0; "$DESTINO/alta-runners.sh" "$@" || rc=$?
exit "$rc"
