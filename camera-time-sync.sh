#!/usr/bin/env bash
#
# Verifica y corrige el reloj de cámaras Hikvision y Vivotek.
# El inventario puede contener las credenciales directamente y debe tener permisos 600.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CAMERA_TIME_CONFIG:-${SCRIPT_DIR}/camera-time-sync.conf}"
REPORT_DIR="${CAMERA_TIME_REPORT_DIR:-${SCRIPT_DIR}/camera-time-reports}"
INTERVAL_SECONDS="${CAMERA_TIME_INTERVAL_SECONDS:-18000}"
TOLERANCE_SECONDS="${CAMERA_TIME_TOLERANCE_SECONDS:-1}"
CONNECT_TIMEOUT="${CAMERA_TIME_CONNECT_TIMEOUT:-5}"
REQUEST_TIMEOUT="${CAMERA_TIME_REQUEST_TIMEOUT:-15}"
MODE="once"
DRY_RUN=0

usage() {
    cat <<'EOF'
Uso:
  camera-time-sync.sh [--once|--daemon] [opciones]

Opciones:
  --once                 Ejecuta una revisión y termina (predeterminado).
  --daemon               Revisa continuamente cada 5 horas.
  --config RUTA          Inventario de cámaras.
  --report-dir RUTA      Directorio para reportes CSV y Markdown.
  --interval SEGUNDOS    Intervalo del modo daemon (default: 18000).
  --tolerance SEGUNDOS   Desfase máximo permitido (default: 1).
  --dry-run               Detecta, pero no cambia relojes.
  -h, --help              Muestra esta ayuda.

Formato del inventario:
  enabled|vendor|name|url|username|password|timezone|rtsp_url

Ejemplo:
  1|hikvision|Carril 8|http://10.0.0.21|admin|clave|America/Mexico_City|rtsp://...
EOF
}

while (($#)); do
    case "$1" in
        --once) MODE="once" ;;
        --daemon) MODE="daemon" ;;
        --config) CONFIG_FILE="${2:?Falta la ruta de --config}"; shift ;;
        --report-dir) REPORT_DIR="${2:?Falta la ruta de --report-dir}"; shift ;;
        --interval) INTERVAL_SECONDS="${2:?Falta el valor de --interval}"; shift ;;
        --tolerance) TOLERANCE_SECONDS="${2:?Falta el valor de --tolerance}"; shift ;;
        --dry-run) DRY_RUN=1 ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'Opción desconocida: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

for value in "$INTERVAL_SECONDS" "$TOLERANCE_SECONDS" "$CONNECT_TIMEOUT" "$REQUEST_TIMEOUT"; do
    [[ "$value" =~ ^[0-9]+$ ]] || {
        printf 'Los intervalos y tiempos deben ser enteros positivos.\n' >&2
        exit 2
    }
done

for command in curl date awk sed flock; do
    command -v "$command" >/dev/null 2>&1 || {
        printf 'Dependencia requerida no encontrada: %s\n' "$command" >&2
        exit 2
    }
done

[[ -r "$CONFIG_FILE" ]] || {
    printf 'No se puede leer el inventario: %s\n' "$CONFIG_FILE" >&2
    exit 2
}

mkdir -p "$REPORT_DIR"
exec 9>"${REPORT_DIR}/.camera-time-sync.lock"
flock -n 9 || {
    printf 'Ya existe otra ejecución de camera-time-sync.sh.\n' >&2
    exit 1
}

