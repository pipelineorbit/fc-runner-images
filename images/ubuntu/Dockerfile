# syntax=docker/dockerfile:1
# Root file system of the guest image. build.sh exports the result as a tar
# (docker build --output type=tar) and finalize.sh turns it into ext4; the
# Docker image itself is never run.
ARG UBUNTU_VERSION=24.04
FROM ubuntu:${UBUNTU_VERSION}

ARG UBUNTU_VERSION
ARG IMAGE_VERSION=dev
ARG IMAGE_COMMIT=unknown
ARG ARCH=x86_64

COPY . /usr/local/src/fc-image
RUN for script in /usr/local/src/fc-image/provision/[0-9]*.sh; do \
      "$script" || exit 1; \
    done \
    && rm -rf /usr/local/src/fc-image
