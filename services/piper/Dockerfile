FROM ubuntu:22.04

RUN apt-get update && apt-get install -y \
    curl ca-certificates tar \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /opt/piper

RUN curl -L -o piper.tar.gz https://github.com/rhasspy/piper/releases/download/2023.11.14-2/piper_linux_x86_64.tar.gz \
    && tar -xzf piper.tar.gz \
    && rm piper.tar.gz \
    && ln -sf /opt/piper/piper/piper /usr/local/bin/piper \
    && chmod +x /opt/piper/piper/piper

CMD ["bash", "-lc", "sleep infinity"]
