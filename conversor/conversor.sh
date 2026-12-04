#!/bin/bash
# ============================================================================
# conversor.sh — Conversor de VÍDEOS y FOTOS con reanudación
#
# Uso:
#   conversor.sh <origen> <destino> [flags]
#
# Flags:
#   --video             Convierte vídeos a H.264 CRF28 (tope 1080p, faststart,
#                       audio EBU R128 -14 LUFS AAC 128k, tone-mapping HDR->SDR).
#   --fotos             Convierte fotos JPEG con jpegli (cjpegli, contenedor
#                       podman) a la calidad indicada (por defecto 90).
#   --calidad-foto N    Calidad de fotos 70-95 (por defecto 90).
#   --mes               Organiza la salida en subdirectorios AÑO/MES (2026/11)
#                       según la fecha del fichero (metadatos o nombre).
#   --borrar-originales Borra el origen SOLO tras convertir y validar.
#
# Sin --mes se conserva la estructura de directorios del origen.
# Reanudable: los ficheros ya convertidos se guardan en <destino>/.conversor.done
# y se omiten en ejecuciones posteriores. Puede interrumpirse y continuar.
# El Dockerfile (cjpegli.Dockerfile) debe estar a la altura de este script;
# si no existe la imagen jpegli en podman, este script la construye.
# ============================================================================
set -uo pipefail
export LC_ALL=C

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DOCKERFILE="$SCRIPT_DIR/cjpegli.Dockerfile"
JXL_IMG="localhost/local/cjpegli"

usage() {
    sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
}

log() { local ts; ts=$(date '+%Y-%m-%d %H:%M:%S'); echo "[$ts] $*"; echo "[$ts] $*" >> "$LOG"; }

# ---------------------------------------------------------------------------
# Argumentos
# ---------------------------------------------------------------------------
[ $# -lt 2 ] && usage
ORIGEN=$(realpath -m "${1:?}")
DESTINO=$(realpath -m "${2:?}")
shift 2
DO_VIDEO=0; DO_FOTOS=0; CALIDAD_FOTO=90; MES=0; BORRAR=0
while [ $# -gt 0 ]; do
    case "$1" in
        --video)              DO_VIDEO=1 ;;
        --fotos)              DO_FOTOS=1 ;;
        --calidad-foto)       CALIDAD_FOTO="${2:?--calidad-foto necesita un valor}"; shift ;;
        --mes)                MES=1 ;;
        --borrar-originales)  BORRAR=1 ;;
        -h|--help)            usage ;;
        *) echo "Opción desconocida: $1"; usage ;;
    esac
    shift
done
if ! [[ "$CALIDAD_FOTO" =~ ^[0-9]+$ ]] || [ "$CALIDAD_FOTO" -lt 70 ] || [ "$CALIDAD_FOTO" -gt 95 ]; then
    echo "ERROR: --calidad-foto debe ser un número entre 70 y 95 (recibido: '$CALIDAD_FOTO')"; exit 1
fi
[ "$DO_VIDEO" -eq 0 ] && [ "$DO_FOTOS" -eq 0 ] && { echo "ERROR: indica al menos --video o --fotos"; usage; }
if [ ! -d "$ORIGEN" ]; then
    hint=""
    case "$ORIGEN" in *\\*) hint=" — ojo: la ruta contiene '\\'; si venía de p.ej. 'Google\ Fotos', quita las barras invertidas dentro de las comillas." ;; esac
    echo "ERROR: el origen no existe o no es un directorio: $ORIGEN$hint"
    exit 1
fi

mkdir -p "$DESTINO"
LOG="$DESTINO/.conversor.log"
DONE_FILE="$DESTINO/.conversor.done"
LOCK_FILE="$DESTINO/.conversor.lock"

# Bloqueo de ejecución única
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "ya hay una instancia ejecutándose (lock $LOCK_FILE); abortando."
    exit 0
fi

# Cargar ficheros ya convertidos (estado de reanudación)
declare -A DONE
if [ -f "$DONE_FILE" ]; then
    while IFS=$'\t' read -r _src _dst _rest; do
        [ -n "$_src" ] && DONE["$_src"]=1
    done < "$DONE_FILE"
fi

