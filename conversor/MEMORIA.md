# MEMORIA DE DECISIONES — conversor.sh
#
# Este archivo registra decisiones tomadas en sesiones previas para no
# re-investigar ni contradecir el trabajo ya hecho. Léelo antes de modificar.

## Propósito
conversor.sh convierte por lotes fotos (JPEG -> jpegli) y vídeos (H.264 CRF28 +
audio -14 LUFS) descargados de Google Photos, organizando por fecha y buscando
ahorrar espacio. Reanudable vía <destino>/.conversor.done.

## Decisiones clave
1. **Todo el pipeline vive en el contenedor podman `localhost/local/cjpegli`.**
   El host solo necesita `podman`. Ejecución: `podman run --user root -v ...:Z`.
   Los volúmenes usan `:Z` (SELinux). Host usado meramente como "orquestador".

2. **Foto con "sin mejora"**: si el convertido no es más pequeño que el
   original, se DESCARTA la conversión y se copia `cp -p` el original tal cual
   al destino (mismo criterio ya aplicado a vídeos). Igual para vídeo.

3. **Autocontenido**: pipelines de fotos/vídeo se ejecutan DENTRO del contenedor
   (djpeg -> cjpegli -> ... -> ffmpeg), sin depender de herramientas del host.

4. **Bug intermitente de rutas**: se corrigió corrupción de rutas largas
   moviendo `find -print0` a un fichero temporal `$LISTA` y añadiendo validación
   `[ -f "$f" ]` tras normalizar. Ya NO se hace `find | while read` directo.

5. **loudnorm silencio**: si el audio es silencio absoluto (input_i=-inf) no se
   inyecta measured_I=-inf en la 2ª pasada (evita "Numerical result out of range").

## Workflow metadatos Google Photos (feature actual)
- Cada media suele ir con un sidecar `<fichero>.supplemental-metadata.json` que
  contiene `photoTakenTime.timestamp` (epoch) y `geoData` (lat/lon/alt).
- Decisión (confirmada por usuario):
  * **El EXIF del propio archivo MANDA**; el JSON solo rellena huecos
    (campos ausentes: fecha y/o GPS).
  * **Zona horaria local del sistema** al convertir epoch -> fecha.
  * Aplicar a **fotos Y vídeos**.
- get_file_date(): usar el sidecar ANTES de caer al mtime (archivos sin EXIF
  como IMG_8987 terminaban en 2026/10 por fecha de descarga).
- Incrustar fecha/GPS en destino con `exiftool` DENTRO del contenedor.

## Estado herramienta de metadatos
- El contenedor NO tenía exiftool (dato relevante). Se instaló
  `libimage-exiftool-perl` (exiftool 12.57) y `jq`, junto con `python3`,
  en el Dockerfile de la imagen `localhost/local/cjpegli`. Imagen reconstruida.

## Implementación actual (feature sidecars) — VALIDADA con contenedor
- `exif_in <fichero> [args]`: ejecuta exiftool DENTRO del contenedor montando
  el directorio del fichero en `/m` (usa `:Z`).
- `json_gp_meta <fichero>`: lee `<fichero>.supplemental-metadata.json` con jq
  (en contenedor), devuelve `"epoch lat lon alt"` (lat/lon solo si no son 0).
- `embed_meta <destino> epoch lat lon alt`: escribe fecha captura + GPS SOLO si
  faltan en el destino (EXIF del archivo manda). Usa zona local del host para
  convertir epoch. Aplicada al final de convert_foto y convert_video, en AMBAS
  ramas (éxito y "sin mejora").
- `get_file_date()`: usa el sidecar (paso 4) ANTES de caer al mtime → archivos
  sin EXIF como IMG_8987 ya se colocan en 2018/04 en vez de 2026/10.
- OJO con `set -u`: los campos de `embed_meta` usan `${2:-}` `${3:-}` `${4:-}`
  `${5:-}` porque el sidecar puede no traer GPS (geoData 0,0,0) o no existir
  (fotos sin JSON). Sin esto, las fotos "sin mejora" sin sidecar fallaban con
  "unbound variable" y contaban como errores.
