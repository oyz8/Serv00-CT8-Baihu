#!/usr/bin/env bash
set -euo pipefail

########################################
# serv00/ct8 白虎面板一键安装（SSH 一次跑完）
#
# 用法：
#   bash install.sh
#   # 交互终端里会先出菜单：1 全新安装（可选版本）2 备份还原安装（可选版本）
#   #   3 从备份还原（不重装）4 升级 5 卸载；全新安装不还原旧备份
#   # 之后会先问是否开启自动备份，开启才询问备份仓库（每人不同，填自己的 owner/repo）
#   # 站点用 devil 命令全自动建好（预留端口 + proxy 反向代理 + Node 守护进程保活，不用 crontab），
#   # 不用进后台逐项设置，也不用填任何后台账号密码。
#
# 免交互用法：
#   BACKUP_REPO=OWNER/REPO bash install.sh
#
# 可选变量：
#   BAIHU_VERSION   如 v1.7.0（默认取本仓库最新 Release；全新安装交互时可选版本）
#   BAIHU_DIR       默认 ~/baihu
#   DOMAIN          面板域名（默认 <用户名>.ct8.pl 或 <用户名>.serv00.net，按主机自动判断）
#   BAIHU_PORT      面板端口（默认沿用已有配置，没有就用 devil port 自动分配）
#   BAIHU_HOST      监听地址（默认 127.0.0.1，只走域名反代；想直连端口可填 0.0.0.0）
#   INSTALL_MODE    fresh（全新装，旧目录备份）| restore（全新装+从备份仓库还原）
#                   | restore_only（不重装，只还原数据）| upgrade（默认，保留 data/configs）| uninstall（卸载）
#                   交互终端里不设此变量会出菜单选择
#   BACKUP_BRANCH   备份分支（默认 main；交互时可现场填，分支不存在会自动新建）
#   BAIHU_TUNE_SETTINGS  0=全新装后不自动调面板系统设置（默认调：按免费版规格降并发/缩日志）
#   BAIHU_NOTIFY_TOKEN   0=全新装后不自动生成通知 Token（默认生成：备份通知靠它调面板推送）
#   KEEP_BACKUPS    默认 5
#   ADMIN_USERNAME  默认 admin
#   RESTORE_BACKUP  1=从备份仓库拉取最新备份还原（交互终端里会询问，默认不还原）
#   BACKUP_REPO_SSH 直接给完整 SSH 地址时优先于 BACKUP_REPO
########################################

BAIHU_USER=$(whoami)
BAIHU_USER_LOWER=$(printf '%s' "$BAIHU_USER" | tr '[:upper:]' '[:lower:]')
BAIHU_DIR="${BAIHU_DIR:-$HOME/baihu}"
# 域名后缀按主机判断：ct8 主机名带 ct8，serv00 带 serv00，其余默认 serv00.net
case "$(hostname)" in
    *ct8*)    DOMAIN_SUFFIX="ct8.pl" ;;
    *serv00*) DOMAIN_SUFFIX="serv00.net" ;;
    *)        DOMAIN_SUFFIX="serv00.net" ;;
