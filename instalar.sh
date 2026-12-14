#!/usr/bin/env bash
# Instala la TPV de iCOREBYTE en un mini PC con Debian 13 recién instalado:
#
#   wget -qO instalar.sh https://raw.githubusercontent.com/Valishin/tpv-instalar/main/instalar.sh && sudo bash instalar.sh
#
# Descarga la versión ESTABLE (la probada en el taller), la enseña, pide confirmación y lanza el
# instalador que viene dentro de esa misma imagen. Hace falta el token de solo lectura de iCOREBYTE:
# se pide sin eco, no se guarda en el equipo y no queda en el historial.
#
#   --cliente | --demo[=bar|pizzeria|pizzeria_mixta]   no pregunta el tipo de instalación
#   --token-file FICHERO    el token, de un fichero (o «-» = entrada estándar)
#   --escritorio-remoto     además, RustDesk para ver la caja desde el taller (solo con escritorio)
#   --si                    no pide confirmación de la versión
#   --dry-run               comprueba el equipo y dice lo que haría, sin cambiar nada
#
# Este fichero es público y no lleva secretos ni código de la TPV. Se edita en el repositorio de la
# TPV (scripts/bootstrap/instalar.sh) y se sube con scripts/bootstrap/publicar.sh.
set -euo pipefail

# El dueño y la cuenta salen de scripts/lib/github.sh: los pone scripts/github-setup.sh, no se tocan aquí.
IMAGE="${TPV_IMAGEN:-ghcr.io/valishin/tpv-hosteleria}"   # TPV_IMAGEN y TPV_ARQ: solo para las pruebas
ARCH="${TPV_ARQ:-amd64}"
GHCR_USER="${GHCR_USER:-icorebyte-tpv}"
TPV_DIR=/opt/tpv
MODE=""; DEMO=""; TOKEN_FILE=""; REMOTE_DESKTOP=0; YES=0; DRY_RUN=0
WORK=""

