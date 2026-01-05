FROM ubuntu:22.04

RUN apt-get update && \
    apt-get install -y espeak-ng && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /app

CMD ["bash", "-lc", "sleep infinity"]
