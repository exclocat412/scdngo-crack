#!/usr/bin/env bash
#============================================================
# SCDN(gocdn)主控一键安装脚本 —— lin.cdnfly.vip 安装通道
#
# 最简用法(PostgreSQL/Redis 自动安装,面板 nginx 自动配置,仅传授权码):
#   curl -fsSL "https://lin.cdnfly.vip/install/master.sh?key=<授权码>" | bash -s -- --key <授权码>
#
# 完整参数:
#   --key <授权码>           必填,安装通道唯一凭据
#   --dsn  <postgres://...>  既有 PostgreSQL(缺省自动安装本地 PostgreSQL 并生成 DSN)
#   --redis <host:6379>      既有 Redis(缺省自动安装本地 Redis)
#   --no-clickhouse          不安装 ClickHouse(日志/指标明细库默认随装并接通;
#                            小内存/自管 CH 场景显式关闭,用户端日志页走 PG 兜底)
#   --master-key <64位hex>   主密钥(缺省自动生成随机 32B hex,务必事后备份 /opt/scdn/env)
#   --acme-email <email>     ACME 注册邮箱(证书申请;不配则申请证书接口返回"未配置"提示)
#   --base <url>             下载基址(默认 https://lin.cdnfly.vip;也可 SCDN_INSTALL_BASE 覆盖)
#   --target <target>        交付目标(默认 prod,只下载该 target 的安装包与资产)
#
# 面板:自动装 nginx,用户端 http://IP/(80),管理后台 http://IP:<随机端口>(重装沿用)。
#
# 系统兼容:Ubuntu/Debian(apt)与 CentOS/RHEL/Rocky/Alma/Anolis/腾讯/开放麒麟系(dnf/yum),
# 自动识别发行版与包管理器;PostgreSQL < 14 时自动改走 PGDG 官方源安装 PG 14。
#
# 幂等:重复执行不炸——已安装时跳过端口检查/建库 seed,只升级二进制并重启服务。
#============================================================
set -euo pipefail

# ---------- 默认配置 ----------
BASE="${SCDN_INSTALL_BASE:-https://lin.cdnfly.vip}"   # 下载基址(环境变量可覆盖)
PREFIX="${SCDN_INSTALL_PREFIX:-/opt/scdn}"            # 安装目录
KEY=""          # 授权码(必填,安装通道唯一凭据)
DSN=""          # PostgreSQL DSN(--dsn;已装过可从 env 沿用;空=自动安装)
REDIS=""        # Redis 地址(--redis;同上;空=自动安装)
MASTER_KEY=""   # 主密钥(--master-key;空=自动生成)
ACME_EMAIL=""   # ACME 注册邮箱(--acme-email;空=不配,申请证书接口会提示未配置)
WITH_CH=0       # 破解版默认不装 ClickHouse,用 PostgreSQL 兜底日志;--with-clickhouse 可开启
CH_EXPLICIT=0   # 是否显式传了 --with-clickhouse/--no-clickhouse
TARGET="prod"   # 交付目标(--target;旧安装命令默认 prod)

log()  { printf '\033[1;32m[install]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[fail]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------- 参数解析 ----------
while [ $# -gt 0 ]; do
  case "$1" in
    --key)             KEY="${2:-}";        shift 2;;
    --dsn)             DSN="${2:-}";        shift 2;;
    --redis)           REDIS="${2:-}";      shift 2;;
    --master-key)      MASTER_KEY="${2:-}"; shift 2;;
    --acme-email)      ACME_EMAIL="${2:-}"; shift 2;;
    --base)            BASE="${2:-}";       shift 2;;
    --target)          TARGET="${2:-}";     shift 2;;
    --with-clickhouse) WITH_CH=1; CH_EXPLICIT=1; shift;;  # 兼容旧参数(现默认开)
    --no-clickhouse)   WITH_CH=0; CH_EXPLICIT=1; shift;;
    *) die "未知参数: $1(支持 --key/--dsn/--redis/--master-key/--base/--target/--acme-email/--with-clickhouse/--no-clickhouse)";;
  esac
done
case "$TARGET" in
  *[!A-Za-z0-9._-]*|""|"."|"..") die "非法交付 target: $TARGET";;
esac

log "步骤 1/11 环境自检(target=$TARGET)"

# 必须 root(要写 /opt、/etc/systemd、跑 systemctl、装系统包)
[ "$(id -u)" = "0" ] || die "必须以 root 执行(curl ... | sudo bash -s -- ...)"

# 必须 systemd 系统
command -v systemctl >/dev/null 2>&1 || die "未找到 systemctl:本脚本仅支持 systemd 系统"

# 架构必须为 amd64(安装包只发布 x86_64 构建)
ARCH="$(uname -m)"
[ "$ARCH" = "x86_64" ] || die "仅支持 amd64(x86_64)架构,当前: $ARCH"

# 内存 ≥ 1GB(三进程 + Redis 客户端缓冲的底线;带 ClickHouse 建议 ≥ 2GB)
MEM_KB="$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
[ "${MEM_KB:-0}" -ge 1048576 ] || die "内存不足 1GB(当前 $((MEM_KB / 1024))MB)"
log "  内存 $((MEM_KB / 1024))MB,通过"

# ---------- 发行版/包管理器识别 ----------
OS_ID="unknown"; OS_VER="0"; PKG=""
[ -r /etc/os-release ] && . /etc/os-release
OS_ID="${ID:-unknown}"; OS_VER="${VERSION_ID:-0}"
case "$OS_ID" in
  ubuntu|debian|kylin|uos) PKG=apt ;;
  centos|rhel|rocky|almalinux|ol|anolis|opencloudos|tencentos)
    if   command -v dnf >/dev/null 2>&1; then PKG=dnf
    elif command -v yum >/dev/null 2>&1; then PKG=yum
    else die "未找到 dnf/yum 包管理器($OS_ID $OS_VER)"; fi ;;
  *)
    if   command -v apt-get >/dev/null 2>&1; then PKG=apt
    elif command -v dnf      >/dev/null 2>&1; then PKG=dnf
    elif command -v yum      >/dev/null 2>&1; then PKG=yum
    else die "不支持的系统: $OS_ID $OS_VER(支持 Ubuntu/Debian/CentOS/RHEL/Rocky/Alma 等)"; fi ;;
esac
log "  系统 $OS_ID $OS_VER(包管理器 $PKG)"

# ---------- 通用工具(包管理/环境读取/CPU与网络探测) ----------
APT_UPDATED=0
APT_HEALED=0

# 清理历史安装失败残留的损坏/半配置 ClickHouse 软件包(常见于旧 CPU 安装 AVX2 包触发 SIGILL 132 后卡死 dpkg)
apt_purge_clickhouse() {
  [ "$PKG" = "apt" ] || return 0
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1
  dpkg --remove --force-remove-reinstreq --force-depends \
    clickhouse-server clickhouse-client clickhouse-common-static clickhouse-common-static-dbg >/dev/null 2>&1 || true
  dpkg --purge --force-all \
    clickhouse-server clickhouse-client clickhouse-common-static clickhouse-common-static-dbg >/dev/null 2>&1 || true
  rm -f /etc/apt/sources.list.d/clickhouse.list
  dpkg --configure -a >/dev/null 2>&1 || true
}

