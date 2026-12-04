# conversor.sh — Vídeos y fotos con reanudación

Conversor por lotes que optimiza **vídeos** (H.264 CRF28 + audio −14 LUFS) y
**fotos** (jpegli) sin tocar los originales, **reanudable** y con metadatos/orientación intactos.

## Rendimiento (paralelismo)
Las **fotos se convierten en paralelo** (`nproc` CPUs lógicos, sin configuración),
porque son CPU-ligeras y su coste está dominado por la latencia de `podman run`.
Los **vídeos se procesan en secuencial** (libx264 ya es multihilo y satura la CPU;
paralelizarlos no acelera). En un i7 de 8 hilos, 40 fotos tardaron ~9.5 s en vez de
~25 s de CPU (factor ≈2.7).

## Requisitos
- `podman`. Todo el pipeline (jpegli, djpeg/cjpeg, ffmpeg, exiftool, jq) vive
  **dentro del contenedor** `localhost/local/cjpegli`, que el script construye con
  `cjpegli.Dockerfile` si no existe.

## Metadatos de Google Photos (sidecars `.supplemental-metadata.json`)
Al descargar de Google Photos, cada foto/vídeo va acompañado de un sidecar JSON
con `photoTakenTime` (fecha de captura) y `geoData` (GPS). El conversor lo usa para:
- **Colocarlo en la carpeta correcta** con `--mes` (una foto sin EXIF ya no acaba
  en la carpeta de la fecha de descarga).
- **Incrustar fecha de captura y GPS** en el fichero de destino si el propio
  archivo no los tiene (el EXIF del archivo prevalece sobre el sidecar; este solo
  rellena huecos). Aplica a fotos y vídeos, con la zona horaria local del sistema.

## Uso
```bash
bash conversor.sh <origen> <destino> [flags]
```
Flags:
| Flag | Efecto |
|---|---|
| `--video` | Convierte vídeos (H.264 CRF28, tope 1080p, faststart, HDR→SDR, audio EBU R128 −14 LUFS → AAC 128k) |
| `--fotos` | Convierte fotos JPEG con jpegli (calidad 90 por defecto) |
| `--calidad-foto N` | Calidad de foto 70–95 |
| `--mes` | Organiza la salida en `AÑO/MES` (2026/11). Fecha: metadatos → nombre (yyyy/mm/dd, dd/mm/yyyy, …) → mtime |
| `--borrar-originales` | Borra el origen SOLO tras convertir y validar |
| `-h` | Ayuda |

Sin `--mes` se conserva la estructura de directorios del origen.

## Reanudación
- Estado en `<destino>/.conversor.done` (un fichero por origen convertido ✓).
- Si se interrumpe, al re-ejecutar **omite lo ya hecho** y continúa.
- Los borrados (con `--borrar-originales`) solo ocurren **después** de validar la salida.

## Seguridad
- `set -uo pipefail`, bloqueo mutuo con `flock`, escritura en directorio temporal y
  `mv` atómico, validación de salida (ffprobe / exiftool) antes de marcar como hecho o borrar.
- Si la salida no mejora (foto), se conserva la original.

## Notas
- Solo `.jpg/.jpeg` (fotos) y extensiones de vídeo habituales; los **HEIC se ignoran**.
- Para fotos se respeta la resolución y se copian todos los metadatos (EXIF/XMP/GPS) y la orientación (tag EXIF).

## Ejemplos
```bash
# Fotos de todo un año organizadas por fecha
bash conversor.sh /media/almacen/Photos/shared /tmp/fotos-opt --fotos --mes --calidad-foto 90

# Vídeo + fotos, sin reorganizar, borrando originales al validar
bash conversor.sh /carpeta/entrada /carpeta/salida --video --fotos --borrar-originales
```