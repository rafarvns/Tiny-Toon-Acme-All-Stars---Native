# Build environment for the port. Nothing to install on your machine but Docker.
#
# Exists because the one dependency that is genuinely awkward in 2026 is SDL3:
# it is new enough that many distributions still ship SDL2, and "install SDL3"
# is not one command everywhere. Here it is built from source, pinned, once.
#
# The image can produce two targets:
#
#   linux    native ELF, SDL3 shared
#   windows  .exe cross-compiled with mingw-w64, SDL3 STATIC so the result is
#            a single file with no DLL beside it
#
# Everything third-party is pinned by version AND checked by sha256, for the
# same reason the rest of this project pins its tools: a build that changes on
# its own is not a reference. If the output changes, it must be because the
# source changed.
#
# Build the image:   docker build -t tinytoon-build .
# Use it:            ./build-docker.sh          (does both steps for you)

# Declared before the first FROM and redeclared in every stage that uses them.
# An ARG declared inside a stage is only inherited by a later `FROM <stage>`
# under BuildKit; with the classic builder it arrives empty there, and the
# download below fails with a 404 that says nothing about the real cause.
ARG SDL_VER=3.4.14
ARG SDL_SRC_SHA=30d4aa2b3037718142b32dffd4e72f917ebb6cc5227150e7bb9c45efb2153aeb

FROM debian:bookworm-slim AS build

ARG SDL_VER
ARG SDL_SRC_SHA

ENV DEBIAN_FRONTEND=noninteractive