rpm_purge_clickhouse() {
  [ "$PKG" != "apt" ] || return 0
  rpm -e --nodeps --noscripts clickhouse-server clickhouse-client clickhouse-common-static >/dev/null 2>&1 || true
  rm -f /etc/yum.repos.d/clickhouse.repo
}

apt_heal_broken_clickhouse() {
  [ "$PKG" = "apt" ] || return 0
  [ "$APT_HEALED" = "0" ] || return 0
  APT_HEALED=1
  command -v dpkg-query >/dev/null 2>&1 || return 0
  local broken
  broken="$(dpkg-query -W -f='${Package}\t${Status}\n' 'clickhouse-*' 2>/dev/null \
    | awk -F'\t' '$2 != "" && $2 != "install ok installed" && $2 != "deinstall ok config-files" && $2 !~ /not-installed$/ {print $1}' || true)"
  [ -n "$broken" ] || return 0
  warn "  检测到历史残留损坏的 ClickHouse 软件包(${broken//$'\n'/ }),自动清理以恢复 dpkg..."
  apt_purge_clickhouse
}

# 非致命安装入口(可供可选依赖与回退逻辑使用;apt 自动等锁+非交互+免 needrestart 中断)
pkg_install_try() {
  [ $# -gt 0 ] || return 0
  if [ "$PKG" = "apt" ]; then
    apt_heal_broken_clickhouse
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1
    local apt_opts=(-o DPkg::Lock::Timeout=120 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
    if [ "$APT_UPDATED" = "0" ]; then
      apt-get "${apt_opts[@]}" update -y -qq || return 1
      APT_UPDATED=1
    fi
    apt-get "${apt_opts[@]}" install -y -qq "$@" || return 1
  else
    "$PKG" install -y "$@" || return 1
  fi
}

pkg_install() { # <包...> 统一安装入口(失败终止)
  pkg_install_try "$@" || die "软件包安装失败: $*(网络/软件源或包管理器状态异常)"
}

# 纯 bash 安全解析 systemd EnvironmentFile(防未加引号的 DSN 含 & 被 bash 后台截断)
load_env_file_safe() {
  local env_file="$1" line trimmed key val first last
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    trimmed="${line#"${line%%[![:space:]]*}"}"
    [ -z "$trimmed" ] && continue
    case "$trimmed" in \#*|\;*) continue;; esac
    case "$trimmed" in
      export[[:space:]]*)
        trimmed="${trimmed#export}"
        trimmed="${trimmed#"${trimmed%%[![:space:]]*}"}"
        ;;
    esac
    case "$trimmed" in *=*) ;; *) continue;; esac
    key="${trimmed%%=*}"
    val="${trimmed#*=}"
    key="${key%"${key##*[![:space:]]}"}"
    printf '%s' "$key" | grep -Eq '^[A-Za-z_][A-Za-z0-9_]*$' || continue
    if [ "${#val}" -ge 2 ]; then
      first="${val:0:1}"
      last="${val: -1}"
      if [ "$first" = '"' ] && [ "$last" = '"' ]; then
        val="${val:1:${#val}-2}"
        val="${val//\\\"/\"}"
        val="${val//\\\\/\\}"
      elif [ "$first" = "'" ] && [ "$last" = "'" ]; then
        val="${val:1:${#val}-2}"
      fi
    fi
    export "$key=$val"
  done < "$env_file"
}

# 检测 x86-64-v3 微架构指令集(ClickHouse 26.6+ 官方 deb/rpm 默认要求 AVX2+BMI1/2+FMA+F16C+MOVBE)
cpu_supports_x86_64_v3() {
  local cpuinfo="${SCDN_CPUINFO_FILE:-/proc/cpuinfo}"
  [ -r "$cpuinfo" ] || return 1
  awk '
    /^flags[[:space:]]*:/ {
      for (i = 1; i <= NF; i++) f[$i] = 1
      found = 1
      exit
    }
    END {
      if (found && f["avx2"] && f["bmi1"] && f["bmi2"] && f["fma"] && f["f16c"] && f["movbe"] && f["sse4_2"] && f["popcnt"])
        exit 0
      exit 1
    }
  ' "$cpuinfo"
}

# 检测宿主机是否启用 IPv6(ipv6.disable=1 或 sysctl 禁用时跳过 nginx listen [::])
has_ipv6() {
  [ -f /proc/net/if_inet6 ] || return 1
  [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)" != "1" ]
}

# 依赖:curl(下载)/ xz + tar(解压 .tgz)/ sha256sum(校验)/ ca-certificates(HTTPS);缺则按发行版包名安装
NEED_PKGS=()
command -v curl      >/dev/null 2>&1 || NEED_PKGS+=(curl)
command -v tar       >/dev/null 2>&1 || NEED_PKGS+=(tar)
command -v sha256sum >/dev/null 2>&1 || NEED_PKGS+=(coreutils)
if ! command -v xz >/dev/null 2>&1; then
  if [ "$PKG" = "apt" ]; then NEED_PKGS+=(xz-utils); else NEED_PKGS+=(xz); fi
fi
if [ "$PKG" = "apt" ]; then
  [ -f /etc/ssl/certs/ca-certificates.crt ] || NEED_PKGS+=(ca-certificates)
else
  [ -f /etc/pki/tls/certs/ca-bundle.crt ] || NEED_PKGS+=(ca-certificates)
