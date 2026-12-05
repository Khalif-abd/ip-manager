#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

VERSION="1.4.1"
REPO="Khalif-abd/ip-manager"
RAW_BASE="https://raw.githubusercontent.com/${REPO}/main"
STATE_DIR=/var/lib/ip-manager
STATE_FILE="$STATE_DIR/managed.tsv"
SUBNETS_FILE="$STATE_DIR/subnets.tsv"
BLOCKED_FILE="$STATE_DIR/blocked.tsv"
BACKUP_DIR="$STATE_DIR/backups"
JOURNAL_DIR="$STATE_DIR/journal"
LOG_FILE=/var/log/ip-manager.log
NETPLAN_FILE=/etc/netplan/90-ip-manager.yaml
IFUPDOWN_FILE=/etc/network/interfaces.d/ip-manager
NETWORKD_DROPIN_NAME=90-ip-manager.conf
SYSCTL_FILE=/etc/sysctl.d/90-ip-manager.conf
CURL_TEST_URL="https://api.ipify.org"
LOCK_FILE=/run/ip-manager.lock
BACKUP_KEEP=40

NETPLAN_WHY="" NP_BASE=""
BACKEND="" IFACE="" DEF_IFACE="" PRIMARY_CIDR="" PRIMARY_IP="" GATEWAY="" OS_NAME="" OS_VERSION=""
NETPLAN_TYPE="" NETPLAN_ID="" NM_UUID="" NETWORKD_FILE="" NETWORKD_DROPIN=""
ASSUME_YES=0 WORK="" LOCKED=0 IN_SUB=0 TX_ACTIVE=0 INTERACTIVE=0
STATE_VIEW="" SYNC_NOTES=()

# ---------------------------------------------------------------------------
# Output: emoji on a TTY, plain markers otherwise (NO_COLOR / IPM_PLAIN=1 / TERM=dumb / pipe).
# ---------------------------------------------------------------------------
ui_init(){
  if [[ -t 1 && -z ${NO_COLOR:-} && ${IPM_PLAIN:-0} != 1 && ${TERM:-dumb} != dumb ]]; then
    I_OK="✅" I_WARN="⚠️ " I_ERR="❌" I_FIND="🔎" I_NET="🌐" I_ADD="➕" I_DEL="➖" I_SYNC="🔁" I_PIN="📌" I_SKIP="⏭️ "
    I_FILE="📝" I_ROUTE="🧭" I_SHIELD="🛡️ " I_DICE="🎲" I_BLOCK="🚫" I_LIST="📋" I_TOOL="🔧" I_EYE="👀" I_DIAG="🩺" I_IN="📥" I_UP="⬆️ " I_TRASH="🗑️ " I_EXIT="🚪"
    C_B=$'\e[1m' C_R=$'\e[0m'
  else
    I_OK="[ok]" I_WARN="[!]" I_ERR="[x]" I_FIND="[i]" I_NET="[net]" I_ADD="+" I_DEL="-" I_SYNC="[~]" I_PIN="[=]" I_SKIP="[skip]"
    I_FILE="[file]" I_ROUTE="[route]" I_SHIELD="[safe]" I_DICE="*" I_BLOCK="[x]" I_LIST="*" I_TOOL="*" I_EYE="[i]" I_DIAG="*" I_IN="*" I_UP="*" I_TRASH="*" I_EXIT="*"
    C_B="" C_R=""
  fi
}
ui_init

say(){ printf '%s\n' "$*" 2>/dev/null || true; }
hdr(){ say "${C_B}$*${C_R}"; }
die(){ printf '%s Ошибка: %s\n' "$I_ERR" "$*" >&2 || true; exit 1; }
warn(){ printf '%s Внимание: %s\n' "$I_WARN" "$*" >&2 || true; }
log_event(){ printf '%(%F %T)T %s\n' -1 "$*" >>"$LOG_FILE" 2>/dev/null || true; }
need(){ command -v "$1" >/dev/null 2>&1 || die "Не найдена зависимость: $1"; }
backup_file(){
  local f=$1 b; [[ -e $f ]] || return 0; b=$(basename "$f")
  mkdir -p "$BACKUP_DIR/files" && cp -a -- "$f" "$BACKUP_DIR/files/$b.$(date +%Y%m%d%H%M%S)" || return 1
  # Keep the newest $BACKUP_KEEP copies of each file (names are fixed-width timestamps: lexical order = time order).
  local -a old=(); mapfile -t old < <(compgen -G "$BACKUP_DIR/files/$b.*" | sort | head -n -"$BACKUP_KEEP")
  ((${#old[@]})) && rm -f -- "${old[@]}"
  return 0
}
# Every step is checked explicitly: callers run this inside `if`/`||`, where set -e is OFF. Without the checks a
# full disk produced an EMPTY file that was moved over the real config and reported as success; the IPs then
# vanished at the next networkd restart. On failure $dst is never touched.
atomic_install(){
  local src=$1 dst=$2 mode=${3:-600} dir tmp
  dir=$(dirname -- "$dst")
  # New directories must be traversable by systemd-network (networkd drop-in dir); umask 077 gave 0700.
  if [[ ! -d $dir ]]; then (umask 022; mkdir -p -- "$dir") || { warn "Не удалось создать каталог $dir"; return 1; }; fi
  tmp=$(mktemp -- "$dir/.ip-manager.XXXXXX") || { warn "Не удалось создать временный файл в $dir (диск заполнен или только для чтения?)"; return 1; }
  if cat -- "$src" >"$tmp" && cmp -s -- "$src" "$tmp" && chmod "$mode" -- "$tmp" && chown root:root -- "$tmp" \
     && sync -- "$tmp" && mv -fT -- "$tmp" "$dst" && cmp -s -- "$src" "$dst"; then
    return 0
  fi
  rm -f -- "$tmp" 2>/dev/null || true
  warn "Не удалось записать $dst (диск заполнен или файловая система только для чтения?)"
  return 1
}
# systemd-networkd reads its configs as the unprivileged user systemd-network. Netplan writes them
# as 0640 root:systemd-network, but under our umask 077 they came out 0600: invisible to networkd.
# Nothing breaks until networkd restarts (e.g. a package upgrade) — then every additional IP disappears.
# LIVE generate: only from a committed change (never from read-only commands).
netplan_gen(){ (umask 022; netplan generate); }
networkd_config_paths(){
  case $BACKEND in
    # Only .network/.netdev are read by networkd; .link files are read by udev as root and stay root:root.
    netplan) compgen -G '/run/systemd/network/*netplan*.network' || true; compgen -G '/run/systemd/network/*netplan*.netdev' || true;;
    networkd) printf '%s\n' "$NETWORKD_FILE"; [[ -e $NETWORKD_DROPIN ]] && printf '%s\n' "$NETWORKD_DROPIN";;
  esac
  return 0
}
# Prints configs systemd-network cannot read; empty output = OK (or the check is impossible).
networkd_unreadable(){
  [[ $BACKEND == netplan || $BACKEND == networkd ]] || return 0
  id systemd-network >/dev/null 2>&1 && command -v runuser >/dev/null 2>&1 || return 0
  local f; while read -r f; do
    [[ -n $f ]] || continue
    runuser -u systemd-network -- test -r "$f" 2>/dev/null || printf '%s\n' "$f"
  done < <(networkd_config_paths)
}
# Fixes configs left unreadable by older versions; the runtime network is not touched. Mutating commands only.
repair_networkd_perms(){
  local bad f; bad=$(networkd_unreadable); [[ -n $bad ]] || return 0
  warn "systemd-networkd не может прочитать свою конфигурацию — при перезапуске сети дополнительные IP пропадут:"
  while read -r f; do printf '  %s\n' "$f" >&2; done <<<"$bad"
  case $BACKEND in
    netplan) netplan_gen >/dev/null 2>&1 || warn "netplan generate завершился ошибкой — проверьте: sudo netplan generate";;
    networkd) while read -r f; do
        [[ -n $f ]] || continue
        # Versions before 1.3.6 created the drop-in directory as 0700 (umask 077): networkd cannot traverse it.
        [[ $f == "$NETWORKD_DROPIN" ]] && chmod go+rx -- "$(dirname "$NETWORKD_DROPIN")"
        chmod go+r -- "$f"
      done <<<"$bad";;
  esac
  bad=$(networkd_unreadable)
  if [[ -n $bad ]]; then
    case $BACKEND in
      netplan) warn "Права исправить не удалось. Проверьте вручную: ls -l /run/systemd/network/";;
      *) warn "Права исправить не удалось. Проверьте вручную права файлов и их каталогов (ls -ld): ${bad//$'\n'/ }";;
    esac
  else say "$I_OK Права конфигурации systemd-networkd исправлены (runtime-сеть не перезапускалась)."; log_event "REPAIR networkd config permissions"; fi
}

confirm(){
  local a
  if ((ASSUME_YES)); then say "${1:-Продолжить? [y/N]: }y (--yes)"; return 0; fi
  read -r -p "${1:-Продолжить? [y/N]: }" a || true; [[ $a =~ ^[YyДд]$ ]]
}

# ---------------------------------------------------------------------------
# All IPv4 math, planning, rendering and config parsing live in one embedded Python helper
# (stdlib + PyYAML for netplan). It never touches the system: bash passes it snapshots as files.
# ---------------------------------------------------------------------------
PY_HELPER=$(cat <<'PY'
import argparse, ipaddress as A, os, random, re, sys

MAXN = 1024
TYPES = ('ethernets', 'bonds', 'bridges', 'vlans')
# Destinations that must keep using the main table when a subnet has policy routing (docker, VLAN, CGNAT, link-local).
LOCALNETS = ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '100.64.0.0/10', '169.254.0.0/16')

def die(m):
    print('Ошибка: ' + m, file=sys.stderr); sys.exit(1)

def lines(p):
    if not p: return []
    try:
        with open(p, encoding='utf-8') as f: return [l.rstrip('\n') for l in f if l.strip()]
    except FileNotFoundError: return []

def ipset(p):
    s = set()
    for l in lines(p):
        try: s.add(A.IPv4Interface(l.split('\t')[0].strip()).ip)
        except ValueError: pass
    return s

def parse_ip(s, tok):
    try: return A.IPv4Address(s.strip())
    except ValueError: die(f'некорректный IPv4: {tok}')

def read_subnets(p):
    out = []
    for l in lines(p):
        f = l.split('\t')
        if len(f) < 6: continue
        try:
            out.append(dict(iface=f[0], net=A.IPv4Network(f[1]), gw=None if f[2] in ('', '-') else A.IPv4Address(f[2]),
                            table=f[3], prio=f[4], routing=f[5],
                            # rows written before 1.4.0 have no 7th column: they always used the subnet mask
                            pfx=f[6] if len(f) > 6 and f[6] in ('32', 'subnet') else 'subnet'))
        except ValueError: continue
    return out

def read_managed(p):
    out = []
    for l in lines(p):
        f = l.split('\t')
        if len(f) < 2 or not f[0]: continue
        try: out.append((f[0], A.IPv4Interface(f[1])))
        except ValueError: continue
    return out

class Ctx:
    def __init__(self, a):
        self.iface = a.iface; self.force = a.force
        self.all_subs = read_subnets(a.subnets)
        self.subs = [s for s in self.all_subs if s['iface'] == a.iface]
        self.primary = A.IPv4Interface(a.primary) if a.primary else None
        self.defgw = A.IPv4Address(a.gw) if a.gw else None
        self.addrs = read_managed(a.addrs)                      # runtime: (dev, IPv4Interface)
        self.blocked = ipset(a.blocked)
        self.managed = {(d, i.ip): i for d, i in read_managed(a.managed)}
        self.external = ipset(a.external)
        self.routes = []
        for l in lines(a.routes):
            w = l.split()
            if not w: continue
            dest = w[1] if w[0] in ('unreachable', 'blackhole', 'prohibit', 'throw', 'local', 'broadcast', 'unicast', 'nat') and len(w) > 1 else w[0]
            if dest == 'default': continue
            try: net = A.IPv4Network(dest, strict=False)
            except ValueError: continue
            dev = w[w.index('dev') + 1] if 'dev' in w and w.index('dev') + 1 < len(w) else ''
            self.routes.append((net, dev))

    def owner(self, ip):
        return next((s for s in self.subs if ip in s['net']), None)

    def base_problem(self, ip):
        if ip.is_loopback or ip.is_multicast or ip.is_unspecified or ip.is_link_local or ip.is_reserved:
            return 'служебный адрес (loopback/multicast/link-local/reserved)'
        if self.primary and ip == self.primary.ip: return 'основной IP сервера'
        if ip == self.defgw: return 'основной шлюз сервера (default gateway)'
        for s in self.all_subs:
            if s['gw'] == ip: return f'шлюз подсети {s["net"]} — серверу не назначается'
        if ip in self.blocked: return 'помечен как заблокированный (снять: ip-manager unblock IP)'
        for dev, i in self.addrs:
            n = i.network
            if n.prefixlen <= 30 and ip in (n.network_address, n.broadcast_address):
                return f'адрес сети/broadcast подсети {n} (интерфейс {dev})'
        return None

    def host_problem(self, ip):
        for dev, i in self.addrs:
            if dev != self.iface and i.network.prefixlen < 32 and ip in i.network:
                return f'входит в сеть {i.network} интерфейса {dev}'
        for net, dev in self.routes:
            if dev and dev != self.iface and net.prefixlen > 0 and ip in net:
                return f'входит в маршрут {net} через {dev}'
        return None

    def overlap_problem(self, net):
        """A connected route `net dev iface` would appear: it must not shadow anything that already works."""
        if self.primary and self.primary.network.prefixlen < 32 and net.overlaps(self.primary.network):
            return f'пересекается с подсетью основного IP {self.primary.network}'
        for dev, i in self.addrs:
            if dev != self.iface and i.network.prefixlen < 32 and net.overlaps(i.network):
                return f'пересекается с сетью {i.network} интерфейса {dev}'
        for rnet, dev in self.routes:
            if rnet.prefixlen == 0 or (rnet == net and dev == self.iface): continue
            if rnet.prefixlen == 32 and dev == self.iface: continue
            if net.overlaps(rnet): return f'пересекается с существующим маршрутом {rnet}' + (f' dev {dev}' if dev else '')
        return None

    def route_exists(self, net):
        return any(r == net and d == self.iface for r, d in self.routes)

def net_problem(ip, n):
    if n.prefixlen <= 30 and ip == n.network_address: return f'адрес сети {n}'
    if n.prefixlen <= 30 and ip == n.broadcast_address: return f'broadcast-адрес подсети {n}'
    return None

def edge_problem(ip):
    last = int(ip) & 0xFF
    if last == 0: return 'оканчивается на .0 — вероятно адрес сети (подсеть не зарегистрирована; разрешить: --force)'
    if last == 255: return 'оканчивается на .255 — вероятно broadcast (подсеть не зарегистрирована; разрешить: --force)'
    return None

def expand(tok):
    """-> [(ip, prefix|None, soft)]; soft=True: problems are skipped with a reason instead of aborting"""
    tok = tok.strip()
    if '-' in tok:
        if '/' in tok: die(f'{tok}: у диапазона маска не указывается — она берётся из зарегистрированной подсети')
        a, b = tok.split('-', 1); start = parse_ip(a, tok)
        if b.isdigit():
            if int(b) > 255: die(f'{tok}: последний октет больше 255')
            end = A.IPv4Address((int(start) & 0xFFFFFF00) | int(b))
        else:
            end = parse_ip(b, tok)
        if end < start: die(f'{tok}: конец диапазона меньше начала')
        n = int(end) - int(start) + 1
        if n > MAXN: die(f'{tok}: слишком большой диапазон ({n} адресов, максимум {MAXN})')
        return [(A.IPv4Address(int(start) + i), None, True) for i in range(n)]
    if '/' in tok:
        try: i = A.IPv4Interface(tok)
        except ValueError: die(f'некорректный IPv4/CIDR: {tok}')
        return [(i.ip, i.network.prefixlen, False)]
    return [(parse_ip(tok, tok), None, False)]

def parse_net(s):
    try: i = A.IPv4Interface(s)
    except ValueError: die(f'некорректная подсеть: {s}')
    if '/' not in s: die(f'{s}: укажите подсеть с маской, например 84.32.223.184/29')
    if i.ip != i.network.network_address: die(f'{s}: укажите адрес сети — {i.network}')
    return i.network

def norm_prefix(v):
    if v in (None, ''): return None
    v = v.lstrip('/').lower()
    if v in ('32', 'host'): return '32'
    if v in ('subnet', 'net', 'real'): return 'subnet'
    die('--prefix: допустимо 32 (по умолчанию) или subnet (настоящая маска подсети)')

def check_new_subnet(c, n, pfx):
    lo = 8 if c.force else 24
    hi = 31 if c.force else 30
    if not lo <= n.prefixlen <= hi:
        die(f'{n}: принимаются подсети от /24 до /30' + (' (с --force: /8–/31)' if c.force else
            ' — слишком широкая или слишком узкая маска почти всегда означает опечатку. Если это действительно нужно: --force'))
    for s in c.all_subs:
        if n.overlaps(s['net']):
            die(f'{n} пересекается с уже зарегистрированной подсетью {s["net"]}' + (f' (интерфейс {s["iface"]})' if s['iface'] != c.iface else ''))
    if c.primary and c.primary.ip in n:
        die(f'основной IP {c.primary.ip} входит в {n} — эту подсеть настраивает конфигурация провайдера, управлять ею здесь нельзя')
    if pfx == 'subnet':
        p = c.overlap_problem(n)
        if p: die(f'{n}: с маской /{n.prefixlen} появится маршрут {n} dev {c.iface}, а он {p}. Отказ. Используйте маску /32 (без --prefix subnet)')
    else:
        for dev, i in c.addrs:
            if dev != c.iface and i.network.prefixlen < 32 and n.overlaps(i.network):
                die(f'{n} пересекается с сетью {i.network} интерфейса {dev}. Отказ')

def resolve_gw(c, n, a):
    """-> (gw|None, source) for a subnet that is not registered yet"""
    first = n.network_address + 1 if n.prefixlen <= 30 else None
    if a.subnet_gw:
        gw = parse_ip(a.subnet_gw, a.subnet_gw)
        if gw not in n: die(f'шлюз {gw} не входит в подсеть {n}')
        if n.prefixlen <= 30 and gw in (n.network_address, n.broadcast_address): die(f'{gw} — адрес сети/broadcast, шлюзом быть не может')
        if any(i.ip == gw for _, i in c.addrs): die(f'{gw} (шлюз!) назначен на этом сервере — это ломает подсеть. Сначала снимите его с интерфейса')
        return gw, 'explicit'
    if a.no_gw: return None, 'none'
    if first is None: return None, 'none'
    if not a.tty:
        die(f'{n}: укажите шлюз подсети явно: --gw {first} (обычно первый адрес) или --no-gw, если шлюза в подсети нет. '
            f'Без терминала и с --yes шлюз не угадывается')
    if any(i.ip == first for _, i in c.addrs):
        die(f'{first} — первый адрес {n}, обычно это шлюз провайдера — уже назначен на этом сервере. Укажите шлюз явно (--gw IP) или --no-gw')
    return first, 'default'

