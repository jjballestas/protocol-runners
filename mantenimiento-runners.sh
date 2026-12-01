#!/usr/bin/env bash
# mantenimiento-runners.sh -- mantenimiento de una maquina de runners, ejecutado EN la propia maquina.
#
# Dos tipos de maquina, detectados solos:
#  - "docker": runners en contenedores creados por alta-runners.sh (carpeta con docker-compose.yml).
#  - "nativo": runner instalado como servicio systemd (las distros WSL del PC: Ubuntu, UbuntuRunnerParallel, UbuntuRunner3).
#
# Uso:
#   ./mantenimiento-runners.sh                      comprobar (por defecto): solo lee, no cambia nada
#   sudo ./mantenimiento-runners.sh --aplicar       actualiza, reconstruye y limpia, SOLO si no hay ningun job en curso
#   opciones: --dir D (carpeta del alta, por defecto /opt/runners)  --referencia FICHERO (lista dpkg de referencia)
#             --tmp-edad MIN (edad minima de los temporales a limpiar, por defecto 30)  --reiniciar (reinicia si hace falta)
#
# Reglas que aplica siempre:
#  - Nunca toca una maquina con un job en curso (Runner.Worker vivo): sale con codigo 3 para reintentar mas tarde.
#  - No borra nada fuera de /tmp/protocol-hook-fullmode-* con la edad minima, que es el residuo conocido de la CI.
#  - No reinicia la maquina salvo --reiniciar, y solo si el sistema lo pide.
#  - Deja una linea por ejecucion en mantenimiento.log y la lista de paquetes para comparar paridad entre maquinas.
# Codigos de salida: 0 bien; 1 error; 2 comprobacion con avisos; 3 aplazado por jobs en curso.
set -uo pipefail
export LC_ALL=C
# En WSL el PATH incluye el de Windows (/mnt/c/...): se quita para no usar docker.exe ni otras herramientas de Windows.
PATH=$(printf %s "$PATH" | tr ':' '\n' | grep -v '^/mnt/' | paste -sd: -); export PATH

MODO="comprobar"; DIR="/opt/runners"; REFERENCIA=""; TMP_EDAD=30; REINICIAR=0
while [ $# -gt 0 ]; do
  case "$1" in
    --aplicar) MODO="aplicar"; shift ;;
    --comprobar) MODO="comprobar"; shift ;;
    --dir) DIR="$2"; shift 2 ;;
    --referencia) REFERENCIA="$2"; shift 2 ;;
    --tmp-edad) TMP_EDAD="$2"; shift 2 ;;
    --reiniciar) REINICIAR=1; shift ;;
    -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "opcion desconocida: $1" >&2; exit 1 ;;
  esac
done
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
AVISOS=0; aviso() { echo "  AVISO: $*"; AVISOS=$((AVISOS + 1)); }
HOY=$(date +%Y%m%d-%H%M)
if [ -f "$DIR/docker-compose.yml" ]; then TIPO="docker"; else TIPO="nativo"; fi
SALIDA="$DIR"; [ "$TIPO" = "nativo" ] && SALIDA="${HOME}/mantenimiento-runner"
[ "$MODO" = "aplicar" ] && [ "$(id -u)" -ne 0 ] && { echo "--aplicar requiere sudo" >&2; exit 1; }
mkdir -p "$SALIDA" 2>/dev/null || SALIDA="/tmp"

echo "== Mantenimiento ($MODO) en $(hostname) -- tipo $TIPO -- $(date '+%Y-%m-%d %H:%M %Z')"

# ---------------------------------------------------------------- inventario
contenedores() { (cd "$DIR" && docker compose ps -q 2>/dev/null); }
jobs_en_curso() {
  local n=0 c
  if [ "$TIPO" = "docker" ]; then
    for c in $(contenedores); do docker exec "$c" pgrep -f '[R]unner.Worker' >/dev/null 2>&1 && n=$((n + 1)); done
  else
    pgrep -f '[R]unner.Worker' >/dev/null 2>&1 && n=1
  fi
  echo "$n"
}

