ARG VM_REPOSITORY=OpenSmalltalk/opensmalltalk-vm
ARG VM_RELEASE=latest-build
ARG VM_URL=https://github.com/${VM_REPOSITORY}/releases/download/${VM_RELEASE}

FROM scratch AS vm-amd64
ARG VM_URL
ADD --unpack=true ${VM_URL}/squeak.cog.spur_linux64x64.tar.gz /

FROM scratch AS vm-arm64
ARG VM_URL
ADD --unpack=true ${VM_URL}/squeak.cog.spur_linux64ARMv8.tar.gz /

FROM vm-${TARGETARCH} AS vm

FROM ubuntu:26.04
LABEL org.opencontainers.image.source=https://github.com/OpenSmalltalk/opensmalltalk-vm
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        tini \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY --from=vm /*/ /opt/osvm/
COPY vm /usr/local/bin/vm
WORKDIR /work
ENTRYPOINT ["vm"]