# ---------------------------------------------------------------------------
# jpegli: asegurar el contenedor (o fallback a cjpeg)
# ---------------------------------------------------------------------------
ENCODER_IMAGE=""   # se rellena si usamos contenedor
use_jpegli_cmd() { # imprime "host" o "podman", o fallback
    if command -v cjpegli >/dev/null 2>&1; then echo host;
    elif podman image exists "$JXL_IMG" >/dev/null 2>&1; then echo podman;
    elif command -v podman >/dev/null 2>&1 && [ -f "$DOCKERFILE" ]; then
        log "No existe la imagen $JXL_IMG; construyéndola desde $DOCKERFILE..."
        pkgs=""; cd "$SCRIPT_DIR" && podman build -t "$JXL_IMG" -f "$DOCKERFILE" "$SCRIPT_DIR" >>"$LOG" 2>&1 \
            && podman image exists "$JXL_IMG" >/dev/null 2>&1 && echo podman \
            || echo none
    else echo none; fi
}
ENC=$(use_jpegli_cmd)
[ "$ENC" = "none" ] && { log "AVISO: sin cjpegli (ni contenedor); usaré libjpeg-turbo (cjpeg)."; }
log "inicio: video=$DO_VIDEO fotos=$DO_FOTOS calidad_foto=$CALIDAD_FOTO mes=$MES borrar=$BORRAR encoder=$ENC"
log "herramientas: exiftool=$([ -x "$(command -v exiftool)" ] && echo si || echo NO) djpeg=$([ -x "$(command -v djpeg)" ] && echo si || echo NO) cjpeg=$([ -x "$(command -v cjpeg)" ] && echo si || echo NO) cjpegli=$([ -x "$(command -v cjpegli)" ] && echo si || echo NO) podman=$([ -x "$(command -v podman)" ] && echo si || echo NO) imagen_jpegli=$(podman image exists "$JXL_IMG" 2>/dev/null && echo si || echo NO)"

# ---------------------------------------------------------------------------
# Utilidades
# ---------------------------------------------------------------------------
# Salida "YYYY MM" de un fichero (metadatos -> nombre -> mtime)
get_file_date() { # $1=fichero  -> imprime "YYYY MM"
    local f="$1" y="" m="" t=""
    # 1) exiftool (fotos y vídeos). '0000:00:00' = sin fecha real -> ignorar.
    t=$(exiftool -s3 -DateTimeOriginal "$f" 2>/dev/null | head -1)
    [ -z "$t" ] && t=$(exiftool -s3 -CreateDate "$f" 2>/dev/null | head -1)
    if [[ "$t" =~ ([0-9]{4}):([0-9]{2}):[0-9]{2} ]]; then y=${BASH_REMATCH[1]}; m=${BASH_REMATCH[2]}
    elif [[ "$t" =~ ([0-9]{4})-([0-9]{2})-[0-9]{2} ]]; then y=${BASH_REMATCH[1]}; m=${BASH_REMATCH[2]}
    fi
    [ "$y" = "0000" ] && { y=""; m=""; }
    # 2) ffprobe creation_time (vídeos sin tags de fecha)
    if [ -z "$y" ]; then
        t=$(ffprobe -v error -show_entries format_tags=creation_time -of default=noprint_wrappers=1:nokey=1 "$f" 2>/dev/null | head -1)
        if [[ "$t" =~ ([0-9]{4})-([0-9]{2})-[0-9]{2} ]]; then y=${BASH_REMATCH[1]}; m=${BASH_REMATCH[2]}; fi
        [ "$y" = "0000" ] && { y=""; m=""; }
    fi
    # 3) nombre del fichero (yyyymmdd, yyyy-mm-dd, ddmmyyyy, dd-mm-yyyy, ...)
    if [ -z "$y" ]; then
        local n=""; n=$(basename "$f")
        if   [[ "$n" =~ (19[0-9]{2}|20[0-9]{2})([01][0-9])([0-3][0-9]) ]]; then
            y=${BASH_REMATCH[1]}; m=${BASH_REMATCH[2]}                 # yyyymmdd (8 dígitos)
        elif [[ "$n" =~ (19[0-9]{2}|20[0-9]{2})[-_./]([01][0-9])[-_./]([0-3][0-9]) ]]; then
            y=${BASH_REMATCH[1]}; m=${BASH_REMATCH[2]}                 # yyyy-mm-dd
        elif [[ "$n" =~ ([0-3][0-9])([01][0-9])(19[0-9]{2}|20[0-9]{2}) ]]; then
            y=${BASH_REMATCH[3]}; m=${BASH_REMATCH[2]}                 # ddmmyyyy (8 dígitos)
        elif [[ "$n" =~ ([0-3][0-9])[-_./]([01][0-9])[-_./](19[0-9]{2}|20[0-9]{2}) ]]; then
            y=${BASH_REMATCH[3]}; m=${BASH_REMATCH[2]}                 # dd-mm-yyyy
        fi
    fi
    # 4) sidecar de Google Photos (photoTakenTime) — fecha real de captura
    #    para ficheros sin metadatos (mtime de descarga != fecha de la foto).
    if [ -z "$y" ]; then
        local ep; ep=$(json_gp_meta "$f" | awk '{print $1}')
        if [ -n "$ep" ] && [ "$ep" -gt 0 ] 2>/dev/null; then
            y=$(date -d "@$ep" '+%Y' 2>/dev/null)
            m=$(date -d "@$ep" '+%m' 2>/dev/null)
        fi
    fi
    # Sanidad
    if [ -n "$y" ] && [ "$m" -ge 1 ] 2>/dev/null && [ "$m" -le 12 ] 2>/dev/null && [ "$y" -ge 1970 ] 2>/dev/null; then
        printf "%s %s" "$y" "$m"
    else
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] AVISO: fecha no determinada para '$f'; usaré mtime." >> "$LOG"
        date -r "$f" "+%Y %m"
    fi
}