def cmd_plan_add(a):
    c = Ctx(a); opt_pfx = norm_prefix(a.prefix)
    adds = []; adopts = []; noops = []; skips = []; warns = []; seen = set()
    nets = {}; new_subnet = [None]; routes = []

    def note_net(s, src, new):
        if s['net'] not in nets: nets[s['net']] = (s, src, new)

    def owner(ip):
        s = c.owner(ip)
        if s: note_net(s, 'registered', 0); return s
        p = new_subnet[0]
        if p and ip in p['net']: return p
        o = next((s for s in c.all_subs if ip in s['net']), None)
        if o: die(f'{ip}: входит в подсеть {o["net"]}, зарегистрированную на интерфейсе {o["iface"]} (укажите --dev {o["iface"]})')
        return None

    def skip_or_die(ip, why, soft):
        if soft: skips.append((ip, why)); seen.add(ip)
        else: die(f'{ip}: {why}')

    def process(ip, pre, soft):
        if ip in seen: return
        own = owner(ip)
        p = c.base_problem(ip)
        if not p:
            if own: p = net_problem(ip, own['net'])
            elif pre is not None and pre < 32:
                n = A.IPv4Interface(f'{ip}/{pre}').network
                p = net_problem(ip, n)
                if not p and not c.force and n.prefixlen <= 30 and ip == n.network_address + 1:
                    p = (f'первый адрес подсети {n} — обычно это шлюз провайдера, а подсеть не зарегистрирована. '
                         f'Зарегистрируйте её: ip-manager add {n} --gw IP (или --no-gw); обойти: --force')
            elif not c.force: p = edge_problem(ip)
        if p: return skip_or_die(ip, p, soft)
        here = [i for d, i in c.addrs if i.ip == ip and d == c.iface]
        other = [d for d, i in c.addrs if i.ip == ip and d != c.iface]
        if here:
            seen.add(ip)
            if (c.iface, ip) in c.managed: noops.append(here[0]); return
            if ip in c.external: return skip_or_die(ip, 'уже задан в конфигурации провайдера (внешний адрес, не трогаем)', True)
            adopts.append(here[0]); return
        if other: return skip_or_die(ip, f'уже назначен на интерфейсе {other[0]}', soft)
        o = next((d for (d, x) in c.managed if x == ip and d != c.iface), None)
        if o: return skip_or_die(ip, f'числится в state за интерфейсом {o}', soft)
        p = c.host_problem(ip)
        if p: return skip_or_die(ip, p, soft)
        if (c.iface, ip) in c.managed:          # in state/overlay but missing in runtime: bring it back as recorded
            seen.add(ip); adds.append(c.managed[(c.iface, ip)]); return
        if own:
            sp = own['net'].prefixlen
            if pre is not None and pre not in (32, sp):
                die(f'{ip}/{pre}: адрес входит в подсеть {own["net"]} — маска может быть /32 или /{sp} (или укажите IP без маски)')
            plen = pre if pre is not None else (32 if (opt_pfx or own['pfx']) == '32' else sp)
            if plen < 32:
                q = c.overlap_problem(own['net'])
                if q: die(f'{ip}/{plen}: маршрут {own["net"]} dev {c.iface} {q}. Отказ. Используйте /32')
        else:
            plen = 32 if pre is None else pre
            if not (24 <= plen <= 32) and not c.force:
                die(f'{ip}/{plen}: маска принимается только от /24 до /32 — с /{plen} появится маршрут на '
                    f'{A.IPv4Interface(f"{ip}/{plen}").network} через {c.iface}, это может оборвать связь с сервером. Если это действительно нужно: --force')
            if plen < 32:
                n = A.IPv4Interface(f'{ip}/{plen}').network
                q = c.overlap_problem(n)
                if q: die(f'{ip}/{plen}: появится маршрут {n} dev {c.iface}, а он {q}. Отказ. Используйте /32')
                w = f'подсеть {n} не зарегистрирована: её шлюз неизвестен и не защищён от назначения. Надёжнее: ip-manager add {n} --gw <шлюз>'
                if w not in warns: warns.append(w)
        seen.add(ip); adds.append(A.IPv4Interface(f'{ip}/{plen}'))

    for tok in a.tokens:
        tok = tok.strip()
        if '/' in tok and '-' not in tok:
            try: i = A.IPv4Interface(tok)
            except ValueError: die(f'некорректный IPv4/CIDR: {tok}')
            n = i.network
            if n.prefixlen <= 30 and i.ip == n.network_address:
                reg = next((s for s in c.subs if s['net'] == n), None)
                if reg:
                    if a.subnet_gw and str(reg['gw'] or '-') != a.subnet_gw:
                        die(f'{n} уже зарегистрирована со шлюзом {reg["gw"] or "—"}; изменить: ip-manager subnet del {n}, затем add заново')
                    if a.no_gw and reg['gw']:
                        die(f'{n} уже зарегистрирована со шлюзом {reg["gw"]}; --no-gw противоречит этому')
                    sub = reg; note_net(reg, 'registered', 0)
                else:
                    if new_subnet[0]: die('за одну команду можно добавить только одну новую подсеть')
                    pfx = opt_pfx or '32'
                    check_new_subnet(c, n, pfx)
                    gw, src = resolve_gw(c, n, a)
                    sub = dict(iface=c.iface, net=n, gw=gw, table='-', prio='-', routing='0', pfx=pfx)
                    new_subnet[0] = sub; nets[n] = (sub, src, 1)
                skips.append((n.network_address, f'адрес сети {n}'))
                for h in n.hosts():
                    if h == sub['gw']:
                        skips.append((h, 'шлюз подсети — серверу не назначается')); seen.add(h); continue
                    process(h, None, True)
                skips.append((n.broadcast_address, f'broadcast-адрес подсети {n}'))
                continue
        for ip, pre, soft in expand(tok): process(ip, pre, soft)

    if a.random is not None:
        if a.random < 1: die('--random: количество должно быть больше нуля')
        if a.frm:
            n = parse_net(a.frm)
            own = next((s for s in c.subs if s['net'] == n), None)
            if own is None and new_subnet[0] and new_subnet[0]['net'] == n: own = new_subnet[0]
            if own is None:
                die(f'{n} не зарегистрирована на {c.iface}: случайный выбор разрешён только из зарегистрированных подсетей '
                    f'(иначе можно занять чужие адреса). Сначала: ip-manager subnet add {n} --gw <шлюз>')
        elif len(c.subs) == 1: own = c.subs[0]
        elif not c.subs: die('нет зарегистрированных подсетей. Сначала: ip-manager subnet add SUBNET --gw <шлюз>')
        else: die('зарегистрировано несколько подсетей — укажите, из какой брать: --from ' + ', '.join(str(s['net']) for s in c.subs))
        n = own['net']; note_net(own, 'registered', 0)
        if n.num_addresses > 65536: die(f'{n}: слишком большая подсеть для случайного выбора')
        plen = 32 if (opt_pfx or own['pfx']) == '32' else n.prefixlen
        if plen < 32:
            q = c.overlap_problem(n)
            if q: die(f'маршрут {n} dev {c.iface} {q}. Отказ. Используйте --prefix 32')
        taken = {i.ip for _, i in c.addrs} | {x for (_, x) in c.managed}
        cands = [h for h in n.hosts() if h != own['gw'] and h not in seen and h not in taken
                 and not c.base_problem(h) and not net_problem(h, n) and not c.host_problem(h)]
        if len(cands) < a.random:
            die(f'в {n} свободно только {len(cands)} адрес(ов) (без адреса сети, broadcast, шлюза, занятых и заблокированных)')
        for h in sorted(random.SystemRandom().sample(cands, a.random)):
            seen.add(h); adds.append(A.IPv4Interface(f'{h}/{plen}'))

    if len(adds) + len(adopts) > MAXN: die(f'слишком много адресов за одну операцию ({len(adds) + len(adopts)}, максимум {MAXN})')
    for i in adds:
        if i.network.prefixlen < 32 and not c.route_exists(i.network) and i.network not in routes: routes.append(i.network)
    for n, (s, src, new) in nets.items():
        print(f'NET\t{n}\t{s["gw"] or "-"}\t{src}\t{s["pfx"]}\t{new}')
    if new_subnet[0]:
        s = new_subnet[0]; print(f'SUBNET\t{s["iface"]}\t{s["net"]}\t{s["gw"] or "-"}\t-\t-\t0\t{s["pfx"]}')
    for i in adds: print(f'ADD\t{i}')
    for i in adopts: print(f'ADOPT\t{i}')
    for i in noops: print(f'NOOP\t{i}')
    for ip, why in skips: print(f'SKIP\t{ip}\t{why}')
    for n in routes: print(f'ROUTE\t{n} dev {c.iface} (connected)')
    for w in warns: print(f'WARN\t{w}')

def cmd_plan_del(a):
    c = Ctx(a); out = []; seen = set()
    mine = {ip: i for (d, ip), i in c.managed.items() if d == c.iface}
    existing = {i.ip for _, i in c.addrs}
    for tok in a.tokens:
        tok = tok.strip()
        if '/' in tok and '-' not in tok:
            try: i = A.IPv4Interface(tok)
            except ValueError: die(f'некорректный IPv4/CIDR: {tok}')
            if i.network.prefixlen <= 30 and i.ip == i.network.network_address:
                hit = sorted((m for ip, m in mine.items() if ip in i.network), key=lambda x: int(x.ip))
                if not hit: die(f'в {i.network} нет адресов под управлением IP Manager на {c.iface}')
                for m in hit:
                    if m.ip not in seen: seen.add(m.ip); out.append(m)
                continue
            items = [(i.ip, None, False)]
        else:
            items = expand(tok)
        for ip, _, rng in items:
            if ip in seen: continue
            if c.primary and ip == c.primary.ip: die(f'{ip}: это основной IP сервера — удалять его нельзя')
            if ip in mine: seen.add(ip); out.append(mine[ip]); continue
            if rng: continue
            die(f'{ip}: ' + ('не управляется IP Manager (системный/внешний адрес) — удалять его здесь нельзя' if ip in existing else 'не назначен на сервере'))
    if not out: die('в указанных диапазонах нет адресов под управлением IP Manager')
    gone = {i.ip for i in out}
    for i in out: print(f'DEL\t{i}')
    done = set()
    for i in out:
        n = i.network
        if n.prefixlen == 32 or n in done: continue
        done.add(n)
        if not any(d == c.iface and x.network == n and x.ip not in gone for d, x in c.addrs):
            print(f'ROUTEDEL\t{n} dev {c.iface} (connected)')

def cmd_subnet_check(a):
    c = Ctx(a); n = parse_net(a.cidr); pfx = norm_prefix(a.prefix) or '32'
    check_new_subnet(c, n, pfx)
    gw, src = resolve_gw(c, n, a)
    for (d, ip), m in sorted(c.managed.items(), key=lambda kv: int(kv[0][1])):
        if d == c.iface and ip in n and gw and ip == gw:
            die(f'{ip} (шлюз!) числится под управлением IP Manager — сначала удалите его: ip-manager del {ip}')
    print(f'OK\t{n}\t{gw or "-"}\t{src}\t{pfx}')

def cmd_subnet_info(a):
    c = Ctx(a); n = parse_net(a.cidr)
    reg = next((s for s in c.subs if s['net'] == n), None)
    if reg: print(f'REG\t{n}\t{reg["gw"] or "-"}')
    else: print(f'NEW\t{n}\t{n.network_address + 1 if n.prefixlen <= 30 else "-"}')

def cmd_count_in(a):
    c = Ctx(a); n = parse_net(a.cidr)
    print(sum(1 for (d, ip) in c.managed if d == c.iface and ip in n))

def cmd_expand(a):
    for tok in a.tokens:
        if '/' in tok and '-' not in tok:
            try: i = A.IPv4Interface(tok)
            except ValueError: die(f'некорректный IPv4: {tok}')
            n = i.network
            if n.prefixlen <= 30 and i.ip == n.network_address:
                if n.num_addresses > MAXN + 2: die(f'{tok}: слишком большая подсеть (максимум {MAXN} адресов)')
                for h in n.hosts(): print(h)
            else: print(i.ip)
        else:
            for ip, _, _ in expand(tok): print(ip)

def cmd_stats(a):
    c = Ctx(a)
    mine = {ip for (d, ip) in c.managed if d == c.iface}
    existing = {i.ip for _, i in c.addrs}
    for s in c.subs:
        n = s['net']; usable = [h for h in n.hosts() if h != s['gw']]
        act = sum(1 for h in usable if h in mine)
        ext = sum(1 for h in usable if h in existing and h not in mine)
        blk = sum(1 for h in usable if h in c.blocked and h not in existing)
        free = len(usable) - act - ext - blk
        rt = {'1': f'policy routing: table {s["table"]} (старый режим)', '2': f'policy routing: table {s["table"]}'}.get(s['routing'], 'без policy routing')
        mask = '/32' if s['pfx'] == '32' else f'/{n.prefixlen}'
        print(f'  {n}  шлюз {s["gw"] or "—"}  маска адресов {mask}  ({rt})')
        line = f'    активно: {act}  заблокировано: {blk}  свободно: {free}  из {len(usable)} рабочих'
        if ext: line += f'  (+{ext} назначено вне IP Manager)'
        print(line)

# ---- netplan identity -------------------------------------------------------------------------
def cmd_np_ident(a):
    """Base model (WITHOUT our overlay) -> ID iface type id / AMBIG iface reason / EXT iface cidr"""
    import fnmatch
    try: import yaml
    except Exception: die('не установлен PyYAML: sudo apt install python3-yaml')
    with open(a.model, encoding='utf-8') as f: data = yaml.safe_load(f) or {}
    n = (data.get('network') or {}) if isinstance(data, dict) else {}
    def sysfs(path):
        try:
            with open(path) as f: return f.read().strip().lower()
        except OSError: return ''
    info = {}
    try: names = sorted(os.listdir('/sys/class/net'))
    except OSError: names = []
    for i in names:
        if not os.path.isdir(f'/sys/class/net/{i}'): continue
        try: drv = os.path.basename(os.readlink(f'/sys/class/net/{i}/device/driver'))
        except OSError: drv = ''
        # A bond/bridge/vlan inherits the MAC of its first slave, so the slave NIC's match: macaddress
        # "matched" bond0 too. match:/set-name: never select these virtual devices.
        virtual = (os.path.isdir(f'/sys/class/net/{i}/bonding') or os.path.isdir(f'/sys/class/net/{i}/bridge')
                   or os.path.exists(f'/proc/net/vlan/{i}'))
        info[i] = (sysfs(f'/sys/class/net/{i}/address'), drv, virtual)
    def matches(i, m):
        mac, drv, virtual = info[i]
        if virtual or not isinstance(m, dict) or not m: return False
        for k, v in m.items():
            if k == 'name':
                if not fnmatch.fnmatchcase(i, str(v)): return False
            elif k == 'macaddress':
                if not mac or str(v).lower() != mac: return False
            elif k == 'driver':
                pats = v if isinstance(v, list) else [v]
                if not drv or not any(fnmatch.fnmatchcase(drv, str(x)) for x in pats): return False
            else: return False  # unknown match key -> fail-safe
        return True
    defs = []
    for typ in TYPES:
        for ident, cfg in (n.get(typ) or {}).items():
            defs.append((typ, str(ident), cfg if isinstance(cfg, dict) else {}))
    hits = {i: [] for i in info}; per_def = {}
    for i in info:
        for typ, ident, cfg in defs:
            ok = False
            if 'match' in cfg: ok = matches(i, cfg.get('match')) or (not info[i][2] and cfg.get('set-name') == i)
            elif ident == i: ok = True
            if ok: hits[i].append((typ, ident, cfg)); per_def.setdefault((typ, ident), []).append(i)
    for i in sorted(info):
        h = hits[i]
        if not h: continue
        if len(h) > 1:
            print(f'AMBIG\t{i}\tинтерфейс {i} описан в netplan несколько раз: ' + ', '.join(f'{t}/{d}' for t, d, _ in h)); continue
        typ, ident, cfg = h[0]
        if len(per_def[(typ, ident)]) > 1:
            # H1: overlay addresses would land on EVERY interface this definition matches
            print(f'AMBIG\t{i}\tопределение netplan {typ}/{ident} (match) подходит сразу к нескольким интерфейсам: '
                  + ', '.join(per_def[(typ, ident)]) + ' — адреса попали бы на все'); continue
        print(f'ID\t{i}\t{typ}\t{ident}')
        for x in cfg.get('addresses') or []:
            x = next(iter(x)) if isinstance(x, dict) and x else x
            print(f'EXT\t{i}\t{x}')

def load_idmap(p):
    m = {}
    for l in lines(p):
        f = l.split('\t')
        if f[0] == 'ID' and len(f) >= 4: m[f[1]] = (f[2], f[3])
    return m

# ---- persistent config: render + parse ---------------------------------------------------------
def state_for_render(a):
    man = {}
    for d, i in read_managed(a.managed): man.setdefault(d, set()).add(i)
    rts = {}
    for s in read_subnets(a.subnets):
        if s['routing'] in ('1', '2') and s['gw']: rts.setdefault(s['iface'], []).append(s)
    return man, rts

def rules_of(s):
    """-> [(from, to|None, table, prio)] ; mode 2 keeps local destinations in the main table"""
    p = int(s['prio']); out = []
    if s['routing'] == '2':
        for l in LOCALNETS: out.append((str(s['net']), l, '254', p))
        out.append((str(s['net']), None, s['table'], p + 1))
    else:
        out.append((str(s['net']), None, s['table'], p))
    return out

def cmd_rules(a):
    for s in read_subnets(a.subnets):
        if s['iface'] == a.iface and str(s['net']) == a.cidr:
            for f, t, tb, p in rules_of(s): print(f'{f}\t{t or "-"}\t{tb}\t{p}')

def cmd_render(a):
    man, rts = state_for_render(a)
    ifaces = sorted(set(man) | set(rts))
    w = sys.stdout.write
    def srt(s): return sorted(s, key=lambda i: (int(i.ip), i.network.prefixlen))
    def gone(d): return (f'в state есть записи для интерфейса {d}, которого {"нет в системе" if not os.path.exists("/sys/class/net/" + d) else "нет в конфигурации " + a.backend}. '
                         f'Отказ: иначе его адреса пропали бы из постоянной конфигурации. Если интерфейс убран намеренно: ip-manager forget {d}')
    if a.backend == 'netplan':
        idmap = load_idmap(a.idmap); groups = {}
        for d in ifaces:
            if d not in idmap: die(gone(d))
            groups.setdefault(idmap[d][0], []).append(d)
        w('network:\n  version: 2\n')
        for typ in TYPES:
            if typ not in groups: continue
            w(f'  {typ}:\n')
            for d in sorted(groups[typ], key=lambda x: idmap[x][1]):
                w(f'    {idmap[d][1]}:\n')
                if man.get(d):
                    w('      addresses:\n')
                    for i in srt(man[d]): w(f'        - {i}\n')
                if rts.get(d):
                    w('      routes:\n')
                    for s in rts[d]: w(f'        - to: 0.0.0.0/0\n          via: {s["gw"]}\n          on-link: true\n          table: {s["table"]}\n')
                    w('      routing-policy:\n')
                    for s in rts[d]:
                        for f, t, tb, p in rules_of(s):
                            w(f'        - from: {f}\n' + (f'          to: {t}\n' if t else '') + f'          table: {tb}\n          priority: {p}\n')
    elif a.backend == 'networkd':
        d = a.iface
        w('[Network]\n')
        for i in srt(man.get(d, ())): w(f'Address={i}\n')
        for s in rts.get(d, ()):
            w(f'\n[Route]\nDestination=0.0.0.0/0\nGateway={s["gw"]}\nGatewayOnLink=yes\nTable={s["table"]}\n')
            for f, t, tb, p in rules_of(s):
                w(f'\n[RoutingPolicyRule]\nFrom={f}\n' + (f'To={t}\n' if t else '') + f'Table={tb}\nPriority={p}\n')
    elif a.backend == 'ifupdown':
        w('# Managed by ip-manager. Do not edit manually.\n')
        for d in ifaces:
            if not os.path.exists('/sys/class/net/' + d): die(gone(d))
            w(f'iface {d} inet manual\n')
            for i in srt(man.get(d, ())):
                w(f'    up ip address add {i} dev {d} || true\n    down ip address del {i} dev {d} || true\n')
            for s in rts.get(d, ()):
                w(f'    up ip route replace default via {s["gw"]} dev {d} onlink table {s["table"]} || true\n')
                for f, t, tb, p in rules_of(s):
                    sel = f'from {f}' + (f' to {t}' if t else '')
                    w(f'    up ip rule add {sel} lookup {tb} priority {p} || true\n    down ip rule del {sel} lookup {tb} priority {p} || true\n')
                w(f'    down ip route flush table {s["table"]} || true\n')
    else: die('render: неизвестный backend')

