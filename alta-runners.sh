#!/usr/bin/env bash
# alta-runners.sh -- da de alta N runners de GitHub Actions en contenedores Docker, con un solo comando.
#
# Maquina: Ubuntu x86_64 recien instalada (o ya usada; el script es idempotente). Tambien una distro Ubuntu de
#          WSL2 en Windows: preparala antes con preparar-wsl-runners.ps1 (systemd, keep-alive, energia).
# Uso:     sudo ./alta-runners.sh --repo URL --desde 9 --n 2 [opciones]
# Ejemplo: sudo ./alta-runners.sh --repo https://github.com/OWNER/REPO --desde 9 --n 2 --etiqueta portatil
# En seco: ./alta-runners.sh --repo URL --desde 9 --n 2 --seco      (solo muestra el plan; no toca nada)
#
# Que hace, en orden: comprueba la maquina; instala Docker y Compose; desactiva suspension y actualizaciones
# automaticas; escribe Dockerfile, entrypoint y compose; construye la imagen; pide el token SIN mostrarlo;
# arranca los runners; espera a que escuchen; borra el token del disco; deja un manifiesto alta.json.
#
# Reglas de seguridad que aplica siempre:
#  - Cada runner nace SOLO con su etiqueta unica (PREFIJO-N) y las extra que pidas. NUNCA con la etiqueta
#    compartida de la CI (por defecto "protocol-linux"), salvo --permitir-compartida (decision del operador).
#  - El token se pide oculto o se lee de la variable RUNNER_TOKEN; nunca va en la linea de comandos.
#  - Usuario "runner" sin sudo dentro del contenedor; sin claves de firma en la maquina.
set -euo pipefail
export LC_ALL=C
# En WSL el PATH incluye el de Windows (/mnt/c/...): se quita para no usar docker.exe ni otras herramientas de Windows.
PATH=$(printf %s "$PATH" | tr ':' '\n' | grep -v '^/mnt/' | paste -sd: -); export PATH

VERSION_SCRIPT=1
REPO_URL=""
PREFIJO="protocol-linux"
COMPARTIDA="protocol-linux"
DESDE=""
N=1
ETIQUETAS_EXTRA=""
ZONA="Europe/Madrid"
DIR="/opt/runners"
RUNNER_VERSION="2.338.2"
PWSH_VERSION="7.4.6"
PERMITIR_COMPARTIDA=0
SECO=0
ESPERA_MAX=300

die() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "== $*"; }

uso() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
  cat <<'EOF'
Opciones:
  --repo URL              repositorio de GitHub (obligatorio)
  --desde N               numero del primer runner (obligatorio): PREFIJO-N, PREFIJO-(N+1)...
  --n CANTIDAD            cuantos runners (por defecto 1; recomendado: uno por nucleo fisico)
  --prefijo P             prefijo de nombre y etiqueta unica (por defecto protocol-linux)
  --etiqueta E[,E2]       etiquetas extra (p. ej. el nombre de la maquina)
  --zona Z                zona horaria de los contenedores (por defecto Europe/Madrid, como los runners del PC)
  --dir D                 carpeta de instalacion (por defecto /opt/runners)
  --runner-version V      version del runner de GitHub (por defecto 2.338.2)
  --pwsh-version V        version de PowerShell (por defecto 7.4.6)
  --compartida NOMBRE     nombre de la etiqueta compartida que se protege (por defecto protocol-linux)
  --permitir-compartida   permite poner la etiqueta compartida (solo con decision del operador)
  --seco                  muestra el plan y sale sin cambiar nada
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO_URL="$2"; shift 2 ;;
    --desde) DESDE="$2"; shift 2 ;;
    --n) N="$2"; shift 2 ;;
    --prefijo) PREFIJO="$2"; shift 2 ;;
    --etiqueta) ETIQUETAS_EXTRA="$2"; shift 2 ;;
    --zona) ZONA="$2"; shift 2 ;;
    --dir) DIR="$2"; shift 2 ;;
    --runner-version) RUNNER_VERSION="$2"; shift 2 ;;
    --pwsh-version) PWSH_VERSION="$2"; shift 2 ;;
    --compartida) COMPARTIDA="$2"; shift 2 ;;
    --permitir-compartida) PERMITIR_COMPARTIDA=1; shift ;;
    --seco) SECO=1; shift ;;
    -h|--help) uso; exit 0 ;;
    *) die "opcion desconocida: $1 (usa --help)" ;;
  esac
