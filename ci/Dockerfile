FROM docker.io/library/dart:3.14.1 AS sdk

FROM docker.io/library/fedora:45
COPY --from=sdk /usr/lib/dart /opt/dart
RUN dnf -y install \
        binutils btrfs-progs curl dosfstools edk2-ovmf glibc-gconv-extra \
        gnupg2 gzip mkosi mtools openssl qemu-system-x86 \
        mesa-dri-drivers mesa-libEGL libglvnd-egl virglrenderer \
        systemd systemd-udev systemd-ukify tar tesseract \
        tesseract-langpack-eng util-linux xz \
    && dnf clean all