def items_of(backend, path, idmap_path=None):
    """Semantic content of an overlay file: (kind, iface, *fields). Anything we do not generate -> ('unknown', '?', text)."""
    out = []
    if not path or not os.path.exists(path): return out
    if backend == 'netplan':
        try: import yaml
        except Exception: die('не установлен PyYAML: sudo apt install python3-yaml')
        try:
            with open(path, encoding='utf-8') as f: data = yaml.safe_load(f)
        except Exception as e: return [('unknown', '?', f'файл не разбирается как YAML: {e}')]
        if data is None: return out
        inv = {v: k for k, v in load_idmap(idmap_path).items()}
        if not isinstance(data, dict) or set(data) - {'network'}: return [('unknown', '?', 'посторонние ключи верхнего уровня')]
        net = data.get('network') or {}
        for k, v in net.items():
            if k == 'version': continue
            if k not in TYPES or not isinstance(v, dict): out.append(('unknown', '?', f'network.{k}')); continue
            for ident, cfg in v.items():
                dev = inv.get((k, str(ident)), f'?{k}/{ident}')
                if not isinstance(cfg, dict): out.append(('unknown', dev, f'{k}.{ident}')); continue
                for ck, cv in cfg.items():
                    if ck == 'addresses' and isinstance(cv, list):
                        for x in cv: out.append(('addr', dev, str(x)))
                    elif ck == 'routes' and isinstance(cv, list):
                        for r in cv:
                            if isinstance(r, dict) and set(r) <= {'to', 'via', 'on-link', 'table'} and str(r.get('to')) in ('0.0.0.0/0', 'default'):
                                out.append(('route', dev, str(r.get('via')), str(r.get('table'))))
                            else: out.append(('unknown', dev, f'{k}.{ident}.routes: {r}'))
                    elif ck == 'routing-policy' and isinstance(cv, list):
                        for r in cv:
                            if isinstance(r, dict) and set(r) <= {'from', 'to', 'table', 'priority'}:
                                out.append(('rule', dev, str(r.get('from')), str(r.get('to') or '-'), str(r.get('table')), str(r.get('priority'))))
                            else: out.append(('unknown', dev, f'{k}.{ident}.routing-policy: {r}'))
                    else: out.append(('unknown', dev, f'{k}.{ident}.{ck}'))
    elif backend == 'networkd':
        dev = idmap_path or '?'      # for networkd the caller passes the interface name here
        sec = None; cur = {}
        def flush():
            if sec == '[Route]':
                if set(cur) <= {'Destination', 'Gateway', 'GatewayOnLink', 'Table'} and cur.get('Destination') == '0.0.0.0/0':
                    out.append(('route', dev, cur.get('Gateway', ''), cur.get('Table', '')))
                else: out.append(('unknown', dev, f'[Route] {cur}'))
            elif sec == '[RoutingPolicyRule]':
                if set(cur) <= {'From', 'To', 'Table', 'Priority'}:
                    out.append(('rule', dev, cur.get('From', ''), cur.get('To', '-'), cur.get('Table', ''), cur.get('Priority', '')))
                else: out.append(('unknown', dev, f'[RoutingPolicyRule] {cur}'))
        for l in lines(path):
            l = l.strip()
            if not l or l.startswith('#') or l.startswith(';'): continue
            if l.startswith('['):
                flush(); sec = l; cur = {}
                if sec not in ('[Network]', '[Route]', '[RoutingPolicyRule]'): out.append(('unknown', dev, sec))
                continue
            k, _, v = l.partition('=')
            if sec == '[Network]':
                if k == 'Address': out.append(('addr', dev, v))
                else: out.append(('unknown', dev, l))
            elif sec in ('[Route]', '[RoutingPolicyRule]'): cur[k] = v
            else: out.append(('unknown', dev, l))
        flush()
    elif backend == 'ifupdown':
        for l in lines(path):
            l = l.strip()
            if not l or l.startswith('#'): continue
            l = re.sub(r'\s*\|\|\s*true$', '', l)
            m = re.fullmatch(r'iface (\S+) inet manual', l)
            if m: continue
            m = re.fullmatch(r'up ip address add (\S+) dev (\S+)', l)
            if m: out.append(('addr', m.group(2), m.group(1))); continue
            m = re.fullmatch(r'up ip route replace default via (\S+) dev (\S+) onlink table (\S+)', l)
            if m: out.append(('route', m.group(2), m.group(1), m.group(3))); continue
            m = re.fullmatch(r'up ip rule add from (\S+)(?: to (\S+))? lookup (\S+) priority (\S+)', l)
            if m: out.append(('rule', '?', m.group(1), m.group(2) or '-', '254' if m.group(3) == 'main' else m.group(3), m.group(4))); continue
            if re.fullmatch(r'down ip (address del \S+ dev \S+|rule del .*|route flush table \S+)', l): continue
            out.append(('unknown', '?', l))
    elif backend == 'networkmanager':
        for l in lines(path): out.append(('addr', idmap_path or '?', l.strip()))
    return out

def cmd_items(a):
    for it in items_of(a.backend, a.file, a.idmap): print('\t'.join(it))

def fmt_item(k):
    if k[0] == 'addr': return f'адрес {k[1]}'
    if k[0] == 'route': return f'маршрут default via {k[1]} table {k[2]}'
    if k[0] == 'rule': return f'правило from {k[1]}' + (f' to {k[2]}' if k[2] != '-' else '') + f' lookup {k[3]} priority {k[4]}'
    return f'посторонняя настройка ({k[1]})'

def cmd_antiloss(a):
    """New overlay must be old overlay ± the plan. Prints PLUS/MINUS (the diff) and LOST (unrequested disappearance)."""
    key = lambda it: (it[0],) + tuple(it[2:])
    old = {key(i) for i in items_of(a.backend, a.old, a.idmap)}
    new = {key(i) for i in items_of(a.backend, a.new, a.idmap)}
    ok_addr = set(); ok_tab = set(); ok_from = set()
    for l in lines(a.allow):
        f = l.split('\t')
        if f[0] == 'addr': ok_addr.add(f[1])
        elif f[0] == 'subnet': ok_from.add(f[1]); ok_tab.add(f[2])
    def allowed(k):
        if k[0] == 'addr': return k[1] in ok_addr
        if k[0] == 'route': return k[2] in ok_tab
        if k[0] == 'rule': return k[1] in ok_from
        return False
    order = lambda k: (k[0], tuple(int(x) if x.isdigit() else 0 for x in re.split(r'[./]', k[1])) if k[0] == 'addr' else (), k)
    lost = sorted((k for k in old - new if not allowed(k)), key=order)
    for k in sorted(new - old, key=order): print('PLUS\t' + fmt_item(k))
    for k in sorted(old - new, key=order): print('MINUS\t' + fmt_item(k))
    for k in lost: print('LOST\t' + fmt_item(k))
    sys.exit(3 if lost else 0)

def gen_addrs(root):
    res = {}
    for sub in ('run/systemd/network', 'run/NetworkManager/system-connections'):
        d = os.path.join(root, sub)
        if not os.path.isdir(d): continue
        for fn in sorted(os.listdir(d)):
            s = set()
            try:
                with open(os.path.join(d, fn), encoding='utf-8', errors='replace') as f:
                    for l in f:
                        m = re.match(r'^(?:Address|address\d+)=(\S+)', l.strip())
                        if m: s.add(m.group(1).split(',')[0])
            except OSError: pass
            res[sub + '/' + fn] = s
    return res

def cmd_gen_check(a):
    """Compare what netplan generates before/after (both in temp roots): nothing may vanish except the plan."""
    old, new = gen_addrs(a.olddir), gen_addrs(a.newdir)
    allow = {l.split('\t')[1] for l in lines(a.allow) if l.startswith('addr\t')}
    bad = []
    for f in sorted(old):
        if f not in new: bad.append(f'netplan перестанет генерировать {f}'); continue
        for x in sorted(old[f] - new[f]):
            if x not in allow: bad.append(f'{f}: пропадёт адрес {x}')
    for f in sorted(new):
        if f not in old: bad.append(f'появится новый файл {f} (лишнее определение интерфейса?)')
    for b in bad: print(b)
    sys.exit(3 if bad else 0)

# ---- state <-> overlay <-> runtime ------------------------------------------------------------
def tri(a):
    state = []
    for d, i in read_managed(a.state):
        if (d, str(i)) not in state: state.append((d, str(i)))
    ov = []; orphans = []; foreign = []
    for l in lines(a.items):
        f = l.split('\t')
        if f[0] == 'addr':
            if f[1].startswith('?'): orphans.append((f[1][1:], f[2]))
            else: ov.append((f[1], f[2]))
        elif f[0] == 'unknown': foreign.append(f[-1])
    rt = {(d, str(i)) for d, i in read_managed(a.addrs)}
    scope = lambda d: a.scope == '*' or d == a.scope
    return state, ov, orphans, foreign, rt, scope

def cmd_sync_state(a):
    """Lost/partial state is rebuilt from the overlay instead of silently wiping the overlay on the next write."""
    state, ov, orphans, foreign, rt, scope = tri(a)
    out = []
    for row in state:
        # rows of an interface that no longer exists are kept: render refuses and points to `forget`
        if not scope(row[0]) or row in ov or not os.path.exists('/sys/class/net/' + row[0]): out.append(row)
        elif row in rt: out.append(row); print(f'NOTE\tunpinned\t{row[0]}\t{row[1]}')
        else: print(f'NOTE\tstale\t{row[0]}\t{row[1]}')
    if not a.noimport:
        for row in ov:
            if row not in out: out.append(row); print(f'NOTE\treimport\t{row[0]}\t{row[1]}')
    for ident, cidr in orphans: print(f'NOTE\torphan\t{ident}\t{cidr}')
    for x in foreign: print(f'NOTE\tforeign\t-\t{x}')
    with open(a.out, 'w', encoding='utf-8') as f:
        for d, c in sorted(out, key=lambda r: (r[0], int(A.IPv4Interface(r[1]).ip))): f.write(f'{d}\t{c}\n')

def cmd_reconcile(a):
    state, ov, orphans, foreign, rt, scope = tri(a)
    for row in state:
        if not scope(row[0]): continue
        if row in ov and row not in rt: print(f'NORT\t{row[0]}\t{row[1]}')
    for row in ov:
        if row in state and row in rt: print(f'OK\t{row[0]}\t{row[1]}')

def read_snap(p):
    d = {'default': set(), 'rget': '', 'addr': set(), 'gwping': 'none'}
    for l in lines(p):
        k, _, v = l.partition('\t')
        if k in ('default', 'addr'): d[k].add(v)
        elif k in d: d[k] = v
    return d

def cmd_snapcmp(a):
    b, n = read_snap(a.before), read_snap(a.after)
    # Only the interfaces this operation can affect: docker creating/removing its bridges meanwhile is not our failure.
    devs = {a.iface} | ({a.scope} if a.scope != '*' else set())
    for d in (b, n): d['addr'] = {x for x in d['addr'] if x.split('\t')[0] in devs}
    adds = {f'{a.iface}\t{l}' for l in lines(a.adds)}; dels = {f'{a.iface}\t{l}' for l in lines(a.dels)}
    errs = []
    if b['default'] != n['default']:
        errs.append('изменился default route: было «' + '; '.join(sorted(b['default'])) + '», стало «' + '; '.join(sorted(n['default'])) + '»')
    if b['rget'] != n['rget']: errs.append(f'изменился исходящий адрес/интерфейс (ip route get 1.1.1.1): было «{b["rget"]}», стало «{n["rget"]}»')
    for x in sorted(b['addr'] - n['addr']):
        if x not in dels: errs.append('пропал адрес, который не должен был измениться: ' + x.replace('\t', ' '))
    for x in sorted(adds - n['addr']): errs.append('адрес не появился: ' + x.replace('\t', ' '))
    for x in sorted(dels & n['addr']): errs.append('адрес не удалён: ' + x.replace('\t', ' '))
    if b['gwping'] == 'ok' and n['gwping'] != 'ok': errs.append('шлюз перестал отвечать на ping')
    for e in errs: print(e)
    sys.exit(4 if errs else 0)

# argv: CMD [options] [-- tokens...]  (tokens split off manually: argparse mixes positionals and options badly)
cmd, argv = sys.argv[1], sys.argv[2:]
tokens = []
if '--' in argv:
    i = argv.index('--'); tokens = argv[i + 1:]; argv = argv[:i]
p = argparse.ArgumentParser()
for o in ('iface', 'primary', 'gw'): p.add_argument('--' + o, default='')
for o in ('subnets', 'addrs', 'routes', 'blocked', 'managed', 'external', 'cidr', 'prefix', 'backend', 'old', 'new', 'allow',
          'idmap', 'model', 'state', 'items', 'file', 'out', 'before', 'after', 'adds', 'dels', 'olddir', 'newdir'):
    p.add_argument('--' + o)
p.add_argument('--scope', default='*'); p.add_argument('--random', type=int); p.add_argument('--from', dest='frm')
p.add_argument('--subnet-gw', dest='subnet_gw'); p.add_argument('--no-gw', dest='no_gw', action='store_true')
p.add_argument('--tty', action='store_true'); p.add_argument('--force', action='store_true'); p.add_argument('--noimport', action='store_true')
a = p.parse_args(argv); a.tokens = [t for t in tokens if t.strip()]
{'plan_add': cmd_plan_add, 'plan_del': cmd_plan_del, 'subnet_check': cmd_subnet_check, 'subnet_info': cmd_subnet_info,
 'count_in': cmd_count_in, 'expand': cmd_expand, 'stats': cmd_stats, 'np_ident': cmd_np_ident, 'render': cmd_render,
 'rules': cmd_rules, 'items': cmd_items, 'antiloss': cmd_antiloss, 'gen_check': cmd_gen_check, 'sync_state': cmd_sync_state,
 'reconcile': cmd_reconcile, 'snapcmp': cmd_snapcmp}[cmd](a)
PY
)

pyh(){ python3 -c "$PY_HELPER" "$@"; }
# Snapshot current runtime into $WORK so the helper sees a consistent picture.
refresh_ctx(){
  ip -o -4 addr show | awk '{print $2"\t"$4}' >"$WORK/addrs"
  ip -4 route show >"$WORK/routes" 2>/dev/null || : >"$WORK/routes"
  cut -f1 "$BLOCKED_FILE" >"$WORK/blocked"
  external_addrs >"$WORK/external"
}
pyip(){
  local cmd=$1; shift
  refresh_ctx
  pyh "$cmd" --iface "$IFACE" --primary "$PRIMARY_CIDR" --gw "${GATEWAY:-}" --subnets "$SUBNETS_FILE" --addrs "$WORK/addrs" \
    --routes "$WORK/routes" --blocked "$WORK/blocked" --managed "$STATE_VIEW" --external "$WORK/external" "$@"
}
# Addresses of $IFACE that are declared persistently by someone else (provider config): never adopted.
external_addrs(){
  case $BACKEND in
    netplan) awk -F '\t' -v d="$IFACE" '$1=="EXT" && $2==d {print $3}' "$WORK/np-idmap" 2>/dev/null || true;;
    networkd) { cat -- "$NETWORKD_FILE" 2>/dev/null; local f; for f in "${NETWORKD_FILE}.d"/*.conf "/etc/systemd/network/$(basename "$NETWORKD_FILE").d"/*.conf; do
        [[ -e $f && $f != "$NETWORKD_DROPIN" ]] && cat -- "$f"; done; } | sed -n 's/^[[:space:]]*Address=[[:space:]]*//p' || true;;
    ifupdown) cat /etc/network/interfaces /etc/network/interfaces.d/* 2>/dev/null | grep -v 'ip address add' | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?' || true;;
    networkmanager) nm_get 2>/dev/null | grep -Fvxf <(managed_for_iface) || true;;
  esac
}

require_root(){ [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Запустите через sudo или от root."; }
take_lock(){
  ((LOCKED)) && return 0
  exec 9>"$LOCK_FILE"; flock -n 9 || die "Уже запущен другой экземпляр ip-manager."
  LOCKED=1
}
on_exit(){
  local rc=$?
  trap '' INT HUP TERM
  if ((TX_ACTIVE)); then
    warn "Операция прервана — возвращаю всё как было…"
    tx_rollback full || true
    ((rc)) || rc=1
  fi
  if ((!IN_SUB)) && [[ -n $WORK ]]; then rm -rf "$WORK"; fi
  exit "$rc"
}
# Usage: init ro|rw.  ro = read-only commands and --dry-run: nothing is written or regenerated.
init(){
  local mode=${1:-rw}
  require_root; umask 077; mkdir -p "$STATE_DIR"; touch "$STATE_FILE" "$SUBNETS_FILE" "$BLOCKED_FILE" "$LOG_FILE"
  chmod 600 "$STATE_FILE" "$SUBNETS_FILE" "$BLOCKED_FILE"; chmod 640 "$LOG_FILE"
  take_lock
  need ip; need awk; need sed; need grep; need sort; need cut; need mktemp; need cmp; need flock; need python3; need stat
  if [[ -z $WORK ]]; then WORK=$(mktemp -d); fi
  trap on_exit EXIT; trap 'exit 130' INT; trap 'exit 129' HUP; trap 'exit 143' TERM; trap '' PIPE
  INTERACTIVE=0; if [[ -t 0 && -t 1 ]] && ((!ASSUME_YES)); then INTERACTIVE=1; fi
  if [[ -e $JOURNAL_DIR ]]; then
    if [[ $mode == rw ]]; then recover_journal
    else warn "найдена незавершённая операция ($(journal_desc)). Она будет отменена при следующем изменении или командой: sudo ip-manager recover"; fi
  fi
  detect_os; detect_network; load_view
  if [[ $mode == rw ]]; then repair_networkd_perms
  else local bad; bad=$(networkd_unreadable); [[ -z $bad ]] || warn "systemd-networkd не может прочитать свою конфигурацию (исправить: sudo ip-manager repair): ${bad//$'\n'/ }"; fi
  preflight
}

detect_os(){
  [[ -r /etc/os-release ]] || die "Не найден /etc/os-release."
  # Read in a subshell: os-release defines VERSION, which would clobber ours.
  local id
  IFS='|' read -r id OS_NAME OS_VERSION < <(. /etc/os-release; printf '%s|%s|%s\n' "${ID:-}" "${NAME:-${ID:-}}" "${VERSION_ID:-unknown}")
  case $id in ubuntu|debian) ;; *) die "Поддерживаются только Ubuntu и Debian (обнаружено: ${id:-unknown}).";; esac
}

default_route_line(){ ip -4 route show default 2>/dev/null | awk '$1=="default" {sub(/[[:space:]]+$/, ""); print; exit}'; }
iface_kind(){
  local i=$1
  if [[ -d /sys/class/net/$i/bonding ]]; then echo bond
  elif [[ -e /proc/net/vlan/$i ]]; then echo vlan
  elif [[ -d /sys/class/net/$i/bridge ]]; then echo bridge
  else echo ethernet; fi
}

detect_network(){
  local r; r=$(default_route_line); [[ -n $r ]] || die "Не найден IPv4 default route."
  DEF_IFACE=$(awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' <<<"$r")
  GATEWAY=$(awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}' <<<"$r")
  [[ -n $DEF_IFACE ]] || die "Не удалось однозначно определить интерфейс default route."

  # Primary = preferred source of the default route; fallback only when exactly one global IPv4 exists.
  PRIMARY_IP=$(ip -4 route get "${GATEWAY:-1.1.1.1}" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
  if [[ -z $PRIMARY_IP ]]; then
    mapfile -t _globals < <(ip -o -4 addr show dev "$DEF_IFACE" scope global | awk '{print $4}')
    ((${#_globals[@]}==1)) || die "Не удалось безопасно определить основной IPv4: на $DEF_IFACE несколько адресов и route-get не дал src."
    PRIMARY_IP=${_globals[0]%/*}
  fi
  # Exact string comparison (the old regex treated dots as wildcards).
  PRIMARY_CIDR=$(ip -o -4 addr show | awk -v ip="$PRIMARY_IP" '{split($4,x,"/"); if (x[1]==ip) {print $4; exit}}')
  [[ -n $PRIMARY_CIDR ]] || die "Основной IPv4 $PRIMARY_IP не найден на интерфейсах."
  [[ $PRIMARY_CIDR == */* ]] || PRIMARY_CIDR="$PRIMARY_CIDR/32"

  IFACE=${OPT_DEV:-$DEF_IFACE}
  [[ $IFACE =~ ^[A-Za-z0-9_.:@-]+$ && -d /sys/class/net/$IFACE ]] || die "Интерфейс $IFACE не найден (--dev)."
  [[ $IFACE != lo ]] || die "Интерфейс lo не поддерживается."
  detect_backend
}