fi
if [ ${#NEED_PKGS[@]} -gt 0 ]; then
  log "  安装缺失依赖: ${NEED_PKGS[*]}"
  pkg_install "${NEED_PKGS[@]}"
fi
# 即使基础依赖均已存在,在 apt 系统上也提前自愈历史损坏的 clickhouse dpkg 状态
apt_heal_broken_clickhouse
log "  依赖 curl/xz/tar/sha256sum 齐备"

# 已安装判定:env 存在即视为重装/升级(跳过端口检查与 seed)
FRESH=1
[ -f "$PREFIX/env" ] && FRESH=0

# 端口占用检查(仅首装;重装时本服务自己占着端口,属正常)
port_busy() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
if [ "$FRESH" = "1" ]; then
  PORTS_BAD=0
  for p in 80 8080 8443 9443 9444 18080; do
    if port_busy "$p"; then
      warn "  端口 $p 已被占用,占用进程:"
      ss -ltnp 2>/dev/null | grep -E "[.:]${p}[[:space:]]" >&2 || true
      PORTS_BAD=1
    fi
  done
  [ "$PORTS_BAD" = "0" ] || die "端口被占用(80/8080/8443/9443/9444/18080 必须全部空闲),请先释放"
  log "  端口 80/8080/8443/9443/9444/18080 全部空闲"
fi

# ---------- 既有安装沿用配置 ----------
if [ "$FRESH" = "0" ]; then
  log "检测到既有安装($PREFIX/env),未传参数将从 env 沿用"
  load_env_file_safe "$PREFIX/env"
  DSN="${DSN:-${SCDN_PG_DSN:-}}"
  REDIS="${REDIS:-${SCDN_REDIS_ADDR:-}}"
fi

tcp_ok() { (exec 3<>"/dev/tcp/$1/$2") 2>/dev/null; }
wait_tcp() { # <host> <port> [seconds=15]
  local host="$1" port="$2" max="${3:-15}" i=0
  while [ "$i" -lt "$max" ]; do
    tcp_ok "$host" "$port" && return 0
    sleep 1
    i=$((i + 1))
  done
  tcp_ok "$host" "$port"
}

# ---------- PostgreSQL 就绪(未提供 --dsn 时自动安装) ----------
# 从 postgres://user:pass@host:port/db?... 解析 host:port
dsn_hostport() {
  local hp="$1"
  hp="${hp#postgres://}"
  hp="${hp#postgresql://}"
  case "$hp" in *@*) hp="${hp##*@}";; esac  # 去掉用户信息(密码可含 @,剥到最后一个)
  hp="${hp%%/*}"                             # 去掉 /库名
  hp="${hp%%\?*}"                            # 去掉 ?参数
  case "$hp" in *:*) ;; *) hp="${hp}:5432";; esac   # 无端口补默认
  printf '%s' "$hp"
}
pg_find_psql() {
  if command -v psql >/dev/null 2>&1; then
    command -v psql
    return 0
  fi
  local v
  for v in 18 17 16 15 14; do
    if [ -x "/usr/pgsql-${v}/bin/psql" ]; then
      printf '%s' "/usr/pgsql-${v}/bin/psql"
      return 0
    fi
  done
  return 1
}
pg_ver_major() { # postgres 主版本(空=未安装;awk 单进程避免 pipefail SIGPIPE)
  local bin
  bin="$(pg_find_psql 2>/dev/null || true)"
  [ -n "$bin" ] || return 0
  "$bin" --version 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i ~ /^[0-9]+(\.[0-9]+)*$/){split($i,a,"."); print a[1]; exit}}'
}
pg_unit_exists() {
  local u="$1"
  [ -f "/etc/systemd/system/${u}.service" ] \
    || [ -f "/usr/lib/systemd/system/${u}.service" ] \
    || [ -f "/lib/systemd/system/${u}.service" ]
}
pg_detect_service() {
  if [ "$PKG" = "apt" ]; then
    printf 'postgresql'
    return 0
  fi
  local v
  for v in 18 17 16 15 14; do
    if pg_unit_exists "postgresql-${v}"; then
      printf 'postgresql-%s' "$v"
      return 0
    fi
  done
  printf 'postgresql'
}
pg_service_ctl() { # 启动并自启 PG 服务(发行版服务名/初始化差异收口)
  local svc
  svc="$(pg_detect_service)"
  if [ "$PKG" = "apt" ]; then
    systemctl enable --now "$svc" >/dev/null 2>&1 || systemctl restart "$svc"
  else
    case "$svc" in
      postgresql-*)
        local pv="${svc#postgresql-}"
        [ -d "/usr/pgsql-${pv}/bin" ] && export PATH="/usr/pgsql-${pv}/bin:$PATH"
        [ -f "/var/lib/pgsql/${pv}/data/PG_VERSION" ] \
          || "/usr/pgsql-${pv}/bin/postgresql-${pv}-setup" initdb >/dev/null 2>&1 || true
        ;;
      *)
        [ -f /var/lib/pgsql/data/PG_VERSION ] || postgresql-setup --initdb >/dev/null 2>&1 || true
        ;;
    esac
    systemctl enable --now "$svc" >/dev/null 2>&1 || systemctl restart "$svc"
  fi
}
pg_apt_candidate_major() {
  if [ "$APT_UPDATED" = "0" ]; then
    apt_heal_broken_clickhouse
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1
    apt-get -o DPkg::Lock::Timeout=120 update -y -qq >/dev/null 2>&1 && APT_UPDATED=1 || true
  fi
  apt-cache policy postgresql 2>/dev/null | awk '/Candidate:/{v=$2; sub(/^[0-9]+:/,"",v); sub(/^[^0-9]*/,"",v); sub(/[^0-9].*$/,"",v); print v; exit}'
}
pg_setup_pgdg_apt() {
  pkg_install_try postgresql-common ca-certificates curl gnupg || return 1
  if [ -x /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh ]; then
    # -y 非交互执行(禁用 yes | 管道避免 set -o pipefail 触发 SIGPIPE 141)
    if /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y >/dev/null 2>&1; then
      APT_UPDATED=0
      return 0
    fi
  fi
  local codename="${VERSION_CODENAME:-}"
  [ -n "$codename" ] || codename="$(awk -F= '/^VERSION_CODENAME=/{gsub(/"/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null || true)"
  [ -n "$codename" ] || return 1
  mkdir -p /usr/share/keyrings
  curl -fsSL --retry 3 https://www.postgresql.org/media/keys/ACCC4CF8.asc \
    | gpg --batch --yes --dearmor -o /usr/share/keyrings/pgdg-keyring.gpg || return 1
  printf 'deb [signed-by=/usr/share/keyrings/pgdg-keyring.gpg] https://apt.postgresql.org/pub/repos/apt %s-pgdg main\n' "$codename" \
    > /etc/apt/sources.list.d/pgdg.list
  APT_UPDATED=0
}
pg_detect_el_major() {
  local elv=""
  if command -v rpm >/dev/null 2>&1; then
    elv="$(rpm -E '%{rhel}' 2>/dev/null || true)"
  fi
  if ! printf '%s' "$elv" | grep -Eq '^[0-9]+$'; then
    elv="${OS_VER%%.*}"
  fi
  if ! printf '%s' "$elv" | grep -Eq '^[0-9]+$'; then
    elv="9"
  fi
  printf '%s' "$elv"
}
pg_install_pkg14() { # 安装 PG 14+(优先发行版原生 14+,低版本再走 PGDG 官方源)
  if [ "$PKG" = "apt" ]; then
    local cand
    cand="$(pg_apt_candidate_major || true)"
    if [ -n "$cand" ] && [ "$cand" -ge 14 ] 2>/dev/null; then
      pkg_install postgresql
      if [ -n "$(pg_ver_major)" ] && [ "$(pg_ver_major)" -ge 14 ]; then return 0; fi
    fi
    log "  发行版 PostgreSQL 版本过低(${cand:-<14}),改用 PGDG 官方源安装 PostgreSQL 16/15/14"
    pg_setup_pgdg_apt || die "PGDG 源配置失败(网络问题;或手工安装 PostgreSQL 14+ 后用 --dsn 指定)"
    pkg_install_try postgresql-16 || pkg_install_try postgresql-15 || pkg_install postgresql-14
  else
    # RHEL/Rocky/Alma/Anolis/OpenCloudOS/TencentOS:优先 AppStream 原生 14+(EL9 postgresql:16/15、EL10 默认 PG16),免依赖海外 PGDG 源
    if [ "$PKG" = "dnf" ]; then
      if "$PKG" -qy module reset postgresql >/dev/null 2>&1 \
        && ("$PKG" -qy module enable postgresql:16 >/dev/null 2>&1 || "$PKG" -qy module enable postgresql:15 >/dev/null 2>&1); then
        pkg_install_try postgresql-server || true
      else
        local native_ver
        native_ver="$("$PKG" info postgresql-server 2>/dev/null | awk '/^Version/{v=$3; sub(/\..*/,"",v); print v; exit}' || true)"
        if [ -n "$native_ver" ] && [ "$native_ver" -ge 14 ] 2>/dev/null; then
          pkg_install_try postgresql-server || true
        fi
      fi
      if [ -n "$(pg_ver_major)" ] && [ "$(pg_ver_major)" -ge 14 ]; then
        return 0
      fi
    fi
    local ELV pv
    ELV="$(pg_detect_el_major)"
    log "  尝试通过 PGDG 官方源(EL-${ELV})安装 PostgreSQL 16/15/14"
    pkg_install_try "https://download.postgresql.org/pub/repos/yum/reporpms/EL-${ELV}-x86_64/pgdg-redhat-repo-latest.noarch.rpm" \
      || die "PGDG 源安装失败(网络问题;或手工安装 PostgreSQL 14+ 后用 --dsn 指定)"
    "$PKG" -qy module disable postgresql >/dev/null 2>&1 || true   # EL8/9 模块屏蔽 PGDG 包
    pkg_install_try postgresql16-server || pkg_install_try postgresql15-server || pkg_install postgresql14-server
    for pv in 16 15 14; do
      if [ -d "/usr/pgsql-${pv}/bin" ]; then
        export PATH="/usr/pgsql-${pv}/bin:$PATH"
        [ -f "/var/lib/pgsql/${pv}/data/PG_VERSION" ] || "/usr/pgsql-${pv}/bin/postgresql-${pv}-setup" initdb >/dev/null 2>&1 || true
        break
      fi
    done
  fi
}
pg_fix_hba() { # TCP 回环密码认证:RHEL 系默认 ident,改 scram-sha-256(幂等)
  local PSQL_BIN HBA svc
  PSQL_BIN="$(pg_find_psql 2>/dev/null || echo psql)"
  HBA="$(su -s /bin/bash postgres -c "'$PSQL_BIN' -tAc 'show hba_file'" 2>/dev/null | tr -d ' \r')" || true
  [ -n "$HBA" ] && [ -f "$HBA" ] || return 0
  if grep -qE '^host[[:space:]]+all[[:space:]]+all[[:space:]]+(127\.0\.0\.1/32|::1/128)[[:space:]]+(ident|peer)' "$HBA"; then
    sed -i -E 's/^(host[[:space:]]+all[[:space:]]+all[[:space:]]+127\.0\.0\.1\/32[[:space:]]+)(ident|peer)/\1scram-sha-256/; s/^(host[[:space:]]+all[[:space:]]+all[[:space:]]+::1\/128[[:space:]]+)(ident|peer)/\1scram-sha-256/' "$HBA"
    svc="$(pg_detect_service)"
    systemctl reload "$svc" 2>/dev/null || pg_service_ctl
    log "  pg_hba 回环认证方式已调整为 scram-sha-256"
  fi
}

