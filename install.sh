#!/usr/bin/env bash
# hy2server — Hysteria2 + key API for hy2tui / CyberVPN, one command on Debian 11/12
# S o c i o C y b e r n e e r i n g   I n c .  ·  GPL-3.0
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/sociocyber1/hy2server/main/install.sh)
#
# Subcommands (also via hy2ctl):  install | update | test | cert | ssh-port N |
#                                 fail2ban on|off | uninstall [--purge]
# Unattended install: HY2_DOMAIN=vpn.example.com HY2_YES=1 bash install.sh
#   (HY2_API_DOMAIN HY2_EMAIL HY2_API_KEY HY2_OBFS=1|0 HY2_HOP=0|1 HY2_SSH_PORT
#    HY2_FAIL2BAN=1|0 HY2_STOP_XUI=1|0 HY2_SELF_SIGNED=1 HY2_PORT=443 HY2_HOP_RANGE=20000-30000
#    HY2_ACME_SERVER=<ACME directory URL, e.g. Let's Encrypt staging>)

set -Eeuo pipefail
umask 022

HY2S_VERSION="1.0.1"
REPO="${HY2_REPO:-sociocyber1/hy2server}"
BRANCH="${HY2_BRANCH:-main}"
RAW="https://raw.githubusercontent.com/$REPO/$BRANCH"
CORE_URL="https://github.com/apernet/hysteria/releases/latest/download"

LIB=/usr/local/lib/hy2api
ETC=/etc/hy2api
VAR=/var/lib/hy2api
BIN=$LIB/bin/hysteria
CONF=$ETC/config.json
LOG=/var/log/hy2server-install.log
CERT_NAME=hy2server
SRC_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || echo /nonexistent)

# ------------------------------------------------------------------ looks
if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then
  C0=$'\e[0m' B=$'\e[1m' D=$'\e[2m' SKY=$'\e[38;5;117m' SKY2=$'\e[38;5;75m' WH=$'\e[97m'
  GR=$'\e[38;5;114m' RD=$'\e[38;5;203m' YE=$'\e[38;5;221m'
  ANIM=${HY2_ANIM:-1}
else
  C0='' B='' D='' SKY='' SKY2='' WH='' GR='' RD='' YE=''
  ANIM=0
fi
[[ -n "${NO_ANIM:-}" ]] && ANIM=0
if [[ -z "${HY2_YES:-}${HY2_NONINTERACTIVE:-}" ]] && { : </dev/tty; } 2>/dev/null; then INTERACTIVE=1; else INTERACTIVE=0; fi
BRAND="S o c i o C y b e r n e e r i n g   I n c ."

cursor_on() { ((ANIM)) && printf '\e[?25h' || true; }
trap cursor_on EXIT
on_err() {
  local rc=$? line=$1
  cursor_on
  printf '\n  %s✗ Ошибка (строка %s, код %s).%s Журнал: %s\n' "$RD" "$line" "$rc" "$C0" "$LOG" >&2
  tail -n 12 "$LOG" 2>/dev/null | sed 's/^/    /' >&2
}
trap 'on_err $LINENO' ERR

nap() { ((ANIM)) && sleep "$1" || true; }
say() { printf '  %s\n' "$*"; }
ok() { printf '  %s✓%s %s\n' "$GR" "$C0" "$*"; }
warn() { printf '  %s!%s %s\n' "$YE" "$C0" "$*"; }
fail() { printf '  %s✗%s %s\n' "$RD" "$C0" "$*" >&2; }
die() { fail "$*"; exit 1; }

