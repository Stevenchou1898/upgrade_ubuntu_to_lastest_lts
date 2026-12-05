#!/bin/bash
#
# upgrade_ubuntu_to_lastest_lts.sh —— 把 Ubuntu 升级到最新的 LTS 版本
#
# 设计目标：把不可逆的系统升级交给可审计、可复现、能跨重启续跑的确定性
# 脚本，而不是依赖在线 AI 会话（会话会随重启/断网丢失，状态难以可靠续跑）。
#
# 两种运行方式：
#   监督模式（默认）：后台升级 + 前台实时日志，不自动重启，适合人盯着跑。
#       sudo ./upgrade_ubuntu_to_lastest_lts.sh
#   全自动无人值守：自动多跳升级直到最新 LTS，自动重启续跑，跑完自动清理。
#       sudo ./upgrade_ubuntu_to_lastest_lts.sh --auto
#
# ⚠️ 首次务必先预演（不真正升级/重启）：
#       sudo ./upgrade_ubuntu_to_lastest_lts.sh --auto --dry-run
#    并强烈建议先在虚拟机 / 快照上验证，再用于真实服务器。
#
set -uo pipefail

# ============================ 常量 ============================
SCRIPT_VERSION="2.1"
LOG_DIR="/var/log"
LOG_PREFIX="ubuntu_ultimate_upgrade"
LOG_FILE=""                                        # 运行时确定（带时间戳）
LOCK_FILE="/run/lock/ubuntu_ultimate_upgrade.lock"
STATE_FILE="/var/lib/ubuntu_ultimate_upgrade.state"
UNIT_NAME="ubuntu-auto-lts-upgrade.service"
SYSTEMD_UNIT="/etc/systemd/system/${UNIT_NAME}"
INSTALL_PATH="/usr/local/sbin/ubuntu-auto-lts-upgrade.sh"
DONE_MARK="/run/ubuntu-auto-lts-upgrade.done"
FINISH_MARK="__UPGRADE_FINISHED__"
CANCEL_REBOOT_FILE="/run/cancel-auto-reboot"
KEEP_LOGS=10                                       # 日志轮转：仅保留最近 N 个
MIN_FREE_KB=5242880                                # 服务器版根分区最少空闲（约 5GB）
DESKTOP_MIN_FREE_KB=10485760                       # 桌面版建议 10GB
MAX_HOPS=8                                         # 多跳上限：14.04 起足够升到当前 LTS
PROBE_RETRIES=3                                    # 探测可用升级的尝试次数
PROBE_RETRY_DELAY=20                               # 每次重试间隔（秒）
PROBE_ERROR=""                                     # 最近一次探测失败原因
STOPPED_UNITS=()                                   # 升级期间暂停的自动更新单元
REBOOTING=0                                        # 已发起重启时不再恢复自动更新
AUTO_UPDATE_UNITS=(
    apt-daily.timer apt-daily-upgrade.timer
    apt-daily.service apt-daily-upgrade.service
    unattended-upgrades.service
)

# ============================ 运行参数（默认值）============================
MODE="supervised"          # supervised | auto
DRY_RUN=0
DO_REBOOT=1
REBOOT_DELAY=60
TARGET_RELEASE=""          # 例：24.04；留空表示升到“最新可用 LTS”
FROM_BOOT=0
DO_UNINSTALL=0
LOG_NOTICE_DONE=0
AVAIL_RELEASE=""
ORIG_ARGS=("$@")