esac
DOMAIN="${DOMAIN:-${BAIHU_USER_LOWER}.${DOMAIN_SUFFIX}}"
# 守护进程站点（Node.js/Passenger，不用主机 crontab）：auto-keep.<用户名>.<后缀>
GUARD_DOMAIN="auto-keep.${BAIHU_USER_LOWER}.${DOMAIN_SUFFIX}"
GUARD_DIR="$HOME/domains/$GUARD_DOMAIN/public_nodejs"
GUARD_OK=0
BAIHU_HOST="${BAIHU_HOST:-127.0.0.1}"
PORT_FILE="$HOME/.baihu.port"
INSTALL_MODE="${INSTALL_MODE:-}"   # 默认值在下方模式选择里定（交互菜单需要先判断是否已指定）
BACKUP_BRANCH_SET="${BACKUP_BRANCH:+1}"
BACKUP_BRANCH="${BACKUP_BRANCH:-main}"
KEEP_BACKUPS="${KEEP_BACKUPS:-5}"
BACKUP_REPO="${BACKUP_REPO:-}"
BACKUP_REPO_SSH="${BACKUP_REPO_SSH:-}"
ADMIN_USERNAME="${ADMIN_USERNAME:-admin}"
RAW_BASE="${REPO_RAW_BASE:-https://raw.githubusercontent.com/oyz8/Serv00-CT8-Baihu/main}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo "$HOME")"
CONFIG_FILE="$HOME/.config/baihu-backup.env"
SSH_KEY="$HOME/.ssh/baihu_backup_ed25519"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; RED='\033[0;31m'; NC='\033[0m'
log_info() { echo -e "${CYAN}[INFO]${NC} $*"; }
log_ok()   { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_err()  { echo -e "${RED}[ERROR]${NC} $*"; }

echo ""
echo "=========================================="
echo "  serv00/ct8 白虎面板一键安装"
echo "=========================================="
echo ""

# ---------- 工具检查 ----------
for cmd in curl tar python3 ssh-keygen git; do
    command -v "$cmd" >/dev/null 2>&1 || { log_err "缺少命令: $cmd"; exit 1; }
done
command -v devil >/dev/null 2>&1 || { log_err "没找到 devil 命令，请在 serv00/ct8 的 SSH 里运行这个脚本"; exit 1; }
# 允许运行自己的二进制（刚开启时可能需要重新登录 SSH 才生效，后面健康检查会提示）
devil binexec on </dev/null >/dev/null 2>&1 || true

# ---------- 端口分配（devil port 预留） ----------
port_in_list() {
    devil port list </dev/null 2>/dev/null | grep -qw "$1"
}

current_port() {
    if [ -n "${BAIHU_PORT:-}" ]; then printf '%s' "$BAIHU_PORT"; return; fi
    if [ -f "$BAIHU_DIR/configs/config.ini" ]; then
        local p
        p=$(grep -E '^port' "$BAIHU_DIR/configs/config.ini" 2>/dev/null | head -1 | grep -oE '[0-9]+' | head -1 || true)
        if [ -n "$p" ]; then printf '%s' "$p"; return; fi
    fi
    if [ -f "$PORT_FILE" ]; then tr -d '[:space:]' < "$PORT_FILE"; fi
}

alloc_port() {
    local existing
    existing=$(current_port)
    if [ -n "$existing" ]; then
        if port_in_list "$existing"; then
            printf '%s' "$existing"; return
        fi
        if devil port add tcp "$existing" </dev/null >/dev/null 2>&1; then
            printf '%s\n' "$existing" > "$PORT_FILE"; chmod 600 "$PORT_FILE" 2>/dev/null || true
            printf '%s' "$existing"; return
        fi
        log_warn "原端口 $existing 预留失败，重新分配" >&2
    fi
    local i port
    for i in $(seq 1 100); do
        # FreeBSD 没有 shuf，用 awk 生成随机端口
        port=$(awk 'BEGIN{srand(); print int(rand()*55535)+10000}')
        if devil port add tcp "$port" </dev/null >/dev/null 2>&1; then
            printf '%s\n' "$port" > "$PORT_FILE"; chmod 600 "$PORT_FILE" 2>/dev/null || true
            printf '%s' "$port"; return
        fi
    done
    log_err "无法自动分配端口，请手动执行 devil port add tcp <端口> 后用 BAIHU_PORT=<端口> 重跑" >&2
    exit 1
}

# ---------- 进程控制 ----------
stop_baihu() {
    pkill -x baihu 2>/dev/null || true
    sleep 2
    pkill -9 -x baihu 2>/dev/null || true
}

start_baihu() {
    mkdir -p "$BAIHU_DIR/logs"
    (cd "$BAIHU_DIR" && nohup ./start.sh >> logs/baihu.log 2>&1 &)
}

fetch_sibling() {
    # $1=文件名 $2=目标路径：优先用脚本同目录文件，否则从仓库 raw 下载。
    # 每次都重新取（不要加"文件已存在就跳过"）：start.sh/backup.sh
    # 是安装器管理的文件，升级时必须刷到最新版，脚本修复才能到已装的机器上。
    if [ -f "$SCRIPT_DIR/$1" ] && [ "$SCRIPT_DIR/$1" != "$2" ]; then
        cp "$SCRIPT_DIR/$1" "$2"
    else
        curl -fsSL "$RAW_BASE/$1" -o "$2" || { log_err "下载 $1 失败"; exit 1; }
    fi
}

# ---------- 守护进程（替代主机 crontab 保活） ----------
remove_crontab_keepalive() {
    # 旧版用 crontab 每分钟拉起面板；主机管理员会随机删 crontab，改用守护进程后清掉旧行
    if crontab -l 2>/dev/null | grep -q "baihu/keepalive.sh"; then
        # grep -v 在一行都不剩时返回 1，pipefail+set -e 会误杀；加 || true
        (crontab -l 2>/dev/null | grep -v "baihu/keepalive.sh" || true) | crontab -
        log_ok "已删除旧的保活 crontab（改用守护进程）"
    fi
}

setup_guardian() {
    # 守护跑在 Node.js 站点（Passenger 托管）里，每 10 秒检查 baihu 进程，不在就拉起。
    # 同名站点已有别人的守护程序时不覆盖（比如用户自己的 Uptime Kuma 守护），提示手动加进程。
    if [ -f "$GUARD_DIR/app.js" ] && ! grep -q "baihu-guardian" "$GUARD_DIR/app.js"; then
        log_warn "检测到 $GUARD_DOMAIN 已有别的守护程序，不覆盖它"
        echo "  请在那个守护的进程列表里加一项：名称 baihu，命令："
        echo "  nohup bash $BAIHU_DIR/start.sh >> $BAIHU_DIR/logs/baihu.log 2>&1 &"
        return 1
    fi
    if ! devil www list </dev/null 2>/dev/null | grep -q "$GUARD_DOMAIN"; then
        local node_bin="/usr/local/bin/node22"
        [ -x "$node_bin" ] || node_bin=$(command -v node || true)
        if [ -z "$node_bin" ]; then
            log_warn "没找到 node，守护进程装不了"
            return 1
        fi
        if ! devil www add "$GUARD_DOMAIN" nodejs "$node_bin" </dev/null >/dev/null 2>&1; then
            log_warn "守护站点 $GUARD_DOMAIN 创建失败"
            return 1
        fi
    fi
    mkdir -p "$GUARD_DIR/tmp"
    # 取 guardian.js：优先脚本同目录，否则从仓库 raw 下载（失败只影响守护，不中断安装）
    if [ -f "$SCRIPT_DIR/guardian.js" ]; then
        cp "$SCRIPT_DIR/guardian.js" "$GUARD_DIR/app.js"
    elif ! curl -fsSL "$RAW_BASE/guardian.js" -o "$GUARD_DIR/app.js"; then
        log_warn "下载 guardian.js 失败，守护进程没装上"
        return 1
    fi
    cat > "$GUARD_DIR/guardian.json" <<EOF
{"baihuDir": "$BAIHU_DIR", "checkIntervalSec": 10, "port": 3000}
EOF
    # 删掉主机自带的默认首页，否则打开守护地址根路径看到的是主机占位页而不是状态
    rm -f "$GUARD_DIR/public/index.html"
    touch "$GUARD_DIR/tmp/restart.txt"
    devil www restart "$GUARD_DOMAIN" </dev/null >/dev/null 2>&1 || true
    GUARD_OK=1
    log_ok "守护进程已安装: http://$GUARD_DOMAIN （每 10 秒检查，面板不在自动拉起）"
    return 0
}

# ---------- 备份辅助函数 ----------
build_repo_ssh() {
    # 用 BACKUP_REPO 拼 BACKUP_REPO_SSH（已拼好则不动）
    if [ -z "$BACKUP_REPO_SSH" ] && [ -n "${BACKUP_REPO:-}" ]; then
        case "$BACKUP_REPO" in
            git@github.com:*) BACKUP_REPO_SSH="$BACKUP_REPO" ;;
            https://github.com/*) BACKUP_REPO_SSH="git@github.com:${BACKUP_REPO#https://github.com/}" ;;
            */*) BACKUP_REPO_SSH="git@github.com:${BACKUP_REPO}.git" ;;
            *) log_warn "BACKUP_REPO 格式无法识别: $BACKUP_REPO" ;;
        esac
        case "$BACKUP_REPO_SSH" in *.git) ;; *) [ -n "$BACKUP_REPO_SSH" ] && BACKUP_REPO_SSH="${BACKUP_REPO_SSH}.git" ;; esac
    fi
}

ask_backup_branch() {
    # 交互时问备份分支（环境变量 BACKUP_BRANCH 已给则不问）；回车用 main
    [ -t 0 ] || return 0
    [ -n "$BACKUP_BRANCH_SET" ] && return 0
    while true; do
        read -r -p "备份存到哪个分支？直接回车用 main；想和别的备份分开可以填个新名字（没有会自动新建）: " ANS_BRANCH || true
        ANS_BRANCH="${ANS_BRANCH:-main}"
        if git check-ref-format --branch "$ANS_BRANCH" >/dev/null 2>&1; then
            BACKUP_BRANCH="$ANS_BRANCH"
            BACKUP_BRANCH_SET=1   # 问过一次就不再问（还原流程后面还会走到备份配置段）
            break
        fi
        echo "  分支名不合法（不能有空格和特殊符号），换个名字试试"
    done
    [ "$BACKUP_BRANCH" != "main" ] && log_info "备份分支: $BACKUP_BRANCH"
}

clone_backup_repo() {
    # $1=目标目录；返回: 0=克隆成功 1=分支还不存在(没备份) 2=其他失败
    if GIT_SSH_COMMAND="ssh -i $SSH_KEY -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new" \
        git clone --depth 1 -b "$BACKUP_BRANCH" "$BACKUP_REPO_SSH" "$1" >/dev/null 2>&1; then
        return 0
    fi
    if GIT_SSH_COMMAND="ssh -i $SSH_KEY -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new" \
        git ls-remote --exit-code "$BACKUP_REPO_SSH" "refs/heads/$BACKUP_BRANCH" >/dev/null 2>&1; then
        return 2
    fi
    return 1
}

ensure_backup_ready() {
    # 生成 Deploy Key 并验证仓库可达；交互时停下来等加公钥（回车重试，s 取消）
    # 返回: 0=可达 1=不可达(非交互) 2=用户取消
    mkdir -p "$HOME/.ssh" "$(dirname "$CONFIG_FILE")"
    chmod 700 "$HOME/.ssh"
    if [ ! -f "$SSH_KEY" ]; then
        ssh-keygen -t ed25519 -N "" -C "baihu-backup@${DOMAIN}" -f "$SSH_KEY" >/dev/null
        log_ok "备份钥匙已生成: $SSH_KEY"
    fi
    ssh-keyscan -t ed25519,rsa github.com >> "$HOME/.ssh/known_hosts" 2>/dev/null || true
    sort -u "$HOME/.ssh/known_hosts" -o "$HOME/.ssh/known_hosts" 2>/dev/null || true
    if GIT_SSH_COMMAND="ssh -i $SSH_KEY -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new" git ls-remote "$BACKUP_REPO_SSH" >/dev/null 2>&1; then
        log_ok "备份钥匙已生效，能连上备份仓库了"
        return 0
    fi
    if [ ! -t 0 ]; then
        log_warn "暂时连不上备份仓库（多半是钥匙还没加到仓库）"
        return 1
    fi
    echo ""
    log_warn "还连不上备份仓库，多半是这台机的钥匙还没加到仓库（每个账号都要加一次自己这把，旧的不通用）"
    echo "  请按下面步骤把这把钥匙加到备份仓库："
        echo "    打开备份仓库页面 → Settings → Deploy keys → Add deploy key"
        echo "    把下面整行粘贴进去，勾上 Allow write access（允许写入），点 Add key："
    echo "  ------------------------------------------------------------------"
    cat "${SSH_KEY}.pub"
    echo "  ------------------------------------------------------------------"
    while true; do
        read -r -p "加好后按回车再试一次（输入 s 跳过备份）: " ANS || true
        case "$ANS" in s|S|skip) return 2 ;; esac
        if GIT_SSH_COMMAND="ssh -i $SSH_KEY -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new" git ls-remote "$BACKUP_REPO_SSH" >/dev/null 2>&1; then
            log_ok "备份钥匙已生效，能连上备份仓库了"
            return 0
        fi
        echo "  还是连不上，检查一下：钥匙是不是加到了正确的仓库、Allow write access 勾了没有"
    done
}

find_latest_backup_zip() {
    # $1=克隆目录；输出最新 backup_*.zip 路径，无则空。
    # 只按文件名排序：backup_YYYYMMDD_HHMMSS.zip 字典序即时间序。
    # 不要用 git log 找"最近新增"：克隆是 --depth 1 浅克隆，只有一个提交，
    # diff 会把全部文件都算成新增，grep 第一个拿到的是最旧的（实测还原错选了最旧备份）。
    ls "$1"/backup_*.zip 2>/dev/null | sort | tail -n 1 || true
}

do_restore_zip() {
    # $1=zip 路径；成功置 RESTORED=1/RESTORED_FILE 并返回 0，失败返回 1
    local zip="$1"
    mkdir -p "$BAIHU_DIR/data/backups"
    cp "$zip" "$BAIHU_DIR/data/backups/"
    # 两种备份格式：面板原生 zip（JSON 导出，走 baihu restore）与
    # 本机快照 zip（含 baihu.db，直接解包覆盖 data/scripts/configs）
    if python3 -c "import sys,zipfile; sys.exit(0 if 'baihu.db' in zipfile.ZipFile(sys.argv[1]).namelist() else 1)" "$zip"; then
        if python3 - "$zip" "$BAIHU_DIR" <<'PYEOF'
import os, shutil, sys, zipfile
zpath, dest = sys.argv[1], sys.argv[2]
tmp = os.path.join(dest, "data", ".restore-tmp")
shutil.rmtree(tmp, ignore_errors=True)
os.makedirs(tmp, exist_ok=True)
with zipfile.ZipFile(zpath) as z:
    z.extractall(tmp)
shutil.copy(os.path.join(tmp, "baihu.db"), os.path.join(dest, "data", "baihu.db"))
# 首次启动的旧库可能留下 WAL/SHM：不删的话面板下次打开会把旧库的 WAL 重放回来，
# 还原的数据库会被覆盖回首次启动的新库（实测 2026-12-06）
for suf in ("-wal", "-shm", "-journal"):
    p = os.path.join(dest, "data", "baihu.db" + suf)
    if os.path.exists(p):
        os.remove(p)
for src, dst in (("data/scripts", "data/scripts"), ("configs", "configs")):
    s = os.path.join(tmp, src)
    if os.path.isdir(s):
        d = os.path.join(dest, dst)
        shutil.rmtree(d, ignore_errors=True)
        shutil.copytree(s, d)
shutil.rmtree(tmp, ignore_errors=True)
print("[INFO] 本机快照还原完成")
PYEOF
        then
            RESTORED=1
            RESTORED_FILE="$(basename "$zip")"
            log_ok "已从备份还原: $RESTORED_FILE"
            return 0
        fi
    else
        # 面板原生还原会把慢 SQL 日志整段打到终端刷屏：输出收进临时日志，
        # 成功只报结果，失败才把日志尾巴打出来方便排查
        local rlog
        rlog=$(mktemp)
        log_info "正在还原数据（备份大时要等一会儿，别中断）..."
        if (cd "$BAIHU_DIR" && rm -f data/baihu.db-wal data/baihu.db-shm data/baihu.db-journal && ./baihu restore "data/backups/$(basename "$zip")") >"$rlog" 2>&1; then
            rm -f "$rlog"
            RESTORED=1
            RESTORED_FILE="$(basename "$zip")"
            log_ok "已从备份还原: $RESTORED_FILE"
            return 0
        fi
        log_err "还原失败，最后几行日志:"
        tail -n 20 "$rlog" || true
        rm -f "$rlog"
    fi
    return 1
}


# ---------- 模式选择（交互菜单） ----------
MODE="${INSTALL_MODE:-}"
# 是否已有安装：没装过时升级/卸载不可用
INSTALLED=0
if [ -f "$BAIHU_DIR/baihu" ] || [ -f "$BAIHU_DIR/data/baihu.db" ]; then
    INSTALLED=1
fi
if [ -z "$MODE" ] && [ -t 0 ]; then
    if [ "$INSTALLED" = "1" ]; then
        DEF_CHOICE=4
    else
        DEF_CHOICE=1
    fi
    echo "请选择要做什么（输入数字后回车）："
    echo "  1) 全新安装（第一次装，或想重装一个干净的；旧数据会先存到 baihu_backup_日期时间 文件夹，不会直接删）"
    echo "  2) 备份还原安装（重装面板，并把之前备份的数据恢复回来）"
    if [ "$INSTALLED" = "1" ]; then
        echo "  3) 从备份还原（面板不动，只把备份里的数据恢复回来）"
        echo "  4) 升级（只更新面板程序，你的数据和设置都保留）"
        echo "  5) 卸载（删掉面板程序和数据，备份仓库里的备份不受影响）"
    else
        echo "  3) 从备份还原（还没装过面板，不可用）"
        echo "  4) 升级（还没装过面板，不可用）"
        echo "  5) 卸载（还没装过面板，不可用）"
    fi
    while [ -z "$MODE" ]; do
        read -r -p "输入序号 [默认 $DEF_CHOICE]: " CHOICE || true
        case "${CHOICE:-$DEF_CHOICE}" in
            1) MODE=fresh ;;
            2) MODE=restore ;;
            3) if [ "$INSTALLED" = "1" ]; then MODE=restore_only; else log_warn "还没装过面板，不能单独还原，请选 2 备份还原安装"; fi ;;
            4) if [ "$INSTALLED" = "1" ]; then MODE=upgrade; else log_warn "还没装过面板，不能升级，请选 1 全新安装"; fi ;;
            5) if [ "$INSTALLED" = "1" ]; then MODE=uninstall; else log_warn "还没装过面板，无需卸载"; fi ;;
            *) log_warn "无效选择: $CHOICE" ;;
        esac
    done
    echo ""
fi
MODE="${MODE:-upgrade}"
case "$MODE" in
    fresh)   INSTALL_MODE=fresh ;;
    restore) INSTALL_MODE=fresh; RESTORE_BACKUP=1 ;;
    restore_only) ;;
    upgrade) INSTALL_MODE=upgrade ;;
    uninstall) ;;
    *) log_err "INSTALL_MODE 无效: $MODE（可选 fresh|restore|restore_only|upgrade|uninstall）"; exit 1 ;;
esac
# 非交互指定升级/卸载/单独还原时同样校验：没装过直接报错，不往下跑
if [ "$INSTALLED" != "1" ] && { [ "$MODE" = "upgrade" ] || [ "$MODE" = "uninstall" ] || [ "$MODE" = "restore_only" ]; }; then
    log_err "还没装过面板，不能执行 $MODE；请先选 1 全新安装"
    exit 1
fi

# ---------- 卸载 ----------
if [ "$MODE" = "uninstall" ]; then
    echo "将卸载白虎面板：删除 $BAIHU_DIR 下的面板程序、数据、设置和备份配置。"
    echo "（备份仓库里的备份文件不受影响；你的 SSH 登录钥匙不会动）"
    if [ -t 0 ]; then
        read -r -p "确认卸载？[y/N]: " ANS || true
        case "$ANS" in y|Y|yes|YES) ;; *) echo "已取消。"; exit 0 ;; esac
    fi
    # 先删守护（站点+旧 crontab），防止停了面板又被拉起
    if devil www list </dev/null 2>/dev/null | grep -q "$GUARD_DOMAIN"; then
        if [ -f "$GUARD_DIR/app.js" ] && grep -q "baihu-guardian" "$GUARD_DIR/app.js"; then
            devil www del "$GUARD_DOMAIN" </dev/null >/dev/null 2>&1 || true
            rm -rf "$HOME/domains/$GUARD_DOMAIN"
            log_ok "已删除守护站点 $GUARD_DOMAIN"
        else
            log_warn "守护站点 $GUARD_DOMAIN 是别的程序在用，没动它（记得从它的进程列表里删掉 baihu）"
        fi
    fi
    remove_crontab_keepalive
    stop_baihu
    if [ -d "$BAIHU_DIR" ]; then
        cd "$BAIHU_DIR"
        rm -rf baihu configs data logs start.sh backup.sh keepalive.sh baihu-freebsd-amd64.tar.gz
        log_ok "已删除面板文件"
    fi
    devil www del "$DOMAIN" </dev/null >/dev/null 2>&1 || true
    UNINSTALL_PORT=$(current_port)
    if [ -n "$UNINSTALL_PORT" ]; then
        devil port del tcp "$UNINSTALL_PORT" </dev/null >/dev/null 2>&1 || devil port del "$UNINSTALL_PORT" </dev/null >/dev/null 2>&1 || true
    fi
    rm -f "$CONFIG_FILE" "$PORT_FILE"
    rm -rf "$HOME/baihu-backup-repo"
    log_ok "已删除备份配置 $CONFIG_FILE、站点 $DOMAIN 与预留端口"
    if [ -f "$SSH_KEY" ] && [ -t 0 ]; then
        read -r -p "同时删除备份用的钥匙（$SSH_KEY）？[y/N]: " ANS || true
        case "$ANS" in y|Y|yes|YES) rm -f "$SSH_KEY" "${SSH_KEY}.pub"; log_ok "备份钥匙已删除（记得去备份仓库的 Settings → Deploy keys 里删掉对应的那把钥匙）" ;; esac
    fi
    echo ""
    echo "卸载完成。"
    exit 0
fi

# ---------- 单独还原：不重装，只把备份数据覆盖到现有安装 ----------
if [ "$MODE" = "restore_only" ]; then
    RESTORED=0
    RESTORED_FILE=""
    if [ -z "${BACKUP_REPO:-}" ] && [ -z "$BACKUP_REPO_SSH" ] && [ -t 0 ]; then
        echo "备份仓库就是一个你自己的 GitHub 仓库，备份文件会存到那里。还没有的话，先去 github.com 新建一个（建议选 Private 私有）。"
        while [ -z "${BACKUP_REPO:-}" ]; do
            read -r -p "请输入备份仓库（格式：GitHub用户名/仓库名，例如 zhangsan/baihu-backup；输入 s 取消还原）: " BACKUP_REPO || true
            case "$BACKUP_REPO" in
                s|S|skip) echo "已取消，未改动现有安装。"; exit 0 ;;
                "") echo "  还原必须填备份仓库（输入 s 取消还原）" ;;
                */*) ;;
                *) echo "  格式不对，要写成 GitHub用户名/仓库名 这样（输入 s 取消还原）"; BACKUP_REPO="" ;;
            esac
        done
    fi
    ask_backup_branch
    build_repo_ssh
    if [ -z "$BACKUP_REPO_SSH" ]; then
        log_err "单独还原需要备份仓库，请用 BACKUP_REPO=GitHub用户名/仓库名 指定"
        exit 1
    fi
    rc=0; ensure_backup_ready || rc=$?
    if [ "$rc" = "2" ]; then
        echo "已取消，未改动现有安装。"
        exit 0
    elif [ "$rc" != "0" ]; then
        log_err "连不上备份仓库，没法还原，未改动现有安装"
        exit 1
    fi
    TMP_REPO=$(mktemp -d)
    crc=0; clone_backup_repo "$TMP_REPO/repo" || crc=$?
    if [ "$crc" = "1" ]; then
        log_err "备份仓库的 $BACKUP_BRANCH 分支还没有备份，没法还原，未改动现有安装"
        rm -rf "$TMP_REPO"
        exit 1
    elif [ "$crc" != "0" ]; then
        log_err "从备份仓库下载备份失败，没法还原，未改动现有安装"
        rm -rf "$TMP_REPO"
        exit 1
    fi
    LATEST_ZIP=$(find_latest_backup_zip "$TMP_REPO/repo")
    if [ -z "$LATEST_ZIP" ]; then
        log_err "备份仓库里还没有备份文件，没法还原，未改动现有安装"
        rm -rf "$TMP_REPO"
        exit 1
    fi
    if [ -t 0 ]; then
        read -r -p "将用备份 $(basename "$LATEST_ZIP") 覆盖现在的面板数据（程序不动），确认？[y/N]: " ANS || true
        case "$ANS" in y|Y|yes|YES) ;; *) echo "已取消，未改动现有安装。"; rm -rf "$TMP_REPO"; exit 0 ;; esac
    fi
    if ! do_restore_zip "$LATEST_ZIP"; then
        log_err "还原失败，现有数据可能已部分覆盖，请检查面板"
        rm -rf "$TMP_REPO"
        exit 1
    fi
    rm -rf "$TMP_REPO"
    # 备份配置缺失时补一份（已有则不动）
    if [ ! -f "$CONFIG_FILE" ]; then
        mkdir -p "$(dirname "$CONFIG_FILE")"
        cat > "$CONFIG_FILE" <<EOF