type_out() { # typewriter
  local s=$1 i
  if ((ANIM)); then
    for ((i = 0; i < ${#s}; i++)); do printf '%s' "${s:i:1}"; sleep 0.012; done
    printf '\n'
  else printf '%s\n' "$s"; fi
}

banner() {
  local art=(
    "  ╻ ╻╻ ╻┏━┓   ┏━┓┏━╸┏━┓╻ ╻┏━╸┏━┓"
    "  ┣━┫┗┳┛┏━┛   ┗━┓┣╸ ┣┳┛┃┏┛┣╸ ┣┳┛"
    "  ╹ ╹ ╹ ┗━╸   ┗━┛┗━╸╹┗╸┗┛ ┗━╸╹┗╸"
  )
  local colors=("$WH" "$SKY" "$SKY2") i
  printf '\n'
  for i in 0 1 2; do printf '%s%s%s\n' "${colors[i]}" "${art[i]}" "$C0"; nap 0.07; done
  printf '  %s' "$SKY"; type_out "$BRAND"; printf '%s' "$C0"
  printf '  %sHysteria2 + API ключей для hy2tui · v%s%s\n\n' "$D" "$HY2S_VERSION" "$C0"
}

STEP=0 STEPS=10
step() {
  STEP=$((STEP + 1))
  printf '\n  %s[%d/%d]%s %s%s%s\n' "$SKY2" "$STEP" "$STEPS" "$C0" "$B" "$*" "$C0"
  nap 0.05
}

spin() { # spin "message" command...  — runs the command, output goes to $LOG
  local msg=$1 rc=0
  shift
  if ((!ANIM)); then
    printf '  … %s\n' "$msg"
    "$@" >>"$LOG" 2>&1 || rc=$?
  else
    local frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) i=0 t0=$SECONDS pid cols short
    cols=$(tput cols 2>/dev/null || echo 80)
    short=$msg
    ((${#short} > cols - 14)) && short="${short:0:cols-15}…"   # one line, or \r can't redraw it
    "$@" >>"$LOG" 2>&1 &
    pid=$!
    printf '\e[?25l'
    while kill -0 "$pid" 2>/dev/null; do
      printf '\r  %s%s%s %s %s%ds%s ' "$SKY" "${frames[i++ % 10]}" "$C0" "$short" "$D" $((SECONDS - t0)) "$C0"
      sleep 0.08
    done
    wait "$pid" || rc=$?
    printf '\r\e[K\e[?25h'
  fi
  if ((rc == 0)); then ok "$msg"; else fail "$msg"; tail -n 8 "$LOG" | sed 's/^/      /' >&2; fi
  return "$rc"
}

bar() { # bar done total  → ▰▰▰▱▱▱
  local w=28 d=$1 t=$2 n
  ((t > 0)) || t=1
  n=$((d * w / t)); ((n > w)) && n=$w
  local full empty
  printf -v full '%*s' "$n" ''
  printf -v empty '%*s' $((w - n)) ''
  printf '%s%s%s%s%s' "$SKY" "${full// /▰}" "$D" "${empty// /▱}" "$C0"
}

download() { # download URL DEST LABEL — resumable, with a progress bar
  local url=$1 dest=$2 label=$3 size have pid rc=0 t0=$SECONDS
  rm -f "$dest.part"
  if ((!ANIM)); then
    curl -fsSL --retry 6 --retry-delay 2 --retry-all-errors -C - -o "$dest.part" "$url" >>"$LOG" 2>&1 || rc=$?
  else
    size=$(curl -fsSIL --retry 3 "$url" 2>/dev/null | awk 'tolower($1)=="content-length:"{v=$2} END{gsub(/\r/,"",v); print v+0}')
    curl -fsSL --retry 6 --retry-delay 2 --retry-all-errors -C - -o "$dest.part" "$url" >>"$LOG" 2>&1 &
    pid=$!
    printf '\e[?25l'
    while kill -0 "$pid" 2>/dev/null; do
      have=$(stat -c %s "$dest.part" 2>/dev/null || echo 0)
      printf '\r  %s↓%s %s %s %s%3d%%  %d МБ/с%s ' "$SKY" "$C0" "$label" "$(bar "$have" "${size:-0}")" "$D" \
        $((size > 0 ? have * 100 / size : 0)) $((have / 1048576 / (SECONDS - t0 + 1))) "$C0"
      sleep 0.12
    done
    wait "$pid" || rc=$?
    printf '\r\e[K\e[?25h'
  fi
  ((rc == 0)) || { fail "$label: не скачалось ($url)"; return 1; }
  mv -f "$dest.part" "$dest"
  ok "скачано: $label ($(($(stat -c %s "$dest") / 1048576)) МБ)"
}

ask() { # ask VAR "question" [default]
  local __v=$1 q=$2 def=${3:-} ans=""
  if ((INTERACTIVE)); then
    printf '  %s?%s %s%s: ' "$SKY" "$C0" "$q" "${def:+ ${D}[$def]$C0}" >/dev/tty
    IFS= read -r ans </dev/tty || true
    ans=${ans//[$'\t\r\n ']/}
  fi
  [[ -z "$ans" ]] && ans=$def
  printf -v "$__v" '%s' "$ans"
}

yesno() { # yesno "question" Y|N [ENV_VALUE]
  local q=$1 def=$2 env=${3:-} ans
  if [[ -n "$env" ]]; then [[ "$env" =~ ^(1|y|Y|yes|да)$ ]]; return; fi
  if ((!INTERACTIVE)); then [[ $def == Y ]]; return; fi
  ask ans "$q $([[ $def == Y ]] && echo '[Д/н]' || echo '[д/Н]')" ""
  [[ -z "$ans" ]] && ans=$def
  [[ "$ans" =~ ^([yYдД]|yes|да)$ ]]
}

rand() { python3 -c 'import secrets,string,sys; a=string.ascii_letters+string.digits; print("".join(secrets.choice(a) for _ in range(int(sys.argv[1]))))' "$1"; }

# --------------------------------------------------------------- helpers
need_root() { [[ $EUID -eq 0 ]] || die "Запусти от root: sudo bash install.sh"; }

conf_get() { python3 -c 'import json,sys; v=json.load(open(sys.argv[1])).get(sys.argv[2], ""); print(("1" if v else "") if isinstance(v,bool) else v)' "$CONF" "$1"; }

conf_set() { # conf_set key value [key value…]; value true/false/number → JSON types
  python3 - "$CONF" "$@" <<'PY'
import json, os, sys
p = sys.argv[1]
c = json.load(open(p)) if os.path.exists(p) else {}
a = sys.argv[2:]
for k, v in zip(a[::2], a[1::2]):
    if v in ("true", "false"):
        v = v == "true"
    elif v.isdigit() and k in ("port", "rate_per_hour", "max_clients", "prune_days", "renew_interval"):
        v = int(v)
    c[k] = v
t = p + ".tmp"
with open(t, "w") as f:
    json.dump(c, f, indent=2)
    f.write("\n")
os.chmod(t, 0o640)
os.replace(t, p)
PY
  chown root:hy2 "$CONF" 2>/dev/null || true
}

load_conf() {
  DOMAIN=$(conf_get domain) API_DOMAIN=$(conf_get api_domain) PORT=$(conf_get port)
  HOP_RANGE=$(conf_get hop_range) OBFS_PW=$(conf_get obfs_password) LISTEN=$(conf_get listen)
  AUTH_PATH=$(conf_get auth_path) STATS_SECRET=$(conf_get stats_secret) ADMIN_KEY=$(conf_get admin_key)
  API_KEY=$(conf_get api_key) OUT_MODE=$(conf_get outbound_mode) INSECURE=$(conf_get insecure) PIN=$(conf_get pin_sha256)
  : "${OUT_MODE:=auto}" "${PORT:=443}"
}

pub_ip4() {
  local u ip
  for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip https://ipinfo.io/ip; do
    ip=$(curl -4 -fsS -m 6 "$u" 2>/dev/null | tr -d '[:space:]') || true
    [[ $ip =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { echo "$ip"; return 0; }
  done
  ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}'
}

has_ipv6() { curl -6 -fsS -m 6 https://api64.ipify.org >/dev/null 2>&1 || curl -6 -fsS -m 6 https://ipv6.icanhazip.com >/dev/null 2>&1; }

resolve4() { python3 -c 'import socket,sys
try: print(" ".join(sorted({a[4][0] for a in socket.getaddrinfo(sys.argv[1], None, socket.AF_INET)})))
except Exception: print("")' "$1"; }

listeners() { # listeners t|u PORT → process names
  ss -H -ln"$1"p "sport = :$2" 2>/dev/null | grep -o 'users:(("[^"]*"' | cut -d'"' -f2 | sort -u | tr '\n' ' ' || true
}

valid_domain() { [[ ${#1} -le 253 && "$1" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+([a-z]{2,63}|xn--[a-z0-9-]{2,59})$ ]]; }

unit_exists() { systemctl cat "$1" >/dev/null 2>&1; }

# ------------------------------------------------------------- questions
questions() {
  step "Настройка"
  local d
  DOMAIN=${HY2_DOMAIN:-}
  while :; do
    [[ -z "$DOMAIN" ]] && { ((INTERACTIVE)) || die "Укажи домен: HY2_DOMAIN=vpn.example.com"; ask DOMAIN "Домен этого сервера (A-запись → IP сервера; SNI = домен)" ""; }
    DOMAIN=${DOMAIN,,}; DOMAIN=${DOMAIN#http*://}; DOMAIN=${DOMAIN%%/*}
    valid_domain "$DOMAIN" && break
    fail "«$DOMAIN» — не похоже на домен (пример: vpn.example.com)"
    ((INTERACTIVE)) || exit 1
    DOMAIN=""
  done
  ok "домен: $B$DOMAIN$C0"

  API_DOMAIN=${HY2_API_DOMAIN-__ask__}
  if [[ $API_DOMAIN == __ask__ ]]; then
    ask API_DOMAIN "Доп. домен для API, например api.sociocyber.site (Enter — тот же)" ""
  fi
  API_DOMAIN=${API_DOMAIN,,}
  [[ "$API_DOMAIN" == "$DOMAIN" ]] && API_DOMAIN=""
  if [[ -n "$API_DOMAIN" ]]; then valid_domain "$API_DOMAIN" || die "плохой домен API: $API_DOMAIN"; ok "домен API: $API_DOMAIN"; fi

  EMAIL=${HY2_EMAIL-__ask__}
  [[ $EMAIL == __ask__ ]] && ask EMAIL "Email для Let's Encrypt (необязательно)" ""
  [[ -z "$EMAIL" || "$EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "плохой email: $EMAIL"

  API_KEY_IN=${HY2_API_KEY-__ask__}
  [[ $API_KEY_IN == __ask__ ]] && ask API_KEY_IN "API-ключ для hy2tui (Enter — новый; или вставь старый, чтобы готовые сборки работали)" ""
  [[ -z "$API_KEY_IN" || "$API_KEY_IN" =~ ^[A-Za-z0-9_-]{8,128}$ ]] || die "API-ключ: 8–128 символов A-Z a-z 0-9 _ -"

  if yesno "Маскировка salamander — трафик без признаков QUIC/VPN, как в старых ключах" Y "${HY2_OBFS:-}"; then USE_OBFS=1; else USE_OBFS=0; fi
  if yesno "Прыжки портов в ключах (порт меняется каждые 30 с — против «душения» порта)" N "${HY2_HOP:-}"; then HOP_IN_URL=true; else HOP_IN_URL=false; fi

  NEW_SSH=${HY2_SSH_PORT-__ask__}
  [[ $NEW_SSH == __ask__ ]] && ask NEW_SSH "Новый порт SSH (Enter — не менять)" ""
  [[ -z "$NEW_SSH" || ( "$NEW_SSH" =~ ^[0-9]+$ && NEW_SSH -ge 1 && NEW_SSH -le 65535 ) ]] || die "порт SSH: число 1–65535"

  if yesno "Установить fail2ban (бан IP после 5 неудачных входов по SSH)" Y "${HY2_FAIL2BAN:-}"; then F2B=1; else F2B=0; fi

  STOP_XUI=0
  if unit_exists x-ui.service; then
    if yesno "Найден 3x-ui. Остановить и отключить его (данные останутся в /etc/x-ui)" Y "${HY2_STOP_XUI:-}"; then STOP_XUI=1; fi
  fi
}

# ----------------------------------------------------------------- steps
check_os() {
  [[ -r /etc/os-release ]] && . /etc/os-release
  case "${ID:-}:${VERSION_ID:-}" in
    debian:11 | debian:12) ok "${PRETTY_NAME}" ;;
    *)
      warn "Проверено на Debian 11/12, а здесь: ${PRETTY_NAME:-неизвестная система}"
      yesno "Продолжить всё равно" N "${HY2_FORCE_OS:-}" || exit 1 ;;
  esac
  command -v apt-get >/dev/null || die "нужен apt (Debian/Ubuntu)"
  command -v systemctl >/dev/null || die "нужен systemd"
  case "$(uname -m)" in
    x86_64 | amd64) ARCH=amd64 ;;
    aarch64 | arm64) ARCH=arm64 ;;
    armv7* | armv6* | armhf) ARCH=arm ;;
    i386 | i686) ARCH=386 ;;
    s390x) ARCH=s390x ;;
    riscv64) ARCH=riscv64 ;;
    loongarch64) ARCH=loong64 ;;
    *) die "архитектура $(uname -m) не поддерживается" ;;
  esac
  ok "архитектура: $ARCH"
}

fix_bullseye_sources() {
  # Debian 11 left LTS in 2026: bullseye-security (and later bullseye itself) moved to
  # archive.debian.org, and apt-get fails with 404 until the sources point there
  [[ "${ID:-}:${VERSION_ID:-}" == debian:11 ]] || return 0
  local f moved=0 force=${1:-}
  # the index may still answer while the packages are already gone: "force" after a failed install
  if [[ -n "$force" ]] || ! curl -fsI -m 10 http://deb.debian.org/debian-security/dists/bullseye-security/Release >/dev/null 2>&1; then
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
      [[ -f "$f" ]] && grep -qE '^[^#]*bullseye-security' "$f" || continue
      cp -n "$f" "$f.hy2server.bak"
      sed -i -E '/^[^#]*bullseye-security/ s#https?://[a-z0-9.-]*debian\.org/debian-security/?#http://archive.debian.org/debian-security#' "$f"
      moved=1
    done
  fi
  if ! curl -fsI -m 10 http://deb.debian.org/debian/dists/bullseye/Release >/dev/null 2>&1; then
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
      [[ -f "$f" ]] && grep -qE '^[^#]*deb\.debian\.org/debian/? bullseye' "$f" || continue
      cp -n "$f" "$f.hy2server.bak"
      sed -i -E 's#https?://deb\.debian\.org/debian/?( bullseye)#http://archive.debian.org/debian\1#' "$f"
      moved=1
    done
  fi
  if ((moved)); then
    echo 'Acquire::Check-Valid-Until "false";' >/etc/apt/apt.conf.d/99hy2server-archive
    ok "Debian 11 больше не поддерживается — пакеты берутся из archive.debian.org (копия: *.hy2server.bak)"
  fi
}

apt_install() {
  export DEBIAN_FRONTEND=noninteractive
  fix_bullseye_sources
  local pkgs=(curl ca-certificates openssl python3 nftables iproute2 procps qrencode certbot)
  ((F2B)) && pkgs+=(fail2ban python3-systemd)
  spin "Обновляю список пакетов" apt-get -o DPkg::Lock::Timeout=300 update -q
  echo "packages: ${pkgs[*]}" >>"$LOG"
  if ! spin "Ставлю пакеты (${#pkgs[@]})" apt-get -o DPkg::Lock::Timeout=300 install -y -q --no-install-recommends "${pkgs[@]}"; then
    [[ "${ID:-}:${VERSION_ID:-}" == debian:11 ]] || die "apt-get не смог поставить пакеты (журнал: $LOG)"
    fix_bullseye_sources force
    spin "Обновляю список пакетов (archive.debian.org)" apt-get -o DPkg::Lock::Timeout=300 update -q
    spin "Ставлю пакеты (${#pkgs[@]})" apt-get -o DPkg::Lock::Timeout=300 install -y -q --no-install-recommends "${pkgs[@]}"
  fi
}

tune_sysctl() {
  cat >/etc/sysctl.d/99-hy2server.conf <<'EOF'
# hy2server: big UDP buffers for QUIC (Hysteria), BBR + fq for TCP
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
  modprobe tcp_bbr >>"$LOG" 2>&1 || true
  sysctl -p /etc/sysctl.d/99-hy2server.conf >>"$LOG" 2>&1 || true
  ok "сеть: буферы UDP 16 МБ, BBR"
}

free_ports() {
  if ((STOP_XUI)); then
    systemctl disable --now x-ui >>"$LOG" 2>&1 || true
    ok "3x-ui остановлен и отключён (удалить совсем: x-ui uninstall)"
  fi
  if unit_exists hysteria-server.service && systemctl is-active -q hysteria-server.service; then
    if yesno "Работает другой Hysteria (hysteria-server). Остановить его" Y "${HY2_STOP_OTHER:-}"; then
      systemctl disable --now hysteria-server >>"$LOG" 2>&1 || true
      ok "hysteria-server остановлен"
    fi
  fi
  local p t who svc
  for p in "t 80" "t 443" "u $PORT"; do
    set -- $p
    who=$(listeners "$1" "$2")
    who=${who//hysteria/}
    [[ -z "${who// /}" ]] && continue
    for svc in nginx apache2 caddy httpd lighttpd x-ui xray; do
      if [[ " $who " == *" $svc "* ]] && unit_exists "$svc.service"; then
        if yesno "Порт $2/$([[ $1 == t ]] && echo tcp || echo udp) занят: $svc. Остановить и отключить $svc" Y "${HY2_STOP_OTHER:-}"; then
          systemctl disable --now "$svc" >>"$LOG" 2>&1 || true
          ok "$svc остановлен"
        fi
      fi
    done
    sleep 0.5
    who=$(listeners "$1" "$2"); who=${who//hysteria/}
    [[ -z "${who// /}" ]] || die "Порт $2/$([[ $1 == t ]] && echo tcp || echo udp) занят: $who— освободи его и запусти снова"
  done
  ok "порты 80/tcp, 443/tcp, $PORT/udp свободны"
}

install_core() {
  local tmp sum want
  tmp=$(mktemp -d)
  download "$CORE_URL/hysteria-linux-$ARCH" "$tmp/hysteria" "ядро Hysteria2"
  curl -fsSL --retry 5 --retry-all-errors -o "$tmp/hashes.txt" "$CORE_URL/hashes.txt" >>"$LOG" 2>&1 || die "не скачался hashes.txt"
  want=$(awk -v f="build/hysteria-linux-$ARCH" '$2==f{print $1}' "$tmp/hashes.txt")
  sum=$(sha256sum "$tmp/hysteria" | cut -d' ' -f1)
  [[ -n "$want" && "$want" == "$sum" ]] || die "SHA-256 ядра не совпал (ждали ${want:-?}, получили $sum)"
  ok "SHA-256 совпал"
  install -d -m 0755 "$LIB/bin"
  install -m 0755 "$tmp/hysteria" "$BIN"
  rm -rf "$tmp"
  ok "Hysteria $("$BIN" version 2>/dev/null | awk '/^Version:/{print $2}')"
}

fetch_self() { # hy2api.py + install.sh → $LIB
  install -d -m 0755 "$LIB"
  local f
  for f in hy2api.py install.sh; do
    if [[ -f "$SRC_DIR/$f" && "$SRC_DIR" != "$LIB" ]]; then
      install -m 0755 "$SRC_DIR/$f" "$LIB/$f.new"
    else
      curl -fsSL --retry 5 --retry-all-errors -o "$LIB/$f.new" "$RAW/$f" >>"$LOG" 2>&1 || die "не скачался $f из $RAW"
      chmod 0755 "$LIB/$f.new"
    fi
    mv -f "$LIB/$f.new" "$LIB/$f"
  done
  python3 -c "import ast,sys; ast.parse(open('$LIB/hy2api.py').read())" || die "hy2api.py повреждён"
  printf '#!/bin/sh\nexec python3 %s/hy2api.py "$@"\n' "$LIB" >/usr/local/bin/hy2ctl
  chmod 0755 /usr/local/bin/hy2ctl
  cat >"$LIB/cert-deploy.sh" <<EOF
#!/bin/sh
# certbot deploy hook (hy2server): Hysteria re-reads the certificate on every handshake — no restart
set -e
src=/etc/letsencrypt/live/$CERT_NAME
install -m 0640 -o root -g hy2 "\$src/privkey.pem" $ETC/tls/privkey.pem.new
install -m 0640 -o root -g hy2 "\$src/fullchain.pem" $ETC/tls/fullchain.pem.new
mv -f $ETC/tls/fullchain.pem.new $ETC/tls/fullchain.pem
mv -f $ETC/tls/privkey.pem.new $ETC/tls/privkey.pem
EOF
  chmod 0755 "$LIB/cert-deploy.sh"
  ok "hy2api $(python3 "$LIB/hy2api.py" version | awk '{print $2}') + hy2ctl"
}

make_dirs() {
  id hy2 >/dev/null 2>&1 || useradd --system --no-create-home --home-dir "$VAR" --shell /usr/sbin/nologin hy2
  install -d -m 0750 -o root -g hy2 "$ETC" "$ETC/tls"
  install -d -m 0750 -o hy2 -g hy2 "$VAR"
  install -d -m 0755 -o hy2 -g hy2 "$VAR/www"
  install -d -m 0755 "$VAR/acme/.well-known/acme-challenge"
  if [[ ! -f "$VAR/www/index.html" ]]; then
    cat >"$VAR/www/index.html" <<EOF
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>$DOMAIN</title>
<style>
 body{margin:0;min-height:100vh;display:grid;place-items:center;background:#0b0f14;color:#e8eef5;
      font:400 17px/1.6 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif}
 main{max-width:560px;padding:40px 28px}
 h1{font-weight:600;font-size:28px;margin:0 0 8px;letter-spacing:.02em}
 p{color:#a9b6c4;margin:0 0 18px} .dot{display:inline-block;width:9px;height:9px;border-radius:50%;
      background:#7cc4fa;margin-right:10px;box-shadow:0 0 12px #7cc4fa}
 footer{margin-top:36px;color:#6f7d8c;font-size:14px}
</style></head>
<body><main>
<h1><span class="dot"></span>$DOMAIN</h1>
<p>This site is being rebuilt. New pages are on the way.</p>
<p>Thanks for stopping by — please check back soon.</p>
<footer>&copy; $(date +%Y) $DOMAIN</footer>
</main></body></html>
EOF
    chown hy2:hy2 "$VAR/www/index.html"
  fi
}

make_selfsigned() {
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
    -keyout "$ETC/tls/privkey.pem" -out "$ETC/tls/fullchain.pem" -subj "/CN=$DOMAIN" \
    -addext "subjectAltName=DNS:$DOMAIN${API_DOMAIN:+,DNS:$API_DOMAIN}" >>"$LOG" 2>&1
  chown root:hy2 "$ETC/tls/"*.pem
  chmod 0640 "$ETC/tls/"*.pem
}

cert_pin() { openssl x509 -in "$ETC/tls/fullchain.pem" -outform DER | sha256sum | cut -d' ' -f1; }

write_conf_new() {
  local api_key=${API_KEY_IN:-$(rand 32)} obfs=""
  ((USE_OBFS)) && obfs=$(rand 24)
  local hop=${HY2_HOP_RANGE-20000-30000}
  local out_mode=4
  if has_ipv6; then out_mode=auto; fi
  install -m 0640 -o root -g hy2 /dev/null "$CONF.tmp"
  python3 - "$CONF.tmp" <<PY
import json, sys
c = {
  "domain": "$DOMAIN", "api_domain": "$API_DOMAIN", "sni": "$DOMAIN",
  "listen": "127.0.0.1:8787", "port": ${PORT}, "hop_range": "$hop", "hop_in_url": $([[ $HOP_IN_URL == true ]] && echo True || echo False),
  "obfs_password": "$obfs", "insecure": True, "pin_sha256": "", "api_over_http": True,
  "api_key": "$api_key", "api_keys_extra": [], "admin_key": "$(rand 40)",
  "auth_path": "/hy2/auth/$(rand 32)", "stats_url": "http://127.0.0.1:9999", "stats_secret": "$(rand 32)",
  "outbound_mode": "$out_mode", "data_dir": "$VAR", "www_dir": "$VAR/www", "acme_dir": "$VAR/acme",
  "rate_per_hour": 30, "renew_interval": 10, "max_clients": 5000, "prune_days": 90,
  "url_name": "SocioCyberneering", "installed": "$(date -u +%FT%TZ)", "version": "$HY2S_VERSION",
}
json.dump(c, open(sys.argv[1], "w"), indent=2)
PY
  mv -f "$CONF.tmp" "$CONF"
  chown root:hy2 "$CONF"
  chmod 0640 "$CONF"
  [[ $out_mode == auto ]] && ok "IPv6 на сервере есть — выход IPv4+IPv6" || ok "IPv6 на сервере нет — выход только IPv4 (Discord и сайты не зависнут на IPv6)"
}

write_hysteria_yaml() {
  load_conf
  local obfs="" acl6=""
  [[ -n "$OBFS_PW" ]] && obfs=$'\nobfs:\n  type: salamander\n  salamander:\n    password: '"$OBFS_PW"
  cat >"$ETC/hysteria.yaml.tmp" <<EOF
# hy2server — Hysteria2 server (generated by install.sh; settings: $CONF, then: hy2ctl update)
listen: :$PORT

tls:
  cert: $ETC/tls/fullchain.pem
  key: $ETC/tls/privkey.pem
$obfs
auth:
  type: http
  http:
    url: http://$LISTEN$AUTH_PATH

# UDP for calls (Discord, Telegram, WhatsApp…): keep idle UDP sessions open longer
disableUDP: false
udpIdleTimeout: 120s
speedTest: true

outbounds:
  - name: direct
    type: direct
    direct:
      mode: $OUT_MODE

# clients never reach this server's own services or private networks
acl:
  inline:
    - reject(127.0.0.0/8)
    - reject(10.0.0.0/8)
    - reject(172.16.0.0/12)
    - reject(192.168.0.0/16)
    - reject(169.254.0.0/16)
    - reject(100.64.0.0/10)
    - reject(::1/128)
    - reject(fc00::/7)
    - reject(fe80::/10)
    - reject(localhost)
    - reject(all, tcp/25)
    - direct(all)

trafficStats:
  listen: 127.0.0.1:9999
  secret: $STATS_SECRET

# TCP 80/443 and HTTP/3 look like an ordinary web site; /api/ is the key API
masquerade:
  type: proxy
  proxy:
    url: http://$LISTEN
    rewriteHost: true
    xForwarded: true
  listenHTTP: :80
  listenHTTPS: :443
  forceHTTPS: false
EOF
  install -m 0640 -o root -g hy2 "$ETC/hysteria.yaml.tmp" "$ETC/hysteria.yaml"
  rm -f "$ETC/hysteria.yaml.tmp"

  local lo=${HOP_RANGE%-*} hi=${HOP_RANGE#*-}
  if [[ -n "$HOP_RANGE" ]]; then
    cat >"$ETC/porthop.nft" <<EOF
# hy2server: UDP $lo-$hi → $PORT (port hopping; new key = new port)
add table inet hy2hop
delete table inet hy2hop
table inet hy2hop {
  chain prerouting {
    type nat hook prerouting priority -100; policy accept;
    udp dport $lo-$hi counter redirect to :$PORT
  }
}
EOF
  else
    rm -f "$ETC/porthop.nft" /etc/systemd/system/hy2-porthop.service
  fi
}

write_units() {
  local nft
  nft=$(command -v nft || echo /usr/sbin/nft)
  cat >/etc/systemd/system/hy2api.service <<EOF
[Unit]
Description=hy2api — key API for hy2tui (hy2server, SocioCyberneering Inc.)
After=network.target
Before=hy2-server.service

[Service]
User=hy2
Group=hy2
ExecStart=/usr/bin/env python3 -u $LIB/hy2api.py serve
ExecReload=/bin/kill -HUP \$MAINPID
Restart=always
RestartSec=2
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=$VAR

[Install]
WantedBy=multi-user.target
EOF
  cat >/etc/systemd/system/hy2-server.service <<EOF
[Unit]
Description=Hysteria2 server (hy2server, SocioCyberneering Inc.)
After=network-online.target hy2api.service hy2-porthop.service
Wants=network-online.target hy2api.service

[Service]
User=hy2
Group=hy2
WorkingDirectory=$VAR
ExecStart=$BIN server --config $ETC/hysteria.yaml --disable-update-check
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
NoNewPrivileges=true
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  if [[ -f "$ETC/porthop.nft" ]]; then
    cat >/etc/systemd/system/hy2-porthop.service <<EOF
[Unit]
Description=hy2server: UDP port hopping (nftables)
After=network-pre.target
Before=hy2-server.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$nft -f $ETC/porthop.nft
ExecStop=$nft delete table inet hy2hop

[Install]
WantedBy=multi-user.target
EOF
  fi
  systemctl daemon-reload
}

start_services() {
  systemctl enable hy2api hy2-server >>"$LOG" 2>&1 || true
  [[ -f /etc/systemd/system/hy2-porthop.service ]] && { systemctl enable hy2-porthop >>"$LOG" 2>&1 || true; systemctl restart hy2-porthop >>"$LOG" 2>&1 || warn "прыжки портов не включились (nftables): ключи будут работать на порту $PORT"; }
  systemctl restart hy2api
  local i
  for i in $(seq 1 50); do curl -fsS -m 1 --noproxy '*' "http://$LISTEN/" -o /dev/null 2>/dev/null && break; sleep 0.2; done
  systemctl restart hy2-server
  for i in $(seq 1 50); do
    [[ -n "$(listeners u "$PORT")" && -n "$(listeners t 443)" ]] && break
    sleep 0.2
  done
  systemctl is-active -q hy2api || { journalctl -u hy2api -n 20 --no-pager >>"$LOG" 2>&1; die "hy2api не запустился (journalctl -u hy2api)"; }
  systemctl is-active -q hy2-server || { journalctl -u hy2-server -n 20 --no-pager >>"$LOG" 2>&1; die "Hysteria не запустилась (journalctl -u hy2-server)"; }
}

check_dns() { # 0 = the domains point here
  local d got
  PUBIP=${PUBIP:-$(pub_ip4)}
  [[ -n "$PUBIP" ]] || { warn "не узнал внешний IP сервера — пропускаю проверку DNS"; return 0; }
  for d in "$DOMAIN" ${API_DOMAIN:+"$API_DOMAIN"}; do
    while :; do
      got=$(resolve4 "$d")
      if [[ " $got " == *" $PUBIP "* ]]; then ok "$d → $PUBIP"; break; fi
      warn "$d → ${got:-нет A-записи}, а IP сервера: $PUBIP"
      say "${D}Создай A-запись $d → $PUBIP. Если домен на Cloudflare — выключи прокси (серое облако).$C0"
      ((INTERACTIVE)) || return 1
      local a
      ask a "Исправил? Enter — проверить ещё раз, s — пропустить" ""
      [[ "$a" == s || "$a" == S ]] && return 1
      spin "Жду обновления DNS" sleep 10
    done
  done
}

issue_cert() { # Let's Encrypt via webroot, served by hy2api through Hysteria on :80
  local args=(certonly --webroot -w "$VAR/acme" --cert-name "$CERT_NAME" -d "$DOMAIN" --non-interactive --agree-tos
    --key-type ecdsa --deploy-hook "$LIB/cert-deploy.sh" --keep-until-expiring)
  [[ -n "$API_DOMAIN" ]] && args+=(-d "$API_DOMAIN")
  [[ -n "${HY2_ACME_SERVER:-}" ]] && args+=(--server "$HY2_ACME_SERVER")   # e.g. Let's Encrypt staging
  if [[ -n "${EMAIL:-}" ]]; then args+=(-m "$EMAIL"); else args+=(--register-unsafely-without-email); fi
  spin "Получаю сертификат Let's Encrypt для $DOMAIN${API_DOMAIN:+ и $API_DOMAIN}" certbot "${args[@]}"
}

cert_step() {
  local le_ok=0
  if [[ -n "${HY2_SELF_SIGNED:-}" ]]; then
    warn "HY2_SELF_SIGNED=1 — без Let's Encrypt"
  else
    command -v certbot >/dev/null || spin "Ставлю certbot" apt-get -o DPkg::Lock::Timeout=300 install -y -q --no-install-recommends certbot
    if check_dns || yesno "Всё равно попробовать получить сертификат" Y ""; then
      issue_cert && le_ok=1 || true
      # run the deploy hook once more in case the certificate already existed
      ((le_ok)) && [[ -d /etc/letsencrypt/live/$CERT_NAME ]] && "$LIB/cert-deploy.sh" >>"$LOG" 2>&1 || true
    fi
  fi
  if ((le_ok)); then
    conf_set insecure false pin_sha256 "" api_over_http false
    ok "сертификат Let's Encrypt, продление — автоматически (certbot.timer), без перезапуска VPN"
  else
    conf_set insecure true pin_sha256 "$(cert_pin)" api_over_http true
    warn "работаю на самоподписанном сертификате (в ключах insecure=1 + pinSHA256)"
    warn "API отвечает и по http — hy2tui сам переключится на него. Позже: ${B}hy2ctl cert$C0"
  fi
  systemctl reload hy2api >>"$LOG" 2>&1 || systemctl restart hy2api
}

open_firewall() {
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    local lo=${HOP_RANGE%-*} hi=${HOP_RANGE#*-}
    {
      ufw allow 80/tcp; ufw allow 443/tcp; ufw allow "$PORT/udp"
      [[ -n "$HOP_RANGE" ]] && ufw allow "$lo:$hi/udp"
    } >>"$LOG" 2>&1
    ok "ufw: открыты 80/tcp, 443/tcp, $PORT/udp${HOP_RANGE:+, $HOP_RANGE/udp}"
  fi
}

# ---------------------------------------------------------- ssh, fail2ban
current_ssh_port() {
  local p
  p=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}') || true
  echo "${p:-22}"
}

set_ssh_port() {
  local new=$1 old cfg=/etc/ssh/sshd_config dropin=/etc/ssh/sshd_config.d/00-hy2server.conf
  [[ "$new" =~ ^[0-9]+$ && $new -ge 1 && $new -le 65535 ]] || die "порт SSH: число 1–65535"
  [[ $new == 80 || $new == 443 || $new == 8787 || $new == 9999 ]] && die "порт $new занят hy2server"
  command -v sshd >/dev/null || die "sshd не найден"
  old=$(current_ssh_port)
  [[ "$old" == "$new" ]] && { ok "SSH уже на порту $new"; return 0; }
  cp -a "$cfg" "$cfg.hy2server.bak" 2>/dev/null || true
  grep -qE '^\s*Include\s+/etc/ssh/sshd_config\.d/\*\.conf' "$cfg" || sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' "$cfg"
  sed -i -E 's/^(\s*Port\s+[0-9]+)/# \1  # hy2server/' "$cfg"
  install -d -m 0755 /etc/ssh/sshd_config.d
  for f in /etc/ssh/sshd_config.d/*.conf; do
    [[ -f "$f" && "$f" != "$dropin" ]] && sed -i -E 's/^(\s*Port\s+[0-9]+)/# \1  # hy2server/' "$f"
  done
  printf '# hy2server\nPort %s\n' "$new" >"$dropin"
  if ! sshd -t >>"$LOG" 2>&1; then
    rm -f "$dropin"
    cp -a "$cfg.hy2server.bak" "$cfg" 2>/dev/null || true
    die "конфиг sshd не прошёл проверку — вернул как было"
  fi
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then ufw allow "$new/tcp" >>"$LOG" 2>&1; fi
  if systemctl is-enabled -q ssh.socket 2>/dev/null || systemctl is-active -q ssh.socket 2>/dev/null; then
    install -d /etc/systemd/system/ssh.socket.d
    printf '[Socket]\nListenStream=\nListenStream=%s\n' "$new" >/etc/systemd/system/ssh.socket.d/hy2server.conf
    systemctl daemon-reload
    systemctl restart ssh.socket
  else
    systemctl restart ssh 2>/dev/null || systemctl restart sshd
  fi
  sleep 1
  [[ -n "$(listeners t "$new")" ]] || warn "sshd пока не слушает $new — проверь: ss -ltnp"
  [[ -f /etc/fail2ban/jail.d/hy2server.local ]] && { sed -i -E "s/^port = .*/port = $new/" /etc/fail2ban/jail.d/hy2server.local; systemctl restart fail2ban >>"$LOG" 2>&1 || true; }
  SSH_CHANGED=$new
  ok "SSH: порт $old → ${B}$new$C0"
  printf '\n  %s┃ НЕ ЗАКРЫВАЙ эту сессию.%s В новом окне проверь вход:\n' "$YE$B" "$C0"
  printf '  %s┃%s   ssh -p %s root@%s\n' "$YE" "$C0" "$new" "${PUBIP:-$(pub_ip4)}"
  printf '  %s┃%s Если у провайдера VPS есть свой файрвол (панель) — открой там %s/tcp.\n' "$YE" "$C0" "$new"
  printf '  %s┃%s Вернуть как было: hy2ctl ssh-port %s\n\n' "$YE" "$C0" "$old"
}

fail2ban_on() {
  if ! command -v fail2ban-server >/dev/null; then
    spin "Ставлю fail2ban" apt-get -o DPkg::Lock::Timeout=300 install -y -q --no-install-recommends fail2ban python3-systemd
  fi
  local port
  port=$(current_ssh_port)
  install -d /etc/fail2ban/jail.d
  cat >/etc/fail2ban/jail.d/hy2server.local <<EOF
# hy2server: SSH brute-force protection
[DEFAULT]
banaction = nftables-multiport
banaction_allports = nftables-allports
ignoreip = 127.0.0.1/8 ::1

[sshd]
enabled = true
port = $port
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
EOF
  systemctl enable fail2ban >>"$LOG" 2>&1 || true
  if systemctl restart fail2ban >>"$LOG" 2>&1 && sleep 2 && fail2ban-client status sshd >>"$LOG" 2>&1; then
    ok "fail2ban: SSH (порт $port) — 5 попыток за 10 мин → бан на 1 ч"
  else
    warn "fail2ban не запустился — журнал: journalctl -u fail2ban"
  fi
}

fail2ban_off() {
  rm -f /etc/fail2ban/jail.d/hy2server.local
  systemctl disable --now fail2ban >>"$LOG" 2>&1 || true
  ok "fail2ban выключен"
}

# -------------------------------------------------------------- self-test
selftest() {
  set +e
  trap - ERR
  load_conf
  local CLIENT_PID=""
  local email pw pw2 sp tmp r ok_n=0 bad_n=0
  local turl=${HY2_TEST_URL:-https://www.cloudflare.com/cdn-cgi/trace}
  local udp_dns=${HY2_TEST_DNS:-1.1.1.1}
  local stun=${HY2_TEST_STUN:-stun.l.google.com:19302}
  tmp=$(mktemp -d)
  email="selftest-$(rand 8)"
  printf '\n  %sСамопроверка%s %s(временный ключ, клиент Hysteria на этом же сервере)%s\n' "$B" "$C0" "$D" "$C0"
  mark() { if [[ $1 == 0 ]]; then ok "$2"; ok_n=$((ok_n + 1)); else fail "$2"; bad_n=$((bad_n + 1)); fi; }

  apicall() { curl -sS -m 10 --noproxy '*' -H "X-API-Key: $ADMIN_KEY" -H 'Content-Type: application/json' -d "$2" "http://$LISTEN/api/$1"; }
  jget() { python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1], ""))' "$1"; }

  r=$(apicall create-client "{\"email\":\"$email\",\"source\":\"test\",\"name\":\"selftest\"}") || true
  pw=$(printf '%s' "$r" | jget password 2>/dev/null || true)
  [[ -n "$pw" ]]; mark $? "API: ключ создан"

  sp=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  client_cfg() {
    cat >"$tmp/c.yaml" <<EOF
server: 127.0.0.1:$PORT
auth: $1
tls:
  sni: $DOMAIN
  insecure: $([[ -n "$INSECURE" ]] && echo true || echo false)
$([[ -n "$PIN" ]] && echo "  pinSHA256: $PIN")
$([[ -n "$OBFS_PW" ]] && printf 'obfs:\n  type: salamander\n  salamander:\n    password: %s\n' "$OBFS_PW")
socks5:
  listen: 127.0.0.1:$sp
EOF
  }
  stop_client() { [[ -n "$CLIENT_PID" ]] && { kill "$CLIENT_PID" 2>/dev/null; wait "$CLIENT_PID" 2>/dev/null; CLIENT_PID=""; }; }
  run_client() { # run_client PASSWORD → 0 when the tunnel carries TCP
    stop_client
    client_cfg "$1"
    "$BIN" client -c "$tmp/c.yaml" --disable-update-check >>"$tmp/client.log" 2>&1 &
    CLIENT_PID=$!
    local i
    for i in $(seq 1 40); do (exec 3<>/dev/tcp/127.0.0.1/"$sp") 2>/dev/null && break; sleep 0.25; done
    curl -fsS -m 15 --noproxy '' --socks5-hostname "127.0.0.1:$sp" "$turl" -o "$tmp/out" 2>>"$tmp/client.log"
  }

  if [[ -n "$pw" ]]; then
    run_client "$pw"; mark $? "туннель: TCP (HTTPS через VPN)"
    local exit_ip
    exit_ip=$(sed -n 's/^ip=//p' "$tmp/out" 2>/dev/null | head -1)
    [[ -n "$exit_ip" ]] && say "  ${D}внешний IP через VPN: $exit_ip$C0"

    python3 - "$sp" "$udp_dns" "$stun" >"$tmp/udp.log" 2>&1 <<'PY'
import random, socket, struct, sys
sp, dns, stun = int(sys.argv[1]), sys.argv[2], sys.argv[3]
t = socket.create_connection(("127.0.0.1", sp), 5)
t.sendall(b"\x05\x01\x00"); assert t.recv(2) == b"\x05\x00"
t.sendall(b"\x05\x03\x00\x01\x00\x00\x00\x00\x00\x00")
r = t.recv(32); assert r[1] == 0, r
rport = struct.unpack(">H", r[8:10])[0]
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.settimeout(3)
def ask(atyp_addr, port, payload):
    for _ in range(4):
        u.sendto(b"\x00\x00\x00" + atyp_addr + struct.pack(">H", port) + payload, ("127.0.0.1", rport))
        try:
            d, _ = u.recvfrom(4096)
        except socket.timeout:
            continue
        a = d[3]
        off = 10 if a == 1 else (22 if a == 4 else 7 + d[4])
        return d[off:]
    raise SystemExit("no answer")
# DNS over UDP (port 53)
qid = random.randint(0, 65535)
q = struct.pack(">HHHHHH", qid, 0x0100, 1, 0, 0, 0) + b"".join(bytes([len(p)]) + p.encode() for p in "example.com".split(".")) + b"\x00\x00\x01\x00\x01"
d = ask(b"\x01" + socket.inet_aton(dns), 53, q)
assert struct.unpack(">H", d[:2])[0] == qid and struct.unpack(">H", d[6:8])[0] > 0, "bad DNS answer"
print("dns ok")
# STUN on a high UDP port (like voice calls)
host, port = stun.rsplit(":", 1)
tid = bytes(random.getrandbits(8) for _ in range(12))
d = ask(b"\x03" + bytes([len(host)]) + host.encode(), int(port), struct.pack(">HHI", 1, 0, 0x2112A442) + tid)
assert d[:2] == b"\x01\x01" and d[8:20] == tid, "bad STUN answer"
print("stun ok")
PY
    grep -q "dns ok" "$tmp/udp.log"; mark $? "туннель: UDP — DNS ($udp_dns:53)"
    grep -q "stun ok" "$tmp/udp.log"; mark $? "туннель: UDP — STUN ($stun), как голос в Discord"

    curl -fsS -m 5 --noproxy '' --socks5-hostname "127.0.0.1:$sp" "http://$LISTEN/" -o /dev/null 2>/dev/null
    [[ $? -ne 0 ]]; mark $? "из туннеля закрыты сервисы самого сервера (127.0.0.1)"

    r=$(apicall recreate-client "{\"email\":\"$email\"}") || true
    pw2=$(printf '%s' "$r" | jget password 2>/dev/null || true)
    [[ -n "$pw2" && "$pw2" != "$pw" ]]; mark $? "API: ключ пересоздан (новый пароль и порт)"
    run_client "$pw2"; mark $? "новый ключ работает"
    run_client "$pw" 2>/dev/null
    [[ $? -ne 0 ]]; mark $? "старый ключ отклоняется"
  fi
  stop_client
  apicall delete-client "{\"email\":\"$email\"}" >/dev/null 2>&1 || true
  if ((bad_n)); then
    cp "$tmp/client.log" /var/log/hy2server-selftest.log 2>/dev/null || true
    cat "$tmp/udp.log" >>/var/log/hy2server-selftest.log 2>/dev/null || true
    printf '\n  %s%d из %d проверок не прошли%s (журнал: /var/log/hy2server-selftest.log)\n' "$RD" "$bad_n" $((ok_n + bad_n)) "$C0"
  else
    printf '\n  %sвсе %d проверок пройдены%s\n' "$GR" "$ok_n" "$C0"
  fi
  rm -rf "$tmp"
  set -e
  trap 'on_err $LINENO' ERR
  return $((bad_n > 0))
}

# ------------------------------------------------------------- the end
summary() {
  load_conf
  local api_host=${API_DOMAIN:-$DOMAIN} scheme=https
  [[ -n "$(conf_get api_over_http)" ]] && scheme=http
  printf '\n  %s━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%s\n' "$SKY" "$C0"
  printf '  %s✓ hy2server готов%s   %s%s%s\n' "$GR$B" "$C0" "$SKY" "$BRAND" "$C0"
  printf '  %s━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%s\n\n' "$SKY" "$C0"
  printf '  Сервер      %s%s%s  UDP %s%s\n' "$B" "$DOMAIN" "$C0" "$PORT" "${HOP_RANGE:+ (+ прыжки $HOP_RANGE)}"
  printf '  API         %s://%s/api/   (create-client / recreate-client)\n' "$scheme" "$api_host"
  printf '  API-ключ    %s%s%s\n\n' "$B" "$API_KEY" "$C0"
  python3 "$LIB/hy2api.py" hy2tui 2>/dev/null | sed '1d' || true
  printf '  %sКлюч для телефона (v2rayNG, Hiddify…):%s  hy2ctl add phone\n' "$B" "$C0"
  printf '  %sВсе команды:%s hy2ctl help    %sСостояние:%s hy2ctl status    %sПроверка:%s hy2ctl test\n\n' "$B" "$C0" "$B" "$C0" "$B" "$C0"
  if [[ -n "${SSH_CHANGED:-}" ]]; then
    printf '  %s┃ SSH теперь на порту %s — проверь вход в новом окне, прежде чем закрыть это.%s\n\n' "$YE$B" "$SSH_CHANGED" "$C0"
  fi
}

do_install() {
  need_root
  : >"$LOG"
  banner
  if [[ -f "$CONF" ]]; then
    warn "hy2server уже установлен на этом сервере"
    if yesno "Обновить ядро и hy2server, сохранив ключи и настройки" Y "${HY2_UPDATE:-}"; then do_update; return; fi
    yesno "Настроить заново (выданные ключи сохранятся)" N "" || exit 0
  fi
  STEPS=10
  step "Проверка системы"
  check_os
  questions
  PORT=${HY2_PORT:-443}
  step "Пакеты"
  apt_install
  tune_sysctl
  step "Порты"
  free_ports
  step "Ядро Hysteria2"
  install_core
  step "API ключей и сайт-прикрытие"
  make_dirs
  fetch_self
  make_selfsigned
  write_conf_new
  write_hysteria_yaml
  write_units
  spin "Запускаю hy2api и Hysteria" start_services
  open_firewall
  step "Сертификат для $DOMAIN (SNI = домен)"
  cert_step
  step "SSH"
  if [[ -n "$NEW_SSH" ]]; then set_ssh_port "$NEW_SSH"; else ok "порт SSH не меняю ($(current_ssh_port))"; fi
  if ((F2B)); then fail2ban_on; fi
  step "Самопроверка"
  selftest || warn "есть ошибки — см. выше; сервер всё равно запущен"
  step "Готово"
  summary
}

do_update() {
  need_root
  [[ -f "$CONF" ]] || die "hy2server не установлен — запусти без аргументов"
  if [[ -z "${HY2_REEXEC:-}" && "$SRC_DIR" == "$LIB" ]]; then
    local t
    t=$(mktemp -d)
    if curl -fsSL --retry 4 --retry-all-errors -o "$t/install.sh" "$RAW/install.sh" 2>>"$LOG"; then
      HY2_REEXEC=1 exec bash "$t/install.sh" update
    fi
    warn "не скачал свежий install.sh — обновляю текущим"
  fi
  STEPS=3 STEP=0
  check_os >/dev/null
  step "Обновляю ядро Hysteria2"
  install_core
  step "Обновляю hy2server"
  load_conf
  API_DOMAIN=$(conf_get api_domain)
  fetch_self
  conf_set version "$HY2S_VERSION"
  write_hysteria_yaml
  write_units
  spin "Перезапускаю службы" start_services
  step "Самопроверка"
  selftest || true
  printf '\n'
}

do_cert() {
  need_root
  load_conf
  EMAIL=${HY2_EMAIL:-}
  cert_step
  systemctl reload hy2api >>"$LOG" 2>&1 || true
  [[ -z "$(conf_get insecure)" ]] && say "${D}Ключи с insecure=1 перестанут подключаться — hy2tui сам получит новые (или: hy2ctl renew ИМЯ).$C0"
}

do_uninstall() {
  need_root
  local purge=0
  [[ "${1:-}" == --purge ]] && purge=1
  yesno "Удалить hy2server (Hysteria и API)$([[ $purge == 1 ]] && echo ' вместе с ключами и сертификатом')" N "${HY2_YES:-}" || exit 0
  systemctl disable --now hy2-server hy2api hy2-porthop >>"$LOG" 2>&1 || true
  rm -f /etc/systemd/system/{hy2-server,hy2api,hy2-porthop}.service /usr/local/bin/hy2ctl /etc/sysctl.d/99-hy2server.conf
  systemctl daemon-reload
  nft delete table inet hy2hop 2>/dev/null || true
  rm -rf "$LIB"
  if ((purge)); then
    certbot delete --cert-name "$CERT_NAME" --non-interactive >>"$LOG" 2>&1 || true
    rm -rf "$ETC" "$VAR"
    rm -f /etc/fail2ban/jail.d/hy2server.local
    userdel hy2 2>/dev/null || true
    ok "удалено полностью"
  else
    ok "удалено; ключи и настройки остались в $ETC и $VAR (совсем: uninstall --purge)"
  fi
}

main() {
  local cmd=${1:-install}
  [[ $# -gt 0 ]] && shift
  case "$cmd" in
    install) do_install ;;
    update) do_update ;;
    test | selftest) need_root; selftest ;;
    cert) do_cert ;;
    ssh-port) need_root; [[ -n "${1:-}" ]] || die "укажи порт: hy2ctl ssh-port 2222"; set_ssh_port "$1" ;;
    fail2ban) need_root; case "${1:-on}" in on) fail2ban_on ;; off) fail2ban_off ;; *) die "fail2ban on|off" ;; esac ;;
    uninstall) do_uninstall "$@" ;;
    version) echo "hy2server $HY2S_VERSION" ;;
    *) die "неизвестная команда: $cmd (install | update | test | cert | ssh-port N | fail2ban on|off | uninstall)" ;;
  esac
}

main "$@"
