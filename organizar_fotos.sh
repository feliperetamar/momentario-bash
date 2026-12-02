#!/bin/bash
#
# Script para organizar fotos y videos, con comprobaciones para evitar reconversiones.
# Optimizado para usar exiv2, paralelismo configurable y mejor manejo de álbumes.
#
# Uso: ./organizar_fotos.sh /ruta/a/origen /ruta/a/destino /ruta/para/videos_originales

# --- CONFIGURACIÓN Y VALIDACIÓN INICIAL ---

set -e

SINGLE_ALBUM_MODE=0

if [ "$1" == "--album" ]; then
    SINGLE_ALBUM_MODE=1
    shift
fi

if [ "$#" -ne 3 ]; then
    echo "Error: Se requieren 3 argumentos."
    if [ "$SINGLE_ALBUM_MODE" -eq 1 ]; then
        echo "Uso: $0 --album <directorio_album> <directorio_destino> <directorio_videos_originales>"
    else
        echo "Uso: $0 <directorio_origen> <directorio_destino> <directorio_videos_originales>"
    fi
    exit 1
fi

SOURCE_DIR=$(realpath "$1")
DEST_DIR=$(realpath "$2")
ORIGINALS_DIR=$(realpath "$3")

if [ "$SINGLE_ALBUM_MODE" -eq 1 ]; then
    ALBUM_NAME_RAW=$(basename "$SOURCE_DIR")
    ALBUM_NAME_SANITIZED=${ALBUM_NAME_RAW// /_}
    echo "INFO: Modo Álbum Único activado."
    echo "INFO: Álbum: $ALBUM_NAME_SANITIZED"
    echo "INFO: Destino: $DEST_DIR/$ALBUM_NAME_SANITIZED"
fi

# Configuración de LOG
LOG_FILE="/home/luisfe/scripts/logs/organizer_$(date +%Y-%m-%d).log"
exec > >(tee -a "$LOG_FILE") 2>&1

echo "=== INICIO DEL PROCESO: $(date) ==="

# Verificación de dependencias (exiv2 en lugar de exiftool)
for cmd in exiv2 ffmpeg mediainfo nproc; do
    if ! command -v "$cmd" &> /dev/null; then echo "Error: El comando '$cmd' no se encuentra."; exit 1; fi
done

if [ ! -d "$SOURCE_DIR" ]; then echo "Error: El directorio de origen '$SOURCE_DIR' no existe."; exit 1; fi

mkdir -p "$DEST_DIR" "$ORIGINALS_DIR"
set +e

# --- BLOQUEO DE CONCURRENCIA ---
LOCK_FILE="/tmp/organizer.lock"
exec 200>"$LOCK_FILE"
flock -n 200 || { echo "Otra instancia del script ya se está ejecutando." >&2; exit 1; }

# --- CONFIGURACIÓN DE LOCK GLOBAL PARA MOVER ---
# Un único archivo de lock para serializar las operaciones de movimiento
MOVE_LOCK_FILE="/tmp/organizer_move.lock"

# --- CONFIGURACIÓN ---
# Paralelismo configurable
MAX_JOBS=${MAX_JOBS:-1}
NUM_CORES=$(nproc)
echo "INFO: Configuración de paralelismo: MAX_JOBS=$MAX_JOBS"
echo "INFO: Hilos por conversión (si aplica): $NUM_CORES"

declare -A album_year_map
declare -A mkdir_cache

# --- DETECCIÓN DE GPU Y CÓDECS ---
USE_GPU=0
if [ -e "/dev/dri/renderD128" ]; then
    if ffmpeg -hide_banner -encoders 2>/dev/null | grep -q "h264_vaapi"; then
        USE_GPU=1
        echo "INFO: GPU Intel detectada y códec h264_vaapi disponible. Se usará aceleración por hardware."
    else
        echo "AVISO: GPU Intel detectada pero no se encontró el códec 'h264_vaapi'. Se usará CPU."
    fi
else
    echo "INFO: No se detectó GPU Intel (/dev/dri/renderD128). Se usará CPU."
fi

# --- DEFINICIÓN DE FUNCIONES ---

# Función para esperar si /tmp está muy lleno (solo para videos)
wait_for_tmp_space() {
    local max_tmp_usage_mb=2048  # 2GB
    local file_type="$1"
    local tmp_root="${TMPDIR:-/tmp}"
    local tmp_prefix="organizer"
    local max_wait_seconds=1800  # 30 min máximo de espera
    local waited=0
    
    # Solo controlar para videos
    if [ "$file_type" != "video" ]; then
        return 0
    fi
    
    while true; do
        local tmp_usage_mb=0
        shopt -s nullglob
        local tmp_dirs=("$tmp_root"/"$tmp_prefix"*)
        shopt -u nullglob

        if [ ${#tmp_dirs[@]} -gt 0 ]; then
            tmp_usage_mb=$(du -sm "${tmp_dirs[@]}" 2>/dev/null | awk '{sum+=$1} END {print sum+0}')
        fi
        
        if [ "$tmp_usage_mb" -lt "$max_tmp_usage_mb" ]; then
            return 0
        fi
        
        if [ "$waited" -ge "$max_wait_seconds" ]; then
            echo "AVISO: /tmp sigue usando ${tmp_usage_mb}MB tras ${waited}s. Superado el límite de espera. Continuando."
            return 0
        fi
        
        echo "ESPERANDO: /tmp está usando ${tmp_usage_mb}MB (límite: ${max_tmp_usage_mb}MB). Esperando 5s..."
        sleep 5
        waited=$((waited + 5))
    done
}

get_file_date() {
    local file="$1"
    local date_str=""
    
    # 1. Intentar con exiv2 (DateTimeOriginal) - Más rápido
    date_str=$(exiv2 -g DateTimeOriginal -Pv "$file" 2>/dev/null | head -n1)
    if [[ "$date_str" =~ ^[0-9]{4}:[0-9]{2}:[0-9]{2} ]]; then
        # Usar parameter expansion en lugar de sed/cut
        echo "${date_str:0:4}-${date_str:5:2}-${date_str:8:2}"
        return
    fi

    # 2. Intentar con exiv2 (DateCreated - para algunos RAWs/XMP)
    date_str=$(exiv2 -g DateCreated -Pv "$file" 2>/dev/null | head -n1)
    if [[ "$date_str" =~ ^[0-9]{4}:[0-9]{2}:[0-9]{2} ]]; then
        echo "${date_str:0:4}-${date_str:5:2}-${date_str:8:2}"
        return
    fi

    # 3. Fallback a mediainfo (útil para videos si exiv2 falla)
    date_str=$(mediainfo --Output="General;%Encoded_Date%" "$file" 2>/dev/null)
    if [[ "$date_str" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2} ]]; then
        echo "${date_str:0:10}"
        return
    fi

    # 4. Fallback al nombre del archivo
    local filename=$(basename "$file")
    local current_year=$(date +%Y)
    
    # Pattern 1: YYYY-MM-DD or YYYYMMDD
    if [[ "$filename" =~ ([0-9]{4})[-_]?([0-9]{2})[-_]?([0-9]{2}) ]]; then
        local year="${BASH_REMATCH[1]}"
        local month="${BASH_REMATCH[2]}"
        local day="${BASH_REMATCH[3]}"
        
        # Force base-10 interpretation by removing leading zeros
        year=$((10#$year))
        month=$((10#$month))
        day=$((10#$day))
        
        # Validate year (1900 to current year)
        if [[ "$year" -ge 1900 && "$year" -le "$current_year" ]]; then
            # Validate month (01-12)
            if [[ "$month" -ge 1 && "$month" -le 12 ]]; then
                # Validate day (01-31) - basic validation, does not check month-specific limits
                if [[ "$day" -ge 1 && "$day" -le 31 ]]; then
                    # Format with leading zeros
                    printf "%04d-%02d-%02d\n" "$year" "$month" "$day"
                    return
                fi
            fi
        fi
    fi
    
    # Pattern 2: DD-MM-YYYY or DDMMYYYY
    if [[ "$filename" =~ ([0-9]{2})[-_]?([0-9]{2})[-_]?([0-9]{4}) ]]; then
        local day="${BASH_REMATCH[1]}"
        local month="${BASH_REMATCH[2]}"
        local year="${BASH_REMATCH[3]}"
        
        # Force base-10 interpretation by removing leading zeros
        year=$((10#$year))
        month=$((10#$month))
        day=$((10#$day))
        
        # Validate year (1900 to current year)
        if [[ "$year" -ge 1900 && "$year" -le "$current_year" ]]; then
            # Validate month (01-12)
            if [[ "$month" -ge 1 && "$month" -le 12 ]]; then
                # Validate day (01-31) - basic validation, does not check month-specific limits
                if [[ "$day" -ge 1 && "$day" -le 31 ]]; then
                    # Format with leading zeros
                    printf "%04d-%02d-%02d\n" "$year" "$month" "$day"
                    return
                fi
            fi
        fi
    fi

    # 5. Último recurso: fecha de modificación del archivo
    date -r "$file" "+%Y-%m-%d"
}

# Función para determinar el año de un álbum escaneando los primeros archivos
get_album_year() {
    local dir="$1"
    
    # Usar cache si ya se calculó para este directorio
    if [[ -n "${album_year_map[$dir]}" ]]; then
        echo "${album_year_map[$dir]}"
        return
    fi
    
    # Escanear hasta 5 archivos para adivinar el año
    local files_checked=0
    while IFS= read -r f; do
        d=$(get_file_date "$f")
        # Usar parameter expansion en lugar de cut
        y="${d%%-*}"
        if [[ "$y" =~ ^[0-9]{4}$ ]]; then
            album_year_map[$dir]="$y"
            echo "$y"
            return
        fi
        ((files_checked++))
        if [ "$files_checked" -ge 5 ]; then break; fi
    done < <(find "$dir" -maxdepth 1 -type f)
    
    # Si no se encuentra nada, usar año actual como fallback seguro
    local current_year=$(date +%Y)
    album_year_map[$dir]="$current_year"
    echo "$current_year"
}

# Función para obtener un nombre de archivo único si ya existe
get_unique_filename() {
    local dir="$1"
    local filename="$2"
    local name="${filename%.*}"
    local ext="${filename##*.}"
    local new_name="$filename"
    local counter=1

    # Manejo correcto de archivos sin extensión
    if [[ "$name" == "$filename" ]]; then
        ext=""
    else
        ext=".$ext"
    fi

    while [ -e "$dir/$new_name" ]; do
        new_name="${name}_${counter}${ext}"
        ((counter++))
    done

    echo "$new_name"
}

# Función para mover archivos de forma inteligente (comprobando contenido)
smart_move() {
    local src="$1"
    local dest_dir="$2"
    local filename="$3"
    
    local dest_file="$dest_dir/$filename"
    
    # Calcular path relativo al destino para logging
    local rel_dest_path="${dest_dir#$DEST_DIR}"
    rel_dest_path="${rel_dest_path#/}"  # Quitar / inicial si existe
    
    # --- LOCKING START ---
    (
        if ! flock -w 60 -x 202; then
            echo "ERROR: Timeout esperando lock para $filename. Saltando."
            exit 1
        fi
        
        if [ -f "$dest_file" ]; then
            local size_src=$(stat -c %s "$src")
            local size_dest=$(stat -c %s "$dest_file")
            
            if [ "$size_src" -eq "$size_dest" ]; then
                echo "  ✓ $filename -> $rel_dest_path/ (idéntico, sobrescribiendo)"
                mv -f "$src" "$dest_file"
            else
                local new_filename=$(get_unique_filename "$dest_dir" "$filename")
                echo "  ✓ $filename -> $rel_dest_path/$new_filename (renombrado, ya existía diferente)"
                mv -n "$src" "$dest_dir/$new_filename"
            fi
        else
            echo "  ✓ $filename -> $rel_dest_path/ (nuevo)"
            mv -n "$src" "$dest_file"
        fi
    ) 202>"$MOVE_LOCK_FILE"
    # --- LOCKING END ---
}

process_video() {
    local file="$1"
    local dest_path="$2"
    local originals_dir="$3"
    local num_threads="$4"
    local ext="${file##*.}"
    local base_name_raw; base_name_raw=$(basename "$file" ."$ext")
    local base_name_sanitized=${base_name_raw// /_}

    echo "INICIANDO conversión de video (PID $$): $(basename "$file")"
    local TMP_DIR; TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/organizer-video.XXXXXX")
    trap 'rm -rf "$TMP_DIR"' RETURN
    local output_file_temp="$TMP_DIR/${base_name_raw}_H264.mp4"
    local ffmpeg_log="$TMP_DIR/ffmpeg.log"
    local success=0

    # ---------------------------------------------------------------
    # 1) Detectar si la fuente es HDR (HLG o HDR10/PQ) mirando el color_transfer.
    #    SMDR (bt709/gamma) o sin etiquetar -> se convierte en normal.
    # ---------------------------------------------------------------
    local color_transfer
    color_transfer=$(ffprobe -v error -select_streams v:0 \
        -show_entries stream=color_transfer -of default=noprint_wrappers=1:nokey=1 "$file" 2>/dev/null | head -1 | tr -d ',\r; \t')
    local IS_HDR=0
    case "$color_transfer" in
        smpte2084|arib-std-b67)
            IS_HDR=1
            ;;
    esac
    echo "INFO: color_transfer='$color_transfer' -> HDR=$IS_HDR"

    # ---------------------------------------------------------------
    # 2) Comprobar si la fuente tiene audio (para normalizarlo y
    #    codificarlo en AAC únicamente cuando exista).
    # ---------------------------------------------------------------
    local has_audio
    has_audio=$(ffprobe -v error -select_streams a -show_entries stream=index -of default=noprint_wrappers=1:nokey=1 "$file" 2>/dev/null | head -1 | tr -d ',\r; \t')
    echo "INFO: tiene_audio=$([ -n "$has_audio" ] && echo si || echo no)"

    # ---------------------------------------------------------------
    # 3) Normalización de audio EBU R128 a -14 LUFS (2 pasadas).
    #    Pasada 1: medir. La pasada 2 (dentro del encode) alimenta los
    #    valores medidos para que NO distorsione (limita el true-peak).
    # ---------------------------------------------------------------
    local loudnorm_args="loudnorm=I=-14:TP=-1.5:LRA=11"
    if [ -n "$has_audio" ]; then
        local m mi mt ml mth of
        m=$(ffmpeg -hide_banner -nostats -i "$file" -vn -map_metadata -1 \
            -af loudnorm=I=-14:TP=-1.5:LRA=11:print_format=json -f null - 2>&1 | sed -n '/^{/,/^}/p')
        mi=$(printf '%s' "$m" | grep -oE '"input_i" *: *"[^"]*"'       | sed -E 's/.*: *"([^"]*)".*/\1/')
        mt=$(printf '%s' "$m" | grep -oE '"input_tp" *: *"[^"]*"'      | sed -E 's/.*: *"([^"]*)".*/\1/')
        ml=$(printf '%s' "$m" | grep -oE '"input_lra" *: *"[^"]*"'     | sed -E 's/.*: *"([^"]*)".*/\1/')
        mth=$(printf '%s' "$m" | grep -oE '"input_thresh" *: *"[^"]*"' | sed -E 's/.*: *"([^"]*)".*/\1/')
        of=$(printf '%s' "$m" | grep -oE '"target_offset" *: *"[^"]*"' | sed -E 's/.*: *"([^"]*)".*/\1/')
        if [ -n "$mi" ] && [ -n "$mt" ]; then
            loudnorm_args="$loudnorm_args:measured_I=$mi:measured_TP=$mt:measured_LRA=$ml:measured_thresh=$mth:offset=$of:linear=true"
        else
            echo "AVISO: No se pudo medir la sonoridad; se usará normalización de una sola pasada."
        fi
    fi

    # ---------------------------------------------------------------
    # 4) Filtro de vídeo: tope 1080p (cualquier orientación) +,
    #    si es HDR, tone-mapping a SDR BT.709 con libplacebo.
    # ---------------------------------------------------------------
    local vf="scale=min(iw\,1920):min(ih\,1920):force_original_aspect_ratio=decrease:flags=lanczos"
    if [ "$IS_HDR" -eq 1 ]; then
        vf="$vf,libplacebo=tonemapping=hable:colorspace=bt709:color_primaries=bt709:color_trc=bt709:range=tv:format=yuv420p"
    fi

    # ---------------------------------------------------------------
    # 5) Comando estándar: H.264 CRF28 (medium, 8-bit), audio AAC
    #    normalizado a -14 LUFS, +faststart, etiquetas BT.709 siempre.
    # ---------------------------------------------------------------
    local -a audio_opts=()
    if [ -n "$has_audio" ]; then
        audio_opts=( -af "$loudnorm_args" -ar 48000 -c:a aac -b:a 128k )
    fi
    local -a ffmpeg_cmd_cpu=(
        ffmpeg -nostdin -hide_banner -i "$file" -map 0:v:0 -map '0:a:0?' -map_metadata 0 \
        -vf "$vf" -c:v libx264 -crf 28 -preset medium -profile:v high -pix_fmt yuv420p \
        -color_primaries bt709 -color_trc bt709 -colorspace bt709 \
        -threads "$num_threads" \
        "${audio_opts[@]}" -movflags +faststart -y "$output_file_temp"
    )

    echo "INFO: Ejecutando conversión estándar (HDR=$IS_HDR)..."
    if "${ffmpeg_cmd_cpu[@]}" &> "$ffmpeg_log"; then
        success=1
    else
        echo "AVISO: Falló la conversión completa para '$(basename "$file")'. Log:"
        cat "$ffmpeg_log"
    fi

    # ---------------------------------------------------------------
    # 6) FALLBACK ESTÁNDAR SIEMPRE: si el camino completo falla (p. ej.
    #    libplacebo no disponible, audio raro, etc.), se intenta una
    #    conversión SDR básica (sin tonemap, audio directo) para no
    #    dejar el video sin convertir.
    # ---------------------------------------------------------------
    if [ "$success" -eq 0 ]; then
        echo "AVISO: Aplicando fallback estándar (SDR, sin normalizar) para '$(basename "$file")'."
        local -a fallback_audio_opts=()
        if [ -n "$has_audio" ]; then fallback_audio_opts=( -c:a aac -b:a 128k ); fi
        local -a ffmpeg_cmd_fallback=(
            ffmpeg -nostdin -hide_banner -i "$file" -map 0:v:0 -map '0:a:0?' -map_metadata 0 \
            -vf "scale=min(iw\,1920):min(ih\,1920):force_original_aspect_ratio=decrease:flags=lanczos" \
            -c:v libx264 -crf 28 -preset medium -profile:v high -pix_fmt yuv420p \
            -color_primaries bt709 -color_trc bt709 -colorspace bt709 \
            -threads "$num_threads" \
            "${fallback_audio_opts[@]}" -movflags +faststart -y "$output_file_temp"
        )
        if "${ffmpeg_cmd_fallback[@]}" &> "$ffmpeg_log"; then
            success=1
        else
            echo "ERROR: ffmpeg falló también en modo básico para '$(basename "$file")'. Log:"
            cat "$ffmpeg_log"
        fi
    fi

    # ---------------------------------------------------------------
    # 7) Validar el MP4 generado antes de moverlo; si no es legible,
    #    se conserva el original.
    # ---------------------------------------------------------------
    if [ "$success" -eq 1 ]; then
        if ffprobe -v error -i "$output_file_temp" >/dev/null 2>&1; then
            echo "  -> Conversión de '$(basename "$file")' exitosa."

            # Mover video convertido (usando smart_move por seguridad)
            local final_filename="${base_name_sanitized}_H264.mp4"
            smart_move "$output_file_temp" "$dest_path" "$final_filename"

            # Mover original a originales (usando smart_move para evitar duplicados)
            local original_filename_raw=$(basename "$file")
            local original_filename_sanitized=${original_filename_raw// /_}
            smart_move "$file" "$originals_dir" "$original_filename_sanitized"
        else
            echo "ERROR: El MP4 generado no es legible. Se conserva el original."
            rm -f "$output_file_temp"
            return 1
        fi
    else
        echo "ERROR: Falló la conversión de '$(basename "$file")'. El original se dejará en su sitio."
        return 1
    fi
    echo "FINALIZADA conversión de video (PID $$): $(basename "$file")"
    return 0
}

process_file() {
    local remote_file="$1"
    
    if [ -z "$remote_file" ]; then return; fi
    
    local filename=$(basename "$remote_file")
    
    # --- FILTRADO DE ARCHIVOS TEMPORALES / A MEDIO SUBIR ---
    case "$filename" in
        *.tacitpart|*.tmp|*.part|.pending-*|.processing-*|.partial-*|*.pending-*)
            echo "OMITIENDO: Archivo temporal/parcial detectado '$filename'"
            return
            ;;
    esac

    # Determinar tipo de archivo por extensión (no requiere copiar el archivo)
    ext_lower="${filename##*.}"
    ext_lower="${ext_lower,,}"
    file_type=""
    case "$ext_lower" in
        jpg|jpeg|gif|png|heic|cr2|crw|nef|orf|raw|dng|arw) file_type="image" ;;
        mov|3gp|avi|mkv|mp4|mpg|mpeg|wmv|flv|webm|m4v|mts) file_type="video" ;;
        *) echo "OMITIENDO: Archivo no reconocido '$filename'"; return ;;
    esac
    
    # Esperar si /tmp está lleno (solo videos) ANTES de copiar,
    # para no contar el archivo entrante contra sí mismo.
    wait_for_tmp_space "$file_type"
    
    # --- BUFFER LOCAL ---
    # Crear directorio temporal único para este proceso
    local TMP_WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/organizer-file.XXXXXX")
    trap 'rm -rf "$TMP_WORK_DIR"' RETURN
    
    local local_file="$TMP_WORK_DIR/$filename"
    
    # Copiar archivo remoto a local
    if ! cp --preserve=timestamps "$remote_file" "$local_file"; then
        echo "ERROR: Falló la descarga de '$remote_file'. Saltando."
        return
    fi
    
    # Usar el archivo LOCAL para todo el procesamiento
    local file="$local_file"
    
    file_date=$(get_file_date "$file")
    if [ -z "$file_date" ]; then echo "ERROR: No se pudo determinar la fecha para '$file'. Omitiendo."; return; fi
    # Usar parameter expansion en lugar de cut
    year="${file_date%%-*}"
    month="${file_date:5:2}"
    file_dir=$(dirname "$remote_file")
    
    if [ "$SINGLE_ALBUM_MODE" -eq 1 ]; then
        # En modo álbum único, forzamos el destino al nombre del álbum sanitizado
        dest_path="$DEST_DIR/$ALBUM_NAME_SANITIZED"
    elif [ "$file_dir" == "$SOURCE_DIR" ]; then
        dest_path="$DEST_DIR/$year/$month"
    else
        album_name_raw=$(basename "$file_dir"); album_name_sanitized=${album_name_raw// /_}
        # Nota: En ejecución paralela, album_year_map no se comparte entre subshells.
        # Se recalcula cada vez, lo cual es aceptable según el plan.
        # Para get_album_year, seguimos usando el directorio remoto porque escanearlo localmente sería muy costoso (descargar todo el álbum).
        # Esto es un compromiso aceptable.
        album_year=$(get_album_year "$file_dir")
        if [ -z "$album_year" ]; then album_year=$year; fi # Fallback
        
        dest_path="$DEST_DIR/$album_year/$album_name_sanitized"
    fi
    
    # Optimización: mkdir con cache para evitar llamadas redundantes
    if [[ -z "${mkdir_cache[$dest_path]}" ]]; then
        mkdir -p "$dest_path"
        mkdir_cache[$dest_path]=1
    fi
    
    filename_raw=$(basename "$file"); filename_sanitized=${filename_raw// /_}

    if [ "$file_type" == "image" ]; then
        # Usar smart_move para imágenes (Mueve de LOCAL a REMOTO)
        if smart_move "$file" "$dest_path" "$filename_sanitized"; then
            # Si se movió correctamente al destino, borramos el original remoto
            rm "$remote_file"
        else
            echo "ERROR: Falló al mover '$filename' al destino."
        fi

    elif [ "$file_type" == "video" ]; then
        ext="${file##*.}"
        base_name_raw=$(basename "$file" ."$ext")
        base_name_sanitized=${base_name_raw// /_}
        target_h264_name="${base_name_sanitized}_H264.mp4"
        target_h264_path="$dest_path/$target_h264_name"

        # Caso especial: ya es un archivo H264
        if [[ "$filename_raw" == *_H264.* ]]; then
            echo "INFO: Archivo H264 detectado ($filename_raw). Verificando destino..."
            if [ -f "$dest_path/$filename_sanitized" ]; then
                echo "  -> Ya existe en destino. Moviendo a videos_originales."
                smart_move "$file" "$ORIGINALS_DIR" "$filename_sanitized"
            else
                echo "  -> No existe en destino. Moviendo a destino."
                smart_move "$file" "$dest_path" "$filename_sanitized"
            fi
            rm "$remote_file"
            return
        fi

        # Si ya hay una versión H264 en destino, mover original a videos_originales y saltar
        if [ -f "$target_h264_path" ]; then
            echo "INFO: Ya existe versión H264 en destino ($target_h264_name). Moviendo original a videos_originales."
            smart_move "$file" "$ORIGINALS_DIR" "$filename_sanitized"
            rm "$remote_file"
            return
        fi

        # No existe H264: convertir
        echo "INFO: No existe versión H264 en destino. Iniciando conversión de $(basename "$file")..."
        if process_video "$file" "$dest_path" "$ORIGINALS_DIR" "$NUM_CORES"; then
            rm "$remote_file"
        else
            echo "ERROR: No se completó la conversión de '$filename_raw'."
            return
        fi
    fi
}

export -f process_video get_file_date get_unique_filename smart_move get_album_year process_file wait_for_tmp_space
export SOURCE_DIR DEST_DIR ORIGINALS_DIR USE_GPU MAX_JOBS NUM_CORES MOVE_LOCK_FILE SINGLE_ALBUM_MODE ALBUM_NAME_SANITIZED
export -A album_year_map mkdir_cache

# --- PROCESAMIENTO PRINCIPAL ---
echo "Iniciando la organización de '$SOURCE_DIR'..."
echo "-------------------------------------------"

# Pre-escaneo de álbumes (opcional pero recomendado para consistencia)
# Se hará bajo demanda para no retardar el inicio.

# Array para rastrear PIDs de trabajos en segundo plano
declare -a job_pids=()

while IFS= read -r file; do
    # Control de trabajos paralelos
    while (( $(jobs -p | wc -l) >= MAX_JOBS )); do
        wait -n
    done
    
    process_file "$file" &
    job_pids+=($!)
done < <(find "$SOURCE_DIR" -type f \( \
    -iname "*.jpg" -o -iname "*.jpeg" -o -iname "*.gif" -o -iname "*.png" -o \
    -iname "*.heic" -o -iname "*.cr2" -o -iname "*.crw" -o -iname "*.nef" -o \
    -iname "*.orf" -o -iname "*.raw" -o -iname "*.dng" -o -iname "*.arw" -o \
    -iname "*.mov" -o -iname "*.3gp" -o -iname "*.avi" -o -iname "*.mkv" -o \
    -iname "*.mp4" -o -iname "*.mpg" -o -iname "*.mpeg" -o -iname "*.wmv" -o \
    -iname "*.flv" -o -iname "*.webm" -o -iname "*.m4v" -o -iname "*.mts" \
\))

# --- FINALIZACIÓN ---
echo "-------------------------------------------"
echo "Todos los archivos han sido puestos en cola. Esperando a que terminen las conversiones restantes..."
echo "Esperando ${#job_pids[@]} trabajos..."

# Esperar explícitamente cada trabajo rastreado
for pid in "${job_pids[@]}"; do
    wait "$pid" 2>/dev/null || true
done

echo "Todas las tareas han finalizado."
echo "Proceso de organización completado."
echo "=== FIN DEL PROCESO: $(date) ==="

# Limpieza final de locks (aunque flock debería manejarlos, es bueno borrar el archivo)
rm -f "$MOVE_LOCK_FILE"