# 白虎面板备份配置（install.sh 生成，勿提交到仓库）
BACKUP_REPO_SSH="$BACKUP_REPO_SSH"
BACKUP_BRANCH="$BACKUP_BRANCH"
KEEP_BACKUPS="$KEEP_BACKUPS"
PANEL_URL="https://$DOMAIN"
EOF
        chmod 600 "$CONFIG_FILE"
        log_ok "备份配置已保存"
    fi
    # 还原会盖掉 data/scripts，跨平台还原时把 serv00/ct8 版 backup.sh 放回去
    fetch_sibling "backup.sh" "$BAIHU_DIR/backup.sh"
    chmod +x "$BAIHU_DIR/backup.sh"
    mkdir -p "$BAIHU_DIR/data/scripts"
    cp "$BAIHU_DIR/backup.sh" "$BAIHU_DIR/data/scripts/backup.sh"
    chmod +x "$BAIHU_DIR/data/scripts/backup.sh"
    echo ""
    echo "还原完成（$RESTORED_FILE），正在重启面板用上还原后的数据..."
    stop_baihu
    start_baihu
    sleep 3
    if pgrep -x baihu >/dev/null 2>&1; then
        log_ok "面板已重启: https://$DOMAIN"
    else
        log_warn "面板没起来，看一下日志: tail $BAIHU_DIR/logs/baihu.log（保活会在 1 分钟内再拉起）"
    fi
    exit 0