detect_backend(){
  local np=0 nm=0 nd=0 iu=0
  NETPLAN_TYPE="" NETPLAN_ID="" NM_UUID="" NETWORKD_FILE="" NETWORKD_DROPIN=""
  command -v netplan >/dev/null 2>&1 && compgen -G '/etc/netplan/*.y*ml' >/dev/null && np=1
  command -v nmcli >/dev/null 2>&1 && nmcli -t -f GENERAL.STATE device show "$IFACE" 2>/dev/null | grep -q '^GENERAL.STATE:100' && nm=1
  command -v networkctl >/dev/null 2>&1 && systemctl is-active --quiet systemd-networkd 2>/dev/null && networkctl status "$IFACE" --no-pager 2>/dev/null | grep -q 'Network File:' && nd=1
  [[ -r /etc/network/interfaces ]] && command -v ifquery >/dev/null 2>&1 && ifquery "$IFACE" >/dev/null 2>&1 && iu=1

  # Netplan is the source of truth when it declares this interface, even if renderer is NM/networkd.
  if ((np)); then
    if detect_netplan_identity; then
      BACKEND=netplan
      ((nd || nm)) || NETPLAN_WHY="netplan описывает $IFACE, но ни systemd-networkd, ни NetworkManager его сейчас не применяют — проверьте, что адреса переживут перезагрузку"
      return
    fi
  fi
  local count=$((nm+nd+iu))
  if ((count!=1)); then
    ((np)) && [[ -n $NETPLAN_WHY ]] && warn "Netplan: $NETPLAN_WHY"
    die "Сетевой backend для $IFACE неоднозначен или не поддерживается (NM=$nm, networkd=$nd, ifupdown=$iu). Ничего не изменено."
  fi
  if ((nm)); then BACKEND=networkmanager; detect_nm_identity
  elif ((nd)); then BACKEND=networkd; detect_networkd_identity
  else BACKEND=ifupdown; detect_ifupdown_identity; fi
}

# ---- netplan in a temp root: nothing under live /run is touched ---------------------------------
NP_EXCLUDE=()
np_generator(){
  local g; for g in /usr/libexec/netplan/generate /lib/netplan/generate; do [[ -x $g ]] && { echo "$g"; return 0; }; done
  return 1
}
# Usage: np_mkroot DIR ""|@live|CANDIDATE   ("" = base config without our overlay; @live = exactly what is on disk now)
np_mkroot(){
  local root=$1 mode=$2 d f x skip
  rm -rf -- "$root"; mkdir -p "$root/etc/netplan" || return 1
  for d in /lib/netplan /etc/netplan /run/netplan; do
    [[ -d $d ]] || continue; mkdir -p "$root$d" || return 1
    for f in "$d"/*.yaml; do
      [[ -e $f ]] || continue
      if [[ $f == "$NETPLAN_FILE" && $mode != @live ]]; then continue; fi
      skip=0
      if [[ -n $mode && $mode != @live ]]; then for x in "${NP_EXCLUDE[@]}"; do [[ $f == "$x" ]] && skip=1; done; fi
      ((skip)) && continue
      # 600 like netplan expects: provider files are often 644, which only adds a noisy warning here
      install -m 600 -- "$f" "$root$d/" || return 1
    done
  done
  if [[ -n $mode && $mode != @live ]]; then install -m 600 -- "$mode" "$root$NETPLAN_FILE" || return 1; fi
  return 0
}
np_generate_root(){
  local root=$1 g rc
  # The generator binary is called directly: `netplan generate --root-dir` still runs `systemctl daemon-reload` on 24.04.
  if g=$(np_generator); then
    "$g" --root-dir "$root"; rc=$?
    # A real config error is rc=1 and is returned as is.
    ((rc < 128)) && return "$rc"
    # Some netplan builds abort with --root-dir outside systemd-generator mode
    # (gen-openvswitch.c: assertion generator_dir != NULL) — seen on Cherry superb-sunbeam.
    # The CLI `netplan generate` calls the same binary the same way, so it would crash too.
    # Instead: strict validation with `netplan get` (rc!=0 on any config error), then the generator
    # in systemd-generator mode (as at boot: argv[0] under system-generators/ + 3 output dirs),
    # which writes the same files under $root/run for the before/after comparison.
    echo "ip-manager: генератор netplan аварийно завершился (rc=$rc) — проверка через «netplan get» и режим systemd-генератора" >&2
    rm -rf -- "$root/run"
    netplan get --root-dir "$root" >/dev/null || return 1
    local gd="$root.sysgen"
    rm -rf -- "$gd"; mkdir -p "$gd/usr/lib/systemd/system-generators" "$gd/normal" "$gd/early" "$gd/late" || return 1
    ln -s "$g" "$gd/usr/lib/systemd/system-generators/netplan" || return 1
    "$gd/usr/lib/systemd/system-generators/netplan" --root-dir "$root" "$gd/normal" "$gd/early" "$gd/late"
    return $?
  fi
  netplan generate --root-dir "$root"
}
np_prepare(){
  [[ -n $NP_BASE ]] && return 0
  local root="$WORK/np-base"
  np_mkroot "$root" "" || { NETPLAN_WHY="не удалось скопировать /etc/netplan во временный каталог"; return 1; }
  if ! netplan get --root-dir "$root" >"$WORK/np-base.yaml" 2>"$WORK/np-base.err"; then
    NETPLAN_WHY="netplan не смог разобрать базовую конфигурацию (без $NETPLAN_FILE): $(head -n1 "$WORK/np-base.err")"; return 1
  fi
  if ! pyh np_ident --model "$WORK/np-base.yaml" >"$WORK/np-idmap" 2>"$WORK/np-base.err"; then
    NETPLAN_WHY=$(head -n1 "$WORK/np-base.err"); NETPLAN_WHY=${NETPLAN_WHY#Ошибка: }; return 1
  fi
  NP_BASE=$root
}
detect_netplan_identity(){
  need netplan
  NETPLAN_WHY=""
  np_prepare || return 1
  # Identity comes from the base model (without our overlay): a broken/stale overlay cannot lock us out (M4).
  local row; row=$(awk -F '\t' -v d="$IFACE" '$1=="ID" && $2==d {print $3"\t"$4; exit}' "$WORK/np-idmap")
  if [[ -z $row ]]; then
    NETPLAN_WHY=$(awk -F '\t' -v d="$IFACE" '$1=="AMBIG" && $2==d {print $3; exit}' "$WORK/np-idmap")
    NETPLAN_WHY=${NETPLAN_WHY:-интерфейс $IFACE не описан в netplan}; return 1
  fi
  IFS=$'\t' read -r NETPLAN_TYPE NETPLAN_ID <<<"$row"
}

nm_get(){ nmcli -g ipv4.addresses connection show uuid "$NM_UUID" | tr ',;|' '\n\n\n' | tr -d ' \\' | grep -E '^[0-9.]+/[0-9]+$' || true; }
detect_nm_identity(){
  NM_UUID=$(nmcli -t -f GENERAL.CON-UUID device show "$IFACE" | cut -d: -f2- | head -n1)
  [[ -n $NM_UUID && $NM_UUID != -- ]] || die "NetworkManager: не удалось определить активный connection UUID для $IFACE."
  # A profile that lives in /run (netplan-generated or in-memory) loses every change at reboot: refuse instead of pretending.
  local row; row=$(nmcli -t -f UUID,NAME,FILENAME connection show 2>/dev/null | grep "^$NM_UUID:" | head -n1 || true)
  if [[ $row == *:/run/* || $row == "$NM_UUID:netplan-"* ]]; then
    die "NetworkManager: профиль $IFACE временный или сгенерирован netplan (${row#*:}) — изменения не переживут перезагрузку. Отказ: настройте адреса через netplan."
  fi
}

detect_networkd_identity(){
  NETWORKD_FILE=$(networkctl status "$IFACE" --no-pager | sed -n 's/^[[:space:]]*Network File:[[:space:]]*//p' | head -n1)
  [[ $NETWORKD_FILE == /*.network && -f $NETWORKD_FILE ]] || die "systemd-networkd: не удалось определить применённый .network файл."
  [[ $NETWORKD_FILE != /run/systemd/network/*netplan* ]] || die "Обнаружен networkd-файл, сгенерированный Netplan, но Netplan-конфигурация интерфейса не определена. Fail-safe."
  NETWORKD_DROPIN="${NETWORKD_FILE}.d/$NETWORKD_DROPIN_NAME"
  # A drop-in next to a /run file would vanish at reboot: keep ours in /etc (networkd merges drop-ins by file name).
  [[ $NETWORKD_FILE != /run/* ]] || NETWORKD_DROPIN="/etc/systemd/network/$(basename "$NETWORKD_FILE").d/$NETWORKD_DROPIN_NAME"
}

detect_ifupdown_identity(){
  grep -Eq '^[[:space:]]*(source|source-directory)[[:space:]]+/etc/network/interfaces\.d(/\*|[[:space:]]|$)' /etc/network/interfaces || \
    die "ifupdown обнаружен, но /etc/network/interfaces.d не подключён. IP Manager не меняет основной /etc/network/interfaces."
}

persist_target(){
  case $BACKEND in
    netplan) echo "$NETPLAN_FILE";;
    networkd) echo "$NETWORKD_DROPIN";;
    ifupdown) echo "$IFUPDOWN_FILE";;
    networkmanager) echo "";;
  esac
}
persist_desc(){
  case $BACKEND in
    networkmanager) echo "NetworkManager, профиль $NM_UUID (ipv4.addresses)";;
    *) echo "$BACKEND → $(persist_target)";;
  esac
}
idmap_arg(){ case $BACKEND in netplan) echo "$WORK/np-idmap";; *) echo "$IFACE";; esac; }
# Items of the persistent config as it is on disk right now -> $WORK/overlay.items
overlay_items(){
  case $BACKEND in
    networkmanager) nm_get >"$WORK/nm.cur"; pyh items --backend networkmanager --file "$WORK/nm.cur" --idmap "$IFACE";;
    *) pyh items --backend "$BACKEND" --file "$(persist_target)" --idmap "$(idmap_arg)";;
  esac
}
# STATE_VIEW = state reconciled with the overlay (in $WORK only; written to disk by the next committed change).
load_view(){
  STATE_VIEW="$WORK/view.managed"; SYNC_NOTES=()
  overlay_items >"$WORK/overlay.items" || die "Не удалось разобрать постоянную конфигурацию $(persist_target)."
  ip -o -4 addr show | awk '{print $2"\t"$4}' >"$WORK/addrs"
  local scope='*'; local -a extra=()
  case $BACKEND in networkd) scope=$IFACE;; networkmanager) scope=$IFACE; extra=(--noimport);; esac
  local out; out=$(pyh sync_state --state "$STATE_FILE" --items "$WORK/overlay.items" --addrs "$WORK/addrs" --scope "$scope" --out "$STATE_VIEW" "${extra[@]}") \
    || die "Не удалось сверить state с постоянной конфигурацией."
  [[ -z $out ]] || mapfile -t SYNC_NOTES <<<"$out"
}
view_dirty(){ ! cmp -s <(sort -u "$STATE_VIEW") <(sort -u "$STATE_FILE"); }
show_sync_notes(){
  local n k d c
  for n in "${SYNC_NOTES[@]}"; do
    IFS=$'\t' read -r _ k d c <<<"$n"
    case $k in
      reimport) say "  $I_SYNC $c ($d): есть в постоянной конфигурации, но пропал из state — запись state восстановлена";;
      unpinned) say "  $I_PIN $c ($d): есть в state и runtime, но не в постоянной конфигурации — будет закреплён";;
      stale)    say "  $I_WARN $c ($d): числится в state, но его нет ни в конфигурации, ни в runtime — запись будет убрана";;
      orphan)   say "  $I_WARN $c: записан в overlay для $d, которого нет в базовой конфигурации netplan";;
      foreign)  say "  $I_WARN в $(persist_target) есть настройка, которую IP Manager не создавал: $c";;
    esac
  done
  return 0
}
# Startup preflight (read-only): warn loudly about anything that can bite at the next reboot.
preflight(){
  local n k d c
  for n in "${SYNC_NOTES[@]}"; do
    IFS=$'\t' read -r _ k d c <<<"$n"
    case $k in
      orphan) warn "overlay $NETPLAN_FILE ссылается на $d ($c), которого нет в базовой конфигурации netplan (переименован провайдером/cloud-init?). При перезагрузке сеть может не подняться. Исправить: sudo ip-manager repair";;
      foreign) warn "в $(persist_target) есть настройка, которую IP Manager не создавал ($c). Пока она там, IP Manager откажется менять этот файл.";;
    esac
  done
  if [[ $BACKEND == netplan && -n $NETPLAN_WHY ]]; then warn "$NETPLAN_WHY"; fi
  if awk -F '\t' -v ip="$PRIMARY_CIDR" '$2==ip {f=1} END {exit !f}' "$STATE_VIEW"; then
    warn "основной IP $PRIMARY_CIDR числится среди дополнительных адресов IP Manager — возможно, после перезагрузки сменился исходящий адрес (см. KNOWN_ISSUES M3). Удалять его нельзя."
  fi
  return 0
}

managed_for_iface(){ awk -F '\t' -v d="$IFACE" '$1==d {print $2}' "$STATE_VIEW" | sort -u; }
# Rows: subnet<TAB>gateway<TAB>table<TAB>priority<TAB>mode — only subnets with policy routing on this interface.
routed_subnets_for_iface(){ awk -F '\t' -v d="$IFACE" '$1==d && ($6=="1" || $6=="2") {print $2"\t"$3"\t"$4"\t"$5"\t"$6}' "$SUBNETS_FILE"; }
all_global(){ ip -o -4 addr show dev "$IFACE" scope global | awk '{print $4}' | sort -u; }
is_managed(){ grep -Fqx "$IFACE"$'\t'"$1" "$STATE_VIEW"; }
is_blocked(){ cut -f1 "$BLOCKED_FILE" | grep -Fqx "$1"; }

# ---------------------------------------------------------------------------
# promote_secondaries: without it, deleting the first address of a /NN subnet
# makes the kernel drop every other address of that subnet.
# ---------------------------------------------------------------------------
promote_on(){
  local a d
  a=$(cat /proc/sys/net/ipv4/conf/all/promote_secondaries 2>/dev/null || echo 0)
  d=$(cat "/proc/sys/net/ipv4/conf/$IFACE/promote_secondaries" 2>/dev/null || echo 0)
  [[ $a == 1 || $d == 1 ]]
}
ensure_promote(){
  promote_on && return 0
  warn "net.ipv4.conf.all.promote_secondaries = 0: при удалении первого адреса подсети ядро снимет ВСЕ остальные её адреса."
  confirm "Включить promote_secondaries (сейчас и постоянно через $SYSCTL_FILE)? [y/N]: " || die "Отменено: без promote_secondaries работа с адресами /NN небезопасна."
  local tmp="$WORK/sysctl.new"
  printf '# Managed by ip-manager\nnet.ipv4.conf.all.promote_secondaries = 1\n' >"$tmp"
  atomic_install "$tmp" "$SYSCTL_FILE" 644 || die "Не удалось записать $SYSCTL_FILE. Ничего не изменено."
  echo 1 >/proc/sys/net/ipv4/conf/all/promote_secondaries
  log_event "SYSCTL promote_secondaries=1"
  say "$I_OK promote_secondaries включён."
}
needs_promote(){ local a; for a in "$@"; do [[ ${a#*/} != 32 ]] && return 0; done; return 1; }

# ---------------------------------------------------------------------------
# ARP helpers (optional: skipped gracefully without iputils-arping)
# ---------------------------------------------------------------------------
have_arping(){ command -v arping >/dev/null 2>&1 && arping -V 2>&1 | grep -qi iputils; }
iface_noarp(){ local f; f=$(cat "/sys/class/net/$IFACE/flags" 2>/dev/null || echo 0); (( f & 0x80 )); }
# Prints the IPs (from args) that already answer on the L2 segment.
dad_check(){
  have_arping && ! iface_noarp || return 0
  local ip n=0; : >"$WORK/dad.dup"
  for ip in "$@"; do
    ( rc=0; arping -D -q -c 2 -w 2 -I "$IFACE" "$ip" >/dev/null 2>&1 || rc=$?; if [[ $rc -eq 1 ]]; then printf '%s\n' "$ip" >>"$WORK/dad.dup"; fi ) &
    if (( ++n % 32 == 0 )); then wait; fi
  done
  wait
  sort -u "$WORK/dad.dup"
}
garp_announce(){
  have_arping && ! iface_noarp || return 0
  local a n=0
  for a in "$@"; do
    ( arping -U -q -c 2 -w 2 -I "$IFACE" "${a%/*}" >/dev/null 2>&1 || true ) &
    if (( ++n % 32 == 0 )); then wait; fi
  done
  wait
  say "$I_NET Gratuitous ARP отправлен ($#): соседи и коммутатор узнали о новых адресах."
}
# Is the subnet gateway alive on L2? (needed before policy routing sends traffic to it)
gw_reachable(){
  local g=$1
  if have_arping; then arping -q -c 2 -w 3 -I "$IFACE" "$g" >/dev/null 2>&1; return; fi
  ping -c 2 -W 1 -I "$IFACE" "$g" >/dev/null 2>&1 || true
  ip neigh show "$g" dev "$IFACE" 2>/dev/null | grep -Eq 'lladdr .*(REACHABLE|STALE|DELAY|PROBE)'
}

