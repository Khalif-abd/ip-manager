#!/usr/bin/env bash
# Автотесты ip-manager в одноразовых Docker-контейнерах. Сеть хоста не затрагивается:
# контейнеры запускаются с --network none, интерфейсы (bond0, VLAN, docker0…) создаются внутри.
#
#   tests/run.sh                 # все образы
#   tests/run.sh u2404           # один образ (u2404 | u2204 | d12)
#   tests/run.sh lint            # только bash -n + shellcheck
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT=$PWD
declare -A BASES=([u2404]=ubuntu:24.04 [u2204]=ubuntu:22.04 [d12]=debian:12)
want=("$@"); ((${#want[@]})) || want=(lint u2404 u2204 d12)
rc=0

build(){ docker build -q --build-arg BASE="${BASES[$1]}" -t "ipm-test:$1" tests >/dev/null; }

for t in "${want[@]}"; do
  if [[ $t == lint ]]; then
    echo "######## lint"
    bash -n ip-manager.sh && bash -n install.sh && bash -n uninstall.sh && bash -n tests/suite.sh && bash -n tests/run.sh && echo "bash -n: ok" || rc=1
    build u2404 || { echo "не удалось собрать образ"; rc=1; continue; }
    docker run --rm --network none -v "$ROOT:/src:ro" ipm-test:u2404 \
      shellcheck -S warning -s bash /src/ip-manager.sh /src/install.sh /src/uninstall.sh && echo "shellcheck -S warning: ok" || rc=1
    continue
  fi
  [[ -n ${BASES[$t]:-} ]] || { echo "неизвестный образ: $t"; rc=1; continue; }
  echo "######## $t (${BASES[$t]})"
  build "$t" || { echo "не удалось собрать образ $t"; rc=1; continue; }
  # NET_ADMIN — интерфейсы/адреса; SYS_ADMIN — только для `ip netns add` («роутер провайдера» в отдельном netns).
  docker run --rm --network none --cap-add NET_ADMIN --cap-add SYS_ADMIN \
    --sysctl net.ipv4.conf.all.promote_secondaries=1 \
    -v "$ROOT:/src:ro" "ipm-test:$t" bash /src/tests/suite.sh || rc=1
done
exit $rc