echo "-- Sistema"
PEND=$(apt list --upgradable 2>/dev/null | grep -vc Listing)
echo "  actualizaciones pendientes: $PEND"
[ -f /var/run/reboot-required ] && aviso "el sistema pide reinicio: $(tr '\n' ' ' < /var/run/reboot-required.pkgs 2>/dev/null)"
echo "  disco /: $(df -h / | awk 'NR==2 {print $4" libres ("$5" usado)"}')"
for t in apt-daily.timer apt-daily-upgrade.timer; do
  [ "$(systemctl is-enabled $t 2>/dev/null)" = "enabled" ] && aviso "$t esta activo (deberia estar desactivado para la paridad)"
done
echo "  zona horaria: $(date +%Z)"

echo "-- Runners"
if [ "$TIPO" = "docker" ]; then
  command -v docker >/dev/null || { echo "  docker no instalado" >&2; exit 1; }
  echo "  docker: $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo 'NO RESPONDE')"
  for c in $(contenedores); do
    nombre=$(docker inspect -f '{{.Name}}' "$c" | sed 's#^/##')
    estado=$(docker inspect -f '{{.State.Status}}' "$c")
    ultimo=$(docker logs --tail 50 "$c" 2>&1 | grep -E 'Listening for Jobs|Running job|completed with result|Conflict|404' | tail -1 | cut -c1-90)
    ocupado=$(docker exec "$c" pgrep -f '[R]unner.Worker' >/dev/null 2>&1 && echo "CON JOB" || echo "libre")
    zona=$(docker exec "$c" date +%Z 2>/dev/null); pw=$(docker exec "$c" pwsh --version 2>/dev/null)
    tmpmb=$(docker exec "$c" du -sm /tmp 2>/dev/null | cut -f1)
    echo "  $nombre: $estado, $ocupado, zona $zona, $pw, /tmp ${tmpmb:-?} MB | $ultimo"
    [ "$estado" = "running" ] || aviso "$nombre no esta en marcha"
    [ "$zona" = "$(TZ=Europe/Madrid date +%Z)" ] || aviso "$nombre no tiene la zona Europe/Madrid ($zona)"
  done
  IMAGEN=$(grep -m1 'image:' "$DIR/docker-compose.yml" | awk '{print $2}')
  echo "  imagen: $IMAGEN, creada $(docker image inspect -f '{{.Created}}' "$IMAGEN" 2>/dev/null | cut -c1-10)"
  docker run --rm --entrypoint dpkg-query "$IMAGEN" -W -f='${Package} ${Version}\n' 2>/dev/null | sort > "$SALIDA/dpkg-actual.txt"
else
  for s in $(systemctl list-units --type=service --no-legend 'actions.runner.*' 2>/dev/null | awk '{print $1}'); do
    echo "  $s: $(systemctl is-active "$s")"
  done
  [ "$(jobs_en_curso)" -gt 0 ] && echo "  CON JOB en curso" || echo "  libre"
  echo "  /tmp: $(du -sm /tmp 2>/dev/null | cut -f1) MB"
  dpkg-query -W -f='${Package} ${Version}\n' | sort > "$SALIDA/dpkg-actual.txt"
fi

echo "-- Paridad"
echo "  paquetes: $(wc -l < "$SALIDA/dpkg-actual.txt") (lista en $SALIDA/dpkg-actual.txt)"
if [ -n "$REFERENCIA" ]; then
  if [ -f "$REFERENCIA" ]; then
    falta=$(comm -23 <(awk '{print $1}' "$REFERENCIA" | sort -u) <(awk '{print $1}' "$SALIDA/dpkg-actual.txt" | sort -u) | wc -l)
    distinta=$(join <(sort "$REFERENCIA") <(sort "$SALIDA/dpkg-actual.txt") | awk '$2 != $3' | wc -l)
    echo "  frente a la referencia: faltan $falta paquetes, $distinta con otra version"
    [ "$distinta" -gt 0 ] && aviso "versiones distintas a la referencia (actualiza la maquina mas atrasada)"
  else
    aviso "no existe la referencia $REFERENCIA"
  fi
fi

if [ "$MODO" = "comprobar" ]; then
  echo "$(date -Iseconds) comprobar avisos=$AVISOS pendientes=$PEND" >> "$SALIDA/mantenimiento.log"
  echo "== Comprobacion terminada: $AVISOS aviso(s)."
  [ "$AVISOS" -eq 0 ] && exit 0 || exit 2