fi

# ---------- 全新安装覆盖已有安装时先确认 ----------
if [ "$MODE" = "fresh" ] && [ "$INSTALLED" = "1" ] && [ -t 0 ]; then
    echo ""
    log_warn "检测到已经装过面板：全新安装会把现在的程序和数据先存到 baihu_backup_日期时间 文件夹，再装一份全新的（旧数据不会带过来）。"
    read -r -p "确认继续全新安装？[y/N]: " ANS || true
    case "$ANS" in y|Y|yes|YES) ;; *) echo "已取消，未改动现有安装。"; exit 0 ;; esac
fi

# ---------- 还原模式预检：先确认覆盖 + 仓库里真有备份，再动手下载 ----------
PRECHECKED_ZIP=""
PRECHECK_TMP=""
if [ "$MODE" = "restore" ]; then
    if [ "$INSTALLED" = "1" ] && [ -t 0 ]; then
        echo ""
        log_warn "检测到已经装过面板：还原会把现在的数据先存到 baihu_backup_日期时间 文件夹，再用备份里的数据覆盖。"
        read -r -p "确认继续还原？[y/N]: " ANS || true
        case "$ANS" in y|Y|yes|YES) ;; *) echo "已取消，未改动现有安装。"; exit 0 ;; esac
    fi
    if [ -z "${BACKUP_REPO:-}" ] && [ -z "$BACKUP_REPO_SSH" ] && [ -t 0 ]; then
        echo "备份仓库就是一个你自己的 GitHub 仓库，备份文件会存到那里。还没有的话，先去 github.com 新建一个（建议选 Private 私有）。"
        while [ -z "${BACKUP_REPO:-}" ]; do
            read -r -p "请输入备份仓库（格式：GitHub用户名/仓库名，例如 zhangsan/baihu-backup；输入 s 取消还原）: " BACKUP_REPO || true
            case "$BACKUP_REPO" in
                s|S|skip) echo "已取消，未改动现有安装。"; exit 0 ;;
                "") echo "  还原模式必须填备份仓库（输入 s 取消还原）" ;;
                */*) ;;
                *) echo "  格式不对，要写成 GitHub用户名/仓库名 这样（输入 s 取消还原）"; BACKUP_REPO="" ;;
            esac
        done
    fi
    ask_backup_branch
    build_repo_ssh
    if [ -z "$BACKUP_REPO_SSH" ]; then
        log_err "备份还原安装需要备份仓库，请用 BACKUP_REPO=GitHub用户名/仓库名 指定"
        exit 1
    fi
    rc=0; ensure_backup_ready || rc=$?
    if [ "$rc" = "2" ]; then
        echo "已取消，未改动现有安装。"
        exit 0
    elif [ "$rc" != "0" ]; then
        log_err "连不上备份仓库，没法还原，未改动现有安装"
        exit 1
    fi
    BACKUP_READY=1
    PRECHECK_TMP=$(mktemp -d)
    crc=0; clone_backup_repo "$PRECHECK_TMP/repo" || crc=$?
    if [ "$crc" = "1" ]; then
        log_err "备份仓库的 $BACKUP_BRANCH 分支还没有备份，没法还原，未改动现有安装"
        rm -rf "$PRECHECK_TMP"
        exit 1
    elif [ "$crc" != "0" ]; then
        log_err "从备份仓库下载备份失败，没法还原，未改动现有安装"
        rm -rf "$PRECHECK_TMP"
        exit 1
    fi
    PRECHECKED_ZIP=$(find_latest_backup_zip "$PRECHECK_TMP/repo")
    if [ -z "$PRECHECKED_ZIP" ]; then
        log_err "备份仓库里还没有备份文件，没法还原，未改动现有安装"
        rm -rf "$PRECHECK_TMP"
        exit 1
    fi
    log_ok "检查通过：将用备份 $(basename "$PRECHECKED_ZIP") 还原"
fi

# ---------- 全新/还原安装选版本（交互） ----------
if { [ "$MODE" = "fresh" ] || [ "$MODE" = "restore" ]; } && [ -z "${BAIHU_VERSION:-}" ] && [ -t 0 ]; then
    TAGS=$(curl -sSf "https://api.github.com/repos/oyz8/Serv00-CT8-Baihu/releases?per_page=8" \
        | python3 -c "import sys,json; [print(r['tag_name']) for r in json.load(sys.stdin)]" 2>/dev/null || true)
    if [ -n "$TAGS" ]; then
        LATEST_TAG=$(sed -n '1p' <<< "$TAGS")
        echo "请选择白虎版本（直接回车用最新版）："
        i=0
        while IFS= read -r t; do i=$((i+1)); echo "  $i) $t"; done <<< "$TAGS"
        echo "  0) 手动输入版本号"
        read -r -p "输入序号 [默认 1=最新版 $LATEST_TAG]: " VCHOICE || true
        case "${VCHOICE:-1}" in
            0|m|M)
                read -r -p "输入版本号（如 v1.7.0）: " BAIHU_VERSION || true
                [ -n "${BAIHU_VERSION:-}" ] || { log_err "未输入版本号"; exit 1; }
                ;;
            *[!0-9]*)
                log_err "无效选择: $VCHOICE"; exit 1 ;;
            *)
                BAIHU_VERSION=$(sed -n "${VCHOICE:-1}p" <<< "$TAGS")
                [ -n "$BAIHU_VERSION" ] || { log_err "序号超出范围: $VCHOICE"; exit 1; }
                ;;
        esac
        echo ""
    fi
fi

# ---------- 版本 ----------
if [ -z "${BAIHU_VERSION:-}" ]; then
    log_info "正在获取最新版本..."
    BAIHU_VERSION=$(curl -sSf "https://api.github.com/repos/oyz8/Serv00-CT8-Baihu/releases/latest" \
        | python3 -c "import sys,json; print(json.load(sys.stdin)['tag_name'])" 2>/dev/null || true)
    [ -n "$BAIHU_VERSION" ] || { log_err "无法获取最新版本，请用 BAIHU_VERSION=vX.Y.Z 指定"; exit 1; }
fi
log_ok "安装版本: $BAIHU_VERSION"
BAIHU_URL="https://github.com/oyz8/Serv00-CT8-Baihu/releases/download/${BAIHU_VERSION}/baihu-freebsd-amd64.tar.gz"

# ---------- 安装主程序 ----------
mkdir -p "$BAIHU_DIR"
cd "$BAIHU_DIR"

if [ -f "./baihu" ] || [ -d "./data" ]; then
    if [ "$INSTALL_MODE" = "fresh" ]; then
        BACKUP_DIR="${BAIHU_DIR}_backup_$(date +%Y%m%d_%H%M%S)"
        log_warn "全新安装：旧数据已存到 $BACKUP_DIR"
        mkdir -p "$BACKUP_DIR"
        for p in baihu configs data logs; do [ -e "./$p" ] && mv "./$p" "$BACKUP_DIR/" || true; done
    else
        log_info "检测到已装过，只更新程序，数据和设置保留"
    fi
fi

if pgrep -x baihu >/dev/null 2>&1; then
    log_warn "停止旧进程..."
    stop_baihu
fi

log_info "下载白虎面板 $BAIHU_VERSION（FreeBSD 版）..."
rm -f baihu-freebsd-amd64.tar.gz
curl -fSL --progress-bar -o baihu-freebsd-amd64.tar.gz "$BAIHU_URL" || { log_err "下载失败"; exit 1; }
tar -xzf baihu-freebsd-amd64.tar.gz
mv -f baihu-freebsd-amd64 baihu
chmod +x baihu
rm -f baihu-freebsd-amd64.tar.gz
log_ok "主程序就绪"

BAIHU_PORT=$(alloc_port)
log_ok "面板端口: $BAIHU_PORT"
if [ ! -f "./configs/config.ini" ]; then
    mkdir -p configs logs
    cat > configs/config.ini <<EOF
[server]
port = $BAIHU_PORT
host = $BAIHU_HOST
url_prefix =

[database]
type = sqlite
host = localhost
port = 3306
user = root
password =
dbname = ql_panel
table_prefix = baihu_
EOF
    log_ok "配置已写入"
else
    # 已有配置：把端口对齐到预留端口（FreeBSD sed -i 要带参数，用临时文件重写）
    sed "s/^port = .*/port = $BAIHU_PORT/" configs/config.ini > configs/config.ini.tmp && mv configs/config.ini.tmp configs/config.ini