# ---- 颜色（顶层定义；无终端时自动关闭）----
if [[ -t 1 ]]; then
    RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[0;33m'
    BLUE=$'\033[0;34m'; NC=$'\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; BLUE=''; NC=''
fi

# ---- 强制英文环境，保证 do-release-upgrade 输出可被稳定解析 ----
export LC_ALL=C LANG=C DEBIAN_FRONTEND=noninteractive

# ============================ 基础工具 ============================
log_line() {
    if [[ -n "${LOG_FILE:-}" ]]; then
        echo -e "$1" | tee -a "$LOG_FILE"
    else
        echo -e "$1"
    fi
}

die() {
    local msg="$1"
    if [[ $LOG_NOTICE_DONE -eq 0 ]]; then
        echo -e "${RED}[中止] ${msg}${NC}" | tee -a "$LOG_FILE"
        [[ -n "$LOG_FILE" ]] && echo -e "${YELLOW}► 查看完整日志: tail -n 80 ${LOG_FILE}${NC}"
        LOG_NOTICE_DONE=1
    fi
    exit 1
}

usage() {
    cat <<'EOF'
用法：
  sudo ./upgrade_ubuntu_to_lastest_lts.sh          监督模式（默认）：后台升级 + 实时日志，不自动重启
  sudo ./upgrade_ubuntu_to_lastest_lts.sh --auto   全自动无人值守：多跳升级到最新 LTS，自动重启续跑，跑完自清理

参数：
  --auto              无人值守模式（自动多跳 + 自动重启 + systemd 开机续跑）
  --dry-run           预演：走完全部判断与日志，但不真正升级/重启/装单元（首次务必先跑）
  --target=XX.YY      升级到指定 LTS 为止（默认升到最新可用 LTS），如 --target=24.04
  --no-reboot         配合 --auto：升一跳后不自动重启
  --reboot-delay=N    自动重启前倒计时秒数（默认 60；期间 touch /run/cancel-auto-reboot 可取消）
  --uninstall         移除全自动模式的 systemd 单元与状态，停止续跑
  --from-boot         内部使用：由 systemd 在开机时调用
  -h, --help          显示本帮助

说明：
  * --target / --no-reboot / --reboot-delay 会写入状态文件，重启续跑时继续生效。
  * 探测可用版本失败时会重试并停止，绝不会把“网络故障”误判成“已是最新”。
  * 升级期间会暂停 apt-daily / unattended-upgrades，结束后自动恢复。

安全提示：
  * 版本升级不可逆；失败时最可靠的恢复方式是回滚到升级前的快照/备份。
  * 首次请执行：sudo ./upgrade_ubuntu_to_lastest_lts.sh --auto --dry-run
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --auto)            MODE="auto" ;;
            --dry-run)         DRY_RUN=1 ;;
            --no-reboot)       DO_REBOOT=0 ;;
            --from-boot)       FROM_BOOT=1 ;;
            --uninstall)       DO_UNINSTALL=1 ;;
            --target=*)        TARGET_RELEASE="${1#*=}" ;;
            --target)          shift; TARGET_RELEASE="${1:-}" ;;
            --reboot-delay=*)  REBOOT_DELAY="${1#*=}" ;;
            --reboot-delay)    shift; REBOOT_DELAY="${1:-60}" ;;
            -h|--help)         usage; exit 0 ;;
            *)                 echo -e "未知参数：$1" >&2; usage; exit 2 ;;
        esac
        shift
    done
    [[ "$REBOOT_DELAY" =~ ^[0-9]+$ ]] || { echo "--reboot-delay 需为数字" >&2; exit 2; }
    if [[ -n "$TARGET_RELEASE" && ! "$TARGET_RELEASE" =~ ^[0-9]{2}\.[0-9]{2}$ ]]; then
        echo "--target 格式应为 XX.YY，例如 24.04" >&2; exit 2
    fi
}

# ---- root：有终端则用 sudo 重入；无终端（systemd/cron）则必须已是 root ----
ensure_root() {
    [[ $EUID -eq 0 ]] && return 0
    if [[ -t 0 && -t 1 ]]; then
        echo -e "${YELLOW}[提示] 需要 root 权限，请输入密码（仅需一次）：${NC}" >&2
        exec sudo -E env "SSH_CLIENT=${SSH_CLIENT:-}" "SSH_TTY=${SSH_TTY:-}" "$0" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
    else
        echo -e "${RED}[中止] 需要 root，且当前无可交互终端。无人值守请以 root 运行（systemd/cron）。${NC}" >&2
        exit 1
    fi
}

setup_log() {
    LOG_FILE="${LOG_DIR}/${LOG_PREFIX}_$(date +%Y%m%d-%H%M%S).log"
    : >"$LOG_FILE" || { echo -e "${RED}[错误] 无法写日志文件 ${LOG_FILE}${NC}" >&2; exit 1; }
    chmod 600 "$LOG_FILE"
    export LOG_FILE
}