step() { printf '\n\033[1;34m▸ %s\033[0m\n' "$*"; }
ok() { printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m! %s\033[0m\n' "$*"; }
die() { printf '\n\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
plan_b() {
    cat >&2 <<'TXT'

  Plan B, sin descargar nada de aquí: la versión del taller, en un pendrive o con scp.
    1. En el Mac:     scp -r root@taller:/srv/tpv/releases/X.Y.Z ~/tpv-release-X.Y.Z
                      scp -r ~/tpv-release-X.Y.Z USUARIO@IP-DEL-MINIPC:
    2. En el mini PC: cd ~/tpv-release-X.Y.Z && tar xzf tpv-instalador-X.Y.Z.tar.gz && cd tpv-X.Y.Z
                      sudo bash install.sh --archivo ../tpv-hosteleria-X.Y.Z.tar.zst
TXT
}
die_b() { printf '\n\033[31m✗ %s\033[0m\n' "$*" >&2; plan_b; exit 1; }
cleanup() { [ -z "$WORK" ] || rm -rf "$WORK"; }   # aquí está el token (y el instalador extraído)

ask() { # ask <pregunta> → REPLY; sin terminal no se puede preguntar
    [ -t 0 ] || die "Hace falta responder: «$1». Lánzalo desde una terminal (sudo bash instalar.sh)."
    read -r -p "$1 " REPLY
}

check_root() {
    local u others
    if [ "$(id -u)" != 0 ]; then
        u="$(id -un)"
        if command -v sudo >/dev/null 2>&1 && [[ " $(id -nG) " == *" sudo "* ]]; then
            die "Hace falta ser administrador: sudo bash instalar.sh"
        fi
        # Debian instalado CON contraseña de root: el usuario normal se queda sin sudo.
        cat >&2 <<TXT

✗ Tu usuario «$u» no puede usar sudo (pasa si en Debian se puso contraseña de root). Arréglalo así:

    su -                              (pide la contraseña de root)
    apt-get install -y sudo
    usermod -aG sudo $u
    exit

  Cierra la sesión, vuelve a entrar y lanza: sudo bash instalar.sh
TXT
        exit 1
    fi
    # Como root (su -): si ningún usuario tiene sudo, se avisa; el mantenimiento lo necesita.
    others="$(awk -F: '$3 >= 1000 && $3 < 60000 && $1 != "kiosk" && $7 !~ /(nologin|false)$/ { print $1 }' /etc/passwd)"
    for u in $others; do
        if command -v sudo >/dev/null 2>&1 && [[ " $(id -nG "$u") " == *" sudo "* ]]; then return 0; fi
    done
    for u in $others; do
        warn "El usuario «$u» no tiene sudo y lo necesitarás para el mantenimiento: $(command -v sudo >/dev/null 2>&1 || echo 'apt-get install -y sudo && ')usermod -aG sudo $u"
    done
}

check_port80() {
    # Con la TPV ya instalada lo ocupa ella; install.sh lo mira con más detalle.
    [ ! -f "$TPV_DIR/.env" ] || return 0
    command -v ss >/dev/null 2>&1 || return 0
    local line proc
    line="$(ss -H -ltnp 'sport = :80' 2>/dev/null | head -1 || true)"
    [ -n "$line" ] || { ok "Puerto 80 libre"; return 0; }
    proc="$(printf '%s' "$line" | sed -nE 's/.*users:\(\("([^"]+)".*/\1/p')"
    case "$proc" in
        apache2|nginx|lighttpd|caddy) die "El puerto 80 lo usa el servidor web $proc y la TPV lo necesita. Páralo y vuelve a lanzar esto: sudo systemctl disable --now $proc" ;;
        docker-proxy) die "El puerto 80 lo usa otro contenedor de Docker y la TPV lo necesita. Mira cuál con «sudo docker ps --filter publish=80», páralo (sudo docker update --restart=no NOMBRE && sudo docker stop NOMBRE) y vuelve a lanzar esto." ;;
        *) die "El puerto 80 lo usa ${proc:-otro programa} y la TPV lo necesita. Míralo con «sudo ss -ltnp 'sport = :80'», páralo y vuelve a lanzar esto." ;;
    esac
}

install_docker() {
    if command -v docker >/dev/null 2>&1; then
        docker compose version >/dev/null 2>&1 && docker buildx version >/dev/null 2>&1 \
            || die "Hay un Docker instalado que no es el oficial (le faltan compose o buildx). Quítalo y vuelve a lanzar esto: sudo apt-get remove docker.io"
        ok "Docker ya instalado"
    else
        # Lo mismo que hace install.sh, que después lo encuentra ya puesto.
        install -m 0755 -d /etc/apt/keyrings /etc/docker
        curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc \
            || die_b "No se puede descargar Docker (download.docker.com). Revisa internet y vuelve a lanzarlo."
        chmod a+r /etc/apt/keyrings/docker.asc
        printf 'Types: deb\nURIs: https://download.docker.com/linux/debian\nSuites: trixie\nComponents: stable\nArchitectures: %s\nSigned-By: /etc/apt/keyrings/docker.asc\n' "$ARCH" \
            > /etc/apt/sources.list.d/docker.sources
        [ -f /etc/docker/daemon.json ] || echo '{ "log-driver": "local", "log-opts": { "max-size": "10m", "max-file": "3" } }' > /etc/docker/daemon.json
        apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null \
            || die "No se ha podido instalar Docker. Revisa internet y el espacio (df -h /) y vuelve a lanzar esto."
        systemctl enable --now docker >/dev/null 2>&1 || true
        ok "Docker instalado"
    fi
    for _ in $(seq 1 30); do docker info >/dev/null 2>&1 && return 0; sleep 1; done
    die "Docker no arranca. Mira por qué: sudo journalctl -u docker -n 50"
}

remote_digest() { docker buildx imagetools inspect "$1" --format '{{.Manifest.Digest}}'; }

main() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --cliente) MODE=cliente ;;
            --demo) MODE=demo ;;
            --demo=*) MODE=demo; DEMO="${1#*=}"
                case "$DEMO" in bar|pizzeria|pizzeria_mixta) ;; *) die "Datos de demo: bar, pizzeria o pizzeria_mixta." ;; esac ;;
            --token-file) TOKEN_FILE="${2:-}"; [ -n "$TOKEN_FILE" ] || die "Falta el fichero detrás de --token-file."; shift ;;
            --escritorio-remoto) REMOTE_DESKTOP=1 ;;
            --si) YES=1 ;;
            --dry-run) DRY_RUN=1 ;;
            -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
            *) die "Opción desconocida: $1 (ver: bash instalar.sh --help)" ;;
        esac
        shift
    done

    step "Comprobando el equipo"
    check_root
    local ID="" VERSION_ID="" PRETTY_NAME=""
    # shellcheck disable=SC1091
    . /etc/os-release
    [ "$ID" = debian ] && [ "$VERSION_ID" = 13 ] || die "Hace falta Debian 13 (trixie) y esto es ${PRETTY_NAME:-otro sistema}."
    [ "$(dpkg --print-architecture)" = "$ARCH" ] || die "La TPV es para PC de 64 bits ($ARCH) y este equipo es $(dpkg --print-architecture)."
    ok "$PRETTY_NAME, $ARCH"
    local free; free="$(df -Pm /var | awk 'NR == 2 { print $4 }')"
    [ "$free" -ge 8000 ] || die "Queda poco disco: $((free / 1024)) GB libres y hacen falta 8."
    check_port80

    if [ "$DRY_RUN" = 1 ]; then
        step "Lo que haría (--dry-run: no se ha cambiado nada)"
        echo "  - instalar ca-certificates y curl$(command -v docker >/dev/null 2>&1 || echo ', y Docker')"
        echo "  - pedir el token de solo lectura de $GHCR_USER"
        echo "  - descargar $IMAGE:estable, enseñar su versión y pedir confirmación"
        echo "  - extraer de esa imagen su instalador y lanzar install.sh en modo ${MODE:-cliente o demo (lo pregunta)}"
        return 0
    fi

    # Todo lo temporal (token incluido) en una carpeta solo de root que se borra siempre.
    trap cleanup EXIT
    trap 'exit 130' INT TERM HUP
    WORK="$(umask 077; mktemp -d /root/.tpv-instalar.XXXXXX)"

    step "Preparando la descarga"
    apt-get update -qq || die_b "No se pueden leer los paquetes de Debian. Revisa el cable de red y la hora del equipo (date). Si sale «cdrom», quita esa línea de /etc/apt/sources.list."
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ca-certificates curl >/dev/null
    local registry="${IMAGE%%/*}"
    if [ "$registry" = ghcr.io ]; then   # sin token responde 401: basta con que responda
        curl -sS -o /dev/null --max-time 20 https://ghcr.io/v2/ \
            || die_b "No se llega a ghcr.io. Revisa internet (cable, router) y la hora del equipo (date), y vuelve a lanzar esto."
    fi
    ok "Hay internet"
    install_docker

    step "Versión estable"
    local token=""
    if [ "$TOKEN_FILE" = - ]; then IFS= read -r token || true
    elif [ -n "$TOKEN_FILE" ]; then
        [ -r "$TOKEN_FILE" ] || die "No se puede leer $TOKEN_FILE."
        IFS= read -r token < "$TOKEN_FILE" || true
    else
        [ -t 0 ] || die "Falta el token y no hay terminal: usa --token-file FICHERO."
        read -r -s -p "  Token de solo lectura de $GHCR_USER (no se ve al escribirlo): " token; echo
    fi
    token="$(printf '%s' "$token" | tr -d '[:space:]')"
    [ -n "$token" ] || die "Token vacío."
    # Credencial solo para esta descarga: en la carpeta temporal, nunca en /root/.docker.
    export DOCKER_CONFIG="$WORK/docker"
    local err="$WORK/error"
    if ! printf '%s' "$token" | docker login "$registry" -u "$GHCR_USER" --password-stdin >/dev/null 2>"$err"; then
        token=""
        if grep -qiE 'denied|unauthorized|401|403' "$err"; then
            die_b "GHCR no acepta el token de $GHCR_USER: está mal copiado, ha caducado (90 días) o no tiene read:packages."
        fi
        die_b "No se ha podido entrar en $registry: $(tail -1 "$err")"
    fi
    token=""

    # Desde aquí se trabaja con el digest, no con la etiqueta: aunque «estable» se mueva a mitad,
    # se instala justo lo que se enseña. Docker comprueba el contenido contra él al descargar.
    local digest labels version
    if ! digest="$(remote_digest "$IMAGE:estable" 2>"$err")"; then
        if grep -qiE 'not found|unknown' "$err"; then die_b "Todavía no hay ninguna versión «estable» publicada (en el taller: tpv-estable X.Y.Z)."; fi
        if grep -qiE 'denied|forbidden|unauthorized|403' "$err"; then die_b "El token entra, pero no puede leer la imagen: falta dar acceso «Read» a $GHCR_USER en el paquete ${IMAGE#*/}."; fi
        die_b "No se puede leer la versión estable: $(tail -1 "$err")"
    fi
    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || die_b "Respuesta inesperada de $registry al pedir la versión estable."
    labels="$(docker buildx imagetools inspect "$IMAGE@$digest" --format '{{json .Image}}' 2>"$err")" || die_b "No se puede leer la versión estable: $(tail -1 "$err")"
    version="$(printf '%s' "$labels" | tr -d '\n' | grep -oE '"org\.opencontainers\.image\.version": *"[^"]*"' | sed -E 's/.*"([^"]*)"$/\1/' | sort -u)"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die_b "La imagen «estable» no dice una versión X.Y.Z («$version»): no se instala."
    [ "$(remote_digest "$IMAGE:$version" 2>/dev/null || true)" = "$digest" ] \
        || die_b "«estable» dice ser la $version, pero no es la misma imagen que la $version publicada: no se instala. Vuelve a marcarla en el taller (tpv-estable $version)."

    printf '\n  Versión estable: \033[1m%s\033[0m\n  %s\n\n' "$version" "$digest"

    if [ -z "$MODE" ]; then
        ask "  ¿Instalación de «cliente» o de «demo»? [cliente]"
        case "${REPLY,,}" in ''|c|cliente) MODE=cliente ;; d|demo) MODE=demo ;; *) die "Respuesta no válida: cliente o demo." ;; esac
    fi
    # install.sh no actualiza: se dice antes de descargar nada.
    if [ -f "$TPV_DIR/.env" ]; then
        local prev prev_mode
        prev="$(sed -n 's/^TPV_VERSION=//p' "$TPV_DIR/.env" | tail -1)"
        prev_mode="$(sed -n 's/^TPV_INSTALL_MODE=//p' "$TPV_DIR/.env" | tail -1)"
        if [ -n "$prev" ] && [ "$prev" != "$version" ] && ! { [ "$prev_mode" = demo ] && [ "$MODE" = cliente ]; }; then
            die "Este equipo ya tiene la TPV $prev, y esto solo instala. Para actualizarlo, desde el taller: tpv-desplegar <equipo> $version"
        fi
    fi
    if [ "$YES" = 0 ]; then
        ask "  ¿Instalar la $version en modo «$MODE»? [s/N]"
        case "${REPLY,,}" in s|si|sí) ;; *) die "Cancelado: no se ha instalado la TPV." ;; esac
    fi

    step "Descargando la $version (puede tardar unos minutos)"
    docker pull "$IMAGE@$digest" || die_b "La descarga no ha terminado. Vuelve a lanzar esto: sigue con lo que falte."
    ok "Descargada y comprobada con su digest"
    # Segunda barrera (la primera, en tpv-estable): una beta no se instala nunca desde aquí.
    local channel
    if ! channel="$(docker run --rm --network none --entrypoint php "$IMAGE@$digest" -r '
        $f = "/app/resources/changelog/changelog.json";
        foreach (json_decode((string) @file_get_contents($f), true)["versions"] ?? [] as $v) {
            if ($v["version"] === $argv[1]) { echo $v["channel"] ?? ""; }
        }' "$version" 2>"$err")"; then
        die_b "La imagen descargada no arranca: $(grep -v '^$' "$err" | head -1). Mira el espacio (df -h) y el estado de Docker (sudo journalctl -u docker -n 50)."
    fi
    [ "$channel" = estable ] || die_b "La $version figura como «${channel:-sin canal}» en sus novedades, no como estable: no se instala."

    step "Instalador de la $version"
    local dir="$WORK/tpv-$version"
    mkdir "$dir"
    docker run --rm --network none --entrypoint tar "$IMAGE@$digest" -C /app -cf - install.sh scripts docker-compose.prod.yml docker/production/env.example \
        | tar -x --no-same-owner -C "$dir" || die_b "No se ha podido extraer el instalador de la imagen."
    echo "$version" > "$dir/.tpv-version"
    ok "Extraído de la propia imagen"
    # Ya no hace falta la credencial.
    rm -rf "$WORK/docker"; unset DOCKER_CONFIG

    local args=(--imagen "$IMAGE@$digest")
    [ "$MODE" != demo ] || args+=("--demo${DEMO:+=$DEMO}")
    [ "$REMOTE_DESKTOP" = 0 ] || args+=(--escritorio-remoto)
    if ! bash "$dir/install.sh" "${args[@]}"; then
        die_b "La instalación no ha terminado: el motivo está justo encima. Corrígelo y vuelve a lanzar «sudo bash instalar.sh»: no se pierden datos ni claves."
    fi
    printf '\n\033[32m✓ TPV %s instalada.\033[0m Sigue con la guía: guarda las credenciales y crea el administrador en /admin.\n' "$version"
}

# En una función y al final: si el fichero llega cortado, no se ejecuta a medias.
main "$@"