# ---------------------------------------------------------------------------
# Transaction journal: every change is recorded BEFORE it is made, so it can be undone
# by this run (error, Ctrl+C, SSH drop) or by the next one (kill -9, power loss).
# ---------------------------------------------------------------------------
tx_begin(){
  local op=$1 j="$JOURNAL_DIR.new"
  rm -rf -- "$j" "$JOURNAL_DIR"; mkdir -p "$j/files"
  printf 'op\t%s\niface\t%s\nbackend\t%s\nnm_uuid\t%s\ntime\t%(%F %T)T\n' "$op" "$IFACE" "$BACKEND" "$NM_UUID" -1 >"$j/meta"
  ip -o -4 addr show | awk '{print $2"\t"$4}' >"$j/addrs.before"
  : >"$j/files.tsv"; : >"$j/rt.tsv"
  sync -- "$j/meta" "$j/addrs.before" 2>/dev/null || true
  mv -T -- "$j" "$JOURNAL_DIR"
  TX_ACTIVE=1
}
tx_track(){
  local f=$1 n; n=$(wc -l <"$JOURNAL_DIR/files.tsv")
  if [[ -e $f ]]; then
    cp -a -- "$f" "$JOURNAL_DIR/files/$n" && cmp -s -- "$f" "$JOURNAL_DIR/files/$n" || return 1
    printf '%s\t1\t%s\t%s\n' "$n" "$(stat -c %a -- "$f")" "$f" >>"$JOURNAL_DIR/files.tsv" || return 1
  else
    printf '%s\t0\t-\t%s\n' "$n" "$f" >>"$JOURNAL_DIR/files.tsv" || return 1
  fi
  sync -- "$JOURNAL_DIR/files.tsv" 2>/dev/null || true
}
tx_commit(){ TX_ACTIVE=0; rm -rf -- "$JOURNAL_DIR"; }
journal_desc(){ awk -F '\t' '$1=="op"{o=$2} $1=="time"{t=$2} $1=="iface"{i=$2} END {print (o?o:"?") " на " (i?i:"?") ", начата " (t?t:"?")}' "$JOURNAL_DIR/meta" 2>/dev/null || echo "нет данных"; }
# Usage: tx_rollback full|recover
#   full    — same run: the runtime address set of the interface is restored exactly as it was;
#   recover — later run: only what the interrupted operation itself touched is reverted.
tx_rollback(){
  local mode=${1:-full} j=$JOURNAL_DIR k v iface="" backend="" uuid="" a b c d e f n present fmode path ok=1
  TX_ACTIVE=0
  [[ -f $j/meta ]] || { rm -rf -- "$j" "$j.new"; return 0; }
  while IFS=$'\t' read -r k v; do case $k in iface) iface=$v;; backend) backend=$v;; nm_uuid) uuid=$v;; esac; done <"$j/meta"
  # 1. runtime: undo additions
  while IFS=$'\t' read -r k a b c d e f; do
    case $k in
      addr-add) if ! grep -Fqx "$iface"$'\t'"$a" "$j/addrs.before" && ip -o -4 addr show dev "$iface" 2>/dev/null | awk '{print $4}' | grep -Fqx "$a"; then
                  ip address del "$a" dev "$iface" 2>/dev/null || { warn "откат: не удалось снять $a с $iface"; ok=0; }; fi;;
      rt-up) subnet_runtime_down "$iface" "$a" "$c" "$d" "$e";;
    esac
  done <"$j/rt.tsv"
  # 2. files
  while IFS=$'\t' read -r n present fmode path; do
    [[ -n $path ]] || continue
    if [[ $present == 1 ]]; then atomic_install "$j/files/$n" "$path" "$fmode" || { warn "откат: не удалось восстановить $path (копия: $j/files/$n)"; ok=0; }
    else rm -f -- "$path" || { warn "откат: не удалось удалить $path"; ok=0; }; fi
  done <"$j/files.tsv"
  # 3. NetworkManager profile
  while IFS=$'\t' read -r k a b; do
    [[ $k == nm ]] || continue
    nmcli connection modify uuid "$uuid" ipv4.addresses "$a" || { warn "откат: не удалось вернуть ipv4.addresses профиля $uuid: $a"; ok=0; }
  done <"$j/rt.tsv"
  # 4. runtime: bring back what was removed
  if [[ $mode == full ]]; then
    while IFS=$'\t' read -r a b; do
      [[ $a == "$iface" ]] || continue
      ip -o -4 addr show dev "$iface" 2>/dev/null | awk '{print $4}' | grep -Fqx "$b" && continue
      ip address add "$b" dev "$iface" 2>/dev/null || { warn "откат: не удалось вернуть $b на $iface"; ok=0; }
    done <"$j/addrs.before"
  fi
  while IFS=$'\t' read -r k a b c d e f; do
    case $k in
      addr-del) [[ $mode == recover ]] || continue
                ip -o -4 addr show dev "$iface" 2>/dev/null | awk '{print $4}' | grep -Fqx "$a" && continue
                ip address add "$a" dev "$iface" 2>/dev/null || { warn "откат: не удалось вернуть $a на $iface"; ok=0; };;
      rt-down) subnet_runtime_up "$iface" "$a" "$b" "$c" "$d" "$e" || { warn "откат: не удалось вернуть policy routing для $a"; ok=0; };;
    esac
  done <"$j/rt.tsv"
  # 5. live netplan output must match the restored YAML
  if [[ $backend == netplan ]] && grep -Fq "$NETPLAN_FILE" "$j/files.tsv" && command -v netplan >/dev/null 2>&1; then
    netplan_gen >/dev/null 2>&1 || { warn "откат: netplan generate завершился ошибкой — проверьте: sudo netplan generate"; ok=0; }
  fi
  if ((ok)); then
    rm -rf -- "$j"; log_event "ROLLBACK ($mode) SUCCESS"
    say "$I_SYNC Откат выполнен: адреса, файлы конфигурации и state возвращены в исходное состояние."
  else
    mv -T -- "$j" "$BACKUP_DIR/journal-failed-$(date +%Y%m%d%H%M%S)" 2>/dev/null || rm -rf -- "$j"
    log_event "ROLLBACK ($mode) INCOMPLETE"
    warn "ОТКАТ ВЫПОЛНЕН НЕ ПОЛНОСТЬЮ — см. сообщения выше. Копии файлов: $BACKUP_DIR. Проверьте: sudo ip-manager check"
    return 1
  fi
}
recover_journal(){
  [[ -e $JOURNAL_DIR ]] || { say "Незавершённых операций нет."; return 0; }
  say "$I_SYNC Найдена незавершённая операция ($(journal_desc)) — отменяю её, чтобы вернуть согласованное состояние."
  tx_rollback recover || die "Не удалось полностью отменить незавершённую операцию. Дальнейшие изменения остановлены."
}
# Test hook (never set in production): IPM_FAULT=<point> [IPM_FAULT_ACTION=fail|term|kill]
fault(){
  [[ ${IPM_FAULT:-} == "$1" ]] || return 0
  case ${IPM_FAULT_ACTION:-fail} in
    kill) kill -KILL $$;;
    term) kill -TERM $$; sleep 2;;
  esac
  return 1
}
tx_fail(){
  warn "$1"
  tx_rollback full || die "$1 Откат выполнен не полностью — срочно проверьте сервер (sudo ip-manager check)."
  die "$1 Всё возвращено как было: runtime, постоянная конфигурация и state."
}

# ---------------------------------------------------------------------------
# Connectivity snapshot: taken before a change and compared after it.
# ---------------------------------------------------------------------------
gw_ping(){
  [[ -n ${GATEWAY:-} ]] && command -v ping >/dev/null 2>&1 || { echo none; return 0; }
  local i; for i in 1 2 3; do ping -c 1 -W 1 "$GATEWAY" >/dev/null 2>&1 && { echo ok; return 0; }; done
  echo fail
}
snapshot_net(){
  local f=$1 l
  {
    ip -4 route show default | while IFS= read -r l; do printf 'default\t%s\n' "$l"; done
    printf 'rget\t%s\n' "$(ip -4 route get 1.1.1.1 2>/dev/null | awk 'NR==1 {for(i=1;i<=NF;i++){if($i=="src")s=$(i+1); if($i=="dev")d=$(i+1)}; print "src " s " dev " d}')"
    ip -o -4 addr show | awk '{print "addr\t"$2"\t"$4}'
    printf 'gwping\t%s\n' "$(gw_ping)"
  } >"$f"
}

# ---------------------------------------------------------------------------
# Prepare (validate everything in temp files) -> apply (journal, write, runtime, verify)
# ---------------------------------------------------------------------------
NEW_MANAGED="" NEW_SUBNETS="" TARGET="" PERSIST_DIFF=() PERSIST_CHANGED=0
RT_ADD=() RT_DEL=() RUP=() RDOWN=() EXTRA_RM=() NM_ADD=() NM_DEL=()

validate_candidate(){
  local cand=$1 allow=$2
  case $BACKEND in
    netplan)
      np_mkroot "$WORK/np-new" "$cand" || die "Не удалось подготовить временный каталог для проверки netplan."
      if ! np_generate_root "$WORK/np-new" >"$WORK/np-new.err" 2>&1; then
        cat "$WORK/np-new.err" >&2
        die "Новая конфигурация не проходит netplan generate (проверено во временном каталоге). Ничего не изменено."
      fi
      np_mkroot "$WORK/np-old" @live || die "Не удалось подготовить временный каталог для проверки netplan."
      if np_generate_root "$WORK/np-old" >/dev/null 2>&1; then
        local out
        if ! out=$(pyh gen_check --olddir "$WORK/np-old" --newdir "$WORK/np-new" --allow "$allow"); then
          printf '  %s\n' "$out" >&2
          die "После изменения netplan сгенерировал бы конфигурацию, в которой пропадает то, что сейчас работает. Отказ, ничего не изменено."
        fi
      else
        warn "текущая конфигурация netplan на диске сама не проходит generate — сравнение «до/после» пропущено (новая проходит)."
      fi;;
  esac
  return 0
}

# Usage: prepare_commit NEW_MANAGED NEW_SUBNETS [ALLOW_FILE]
#   ALLOW_FILE lists what the plan removes (addr<TAB>CIDR, subnet<TAB>NET<TAB>TABLE). Anything else disappearing = refuse.
prepare_commit(){
  NEW_MANAGED=$1 NEW_SUBNETS=$2; local allow=${3:-}; PERSIST_DIFF=() PERSIST_CHANGED=0 NM_ADD=() NM_DEL=()
  [[ -n $allow ]] || { allow="$WORK/allow.none"; : >"$allow"; }
  TARGET=$(persist_target)
  if [[ $BACKEND == networkmanager ]]; then
    nm_get | sort -u >"$WORK/nm.before"
    mapfile -t NM_ADD < <(awk -F '\t' -v d="$IFACE" '$1==d {print $2}' "$NEW_MANAGED" | sort -u | grep -Fvxf "$WORK/nm.before" || true)
    mapfile -t NM_DEL < <(awk -F '\t' -v d="$IFACE" '$1==d {print $2}' "$STATE_FILE" "$STATE_VIEW" | sort -u \
      | grep -Fvxf <(awk -F '\t' -v d="$IFACE" '$1==d {print $2}' "$NEW_MANAGED") | grep -Fxf "$WORK/nm.before" || true)
    local a; for a in "${NM_ADD[@]}"; do PERSIST_DIFF+=("+ адрес $a"); done; for a in "${NM_DEL[@]}"; do PERSIST_DIFF+=("- адрес $a"); done
    ((${#NM_ADD[@]} || ${#NM_DEL[@]})) && PERSIST_CHANGED=1
    return 0
  fi
  pyh render --backend "$BACKEND" --managed "$NEW_MANAGED" --subnets "$NEW_SUBNETS" --idmap "$WORK/np-idmap" --iface "$IFACE" >"$WORK/persist.new" || exit 1
  local out rc=0 k v
  out=$(pyh antiloss --backend "$BACKEND" --old "$TARGET" --new "$WORK/persist.new" --idmap "$(idmap_arg)" --allow "$allow") || rc=$?
  local -a lost=()
  while IFS=$'\t' read -r k v; do
    case $k in PLUS) PERSIST_DIFF+=("+ $v");; MINUS) PERSIST_DIFF+=("- $v");; LOST) lost+=("$v");; esac
  done <<<"$out"
  if ((rc)); then
    printf '%s Из %s исчезло бы то, что эта операция не просила убирать:\n' "$I_ERR" "$TARGET" >&2
    printf '    - %s\n' "${lost[@]}" >&2
    die "Отказ (защита от потери конфигурации): новый файл должен быть равен старому ± план. Ничего не изменено. Диагностика: sudo ip-manager check"
  fi
  if [[ ! -e $TARGET ]] || ! cmp -s -- "$WORK/persist.new" "$TARGET"; then
    # an empty overlay that does not exist yet is not worth creating
    if [[ -e $TARGET || ${#PERSIST_DIFF[@]} -gt 0 ]]; then PERSIST_CHANGED=1; fi
  fi
  ((PERSIST_CHANGED)) && validate_candidate "$WORK/persist.new" "$allow"
  return 0
}
show_persist_diff(){
  local l
  if ((${#PERSIST_DIFF[@]})); then
    say "$I_FILE Изменения в постоянной конфигурации ($(persist_desc)):"
    for l in "${PERSIST_DIFF[@]}"; do say "    $l"; done
  else
    say "$I_FILE Постоянная конфигурация ($(persist_desc)): без изменений"
  fi
}
plan_head(){
  say ""; hdr "$I_FIND План$( ((OPT_DRY)) && printf ' (--dry-run: только показ)') — пока ничего не изменено"
  say "  Интерфейс: $IFACE ($(iface_kind "$IFACE"))$( [[ $IFACE != "$DEF_IFACE" ]] && printf ', default route — через %s' "$DEF_IFACE")"
  say "  Backend:   $(persist_desc)"
}
plan_tail(){
  say "$I_SHIELD Не меняется: default route «$(default_route_line)», основной IP $PRIMARY_CIDR, остальные адреса и интерфейсы."
  say "   После изменения это проверяется автоматически; при расхождении — откат."
}

nm_apply(){
  local a
  printf 'nm\t%s\n' "$(paste -sd, "$WORK/nm.before")" >>"$JOURNAL_DIR/rt.tsv" || return 1
  for a in "${NM_DEL[@]}"; do nmcli connection modify uuid "$NM_UUID" -ipv4.addresses "$a" || { warn "nmcli: не удалось убрать $a из профиля"; return 1; }; done
  for a in "${NM_ADD[@]}"; do nmcli connection modify uuid "$NM_UUID" +ipv4.addresses "$a" || { warn "nmcli: не удалось добавить $a в профиль"; return 1; }; done
  # The profile must now be exactly: before − removed + added.
  { grep -Fvxf <(printf '%s\n' "${NM_DEL[@]}") "$WORK/nm.before" || true; printf '%s\n' "${NM_ADD[@]}"; } | grep . | sort -u >"$WORK/nm.expect" || true
  nm_get | sort -u >"$WORK/nm.after"
  cmp -s -- "$WORK/nm.expect" "$WORK/nm.after" || { warn "NetworkManager: ipv4.addresses профиля не совпадает с ожидаемым после изменения"; return 1; }
  nmcli connection verify uuid "$NM_UUID" >/dev/null 2>&1 || true
}
persist_apply(){
  # Called in an `if !` context: set -e is off here, so every step is checked explicitly.
  ((PERSIST_CHANGED || ${#EXTRA_RM[@]})) || return 0
  if [[ $BACKEND == networkmanager ]]; then nm_apply; return; fi
  local f mode=600; [[ $BACKEND == networkd ]] && mode=644
  if ((PERSIST_CHANGED)); then
    tx_track "$TARGET" || return 1
    backup_file "$TARGET" || warn "Резервная копия $TARGET в $BACKUP_DIR не создана (продолжаю: откат возможен из журнала)"
    atomic_install "$WORK/persist.new" "$TARGET" "$mode" || return 1
  fi
  for f in "${EXTRA_RM[@]}"; do tx_track "$f" && rm -f -- "$f" || return 1; done
  case $BACKEND in
    netplan)
      # Already validated in a temp root; the live generate keeps /run in sync so a networkd restart keeps the IPs.
      netplan_gen >"$WORK/netplan.err" 2>&1 || { cat "$WORK/netplan.err" >&2; return 1; }
      local bad; bad=$(networkd_unreadable); [[ -z $bad ]] || { warn "systemd-networkd не сможет прочитать: $bad"; return 1; };;
    networkd)
      local bad; bad=$(networkd_unreadable); [[ -z $bad ]] || { warn "systemd-networkd не сможет прочитать: $bad"; return 1; };;
    ifupdown) ifquery --list >/dev/null 2>&1 || return 1;;
  esac
  return 0
}

# Usage: apply_change OP   (uses NEW_MANAGED NEW_SUBNETS RT_ADD RT_DEL RUP RDOWN EXTRA_RM prepared by the caller)
apply_change(){
  local op=$1 a r s g t p m out
  snapshot_net "$WORK/snap.before"
  printf '%s\n' "${RT_ADD[@]}" | grep . >"$WORK/rt.adds" || true
  printf '%s\n' "${RT_DEL[@]}" | grep . >"$WORK/rt.dels" || true
  tx_begin "$op"
  {
    for a in "${RT_ADD[@]}"; do printf 'addr-add\t%s\n' "$a"; done
    for a in "${RT_DEL[@]}"; do printf 'addr-del\t%s\n' "$a"; done
    for r in "${RUP[@]}"; do printf 'rt-up\t%s\n' "$r"; done
    for r in "${RDOWN[@]}"; do printf 'rt-down\t%s\n' "$r"; done
  } >>"$JOURNAL_DIR/rt.tsv"
  sync -- "$JOURNAL_DIR/rt.tsv" 2>/dev/null || true
  tx_track "$STATE_FILE" && tx_track "$SUBNETS_FILE" || tx_fail "Не удалось записать журнал операции (диск заполнен?)."
  backup_file "$STATE_FILE" || true; backup_file "$SUBNETS_FILE" || true
  cmp -s -- "$NEW_MANAGED" "$STATE_FILE" || atomic_install "$NEW_MANAGED" "$STATE_FILE" 600 || tx_fail "Не удалось записать state."
  cmp -s -- "$NEW_SUBNETS" "$SUBNETS_FILE" || atomic_install "$NEW_SUBNETS" "$SUBNETS_FILE" 600 || tx_fail "Не удалось записать список подсетей."
  if ! persist_apply; then tx_fail "Запись постоянной конфигурации не прошла."; fi
  fault persist || tx_fail "Сбой после записи конфигурации (тест)."
  # Runtime is changed only after the persistent config is in place and validated; no network-wide reload.
  for a in "${RT_ADD[@]}"; do
    fault runtime-add || tx_fail "Не удалось назначить $a (тест)."
    ip address add "$a" dev "$IFACE" || tx_fail "Не удалось назначить $a."
  done
  for r in "${RUP[@]}"; do IFS=$'\t' read -r s g t p m <<<"$r"
    subnet_runtime_up "$IFACE" "$s" "$g" "$t" "$p" "$m" || tx_fail "Не удалось применить маршрут/правило для $s."
  done
  for a in "${RT_DEL[@]}"; do ip address del "$a" dev "$IFACE" || tx_fail "Не удалось снять $a."; done
  for r in "${RDOWN[@]}"; do IFS=$'\t' read -r s g t p m <<<"$r"; subnet_runtime_down "$IFACE" "$s" "$t" "$p" "$m"; done
  fault runtime || tx_fail "Сбой после изменения runtime (тест)."
  # Did anything that worked before change? If so — roll back.
  snapshot_net "$WORK/snap.after"
  if ! out=$(pyh snapcmp --before "$WORK/snap.before" --after "$WORK/snap.after" --adds "$WORK/rt.adds" --dels "$WORK/rt.dels" --iface "$IFACE" --scope "$DEF_IFACE") || ! fault verify; then
    [[ -z ${out:-} ]] || printf '  %s\n' "$out" >&2
    tx_fail "Проверка после изменения не прошла: сеть отличается от ожидаемой."
  fi
  tx_commit
  load_view   # the views below (verify, menu) must see the committed state
  say "$I_OK Проверка после изменения: default route, исходящий адрес, остальные адреса и шлюз — как были."
}

P_ADD=() P_ADOPT=() P_NOOP=() P_SKIP=() P_ROUTE=() P_WARN=() P_NET=() P_SUBNET=() P_DEL=() P_ROUTEDEL=()
read_plan(){
  local line k rest
  P_ADD=() P_ADOPT=() P_NOOP=() P_SKIP=() P_ROUTE=() P_WARN=() P_NET=() P_SUBNET=() P_DEL=() P_ROUTEDEL=()
  while IFS= read -r line; do
    [[ -n $line ]] || continue; k=${line%%$'\t'*}; rest=${line#*$'\t'}
    case $k in
      ADD) P_ADD+=("$rest");; ADOPT) P_ADOPT+=("$rest");; NOOP) P_NOOP+=("$rest");; SKIP) P_SKIP+=("$rest");;
      ROUTE) P_ROUTE+=("$rest");; WARN) P_WARN+=("$rest");; NET) P_NET+=("$rest");; SUBNET) P_SUBNET+=("$rest");;
      DEL) P_DEL+=("$rest");; ROUTEDEL) P_ROUTEDEL+=("$rest");;
    esac
  done <<<"$1"
}
print_list(){ local x; for x in "$@"; do say "    $x"; done; }

