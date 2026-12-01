FROM debian:bookworm-slim
ENV LANG=C.UTF-8
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash curl jq openssl ca-certificates tar xz-utils coreutils util-linux \
    iproute2 passwd systemd shellcheck libnss3 libnspr4 libnss3-tools git \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /work