- OJO con stdout de exiftool: en `embed_meta` la llamada de ESCRITURA se envuelve
  en `{ ...; } >/dev/null 2>&1`. Si no, exiftool escribe "1 image files updated"
  a stdout y corrompe el valor de `out`/`out2` capturado por `$(convert_*)` (el
  OK salía con la ruta partida en dos líneas y el `.done` quedaba mal).

## Paralelismo (implementado)
- **Fotos en paralelo, vídeos secuencial.** libx264 ya es multihilo (los vídeos
  saturan la CPU; paralelizar no acelera), las fotos son CPU-ligeras y dominadas
  por la latencia de `podman run` → sobra cómputo para paralelizar.
- **Control**: automático por `JOBS=$(nproc)`. SIN flag (decisión del usuario).
- Implementación: el bucle principal SEPARA fotos a `$FOTOS_TMP` (NUL) y lanza
  `xargs -0 -n1 -P "$JOBS" bash -c 'worker_foto "$1"' _`.
  Los vídeos se procesan en el propio while (secuencial).
- `worker_foto()` hace convert_foto + append .done + log OK/FALLÓ + borrado.
  Escribe `ok`/`err` en `$RESULT_TMP` para el conteo final. Cada ruta va UNA vez
  en la lista → sin duplicados en .done.
- Se `export -f` de: worker_foto, convert_foto, json_gp_meta, embed_meta,
  exif_in, output_path, unique_name, get_file_date, dims_of, copy_meta_foto, log;
  y se exportan variables ENC, JXL_IMG, CALIDAD_FOTO, MES, ORIGEN, DESTINO, LOG,
  DONE_FILE, BORRAR, RESULT_TMP.
- Medido: 40 fotos -> real 9.4s, user 25.4s (factor ~2.7 en i7 8 hilos).

## VALIDACIÓN FINAL (smoke test completo, ok=6 errores=0)
- IMG_8987 (sin EXIF + sidecar GPS): colocado en 2018/04 + fecha+GPS incrustados.
- IMG_20181214 (con EXIF cámara + sidecar): conserva fecha EXIF, no la pisa.
- VID_20180915 (con sidecar sin GPS): 2018/09, conserva creation_time, sin GPS falso.
- UPHOTO (sin sidecar): sin metadatos inventados, OK.
- 20180421_153545 (vertical+sidecar): fecha + orientación conservada.
- Sin "unbound", sin líneas "1 image files updated" corruptas.

## Bug CORREGIDO: corrupción de rutas tras vídeos (readarray)
- Síntoma: tras cada `OK: VID_...` el siguiente archivo salía corrupto
  (`/home/lu...` -> `/ome/...`, `/me/...`, `/lara/...`), y los sidecars `.json`
  generaban "ruta no válida". Sólo con `--video --fotos`.
- Causa: `while read -d '' f < "$LISTA"` + subprocesos pesados (ffmpeg/podman)
  que interactúan con los fds del bucle -> lectura corrompida del registro
  siguiente a un vídeo.
- Fix: reemplazado por `mapfile -d '' -t ARCHIVOS < <(find ... -print0)` y
  `for f in "${ARCHIVOS[@]}"`. Leyendo todo de golpe no hay interacción de fds
  entre el bucle y los subprocesos. Además el `find` ahora EXCLUYE `*.json`
  (`! -name '*.json'`): los sidecars no son media y solo se leen bajo demanda.
- Validado: ejecución completa de 2018 (476 media + 475 json) -> `ok=476
  errores=0`, 0 rutas corruptas. Se eliminó `$LISTA` (ya no existe).

## RESULTADO PRODUCCIÓN (fotos, 2018, 435 JPG)
- `fin: ok=435 omitidos=0 errores=0`, en ~3 min 12 s (con paralelismo nproc=8).
- 435/435 JPGs de origen convertidos; 0 duplicados en .done; todos los destinos
  presentes y validados; 0 rutas corruptas.
- IMG_8987 (sin EXIF + sidecar GPS) -> 2018/04 con fecha+GPS incrustados.
- Distribución por meses correcta; solo hot-air-balloon-3588213_960_720.jpg cae
  en 2026/10 (sin sidecar ni EXIF -> mtime, comportamiento esperado).

## Pendiente
- La reanudación NO es preocupación en fase de pruebas; en producción ya estará
  bien. No bloquea el desarrollo.
- Quedan pendientes los VÍDEOS (--video) y confirmar metadatos en ellos.