log "步骤 2/11 PostgreSQL 就绪"
if [ -n "$DSN" ]; then
  PG_HP="$(dsn_hostport "$DSN")"
  if tcp_ok "${PG_HP%%:*}" "${PG_HP##*:}"; then
    log "  使用既有 PostgreSQL($PG_HP),连通正常"
  else
    die "无法连接 PostgreSQL($PG_HP):请检查 DSN/网络/防火墙;或去掉 --dsn 由脚本自动安装本地 PostgreSQL"
  fi
else
  log "  未提供 --dsn,自动安装/配置本地 PostgreSQL"
  if ! tcp_ok 127.0.0.1 5432; then
    CUR_PG="$(pg_ver_major)"
    if [ -z "$CUR_PG" ] || [ "$CUR_PG" -lt 14 ] 2>/dev/null; then
      pg_install_pkg14
    fi
    pg_service_ctl
    wait_tcp 127.0.0.1 5432 15 || true
  fi
  tcp_ok 127.0.0.1 5432 || die "PostgreSQL 安装/启动失败,请查看 systemctl status $(pg_detect_service);或手工安装后用 --dsn 指定"
  VER="$(pg_ver_major)"
  [ "${VER:-0}" -ge 14 ] || die "PostgreSQL 版本过低($VER < 14):本系统发行版源无 14+,请手工安装 PostgreSQL 14+ 后用 --dsn 指定"
  pg_fix_hba
  PSQL_BIN="$(pg_find_psql 2>/dev/null || echo psql)"
  CREATEDB_BIN="$(dirname "$PSQL_BIN")/createdb"
  [ -x "$CREATEDB_BIN" ] || CREATEDB_BIN="createdb"
  PG_PASS="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  su -s /bin/bash postgres -c "'$PSQL_BIN' -v ON_ERROR_STOP=1 -q" <<SQL
DO \$\$
BEGIN
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'scdn') THEN
    ALTER ROLE scdn WITH LOGIN PASSWORD '$PG_PASS';
  ELSE
    CREATE ROLE scdn LOGIN PASSWORD '$PG_PASS';
  END IF;
END
\$\$;
SQL
  su -s /bin/bash postgres -c "'$PSQL_BIN' -tAc \"SELECT 1 FROM pg_database WHERE datname='scdn'\"" 2>/dev/null | grep -q 1 \
    || su -s /bin/bash postgres -c "'$CREATEDB_BIN' -O scdn scdn"
  DSN="postgres://scdn:${PG_PASS}@127.0.0.1:5432/scdn?sslmode=disable"
  log "  PostgreSQL $(pg_ver_major) 就绪(账号 scdn/库 scdn,随机密码已写入 $PREFIX/env)"
fi

# ---------- Redis 就绪(未提供 --redis 时自动安装) ----------
log "步骤 3/11 Redis 就绪"
if [ -n "$REDIS" ]; then
  REDIS_HP="$REDIS"; case "$REDIS_HP" in *:*) ;; *) REDIS_HP="${REDIS_HP}:6379";; esac
  if tcp_ok "${REDIS_HP%%:*}" "${REDIS_HP##*:}"; then
    log "  使用既有 Redis($REDIS_HP),连通正常"
  else
    die "无法连接 Redis($REDIS_HP):请检查地址/网络/防火墙;或去掉 --redis 由脚本自动安装本地 Redis"
  fi