trim() {
    local value="$1"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

absolute() {
    local value="$1"
    ((value < 0)) && value=$((-value))
    printf '%s' "$value"
}

xml_value() {
    local tag="$1"
    sed -n "s:.*<${tag}>\\([^<]*\\)</${tag}>.*:\\1:p" | head -n 1
}

vivotek_value() {
    local key="$1"
    sed -n \
        -e "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*['\"]\\{0,1\\}\\([^'\"]*\\)['\"]\\{0,1\\}[[:space:]]*$/\\1/p" \
        -e "s/^[[:space:]]*system[._]${key}[[:space:]]*=[[:space:]]*['\"]\\{0,1\\}\\([^'\"]*\\)['\"]\\{0,1\\}[[:space:]]*$/\\1/p" \
        | head -n 1
}

camera_curl() {
    local method="$1"
    local url="$2"
    local username="$3"
    local password="$4"
    shift 4

    curl --silent --show-error --fail --anyauth \
        --connect-timeout "$CONNECT_TIMEOUT" \
        --max-time "$REQUEST_TIMEOUT" \
        --request "$method" \
        --user "${username}:${password}" \
        "$@" "$url"
}

camera_epoch_hikvision() {
    local base_url="$1" username="$2" password="$3" timezone="$4"
    local response local_time

    response="$(camera_curl GET "${base_url}/ISAPI/System/time" "$username" "$password")" || return 1
    local_time="$(printf '%s' "$response" | xml_value localTime)"
    [[ -n "$local_time" ]] || return 1
    TZ="$timezone" date -d "$local_time" +%s 2>/dev/null
}

camera_epoch_vivotek() {
    local base_url="$1" username="$2" password="$3" timezone="$4"
    local response camera_date camera_time camera_datetime

    response="$(camera_curl GET \
        "${base_url}/cgi-bin/admin/getparam.cgi?system_date&system_time&system_datetime" \
        "$username" "$password")" || return 1

    camera_date="$(printf '%s\n' "$response" | vivotek_value date)"
    camera_time="$(printf '%s\n' "$response" | vivotek_value time)"
    if [[ -n "$camera_date" && -n "$camera_time" ]]; then
        TZ="$timezone" date -d "${camera_date//\//-} ${camera_time}" +%s 2>/dev/null
        return
    fi

    camera_datetime="$(printf '%s\n' "$response" | vivotek_value datetime)"
    [[ "$camera_datetime" =~ ^([0-9]{2})([0-9]{2})([0-9]{2})([0-9]{4})\.([0-9]{2})$ ]] || return 1
    TZ="$timezone" date -d \
        "${BASH_REMATCH[4]}-${BASH_REMATCH[1]}-${BASH_REMATCH[2]} ${BASH_REMATCH[3]}:${BASH_REMATCH[5]}:00" \
        +%s 2>/dev/null
}

sync_hikvision() {
    local base_url="$1" username="$2" password="$3" timezone="$4"
    local current local_time camera_timezone namespace payload

    current="$(camera_curl GET "${base_url}/ISAPI/System/time" "$username" "$password")" || return 1
    camera_timezone="$(printf '%s' "$current" | xml_value timeZone)"
    namespace="$(
        printf '%s' "$current" |
            sed -n 's/.*xmlns="\([^"]*\)".*/\1/p' |
            head -n 1
    )"
    [[ -n "$namespace" ]] || namespace="http://www.hikvision.com/ver20/XMLSchema"
    [[ -n "$camera_timezone" ]] || camera_timezone="CST+6:00:00"
    local_time="$(TZ="$timezone" date '+%Y-%m-%dT%H:%M:%S%:z')"
    payload="<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<Time xmlns=\"${namespace}\" version=\"2.0\">
  <timeMode>manual</timeMode>
  <localTime>${local_time}</localTime>
  <timeZone>${camera_timezone}</timeZone>
</Time>"

    camera_curl PUT "${base_url}/ISAPI/System/time" "$username" "$password" \
        --header 'Content-Type: application/xml' \
        --data-binary "$payload" >/dev/null
}

sync_vivotek() {
    local base_url="$1" username="$2" password="$3" timezone="$4"
    local camera_date camera_time

    camera_date="$(TZ="$timezone" date '+%Y/%m/%d')"
    camera_time="$(TZ="$timezone" date '+%H:%M:%S')"
    camera_curl GET "${base_url}/cgi-bin/admin/setparam.cgi" "$username" "$password" \
        --get \
        --data-urlencode "system_date=${camera_date}" \
        --data-urlencode "system_time=${camera_time}" >/dev/null
}

read_camera_epoch() {
    local vendor="$1"
    shift
    case "$vendor" in
        hikvision) camera_epoch_hikvision "$@" ;;
        vivotek) camera_epoch_vivotek "$@" ;;
        *) return 2 ;;
    esac
}

sync_camera() {
    local vendor="$1"
    shift
    case "$vendor" in
        hikvision) sync_hikvision "$@" ;;
        vivotek) sync_vivotek "$@" ;;
        *) return 2 ;;
    esac
}

csv_escape() {
    local value="${1//\"/\"\"}"
    printf '"%s"' "$value"
}