# Two toolchains, the Python side of the recompiler, and the headers SDL3 needs
# to talk to a Linux desktop. The X11/Wayland packages are what let the Linux
# build actually open a window; without them SDL3 compiles but has no video
# backend, which fails at run time instead of at build time.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      build-essential make cmake ninja-build git curl ca-certificates \
      mingw-w64 \
      python3 python3-pip \
      pkg-config \
      libx11-dev libxext-dev libxrandr-dev libxcursor-dev libxi-dev \
      libxfixes-dev libxss-dev libxtst-dev libxkbcommon-dev \
      libwayland-dev wayland-protocols libdecor-0-dev \
      libdrm-dev libgbm-dev libgl1-mesa-dev libegl1-mesa-dev \
      libasound2-dev libpulse-dev libudev-dev libdbus-1-dev libibus-1.0-dev \
 && rm -rf /var/lib/apt/lists/*

# capstone by pip, PINNED, and deliberately not the distribution package.
#
# Debian bookworm ships capstone 4.0.2. The 68000 disassembler changed between
# 4.x and 5.x — mnemonics and operand details differ — and this project's
# byte-identical reassembly gate is sensitive to exactly that. Building against
# a different capstone than the one the analysis was verified against would
# produce a plausible binary that nobody ever checked.
#
# --break-system-packages is safe here and only here: this is a container built
# for one purpose, and there is no system to break.
RUN pip3 install --no-cache-dir --break-system-packages capstone==5.0.7

# SDL3 from source, once, for both targets.
RUN curl -sL -o /tmp/sdl3.tar.gz \
      "https://github.com/libsdl-org/SDL/releases/download/release-${SDL_VER}/SDL3-${SDL_VER}.tar.gz" \
 && echo "${SDL_SRC_SHA}  /tmp/sdl3.tar.gz" | sha256sum -c - \
 && mkdir -p /tmp/sdl3 \
 && tar -xzf /tmp/sdl3.tar.gz -C /tmp/sdl3 --strip-components=1 \
 # --- native, shared
 && cmake -S /tmp/sdl3 -B /tmp/b-linux -G Ninja \
      -DCMAKE_BUILD_TYPE=Release -DSDL_SHARED=ON -DSDL_STATIC=OFF \
      -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF -DCMAKE_INSTALL_PREFIX=/usr/local \
 && cmake --build /tmp/b-linux --parallel \
 && cmake --install /tmp/b-linux \
 && ldconfig \
 # --- windows, static. CMake has to be told the target is Windows, otherwise
 # it probes the host compiler and concludes Linux.
 && cmake -S /tmp/sdl3 -B /tmp/b-win -G Ninja \
      -DCMAKE_SYSTEM_NAME=Windows \
      -DCMAKE_C_COMPILER=x86_64-w64-mingw32-gcc \
      -DCMAKE_CXX_COMPILER=x86_64-w64-mingw32-g++ \
      -DCMAKE_RC_COMPILER=x86_64-w64-mingw32-windres \
      -DCMAKE_FIND_ROOT_PATH=/usr/x86_64-w64-mingw32 \
      -DCMAKE_BUILD_TYPE=Release -DSDL_STATIC=ON -DSDL_SHARED=OFF \
      -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF -DCMAKE_INSTALL_PREFIX=/opt/sdl3-win \
 && cmake --build /tmp/b-win --parallel \
 && cmake --install /tmp/b-win \
 && rm -rf /tmp/sdl3 /tmp/b-linux /tmp/b-win /tmp/sdl3.tar.gz

WORKDIR /work

# Packaging tools are not needed for the ordinary native and Windows builds.
FROM build AS appimage
ARG SDL_VER
ARG SDL_SRC_SHA
RUN apt-get update \
 && apt-get install -y --no-install-recommends tcc file desktop-file-utils squashfs-tools binutils \
 && printf '%s\n' \
      'deb-src [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] http://deb.debian.org/debian bookworm main' \
      'deb-src [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] http://deb.debian.org/debian bookworm-updates main' \
      'deb-src [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] http://deb.debian.org/debian-security bookworm-security main' \
      > /etc/apt/sources.list.d/tinytoon-source.list \
 && apt-get update \
 && mkdir -p /opt/tinytoon-sources/tcc \
 && cd /opt/tinytoon-sources/tcc \
 && apt-get source --download-only tcc

# TinyCC does not emit GNU_STACK; modern glibc requires a non-executable stack.
ARG PATCHELF_VER=0.19.3
ARG PATCHELF_SHA=fac76a3c0b730e8d53ea1d10cd6015322d78c9900af91736f2cca51d5837b612
RUN mkdir -p /opt/tinytoon-sources/patchelf /opt/tinytoon-licenses /tmp/patchelf \
 && curl -fsSL -o /opt/tinytoon-sources/patchelf/source.tar.gz \
      "https://github.com/NixOS/patchelf/releases/download/${PATCHELF_VER}/patchelf-${PATCHELF_VER}.tar.gz" \
 && echo "${PATCHELF_SHA}  /opt/tinytoon-sources/patchelf/source.tar.gz" | sha256sum -c - \
 && tar -xzf /opt/tinytoon-sources/patchelf/source.tar.gz -C /tmp/patchelf --strip-components=1 \
 && cd /tmp/patchelf \
 && ./configure --prefix=/usr/local \
 && make -j"$(nproc)" \
 && make install \
 && cp COPYING /opt/tinytoon-licenses/patchelf.txt \
 && rm -rf /tmp/patchelf

ARG APPIMAGETOOL_SHA=ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0
RUN curl -fsSL -o /tmp/appimagetool.AppImage \
      https://github.com/AppImage/appimagetool/releases/download/1.9.1/appimagetool-x86_64.AppImage \
 && echo "${APPIMAGETOOL_SHA}  /tmp/appimagetool.AppImage" | sha256sum -c - \
 && chmod +x /tmp/appimagetool.AppImage \
 && cd /opt && /tmp/appimagetool.AppImage --appimage-extract \
 && mv squashfs-root appimagetool \
 && rm /tmp/appimagetool.AppImage

# Pin the Type-2 runtime too: appimagetool otherwise downloads a moving target.
RUN curl -fsSL -o /opt/appimage-runtime \
      https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-x86_64 \
 && echo '2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d  /opt/appimage-runtime' | sha256sum -c - \
 && curl -fsSL -o /opt/tinytoon-runtime-license \
      https://raw.githubusercontent.com/AppImage/type2-runtime/20251108/LICENSE

RUN curl -fsSL -o /tmp/sdl3.tar.gz \
      "https://github.com/libsdl-org/SDL/releases/download/release-${SDL_VER}/SDL3-${SDL_VER}.tar.gz" \
 && echo "${SDL_SRC_SHA}  /tmp/sdl3.tar.gz" | sha256sum -c - \
 && mkdir -p /opt/tinytoon-licenses \
 && tar -xOf /tmp/sdl3.tar.gz "SDL3-${SDL_VER}/LICENSE.txt" > /opt/tinytoon-licenses/SDL3.txt \
 && rm /tmp/sdl3.tar.gz

# Keep the default target identical to the ordinary build image.
FROM build AS default
