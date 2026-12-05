# Одноразовый образ для tests/run.sh. Сеть хоста не затрагивается: контейнер запускается с --network none,
# все интерфейсы создаются внутри его собственного netns.
ARG BASE=ubuntu:24.04
FROM ${BASE}
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
      iproute2 python3 python3-yaml netplan.io ifupdown iputils-arping iputils-ping util-linux kmod procps shellcheck ca-certificates \
    && rm -rf /var/lib/apt/lists/*