else
  log "  未提供 --redis,自动安装本地 Redis"
  if ! tcp_ok 127.0.0.1 6379; then
    if ! command -v redis-server >/dev/null 2>&1; then
      if [ "$PKG" = "apt" ]; then
        pkg_install redis-server
      else
        # CentOS 7 需 EPEL;EL8+ AppStream 自带 redis 5/6/7(使用非致命尝试,免 EPEL 失败误杀)
        [ "$PKG" = "yum" ] && pkg_install_try epel-release || true
        pkg_install redis
      fi
    fi
    REDIS_SVC="redis"; [ "$PKG" = "apt" ] && REDIS_SVC="redis-server"
    systemctl enable --now "$REDIS_SVC" >/dev/null 2>&1 || systemctl restart "$REDIS_SVC" || true
    wait_tcp 127.0.0.1 6379 10 || true
    # 旧版 Redis(5/6.0) 默认 bind 127.0.0.1 ::1 在禁用 IPv6 的宿主机上会启动失败,自动改为 127.0.0.1
    if ! tcp_ok 127.0.0.1 6379; then
      for rconf in /etc/redis/redis.conf /etc/redis.conf; do
        if [ -f "$rconf" ] && grep -qE '^bind[[:space:]]+.*([[:space:]]|^)::1([[:space:]]|$)' "$rconf"; then
          sed -i -E 's/^(bind[[:space:]]+.*)[[:space:]]::1([[:space:]]|$)/\1\2/' "$rconf"
          log "  检测到宿主机无 IPv6 回环,已调整 $rconf 仅监听 127.0.0.1"
          systemctl restart "$REDIS_SVC" >/dev/null 2>&1 || true
          wait_tcp 127.0.0.1 6379 10 || true
          break
        fi
      done
    fi
  fi
  tcp_ok 127.0.0.1 6379 || die "Redis 安装/启动失败,请查看 systemctl status redis(redis-server);或手工安装后用 --redis 指定"
  RVER="$(redis-server --version 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i ~ /^v=[0-9]+/){sub(/^v=/,"",$i); sub(/\..*/,"",$i); print $i; exit}}')"
  if [ -n "$RVER" ] && [ "$RVER" -lt 6 ]; then
    warn "  Redis 版本 $RVER 低于推荐值 6(发行版源所限;可继续,建议日后升级)"
  fi
  REDIS="127.0.0.1:6379"
  log "  Redis 就绪(127.0.0.1:6379)"
fi

# ---------- ClickHouse(默认随装,--no-clickhouse 关闭) ----------
clickhouse_ensure_systemd() {
  if [ -f /etc/systemd/system/clickhouse-server.service ] \
    || [ -f /usr/lib/systemd/system/clickhouse-server.service ] \
    || [ -f /lib/systemd/system/clickhouse-server.service ]; then
    return 0
  fi
  cat > /etc/systemd/system/clickhouse-server.service <<'UNIT'
[Unit]
Description=ClickHouse Server (analytic DBMS for big data)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=clickhouse
Group=clickhouse
Restart=always
RestartSec=5
TimeoutStartSec=0
Environment=CLICKHOUSE_WATCHDOG_NO_FORWARD=1
RuntimeDirectory=clickhouse-server
ExecStart=/usr/bin/clickhouse-server --config=/etc/clickhouse-server/config.xml --pid-file=/run/clickhouse-server/clickhouse-server.pid
LimitNOFILE=500000

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload >/dev/null 2>&1 || true
}

clickhouse_install_compat() {
  # 官方 amd64compat 静态单二进制(plain x86-64 / SSE2 基线,无 AVX2/SSE4.2 要求,兼容 kvm64/qemu64/老至强 CPU)
  local branch="" b url="" ch_tmp
  branch="$(curl -fsSL --max-time 10 https://clickhouse.com/data/version_date.tsv 2>/dev/null \
    | awk -F'\t' '!found && $1 ~ /^v[0-9]+\.[0-9]+\..*-lts$/ {v=$1; sub(/^v/,"",v); split(v,a,"."); print a[1]"."a[2]; found=1}' || true)"
  for b in "$branch" "26.8" "master"; do
    [ -n "$b" ] || continue
    if curl -fsSI --max-time 15 "https://builds.clickhouse.com/${b}/amd64compat/clickhouse" >/dev/null 2>&1; then
      url="https://builds.clickhouse.com/${b}/amd64compat/clickhouse"
      branch="$b"
      break
    fi
  done
  [ -n "$url" ] || { warn "  无法探测 ClickHouse amd64compat 下载地址(网络问题)"; return 1; }
  log "  下载 ClickHouse 官方 amd64compat 兼容版(分支 $branch)..."
  ch_tmp="$(mktemp /tmp/clickhouse-compat.XXXXXX)"
  if ! curl -fSL --retry 3 --connect-timeout 15 --max-time 600 -o "$ch_tmp" "$url"; then
    rm -f "$ch_tmp"
    warn "  ClickHouse amd64compat 下载失败(网络问题)"
    return 1
  fi
  chmod 0755 "$ch_tmp"
  if ! "$ch_tmp" --version >/dev/null 2>&1; then
    rm -f "$ch_tmp"
    warn "  ClickHouse amd64compat 二进制无法在当前 CPU 运行"
    return 1
  fi
  if ! DEBIAN_FRONTEND=noninteractive "$ch_tmp" install --noninteractive; then
    rm -f "$ch_tmp"
    warn "  ClickHouse amd64compat 初始化安装失败"
    return 1
  fi
  rm -f "$ch_tmp"
  clickhouse_ensure_systemd
}

clickhouse_install_repo() {
  if [ "$PKG" = "apt" ]; then
    pkg_install_try ca-certificates gnupg || return 1
    if apt-cache show apt-transport-https >/dev/null 2>&1; then
      pkg_install_try apt-transport-https || true
    fi
    mkdir -p /usr/share/keyrings
    curl -fsSL --retry 3 https://packages.clickhouse.com/rpm/lts/repodata/repomd.xml.key \
      | gpg --batch --yes --dearmor -o /usr/share/keyrings/clickhouse-keyring.gpg || return 1
    printf 'deb [signed-by=/usr/share/keyrings/clickhouse-keyring.gpg arch=amd64] https://packages.clickhouse.com/deb lts main\n' \
      > /etc/apt/sources.list.d/clickhouse.list
    APT_UPDATED=0
    pkg_install_try clickhouse-server clickhouse-client || return 1
  else
    cat > /etc/yum.repos.d/clickhouse.repo <<'REPO'
[clickhouse]
name=ClickHouse LTS
baseurl=https://packages.clickhouse.com/rpm/lts/
enabled=1
gpgcheck=1
gpgkey=https://packages.clickhouse.com/rpm/lts/repodata/repomd.xml.key
REPO
    pkg_install_try clickhouse-server clickhouse-client || return 1
  fi
  command -v clickhouse-server >/dev/null 2>&1 && clickhouse-server --version >/dev/null 2>&1
}