fi
mkdir -p logs data

fetch_sibling "start.sh" "$BAIHU_DIR/start.sh"
chmod +x "$BAIHU_DIR/start.sh"
# 保活改由守护进程（guardian.js，见 setup_guardian）负责，不再需要 keepalive.sh
rm -f "$BAIHU_DIR/keepalive.sh"

# ---------- 语言管理工具 mise（面板「语言依赖」页面要用，缺了会报错） ----------
# 装到 ~/.local/bin（start.sh 已把该目录加进 PATH）；失败不中断安装（MISE_INSTALL=0 可跳过）
if [ "${MISE_INSTALL:-1}" != "0" ] && [ ! -x "$HOME/.local/bin/mise" ]; then
    log_info "正在安装语言管理工具 mise（面板里装 Python/Node 等语言要用）..."
    MISE_TAG=$(curl -sSf "https://api.github.com/repos/jdx/mise/releases/latest" \
        | python3 -c "import sys,json; print(json.load(sys.stdin)['tag_name'])" 2>/dev/null || true)
    if [ -n "$MISE_TAG" ]; then
        MISE_TMP=$(mktemp -d)
        if curl -fsSL -o "$MISE_TMP/mise.tar.gz" \
            "https://github.com/jdx/mise/releases/download/${MISE_TAG}/mise-${MISE_TAG}-freebsd-x64.tar.gz" \
            && tar -xzf "$MISE_TMP/mise.tar.gz" -C "$MISE_TMP"; then
            mkdir -p "$HOME/.local/bin"
            cp "$MISE_TMP/mise/bin/mise" "$HOME/.local/bin/mise" && chmod +x "$HOME/.local/bin/mise"
            log_ok "mise 已安装（$MISE_TAG）"
        else
            log_warn "mise 下载失败，面板「语言依赖」页面暂时用不了（不影响其他功能，可重跑安装补装）"
        fi
        rm -rf "$MISE_TMP"
    else
        log_warn "获取 mise 版本失败，跳过（不影响其他功能）"
    fi