done

# ---------------------------------------------------------------- 0. comprobaciones previas
[ -n "$REPO_URL" ] || die "falta --repo"
[[ "$REPO_URL" =~ ^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "--repo debe ser https://github.com/OWNER/REPO"
[[ "$DESDE" =~ ^[0-9]+$ ]] || die "falta --desde N (numero)"
[[ "$N" =~ ^[1-9][0-9]?$ ]] || die "--n debe ser un numero entre 1 y 99"
[ -f "/usr/share/zoneinfo/$ZONA" ] || die "zona horaria desconocida: $ZONA"
. /etc/os-release
[ "${ID:-}" = "ubuntu" ] || die "solo Ubuntu (esta maquina es ${ID:-desconocida})"
[ "$(uname -m)" = "x86_64" ] || die "solo x86_64: los runners de la CI son X64 (esta maquina es $(uname -m))"
WSL=0; grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null && WSL=1
if [ "$WSL" -eq 1 ]; then
  [ "$(ps -p 1 -o comm= 2>/dev/null)" = "systemd" ] || die "WSL sin systemd: prepara la distro con preparar-wsl-runners.ps1 (o [boot] systemd=true en /etc/wsl.conf y wsl --terminate)"
  d=$(command -v docker 2>/dev/null || true)
  if [ -n "$d" ] && readlink -f "$d" | grep -q '^/mnt/'; then
    die "el docker de esta distro es el de Docker Desktop (integracion WSL): desactiva la integracion para esta distro; los runners usan su propio Docker"
  fi
fi

NUCLEOS=$(lscpu -p=CORE 2>/dev/null | grep -v '^#' | sort -u | wc -l)
HILOS=$(nproc)
RAM_GB=$(awk '/MemTotal/ {printf "%.0f", $2/1048576}' /proc/meminfo)
NOMBRES=(); ETIQUETAS=()
for i in $(seq 0 $((N - 1))); do
  nombre="${PREFIJO}-$((DESDE + i))"
  etq="$nombre"
  [ -n "$ETIQUETAS_EXTRA" ] && etq="$etq,$ETIQUETAS_EXTRA"
  IFS=',' read -r -a partes <<< "$etq"
  for p in "${partes[@]}"; do
    [[ "$p" =~ ^[A-Za-z0-9._-]+$ ]] || die "etiqueta no valida: '$p'"
    if [ "$p" = "$COMPARTIDA" ] && [ "$PERMITIR_COMPARTIDA" -ne 1 ]; then
      die "la etiqueta compartida '$COMPARTIDA' no se pone en el alta: un runner nuevo no debe recibir jobs de la CI antes de probarlo. Solo con --permitir-compartida y decision del responsable."
    fi
  done
  NOMBRES+=("$nombre"); ETIQUETAS+=("$etq")
done

info "Plan (alta-runners v$VERSION_SCRIPT)"
echo "  maquina:   $PRETTY_NAME, $(uname -m), $NUCLEOS nucleos fisicos / $HILOS hilos, ${RAM_GB} GB"
echo "  repo:      $REPO_URL"
echo "  carpeta:   $DIR"
[ "$WSL" -eq 1 ] && echo "  entorno:   WSL2 (suspension y arranque se gestionan en Windows: preparar-wsl-runners.ps1)"
echo "  imagen:    protocol-runner:r${RUNNER_VERSION}-pwsh${PWSH_VERSION} (runner $RUNNER_VERSION, pwsh $PWSH_VERSION, zona $ZONA)"
for i in "${!NOMBRES[@]}"; do echo "  runner:    ${NOMBRES[$i]}  etiquetas: ${ETIQUETAS[$i]}"; done
[ "$N" -gt "$NUCLEOS" ] && echo "  AVISO: $N runners para $NUCLEOS nucleos fisicos; cada job ira mas lento (recomendado: uno por nucleo)."
[ "$RAM_GB" -lt $((N * 3)) ] && echo "  AVISO: poca memoria para $N runners (${RAM_GB} GB; recomendado >= 3 GB por runner)."
if [ "$SECO" -eq 1 ]; then echo "== En seco: no se ha cambiado nada."; exit 0; fi
[ "$(id -u)" -eq 0 ] || die "para instalar hay que ejecutarlo con sudo (o usa --seco)"

IMAGEN="protocol-runner:r${RUNNER_VERSION}-pwsh${PWSH_VERSION}"
# Nombre de proyecto fijo: si dependiera de la carpeta, otra carpeta llamada igual (p. ej. un montaje manual en
# /datos/runners) compartiria proyecto y un "docker compose down" alli borraria estos runners (incidente 2026-12-01).
PROYECTO="protocol-runners"
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a

# ---------------------------------------------------------------- 1. Docker
info "1/8 Docker y Compose"
if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq docker.io docker-compose-v2 >/dev/null
fi
systemctl enable --now docker >/dev/null
docker version --format '  docker {{.Server.Version}}'

# ---------------------------------------------------------------- 2. energia
if [ "$WSL" -eq 1 ]; then
  info "2/8 Energia: en WSL la gestiona Windows (preparar-wsl-runners.ps1); nada que hacer aqui"
else
info "2/8 Sin suspension (tambien con la tapa cerrada)"
mkdir -p /etc/systemd/logind.conf.d
printf '[Login]\nHandleLidSwitch=ignore\nHandleLidSwitchExternalPower=ignore\nHandleLidSwitchDocked=ignore\n' \
  > /etc/systemd/logind.conf.d/runner-tapa.conf
systemctl kill -s HUP systemd-logind 2>/dev/null || true
systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target >/dev/null 2>&1 || true
fi

# ---------------------------------------------------------------- 3. actualizaciones manuales (paridad)
info "3/8 Actualizaciones automaticas desactivadas (se actualiza con mantenimiento-runners.sh)"
systemctl disable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true

# ---------------------------------------------------------------- 4. ficheros
info "4/8 Ficheros en $DIR"
mkdir -p "$DIR"; chmod 750 "$DIR"
cat > "$DIR/Dockerfile" <<EOF
FROM ubuntu:24.04
ARG RUNNER_VERSION=$RUNNER_VERSION
ARG PWSH_VERSION=$PWSH_VERSION
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8
# Paquetes alineados con los runners del PC (UbuntuRunner3, dpkg comparado el 2026-12-01).
RUN apt-get update && apt-get install -y \\
      base-files bash bsdutils coreutils dash debianutils diffutils e2fsprogs findutils grep gzip hostname \\
      iproute2 libattr1 libicu74 login ncurses-base ncurses-bin python3 python3-pip python3-venv strace tar \\
      ubuntu-minimal unzip util-linux \\
      ca-certificates curl git openssh-client gnupg file gawk lsof psmisc rsync time wget bc bsdextrautils tzdata \\
    && rm -rf /var/lib/apt/lists/*
RUN mkdir -p /opt/powershell-\${PWSH_VERSION} \\
    && curl -fsSL -o /tmp/pwsh.tgz https://github.com/PowerShell/PowerShell/releases/download/v\${PWSH_VERSION}/powershell-\${PWSH_VERSION}-linux-x64.tar.gz \\
    && tar -xzf /tmp/pwsh.tgz -C /opt/powershell-\${PWSH_VERSION} && rm /tmp/pwsh.tgz \\
    && chmod +x /opt/powershell-\${PWSH_VERSION}/pwsh && ln -s /opt/powershell-\${PWSH_VERSION}/pwsh /usr/local/bin/pwsh
# Zona horaria por /etc/localtime (sin variable TZ), igual que los runners del PC.
RUN ln -sf /usr/share/zoneinfo/$ZONA /etc/localtime && echo $ZONA > /etc/timezone
RUN useradd -m runner
WORKDIR /home/runner/actions-runner
RUN curl -fsSL -o r.tgz https://github.com/actions/runner/releases/download/v\${RUNNER_VERSION}/actions-runner-linux-x64-\${RUNNER_VERSION}.tar.gz \\
    && tar xzf r.tgz && rm r.tgz && ./bin/installdependencies.sh && rm -rf /var/lib/apt/lists/* \\
    && chown -R runner:runner /home/runner
COPY --chown=runner:runner entrypoint.sh /home/runner/entrypoint.sh
USER runner
ENTRYPOINT ["/home/runner/entrypoint.sh"]
EOF
cat > "$DIR/entrypoint.sh" <<'EOF'
#!/bin/bash
set -e
cd /home/runner/actions-runner
if [ ! -f .runner ]; then
  ./config.sh --url "$REPO_URL" --token "$RUNNER_TOKEN" --name "$RUNNER_NAME" --labels "$RUNNER_LABELS" --work _work --unattended --replace
fi
exec ./run.sh
EOF
chmod 755 "$DIR/entrypoint.sh"
{
  echo "# Generado por alta-runners.sh v$VERSION_SCRIPT el $(date -Iseconds). No editar a mano: repetir el alta."
  echo "name: $PROYECTO"
  echo "x-runner: &runner"
  echo "  image: $IMAGEN"
  echo "  restart: unless-stopped"
  echo "  init: true"
  echo "x-env: &env"
  echo "  REPO_URL: \${REPO_URL}"
  echo "  RUNNER_TOKEN: \${RUNNER_TOKEN}"
  echo "  LANG: C.UTF-8"
  echo "services:"
  for i in "${!NOMBRES[@]}"; do
    echo "  ${NOMBRES[$i]}:"
    echo "    <<: *runner"
    echo "    environment:"
    echo "      <<: *env"
    echo "      RUNNER_NAME: ${NOMBRES[$i]}"
    echo "      RUNNER_LABELS: ${ETIQUETAS[$i]}"
    echo "    volumes: [v-${NOMBRES[$i]}:/home/runner/actions-runner]"
  done
  echo "volumes:"
  for n in "${NOMBRES[@]}"; do echo "  v-$n:"; echo "    name: ${PROYECTO}_v-$n"; done
} > "$DIR/docker-compose.yml"
umask 077
[ -f "$DIR/.env" ] || printf 'REPO_URL=%s\nRUNNER_TOKEN=pendiente\n' "$REPO_URL" > "$DIR/.env"
sed -i "s|^REPO_URL=.*|REPO_URL=$REPO_URL|" "$DIR/.env"
chmod 600 "$DIR/.env"

# ---------------------------------------------------------------- 5. imagen
info "5/8 Construyendo la imagen $IMAGEN (puede tardar varios minutos)"
docker build --pull -q -t "$IMAGEN" "$DIR" >/dev/null
docker run --rm --entrypoint bash "$IMAGEN" -lc 'echo "  comprobado: $(pwsh --version), $(python3 --version), $(git --version), zona $(date +%Z), usuario $(id -un)"'

# ---------------------------------------------------------------- 6. token
info "6/8 Token de registro (GitHub: Settings -> Actions -> Runners -> New self-hosted runner -> Configure, valor de --token)"
cd "$DIR"
PENDIENTES=0
for n in "${NOMBRES[@]}"; do
  vol="${PROYECTO}_v-$n"
  if ! docker run --rm -v "$vol:/r" --entrypoint test "$IMAGEN" -f /r/.runner 2>/dev/null; then PENDIENTES=$((PENDIENTES + 1)); fi
done
if [ "$PENDIENTES" -gt 0 ]; then
  T="${RUNNER_TOKEN:-}"
  if [ -z "$T" ]; then read -rsp "  Pega el token y pulsa Enter (no se vera): " T < /dev/tty; echo; fi
  T=$(printf '%s' "$T" | tr -d '[:space:]')
  [ ${#T} -ge 20 ] || die "el token recibido tiene ${#T} caracteres; no parece un token de registro"
  grep -v '^RUNNER_TOKEN=' .env > .env.nuevo; printf 'RUNNER_TOKEN=%s\n' "$T" >> .env.nuevo; mv .env.nuevo .env; chmod 600 .env
  unset T
else
  echo "  los $N runners ya estaban registrados: no hace falta token"
fi

# ---------------------------------------------------------------- 7. arranque
info "7/8 Arrancando y esperando a que escuchen (maximo ${ESPERA_MAX}s)"
docker compose up -d --force-recreate >/dev/null
fin=$((SECONDS + ESPERA_MAX)); ok=0
while [ $SECONDS -lt $fin ]; do
  logs=$(docker compose logs --since 10m 2>&1 || true)
  if echo "$logs" | grep -qE 'runner-registration.*(NotFound|404)|Response status code does not indicate success: 404'; then
    docker compose stop >/dev/null
    sed -i 's|^RUNNER_TOKEN=.*|RUNNER_TOKEN=pendiente|' .env
    die "GitHub rechazo el registro (404): el token ha caducado, ya se uso, o es de otro repositorio. Pide uno nuevo y repite el alta."
  fi
  ok=0; for n in "${NOMBRES[@]}"; do echo "$logs" | grep -q "^$n-[0-9]*  *| .*Listening for Jobs" && ok=$((ok + 1)); done
  [ "$ok" -eq "$N" ] && break
  sleep 10
done
[ "$ok" -eq "$N" ] || echo "  AVISO: solo $ok de $N runners escuchan tras ${ESPERA_MAX}s; revisa 'docker compose logs' (un 'Conflict' transitorio es normal)."

# ---------------------------------------------------------------- 8. cierre
info "8/8 Token borrado del disco y manifiesto"
sed -i "s|^RUNNER_TOKEN=.*|RUNNER_TOKEN=usado-$(date +%Y%m%d)|" .env
python3 - "$DIR/alta.json" <<PY
import json, sys, datetime
json.dump({
  "script": "alta-runners.sh v$VERSION_SCRIPT",
  "fecha": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
  "maquina": {"os": "$PRETTY_NAME", "arch": "$(uname -m)", "nucleos_fisicos": $NUCLEOS, "hilos": $HILOS, "ram_gb": $RAM_GB},
  "repo": "$REPO_URL", "imagen": "$IMAGEN", "zona": "$ZONA",
  "runners": [{"nombre": n, "etiquetas": e.split(",")} for n, e in zip("${NOMBRES[*]}".split(), "${ETIQUETAS[*]}".split())],
  "etiqueta_compartida_protegida": "$COMPARTIDA", "compartida_permitida": bool($PERMITIR_COMPARTIDA),
}, open(sys.argv[1], "w"), indent=1)
PY
docker run --rm --entrypoint dpkg-query "$IMAGEN" -W -f='${Package} ${Version}\n' | sort > "$DIR/dpkg-imagen.txt"
echo "  manifiesto: $DIR/alta.json; paquetes de la imagen: $DIR/dpkg-imagen.txt ($(wc -l < "$DIR/dpkg-imagen.txt"))"
echo "== Listo: $ok de $N runners escuchando. Comprueba en GitHub que solo tienen su etiqueta unica y las extra."
echo "   Siguiente paso del procedimiento de incorporacion: la sonda (ver README.md, 'Incorporar un runner a la CI')."