CH_DSN=""
if [ "$WITH_CH" = "1" ]; then
  log "步骤 4/11 ClickHouse 安装"
  if tcp_ok 127.0.0.1 8123; then
    log "  检测到既有 ClickHouse(127.0.0.1:8123)"
    CH_DSN="http://127.0.0.1:8123"
  elif [ "${MEM_KB:-0}" -lt 1800000 ] && [ "$CH_EXPLICIT" = "0" ]; then
    warn "  当前内存 $((MEM_KB / 1024))MB 小于 2GB,自动跳过 ClickHouse(日志改走 PostgreSQL 兜底;如需强制安装请传 --with-clickhouse)"
  else
    CH_READY=0
    if command -v clickhouse-server >/dev/null 2>&1 && clickhouse-server --version >/dev/null 2>&1; then
      log "  检测到已安装且兼容当前 CPU 的 ClickHouse,直接启动"
      CH_READY=1
    elif cpu_supports_x86_64_v3; then
      log "  CPU 支持 x86-64-v3(AVX2),通过官方 LTS 仓库安装 ClickHouse"
      if clickhouse_install_repo; then
        CH_READY=1
      else
        warn "  ClickHouse 官方仓库安装失败或与当前环境不兼容,自动清理并回退至官方 amd64compat 兼容版..."
        apt_purge_clickhouse
        rpm_purge_clickhouse
        clickhouse_install_compat && CH_READY=1 || true
      fi
    else
      log "  当前 CPU 不支持 x86-64-v3(AVX2,常见于 kvm64/qemu64 或老至强),改用 ClickHouse 官方 amd64compat 兼容版(SSE2 基线)"
      apt_purge_clickhouse
      rpm_purge_clickhouse
      clickhouse_install_compat && CH_READY=1 || true
    fi

    if [ "$CH_READY" = "1" ]; then
      clickhouse_ensure_systemd
      systemctl enable --now clickhouse-server >/dev/null 2>&1 || systemctl restart clickhouse-server >/dev/null 2>&1 || true
      wait_tcp 127.0.0.1 8123 30 || true
    fi
    if tcp_ok 127.0.0.1 8123; then
      CH_DSN="http://127.0.0.1:8123"
      log "  ClickHouse 就绪(SCDN_CH_DSN=$CH_DSN 将写入 env)"
    else
      # 确保不留坏包阻塞用户后续 apt/yum 使用
      if [ "$PKG" = "apt" ]; then
        APT_HEALED=0
        apt_heal_broken_clickhouse
      fi
      warn "  ClickHouse 未就绪(请查看 journalctl -u clickhouse-server -n 30);本次主控将继续安装并自动使用 PostgreSQL 兜底日志,日后可按需补装"
    fi
  fi
fi

# ---------- 下载破解版安装包与解压 ----------
STEP=5; [ "$WITH_CH" = "1" ] || STEP=4
log "步骤 ${STEP}/11 下载破解版安装包(GitHub Release)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
BUNDLE_URL="${SCDN_CRACK_BUNDLE_URL:-https://github.com/exclocat412/scdngo-crack/releases/latest/download/scdn-crack-bundle.tar.gz}"
BUNDLE_SHA256="408cacd2efba1d921322d8f9e8c46d8dc9176e2d9a9115befd0c645ffb08ba31"
curl -fsSL --retry 3 -o "$TMP/scdn-crack-bundle.tar.gz" "$BUNDLE_URL" \
  || die "破解包下载失败(检查 GitHub 访问/Release 是否存在)"