fi

# ---------- 首次启动获取默认密码 ----------
DEFAULT_PASSWORD=""
if [ ! -f "./data/baihu.db" ]; then
    log_info "首次启动，获取默认密码..."
    nohup ./start.sh > logs/baihu-init.log 2>&1 &
    INIT_PID=$!
    for _ in $(seq 1 30); do
        # FreeBSD 的 grep 没有 -P，用 python3 从日志里提取密码
        DEFAULT_PASSWORD=$(python3 - logs/baihu-init.log <<'PYEOF' 2>/dev/null || true
import re, sys
try:
    text = open(sys.argv[1], encoding="utf-8", errors="ignore").read()
except Exception:
    text = ""
m = re.findall(r"密\s*码:\s*([^,\s]+)", text) or re.findall(r"password:\s*(\S+)", text)
print(m[-1] if m else "")
PYEOF
)
        [ -n "$DEFAULT_PASSWORD" ] && break
        sleep 2
    done
    kill "$INIT_PID" 2>/dev/null || true
    wait "$INIT_PID" 2>/dev/null || true
    stop_baihu
fi

# ---------- 备份：先问是否开启，再配仓库/钥匙/还原 ----------
BACKUP_REPO_SSH="${BACKUP_REPO_SSH:-}"
BACKUP_ENABLED=1
# 升级模式：备份早就设置好了，不询问、不改动已有配置（除非显式给了仓库环境变量要重配）
KEEP_BACKUP_CFG=0
if [ "$MODE" = "upgrade" ] && [ -z "${BACKUP_REPO:-}" ] && [ -z "$BACKUP_REPO_SSH" ]; then
    KEEP_BACKUP_CFG=1
    BACKUP_ENABLED=0
    # 读已有配置供汇总显示（不改动文件本身）
    [ -f "$CONFIG_FILE" ] && BACKUP_REPO_SSH=$(grep -E '^BACKUP_REPO_SSH=' "$CONFIG_FILE" | tail -1 | cut -d= -f2- | tr -d '"' || true)
    # 分支也要读已有配置，否则汇总会误报默认 main
    if [ -f "$CONFIG_FILE" ] && [ -z "$BACKUP_BRANCH_SET" ]; then
        CFG_BRANCH=$(grep -E '^BACKUP_BRANCH=' "$CONFIG_FILE" | tail -1 | cut -d= -f2- | tr -d '"' || true)
        [ -n "$CFG_BRANCH" ] && BACKUP_BRANCH="$CFG_BRANCH"
    fi
fi
# 环境变量已给仓库、或选了备份还原安装时，默认开启，不再询问
if [ "$KEEP_BACKUP_CFG" != "1" ] && [ -z "${BACKUP_REPO:-}" ] && [ -z "$BACKUP_REPO_SSH" ] && [ "$MODE" != "restore" ] && [ -t 0 ]; then
    echo ""
    read -r -p "要不要开启自动备份？开启后每天自动把面板数据备份到你的 GitHub 仓库。[Y/n]: " ANS || true
    case "$ANS" in n|N|no|NO) BACKUP_ENABLED=0 ;; esac
fi

RESTORED=0
RESTORED_FILE=""
BACKUP_READY="${BACKUP_READY:-0}"   # 还原模式预检可能已置 1，不要覆盖