run_check() {
    local run_id started_at report_tmp report_file csv_file
    local total=0 ok=0 changed=0 failed=0 skipped=0
    local enabled vendor name base_url username password timezone rtsp_url
    local camera_epoch server_epoch drift abs_drift status detail verified_epoch verified_drift

    run_id="$(date -u '+%Y%m%dT%H%M%SZ')"
    started_at="$(date --iso-8601=seconds)"
    report_file="${REPORT_DIR}/check-${run_id}.md"
    report_tmp="${report_file}.tmp"
    csv_file="${REPORT_DIR}/history.csv"

    if [[ ! -e "$csv_file" ]]; then
        printf 'checked_at,name,vendor,url,status,drift_seconds,detail\n' >"$csv_file"
    fi

    {
        printf '# Revisión de reloj de cámaras\n\n'
        printf -- '- Inicio: `%s`\n' "$started_at"
        printf -- '- Servidor: `%s`\n' "$(hostname)"
        printf -- '- Tolerancia: `%s segundos`\n' "$TOLERANCE_SECONDS"
        printf -- '- Modo: `%s`\n\n' "$([[ "$DRY_RUN" == 1 ]] && printf dry-run || printf active)"
        printf '## Checklist\n\n'
    } >"$report_tmp"

    while IFS='|' read -r enabled vendor name base_url username password timezone rtsp_url _extra; do
        enabled="$(trim "${enabled:-}")"
        [[ -z "$enabled" || "$enabled" == \#* ]] && continue

        vendor="$(trim "${vendor:-}")"
        name="$(trim "${name:-}")"
        base_url="$(trim "${base_url:-}")"
        username="$(trim "${username:-}")"
        password="$(trim "${password:-}")"
        timezone="$(trim "${timezone:-}")"
        rtsp_url="$(trim "${rtsp_url:-}")"
        base_url="${base_url%/}"
        total=$((total + 1))

        if [[ "$enabled" != 1 ]]; then
            status="SKIPPED"
            detail="Cámara deshabilitada en el inventario"
            drift=""
            skipped=$((skipped + 1))
        elif [[ ! "$vendor" =~ ^(hikvision|vivotek)$ ]]; then
            status="ERROR"
            detail="Fabricante no soportado: ${vendor}"
            drift=""
            failed=$((failed + 1))
        elif [[ -z "$name" || -z "$base_url" || -z "$username" || -z "$password" || -z "$timezone" ]]; then
            status="ERROR"
            detail="Fila incompleta en el inventario"
            drift=""
            failed=$((failed + 1))
        else
            server_epoch="$(date +%s)"
            if camera_epoch="$(read_camera_epoch "$vendor" "$base_url" "$username" "$password" "$timezone")"; then
                drift=$((camera_epoch - server_epoch))
                abs_drift="$(absolute "$drift")"
                if ((abs_drift <= TOLERANCE_SECONDS)); then
                    status="OK"
                    detail="Reloj dentro de tolerancia"
                    ok=$((ok + 1))
                elif ((DRY_RUN == 1)); then
                    status="DRIFT"
                    detail="Requiere corrección; dry-run no aplicó cambios"
                    failed=$((failed + 1))
                elif sync_camera "$vendor" "$base_url" "$username" "$password" "$timezone"; then
                    sleep 2
                    if verified_epoch="$(read_camera_epoch "$vendor" "$base_url" "$username" "$password" "$timezone")"; then
                        verified_drift=$((verified_epoch - $(date +%s)))
                        if (( $(absolute "$verified_drift") <= TOLERANCE_SECONDS )); then
                            status="CORRECTED"
                            detail="Desfase anterior ${drift}s; verificación ${verified_drift}s"
                            drift="$verified_drift"
                            changed=$((changed + 1))
                        else
                            status="ERROR"
                            detail="Se escribió el reloj, pero la verificación quedó en ${verified_drift}s"
                            drift="$verified_drift"
                            failed=$((failed + 1))
                        fi
                    else
                        status="ERROR"
                        detail="Se escribió el reloj, pero no pudo verificarse"
                        failed=$((failed + 1))
                    fi
                else
                    status="ERROR"
                    detail="La cámara rechazó la corrección"
                    failed=$((failed + 1))
                fi
            else
                status="ERROR"
                detail="No se pudo consultar la hora por la API ${vendor}"
                drift=""
                failed=$((failed + 1))
            fi
        fi

        case "$status" in
            OK) marker='x' ;;
            CORRECTED) marker='!' ;;
            SKIPPED) marker='-' ;;
            *) marker=' ' ;;
        esac
        printf -- '- [%s] **%s** (%s): `%s`%s\n' \
            "$marker" "$name" "$vendor" "$status" \
            "$([[ -n "$drift" ]] && printf ' — desfase %ss' "$drift")" >>"$report_tmp"
        printf '  %s\n' "$detail" >>"$report_tmp"

        {
            csv_escape "$started_at"; printf ','
            csv_escape "$name"; printf ','
            csv_escape "$vendor"; printf ','
            csv_escape "$base_url"; printf ','
            csv_escape "$status"; printf ','
            csv_escape "$drift"; printf ','
            csv_escape "$detail"; printf '\n'
        } >>"$csv_file"
    done <"$CONFIG_FILE"

    {
        printf '\n## Resumen\n\n'
        printf -- '- Cámaras inventariadas: **%s**\n' "$total"
        printf -- '- Correctas: **%s**\n' "$ok"
        printf -- '- Corregidas: **%s**\n' "$changed"
        printf -- '- Errores o desfases pendientes: **%s**\n' "$failed"
        printf -- '- Omitidas: **%s**\n' "$skipped"
        printf -- '- Finalización: `%s`\n' "$(date --iso-8601=seconds)"
    } >>"$report_tmp"

    mv "$report_tmp" "$report_file"
    cp "$report_file" "${REPORT_DIR}/latest.md"
    printf '%s | cámaras=%s correctas=%s corregidas=%s errores=%s omitidas=%s | %s\n' \
        "$(date --iso-8601=seconds)" "$total" "$ok" "$changed" "$failed" "$skipped" "$report_file"

    ((failed == 0))
}

if [[ "$MODE" == "once" ]]; then
    run_check
    exit $?
fi

while :; do
    run_check || true
    sleep "$INTERVAL_SECONDS"
done