ACTUAL="$(sha256sum "$TMP/scdn-crack-bundle.tar.gz" | awk '{print $1}')"
[ "$ACTUAL" = "$BUNDLE_SHA256" ] || die "破解包 sha256 不匹配(期望 $BUNDLE_SHA256,实际 $ACTUAL)"
STEP=$((STEP+1))
log "步骤 ${STEP}/11 解压到 $PREFIX"
mkdir -p "$PREFIX"
rm -rf -- "$PREFIX/web" "$PREFIX/bin"
tar -xzf "$TMP/scdn-crack-bundle.tar.gz" -C "$PREFIX"
chmod +x "$PREFIX"/bin/* 2>/dev/null || true
[ -x "$PREFIX/bin/master-api" ] || die "安装包结构异常:未找到 $PREFIX/bin/master-api"
ln -sfn . "$PREFIX/web/console/dist"
ln -sfn . "$PREFIX/web/admin/dist"
mkdir -p "$PREFIX/geoip"
tar --no-same-owner -xzf "$PREFIX/packs/geoip.tgz" -C "$PREFIX/geoip" || die "geoip 解压失败"
[ -s "$PREFIX/geoip/ipv4.db" ] && [ -s "$PREFIX/geoip/ipv6.db" ] || die "geoip 缺少有效数据库"
# 无授权状态:不写任何 SCDN_LICENSE_KEY

# ---------- 写配置 env ----------
STEP=$((STEP+1))
# 面板对外 IP 提前探测(严格校验 IPv4/IPv6 格式防外部探测注入 env/nginx)
IP_RAW="$(curl -4 -fsSL --max-time 3 https://api.ipify.org 2>/dev/null \
  || curl -4 -fsSL --max-time 3 https://ifconfig.me/ip 2>/dev/null \
  || curl -fsSL --max-time 3 https://api.ipify.org 2>/dev/null || true)"
if printf '%s' "$IP_RAW" | grep -Eq '^[0-9a-fA-F.:]{3,45}$'; then
  IP="$IP_RAW"
else
  IP=""
fi
[ -n "$IP" ] || IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)"
[ -n "$IP" ] || IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
printf '%s' "$IP" | grep -Eq '^[0-9a-fA-F.:]{3,45}$' || IP="<服务器IP>"
URL_IP="$IP"
case "$IP" in *:*) URL_IP="[$IP]";; esac
if [ "$FRESH" = "1" ]; then
  log "步骤 ${STEP}/11 写入 $PREFIX/env"
  [ -n "$MASTER_KEY" ] || MASTER_KEY="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  (umask 077; cat > "$PREFIX/env" <<EOF
# SCDN 主控环境配置(一键安装生成,务必备份;MasterKey 丢失=密文不可解)
SCDN_PG_DSN=$DSN
SCDN_REDIS_ADDR=$REDIS
SCDN_MASTER_KEY=$MASTER_KEY
SCDN_COOKIE_SECURE=0
# 节点接入地址(节点管理「安装命令」的 --master 目标与 install.sh 下载主机;
# 有域名建议在 系统配置→维护升级→节点接入地址 改域名)
SCDN_NODE_MASTER_ADDR=$URL_IP:9443
EOF
  )
  # ACME 注册邮箱(证书申请;未传不写,申请证书接口会给出"未配置"提示)
  [ -n "$ACME_EMAIL" ] && printf '\n# ACME 注册邮箱\nSCDN_ACME_EMAIL=%s\n' "$ACME_EMAIL" >> "$PREFIX/env"
  # 明细库配置(CH_DSN 与 sink 模式一并写入;--no-clickhouse 或 CH 装不上时不写)
  if [ -n "$CH_DSN" ]; then
    printf 'SCDN_CH_DSN=%s\nSCDN_LOG_SINK=clickhouse\n' "$CH_DSN" >> "$PREFIX/env"
  fi
  chmod 600 "$PREFIX/env"
else
  log "步骤 ${STEP}/11 env 已存在,沿用不覆盖(缺失键自动补齐)"
  # ClickHouse 回填(默认随装/重装时):CH 已装但 env 缺配置则补齐;
  # 已配过 SCDN_CH_DSN 不动(防覆盖人工调整);显式 --no-clickhouse 不回填。
  if [ "$WITH_CH" = "1" ] && tcp_ok 127.0.0.1 8123; then
    if ! grep -q "^SCDN_CH_DSN=" "$PREFIX/env"; then
      printf '\n# ClickHouse 日志分析存储(--with-clickhouse 回填)\nSCDN_CH_DSN=http://127.0.0.1:8123\nSCDN_LOG_SINK=clickhouse\n' >> "$PREFIX/env"
      log "  已回填 ClickHouse 配置(SCDN_CH_DSN + SCDN_LOG_SINK=clickhouse)"
    fi
  fi
  # 节点接入地址回填(早期版本装机未写入;已有值不动——IP/域名可能被后台改过):
  # 缺失才补公网 IP,值为 127.0.0.1(无意义的默认占位)也视为缺失。
  if ! grep -q "^SCDN_NODE_MASTER_ADDR=" "$PREFIX/env" \
    || grep -q "^SCDN_NODE_MASTER_ADDR=127\.0\.0\.1" "$PREFIX/env"; then
    if grep -q "^SCDN_NODE_MASTER_ADDR=" "$PREFIX/env"; then
      sed -i "s|^SCDN_NODE_MASTER_ADDR=.*|SCDN_NODE_MASTER_ADDR=$URL_IP:9443|" "$PREFIX/env"
    else
      printf '\n# 节点接入地址(重装回填;后台 系统配置→维护升级 可改域名)\nSCDN_NODE_MASTER_ADDR=%s:9443\n' "$URL_IP" >> "$PREFIX/env"
    fi
    log "  已回填节点接入地址: $URL_IP:9443(安装命令不再用 127.0.0.1)"
  fi
fi
# 让 migrate/seed 继承 env(安全解析,防 DSN 含 & 被 bash 截断)
load_env_file_safe "$PREFIX/env"

# ---------- systemd 三单元 ----------
STEP=$((STEP+1))
log "步骤 ${STEP}/11 写入 systemd 单元(scdn-api/scdn-admin/scdn-node)"
write_unit() { # <unit名> <二进制名>
  cat > "/etc/systemd/system/$1.service" <<EOF
[Unit]
Description=SCDN $1
After=network.target

[Service]
Type=simple
WorkingDirectory=$PREFIX
EnvironmentFile=$PREFIX/env
ExecStart=$PREFIX/bin/$2
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
}
write_unit scdn-api   master-api
write_unit scdn-admin master-admin
write_unit scdn-node  master-node
systemctl daemon-reload
systemctl enable scdn-api scdn-admin scdn-node >/dev/null 2>&1 || true

# ---------- 面板 nginx(用户端 80 + 管理后台随机端口) ----------
STEP=$((STEP+1))
log "步骤 ${STEP}/11 面板 nginx 站点(用户端 80,管理后台随机端口)"

# 管理后台端口:重装沿用既有配置里的端口,首装随机挑空闲端口(20000-59999)
ADMIN_PORT=""
if [ -d /etc/nginx/sites-enabled ] && [ -f /etc/nginx/sites-enabled/scdn ]; then
  ADMIN_PORT="$(awk '/listen .*;/{gsub(/[^0-9]/,"",$2); if ($2+0>=10000) {print $2; exit}}' /etc/nginx/sites-enabled/scdn 2>/dev/null || true)"
elif [ -f /etc/nginx/conf.d/scdn.conf ]; then
  ADMIN_PORT="$(awk '/listen .*;/{gsub(/[^0-9]/,"",$2); if ($2+0>=10000) {print $2; exit}}' /etc/nginx/conf.d/scdn.conf 2>/dev/null || true)"
fi
if [ -z "$ADMIN_PORT" ]; then
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    p=$((20000 + RANDOM % 40000))
    port_busy "$p" || { ADMIN_PORT="$p"; break; }
  done
fi
[ -n "$ADMIN_PORT" ] || die "未能分配到管理后台随机端口(20000-59999 段全忙?)"
log "  管理后台端口: $ADMIN_PORT(请记录;重装沿用)"

command -v nginx >/dev/null 2>&1 || pkg_install nginx

# 仅在宿主机启用 IPv6 时生成 listen [::],防止 ipv6.disable=1 系统上 nginx 报 socket() [::]:80 failed (97)
LISTEN80_V6=""
LISTENADMIN_V6=""
if has_ipv6; then
  LISTEN80_V6=$'\n    listen [::]:80 default_server;'
  LISTENADMIN_V6=$'\n    listen [::]:'"$ADMIN_PORT"';'
fi

# 面板站点配置(与生产口径一致:console 80 + admin 随机端口,/api//admin-api/ 反代,
# SSE 日志流不缓冲,index.html 禁缓存 + assets 长缓存,SPA history 兜底)
read -r -d '' PANEL_CONF <<NGX || true
# SCDN 主控面板(一键安装生成)
server {
    listen 80 default_server;${LISTEN80_V6}
    server_name _;
    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options DENY always;
    add_header Content-Security-Policy "frame-ancestors 'self' http://$URL_IP:$ADMIN_PORT" always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;
    root $PREFIX/web/console;
    index index.html;
    gzip on;
    gzip_types text/css application/javascript application/json image/svg+xml;
    location /api/ {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 60s;
    }
    location ~ ^/api/sites/[^/]+/logs/stream {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 3600s;
    }
    location = /healthz { proxy_pass http://127.0.0.1:8080/healthz; }
    location = /cdnfly { return 302 /cdnfly/; }
    location = /cdnfly/index.html { add_header Cache-Control "no-cache, must-revalidate"; }
    location ^~ /cdnfly/assets/ { add_header Cache-Control "public, max-age=604800, immutable"; }
    location ^~ /cdnfly/ { try_files \$uri \$uri/ /cdnfly/index.html; }
    location = /index.html { add_header Cache-Control "no-cache, must-revalidate"; }
    location /assets/ { add_header Cache-Control "public, max-age=604800, immutable"; }
    location / { try_files \$uri \$uri/ /index.html; }
}
server {
    listen $ADMIN_PORT;${LISTENADMIN_V6}
    server_name _;
    client_max_body_size 2g;
    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options DENY always;
    add_header Content-Security-Policy "frame-ancestors 'none'" always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;
    root $PREFIX/web/admin;
    index index.html;
    gzip on;
    gzip_types text/css application/javascript application/json image/svg+xml;
    location = /admin-api/license { return 404; }
    location ^~ /admin-api/license/ { return 404; }
    location /admin-api/ {
        proxy_pass http://127.0.0.1:8443;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 60s;
    }
    location = /index.html { add_header Cache-Control "no-cache, must-revalidate"; }
    location /assets/ { add_header Cache-Control "public, max-age=604800, immutable"; }
    location / { try_files \$uri \$uri/ /index.html; }
}
NGX

# 备份冲突的 conf.d/default.conf(nginx.org 官方包或部分发行版自带 80 默认站)
if [ -f /etc/nginx/conf.d/default.conf ]; then
  mv -f /etc/nginx/conf.d/default.conf /etc/nginx/conf.d/default.conf.scdn-bak
fi
if [ -d /etc/nginx/sites-available ]; then
  # Debian/Ubuntu:sites 体系;摘掉发行版默认 80 站点防 default_server 冲突
  rm -f /etc/nginx/sites-enabled/default
  printf '%s\n' "$PANEL_CONF" > /etc/nginx/sites-available/scdn
  ln -sfn /etc/nginx/sites-available/scdn /etc/nginx/sites-enabled/scdn
else
  # RHEL 系:conf.d 体系;发行版 nginx.conf 内嵌默认 80 server,整体换极简主配置
  NGX_USER="nginx"
  id -u nginx >/dev/null 2>&1 || NGX_USER="www-data"
  id -u "$NGX_USER" >/dev/null 2>&1 || NGX_USER="nobody"
  [ -f /etc/nginx/nginx.conf ] && [ ! -f /etc/nginx/nginx.conf.scdn-bak ] \
    && cp /etc/nginx/nginx.conf /etc/nginx/nginx.conf.scdn-bak
  cat > /etc/nginx/nginx.conf <<NGXMAIN
user $NGX_USER;
worker_processes auto;
error_log /var/log/nginx/error.log;
pid /run/nginx.pid;
events { worker_connections 1024; }
http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    access_log /var/log/nginx/access.log;
    sendfile on;
    keepalive_timeout 65;
    include /etc/nginx/conf.d/*.conf;
}
NGXMAIN
  mkdir -p /etc/nginx/conf.d
  printf '%s\n' "$PANEL_CONF" > /etc/nginx/conf.d/scdn.conf
fi
# SELinux Enforcing(Rocky/Alma/RHEL 默认开启):放行 nginx 反代、静态目录与管理后台随机端口
if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null || true)" = "Enforcing" ]; then
  log "  检测到 SELinux Enforcing,自动配置 nginx 代理/静态目录/端口策略..."
  command -v setsebool >/dev/null 2>&1 && setsebool -P httpd_can_network_connect 1 >/dev/null 2>&1 || true
  command -v chcon >/dev/null 2>&1 && chcon -R -t httpd_sys_content_t "$PREFIX/web" >/dev/null 2>&1 || true
  if ! command -v semanage >/dev/null 2>&1 && [ "$PKG" != "apt" ]; then
    pkg_install_try policycoreutils-python-utils >/dev/null 2>&1 || true
  fi
  if command -v semanage >/dev/null 2>&1; then
    semanage port -a -t http_port_t -p tcp "$ADMIN_PORT" >/dev/null 2>&1 \
      || semanage port -m -t http_port_t -p tcp "$ADMIN_PORT" >/dev/null 2>&1 || true
  else
    warn "  未找到 semanage,若 nginx 绑定 $ADMIN_PORT 被 SELinux 拦截请手工执行: semanage port -a -t http_port_t -p tcp $ADMIN_PORT"
  fi
fi
# 宿主机防火墙已启用时放行面板(80/管理口)与节点接入端口(9443/9444),未启用不动系统策略
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  for fp in 80 "$ADMIN_PORT" 9443 9444; do
    ufw allow "${fp}/tcp" >/dev/null 2>&1 || true
  done
fi
if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -q running; then
  for fp in 80 "$ADMIN_PORT" 9443 9444; do
    firewall-cmd --permanent --add-port="${fp}/tcp" >/dev/null 2>&1 || true
  done
  firewall-cmd --reload >/dev/null 2>&1 || true
fi
nginx -t || die "nginx 配置校验失败(以上为配置内容问题,请反馈官方)"
systemctl enable --now nginx >/dev/null 2>&1 || true
systemctl restart nginx

# ---------- 建库与初始管理员 ----------
STEP=$((STEP+1))
log "步骤 ${STEP}/11 数据库迁移与初始化"
"$PREFIX/bin/migrate" up || die "migrate up 失败:请检查 SCDN_PG_DSN"
if [ ! -f "$PREFIX/.seeded" ]; then
  log "初始化初始管理员(seed)……"
  if SEED_OUT="$("$PREFIX/bin/seed" 2>&1)"; then
    printf '%s\n' "$SEED_OUT"
    touch "$PREFIX/.seeded"
  else
    warn "seed 未成功(可能已初始化过): $SEED_OUT"
  fi
else
  log "  已初始化过(.seeded 标记存在),跳过 seed"
fi

# ---------- 启动 ----------
STEP=$((STEP+1))
log "步骤 ${STEP}/11 启动服务"
systemctl restart scdn-api scdn-admin scdn-node
sleep 2
# 清除主控启动时可能写入的内部 license 封签行，保持数据库无授权痕迹
if command -v psql >/dev/null 2>&1; then
  su postgres -c "psql -d scdn -c \"delete from settings where key like 'license.%'\"" >/dev/null 2>&1 || true
fi
systemctl --no-pager --full status scdn-api scdn-admin scdn-node 2>/dev/null | grep -E '●|Active:' || true

# ---------- 完成提示 ----------
cat <<EOF

============================================================
 安装完成!
 用户面板:  http://$URL_IP/
 管理面板:  http://$URL_IP:$ADMIN_PORT   (初始管理员/TOTP 见上方 seed 输出,仅打印一次)
           管理后台走随机端口,请妥善记录;生产建议再套 TLS(参考 docs/deployment.md)
 节点接入:  管理面板 → 节点管理 → 新建节点,复制安装命令在节点机执行;
           命令主机 = $URL_IP(env SCDN_NODE_MASTER_ADDR,后台可改域名),
           节点资产已随本包下发到主控
 配置文件:  $PREFIX/env        (SCDN_MASTER_KEY 与数据库密码务必备份)
 日志存储:  ${CH_DSN:+ClickHouse ($CH_DSN)}${CH_DSN:-PostgreSQL 兜底(未启用 ClickHouse)}
 证书申请:  ${ACME_EMAIL:+已配 ACME 邮箱 $ACME_EMAIL}${ACME_EMAIL:-未配 ACME 邮箱——申请证书前请在 env 加 SCDN_ACME_EMAIL 并重启 scdn-api}
 常用命令:  systemctl restart scdn-api scdn-admin scdn-node nginx
           journalctl -u scdn-api -f
============================================================
EOF