if [ "$BACKUP_ENABLED" = "1" ]; then
    log_info "配置自动备份..."
    # 备份仓库每人不同：环境变量没给时，交互终端里现场询问。
    # 已选择开启备份就不允许回车跳过：必须填仓库，输入 s 才取消备份。
    if [ -z "${BACKUP_REPO:-}" ] && [ -z "$BACKUP_REPO_SSH" ] && [ -t 0 ]; then
        echo "备份仓库就是一个你自己的 GitHub 仓库，备份文件会存到那里。还没有的话，先去 github.com 新建一个（建议选 Private 私有）。"
        while [ -z "${BACKUP_REPO:-}" ]; do
            read -r -p "请输入备份仓库（格式：GitHub用户名/仓库名，例如 zhangsan/baihu-backup；输入 s 取消备份）: " BACKUP_REPO || true
            case "$BACKUP_REPO" in
                s|S|skip) BACKUP_ENABLED=0; BACKUP_REPO=""; break ;;
                "") echo "  已选择开启备份，仓库不能为空（输入 s 取消备份）" ;;
                */*) ;;
                *) echo "  格式不对，要写成 GitHub用户名/仓库名 这样（输入 s 取消备份）"; BACKUP_REPO="" ;;
            esac
        done
    fi
    ask_backup_branch
    build_repo_ssh
    if [ -z "$BACKUP_REPO_SSH" ]; then
        BACKUP_ENABLED=0
        log_info "未填备份仓库，跳过备份"
    fi
fi
# 还原模式没有仓库就无从还原：非交互直接报错，交互取消备份则降级全新安装
if [ "$MODE" = "restore" ] && [ "$BACKUP_ENABLED" != "1" ]; then
    if [ -t 0 ]; then
        log_warn "未配置备份仓库，还原跳过，继续全新安装"
    else
        log_err "备份还原安装需要备份仓库，请用 BACKUP_REPO=GitHub用户名/仓库名 指定"
        exit 1
    fi
fi

if [ "$BACKUP_ENABLED" = "1" ] && [ "$BACKUP_READY" != "1" ]; then
    rc=0; ensure_backup_ready || rc=$?
    case $rc in
        0) BACKUP_READY=1 ;;
        2) BACKUP_ENABLED=0 ;;
    esac
fi

# ---------- 还原：先确认仓库里真有备份，再决定是否还原 ----------
# 还原模式/RESTORE_BACKUP=1 时自动还原；全新安装不还原（还原走菜单 2）；
# 升级且已有数据时才询问。RESTORE_BACKUP=0 关。
if [ "$BACKUP_ENABLED" = "1" ] && [ "$BACKUP_READY" = "1" ] && [ "${RESTORE_BACKUP:-}" != "0" ]; then
    TMP_REPO=""
    CLONE_OK=0
    LATEST_ZIP=""
    if [ -n "$PRECHECKED_ZIP" ] && [ -f "$PRECHECKED_ZIP" ]; then
        # 还原模式预检已拉好最新备份，直接用，不再重复 clone
        CLONE_OK=1
        LATEST_ZIP="$PRECHECKED_ZIP"
    else
        TMP_REPO=$(mktemp -d)
        crc=0; clone_backup_repo "$TMP_REPO/repo" || crc=$?
        if [ "$crc" = "0" ]; then
            CLONE_OK=1
            LATEST_ZIP=$(find_latest_backup_zip "$TMP_REPO/repo")
        elif [ "$crc" = "1" ]; then
            # 分支还不存在 = 还没备份过，首次备份时 backup.sh 会自动建分支
            CLONE_OK=1
        fi
    fi
    if [ "$CLONE_OK" = "1" ]; then
        DO_RESTORE=0
        if [ -z "$LATEST_ZIP" ]; then
            log_info "备份仓库里还没有备份文件，跳过还原"
        elif [ "${RESTORE_BACKUP:-}" = "1" ] || [ "$MODE" = "restore" ]; then
            DO_RESTORE=1
            log_info "正在用最新备份还原: $(basename "$LATEST_ZIP")"
        elif [ "$MODE" = "fresh" ]; then
            # 全新安装就是全新：不把旧备份还原进来（还原走菜单 2）
            log_info "全新安装不还原旧备份（仓库里有 $(basename "$LATEST_ZIP")，如需还原请选 2 备份还原安装）"
        elif [ -t 0 ]; then
            read -r -p "备份仓库里有备份 $(basename "$LATEST_ZIP")，是否还原覆盖当前数据？[y/N]: " ANS || true
            case "$ANS" in y|Y|yes|YES) DO_RESTORE=1 ;; *) log_info "已跳过还原" ;; esac
        fi
        if [ "$DO_RESTORE" = "1" ]; then
            do_restore_zip "$LATEST_ZIP" || log_warn "备份还原失败，继续全新安装"
        fi
    else
        log_warn "从备份仓库下载备份失败，跳过还原"
    fi
    [ -n "$TMP_REPO" ] && rm -rf "$TMP_REPO"
    [ -n "$PRECHECK_TMP" ] && rm -rf "$PRECHECK_TMP"
fi

# 备份脚本必须在还原之后再放：还原会把备份里的 data/scripts 整目录盖过来，
# 跨平台还原（AlwaysData -> serv00/ct8）时里面是旧平台的 backup.sh，不能用。
fetch_sibling "backup.sh" "$BAIHU_DIR/backup.sh"
chmod +x "$BAIHU_DIR/backup.sh"
# 面板任务默认工作目录是 data/scripts，任务命令 bash backup.sh 要在那里能找到
mkdir -p "$BAIHU_DIR/data/scripts"
cp "$BAIHU_DIR/backup.sh" "$BAIHU_DIR/data/scripts/backup.sh"
chmod +x "$BAIHU_DIR/data/scripts/backup.sh"

# 配置文件：备份走本机快照（免面板账号密码），配置里不保存任何面板凭据。
# 升级模式且已有配置时不改动（备份早就设置好了）。
if [ "$KEEP_BACKUP_CFG" = "1" ] && [ -f "$CONFIG_FILE" ]; then
    log_info "备份配置沿用已有的（升级不改动）"
else
    mkdir -p "$(dirname "$CONFIG_FILE")"
    cat > "$CONFIG_FILE" <<EOF
# 白虎面板备份配置（install.sh 生成，勿提交到仓库）
BACKUP_REPO_SSH="$BACKUP_REPO_SSH"
BACKUP_BRANCH="$BACKUP_BRANCH"
KEEP_BACKUPS="$KEEP_BACKUPS"
PANEL_URL="https://$DOMAIN"
EOF
    chmod 600 "$CONFIG_FILE"
    log_ok "备份配置已保存"
fi

# ---------- serv00/ct8 站点自动配置（devil 命令） ----------
SITE_DONE=0
# 允许运行自己的二进制（刚开启时可能需要重新登录 SSH 才生效）
devil binexec on </dev/null >/dev/null 2>&1 || true

setup_proxy() {
    # 域名 -> localhost:$BAIHU_PORT 反向代理
    if devil www list </dev/null 2>/dev/null | grep -q "$DOMAIN"; then
        if devil www list </dev/null 2>/dev/null | grep "$DOMAIN" | grep -q "proxy.*:$BAIHU_PORT"; then
            log_ok "站点已是 proxy 类型并指向端口 $BAIHU_PORT"
            waf_off
            return 0
        fi
        log_info "站点类型转换 -> proxy（端口 $BAIHU_PORT）"
        devil www del "$DOMAIN" </dev/null >/dev/null 2>&1 || true
    fi
    local try
    for try in 1 2 3 4 5; do
        sleep 2
        if devil www add "$DOMAIN" proxy localhost "$BAIHU_PORT" </dev/null >/dev/null 2>&1; then
            log_ok "站点已配置: https://$DOMAIN -> localhost:$BAIHU_PORT"
            waf_off
            return 0
        fi
    done
    return 1
}

waf_off() {
    # 主机自带的 WAF 会把面板脚本编辑器的保存请求误杀（shell 脚本内容触发规则，
    # nginx 直接 403，请求到不了面板，实测 2026-12-06）。面板是登录后才能用的
    # 管理后台，把这个域名的 WAF 关掉（0 = 完全关闭），不影响面板自身登录校验。
    if devil www options "$DOMAIN" waf 0 </dev/null >/dev/null 2>&1; then
        log_ok "已关闭站点 WAF（不关的话面板里保存脚本会被误拦）"
    else
        log_warn "关闭 WAF 没成功，面板里保存脚本可能失败；可手动执行: devil www options $DOMAIN waf 0"
    fi
}

if setup_proxy; then
    SITE_DONE=1
else
    log_warn "站点自动配置没成功，见下方手动步骤"
fi

# ---------- 启动面板 + 保活 ----------
if [ "$SITE_DONE" = "1" ]; then
    if ! pgrep -x baihu >/dev/null 2>&1; then
        log_info "启动面板..."
        start_baihu
    fi
    # 保活：Node 守护进程（不用主机 crontab，管理员删 crontab 也不怕）
    remove_crontab_keepalive
    setup_guardian || log_warn "守护进程没装上，面板死了不会自动拉起；重跑安装命令可重试"
fi

# ---------- 健康检查 ----------
PROJECT_URL="https://$DOMAIN"
PANEL_LOCAL="http://127.0.0.1:$BAIHU_PORT"
if [ "$SITE_DONE" = "1" ]; then
    log_info "等面板能打开..."
    HEALTH_OK=0
    for _ in $(seq 1 15); do
        CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$PANEL_LOCAL/" || echo 000)
        if [ "$CODE" = "200" ]; then log_ok "面板已启动: $PROJECT_URL (本地 HTTP 200)"; HEALTH_OK=1; break; fi
        sleep 4
    done
    if [ "$HEALTH_OK" != "1" ]; then
        log_warn "面板暂时还没响应，看一下日志: tail $BAIHU_DIR/logs/baihu.log"
        log_warn "如果日志提示没权限运行二进制：devil binexec on 后退出 SSH 重新登录，再跑一次安装命令"
    fi
fi

# ---------- 自动创建「本机备份」定时任务 ----------
# 建任务需要登录一次面板：全新装时用刚抓到的初始密码（只用这一次，不落盘）。
# 还原/升级时没有可用密码就跳过自动建任务，手动建即可（任务本身跑 backup.sh 不需要密码）。
TASK_DONE=0
TASK_PASS=""
[ "$RESTORED" != "1" ] && TASK_PASS="$DEFAULT_PASSWORD"
if [ "$SITE_DONE" = "1" ] && [ -n "$BACKUP_REPO_SSH" ] && [ -n "$TASK_PASS" ]; then
    log_info "正在面板里自动建每天备份的任务..."
    CK=$(mktemp)
    curl -s -o /dev/null -c "$CK" "$PANEL_LOCAL/api/v1/auth/login" \
        -H 'content-type: application/json' \
        --data-raw "{\"username\":\"$ADMIN_USERNAME\",\"password\":\"$TASK_PASS\"}" || true
    EXIST=$(curl -s -b "$CK" --max-time 15 "$PANEL_LOCAL/api/v1/tasks?page=1&page_size=50" \
        | python3 -c "import sys,json; d=json.load(sys.stdin); print(any(t.get('name')=='本机备份' for t in d.get('data',{}).get('data',[])))" 2>/dev/null || echo False)
    if [ "$EXIST" = "True" ]; then
        log_ok "「本机备份」任务已存在，跳过创建"
        TASK_DONE=1
    else
        RESP=$(curl -s -b "$CK" --max-time 15 -X POST "$PANEL_LOCAL/api/v1/tasks" \
            -H 'content-type: application/json' \
            --data-raw '{"name":"本机备份","command":"bash backup.sh","schedule":"0 0 4 * * *"}' || true)
        if echo "$RESP" | python3 -c "import sys,json; assert json.load(sys.stdin).get('code')==200" 2>/dev/null; then
            log_ok "「本机备份」任务已创建（每天 04:00）"
            TASK_DONE=1
        else
            log_warn "任务自动创建失败，响应: $(echo "$RESP" | head -c 200)"
        fi
    fi
    rm -f "$CK"
fi

# ---------- 按 serv00/ct8 免费版规格调面板系统设置（仅全新装） ----------
# 免费版内存/进程数有限：调低并发、提前回收内存、缩短日志保留。
# 还原/升级不动用户已有设置；旧版白虎没有这些配置项时（GET 里查不到
# mem_watermark_rate）自动跳过。BAIHU_TUNE_SETTINGS=0 可关。
if [ "$SITE_DONE" = "1" ] && [ -n "$TASK_PASS" ] && [ "${BAIHU_TUNE_SETTINGS:-1}" != "0" ]; then
    CK=$(mktemp)
    curl -s -o /dev/null -c "$CK" "$PANEL_LOCAL/api/v1/auth/login" \
        -H 'content-type: application/json' \
        --data-raw "{\"username\":\"$ADMIN_USERNAME\",\"password\":\"$TASK_PASS\"}" || true
    if curl -s -b "$CK" --max-time 15 "$PANEL_LOCAL/api/v1/settings/site" \
        | python3 -c "import sys,json; sys.exit(0 if 'mem_watermark_rate' in json.load(sys.stdin).get('data',{}) else 1)" 2>/dev/null; then
        log_info "正在按 serv00/ct8 免费版规格调整面板系统设置..."
        SITE_JSON=$(curl -s -b "$CK" --max-time 15 "$PANEL_LOCAL/api/v1/settings/site")
        PAYLOAD=$(printf '%s' "$SITE_JSON" | python3 -c "
import sys, json
d = json.load(sys.stdin).get('data', {})
p = {
  'mem_watermark_rate': '70',
  'cache_max_mb': '30',
  'cache_trim_enabled': True,
  'task_finished_trim': True,
  'cache_trim_spec': d.get('cache_trim_spec') or '@every 5m',
  'page_size': d.get('page_size') or '10',
  'cookie_days': d.get('cookie_days') or '7',
  'scheduler_log_days': '15',
  'scheduler_log_max_count': '3000',
  'push_log_days': '10',
  'push_log_max_count': '2000',
  'login_log_days': '15',
  'login_log_max_count': '500',
  'system_notice_days': '15',
  'system_notice_max_count': '300',
}
print(json.dumps(p))
" 2>/dev/null)
        if [ -n "$PAYLOAD" ] && curl -s -b "$CK" --max-time 15 -X PUT "$PANEL_LOCAL/api/v1/settings/site" \
            -H 'content-type: application/json' --data-raw "$PAYLOAD" \
            | python3 -c "import sys,json; assert json.load(sys.stdin).get('code')==200" 2>/dev/null; then
            curl -s -b "$CK" --max-time 15 -X PUT "$PANEL_LOCAL/api/v1/settings/scheduler" \
                -H 'content-type: application/json' \
                --data-raw '{"worker_count":"2","queue_size":"50","rate_interval":"200"}' >/dev/null || true
            log_ok "系统设置已调整（并发 2、内存水位 70%、日志保留缩短）"
        else
            log_warn "系统设置调整失败，不影响使用，可在面板系统设置里手动改"
        fi
    else
        log_info "这个白虎版本没有内存水位等新配置项，跳过系统设置调整"
    fi
    # 生成通知 Token：备份脚本靠它调面板通知接口，没有它备份通知发不出去。
    # BAIHU_NOTIFY_TOKEN=0 可关；已有 Token 时不重复生成。
    if [ "${BAIHU_NOTIFY_TOKEN:-1}" != "0" ]; then
        EXISTING_TOKEN=$(curl -s -b "$CK" --max-time 15 "$PANEL_LOCAL/api/v1/settings/notify/notify_token" \
            | python3 -c "import sys,json; d=json.load(sys.stdin).get('data'); print(d.get('value') if isinstance(d,dict) else (d or ''))" 2>/dev/null || true)
        if [ -n "$EXISTING_TOKEN" ]; then
            log_info "通知 Token 已存在，不重复生成"
        elif curl -s -b "$CK" --max-time 15 -X POST "$PANEL_LOCAL/api/v1/settings/notify/notify_token/generate" \
            | python3 -c "import sys,json; assert json.load(sys.stdin).get('code')==200" 2>/dev/null; then
            log_ok "通知 Token 已生成（在面板「消息推送」里配好渠道，备份完成就能收到通知）"
        else
            log_warn "通知 Token 生成失败，不影响使用，可在面板「消息推送 > 脚本」里手动生成"
        fi
    fi
    rm -f "$CK"
fi

# ---------- 汇总 ----------
echo ""
echo "=========================================="
echo "  安装完成"
echo "=========================================="
echo "  面板地址: $PROJECT_URL"
echo "  用户名:   $ADMIN_USERNAME"
if [ "$RESTORED" = "1" ]; then
    echo "  数据:     已从备份还原（$RESTORED_FILE），用原面板密码登录"
elif [ -n "$DEFAULT_PASSWORD" ]; then
    echo "  密码:     $DEFAULT_PASSWORD  （第一次登录后请改掉；改密码不影响备份）"
else
    echo "  密码:     还是你原来的面板密码（改过就用新密码）"
fi
[ -n "$BACKUP_REPO_SSH" ] && echo "  备份:     存到分支 $BACKUP_BRANCH"
if [ "$GUARD_OK" = "1" ]; then
    echo "  守护:     http://$GUARD_DOMAIN （面板死了自动拉起，不用 crontab）"
    echo "            外部保活要访问的就是这个守护地址 http://$GUARD_DOMAIN"
    echo "            （注意是 http 不是 https；建议在 Cronhub 等外部监控里加一条每分钟访问它的监控，"
    echo "             防止守护进程被主机休眠回收；浏览器打开它能看到面板运行状态）"
fi
echo ""
if [ -z "$BACKUP_REPO_SSH" ]; then
    echo "  备份状态: 没开启。以后想开，重新运行安装命令选开启自动备份即可："
    echo "    BACKUP_REPO=你的GitHub用户名/你的仓库名 bash install.sh"
fi
if [ -f "${SSH_KEY}.pub" ]; then
    echo "  备份钥匙（打开备份仓库 → Settings → Deploy keys → Add deploy key，粘贴下面整行，勾 Allow write access）："
    echo "  ------------------------------------------------------------------"
    cat "${SSH_KEY}.pub"
    echo "  ------------------------------------------------------------------"
fi
if [ -n "$BACKUP_REPO_SSH" ]; then
    if [ "$KEEP_BACKUP_CFG" = "1" ]; then
        echo "  备份状态: 沿用已有配置（仓库与定时任务不变）"
    elif [ "$TASK_DONE" = "1" ]; then
        echo "  备份状态: 「本机备份」任务已就绪（每天 04:00 自动跑 bash backup.sh）"
    elif [ "$BACKUP_READY" = "1" ]; then
        echo "  备份状态: 已连通。最后在面板里建一个每天自动备份的任务：面板 → 定时任务 → 新建，命令填 bash backup.sh，规则填 0 0 4 * * *（每天凌晨 4 点）"
    else
        echo "  备份状态: 钥匙加好后，在面板里建一个每天自动备份的任务：面板 → 定时任务 → 新建，命令填 bash backup.sh，规则填 0 0 4 * * *（每天凌晨 4 点）"
    fi
fi
if [ "$SITE_DONE" != "1" ]; then
    echo ""
    log_warn "还差最后一步，自己手动建一下站点（SSH 里执行）："
    echo "  devil binexec on"
    echo "  devil port add tcp $BAIHU_PORT"
    echo "  devil www add $DOMAIN proxy localhost $BAIHU_PORT"
    echo "  也可以直接重跑一次安装命令，脚本会再自动试一遍（守护进程保活也会一并装好）。"
fi
echo "=========================================="
