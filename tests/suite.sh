#!/usr/bin/env bash
# Выполняется ВНУТРИ одноразового контейнера (см. tests/run.sh). Строит в его собственном netns
# копию сервера Cherry: bond0 (основной /26 + floating /32), VLAN bond0.1953, docker0, br-*,
# а «роутер провайдера» живёт в отдельном netns и отвечает на ARP/ping.
set -uo pipefail
SRC=${SRC:-/src}
IPM=(bash "$SRC/ip-manager.sh")
OV=/etc/netplan/90-ip-manager.yaml
ST=/var/lib/ip-manager
PASS=0 FAIL=0 OUT="" RC=0
FAILED=()

ok(){ PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad(){ FAIL=$((FAIL+1)); FAILED+=("$CASE: $1"); printf '  FAIL %s\n' "$1"; [[ -n ${2:-} ]] && printf '%s\n' "$2" | sed 's/^/       | /' | head -n 25; }
run(){ OUT=$("$@" 2>&1); RC=$?; }
ipm(){ run "${IPM[@]}" "$@"; }
rc_is(){ if [[ $RC -eq $1 ]]; then ok "$2 (rc=$RC)"; else bad "$2 (rc=$RC, ожидался $1)" "$OUT"; fi; }
rc_fail(){ if [[ $RC -ne 0 ]]; then ok "$1 (rc=$RC)"; else bad "$1 (rc=0, ожидался отказ)" "$OUT"; fi; }
out_has(){ if grep -Eq -- "$1" <<<"$OUT"; then ok "$2"; else bad "$2 — в выводе нет /$1/" "$OUT"; fi; }
out_hasnt(){ if grep -Eq -- "$1" <<<"$OUT"; then bad "$2 — в выводе есть /$1/" "$OUT"; else ok "$2"; fi; }
check(){ local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
check_not(){ local d=$1; shift; if "$@" >/dev/null 2>&1; then bad "$d"; else ok "$d"; fi; }
has_addr(){ ip -o -4 addr show dev "$1" | awk '{print $4}' | grep -Fqx "$2"; }
in_file(){ grep -Fq -- "$2" "$1" 2>/dev/null; }
# Всё, что не должно меняться при отказе/откате: runtime, маршруты, правила, state, постоянные конфиги.
fp(){
  { ip -o -4 addr show | awk '{print $2, $4}' | sort; ip -4 route show table all | grep -v '^local\|^broadcast' | sort; ip rule show
    for f in "$ST"/managed.tsv "$ST"/subnets.tsv "$ST"/blocked.tsv "$OV" /etc/network/interfaces.d/ip-manager \
             /etc/systemd/network/10-bond0.network.d/90-ip-manager.conf /tmp/nm.addresses; do
      echo "== $f"; [[ -e $f ]] && cat "$f"; done
    ls "$ST/journal" 2>/dev/null | sed 's/^/journal: /'
  } 2>/dev/null | sha256sum | cut -d' ' -f1
}
plan_adds(){ awk '/Будут добавлены/{f=1; next} f && /^    [0-9]/{print $1; next} f{f=0}' <<<"$OUT"; }

env_down(){
  ip netns del provider 2>/dev/null
  local l; for l in bond0.1953 bond0 enp1s0f0 enp1s0f1 docker0 br-abc eth9; do ip link del "$l" 2>/dev/null; done
  local p; for p in $(ip rule show | awk -F: '$1>=1000 && $1<3000 {print $1}'); do ip rule del priority "$p" 2>/dev/null; done
  local t; for t in $(seq 100 110); do ip route flush table "$t" 2>/dev/null; done
  rm -rf "$ST" /etc/netplan /run/systemd/network /run/netplan /etc/network/interfaces /etc/network/interfaces.d /etc/systemd/network \
         /var/log/ip-manager.log /tmp/shim /tmp/nm.addresses
  mkdir -p /etc/netplan
}
env_up(){
  env_down
  ip netns add provider
  ip link add enp1s0f0 type veth peer name prov0 netns provider
  ip link add enp1s0f1 type dummy
  ip link add bond0 type bond mode active-backup miimon 50
  ip link set enp1s0f0 master bond0
  ip link set bond0 up; ip link set enp1s0f0 up
  ip -n provider link set lo up; ip -n provider link set prov0 up
  local a; for a in 185.191.117.65/26 84.32.223.185/29 84.32.108.113/29 203.0.113.1/29; do ip -n provider addr add "$a" dev prov0; done
  ip addr add 185.191.117.99/26 dev bond0
  ip addr add 5.199.160.10/32 dev bond0; ip addr add 5.199.160.11/32 dev bond0
  ip route add default via 185.191.117.65 dev bond0
  ip link add link bond0 name bond0.1953 type vlan id 1953; ip link set bond0.1953 up; ip addr add 10.205.122.19/24 dev bond0.1953
  ip link add docker0 type bridge; ip link set docker0 up; ip addr add 172.17.0.1/16 dev docker0
  ip link add br-abc type bridge; ip link set br-abc up; ip addr add 172.18.0.1/16 dev br-abc
  cat >/etc/netplan/50-cloud-init.yaml <<'Y'
network:
  version: 2
  ethernets:
    enp1s0f0: {}
    enp1s0f1: {}
  bonds:
    bond0:
      interfaces: [enp1s0f0, enp1s0f1]
      addresses: [185.191.117.99/26, 5.199.160.10/32, 5.199.160.11/32]
      routes:
        - to: default
          via: 185.191.117.65
      parameters:
        mode: active-backup
  vlans:
    bond0.1953:
      id: 1953
      link: bond0
      addresses: [10.205.122.19/24]
Y
  chmod 600 /etc/netplan/50-cloud-init.yaml
  local i; for i in $(seq 1 50); do ping -c1 -W1 185.191.117.65 >/dev/null 2>&1 && return 0; sleep 0.1; done
  echo "ВНИМАНИЕ: шлюз тестового стенда не отвечает" >&2
}
case_(){ CASE=$1; printf '\n== %s\n' "$1"; }

# ---------------------------------------------------------------------------------------------
case_ "00 стенд и синтаксис"
env_up
check "bash -n ip-manager.sh" bash -n "$SRC/ip-manager.sh"
check "bash -n install.sh, uninstall.sh" bash -c "bash -n $SRC/install.sh && bash -n $SRC/uninstall.sh"
check "встроенный python компилируется" bash -c "sed -n \"/^PY_HELPER=/,/^PY\$/p\" $SRC/ip-manager.sh | sed '1d;\$d' | python3 -c 'import sys; compile(sys.stdin.read(), \"helper\", \"exec\")'"
ipm list
rc_is 0 "list работает на bond0 (netplan)"
out_has 'bond0 \(bond\)' "интерфейс определён как bond"
out_has 'netplan' "backend netplan"
out_has '5\.199\.160\.10/32 +\[внешний\]' "floating IP провайдера помечен как внешний"
check_not "list ничего не создал в /run/systemd/network" test -e /run/systemd/network
check_not "list не создал overlay" test -e "$OV"

# ---------------------------------------------------------------------------------------------
case_ "01 подсеть /29: план (--dry-run)"
F=$(fp)
ipm add 84.32.223.184/29 --dry-run
rc_fail "без терминала шлюз нужно указать явно"
out_has '--gw 84\.32\.223\.185' "подсказка называет первый адрес как шлюз"
ipm add 84.32.223.184/29 --gw 84.32.223.185 --dry-run
rc_is 0 "dry-run с --gw"
A=$(plan_adds | paste -sd' ' -)
[[ $A == "84.32.223.186/32 84.32.223.187/32 84.32.223.188/32 84.32.223.189/32 84.32.223.190/32" ]] && ok "в плане ровно .186–.190 с /32" || bad "состав плана: $A" "$OUT"
out_has '84\.32\.223\.184 +адрес сети' "адрес сети показан как пропущенный"
out_has '84\.32\.223\.185 +шлюз' "шлюз показан как пропущенный"
out_has '84\.32\.223\.191 +broadcast' "broadcast показан как пропущенный"
out_has 'Новых маршрутов не появится' "для /32 маршруты не появляются"
out_has '90-ip-manager\.yaml' "показан целевой файл"
out_has '\+ адрес 84\.32\.223\.186/32' "показан diff overlay"
out_has 'default via 185\.191\.117\.65' "показан default route, который не меняется"
[[ $(fp) == "$F" ]] && ok "dry-run ничего не изменил (runtime, state, файлы)" || bad "dry-run что-то изменил"
check_not "dry-run не трогал /run/systemd/network" test -e /run/systemd/network
ipm add 84.32.223.184/29 --no-gw --dry-run --no-arp   # --no-arp: на стенде .185 держит «роутер провайдера»
A=$(plan_adds | paste -sd' ' -)
[[ $A == "84.32.223.185/32 84.32.223.186/32 84.32.223.187/32 84.32.223.188/32 84.32.223.189/32 84.32.223.190/32" ]] && ok "--no-gw: .185 становится рабочим, сеть и broadcast всё равно исключены" || bad "--no-gw: $A" "$OUT"
ipm add 84.32.223.184/29 --gw 84.32.223.190 --dry-run --no-arp
A=$(plan_adds | paste -sd' ' -)
[[ $A == "84.32.223.185/32 84.32.223.186/32 84.32.223.187/32 84.32.223.188/32 84.32.223.189/32" ]] && ok "--gw .190: исключён указанный шлюз" || bad "--gw .190: $A" "$OUT"
ipm add 84.32.223.184/29 --no-gw --dry-run
out_has '84\.32\.223\.185 +уже отвечает в сети' "--no-gw без --no-arp: адрес роутера провайдера обнаружен по ARP и пропущен"
ipm add 84.32.223.184/29 --gw 84.32.223.184 --dry-run; rc_fail "шлюз = адрес сети отклонён"
ipm add 84.32.223.184/29 --gw 84.32.223.200 --dry-run; rc_fail "шлюз вне подсети отклонён"
run script -qec "bash $SRC/ip-manager.sh add 84.32.223.184/29 --dry-run" /dev/null </dev/null
out_has 'Шлюз: +84\.32\.223\.185 — первый адрес' "в терминале шлюз по умолчанию = первый адрес и напечатан явно"
out_hasnt '^ +84\.32\.223\.185/32' "в терминале шлюз по умолчанию не попал в адреса"

# ---------------------------------------------------------------------------------------------
case_ "02 подсеть /29: применение, идемпотентность"
ipm add 84.32.223.184/29 --gw 84.32.223.185 -y --no-verify
rc_is 0 "add подсети"
for i in 186 187 188 189 190; do check "runtime: 84.32.223.$i/32 на bond0" has_addr bond0 "84.32.223.$i/32"; done
for i in 184 185 191; do check_not "runtime: 84.32.223.$i НЕ назначен" bash -c "ip -o -4 addr show | grep -q '84\.32\.223\.$i/'"; done
check "overlay содержит 84.32.223.190/32" in_file "$OV" "84.32.223.190/32"
check_not "overlay не содержит шлюз" in_file "$OV" "84.32.223.185"
check "подсеть зарегистрирована со шлюзом и режимом /32" grep -Pq '^bond0\t84\.32\.223\.184/29\t84\.32\.223\.185\t-\t-\t0\t32$' "$ST/subnets.tsv"
check "default route не изменился" bash -c "ip -4 route show default | grep -q '^default via 185.191.117.65 dev bond0'"
check "исходящий адрес — основной IP" bash -c "ip -4 route get 1.1.1.1 | grep -q 'src 185.191.117.99'"
check "floating IP провайдера на месте" has_addr bond0 5.199.160.10/32
check "live netplan generate выполнен: адрес в /run/systemd/network" grep -q 'Address=84.32.223.190/32' /run/systemd/network/10-netplan-bond0.network
check "журнал транзакции убран" test ! -e "$ST/journal"
out_has 'Gratuitous ARP' "gratuitous ARP отправлен"
ipm check 84.32.223.186; out_has 'под управлением IP Manager, записан в постоянную конфигурацию' "check видит адрес как управляемый и закреплённый"
exec 8>/run/ip-manager.lock; flock -n 8
ipm list; rc_fail "второй экземпляр при занятой блокировке отклонён"; out_has 'другой экземпляр' "…с понятным сообщением"
run "${IPM[@]}" uninstall -y; rc_fail "uninstall тоже уважает блокировку"
exec 8>&-
F=$(fp)
ipm add 84.32.223.184/29 --gw 84.32.223.185 -y --no-verify
rc_is 0 "повторный add той же подсети"
out_has 'Нечего добавлять' "повтор — no-op"
[[ $(fp) == "$F" ]] && ok "повтор ничего не изменил" || bad "повтор что-то изменил"
ipm add 84.32.223.187 -y --no-verify; rc_is 0 "повтор одного адреса — no-op"; out_has 'Нечего добавлять' "…и сообщает об этом"
ipm add 84.32.223.185 -y; rc_fail "шлюз зарегистрированной подсети отклонён как /32"
ipm add 84.32.223.184-191 --dry-run
out_hasnt 'Будут добавлены' "диапазон по всей подсети: добавлять нечего (сеть/шлюз/broadcast/занятые пропущены)"
ipm check; rc_is 0 "check"; out_has 'расхождений нет' "check: state ↔ overlay ↔ runtime согласованы"

# ---------------------------------------------------------------------------------------------
case_ "03 --prefix subnet и перенятие (adopt) адресов, поднятых вручную как /29"
for i in 114 115 116; do ip addr add 84.32.108.$i/29 dev bond0; done
F_RT=$(ip -o -4 addr show | sort | sha256sum)
ipm add 84.32.108.112/29 --gw 84.32.108.113 --dry-run
out_has 'берём под управление' "ручные адреса распознаны для adopt"
out_has '^ +84\.32\.108\.114/29' "adopt сохраняет runtime-маску /29"
A=$(plan_adds | paste -sd' ' -)
[[ $A == "84.32.108.117/32 84.32.108.118/32" ]] && ok "недостающие .117/.118 будут добавлены как /32" || bad "план: $A" "$OUT"
ipm add 84.32.108.112/29 --gw 84.32.108.113 --prefix subnet -y --no-verify
rc_is 0 "add с --prefix subnet + adopt"
check "adopt: .114/29 в overlay" in_file "$OV" "84.32.108.114/29"
check ".117 добавлен с маской /29" has_addr bond0 84.32.108.117/29
check "маршрут подсети один и connected" bash -c "[[ \$(ip -4 route show 84.32.108.112/29 | wc -l) -eq 1 ]]"
check "default route не изменился" bash -c "ip -4 route show default | grep -q '^default via 185.191.117.65 dev bond0'"
check "исходящий адрес — основной IP" bash -c "ip -4 route get 1.1.1.1 | grep -q 'src 185.191.117.99'"
check "предыдущая подсеть осталась в overlay" in_file "$OV" "84.32.223.186/32"
ipm add 5.199.160.10 -y; rc_is 0 "адрес из YAML провайдера не перенимается"; out_has 'конфигурации провайдера' "…причина названа"
check_not "…и в overlay не попал" in_file "$OV" "5.199.160.10"

# ---------------------------------------------------------------------------------------------
case_ "04 границы маски и пересечения"
F=$(fp)
ipm add 64.0.0.5/2 -y; rc_fail "/2 отклонён"; out_has '/24 до /32' "…с объяснением"
ipm add 198.51.100.7/23 -y; rc_fail "/23 отклонён"
ipm add 198.51.100.0/22 --gw 198.51.100.1 -y; rc_fail "подсеть /22 отклонена"
ipm add 198.51.100.1/24 -y; rc_fail "первый адрес незарегистрированной подсети (вероятный шлюз) отклонён"; out_has 'шлюз провайдера' "…причина названа"
ipm add 198.51.100.7/24 --dry-run; rc_is 0 "/24 разрешён"; out_has '198\.51\.100\.0/24 dev bond0' "…и маршрут показан в плане"
ipm add 198.51.100.7/16 --force --dry-run; rc_is 0 "/16 только с --force"
ipm add 185.191.117.100/26 -y; rc_fail "маска, пересекающаяся с подсетью основного IP, отклонена"; out_has 'основного IP' "…причина названа"
ipm add 172.17.5.5/24 -y; rc_fail "пересечение с сетью docker0 отклонено"
ipm add 172.17.5.5 -y; rc_fail "/32 внутри сети docker0 отклонён"; out_has 'docker0' "…причина названа"
ipm add 172.18.9.9 -y; rc_fail "/32 внутри сети br-abc отклонён"
ipm add 10.205.122.50/24 -y; rc_fail "пересечение с VLAN bond0.1953 отклонено"
ipm subnet add 172.17.4.0/24 --no-gw -y; rc_fail "подсеть внутри сети docker0 не регистрируется"
ipm subnet add 185.191.117.64/26 --gw 185.191.117.65 -y; rc_fail "подсеть основного IP не регистрируется"
ip route add 198.18.0.0/24 dev docker0
ipm add 198.18.0.9/24 -y; rc_fail "пересечение с существующим маршрутом отклонено"; out_has 'маршрут' "…причина названа"
ipm add 198.18.0.9 -y; rc_fail "/32 внутри чужого маршрута отклонён"
ip route del 198.18.0.0/24 dev docker0
ipm add 185.191.117.99 -y; rc_fail "основной IP отклонён"
ipm add 185.191.117.65 -y; rc_fail "default gateway отклонён"
ipm add 127.0.0.5 -y; rc_fail "loopback отклонён"
ipm add 185.191.117.60-70 --dry-run
A=$(plan_adds | paste -sd' ' -)
[[ $A == "185.191.117.60/32 185.191.117.61/32 185.191.117.62/32 185.191.117.63/32 185.191.117.66/32 185.191.117.67/32 185.191.117.68/32 185.191.117.69/32 185.191.117.70/32" ]] \
  && ok "диапазон без подсети: адрес сети основного /26 (.64) и default gw (.65) пропущены" || bad "план: $A" "$OUT"
ipm add 198.51.100.250-198.51.101.3 --dry-run
A=$(plan_adds | paste -sd' ' -)
[[ $A != *"198.51.100.255/"* && $A != *"198.51.101.0/"* && $A == *"198.51.101.1/32"* ]] && ok "диапазон через границу /24: .255 и .0 пропущены" || bad "план: $A" "$OUT"
ipm add 198.51.100.0 -y; rc_fail "одиночный .0 вне подсети отклонён без --force"
[[ $(fp) == "$F" ]] && ok "все отказы ничего не изменили" || bad "после отказов состояние изменилось"

# ---------------------------------------------------------------------------------------------
case_ "05 --random: только из зарегистрированной подсети, без шлюза/сети/broadcast"
ipm del 84.32.223.184/29 -y; rc_is 0 "del всей подсети"
check_not "адреса сняты" has_addr bond0 84.32.223.186/32
check "адреса другой подсети остались" has_addr bond0 84.32.108.114/29
BADPICK=0
for i in $(seq 1 25); do
  ipm add --random 3 --from 84.32.223.184/29 --dry-run --no-arp
  P=$(plan_adds)
  [[ $(wc -l <<<"$P") -eq 3 ]] || BADPICK=1
  grep -Eq '84\.32\.223\.(184|185|191)/|185\.191\.117\.99' <<<"$P" && BADPICK=1
  grep -Evq '^84\.32\.223\.(186|187|188|189|190)/32$' <<<"$P" && BADPICK=1
done
((BADPICK)) && bad "случайный выбор дал запрещённый адрес" "$P" || ok "25 прогонов --random 3: только .186–.190, по 3 разных"
ipm add --random 6 --from 84.32.223.184/29 --dry-run; rc_fail "запрошено больше, чем свободно"
ipm add --random 2 --from 185.191.117.64/26 --dry-run; rc_fail "--random из подсети основного IP отклонён (H2)"
ipm add --random 2 --from 198.51.100.0/24 --dry-run; rc_fail "--random из незарегистрированной подсети отклонён"
ipm block 84.32.223.186; ipm add --random 4 --from 84.32.223.184/29 --dry-run --no-arp
out_hasnt '^ +84\.32\.223\.186/' "заблокированный адрес не выдаётся"
ipm unblock 84.32.223.186

# ---------------------------------------------------------------------------------------------
case_ "06 защита от потери: state пропал/пуст"
ipm add 84.32.223.186-188 -y --no-verify; rc_is 0 "подготовка: 3 адреса"
: >"$ST/managed.tsv"
ipm list; out_has 'пропал из state' "list сообщает о пропаже state"
ipm add 84.32.223.190 -y --no-verify
rc_is 0 "add при пустом state"
for i in 186 187 188 190; do check "overlay сохранил/получил .$i" in_file "$OV" "84.32.223.$i/32"; done
check "overlay сохранил adopt-адрес другой подсети" in_file "$OV" "84.32.108.114/29"
check "state восстановлен из overlay" grep -Fq "84.32.223.186/32" "$ST/managed.tsv"
check "state восстановлен (другая подсеть)" grep -Fq "84.32.108.116/29" "$ST/managed.tsv"
rm -f "$ST/managed.tsv"
ipm del 84.32.223.190 -y; rc_is 0 "del при удалённом файле state"
check "после del остальные адреса в overlay" in_file "$OV" "84.32.223.187/32"
check_not "удалённый адрес ушёл из overlay" in_file "$OV" "84.32.223.190/32"

case_ "07 защита от потери: посторонние правки overlay, чужой интерфейс в state"
cp "$OV" /tmp/ov.bak
sed -i 's|^      addresses:|      mtu: 1400\n      addresses:|' "$OV"
F=$(fp)
ipm add 84.32.223.189 -y; rc_fail "overlay с посторонней настройкой: отказ"; out_has 'не просила убирать|не создавал' "…причина названа"
[[ $(fp) == "$F" ]] && ok "отказ ничего не изменил" || bad "после отказа состояние изменилось"
cp /tmp/ov.bak "$OV"
printf 'eth9\t203.0.113.77/32\n' >>"$ST/managed.tsv"
F=$(fp)
ipm add 84.32.223.189 -y; rc_fail "в state есть интерфейс, которого нет: отказ"; out_has 'forget eth9' "…подсказан forget"
[[ $(fp) == "$F" ]] && ok "отказ ничего не изменил" || bad "после отказа состояние изменилось"
ipm forget eth9 -y; rc_is 0 "forget eth9"
check_not "строка eth9 убрана" grep -q eth9 "$ST/managed.tsv"
check "адреса bond0 в overlay целы" in_file "$OV" "84.32.223.187/32"
ipm add 84.32.223.189 -y --no-verify; rc_is 0 "после forget add снова работает"

# ---------------------------------------------------------------------------------------------
case_ "08 откат при сбое (симуляция)"
F=$(fp)
run env IPM_FAULT=runtime-add "${IPM[@]}" add 84.32.223.190 -y --no-verify
rc_fail "сбой ip address add"; out_has 'Откат выполнен' "откат выполнен"
[[ $(fp) == "$F" ]] && ok "runtime, overlay и state как до операции" || bad "после отката состояние отличается"
run env IPM_FAULT=verify "${IPM[@]}" add 84.32.223.190 -y --no-verify
rc_fail "проверка после изменения не прошла"; out_has 'Откат выполнен' "откат выполнен"
[[ $(fp) == "$F" ]] && ok "адрес снят, overlay и state возвращены" || bad "после отката состояние отличается"
run env IPM_FAULT=persist "${IPM[@]}" add 84.32.223.190 -y --no-verify
rc_fail "сбой сразу после записи overlay"
[[ $(fp) == "$F" ]] && ok "overlay и state возвращены" || bad "после отката состояние отличается"
check_not "live netplan снова без адреса" grep -q '84.32.223.190' /run/systemd/network/10-netplan-bond0.network
run env IPM_FAULT=verify "${IPM[@]}" del 84.32.223.186-188 -y
rc_fail "сбой проверки после del"
[[ $(fp) == "$F" ]] && ok "удалённые адреса возвращены, файлы возвращены" || bad "после отката del состояние отличается"
# настоящий сбой проверки: во время операции «пропадает» default route
mkdir -p /tmp/shim; cat >/tmp/shim/ip <<'S'
#!/bin/bash
if [[ "$1 $2" == "address add" && $3 == 84.32.223.190/32 ]]; then /usr/sbin/ip route del default; fi
exec /usr/sbin/ip "$@"
S
chmod +x /tmp/shim/ip
run env PATH="/tmp/shim:$PATH" "${IPM[@]}" add 84.32.223.190 -y --no-verify
rc_fail "default route изменился во время операции → отказ"; out_has 'изменился default route' "…причина названа"
check_not "адрес снят откатом" has_addr bond0 84.32.223.190/32
check_not "overlay без адреса" in_file "$OV" "84.32.223.190/32"
ip route add default via 185.191.117.65 dev bond0 2>/dev/null
rm -rf /tmp/shim
[[ $(fp) == "$F" ]] && ok "после восстановления маршрута всё как было" || bad "состояние отличается"

# посторонний интерфейс (docker убрал свой bridge) во время операции — не повод для отката
mkdir -p /tmp/shim; cat >/tmp/shim/ip <<'S'
#!/bin/bash
if [[ "$1 $2" == "address add" && $3 == 84.32.223.190/32 ]]; then /usr/sbin/ip link del br-abc; fi
exec /usr/sbin/ip "$@"
S
chmod +x /tmp/shim/ip
run env PATH="/tmp/shim:$PATH" "${IPM[@]}" add 84.32.223.190 -y --no-verify
rc_is 0 "исчезновение чужого интерфейса (br-abc) во время операции не вызывает откат"
check "адрес добавлен" has_addr bond0 84.32.223.190/32
rm -rf /tmp/shim
ipm del 84.32.223.190 -y; rc_is 0 "возврат к исходному набору адресов"

case_ "09 прерывание: SIGTERM (trap) и kill -9 (журнал)"
F=$(fp)
run env IPM_FAULT=runtime IPM_FAULT_ACTION=term "${IPM[@]}" add 84.32.223.190 -y --no-verify
rc_fail "SIGTERM после изменения runtime"; out_has 'Операция прервана' "trap сработал"
[[ $(fp) == "$F" ]] && ok "trap откатил runtime, overlay и state" || bad "после SIGTERM состояние отличается"
run env IPM_FAULT=runtime IPM_FAULT_ACTION=kill "${IPM[@]}" add 84.32.223.190 -y --no-verify
rc_fail "kill -9 после изменения runtime"
check "после kill -9 остался журнал" test -f "$ST/journal/meta"
check "после kill -9 адрес ещё висит (расхождение)" has_addr bond0 84.32.223.190/32
ipm list; out_has 'незавершённ' "list предупреждает о незавершённой операции"
check "list (только чтение) журнал не трогал" test -f "$ST/journal/meta"
ipm recover; rc_is 0 "recover"
[[ $(fp) == "$F" ]] && ok "recover вернул runtime, overlay и state" || bad "после recover состояние отличается"
run env IPM_FAULT=persist IPM_FAULT_ACTION=kill "${IPM[@]}" del 84.32.223.186 -y
check "kill -9 посреди del: журнал есть" test -f "$ST/journal/meta"
ipm add 84.32.223.190 -y --no-verify; rc_is 0 "следующая команда сама отменяет прерванную и выполняется"
out_has 'незавершённая операция' "…и сообщает об этом"
check "адрес из прерванного del на месте" has_addr bond0 84.32.223.186/32
check "…и в overlay" in_file "$OV" "84.32.223.186/32"
check "новый адрес добавлен" has_addr bond0 84.32.223.190/32

# ---------------------------------------------------------------------------------------------
case_ "10 del: только свои адреса, остальное не трогается"
ipm del 5.199.160.10 -y; rc_fail "внешний адрес удалить нельзя"
ipm del 185.191.117.99 -y; rc_fail "основной IP удалить нельзя"
ipm del 84.32.223.190 --dry-run; rc_is 0 "del --dry-run"; check "dry-run не удалил" has_addr bond0 84.32.223.190/32
ipm del 84.32.223.190 -y --blocked; rc_is 0 "del --blocked"
check_not "адрес снят" has_addr bond0 84.32.223.190/32
check "остальные на месте" has_addr bond0 84.32.223.187/32
check "помечен заблокированным" grep -q '^84.32.223.190' "$ST/blocked.tsv"
ipm add 84.32.223.190 -y; rc_fail "заблокированный адрес не добавляется"
ipm del 84.32.108.114 -y; rc_is 0 "del первого адреса /29 (promote_secondaries)"
check "остальные адреса /29 живы" has_addr bond0 84.32.108.115/29
ipm subnet del 84.32.223.184/29 -y; rc_fail "subnet del при живых адресах отклонён"

# ---------------------------------------------------------------------------------------------
case_ "11 --dev: второй интерфейс, overlay по всем интерфейсам state"
ipm add --dev bond0.1953 10.205.122.50 -y --no-verify; rc_is 0 "add --dev bond0.1953"
check "адрес на VLAN" has_addr bond0.1953 10.205.122.50/32
check "overlay: секция vlans" grep -q '^  vlans:' "$OV"
check "overlay: секция bonds цела" in_file "$OV" "84.32.223.187/32"
ipm add 84.32.223.190 --dry-run; ipm unblock 84.32.223.190
ipm add 84.32.223.190 -y --no-verify; rc_is 0 "add на bond0 после VLAN"
check "overlay: адрес VLAN не потерян (M1)" in_file "$OV" "10.205.122.50/32"
ipm list --dev bond0.1953; out_has '10\.205\.122\.50/32 +\[IP Manager\]' "list --dev показывает адрес VLAN"
ipm add --dev nope0 1.2.3.4 -y; rc_fail "несуществующий --dev отклонён"

case_ "12 M4: определение исчезло из базового netplan"
python3 - <<'P'
import yaml
p='/etc/netplan/50-cloud-init.yaml'; d=yaml.safe_load(open(p)); d['network'].pop('vlans'); yaml.safe_dump(d, open(p,'w'))
P
ipm list; rc_is 0 "list работает, хотя overlay теперь ломает netplan generate"
out_has 'нет в базовой конфигурации netplan' "preflight предупреждает (M4)"
F=$(fp)
ipm add 84.32.223.189 --dry-run; rc_fail "изменение отклонено, пока overlay ссылается на исчезнувший vlan"
[[ $(fp) == "$F" ]] && ok "…и ничего не изменено" || bad "состояние изменилось"
ipm forget bond0.1953 -y; rc_is 0 "forget bond0.1953 убирает блок из overlay"
check_not "overlay без vlans" grep -q 'vlans' "$OV"
check "адреса bond0 целы" in_file "$OV" "84.32.223.187/32"
check "runtime-адрес VLAN не тронут" has_addr bond0.1953 10.205.122.50/32
ipm check; out_has 'расхождений нет' "после forget всё согласовано"

# ---------------------------------------------------------------------------------------------
case_ "13 ARP: занятый адрес не берётся"
ip -n provider addr add 84.32.223.189/32 dev prov0
ipm del 84.32.223.189 -y >/dev/null 2>&1
ipm add 84.32.223.189 -y --no-verify
out_has 'уже отвечает в сети' "DAD: адрес, занятый другим устройством, пропущен"
check_not "…и не назначен" has_addr bond0 84.32.223.189/32
ipm add 84.32.223.189 --no-arp --dry-run; out_has '84\.32\.223\.189/32' "--no-arp отключает проверку"
ip -n provider addr del 84.32.223.189/32 dev prov0

# ---------------------------------------------------------------------------------------------
case_ "14 policy routing: только по флагу, шлюз проверяется, локальные сети не перехватываются"
ipm subnet add 203.0.113.0/29 --gw 203.0.113.1 -y; rc_is 0 "subnet add без --routing"
check "правил не появилось" bash -c "! ip rule show | grep -q 203.0.113"
check_not "overlay без routes" grep -q 'routing-policy' "$OV"
ipm subnet del 203.0.113.0/29 -y; rc_is 0 "subnet del"
F=$(fp)
ipm subnet add 203.0.113.8/29 --gw 203.0.113.9 --routing -y; rc_fail "--routing: шлюз не отвечает на ARP → отказ"
[[ $(fp) == "$F" ]] && ok "отказ ничего не изменил" || bad "состояние изменилось"
ipm subnet add 203.0.113.0/29 --gw 203.0.113.1 --routing -y; rc_is 0 "subnet add --routing (шлюз отвечает)"
check "table 100: default via шлюз подсети" bash -c "ip -4 route show table 100 | grep -q 'default via 203.0.113.1 dev bond0'"
check "правило from подсеть → table 100" bash -c "ip rule show | grep -q 'from 203.0.113.0/29 lookup 100'"
check "исключение: к 172.16.0.0/12 через main" bash -c "ip rule show | grep -q 'from 203.0.113.0/29 to 172.16.0.0/12 lookup main'"
check "исключение: к 10.0.0.0/8 через main" bash -c "ip rule show | grep -q 'from 203.0.113.0/29 to 10.0.0.0/8 lookup main'"
ipm add 203.0.113.2 -y --no-verify; rc_is 0 "add адреса из подсети с policy routing"
check "с адреса подсети наружу — через шлюз подсети" bash -c "ip -4 route get 1.1.1.1 from 203.0.113.2 | grep -q 'via 203.0.113.1'"
check "с адреса подсети к docker — напрямую (не перехвачено)" bash -c "ip -4 route get 172.17.0.9 from 203.0.113.2 | grep -q 'dev docker0'"
check "основной трафик не изменился" bash -c "ip -4 route get 1.1.1.1 | grep -q 'via 185.191.117.65 dev bond0 src 185.191.117.99'"
check "overlay: routing-policy записан" grep -q 'routing-policy' "$OV"
check "live netplan: правило с To=" grep -q 'To=172.16.0.0/12' /run/systemd/network/10-netplan-bond0.network
ipm check; out_has 'default via 203\.0\.113\.1 в table 100' "check видит маршрут"; out_hasnt 'отсутствует' "check: все правила активны"
ipm del 203.0.113.2 -y; ipm subnet del 203.0.113.0/29 -y; rc_is 0 "subnet del с policy routing"
check "правила убраны" bash -c "! ip rule show | grep -q 203.0.113"
check "table 100 пуста" bash -c "[[ -z \$(ip -4 route show table 100 2>/dev/null) ]]"
check_not "overlay без routing-policy" grep -q 'routing-policy' "$OV"
check "адреса в overlay целы" in_file "$OV" "84.32.223.187/32"

# ---------------------------------------------------------------------------------------------
case_ "15 совместимость со state/overlay версии 1.3.6"
env_up
mkdir -p "$ST"; printf 'bond0\t84.32.223.186/29\nbond0\t84.32.223.187/29\n' >"$ST/managed.tsv"
printf 'bond0\t84.32.223.184/29\t84.32.223.185\t-\t-\t0\n' >"$ST/subnets.tsv"; : >"$ST/blocked.tsv"
cat >"$OV" <<'Y'
network:
  version: 2
  bonds:
    bond0:
      addresses:
        - 84.32.223.186/29
        - 84.32.223.187/29
Y
chmod 600 "$OV"; ip addr add 84.32.223.186/29 dev bond0; ip addr add 84.32.223.187/29 dev bond0
ipm list; rc_is 0 "list на данных 1.3.6"; out_hasnt 'Расхождения' "расхождений нет"
ipm add 84.32.223.188 -y --no-verify; rc_is 0 "add в старую подсеть"
check "старая подсеть сохраняет маску /29" has_addr bond0 84.32.223.188/29
check "старые адреса в overlay" in_file "$OV" "84.32.223.186/29"
ipm subnet add 203.0.113.0/29 --gw 203.0.113.1 --no-routing -y; rc_is 0 "старый флаг --no-routing принимается"
ipm add 203.0.113.0/29 -y --no-verify; rc_is 0 "add зарегистрированной подсети без --gw и без терминала"
check "…адреса /32" has_addr bond0 203.0.113.2/32

# ---------------------------------------------------------------------------------------------
case_ "16 backend ifupdown"
env_up; rm -f /etc/netplan/*.yaml
mkdir -p /etc/network/interfaces.d
printf 'source /etc/network/interfaces.d/*\nauto bond0\niface bond0 inet static\n    address 185.191.117.99/26\n    gateway 185.191.117.65\n' >/etc/network/interfaces
IU=/etc/network/interfaces.d/ip-manager
ipm list; rc_is 0 "list (ifupdown)"; out_has 'ifupdown' "backend ifupdown"
ipm add 84.32.223.184/29 --gw 84.32.223.185 -y --no-verify; rc_is 0 "add подсети (ifupdown)"
check "runtime .186/32" has_addr bond0 84.32.223.186/32
check "hook up записан" in_file "$IU" "up ip address add 84.32.223.186/32 dev bond0"
check_not "шлюз не записан" in_file "$IU" "84.32.223.185"
F=$(fp)
ipm add 84.32.223.184/29 --gw 84.32.223.185 -y --no-verify; [[ $(fp) == "$F" ]] && ok "идемпотентно" || bad "повтор изменил состояние"
run env IPM_FAULT=verify "${IPM[@]}" del 84.32.223.186 -y; rc_fail "сбой проверки при del"
[[ $(fp) == "$F" ]] && ok "откат (ifupdown)" || bad "после отката состояние отличается"
: >"$ST/managed.tsv"; ipm del 84.32.223.186 -y; rc_is 0 "del при пустом state"
check "остальные адреса в файле" in_file "$IU" "84.32.223.187/32"
check_not "удалённый ушёл из файла" in_file "$IU" "84.32.223.186/32"
ipm subnet add 203.0.113.0/29 --gw 203.0.113.1 --routing -y; rc_is 0 "policy routing (ifupdown)"
check "hook правила с to" in_file "$IU" "up ip rule add from 203.0.113.0/29 to 10.0.0.0/8 lookup 254"
check "runtime-правило есть" bash -c "ip rule show | grep -q 'from 203.0.113.0/29 lookup 100'"

# ---------------------------------------------------------------------------------------------
case_ "17 backend systemd-networkd (networkctl/systemctl — заглушки)"
env_up; rm -f /etc/netplan/*.yaml
mkdir -p /etc/systemd/network /tmp/shim
printf '[Match]\nName=bond0\n\n[Network]\nAddress=185.191.117.99/26\nAddress=5.199.160.10/32\nGateway=185.191.117.65\n' >/etc/systemd/network/10-bond0.network
printf '#!/bin/bash\n[[ $1 == status ]] && echo "   Network File: /etc/systemd/network/10-bond0.network"\nexit 0\n' >/tmp/shim/networkctl
printf '#!/bin/bash\nexit 0\n' >/tmp/shim/systemctl; chmod +x /tmp/shim/*
ND=/etc/systemd/network/10-bond0.network.d/90-ip-manager.conf
nd(){ run env PATH="/tmp/shim:$PATH" "${IPM[@]}" "$@"; }
nd list; rc_is 0 "list (networkd)"; out_has 'networkd' "backend networkd"
nd add 84.32.223.184/29 --gw 84.32.223.185 -y --no-verify; rc_is 0 "add подсети (networkd)"
check "drop-in содержит адрес" in_file "$ND" "Address=84.32.223.186/32"
check "drop-in читается всеми (0644)" bash -c "[[ \$(stat -c %a $ND) == 644 ]]"
check "каталог drop-in проходим (0755)" bash -c "[[ \$(stat -c %a $(dirname $ND)) == 755 ]]"
nd add 5.199.160.10 -y; out_has 'конфигурации провайдера' "адрес из .network провайдера не перенимается"
F=$(fp)
run env PATH="/tmp/shim:$PATH" IPM_FAULT=runtime-add "${IPM[@]}" add 84.32.108.114 -y --no-verify; rc_fail "сбой add"
[[ $(fp) == "$F" ]] && ok "откат (networkd)" || bad "после отката состояние отличается"
printf 'DNS=1.1.1.1\n' >>"$ND"; F=$(fp)
nd add 84.32.108.114 -y --no-verify; rc_fail "drop-in с посторонней настройкой: отказ"
[[ $(fp) == "$F" ]] && ok "отказ ничего не изменил" || bad "состояние изменилось"

# ---------------------------------------------------------------------------------------------
case_ "18 backend NetworkManager (nmcli — заглушка)"
env_up; rm -f /etc/netplan/*.yaml; mkdir -p /tmp/shim
printf '185.191.117.99/26\n' >/tmp/nm.addresses
cat >/tmp/shim/nmcli <<'S'
#!/bin/bash
F=/tmp/nm.addresses; a="$*"
case $a in
  *GENERAL.STATE*) echo "GENERAL.STATE:100 (connected)";;
  *GENERAL.CON-UUID*) echo "GENERAL.CON-UUID:11111111-2222-3333-4444-555555555555";;
  *"UUID,NAME,FILENAME connection show"*) echo "11111111-2222-3333-4444-555555555555:Wired:/etc/NetworkManager/system-connections/wired.nmconnection";;
  *"-g ipv4.addresses connection show"*) paste -sd, "$F" | sed 's/,/, /g';;
  *"connection modify uuid"*)
    op=${@: -2:1}; val=${@: -1}
    case $op in
      +ipv4.addresses) [[ -n $NMCLI_FAIL ]] && { echo "Error: simulated" >&2; exit 1; }; echo "$val" >>"$F";;
      -ipv4.addresses) grep -Fvx "$val" "$F" >"$F.x"; mv "$F.x" "$F";;
      ipv4.addresses) printf '%s\n' "$val" | tr ',' '\n' | grep . >"$F";;
    esac;;
  *"connection verify"*) :;;
  *) exit 1;;
esac
S
chmod +x /tmp/shim/nmcli
nm(){ run env PATH="/tmp/shim:$PATH" "${IPM[@]}" "$@"; }
nm list; rc_is 0 "list (NetworkManager)"; out_has 'NetworkManager' "backend NetworkManager"
nm add 84.32.223.184/29 --gw 84.32.223.185 -y --no-verify; rc_is 0 "add подсети (NM)"
check "профиль получил адрес" grep -Fxq 84.32.223.186/32 /tmp/nm.addresses
check "основной адрес профиля цел" grep -Fxq 185.191.117.99/26 /tmp/nm.addresses
check "runtime .186/32" has_addr bond0 84.32.223.186/32
F=$(fp)
run env PATH="/tmp/shim:$PATH" NMCLI_FAIL=1 "${IPM[@]}" add 84.32.108.114 -y --no-verify; rc_fail "ошибка nmcli не проглатывается (M5)"
[[ $(fp) == "$F" ]] && ok "откат: профиль, state и runtime как были" || bad "после ошибки nmcli состояние отличается"
nm del 84.32.223.186 -y; rc_is 0 "del (NM)"
check_not "адрес убран из профиля" grep -Fxq 84.32.223.186/32 /tmp/nm.addresses
check "основной адрес профиля цел" grep -Fxq 185.191.117.99/26 /tmp/nm.addresses
nm subnet add 203.0.113.0/29 --gw 203.0.113.1 --routing -y; rc_fail "policy routing на NM — явный отказ"

# ---------------------------------------------------------------------------------------------
case_ "19 H1: glob-match в netplan подходит к нескольким картам"
env_up; ip link del bond0.1953; ip link del bond0
ip link set enp1s0f0 up; ip addr add 185.191.117.99/26 dev enp1s0f0; ip route add default via 185.191.117.65 dev enp1s0f0
printf 'network:\n  version: 2\n  ethernets:\n    all-en:\n      match:\n        name: "enp*"\n      addresses: [185.191.117.99/26]\n' >/etc/netplan/50-cloud-init.yaml
F=$(fp)
ipm add 84.32.223.186 -y; rc_fail "glob-match на две карты: отказ"; out_has 'нескольким интерфейсам' "…причина названа"
[[ $(fp) == "$F" ]] && ok "ничего не изменено" || bad "состояние изменилось"

# ---------------------------------------------------------------------------------------------
case_ "19b import из одноцелевого YAML провайдера"
env_up
printf 'network:\n  version: 2\n  bonds:\n    bond0:\n      addresses:\n        - 5.199.160.77/32\n' >/etc/netplan/60-floating.yaml; chmod 600 /etc/netplan/60-floating.yaml
ip addr add 5.199.160.77/32 dev bond0
run script -qec "bash $SRC/ip-manager.sh import" /dev/null <<<$'3\ny\n'
out_has 'Импорт завершён' "import выполнен"
check_not "исходный YAML убран" test -e /etc/netplan/60-floating.yaml
check "адрес теперь в overlay" in_file "$OV" "5.199.160.77/32"
check "runtime не тронут" has_addr bond0 5.199.160.77/32
check "копия исходного YAML сохранена" bash -c "ls $ST/backups/import-*/60-floating.yaml"
check "в /run адрес остался" grep -q 'Address=5.199.160.77/32' /run/systemd/network/10-netplan-bond0.network
ipm check; out_has 'расхождений нет' "после import всё согласовано"

# ---------------------------------------------------------------------------------------------
case_ "20 меню и справка"
env_up
run "${IPM[@]}" </dev/null; rc_is 2 "без аргументов и без терминала — справка, не меню"
ipm help; out_has '--dry-run' "help описывает --dry-run"
ipm version; out_has '^IP Manager v1\.4\.' "version"
run script -qec "bash $SRC/ip-manager.sh" /dev/null <<<$'7\n84.32.223.184/29\n\n\n\n0\n'
out_has 'Что сделать' "меню открывается в терминале"
out_has 'План \(--dry-run' "пункт «Предпросмотр» показывает план"
out_has '84\.32\.223\.186/32' "…через тот же планировщик"
check_not "предпросмотр из меню ничего не изменил" has_addr bond0 84.32.223.186/32
run script -qec "bash $SRC/ip-manager.sh" /dev/null <<<$'2\n84.32.223.184/29\n\n\ny\n\n0\n'
check "добавление подсети через меню" has_addr bond0 84.32.223.190/32
check_not "шлюз по умолчанию из меню не назначен" bash -c "ip -o -4 addr show | grep -q '84.32.223.185/'"
run script -qec "NO_COLOR=1 bash $SRC/ip-manager.sh list" /dev/null </dev/null
out_hasnt '✅|🌐|📋' "NO_COLOR: без emoji"
run script -qec "TERM=xterm bash $SRC/ip-manager.sh list" /dev/null </dev/null
out_has '🌐|📋' "терминал: с emoji"

# ---------------------------------------------------------------------------------------------
case_ "21 генератор netplan падает вне systemd (assert generator_dir, superb-sunbeam)"
env_up
GEN=/usr/libexec/netplan/generate
if [[ -x $GEN ]]; then
  mv "$GEN" "$GEN.real"
  # Как на сервере: с --root-dir без каталогов генератора — abort; в режиме systemd-генератора — работает
  cat >"$GEN" <<EOS
#!/bin/bash
if [[ \$1 == --root-dir && \$# -le 2 ]]; then echo "ERROR:../src/gen-openvswitch.c:536: assertion failed: (generator_dir != NULL)" >&2; kill -ABRT \$\$; fi
exec -a "\$0" $GEN.real "\$@"
EOS
  chmod 755 "$GEN"
  F=$(fp)
  ipm add 84.32.223.184/29 --gw 84.32.223.185 --dry-run
  rc_is 0 "dry-run проходит: проверка через netplan get и режим systemd-генератора"
  out_has '84\.32\.223\.186/32' "план построен"
  [[ $(fp) == "$F" ]] && ok "ничего не изменено" || bad "dry-run что-то изменил"
  ipm add 84.32.223.184/29 --gw 84.32.223.185 --yes
  rc_is 0 "применение тоже проходит"
  check "адрес добавлен" has_addr bond0 84.32.223.186/32
  # настоящая ошибка конфига по-прежнему отказ, а не повтор
  printf '#!/bin/bash\necho "Error in network definition" >&2\nexit 1\n' >"$GEN"
  ipm add 198.51.100.7 --dry-run --no-arp
  rc_fail "ошибка конфига (rc=1) — отказ"
  out_has 'не проходит netplan generate' "отказ именно из-за проверки netplan"
  out_hasnt 'аварийно завершился' "повтора не было"
  mv "$GEN.real" "$GEN"
else
  ok "генератора $GEN нет в образе — пропуск"
fi

env_down
printf '\n==================================================\n'
printf 'ИТОГО: пройдено %d, провалено %d\n' "$PASS" "$FAIL"
if ((FAIL)); then printf 'Провалены:\n'; printf '  - %s\n' "${FAILED[@]}"; exit 1; fi