# Nombre de salida único dentro de un directorio
unique_name() { # $1=dir $2=nombre
    local dir="$1" name="$2" base ext i=1
    [ ! -e "$dir/$name" ] && { echo "$name"; return; }
    base="${name%.*}"; ext="${name##*.}"
    while [ -e "$dir/${base}__$i.$ext" ]; do i=$((i+1)); done
    echo "${base}__$i.$ext"
}

# Ruta de salida según --mes o estructura original
output_path() { # $1=origen_abs $2=nombre_salida  -> imprime ruta destino
    local f="$1" name="$2" y m d
    if [ "$MES" -eq 1 ]; then
        read -r y m <<< "$(get_file_date "$f")"
        d="$DESTINO/$y/$m"
    else
        d="$DESTINO/$(dirname "${f#"$ORIGEN"/}")"
        [ "$d" = "$DESTINO/." ] && d="$DESTINO"
    fi
    mkdir -p "$d"
    echo "$d/$(unique_name "$d" "$name")"
}

# Copia de metadatos completa (fotos): todos + orientación + fechas. Opcional (si falta exiftool se omite).
copy_meta_foto() { # $1=origen $2=destino
    command -v exiftool >/dev/null 2>&1 || return 0
    exiftool -overwrite_original -q -TagsFromFile "$1" -all:all \
        -Orientation -DateTimeOriginal -CreateDate "$2" >/dev/null 2>&1
}

# Dimensiones "WxH" de un fichero (ffprobe primero; exiftool como alternativo)
dims_of() { # $1=fichero
    local d
    d=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height \
        -of csv=p=0 "$1" 2>/dev/null | head -1)
    if [ -z "$d" ] && command -v exiftool >/dev/null 2>&1; then
        d=$(exiftool -s3 -ImageWidth -ImageHeight "$1" 2>/dev/null | tr '\n' 'x' | sed 's/x$//')
    fi
    echo "$d"
}

# Ejecuta exiftool DENTRO del contenedor sobre un fichero del host.
# $1=fichero del host; resto de argumentos van a exiftool.
# Monta el directorio del fichero en /m y opera sobre su basename.
exif_in() { # $1=fichero [args...]
    [ -n "$ENC" ] || return 1
    local target="$1"; shift
    local dir base
    dir=$(dirname "$target"); base=$(basename "$target")
    podman run --rm --user root -v "$dir:/m:Z" "$JXL_IMG" exiftool "$@" "/m/$base" 2>/dev/null
}

