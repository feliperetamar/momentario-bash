# ---------------------------------------------------------------
# Imagen de conversión autocontenida para conversor.sh:
#   cjpegli (libjxl) + djpeg/cjpeg (libjpeg-turbo) + ffmpeg/ffprobe
#   + exiftool (metadatos) + jq/python3 (sidecars JSON de Google Photos)
# Todo el pipeline puede ejecutarse dentro del contenedor sin depender
# de herramientas del sistema host.
# Uso posterior:
#   podman build -t local/cjpegli .
#   podman run --rm -v SRCDIR:/w/i:ro -v OUTDIR:/w/o -w /w local/cjpegli \
#          cjpegli --quality 85 /w/i/in.jpg /w/o/out.jpg
# ---------------------------------------------------------------
FROM debian:bookworm-slim

RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y \
      build-essential cmake ninja-build git pkg-config \
      libbrotli-dev liblcms2-dev zlib1g-dev libpng-dev \
      libjpeg-turbo-progs ffmpeg libimage-exiftool-perl jq python3 \
    && rm -rf /var/lib/apt/lists/*

# libjxl (incluye el encoder jpegli/cjpegli); submodules para highway/brotli
WORKDIR /opt
RUN git clone --depth 1 --branch v0.11.1 --recursive \
      https://github.com/libjxl/libjxl.git

RUN cmake -S libjxl -B build -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DJPEGXL_ENABLE_TOOLS=ON \
      -DJPEGXL_ENABLE_JPEGLI=ON \
      -DJPEGXL_ENABLE_EXAMPLES=OFF \
      -DJPEGXL_ENABLE_MANPAGES=OFF \
      -DBUILD_TESTING=OFF \
      -DJPEGXL_ENABLE_SJPEG=OFF \
      -DJPEGXL_FORCE_SYSTEM_HWY=OFF \
    && cmake --build build --target cjpegli -j2 \
    && install -m 755 build/tools/cjpegli /usr/local/bin/cjpegli

CMD ["cjpegli"]