fi

# ---------------------------------------------------------------- aplicar
J=$(jobs_en_curso)
if [ "$J" -gt 0 ]; then
  echo "== Aplazado: hay $J runner(s) con un job en curso. No se toca nada; repite mas tarde."
  echo "$(date -Iseconds) aplicar APLAZADO jobs=$J" >> "$SALIDA/mantenimiento.log"
  exit 3
fi

echo "-- Aplicando"
echo "  1. actualizar el sistema"
apt-get update -qq && apt-get -y -qq -o Dpkg::Options::=--force-confold upgrade >/dev/null 2>&1 \
  && echo "     hecho (pendientes ahora: $(apt list --upgradable 2>/dev/null | grep -vc Listing))" \
  || { echo "     FALLO al actualizar" >&2; exit 1; }

if [ "$TIPO" = "docker" ]; then
  [ "$(jobs_en_curso)" -gt 0 ] && { echo "== Un job empezo durante la actualizacion: no se reconstruye ahora (codigo 3)."; exit 3; }
  echo "  2. reconstruir la imagen con los parches nuevos (sin cache) y recrear los runners"
  docker build --pull --no-cache -q -t "$IMAGEN" "$DIR" >/dev/null || { echo "     FALLO la reconstruccion" >&2; exit 1; }
  (cd "$DIR" && docker compose up -d --force-recreate >/dev/null)
  fin=$((SECONDS + 300)); n=$(contenedores | wc -l)
  while [ $SECONDS -lt $fin ]; do
    ok=$( (cd "$DIR" && docker compose logs --since 6m 2>&1) | grep -c 'Listening for Jobs')
    [ "$ok" -ge "$n" ] && break; sleep 10
  done
  echo "     $ok de $n runners escuchando"
  docker image prune -f >/dev/null 2>&1 || true
  docker run --rm --entrypoint dpkg-query "$IMAGEN" -W -f='${Package} ${Version}\n' | sort > "$SALIDA/dpkg-actual.txt"
  echo "  3. temporales: los contenedores recreados empiezan con /tmp vacio"
else
  echo "  2. limpiar /tmp/protocol-hook-fullmode-* de mas de $TMP_EDAD minutos"
  [ "$(jobs_en_curso)" -gt 0 ] && { echo "== Un job empezo: no se limpia ahora (codigo 3)."; exit 3; }
  antes=$(du -sm /tmp 2>/dev/null | cut -f1)
  find /tmp -maxdepth 1 -name 'protocol-hook-fullmode-*' -mmin +"$TMP_EDAD" -exec rm -rf {} + 2>/dev/null
  echo "     /tmp: ${antes} MB -> $(du -sm /tmp 2>/dev/null | cut -f1) MB"
  dpkg-query -W -f='${Package} ${Version}\n' | sort > "$SALIDA/dpkg-actual.txt"
fi
cp "$SALIDA/dpkg-actual.txt" "$SALIDA/dpkg-$HOY.txt"

if [ -f /var/run/reboot-required ]; then
  if [ "$REINICIAR" -eq 1 ]; then
    if grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
      echo "  AVISO: en WSL no se reinicia desde dentro. Desde Windows: wsl --terminate ${WSL_DISTRO_NAME:-DISTRO} y despues"
      echo "         Start-ScheduledTask WSL-${WSL_DISTRO_NAME:-DISTRO}-keepalive (los runners vuelven solos)."
      echo "$(date -Iseconds) aplicar OK reinicio-pendiente-wsl" >> "$SALIDA/mantenimiento.log"; exit 0
    fi
    echo "$(date -Iseconds) aplicar OK reinicio" >> "$SALIDA/mantenimiento.log"
    echo "== Reiniciando (lo pide el sistema). Los runners vuelven solos."
    systemctl reboot
  else
    echo "  AVISO: el sistema pide reinicio; repite con --reiniciar cuando quieras."
  fi
fi
echo "$(date -Iseconds) aplicar OK pendientes=$(apt list --upgradable 2>/dev/null | grep -vc Listing)" >> "$SALIDA/mantenimiento.log"
echo "== Mantenimiento aplicado. Paquetes: $SALIDA/dpkg-$HOY.txt (compartelo para comparar paridad entre maquinas)."