# Lee el sidecar de Google Photos (<fichero>.supplemental-metadata.json).
# Devuelve "epoch lat lon alt" (lat/lon solo si no son 0). "" si no hay sidecar.
json_gp_meta() { # $1=fichero
    local f="$1" j dir base
    j="$f.supplemental-metadata.json"
    [ -f "$j" ] || return 0
    dir=$(dirname "$j"); base=$(basename "$j")
    [ -n "$ENC" ] || return 0
    podman run --rm --user root -v "$j:/m/$base:Z" "$JXL_IMG" sh -c \
        "jq -r '[.photoTakenTime.timestamp // empty] + (if (.geoData.latitude? // 0) != 0 and (.geoData.longitude? // 0) != 0 then [(.geoData.latitude|tostring),(.geoData.longitude|tostring),(.geoData.altitude? // 0|tostring)] else [] end) | @tsv' /m/$base" 2>/dev/null
}

# Incrusta fecha captura y GPS en un fichero de destino (foto o vídeo)
# SOLO para rellenar huecos: si el destino ya tiene el campo, no lo toca.
# $1=destino $2=epoch $3=lat $4=lon $5=alt
embed_meta() { # $1=destino $2=epoch $3=lat $4=lon $5=alt
    local dest="$1" epoch="${2:-}" lat="${3:-}" lon="${4:-}" alt="${5:-}"
    [ -n "$ENC" ] || return 0
    [ -f "$dest" ] && [ -n "$epoch" ] || return 0
    local args=() v
    # fecha captura si falta
    v=$(exif_in "$dest" -s3 -DateTimeOriginal -CreateDate | head -1)
    if [ -z "$(echo "$v" | tr -d '[:space:]')" ]; then
        local iso; iso=$(date -d "@$epoch" '+%Y:%m:%d %H:%M:%S' 2>/dev/null)
        [ -n "$iso" ] && args+=( -DateTimeOriginal="$iso" -CreateDate="$iso" -ModifyDate="$iso" )
    fi
    # GPS si falta y hay datos no nulos
    if [ -n "$lat" ] && [ -n "$lon" ] && [ "$lat" != "0.0" ] && [ "$lon" != "0.0" ]; then
        local gps; gps=$(exif_in "$dest" -s3 -Composite:GPSLatitude | head -1 | tr -d '[:space:]')
        if [ -z "$gps" ]; then
            local latref=N lonref=E
            [[ "$lat" == -* ]] && { latref=S; lat=${lat#-}; }
            [[ "$lon" == -* ]] && { lonref=W; lon=${lon#-}; }
            args+=( -GPSLatitude="$lat" -GPSLatitudeRef="$latref"
                    -GPSLongitude="$lon" -GPSLongitudeRef="$lonref" )
            [ -n "$alt" ] && [ "$alt" != "0.0" ] && args+=( -GPSAltitude="$alt" )
        fi
    fi
    [ "${#args[@]}" -gt 0 ] && { exif_in "$dest" -overwrite_original -P "${args[@]}"; } >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# Conversión de vídeo (H.264 CRF28, HDR->SDR, -.14 LUFS AAC)
# ---------------------------------------------------------------------------
convert_video() { # $1=origen  -> imprime ruta salida ("" si falla)
    local f="$1" ext="${1##*.}"
    local base; base=$(basename "$f" ".$ext")
    local name="${base}_H264.mp4"
    local out; out=$(output_path "$f" "$name")
    local tmp work; work=$(mktemp -d); trap 'rm -rf "$work"' RETURN
    local tmp_out="$work/${base}_H264.mp4"
    local gp; gp=$(json_gp_meta "$f")   # "epoch lat lon alt" del sidecar ("" si no hay)

    # HDR?
    local ct; ct=$(ffprobe -v error -select_streams v:0 -show_entries stream=color_transfer \
        -of default=noprint_wrappers=1:nokey=1 "$f" 2>/dev/null | head -1 | tr -d ',\r; \t')
    local IS_HDR=0; case "$ct" in smpte2084|arib-std-b67) IS_HDR=1;; esac

    # audio?
    local has_audio; has_audio=$(ffprobe -v error -select_streams a -show_entries stream=index \
        -of default=noprint_wrappers=1:nokey=1 "$f" 2>/dev/null | head -1 | tr -d ',\r; \t')

    # loudnorm -14 2 pasadas
    local loud="loudnorm=I=-14:TP=-1.5:LRA=11"
    if [ -n "$has_audio" ]; then
        local m mi mt ml mth of
        m=$(ffmpeg -hide_banner -nostats -i "$f" -vn -map_metadata -1 \
            -af loudnorm=I=-14:TP=-1.5:LRA=11:print_format=json -f null - 2>&1 | sed -n '/^{/,/^}/p')
        mi=$(printf '%s' "$m"|grep -oE '"input_i" *: *"[^"]*"'|sed -E 's/.*: *"([^"]*)".*/\1/')
        mt=$(printf '%s' "$m"|grep -oE '"input_tp" *: *"[^"]*"'|sed -E 's/.*: *"([^"]*)".*/\1/')
        ml=$(printf '%s' "$m"|grep -oE '"input_lra" *: *"[^"]*"'|sed -E 's/.*: *"([^"]*)".*/\1/')
        mth=$(printf '%s' "$m"|grep -oE '"input_thresh" *: *"[^"]*"'|sed -E 's/.*: *"([^"]*)".*/\1/')
        of=$(printf '%s' "$m"|grep -oE '"target_offset" *: *"[^"]*"'|sed -E 's/.*: *"([^"]*)".*/\1/')
        # Silencio absoluto: input_i=-inf -> no usar valores medidos (fallaría "linear=true")
        if [ -n "$mi" ] && [ -n "$mt" ] && [ "$mi" != "-inf" ]; then
            loud="$loud:measured_I=$mi:measured_TP=$mt:measured_LRA=$ml:measured_thresh=$mth:offset=$of:linear=true"
        fi
    fi

    local vf="scale=min(iw\,1920):min(ih\,1920):force_original_aspect_ratio=decrease:flags=lanczos"
    [ "$IS_HDR" -eq 1 ] && vf="$vf,libplacebo=tonemapping=hable:colorspace=bt709:color_primaries=bt709:color_trc=bt709:range=tv:format=yuv420p"

    local -a aopts=()
    [ -n "$has_audio" ] && aopts=( -af "$loud" -ar 48000 -c:a aac -b:a 128k )

    if ! ffmpeg -nostdin -hide_banner -i "$f" -map 0:v:0 -map '0:a:0?' -map_metadata 0 \
            -vf "$vf" -c:v libx264 -crf 28 -preset medium -profile:v high -pix_fmt yuv420p \
            -color_primaries bt709 -color_trc bt709 -colorspace bt709 \
            "${aopts[@]}" -movflags +faststart -y "$tmp_out" >>"$LOG" 2>&1; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR convirtiendo vídeo $(basename "$f")" >> "$LOG"
        return 1
    fi
    # validar
    if ! ffprobe -v error -i "$tmp_out" >/dev/null 2>&1 || [ ! -s "$tmp_out" ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: vídeo '$tmp_out' no válido" >> "$LOG"
        return 1
    fi
    # Garantía: si el convertido NO es más pequeño, se conserva el original tal cual
    local ob nb
    ob=$(stat -c %s "$f"); nb=$(stat -c %s "$tmp_out")
    if [ "$nb" -lt "$ob" ]; then
        mv -f "$tmp_out" "$out"
        embed_meta "$out" $gp
        echo "$out"
    else
        rm -f "$tmp_out"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] sin mejora en $(basename "$f") ($ob -> $nb bytes): se copia el original sin recodificar." >> "$LOG"
        local out2
        out2=$(output_path "$f" "$(basename "$f")")
        cp -p "$f" "$out2"
        embed_meta "$out2" $gp
        echo "$out2"
    fi
}

# ---------------------------------------------------------------------------
# Conversión de foto JPEG (jpegli q, metadatos intactos)
# ---------------------------------------------------------------------------
convert_foto() { # $1=origen  -> imprime ruta salida ("" si falla)
    local f="$1" base out
    base=$(basename "$f"); base="${base%.*}"   # nombre sin extensión
    out=$(output_path "$f" "$base.jpg")
    local gp; gp=$(json_gp_meta "$f")   # "epoch lat lon alt" del sidecar ("" si no hay)
    local work; work=$(mktemp -d); trap 'rm -rf "$work"' RETURN
    local ppm="$work/in.ppm" tmp="$work/out.jpg" rc=0

    local enc_ok=0
    # 1) jpegli (contenedor o binario)
    if [ "$ENC" = "podman" ]; then
        # Pipeline completo en el contenedor: djpeg (PPM) -> cjpegli -> cjpeg -> ffmpeg
        cp -p "$f" "$work/in.jpg"
        podman run --rm --user root -v "$work:/m:Z" "$JXL_IMG" sh -c \
            "djpeg -ppm /m/in.jpg > /m/in.ppm 2>/dev/null && \
               cjpegli --quality $CALIDAD_FOTO /m/in.ppm /m/out.jpg 2>/dev/null; \
             [ -s /m/out.jpg ] || djpeg -ppm /m/in.jpg 2>/dev/null | cjpeg -quality $CALIDAD_FOTO -optimize > /m/out.jpg 2>/dev/null; \
             [ -s /m/out.jpg ] || ffmpeg -hide_banner -loglevel error -noautorotate -i /m/in.jpg -q:v 3 -y /m/out.jpg 2>/dev/null" \
            >/dev/null 2>&1 && [ -s "$tmp" ] && enc_ok=1
    elif [ "$ENC" = "host" ]; then
        if djpeg -ppm "$f" > "$ppm" 2>/dev/null; then
            cjpegli --quality "$CALIDAD_FOTO" "$ppm" "$tmp" >/dev/null 2>&1 && enc_ok=1
        fi
        [ -s "$tmp" ] || enc_ok=0
        # 2) fallback libjpeg-turbo (cjpeg)
        if [ "$enc_ok" -eq 0 ] && command -v cjpeg >/dev/null 2>&1; then
            djpeg -ppm "$f" 2>/dev/null | cjpeg -quality "$CALIDAD_FOTO" -optimize > "$tmp" 2>/dev/null \
                && [ -s "$tmp" ] && enc_ok=1
        fi
    fi
    # 3) fallback ffmpeg (sin autorotación: la orientación se conserva via EXIF)
    if [ "$enc_ok" -eq 0 ]; then
        local qv=3; [ "$CALIDAD_FOTO" -ge 92 ] && qv=2
        [ "$CALIDAD_FOTO" -le 84 ] && qv=4; [ "$CALIDAD_FOTO" -le 76 ] && qv=5
        if [ "$ENC" = "podman" ]; then
            podman run --rm --user root -v "$work:/m:Z" "$JXL_IMG" \
                ffmpeg -hide_banner -loglevel error -noautorotate -i /m/in.jpg -q:v "$qv" -y /m/out.jpg \
                >/dev/null 2>&1 && [ -s "$tmp" ] && enc_ok=1
        elif command -v ffmpeg >/dev/null 2>&1; then
            ffmpeg -hide_banner -loglevel error -noautorotate -i "$f" -q:v "$qv" -y "$tmp" 2>/dev/null \
                && [ -s "$tmp" ] && enc_ok=1
        fi
    fi
    [ "$enc_ok" -eq 0 ] && { echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR codificando foto $(basename "$f") (sin jpegli ni cjpeg ni ffmpeg)" >> "$LOG"; return 1; }

    copy_meta_foto "$f" "$tmp"
    # validar: legible + dimensiones no cambian (ffprobe/exiftool)
    local fdim tdim
    fdim=$(dims_of "$f"); tdim=$(dims_of "$tmp")
    if [ -z "$tdim" ] || [ "$fdim" != "$tdim" ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: foto '$(basename "$f")' no válida o resolución cambiada ($fdim != $tdim)" >> "$LOG"
        return 1
    fi
    # Garantía: si el convertido NO es más pequeño, se conserva el original tal cual
    local ob nb
    ob=$(stat -c %s "$f"); nb=$(stat -c %s "$tmp")
    if [ "$nb" -ge "$ob" ]; then
        rm -f "$tmp"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] sin mejora en $(basename "$f") ($ob -> $nb bytes): se copia el original sin recodificar." >> "$LOG"
        local out2
        out2=$(output_path "$f" "$(basename "$f")")
        cp -p "$f" "$out2"
        embed_meta "$out2" $gp
        echo "$out2"
        return
    fi
    mv -f "$tmp" "$out"
    embed_meta "$out" $gp
    echo "$out"
}

# ---------------------------------------------------------------------------
# Proceso principal
# ---------------------------------------------------------------------------
n_ok=0; n_skip=0; n_err=0

# Concurrencia para fotos: numero de CPUs lógicos disponibles.
JOBS=$(nproc)

# Lista de archivos via readarray (robusto ante rutas con espacios/NULs y sin
# interacción de fds entre el bucle y los subprocesos pesados -> evita la
# corrupción intermitente de rutas largas). Los sidecars .json se EXCLUYEN:
# no son media y solo aportan metadatos (se leen bajo demanda).
FOTOS_TMP=$(mktemp); RESULT_TMP=$(mktemp)
trap 'rm -f "$FOTOS_TMP" "$RESULT_TMP"' EXIT
mapfile -d '' -t ARCHIVOS < <(find "$ORIGEN" -type f ! -path "$DESTINO/*" ! -name '*.json' -print0)

# Worker de foto (se lanza por xargs en paralelo). Cada ruta va una sola vez,
# asi que no hay duplicados en .done. Escribe OK/ERR en $RESULT_TMP para contar.
worker_foto() { # $1=ruta_absoluta
    local f="$1" out
    out=$(convert_foto "$f")
    if [ -n "$out" ]; then
        printf '%s\t%s\n' "$f" "$out" >> "$DONE_FILE"
        log "OK: $(basename "$f") -> $out"
        [ "$BORRAR" -eq 1 ] && { rm -f "$f" && log "borrado original: $f"; }
        printf 'ok\n' >> "$RESULT_TMP"
    else
        log "FALLÓ: $f"
        printf 'err\n' >> "$RESULT_TMP"
    fi
}

for f in "${ARCHIVOS[@]}"; do
    [ "${f#/}" = "$f" ] && f="/$f"          # garantizar ruta absoluta (¿quirk de read?)
    f=$(realpath -m "$f")
    [ -f "$f" ] || { n_err=$((n_err+1)); log "FALLÓ: $f (ruta no válida tras normalizar)"; continue; }
    [ "${DONE[$f]:-0}" -eq 1 ] && { n_skip=$((n_skip+1)); continue; }
    ext="${f##*.}"; ext=$(echo "$ext" | tr '[:upper:]' '[:lower:]')
    case "$ext" in
        mp4|mov|avi|mkv|webm|m4v|mts|m2ts|flv|wmv|3gp|mpg|mpeg|ts)
            [ "$DO_VIDEO" -eq 0 ] && continue
            out=$(convert_video "$f")
            if [ -n "$out" ]; then
                printf '%s\t%s\n' "$f" "$out" >> "$DONE_FILE"
                DONE["$f"]=1
                n_ok=$((n_ok+1))
                log "OK: $(basename "$f") -> $out"
                [ "$BORRAR" -eq 1 ] && { rm -f "$f" && log "borrado original: $f"; }
            else
                n_err=$((n_err+1))
                log "FALLÓ: $f"
            fi ;;
        jpg|jpeg)
            [ "$DO_FOTOS" -eq 0 ] && continue
            printf '%s\0' "$f" >> "$FOTOS_TMP" ;;
        *) continue ;;   # otros tipos no se tocan
    esac
done

# Fotos en paralelo. Se exportan funciones y variables a los sub-shells (bash -c).
if [ "$DO_FOTOS" -eq 1 ] && [ -s "$FOTOS_TMP" ]; then
    export -f worker_foto convert_foto json_gp_meta embed_meta exif_in \
        output_path unique_name get_file_date dims_of copy_meta_foto log
    export ENC JXL_IMG CALIDAD_FOTO MES ORIGEN DESTINO LOG DONE_FILE BORRAR \
        RESULT_TMP
    xargs -0 -n1 -P "$JOBS" bash -c 'worker_foto "$1"' _ < "$FOTOS_TMP"
    n_ok=$((n_ok + $(grep -c '^ok$' "$RESULT_TMP")))
    n_err=$((n_err + $(grep -c '^err$' "$RESULT_TMP")))
fi

log "fin: ok=$n_ok omitidos=$n_skip errores=$n_err"
exit 0