# ---------------------------------------------------------------------------
# Add / delete addresses
# ---------------------------------------------------------------------------
# Usage: do_add [planner options] -- token...
do_add(){
  local out; out=$(pyip plan_add "$@") || exit 1
  read_plan "$out"
  local w a ip n gw src pfx new
  # Duplicate address detection: somebody else on the segment already answers for this IP -> never take it.
  if ((${#P_ADD[@]})) && ((!OPT_NOARP)); then
    local -a dups=() keep=(); mapfile -t dups < <(dad_check "${P_ADD[@]%/*}")
    if ((${#dups[@]})); then
      for a in "${P_ADD[@]}"; do
        if printf '%s\n' "${dups[@]}" | grep -Fqx "${a%/*}"; then P_SKIP+=("${a%/*}"$'\t'"уже отвечает в сети с другого устройства (ARP) — занят")
        else keep+=("$a"); fi
      done
      P_ADD=("${keep[@]}")
    fi
  fi

  local ns="$WORK/new.managed" nsub="$WORK/new.subnets"
  cp -- "$STATE_VIEW" "$ns"; for a in "${P_ADD[@]}" "${P_ADOPT[@]}"; do printf '%s\t%s\n' "$IFACE" "$a" >>"$ns"; done; sort -u -o "$ns" "$ns"
  cp -- "$SUBNETS_FILE" "$nsub"; for a in "${P_SUBNET[@]}"; do printf '%s\n' "$a" >>"$nsub"; done
  prepare_commit "$ns" "$nsub"

  plan_head
  for n in "${P_NET[@]}"; do
    IFS=$'\t' read -r n gw src pfx new <<<"$n"
    say "  Подсеть:   $n$( ((new)) && printf ' — будет зарегистрирована' || printf ' (зарегистрирована)')"
    case $src in
      default) say "  Шлюз:      $gw — первый адрес подсети (по умолчанию). Серверу не назначается. Другой: --gw IP, без шлюза: --no-gw";;
      none) say "  Шлюз:      не задан (--no-gw): ни один адрес подсети не защищён как шлюз";;
      *) say "  Шлюз:      ${gw/#-/не задан}$( [[ $gw != - ]] && printf ' — серверу не назначается')";;
    esac
    if [[ $pfx == 32 ]]; then say "  Маска:     /32 на каждый адрес (маршрут подсети не создаётся; настоящая маска /${n#*/}: --prefix subnet)"
    else say "  Маска:     /${n#*/} (маска подсети)"; fi
  done
  for w in "${P_WARN[@]}"; do say "  $I_WARN $w"; done
  if ((${#SYNC_NOTES[@]})); then say "$I_SYNC Сверка state с конфигурацией:"; show_sync_notes; fi
  say ""
  if ((${#P_ADD[@]})); then say "$I_ADD Будут добавлены на $IFACE (${#P_ADD[@]}):"; print_list "${P_ADD[@]}"; fi
  if ((${#P_ADOPT[@]})); then
    say "$I_PIN Уже есть на $IFACE — берём под управление и закрепляем в конфигурации, runtime не трогаем (${#P_ADOPT[@]}):"; print_list "${P_ADOPT[@]}"
    say "    (маска остаётся такой, какая сейчас в runtime)"
  fi
  if ((${#P_NOOP[@]})); then say "$I_OK Уже под управлением IP Manager — без изменений (${#P_NOOP[@]}):"; print_list "${P_NOOP[@]}"; fi
  if ((${#P_SKIP[@]})); then
    say "$I_SKIP Пропущены (${#P_SKIP[@]}):"
    for a in "${P_SKIP[@]}"; do IFS=$'\t' read -r ip w <<<"$a"; printf '    %-16s %s\n' "$ip" "$w"; done
  fi
  if ((${#P_ROUTE[@]})); then say "$I_ROUTE Появятся маршруты:"; print_list "${P_ROUTE[@]}"
  else say "$I_ROUTE Новых маршрутов не появится."; fi
  show_persist_diff
  plan_tail; say ""

  if ((!${#P_ADD[@]} && !${#P_ADOPT[@]} && !${#P_SUBNET[@]})); then
    say "Нечего добавлять."
    if view_dirty || ((PERSIST_CHANGED)); then say "Есть расхождения state/конфигурации (см. выше) — исправить: sudo ip-manager repair"; fi
    return 0
  fi
  if ((OPT_DRY)); then say "$I_EYE --dry-run: ничего не изменено."; return 0; fi
  confirm || { say "Отменено."; return 0; }
  if needs_promote "${P_ADD[@]}"; then ensure_promote; fi

  RT_ADD=("${P_ADD[@]}") RT_DEL=() RUP=() RDOWN=() EXTRA_RM=()
  apply_change add
  for a in "${P_ADD[@]}"; do log_event "ADD $a $IFACE SUCCESS"; done
  for a in "${P_ADOPT[@]}"; do log_event "ADOPT $a $IFACE SUCCESS"; done
  for a in "${P_SUBNET[@]}"; do log_event "SUBNET ADD ${a//$'\t'/ }"; done
  say "$I_OK Готово. Сеть целиком не перезапускалась."
  if ((${#P_ADD[@]})) && ((!OPT_NOARP)); then garp_announce "${P_ADD[@]}"; fi
  if ((!OPT_NOVERIFY)) && ((${#P_ADD[@]} + ${#P_ADOPT[@]})); then verify_list "${P_ADD[@]}" "${P_ADOPT[@]}"; fi
}

# Usage: do_delete BLOCK(0|1) token...
do_delete(){
  local block=$1; shift
  local out; out=$(pyip plan_del -- "$@") || exit 1
  read_plan "$out"
  local a ns="$WORK/new.managed" allow="$WORK/allow.del"; cp -- "$STATE_VIEW" "$ns"; : >"$allow"
  for a in "${P_DEL[@]}"; do
    awk -F '\t' -v d="$IFACE" -v a="$a" '!( $1==d && $2==a )' "$ns" >"$ns.x"; mv -- "$ns.x" "$ns"
    printf 'addr\t%s\n' "$a" >>"$allow"
  done
  prepare_commit "$ns" "$SUBNETS_FILE" "$allow"
  local -a present=() absent=()
  for a in "${P_DEL[@]}"; do
    if ip -o -4 addr show dev "$IFACE" | awk '{print $4}' | grep -Fqx "$a"; then present+=("$a"); else absent+=("$a"); fi
  done

  plan_head
  if ((${#SYNC_NOTES[@]})); then say "$I_SYNC Сверка state с конфигурацией:"; show_sync_notes; fi
  say ""; say "$I_DEL Будут удалены с $IFACE (${#P_DEL[@]}):"; print_list "${P_DEL[@]}"
  ((${#absent[@]})) && say "    (в runtime уже отсутствуют: ${absent[*]})"
  ((block)) && say "  $I_BLOCK …и помечены как заблокированные (не будут выдаваться при случайном выборе)."
  if ((${#P_ROUTEDEL[@]})); then say "$I_ROUTE Исчезнут маршруты:"; print_list "${P_ROUTEDEL[@]}"; fi
  show_persist_diff
  plan_tail; say ""
  if ((OPT_DRY)); then say "$I_EYE --dry-run: ничего не изменено."; return 0; fi
  confirm || { say "Отменено."; return 0; }
  if needs_promote "${P_DEL[@]}"; then ensure_promote; fi

  RT_ADD=() RT_DEL=("${present[@]}") RUP=() RDOWN=() EXTRA_RM=()
  apply_change del
  for a in "${P_DEL[@]}"; do log_event "DELETE $a $IFACE SUCCESS"; done
  if ((block)); then mark_blocked "${P_DEL[@]%/*}"; fi
  say "$I_OK Готово. Основной IP, gateway и чужие адреса не изменялись."
}

mark_blocked(){
  local ip
  for ip in "$@"; do
    is_blocked "$ip" && continue
    printf '%s\t%(%F)T\n' "$ip" -1 >>"$BLOCKED_FILE"; log_event "BLOCK $ip"
  done
}

do_block(){
  local out; out=$(pyip expand -- "$@") || exit 1
  local -a ips=(); mapfile -t ips <<<"$out"
  mark_blocked "${ips[@]}"
  say "$I_BLOCK Помечены как заблокированные: ${#ips[@]}. Назначенные адреса не снимались — удалите их отдельно, если нужно."
}

do_unblock(){
  local out ip; out=$(pyip expand -- "$@") || exit 1
  local -a ips=(); mapfile -t ips <<<"$out"
  local tmp="$WORK/blocked.new"; cp -- "$BLOCKED_FILE" "$tmp"
  for ip in "${ips[@]}"; do awk -F '\t' -v ip="$ip" '$1!=ip' "$tmp" >"$tmp.x"; mv -- "$tmp.x" "$tmp"; log_event "UNBLOCK $ip"; done
  atomic_install "$tmp" "$BLOCKED_FILE" 600 || die "Не удалось записать $BLOCKED_FILE."
  say "$I_OK Сняты с блокировки: ${#ips[@]}."
}

show_blocked(){
  if [[ ! -s $BLOCKED_FILE ]]; then say "Заблокированных IP нет."; return; fi
  say "$I_BLOCK Заблокированные IP (не выдаются при случайном выборе):"
  awk -F '\t' '{printf "  %-18s с %s\n", $1, $2}' "$BLOCKED_FILE"
}

# ---------------------------------------------------------------------------
# Provider subnets (gateway protection + optional policy routing)
# ---------------------------------------------------------------------------
alloc_table(){
  local t
  for ((t=100; t<=250; t++)); do
    awk -F '\t' -v t="$t" '$4==t {f=1} END {exit !f}' "$SUBNETS_FILE" && continue
    [[ -z $(ip -4 route show table "$t" 2>/dev/null) ]] || continue
    grep -Eq "lookup $t( |\$)" <<<"$(ip rule show)" && continue
    echo "$t"; return 0
  done
  die "Не найдено свободной таблицы маршрутизации в диапазоне 100–250."
}
# Two consecutive free priorities: P (local destinations stay in main) and P+1 (everything else -> subnet gateway).
alloc_priority(){
  local p=$((1000 + $1)) rules; rules=$(ip rule show)
  while grep -q "^$p:" <<<"$rules" || grep -q "^$((p+1)):" <<<"$rules" || awk -F '\t' -v p="$p" '$5==p || $5==p-1 || $5==p+1 {f=1} END {exit !f}' "$SUBNETS_FILE"; do p=$((p+2)); done
  echo "$p"
}
# The exact rule set of a subnet row comes from one place (the Python helper), for every backend and for runtime.
subnet_rules(){ # iface subnet gw table prio mode -> from<TAB>to|-<TAB>table<TAB>prio
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" >"$WORK/one.subnet"
  pyh rules --subnets "$WORK/one.subnet" --iface "$1" --cidr "$2"
}
subnet_runtime_up(){
  local dev=$1 s=$2 g=$3 t=$4 p=$5 m=${6:-1} f to tb pr
  ip route replace default via "$g" dev "$dev" onlink table "$t" || return 1
  while IFS=$'\t' read -r f to tb pr; do
    [[ -n $f ]] || continue
    if [[ $to == - ]]; then ip rule del from "$f" lookup "$tb" priority "$pr" 2>/dev/null || true; ip rule add from "$f" lookup "$tb" priority "$pr" || return 1
    else ip rule del from "$f" to "$to" lookup "$tb" priority "$pr" 2>/dev/null || true; ip rule add from "$f" to "$to" lookup "$tb" priority "$pr" || return 1; fi
  done < <(subnet_rules "$dev" "$s" "$g" "$t" "$p" "$m")
}
subnet_runtime_down(){
  local dev=$1 s=$2 t=$3 p=$4 m=${5:-1} f to tb pr
  while IFS=$'\t' read -r f to tb pr; do
    [[ -n $f ]] || continue
    if [[ $to == - ]]; then while ip rule del from "$f" lookup "$tb" priority "$pr" 2>/dev/null; do :; done
    else while ip rule del from "$f" to "$to" lookup "$tb" priority "$pr" 2>/dev/null; do :; done; fi
  done < <(subnet_rules "$dev" "$s" "-" "$t" "$p" "$m" 2>/dev/null || true)
  ip route flush table "$t" 2>/dev/null || true
}

# Usage: subnet_add CIDR
subnet_add(){
  local cidr=$1 out k net sgw src pfx routing=0
  local -a args=(--cidr "$cidr"); [[ -n $OPT_GW ]] && args+=(--subnet-gw "$OPT_GW"); ((OPT_NOGW)) && args+=(--no-gw)
  [[ -n $OPT_PREFIX ]] && args+=(--prefix "$OPT_PREFIX"); ((INTERACTIVE)) && args+=(--tty); ((OPT_FORCE)) && args+=(--force)
  out=$(pyip subnet_check "${args[@]}") || exit 1
  IFS=$'\t' read -r k net sgw src pfx < <(grep '^OK' <<<"$out")
  ((OPT_ROUTING)) && routing=2
  local table=- prio=- gwok=1
  if ((routing)); then
    [[ $sgw != - ]] || die "Policy routing (--routing) невозможен без шлюза подсети."
    [[ $BACKEND != networkmanager ]] || die "Policy routing для NetworkManager не поддерживается (нет безопасного способа записать правила). Зарегистрируйте подсеть без --routing."
    table=$(alloc_table); prio=$(alloc_priority "$table")
    gw_reachable "$sgw" || gwok=0
  fi

  plan_head
  say "  Подсеть:   $net — будет зарегистрирована"
  case $src in
    default) say "  Шлюз:      $sgw — первый адрес подсети (по умолчанию). Серверу не назначается. Другой: --gw IP, без шлюза: --no-gw";;
    none) say "  Шлюз:      не задан: ни один адрес подсети не защищён как шлюз";;
    *) say "  Шлюз:      $sgw — серверу не назначается";;
  esac
  if [[ $pfx == 32 ]]; then say "  Маска:     /32 на каждый адрес (маршрут подсети не создаётся)"; else say "  Маска:     /${net#*/} (маска подсети)"; fi
  if ((routing)); then
    say "$I_ROUTE Policy routing: трафик С адресов $net уходит через $sgw (table $table, priority $((prio+1)));"
    say "   к локальным сетям (10/8, 172.16/12, 192.168/16, 100.64/10, 169.254/16 — docker, VLAN) — по-прежнему через main (priority $prio)."
    if ((gwok)); then say "   $I_OK шлюз $sgw отвечает на ARP через $IFACE"
    else say "   $I_ERR шлюз $sgw НЕ отвечает на ARP через $IFACE — с policy routing адреса подсети потеряли бы связь"; fi
  else
    say "$I_ROUTE Policy routing: нет — исходящий трафик идёт через основной gateway ${GATEWAY:-—}, как рекомендует провайдер (включить: --routing)."
  fi

  local nsub="$WORK/new.subnets"
  cp -- "$SUBNETS_FILE" "$nsub"; printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$IFACE" "$net" "$sgw" "$table" "$prio" "$routing" "$pfx" >>"$nsub"
  prepare_commit "$STATE_VIEW" "$nsub"
  show_persist_diff; plan_tail; say ""
  if ((routing && !gwok && !OPT_FORCE)); then die "Шлюз $sgw недоступен — policy routing не включён, ничего не изменено. (Если уверены: --force.)"; fi
  if ((OPT_DRY)); then say "$I_EYE --dry-run: ничего не изменено."; return 0; fi
  confirm || { say "Отменено."; return 0; }

  RT_ADD=() RT_DEL=() RDOWN=() EXTRA_RM=() RUP=()
  ((routing)) && RUP=("$net"$'\t'"$sgw"$'\t'"$table"$'\t'"$prio"$'\t'"$routing")
  apply_change subnet-add
  log_event "SUBNET ADD $net gw=$sgw table=$table prio=$prio routing=$routing prefix=$pfx $IFACE"
  say "$I_OK Готово. Добавить адреса: ip-manager add $net (все рабочие)  или  ip-manager add --random N"
}

subnet_del(){
  local cidr=$1 row cnt s g t p r
  row=$(awk -F '\t' -v d="$IFACE" -v c="$cidr" '$1==d && $2==c' "$SUBNETS_FILE" | head -n1)
  [[ -n $row ]] || die "Подсеть $cidr не зарегистрирована на $IFACE. Список: ip-manager subnet list"
  cnt=$(pyip count_in --cidr "$cidr") || exit 1
  ((cnt==0)) || die "В $cidr ещё $cnt адрес(ов) под управлением IP Manager. Сначала: ip-manager del $cidr"
  IFS=$'\t' read -r _ s g t p r _ <<<"$row"
  local nsub="$WORK/new.subnets" allow="$WORK/allow.del"
  awk -F '\t' -v d="$IFACE" -v c="$cidr" '!($1==d && $2==c)' "$SUBNETS_FILE" >"$nsub"
  printf 'subnet\t%s\t%s\n' "$s" "$t" >"$allow"
  prepare_commit "$STATE_VIEW" "$nsub" "$allow"
  plan_head
  say "$I_DEL Будет удалена регистрация подсети $s (шлюз $g)$( [[ $r == 1 || $r == 2 ]] && printf ' и её policy routing (table %s)' "$t")."
  show_persist_diff; say ""
  if ((OPT_DRY)); then say "$I_EYE --dry-run: ничего не изменено."; return 0; fi
  confirm || { say "Отменено."; return 0; }
  RT_ADD=() RT_DEL=() RUP=() EXTRA_RM=() RDOWN=()
  [[ $r == 1 || $r == 2 ]] && RDOWN=("$s"$'\t'"$g"$'\t'"$t"$'\t'"$p"$'\t'"$r")
  apply_change subnet-del
  log_event "SUBNET DEL $s $IFACE"
  say "$I_OK Готово."
}

subnet_list(){
  if ! awk -F '\t' -v d="$IFACE" '$1==d {f=1} END {exit !f}' "$SUBNETS_FILE"; then say "  нет зарегистрированных подсетей"; return; fi
  pyip stats || true
}

# ---------------------------------------------------------------------------
# repair / forget
# ---------------------------------------------------------------------------
# Re-sync: state <- overlay (lost state), overlay <- state (M4 renamed ids, unpinned), runtime <- overlay (missing addresses).
do_repair(){
  local -a missing=(); local k d c
  while IFS=$'\t' read -r k d c; do if [[ $k == NORT && $d == "$IFACE" ]]; then missing+=("$c"); fi; done \
    < <(pyh reconcile --state "$STATE_VIEW" --items "$WORK/overlay.items" --addrs "$WORK/addrs" --scope "$IFACE")
  prepare_commit "$STATE_VIEW" "$SUBNETS_FILE"
  plan_head
  if ((${#SYNC_NOTES[@]})); then say "$I_SYNC Сверка state с конфигурацией:"; show_sync_notes; fi
  if ((${#missing[@]})); then say "$I_ADD Записаны в конфигурации, но отсутствуют в runtime — будут подняты на $IFACE (${#missing[@]}):"; print_list "${missing[@]}"; fi
  show_persist_diff; plan_tail; say ""
  if ! view_dirty && ((!PERSIST_CHANGED && !${#missing[@]})); then say "$I_OK Всё согласовано: state, постоянная конфигурация и runtime совпадают."; return 0; fi
  if ((OPT_DRY)); then say "$I_EYE --dry-run: ничего не изменено."; return 0; fi
  confirm || { say "Отменено."; return 0; }
  if needs_promote "${missing[@]}"; then ensure_promote; fi
  RT_ADD=("${missing[@]}") RT_DEL=() RUP=() RDOWN=() EXTRA_RM=()
  apply_change repair
  log_event "REPAIR $IFACE SUCCESS"
  say "$I_OK Готово."
}
# State rows of an interface that no longer exists block every write (anti-loss). `forget` drops them explicitly.
do_forget(){
  local dev=$1 a
  if [[ -d /sys/class/net/$dev ]]; then
    # still allowed when netplan no longer describes the interface: its overlay block would break `netplan generate` at boot
    [[ $BACKEND == netplan ]] && ! awk -F '\t' -v d="$dev" '$1=="ID" && $2==d {f=1} END {exit !f}' "$WORK/np-idmap" \
      || die "Интерфейс $dev существует и описан в конфигурации — используйте: ip-manager del --dev $dev …"
  fi
  local -a rows=(); mapfile -t rows < <({ awk -F '\t' -v d="$dev" '$1==d {print $2}' "$STATE_VIEW" "$STATE_FILE"
    awk -F '\t' -v d="$dev" '$1=="addr" && ($2==d || $2 ~ /^\?/ && substr($2, length($2)-length(d)) == "/" d) {print $3}' "$WORK/overlay.items"; } | sort -u)
  ((${#rows[@]})) || awk -F '\t' -v d="$dev" '$1==d {f=1} END {exit !f}' "$SUBNETS_FILE" || die "В state и конфигурации нет записей для интерфейса $dev."
  local ns="$WORK/new.managed" nsub="$WORK/new.subnets" allow="$WORK/allow.del"; : >"$allow"
  awk -F '\t' -v d="$dev" '$1!=d' "$STATE_VIEW" >"$ns"; awk -F '\t' -v d="$dev" '$1!=d' "$SUBNETS_FILE" >"$nsub"
  for a in "${rows[@]}"; do printf 'addr\t%s\n' "$a" >>"$allow"; done
  awk -F '\t' -v d="$dev" '$1==d && $4!="-" {print "subnet\t"$2"\t"$4}' "$SUBNETS_FILE" >>"$allow"
  prepare_commit "$ns" "$nsub" "$allow"
  plan_head
  say "$I_DEL Интерфейс $dev больше не существует или не описан в конфигурации. Его записи будут убраны из state и постоянной конфигурации (${#rows[@]}):"; print_list "${rows[@]}"
  say "    Runtime не меняется."
  show_persist_diff; say ""
  if ((OPT_DRY)); then say "$I_EYE --dry-run: ничего не изменено."; return 0; fi
  confirm || { say "Отменено."; return 0; }
  RT_ADD=() RT_DEL=() RUP=() RDOWN=() EXTRA_RM=()
  apply_change forget
  log_event "FORGET $dev SUCCESS"
  say "$I_OK Готово."
}

# ---------------------------------------------------------------------------
# Views
# ---------------------------------------------------------------------------
# Prints state <-> persistent config <-> runtime mismatches; returns 1 when there are any.
show_reconcile(){
  local k d c bad=0
  while IFS=$'\t' read -r k d c; do
    [[ $k == NORT ]] || continue
    say "  $I_WARN $c ($d): записан в конфигурации, но отсутствует в runtime (поднять: sudo ip-manager repair)"; bad=1
  done < <(pyh reconcile --state "$STATE_VIEW" --items "$WORK/overlay.items" --addrs "$WORK/addrs" --scope "$IFACE")
  if ((${#SYNC_NOTES[@]})); then show_sync_notes; bad=1; fi
  if [[ -e $JOURNAL_DIR ]]; then say "  $I_WARN незавершённая операция: $(journal_desc) (отменить: sudo ip-manager recover)"; bad=1; fi
  return "$bad"
}
show_header(){
  hdr "IP Manager v$VERSION"; say ""
  say "Система:     $OS_NAME $OS_VERSION"; say "Backend:     $(persist_desc)"
  say "Интерфейс:   $IFACE ($(iface_kind "$IFACE"))$( [[ $IFACE != "$DEF_IFACE" ]] && printf ' — выбран через --dev; default route идёт через %s' "$DEF_IFACE")"
  say "Основной IP: $PRIMARY_CIDR"; say "Gateway:     ${GATEWAY:-не указан}"
  say ""; say "$I_NET Подсети провайдера:"; subnet_list
  say ""; say "$I_LIST Дополнительные IP на $IFACE:"
  local n=0 a; while read -r a; do
    [[ -n $a && $a != "$PRIMARY_CIDR" ]] || continue; ((++n))
    if is_managed "$a"; then printf '  %2d. %-22s [IP Manager]\n' "$n" "$a"; else printf '  %2d. %-22s [внешний]\n' "$n" "$a"; fi
  done < <(all_global)
  ((n)) || say "  нет"
  local others; others=$(awk -F '\t' -v d="$IFACE" '$1!=d {print $1}' "$STATE_VIEW" | sort -u | paste -sd' ' -)
  [[ -z $others ]] || say "  (ещё есть адреса IP Manager на: $others — смотреть: ip-manager list --dev IFACE)"
  local rec; rec=$(show_reconcile) || true
  if [[ -n $rec ]]; then say ""; say "$I_WARN Расхождения (state ↔ конфигурация ↔ runtime):"; say "$rec"; fi
  local b; b=$(grep -c . "$BLOCKED_FILE" || true); ((b)) && { say ""; say "$I_BLOCK Заблокированных IP: $b (ip-manager blocked)"; }
  return 0
}

verify_one(){
  local a=$1 ip=${1%/*}; printf '%s\n' "$a"
  if grep -Fqx "$a" <<<"$(ip -o -4 addr show dev "$IFACE" | awk '{print $4}')"; then say "  $I_OK IP назначен локально"; else say "  $I_ERR IP не назначен локально"; fi
  if is_managed "$a"; then
    if awk -F '\t' -v c="$a" '$1=="addr" && $3==c {f=1} END {exit !f}' "$WORK/overlay.items" 2>/dev/null || grep -Fqx "$IFACE"$'\t'"$a" "$STATE_FILE"; then
      say "  $I_OK под управлением IP Manager, записан в постоянную конфигурацию"
    else say "  $I_WARN под управлением IP Manager, но в постоянной конфигурации его нет"; fi
  else say "  ? не управляется IP Manager"; fi
  ((OPT_NOVERIFY)) && return 0
  if command -v curl >/dev/null 2>&1; then
    local out; if out=$(curl --interface "$ip" -4 -fsS --connect-timeout 5 --max-time 10 "$CURL_TEST_URL" 2>/dev/null); then say "  $I_OK исходящее соединение работает (внешний IP: $out)"; else say "  $I_ERR исходящее соединение через source IP не работает"; say "    Возможна проблема маршрутизации/назначения IP у провайдера; IP Manager API провайдера не настраивает."; fi
  else say "  ? curl не установлен — внешний тест пропущен"; fi
}
verify_list(){ local a; for a in "$@"; do verify_one "$a"; done; }
rule_present(){ # priority from to|-
  ip rule show | awk -v p="$1:" -v f="$2" -v t="$3" '$1==p { ok=0; hasto=0
      for (i=2;i<=NF;i++) { if ($i=="from" && $(i+1)==f) ok=1; if ($i=="to") { hasto=1; if ($(i+1)!=t) ok=0 } }
      if ((t=="-") == (hasto==1)) ok=0
      if (ok) found=1 } END {exit !found}'
}
verify_subnets(){
  local s g t p m f to tb pr
  while IFS=$'\t' read -r s g t p m; do
    [[ -n $s ]] || continue
    printf 'Подсеть %s (шлюз %s, table %s)\n' "$s" "$g" "$t"
    while IFS=$'\t' read -r f to tb pr; do
      [[ -n $f ]] || continue
      if rule_present "$pr" "$f" "$to"; then say "  $I_OK правило priority $pr (from $f$( [[ $to != - ]] && printf ' to %s' "$to")) активно"
      else say "  $I_ERR правило priority $pr (from $f$( [[ $to != - ]] && printf ' to %s' "$to")) отсутствует"; fi
    done < <(subnet_rules "$IFACE" "$s" "$g" "$t" "$p" "$m")
    if grep -Fq "default via $g " <<<"$(ip -4 route show table "$t") "; then say "  $I_OK маршрут default via $g в table $t"; else say "  $I_ERR маршрут в table $t отсутствует"; fi
    [[ $m == 1 ]] && say "  $I_WARN старый режим policy routing: трафик с адресов подсети к docker/VLAN тоже уходит через $g. Новый режим: subnet del + subnet add --routing"
  done < <(routed_subnets_for_iface)
  if promote_on; then say "promote_secondaries: $I_OK включён"; else say "promote_secondaries: выключен (нужен только для адресов с маской короче /32)"; fi
  if [[ $BACKEND == netplan || $BACKEND == networkd ]]; then
    local bad; bad=$(networkd_unreadable)
    if [[ -z $bad ]]; then say "конфигурация systemd-networkd: $I_OK читается (IP переживут перезапуск сети)"
    else say "конфигурация systemd-networkd: $I_ERR не читается — после перезапуска сети IP пропадут: ${bad//$'\n'/ }"; fi
  fi
}
# Usage: verify_cmd [ip|range...]
verify_cmd(){
  local -a arr=()
  if (($#)); then
    local out ip c; out=$(pyip expand -- "$@") || exit 1
    while read -r ip; do
      c=$(ip -o -4 addr show dev "$IFACE" | awk -v ip="$ip" '{split($4,x,"/"); if (x[1]==ip) print $4}' | head -n1)
      arr+=("${c:-$ip/32}")
    done <<<"$out"
  else
    mapfile -t arr < <(all_global)
  fi
  hdr "$I_FIND Сверка state ↔ постоянная конфигурация ↔ runtime ($IFACE)"
  local rec; if rec=$(show_reconcile); then say "  $I_OK расхождений нет"; else say "$rec"; fi
  say "  default route: $(default_route_line)"
  say "  исходящий адрес (ip route get 1.1.1.1): $(ip -4 route get 1.1.1.1 2>/dev/null | awk 'NR==1 {for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')"
  say ""; verify_subnets; say ""; verify_list "${arr[@]}"
}

netplan_import_probe(){
  local cidr=$1
  python3 - "$cidr" "$NETPLAN_FILE" "$NETPLAN_TYPE" "$NETPLAN_ID" <<'PYCODE'
import glob, os, sys
try:
    import yaml
except Exception:
    print("ERR\tPyYAML недоступен: невозможно безопасно разобрать Netplan YAML")
    sys.exit(0)
cidr, managed_file, expected_type, expected_id = sys.argv[1:]
hits=[]
for path in sorted(glob.glob('/etc/netplan/*.yaml') + glob.glob('/etc/netplan/*.yml')):
    if os.path.realpath(path) == os.path.realpath(managed_file): continue
    try:
        with open(path, encoding='utf-8') as f: data=yaml.safe_load(f) or {}
    except Exception as e:
        print(f"ERR\tНе удалось разобрать {path}: {e}"); sys.exit(0)
    net=data.get('network') if isinstance(data,dict) else None
    if not isinstance(net,dict): continue
    for typ in ('ethernets','bonds','bridges','vlans'):
        group=net.get(typ)
        if not isinstance(group,dict): continue
        for ident,cfg in group.items():
            if not isinstance(cfg,dict): continue
            addrs=cfg.get('addresses')
            if isinstance(addrs,list) and cidr in [str(x) for x in addrs]: hits.append((path,typ,str(ident),cfg,net,data))
if not hits:
    print("NO\tIP не найден в отдельных Netplan YAML"); sys.exit(0)
if len(hits) != 1:
    print("ERR\tIP объявлен более чем в одном Netplan-источнике"); sys.exit(0)
path,typ,ident,cfg,net,data=hits[0]
if typ != expected_type or ident != expected_id:
    print(f"ERR\tИсточник относится к {typ}/{ident}, ожидался {expected_type}/{expected_id}"); sys.exit(0)
if set(data.keys()) != {'network'}:
    print(f"ERR\t{path} содержит верхнеуровневые параметры кроме network"); sys.exit(0)
if set(net.keys()) != {'version', typ} or net.get('version') != 2:
    print(f"ERR\t{path} содержит дополнительные параметры network"); sys.exit(0)
group=net.get(typ)
if not isinstance(group,dict) or set(group.keys()) != {ident}:
    print(f"ERR\t{path} содержит дополнительные Netplan-интерфейсы"); sys.exit(0)
if set(cfg.keys()) != {'addresses'}:
    print(f"ERR\t{path} содержит настройки кроме addresses"); sys.exit(0)
addrs=cfg.get('addresses')
if not isinstance(addrs,list) or [str(x) for x in addrs] != [cidr]:
    print(f"ERR\t{path} содержит более одного адреса или другой адрес"); sys.exit(0)
print(f"OK\t{path}")
PYCODE
}

# Moves an address from a provider's single-purpose netplan YAML into our overlay. Runtime is not touched.
import_ips(){
  if [[ $BACKEND != netplan ]]; then
    say "Автоматический импорт поддерживается только для однозначных Netplan address-overlay файлов."
    say "Адреса, добавленные вручную через «ip addr add», берутся под управление командой: ip-manager add IP"
    say "Backend $BACKEND не изменён."; return 0
  fi
  local -a candidates=() statuses=() sources=(); local a result status detail i
  while read -r a; do
    [[ $a == "$PRIMARY_CIDR" ]] && continue; is_managed "$a" && continue
    candidates+=("$a"); result=$(netplan_import_probe "$a"); status=${result%%$'\t'*}; detail=${result#*$'\t'}
    statuses+=("$status"); sources+=("$detail")
  done < <(all_global)
  ((${#candidates[@]})) || { say "Нет внешних дополнительных IP для импорта."; return 0; }
  say "Внешние дополнительные IP:"
  for i in "${!candidates[@]}"; do
    if [[ ${statuses[$i]} == OK ]]; then
      printf '[%d] %-22s %s можно импортировать\n    источник: %s\n' "$((i+1))" "${candidates[$i]}" "$I_OK" "${sources[$i]}"
    else
      printf '[%d] %-22s %s автоимпорт запрещён\n    причина: %s\n' "$((i+1))" "${candidates[$i]}" "$I_ERR" "${sources[$i]}"
    fi
  done
  say "(Адрес, которого нет ни в одном YAML — добавлен вручную через «ip addr add» — берётся под управление командой: ip-manager add IP)"
  say ""; local line x idx
  read -r -p "Какие IP импортировать? Номера через пробел (Enter — отмена): " line || true
  [[ -n $line ]] || { say "Отменено."; return 0; }
  local -a nums=() chosen=() chosen_sources=(); declare -A seen=(); IFS=' ' read -r -a nums <<<"$line"
  for x in "${nums[@]}"; do
    [[ $x =~ ^[0-9]+$ ]] || die "Некорректный номер: $x"; idx=$((x-1)); ((idx>=0 && idx<${#candidates[@]})) || die "Нет пункта $x"
    [[ -z ${seen[$idx]+x} ]] || continue; seen[$idx]=1
    [[ ${statuses[$idx]} == OK ]] || die "${candidates[$idx]} нельзя импортировать автоматически: ${sources[$idx]}"
    chosen+=("${candidates[$idx]}"); chosen_sources+=("${sources[$idx]}")
  done
  ((${#chosen[@]})) || return 0

  local ns="$WORK/new.managed" backup_dir src
  cp -- "$STATE_VIEW" "$ns"; for a in "${chosen[@]}"; do printf '%s\t%s\n' "$IFACE" "$a" >>"$ns"; done; sort -u -o "$ns" "$ns"
  # Validation root = our new overlay WITHOUT the source files: generated addresses must stay exactly the same.
  NP_EXCLUDE=("${chosen_sources[@]}")
  prepare_commit "$ns" "$SUBNETS_FILE"
  plan_head
  say "$I_IN Будут переданы под управление IP Manager:"
  for i in "${!chosen[@]}"; do printf '    %s\n      %s → %s\n' "${chosen[$i]}" "${chosen_sources[$i]}" "$NETPLAN_FILE"; done
  show_persist_diff; plan_tail
  say "   Runtime IP, primary IP, gateway, DNS, bond/VLAN и маршруты не изменяются."; say ""
  confirm || { say "Отменено."; return 0; }
  backup_dir="$BACKUP_DIR/import-$(date +%Y%m%d%H%M%S)-$$"; mkdir -p "$backup_dir"
  for src in "${chosen_sources[@]}"; do
    cp -a -- "$src" "$backup_dir/" && cmp -s -- "$src" "$backup_dir/$(basename "$src")" || die "Не удалось сохранить копию $src в $backup_dir. Ничего не изменено."
  done
  for i in "${!chosen[@]}"; do
    result=$(netplan_import_probe "${chosen[$i]}")
    [[ ${result%%$'\t'*} == OK && ${result#*$'\t'} == "${chosen_sources[$i]}" ]] || die "Источник ${chosen[$i]} изменился после анализа. Ничего не изменено."
  done
  RT_ADD=() RT_DEL=() RUP=() RDOWN=() EXTRA_RM=("${chosen_sources[@]}")
  apply_change import
  for a in "${chosen[@]}"; do log_event "IMPORT $a $IFACE SUCCESS"; done
  say ""; say "$I_OK Импорт завершён: исходные YAML сохранены в $backup_dir, адреса записаны в $NETPLAN_FILE, runtime-сеть не перезапускалась."; say ""
  verify_list "${chosen[@]}"
}

diagnostics(){
  say "=== IP Manager diagnostics ==="; date -Is; say "Version: $VERSION"; say "OS: $OS_NAME $OS_VERSION"; say "Backend: $BACKEND"; say "Interface: $IFACE ($(iface_kind "$IFACE")); default route via $DEF_IFACE"; say "Primary IPv4: $PRIMARY_CIDR"; say "Gateway: ${GATEWAY:-none}"; say "Netplan type/id: ${NETPLAN_TYPE:-n/a}/${NETPLAN_ID:-n/a}"; say "NM UUID: ${NM_UUID:-n/a}"; say "networkd file: ${NETWORKD_FILE:-n/a}"; say "Persistent target: $(persist_target)"
  say "arping (iputils): $(have_arping && echo yes || echo no)"
  say "promote_secondaries: all=$(cat /proc/sys/net/ipv4/conf/all/promote_secondaries 2>/dev/null || echo ?) $IFACE=$(cat "/proc/sys/net/ipv4/conf/$IFACE/promote_secondaries" 2>/dev/null || echo ?)"
  say ""; say "--- ip -4 addr ---"; ip -4 addr show; say ""; say "--- ip -4 route ---"; ip -4 route show
  say ""; say "--- ip rule ---"; ip rule show
  local s g t p m; while IFS=$'\t' read -r s g t p m; do [[ -n $s ]] || continue; say ""; say "--- table $t ($s) ---"; ip -4 route show table "$t"; done < <(routed_subnets_for_iface)
  say ""; say "--- Подсети (subnets.tsv) ---"; cat "$SUBNETS_FILE"
  say ""; say "--- State (managed.tsv) ---"; cat "$STATE_FILE"
  say ""; say "--- Постоянная конфигурация: разбор ---"; cat "$WORK/overlay.items" 2>/dev/null || true
  say ""; say "--- Сверка ---"; show_reconcile || true
  say ""; say "--- System IP ($IFACE) ---"; local a; while read -r a; do is_managed "$a" || echo "$a"; done < <(all_global)
  say ""; say "--- Заблокированные ---"; cat "$BLOCKED_FILE"
  say ""; say "--- Services ---"; for a in systemd-networkd NetworkManager; do printf '%s: ' "$a"; systemctl is-active "$a" 2>/dev/null || true; done
  if [[ $BACKEND == netplan ]]; then say ""; say "--- /run/systemd/network ---"; ls -l /run/systemd/network/ 2>/dev/null || true; fi
  local bad; bad=$(networkd_unreadable); say "Не читается systemd-network: ${bad:-нет}"
  if [[ $BACKEND == netplan ]]; then say ""; say "--- netplan get (network config; проверьте перед публикацией) ---"; netplan get 2>/dev/null || true; fi
}

show_version(){ say "IP Manager v$VERSION"; }

self_update(){
  require_root; take_lock
  need curl
  local tmp remote_version
  tmp=$(mktemp)
  say "Проверяю обновления IP Manager..."
  if ! curl -fL --retry 3 --connect-timeout 10 --max-time 60 -o "$tmp" "$RAW_BASE/ip-manager.sh"; then
    rm -f "$tmp"
    die "Не удалось скачать новую версию из GitHub. Текущая установка не изменена."
  fi
  if ! bash -n "$tmp"; then
    rm -f "$tmp"
    die "Скачанный файл не прошёл bash -n. Текущая установка не изменена."
  fi
  remote_version=$(sed -n 's/^VERSION="\([^"]*\)"/\1/p' "$tmp" | head -n1)
  [[ -n $remote_version ]] || { rm -f "$tmp"; die "Не удалось определить версию скачанного файла."; }
  if [[ $remote_version == "$VERSION" ]]; then
    rm -f "$tmp"
    say "Уже установлена актуальная версия: v$VERSION"
    return 0
  fi
  # raw.githubusercontent may serve a stale (older) file from cache: never downgrade silently.
  if [[ $(printf '%s\n%s\n' "$remote_version" "$VERSION" | sort -V | tail -n1) == "$VERSION" ]]; then
    rm -f "$tmp"
    die "На GitHub версия v$remote_version — ниже установленной v$VERSION (вероятно, кэш CDN). Откат версии не выполняется; повторите позже или установите по SHA коммита (см. README)."
  fi
  install -m 755 "$tmp" /usr/local/sbin/ip-manager.new
  mv -f /usr/local/sbin/ip-manager.new /usr/local/sbin/ip-manager
  rm -f "$tmp"
  log_event "UPDATE $VERSION -> $remote_version SUCCESS"
  say "$I_OK IP Manager обновлён: v$VERSION → v$remote_version"
  say "Запустите снова: sudo ip-manager"
}

self_uninstall(){
  require_root; take_lock
  say "Удаление IP Manager"
  say ""
  if [[ -s $STATE_FILE || -s $SUBNETS_FILE ]]; then
    say "Сейчас IP Manager управляет следующими адресами и подсетями:"
    cat "$STATE_FILE" "$SUBNETS_FILE"
    say ""
    warn "Удаление программы НЕ снимет эти IP/маршруты и НЕ удалит persistent network-конфигурацию."
    warn "Это сделано специально, чтобы рабочие IP не исчезли после uninstall/reboot."
    say "Если IP больше не нужны, сначала удалите их (ip-manager del …, ip-manager subnet del …)."
    say ""
  fi
  confirm "Удалить только программу /usr/local/sbin/ip-manager? [y/N]: " || { say "Отменено."; return 0; }
  rm -f /usr/local/sbin/ip-manager
  log_event "UNINSTALL BINARY SUCCESS"
  say "IP Manager удалён. State, лог и managed network-конфигурация оставлены на месте."
}

# ---------------------------------------------------------------------------
# Interactive menu: every item builds an ordinary CLI command and runs it through dispatch()
# in a subshell — exactly the code path of `ip-manager <command>`; an error returns to the menu.
# ---------------------------------------------------------------------------
run_sub(){ ( IN_SUB=1; trap on_exit EXIT; dispatch "$@" ) || true; }
read_tokens(){ local line; read -r -p "$1" line || true; TOKENS=(); IFS=' ' read -r -a TOKENS <<<"$line"; }
is_net_token(){ [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; }
# Asks for gateway/mask of a new subnet; appends the resulting CLI flags to MENU_ARGS.
menu_subnet_opts(){
  local cidr=$1 info k net first g
  info=$(pyip subnet_info --cidr "$cidr" 2>/dev/null) || return 0
  IFS=$'\t' read -r k net first <<<"$info"
  [[ $k == NEW ]] || return 0
  if [[ $first != - ]]; then
    read -r -p "Шлюз подсети $net [$first] (Enter — принять, «-» — шлюза нет): " g || true
    case ${g:-} in "") MENU_ARGS+=(--gw "$first");; -) MENU_ARGS+=(--no-gw);; *) MENU_ARGS+=(--gw "$g");; esac
  fi
  read -r -p "Маска адресов: Enter — /32 (безопасно, как у floating IP), s — маска подсети /${net#*/}: " g || true
  [[ ${g:-} =~ ^[sSыЫ]$ ]] && MENU_ARGS+=(--prefix subnet)
  return 0
}
menu_add(){
  local dry=$1 t; MENU_ARGS=()
  say "Что можно ввести (через пробел):"
  say "  84.32.223.186            один адрес"
  say "  84.32.223.186-190        диапазон"
  say "  84.32.223.184/29         подсеть целиком: все рабочие адреса, без сети/шлюза/broadcast"
  read_tokens "IP, диапазоны или подсеть: "; ((${#TOKENS[@]})) || return 0
  for t in "${TOKENS[@]}"; do if is_net_token "$t"; then menu_subnet_opts "$t"; fi; done
  ((dry)) && MENU_ARGS+=(--dry-run)
  run_sub add "${MENU_ARGS[@]}" -- "${TOKENS[@]}"
}
menu_random(){
  local n from=""; local -a subs=()
  mapfile -t subs < <(awk -F '\t' -v d="$IFACE" '$1==d {print $2}' "$SUBNETS_FILE")
  ((${#subs[@]})) || { say "Сначала зарегистрируйте подсеть (пункт «Подсети провайдера») или добавьте её целиком (пункт «Добавить»)."; return 0; }
  if ((${#subs[@]}==1)); then from=${subs[0]}; say "Подсеть: $from"
  else
    say "Зарегистрированные подсети: ${subs[*]}"
    read -r -p "Из какой подсети: " from || true; [[ -n $from ]] || return 0
  fi
  read -r -p "Сколько адресов добавить: " n || true; [[ $n =~ ^[0-9]+$ ]] || { say "Нужно число."; return 0; }
  run_sub add --random "$n" --from "$from"
}
menu_delete(){
  local -a sel=(); mapfile -t sel < <(managed_for_iface)
  ((${#sel[@]})) || { say "Нет IP под управлением IP Manager."; return 0; }
  local i; for i in "${!sel[@]}"; do printf '[%d] %s\n' "$((i+1))" "${sel[$i]}"; done
  read_tokens "Какие IP удалить? Номера через пробел: "; ((${#TOKENS[@]})) || return 0
  local -a del=(); local x
  for x in "${TOKENS[@]}"; do
    [[ $x =~ ^[0-9]+$ ]] && ((x>=1 && x<=${#sel[@]})) || { say "Нет пункта $x"; return 0; }
    del+=("${sel[$((x-1))]%/*}")
  done
  local -a extra=(); confirm "Пометить их как заблокированные (не выдавать при случайном выборе)? [y/N]: " && extra+=(--blocked)
  run_sub del "${extra[@]}" -- "${del[@]}"
}
menu_subnets(){
  say "$I_NET Подсети провайдера на $IFACE:"; subnet_list; say ""
  say "1) Зарегистрировать подсеть (без добавления адресов)"; say "2) Удалить регистрацию"; say "0) Назад"
  local c cidr; read -r -p "Выберите: " c || return 0
  case $c in
    1) read -r -p "Подсеть (например 84.32.223.184/29): " cidr || true; [[ -n $cidr ]] || return 0
       MENU_ARGS=(); menu_subnet_opts "$cidr"
       if printf '%s\n' "${MENU_ARGS[@]}" | grep -Fqx -- --gw; then
         confirm "Включить policy routing (ответы с этих IP — через шлюз подсети)? Обычно НЕ нужно [y/N]: " && MENU_ARGS+=(--routing)
       fi
       run_sub subnet add "$cidr" "${MENU_ARGS[@]}";;
    2) read -r -p "Подсеть: " cidr || true; [[ -n $cidr ]] || return 0; run_sub subnet del "$cidr";;
  esac
  return 0
}
menu_blocked(){
  show_blocked; [[ -s $BLOCKED_FILE ]] || return 0
  read_tokens "Какие IP снять с блокировки (Enter — ничего): "; ((${#TOKENS[@]})) || return 0
  run_sub unblock "${TOKENS[@]}"
}

menu(){
  local c
  while true; do
    clear 2>/dev/null || true
    run_sub list
    load_view 2>/dev/null || true
    say ""
    hdr "Что сделать?"
    say " 1) $I_LIST Показать IP"
    say " 2) $I_ADD Добавить IP / диапазон / подсеть"
    say " 3) $I_DICE Добавить случайные IP из подсети"
    say " 4) $I_DEL Удалить IP"
    say " 5) $I_NET Подсети провайдера"
    say " 6) $I_FIND Проверить (сверка и связь)"
    say " 7) $I_EYE Предпросмотр добавления (dry-run, без изменений)"
    say " 8) $I_BLOCK Заблокированные IP"
    say " 9) $I_IN Импортировать IP из YAML провайдера"
    say "10) $I_DIAG Диагностика"
    say "11) $I_TOOL Починить расхождения (repair)"
    say "12) $I_UP Обновить IP Manager"
    say "13) $I_TRASH Удалить IP Manager"
    say " 0) $I_EXIT Выход"
    read -r -p "Выберите действие: " c || exit 0
    case $c in
      1) : ;; 2) menu_add 0;; 3) menu_random;; 4) menu_delete;; 5) menu_subnets;; 6) run_sub check;;
      7) menu_add 1;; 8) menu_blocked;; 9) run_sub import;; 10) run_sub diag;; 11) run_sub repair;;
      12) self_update; exit 0;; 13) self_uninstall; exit 0;; 0) exit 0;;
      *) say "Неизвестный пункт.";;
    esac
    say ""; read -r -p "Enter — продолжить..." _ || exit 0
  done
}

usage(){
  cat <<'U'
Использование: sudo ip-manager [команда] [параметры]

Без команды (в терминале) — интерактивное меню.

Адреса:
  add IP|IP/NN|RANGE|SUBNET ...     добавить адреса. RANGE: 1.2.3.10-20 или 1.2.3.10-1.2.3.20
                                    SUBNET (84.32.223.184/29, адрес сети) — все рабочие адреса подсети:
                                    адрес сети, broadcast и шлюз исключаются, подсеть регистрируется
      --gw IP | --no-gw             шлюз новой подсети (по умолчанию первый адрес; без терминала
                                    или с --yes нужно указать явно)
      --prefix 32|subnet            маска адресов подсети: /32 (по умолчанию) или маска подсети
  add --random N [--from SUBNET]    N случайных свободных адресов из зарегистрированной подсети
  del IP|RANGE|SUBNET ... [--blocked]
                                    удалить адреса IP Manager; SUBNET — все из подсети;
                                    --blocked — пометить удалённые как заблокированные
  list                              адреса, подсети, расхождения
  check [IP|RANGE ...]              сверка state ↔ конфигурация ↔ runtime, проверка адресов

Подсети провайдера:
  subnet add SUBNET [--gw IP|--no-gw] [--prefix 32|subnet] [--routing]
                                    зарегистрировать подсеть (защита шлюза/сети/broadcast);
                                    --routing — policy routing через шлюз подсети (по умолчанию выключен)
  subnet del SUBNET                 удалить регистрацию (адресов из подсети быть не должно)
  subnet list

Блокировки (для ротации):
  blocked | block IP|RANGE ... | unblock IP|RANGE ...

Обслуживание:
  repair                            привести state, постоянную конфигурацию и runtime к согласию
  recover                           отменить операцию, прерванную на полпути
  forget IFACE                      убрать записи интерфейса, которого больше нет
  import                            перенести адрес из одноцелевого YAML провайдера (netplan)
  diag | version | update | uninstall | help

Общие параметры:
  --dry-run, -n                     показать план и ничего не менять
  --dev IFACE                       работать с этим интерфейсом (по умолчанию — интерфейс default route)
  -y, --yes                         не спрашивать подтверждение
  --force                           разрешить маску шире /24, адреса на .0/.255 вне подсетей,
                                    policy routing при молчащем шлюзе
  --no-arp                          не проверять занятость адреса по ARP и не слать gratuitous ARP
  --no-verify                       не проверять исходящее соединение новых адресов (curl)
  NO_COLOR=1                        вывод без emoji (так же — при выводе не в терминал)
U
}

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
POS=() OPT_RANDOM="" OPT_FROM="" OPT_GW="" OPT_NOGW=0 OPT_ROUTING=0 OPT_BLOCKED=0 OPT_DRY=0 OPT_DEV="" OPT_FORCE=0 OPT_PREFIX="" OPT_NOARP=0 OPT_NOVERIFY=0
parse_args(){
  POS=() OPT_RANDOM="" OPT_FROM="" OPT_GW="" OPT_NOGW=0 OPT_ROUTING=0 OPT_BLOCKED=0 OPT_DRY=0 OPT_DEV="" OPT_FORCE=0 OPT_PREFIX="" OPT_NOARP=0 OPT_NOVERIFY=0
  while (($#)); do
    case $1 in
      -y|--yes) ASSUME_YES=1;;
      -n|--dry-run) OPT_DRY=1;;
      --random) (($#>=2)) || die "--random: укажите количество"; OPT_RANDOM=$2; shift;;
      --from) (($#>=2)) || die "--from: укажите подсеть"; OPT_FROM=$2; shift;;
      --gw|--gateway) (($#>=2)) || die "--gw: укажите шлюз"; OPT_GW=$2; shift;;
      --no-gw|--no-gateway) OPT_NOGW=1;;
      --prefix) (($#>=2)) || die "--prefix: укажите 32 или subnet"; OPT_PREFIX=$2; shift;;
      --dev|--iface) (($#>=2)) || die "--dev: укажите интерфейс"; OPT_DEV=$2; shift;;
      --routing) OPT_ROUTING=1;;
      --no-routing) OPT_ROUTING=0;;   # kept for compatibility: policy routing is off by default since 1.4.0
      --force) OPT_FORCE=1;;
      --no-arp) OPT_NOARP=1;;
      --no-verify) OPT_NOVERIFY=1;;
      --blocked) OPT_BLOCKED=1;;
      --) shift; POS+=("$@"); break;;
      -*) die "Неизвестный параметр: $1 (см. ip-manager help)";;
      *) POS+=("$1");;
    esac
    shift
  done
  if [[ -n $OPT_RANDOM && ! $OPT_RANDOM =~ ^[0-9]+$ ]]; then die "--random: нужно число"; fi
  if [[ -n $OPT_GW ]] && ((OPT_NOGW)); then die "--gw и --no-gw нельзя указать вместе"; fi
  return 0
}
imode(){ if ((OPT_DRY)); then echo ro; else echo rw; fi; }

dispatch(){
  local cmd=${1:-}; (($#)) && shift
  case $cmd in
    menu) init ro; menu;;
    --version|version) show_version;;
    help|-h|--help) usage;;
    update|--update)
      require_root; umask 077; mkdir -p "$STATE_DIR"; touch "$STATE_FILE" "$LOG_FILE"
      self_update;;
    uninstall|remove|--uninstall)
      parse_args "$@"; require_root; umask 077; mkdir -p "$STATE_DIR"; touch "$STATE_FILE" "$SUBNETS_FILE" "$LOG_FILE"
      self_uninstall;;
    add)
      parse_args "$@"; init "$(imode)"
      local -a a=(); [[ -n $OPT_RANDOM ]] && a+=(--random "$OPT_RANDOM"); [[ -n $OPT_FROM ]] && a+=(--from "$OPT_FROM")
      ((${#POS[@]} || ${#a[@]})) || die "Укажите адреса, подсеть или --random N. Пример: ip-manager add 84.32.223.184/29 --gw 84.32.223.185"
      [[ -n $OPT_GW ]] && a+=(--subnet-gw "$OPT_GW"); ((OPT_NOGW)) && a+=(--no-gw); [[ -n $OPT_PREFIX ]] && a+=(--prefix "$OPT_PREFIX")
      ((INTERACTIVE)) && a+=(--tty); ((OPT_FORCE)) && a+=(--force)
      do_add "${a[@]}" -- "${POS[@]}";;
    del|delete|rm)
      parse_args "$@"; init "$(imode)"; ((${#POS[@]})) || die "Укажите адреса. Пример: ip-manager del 84.32.223.186"
      do_delete "$OPT_BLOCKED" "${POS[@]}";;
    list|ls|show) parse_args "$@"; init ro; show_header;;
    check|verify) parse_args "$@"; init ro; verify_cmd "${POS[@]}";;
    subnet|subnets)
      local sub=${1:-list}; (($#)) && shift
      parse_args "$@"
      case $sub in
        add) ((${#POS[@]}==1)) || die "Пример: ip-manager subnet add 84.32.223.184/29 --gw 84.32.223.185"
             init "$(imode)"; subnet_add "${POS[0]}";;
        del|delete|rm) ((${#POS[@]}==1)) || die "Пример: ip-manager subnet del 84.32.223.184/29"; init "$(imode)"; subnet_del "${POS[0]}";;
        list|ls) init ro; subnet_list;;
        *) die "Неизвестная команда subnet $sub (add|del|list)";;
      esac;;
    blocked) parse_args "$@"; init ro; show_blocked;;
    block) parse_args "$@"; init ro; ((${#POS[@]})) || die "Укажите адреса."; do_block "${POS[@]}";;
    unblock) parse_args "$@"; init ro; ((${#POS[@]})) || die "Укажите адреса."; do_unblock "${POS[@]}";;
    repair|sync) parse_args "$@"; init "$(imode)"; do_repair;;
    recover) parse_args "$@"; require_root; umask 077; mkdir -p "$STATE_DIR"; take_lock
             [[ -n $WORK ]] || WORK=$(mktemp -d); trap on_exit EXIT; recover_journal;;
    forget) parse_args "$@"; ((${#POS[@]}==1)) || die "Пример: ip-manager forget eth0"; init "$(imode)"; do_forget "${POS[0]}";;
    import) parse_args "$@"; init rw; import_ips;;
    diag|diagnostics) parse_args "$@"; init ro; diagnostics;;
    *) usage >&2; exit 2;;
  esac
}

main(){
  if (($#==0)); then
    if [[ -t 0 && -t 1 ]]; then dispatch menu; else usage >&2; exit 2; fi
  else
    dispatch "$@"
  fi
}

main "$@"
