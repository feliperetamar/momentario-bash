# conversor.sh — Vídeos y fotos con reanudación

Conversor por lotes que optimiza **vídeos** (H.264 CRF28 + audio −14 LUFS) y
**fotos** (jpegli) sin tocar los originales, **reanudable** y con metadatos/orientación intactos.

## Requisitos
- `ffmpeg`, `ffprobe` (vídeos)
- `exiftool`, `djpeg`, `cjpeg` (libjpeg-turbo-progs)
- `podman` (opcional, para jpegli) — si no existe la imagen `localhost/local/cjpegli`,
  el script la construye con `cjpegli.Dockerfile` (/* a la altura de este script */).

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