# ---- 日志轮转：只保留最近 KEEP_LOGS 个 ----
prune_logs() {
    [[ $DRY_RUN -eq 1 ]] && return 0
    local logs old
    mapfile -t logs < <(ls -1t "${LOG_DIR}/${LOG_PREFIX}_"*.log 2>/dev/null)
    if (( ${#logs[@]} > KEEP_LOGS )); then
        for old in "${logs[@]:KEEP_LOGS}"; do rm -f "$old"; done
        log_line "${BLUE}[维护] 已清理旧日志，仅保留最近 ${KEEP_LOGS} 个${NC}"
    fi
}

# ---- 状态文件：原子写入，避免断电时留下半行内容 ----
write_state() {
    local prev_from="$1" hops="$2" tmp="${STATE_FILE}.tmp.$$"
    {
        printf 'prev_from=%s\n' "$prev_from"
        printf 'hops=%s\n' "$hops"
        printf 'target=%s\n' "${TARGET_RELEASE:-}"
        printf 'do_reboot=%s\n' "$DO_REBOOT"
        printf 'reboot_delay=%s\n' "$REBOOT_DELAY"
    } >"$tmp" && mv -f "$tmp" "$STATE_FILE" && chmod 600 "$STATE_FILE"
}

# ============================ apt 锁 / 自动更新 ============================
# 开机时 unattended-upgrades 常正持有 dpkg 锁，直接升级会失败。升级期间先
# 暂停这些单元，结束后恢复（timer 带 Persistent 语义，不会漏掉补跑）。
apt_lock_wait() {
    local timeout="${1:-600}" waited=0
    command -v fuser >/dev/null 2>&1 || return 0
    while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock \
            /var/lib/apt/lists/lock /var/cache/apt/archives/lock >/dev/null 2>&1; do
        if (( waited >= timeout )); then
            return 1
        fi
        if (( waited % 30 == 0 )); then
            log_line "${YELLOW}[等待] apt/dpkg 锁被占用，已等待 ${waited}s（最多 ${timeout}s）...${NC}"
        fi
        sleep 5
        waited=$((waited + 5))
    done
    return 0
}

stop_auto_updates() {
    [[ $DRY_RUN -eq 1 ]] && return 0
    command -v systemctl >/dev/null 2>&1 || return 0
    local u
    for u in "${AUTO_UPDATE_UNITS[@]}"; do
        if systemctl is-active --quiet "$u" 2>/dev/null; then
            if systemctl stop "$u" >/dev/null 2>&1; then
                STOPPED_UNITS+=("$u")
            fi
        fi
    done
    if (( ${#STOPPED_UNITS[@]} > 0 )); then
        log_line "${BLUE}[准备] 已暂停自动更新：${STOPPED_UNITS[*]}${NC}"
    fi
    apt_lock_wait 600 || die "apt/dpkg 锁被长时间占用，升级未开始；请稍后重试。"
}

restore_auto_updates() {
    (( ${#STOPPED_UNITS[@]} > 0 )) || return 0
    if (( REBOOTING )); then
        # 服务本身是 enabled 的，重启后会自动回来；此处无需再启动。
        STOPPED_UNITS=()
        return 0
    fi
    command -v systemctl >/dev/null 2>&1 || { STOPPED_UNITS=(); return 0; }
    systemctl start "${STOPPED_UNITS[@]}" >/dev/null 2>&1 || true
    log_line "${BLUE}[收尾] 已恢复自动更新：${STOPPED_UNITS[*]}${NC}"
    STOPPED_UNITS=()
}

# ============================ 预检 ============================
check_deps() {
    log_line "${BLUE}[预检] 检查必需命令...${NC}"
    local missing=() c
    for c in apt-get do-release-upgrade lsb_release flock setsid tail tee install \
             grep sed awk df sort realpath systemctl; do
        command -v "$c" >/dev/null 2>&1 || missing+=("$c")
    done
    if (( ${#missing[@]} > 0 )); then
        die "缺少必需命令：${missing[*]}
可先安装：apt-get install -y ubuntu-release-upgrader-core lsb-release util-linux coreutils"
    fi
}

check_distro() {
    log_line "${BLUE}[预检] 检查发行版与架构...${NC}"
    local id version arch
    id="$(lsb_release -is 2>/dev/null)"
    version="$(lsb_release -rs 2>/dev/null)"
    arch="$(dpkg --print-architecture 2>/dev/null)"
    [[ "$id" == "Ubuntu" ]] || die "本脚本仅支持 Ubuntu（当前识别为：${id:-未知}）。"
    [[ "$arch" == "amd64" ]] || die "本脚本仅支持 amd64 架构（当前：${arch:-未知}）。"
    [[ "$version" =~ ^[0-9]{2}\.[0-9]{2}$ ]] || die "无法识别发行版版本号：${version:-未知}。"
    case "$version" in
        14.04|16.04|18.04|20.04|22.04|24.04|26.04) ;;
        *) log_line "${YELLOW}[预检] 当前版本 ${version} 不在已知 LTS 列表内；升级路径未经验证，将继续尝试。${NC}" ;;
    esac
}

# do-release-upgrade 是否被配置为允许升级（Prompt=never 时它不会提供任何版本）。
check_prompt_setting() {
    local f="/etc/update-manager/release-upgrades" prompt=""
    [[ -f "$f" ]] || return 0
    prompt="$(awk -F= '/^[[:space:]]*Prompt[[:space:]]*=/{gsub(/[[:space:]]/, "", $2); print $2}' "$f" | tail -n1)"
    case "$prompt" in
        lts|"") return 0 ;;
        never)
            log_line "${YELLOW}[预检] 检测到 Prompt=never，do-release-upgrade 不会提供任何升级。${NC}"
            if [[ $DRY_RUN -eq 1 ]]; then
                log_line "${YELLOW}[DRY-RUN] 将把 ${f} 改为 Prompt=lts（先备份）。${NC}"
                return 0
            fi
            cp -a "$f" "${f}.bak.$(date +%Y%m%d-%H%M%S)"
            sed -i 's/^[[:space:]]*Prompt[[:space:]]*=.*/Prompt=lts/' "$f"
            log_line "${GREEN}[预检] 已把 Prompt 改为 lts，原文件已备份。${NC}"
            ;;
        *)
            log_line "${YELLOW}[预检] Prompt=${prompt}；本脚本按 LTS 路径升级，建议改为 lts。${NC}"
            ;;
    esac
}

# 只读探测：确认已配置的软件源（可能是国内镜像）可达，而不是只查 archive.ubuntu.com。
check_network() {
    log_line "${BLUE}[预检] 检查软件源可达性...${NC}"
    local uris=() uri host code rc=1
    mapfile -t uris < <({
        grep -hoE 'https?://[^[:space:]]+' \
            /etc/apt/sources.list /etc/apt/sources.list.d/*.list \
            /etc/apt/sources.list.d/*.sources 2>/dev/null || true
    } | sed -E 's#(https?://[^/]+).*#\1#' | sort -u | head -n 3)
    if (( ${#uris[@]} == 0 )); then
        uris=("http://archive.ubuntu.com")
    fi
    for uri in "${uris[@]}"; do
        host="$(echo "$uri" | sed -E 's#^https?://##; s#[:/].*##')"
        if command -v getent >/dev/null 2>&1 && ! getent hosts "$host" >/dev/null 2>&1; then
            log_line "${YELLOW}[预检] DNS 解析失败：${host}${NC}"
            continue
        fi
        if command -v curl >/dev/null 2>&1; then
            # 任何 HTTP 响应（含 403/404）都说明链路可达。
            code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$uri/dists/" 2>/dev/null)"
            if [[ "$code" =~ ^[0-9]{3}$ && "$code" != "000" ]]; then rc=0; break; fi
        else
            if (exec 3<>"/dev/tcp/${host}/80") 2>/dev/null; then rc=0; break; fi
            if (exec 3<>"/dev/tcp/${host}/443") 2>/dev/null; then rc=0; break; fi
        fi
    done
    if (( rc != 0 )); then
        # 有些服务器通过 apt 专用代理访问源，curl/裸 TCP 探测会误报。
        # 用 apt-get update 做最终裁决（只刷新索引，不改系统状态）。
        log_line "${YELLOW}[预检] 直接探测失败，改用 apt-get update 验证...${NC}"
        apt_lock_wait 120 || die "apt/dpkg 锁被占用，无法验证软件源；请稍后重试。"
        if apt-get -qq update >>"$LOG_FILE" 2>&1; then
            log_line "${GREEN}[预检] apt-get update 成功，软件源可用。${NC}"
            rc=0
        fi
    fi
    if (( rc != 0 )); then
        die "无法连接任何已配置的软件源（尝试：${uris[*]}）。请检查网络 / DNS / 代理 / 镜像地址；已 EOL 的系统可能需要改用 old-releases.ubuntu.com。"
    fi
}

avail_mb() { df -Pm "$1" 2>/dev/null | awk 'NR==2 {print $4}'; }

check_disk() {
    log_line "${BLUE}[预检] 检查磁盘空间...${NC}"
    local need_kb=$MIN_FREE_KB label="服务器版" root_mb mnt mb
    if dpkg -s ubuntu-desktop >/dev/null 2>&1; then
        need_kb=$DESKTOP_MIN_FREE_KB
        label="桌面版"
    fi
    root_mb="$(avail_mb /)"
    if [[ ! "$root_mb" =~ ^[0-9]+$ ]]; then
        log_line "${YELLOW}[预检] 无法读取根分区空间，跳过磁盘检查。${NC}"
    elif (( root_mb < need_kb / 1024 )); then
        die "根分区空闲空间不足：当前约 ${root_mb}MB，${label}升级至少需要 ~$((need_kb / 1024))MB。请清理后重试。"
    fi
    if command -v mountpoint >/dev/null 2>&1; then
        for mnt in /var /boot; do
            mountpoint -q "$mnt" 2>/dev/null || continue
            mb="$(avail_mb "$mnt")"
            [[ "$mb" =~ ^[0-9]+$ ]] || continue
            if [[ "$mnt" == "/boot" ]] && (( mb < 200 )); then
                die "${mnt} 空闲空间不足：当前约 ${mb}MB，至少需要 ~200MB。"
            elif [[ "$mnt" == "/var" ]] && (( mb < 2048 )); then
                die "${mnt} 空闲空间不足：当前约 ${mb}MB，至少需要 ~2048MB。"
            fi
        done
    fi
}

check_third_party_sources() {
    local files=(/etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources) f
    local existing=()
    for f in "${files[@]}"; do
        [[ -e "$f" ]] || continue
        # Ubuntu 24.04+ 默认源就是 /etc/apt/sources.list.d/ubuntu.sources，不算第三方。
        case "$(basename "$f")" in
            ubuntu.sources|ubuntu.list) continue ;;
        esac
        existing+=("$f")
    done
    if (( ${#existing[@]} > 0 )); then
        log_line "${YELLOW}[预检] 检测到额外软件源（升级时通常会被禁用，升级后需手动恢复）：${NC}"
        for f in "${existing[@]}"; do
            log_line "        - $(basename "$f")"
        done
    fi
}

# ============================ 版本 / 升级探测 ============================
current_release() { lsb_release -rs 2>/dev/null || echo "unknown"; }

# 探测是否有可用升级；结果写入全局 AVAIL_RELEASE（无则留空）。只读操作。
# 严格区分三种结果：有可用升级 / 明确没有升级 / 探测失败（网络、源、代理等）。
# 只有中间一种才允许判定“已是最新”，避免开机时网络未就绪导致假成功。
probe_upgrade() {
    AVAIL_RELEASE=""
    PROBE_ERROR=""
    local out rc attempt
    for (( attempt = 1; attempt <= PROBE_RETRIES; attempt++ )); do
        out="$(do-release-upgrade -c 2>&1)"
        rc=$?
        printf '%s\n' "$out" >>"$LOG_FILE"
        if printf '%s' "$out" | grep -q "New release"; then
            AVAIL_RELEASE="$(printf '%s\n' "$out" | grep -oP "New release '\K[0-9.]+" | head -n1)"
            if [[ -n "$AVAIL_RELEASE" ]]; then
                return 0
            fi
            PROBE_ERROR="输出中出现 New release 但无法解析版本号"
        elif printf '%s' "$out" | grep -q "No new release found"; then
            return 0
        else
            PROBE_ERROR="$(printf '%s\n' "$out" | grep -v -e '^[[:space:]]*$' -e '^Checking' | tail -n 2 | tr '\n' ' ')"
            [[ -n "$PROBE_ERROR" ]] || PROBE_ERROR="do-release-upgrade -c 退出码 ${rc}"
        fi
        if (( attempt < PROBE_RETRIES )); then
            log_line "${YELLOW}[探测] 第 ${attempt}/${PROBE_RETRIES} 次失败：${PROBE_ERROR}；${PROBE_RETRY_DELAY}s 后重试${NC}"
            sleep "$PROBE_RETRY_DELAY"
        fi
    done
    return 1
}

# 是否已到达 --target（未指定 target 时恒为否）
reached_target() {
    local cur="$1" smaller
    [[ -z "$TARGET_RELEASE" ]] && return 1
    smaller="$(printf '%s\n%s\n' "$TARGET_RELEASE" "$cur" | sort -V | head -n1)"
    [[ "$smaller" == "$TARGET_RELEASE" ]]
}

# ============================ 提醒 / 失败提示 ============================
backup_reminder() {
    log_line "${YELLOW}==================== 升级前提醒 ====================${NC}"
    log_line "${YELLOW}  强烈建议先做快照 / 备份（虚拟机快照、云盘快照、或关键数据备份）。${NC}"
    log_line "${YELLOW}  版本升级不可逆；失败时最可靠的恢复方式是回滚到快照。${NC}"
    log_line "${YELLOW}==================================================${NC}"
}

failure_hints() {
    log_line "${RED}[失败] 升级过程出现错误。恢复建议：${NC}"
    log_line "  1) 查看升级日志：/var/log/dist-upgrade/main.log 以及 ${LOG_FILE}"
    log_line "  2) 若有快照 / 备份，最稳妥是回滚到升级前的快照。"
    log_line "  3) 修复半完成状态：sudo dpkg --configure -a; sudo apt-get -f install"
    log_line "  4) 修复问题（空间 / 依赖 / 软件源）后可重新运行本脚本（幂等）。"
    log_line "  5) 未确认成功前不要重启；本脚本失败时不会自动重启。"
}

# ============================ 升级本体（命令保持原样）============================
run_upgrade() {
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then
        echo -e "${YELLOW}[DRY-RUN] 跳过实际升级命令（apt update / upgrade、do-release-upgrade、autoremove）${NC}" >>"$LOG_FILE"
        return 0
    fi
    (
        set -euo pipefail
        trap 'echo -e "${RED}[子进程错误] 命令失败: ${BASH_COMMAND}${NC}" >>"$LOG_FILE"' ERR

        echo -e "${GREEN}[阶段1] 更新软件列表...${NC}" >>"$LOG_FILE"
        apt-get -qq update \
            -o Acquire::http::No-Cache=True \
            -o Acquire::http::Pipeline-Depth=0 \
            >>"$LOG_FILE" 2>&1

        echo -e "${GREEN}[阶段2] 升级当前软件（保留原有配置文件）...${NC}" >>"$LOG_FILE"
        apt-get -qq upgrade -y \
            -o DPkg::options::="--force-confdef" \
            -o DPkg::options::="--force-confold" \
            -o APT::Get::Show-User-Simulation-Note=false \
            >>"$LOG_FILE" 2>&1

        echo -e "${GREEN}[阶段3] 开始 LTS 升级...${NC}" >>"$LOG_FILE"
        do-release-upgrade -f DistUpgradeViewNonInteractive -q >>"$LOG_FILE" 2>&1

        echo -e "${GREEN}[阶段4] 清理系统...${NC}" >>"$LOG_FILE"
        apt-get -qq autoremove -y >>"$LOG_FILE" 2>&1

        if [[ -f /var/run/reboot-required ]]; then
            echo -e "${YELLOW}[注意] 需要重启以生效：sudo reboot${NC}" >>"$LOG_FILE"
        fi
    )
    return $?
}

# ============================ 自动重启 ============================
maybe_reboot() {
    if [[ "$MODE" != "auto" ]]; then
        log_line "${BLUE}[信息] 监督模式不自动重启；如需生效请手动执行：sudo reboot${NC}"
        return 0
    fi
    if [[ $DRY_RUN -eq 1 ]]; then
        log_line "${YELLOW}[DRY-RUN] 跳过重启（真实模式将在 ${REBOOT_DELAY}s 倒计时后重启）${NC}"
        return 0
    fi
    if [[ $DO_REBOOT -ne 1 ]]; then
        log_line "${YELLOW}[信息] --no-reboot：不自动重启。请手动 sudo reboot 后由 systemd 续跑下一跳。${NC}"
        return 0
    fi
    log_line "${YELLOW}[自动] 升级命令完成，将在 ${REBOOT_DELAY}s 后重启以继续/完成升级。${NC}"
    log_line "${YELLOW}[自动] 如需取消重启：touch ${CANCEL_REBOOT_FILE}${NC}"
    rm -f "$CANCEL_REBOOT_FILE"
    local i
    for (( i = REBOOT_DELAY; i > 0; i-- )); do
        if [[ -e "$CANCEL_REBOOT_FILE" ]]; then
            log_line "${YELLOW}[自动] 检测到取消文件，已取消本次重启。${NC}"
            rm -f "$CANCEL_REBOOT_FILE"
            return 0
        fi
        sleep 1
    done
    log_line "${GREEN}[自动] 正在重启...${NC}"
    REBOOTING=1
    systemctl reboot 2>/dev/null || reboot
}

# ============================ systemd 单元自管理 ============================
install_unit() {
    if [[ $DRY_RUN -eq 1 ]]; then
        log_line "${YELLOW}[DRY-RUN] 跳过安装 systemd 单元 ${UNIT_NAME}${NC}"
        return 0
    fi
    command -v systemctl >/dev/null 2>&1 || { log_line "${YELLOW}[警告] 无 systemd，跳过单元安装（多跳续跑需 systemd）${NC}"; return 0; }

    # 把脚本安装到稳定路径（避免用户移动原文件导致单元失效）；避免自我覆盖
    if [[ "$(realpath "$0")" != "$(realpath "$INSTALL_PATH" 2>/dev/null || echo "$INSTALL_PATH")" ]]; then
        install -D -m 0755 "$0" "$INSTALL_PATH" || die "无法把脚本安装到 ${INSTALL_PATH}"
    fi

    cat >"$SYSTEMD_UNIT" <<UNIT
[Unit]
Description=Auto upgrade Ubuntu to latest LTS (multi-hop)
After=network-online.target
Wants=network-online.target
ConditionPathExists=!${DONE_MARK}

[Service]
Type=oneshot
ExecStart=${INSTALL_PATH} --auto --from-boot
TimeoutStartSec=0
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
UNIT

    systemctl daemon-reload
    systemctl enable "$UNIT_NAME" >/dev/null 2>&1
    rm -f "$DONE_MARK"
    log_line "${GREEN}[自动] 已安装并启用 ${UNIT_NAME}（开机自动续跑下一跳）${NC}"
}

remove_unit() {
    [[ $DRY_RUN -eq 1 ]] && { log_line "${YELLOW}[DRY-RUN] 跳过移除 systemd 单元${NC}"; return 0; }
    command -v systemctl >/dev/null 2>&1 || return 0
    if [[ -f "$SYSTEMD_UNIT" ]]; then
        systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1
        rm -f "$SYSTEMD_UNIT"
        systemctl daemon-reload
        log_line "${GREEN}[自动] 已移除 ${UNIT_NAME}（停止自动续跑）${NC}"
    fi
    : >"$DONE_MARK" 2>/dev/null || true
}

# ============================ 全自动模式 ============================
# systemd 续跑只传 --auto --from-boot，命令行参数无法跨重启保留；因此把
# --target / --no-reboot / --reboot-delay 写入 state，开机时再读回来。
load_boot_state() {
    local k v
    [[ -f "$STATE_FILE" ]] || return 0
    while IFS='=' read -r k v; do
        case "$k" in
            target)       TARGET_RELEASE="$v" ;;
            do_reboot)    [[ "$v" =~ ^[01]$ ]] && DO_REBOOT="$v" ;;
            reboot_delay) [[ "$v" =~ ^[0-9]+$ ]] && REBOOT_DELAY="$v" ;;
        esac
    done <"$STATE_FILE"
}

run_auto() {
    exec 9>"$LOCK_FILE" || die "无法创建锁文件 ${LOCK_FILE}"
    flock -n 9 || die "已有一个升级正在运行（锁：${LOCK_FILE}）"

    local cur prev_from="" hops=0 k v rc
    cur="$(current_release)"
    if [[ -f "$STATE_FILE" ]]; then
        while IFS='=' read -r k v; do
            case "$k" in
                prev_from) prev_from="$v" ;;
                hops)      hops="$v" ;;
            esac
        done <"$STATE_FILE"
    fi
    [[ "$hops" =~ ^[0-9]+$ ]] || hops=0
    if [[ $FROM_BOOT -eq 1 ]]; then
        load_boot_state
        log_line "${BLUE}[自动] 由 systemd 在开机后续跑（已记录跳数：${hops}）${NC}"
    fi
    log_line "${BLUE}[自动] 当前版本：${cur}；已进行跳数：${hops}/${MAX_HOPS}；目标：${TARGET_RELEASE:-最新可用 LTS}${NC}"

    # 护栏 1：开机自动续跑时，上一跳从同一版本出发却没推进 —— 停止，避免
    # 无限重启。手动重跑不受此限制（可能是故障修复后的显式重试）。
    if [[ $FROM_BOOT -eq 1 && -n "$prev_from" && "$prev_from" == "$cur" ]]; then
        remove_unit
        log_line "${RED}[自动] 检测到升级未推进（仍为 ${cur}），已停止自动续跑以防重启循环。${NC}"
        failure_hints
        exit 1
    fi

    # 先判断是否还需要升级，再做跳数护栏：否则最后一跳完成后会误报“达到上限”。
    if ! probe_upgrade; then
        # 探测失败 ≠ 没有升级。保留单元、不标记完成，下次开机或重跑时再试。
        log_line "${RED}[自动] 无法确认可用升级：${PROBE_ERROR:-未知错误}${NC}"
        log_line "${YELLOW}[自动] 为避免误判完成，本次不升级、不重启。${NC}"
        if [[ $FROM_BOOT -eq 1 ]]; then
            log_line "${YELLOW}[自动] 续跑单元保留，下次开机或网络恢复后会重试；也可手动 sudo reboot 触发。${NC}"
        else
            log_line "${YELLOW}[自动] 网络恢复后重新运行本脚本即可。${NC}"
        fi
        exit 1
    fi
    if [[ -z "$AVAIL_RELEASE" && -n "$TARGET_RELEASE" ]] && ! reached_target "$cur"; then
        remove_unit
        log_line "${YELLOW}[自动] 已无可用升级，但当前 ${cur} 尚未达到目标 ${TARGET_RELEASE}（目标可能尚未发布）。${NC}"
        exit 1
    fi
    if [[ -z "$AVAIL_RELEASE" ]] || reached_target "$cur"; then
        log_line "${GREEN}[自动] 已到达目标/最新 LTS：${cur}。全部完成 ✅${NC}"
        remove_unit
        [[ $DRY_RUN -eq 0 ]] && write_state "" "$hops"
        exit 0
    fi
    if (( hops >= MAX_HOPS )); then
        remove_unit
        log_line "${RED}[自动] 已达最大跳数 ${MAX_HOPS}，仍有可用升级（${AVAIL_RELEASE}），停止自动续跑。${NC}"
        log_line "${YELLOW}若确需继续，请检查后手动重新运行本脚本。${NC}"
        exit 1
    fi

    log_line "${GREEN}[自动] 计划升级：${cur} → ${AVAIL_RELEASE}${NC}"
    install_unit                                        # 保证重启后能续跑下一跳
    # 先写“本跳从 cur 出发”，配合开机护栏可识别“重启后版本没变”的死循环。
    [[ $DRY_RUN -eq 0 ]] && write_state "$cur" "$((hops + 1))"

    backup_reminder
    run_upgrade
    rc=$?
    if (( rc == 0 )); then
        log_line "${GREEN}[自动] 本跳升级命令执行完成（rc=0）。${NC}"
        maybe_reboot
        # 若因 dry-run / --no-reboot / 取消而未重启：
        if [[ $DRY_RUN -eq 1 ]]; then
            log_line "${YELLOW}[DRY-RUN] 预演结束，未做任何真实更改。去掉 --dry-run 即真正执行。${NC}"
        elif [[ $DO_REBOOT -ne 1 ]]; then
            log_line "${YELLOW}[自动] 未重启。要续跑请手动 sudo reboot（systemd 会自动继续）。${NC}"
        fi
    else
        remove_unit
        # 失败的一跳不计入跳数；清空 prev_from，避免阻塞后续手动重试。
        [[ $DRY_RUN -eq 0 ]] && write_state "" "$hops"
        failure_hints
        exit 1
    fi
}

# ============================ 监督模式 ============================
run_supervised() {
    export LOG_FILE LOCK_FILE FINISH_MARK DRY_RUN RED GREEN YELLOW BLUE NC
    export -f run_upgrade

    log_line "${GREEN}[信息] 预检通过，开始在后台执行升级...${NC}"
    setsid -w bash -c '
        exec 9>"$LOCK_FILE" || { echo "[中止] 无法创建锁文件" >>"$LOG_FILE"; echo "$FINISH_MARK rc=1" >>"$LOG_FILE"; exit 1; }
        if ! flock -n 9; then
            echo "[中止] 已有一个升级正在运行（锁：$LOCK_FILE）" >>"$LOG_FILE"
            echo "$FINISH_MARK rc=1" >>"$LOG_FILE"
            exit 1
        fi
        trap "" INT TERM HUP
        run_upgrade
        rc=$?
        if [[ $rc -eq 0 ]]; then
            echo "[完成] 升级命令执行完成（监督模式不自动重启）" >>"$LOG_FILE"
        else
            echo "[失败] 升级过程出现错误（rc=$rc）" >>"$LOG_FILE"
        fi
        echo "$FINISH_MARK rc=${rc}" >>"$LOG_FILE"
    ' >/dev/null 2>&1 &
    local bg_pid=$!

    echo -e "${GREEN}[信息] 升级已在后台安全启动，正在显示实时日志...${NC}"
    echo -e "${YELLOW}► 按 Ctrl+C 只退出日志查看，不影响后台升级。${NC}"
    echo -e "${BLUE}► 日志路径: ${LOG_FILE}${NC}"

    tail -n 0 -f "$LOG_FILE" &
    local tail_pid=$!
    trap 'kill "$tail_pid" 2>/dev/null; STOPPED_UNITS=(); echo; echo -e "${YELLOW}[提示] 已退出日志查看；升级仍在后台继续，自动更新将在重启后恢复。${NC}"; exit 0' INT TERM

    while ! grep -q "$FINISH_MARK" "$LOG_FILE" 2>/dev/null; do
        # setsid -w 会等待后台升级结束；如果它已退出却没有结束标记，
        # 说明升级进程被外部杀死（OOM / 重启 / 手动 kill），不能无限等待。
        if ! kill -0 "$bg_pid" 2>/dev/null; then
            echo "[失败] 升级进程已退出，但未写入结束标记（可能被系统杀死或机器重启）" >>"$LOG_FILE"
            echo "$FINISH_MARK rc=1" >>"$LOG_FILE"
            break
        fi
        sleep 2
    done
    sleep 1
    kill "$tail_pid" 2>/dev/null
    wait "$tail_pid" 2>/dev/null

    if grep -q "${FINISH_MARK} rc=0" "$LOG_FILE"; then
        echo -e "${GREEN}[完成] 升级流程已结束；如需生效请手动 sudo reboot。日志：${LOG_FILE}${NC}"
    else
        echo -e "${RED}[失败] 升级过程出现错误，请查看日志：${LOG_FILE}${NC}"
        exit 1
    fi
}

# ============================ 主流程 ============================
main() {
    parse_args "$@"

    if [[ $DO_UNINSTALL -eq 1 ]]; then
        ensure_root
        setup_log
        remove_unit
        [[ $DRY_RUN -eq 0 ]] && rm -f "$STATE_FILE"
        if [[ $DRY_RUN -eq 1 ]]; then
            log_line "${YELLOW}[DRY-RUN] 将移除 systemd 单元与状态（未真正执行）。${NC}"
        else
            log_line "${GREEN}[完成] 已卸载全自动模式（移除 systemd 单元与状态）。${NC}"
        fi
        exit 0
    fi

    ensure_root
    setup_log
    prune_logs

    if [[ $DRY_RUN -eq 1 ]]; then
        log_line "${YELLOW}[DRY-RUN] 预演模式：不会真正升级 / 重启 / 安装 systemd 单元。${NC}"
    fi
    if [[ "$MODE" == "auto" ]]; then
        log_line "${BLUE}[模式] 全自动无人值守（--auto）；目标：${TARGET_RELEASE:-最新可用 LTS}${NC}"
    else
        log_line "${BLUE}[模式] 监督模式（默认）${NC}"
    fi

    check_deps
    check_distro
    check_prompt_setting
    check_third_party_sources
    check_disk

    # 升级期间暂停自动更新，避免开机时 dpkg 锁冲突；退出（含失败）时恢复。
    trap 'restore_auto_updates' EXIT
    stop_auto_updates
    check_network

    if [[ "$MODE" == "auto" ]]; then
        run_auto
    else
        run_supervised
    fi
}

main "$@"
