# Linux smoke environment for clients/linux — there is no Linux VM on the
# build Mac, so the client is built and exercised in a Debian container with
# Xvfb (X11 display), a dbus session with AT-SPI, and a GTK3 probe window.
FROM rust:bookworm

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        xvfb \
        x11-utils \
        xdotool \
        xfonts-base \
        dbus \
        dbus-x11 \
        at-spi2-core \
        libatk-bridge2.0-0 \
        python3-gi \
        gir1.2-gtk-3.0 \
        libgtk-3-0 \
        fonts-dejavu-core \
        pkg-config \
        libasound2-dev \
        libasound2 \
        clang \
        libpipewire-0.3-dev \
        pipewire \
        libssl-dev \
        openssl \
    && rm -rf /var/lib/apt/lists/*

ENV XDG_RUNTIME_DIR=/tmp/xdg
