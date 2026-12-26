# syntax=docker/dockerfile:1
# Ripwright AppImage builder — Ubuntu 22.04 for older glibc (Mint + Fedora/Nobara).
# Build-only. The resulting AppImage does NOT require Docker at runtime.
FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

RUN apt-get update && apt-get install -y --no-install-recommends \
        python3 \
        python3-pip \
        python3-venv \
        python3-tk \
        python3-dev \
        build-essential \
        libtcl8.6 \
        libtk8.6 \
        tcl8.6 \
        tk8.6 \
        binutils \
        wget \
        ca-certificates \
        file \
        desktop-file-utils \
        libfuse2 \
    && rm -rf /var/lib/apt/lists/*

# appimagetool (x86_64)
RUN wget -q -O /usr/local/bin/appimagetool \
      https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-x86_64.AppImage \
    && chmod +x /usr/local/bin/appimagetool

WORKDIR /src
# Default: build script mounted/copied by host build-appimage.sh
CMD ["bash", "scripts/build-appimage-inner.sh"]
