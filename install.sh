#!/bin/bash
# AI Panel 安装脚本
# 用法: curl -sSL https://raw.githubusercontent.com/owen2026a/ai-releases/main/install.sh | sudo bash

set -e

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# 配置
APP_DIR="/www/ai"
DATA_DIR="/www/ai/data"
BACKUP_DIR="/www/ai/backup"
BINARY_PATH="/www/ai/ai"
SERVICE_NAME="ai"
VERSION_URL="https://raw.githubusercontent.com/owen2026a/ai-releases/main/version.json"
DB_FILE="$DATA_DIR/admin.db"
LEGACY_DB_FILE="$APP_DIR/admin.db"

RECOVER_LEGACY_SESSION=false
for arg in "$@"; do
    case "$arg" in
        --recover-legacy-session-key) RECOVER_LEGACY_SESSION=true ;;
        *) echo "未知参数: $arg"; exit 1 ;;
    esac
done

# 安装事务辅助函数（所有失败均返回非零，回滚成功也不代表升级成功）。
panel_version() {
    timeout -k 1 5 "$1" --version 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | head -1
}

wait_panel_health() {
    local expected_version=$1 expected_hash=$2 body version scheme deadline
    [ "$(sha256sum "$BINARY_PATH" | awk '{print $1}')" = "$expected_hash" ] || return 1
    deadline=$((SECONDS + 30))
    while [ "$SECONDS" -lt "$deadline" ]; do
        if systemctl is-active --quiet "$SERVICE_NAME"; then
            for scheme in https http; do
                body=$(curl --noproxy '*' -fksS --connect-timeout 1 --max-time 2 \
                    "${scheme}://127.0.0.1:${CURRENT_PORT}/healthz" 2>/dev/null) || continue
                version=$(printf '%s' "$body" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([0-9.]*\)".*/\1/p')
                if printf '%s' "$body" | grep -q '"status"[[:space:]]*:[[:space:]]*"ok"' && \
                    [ -n "$version" ] && { [ "$expected_version" = unknown ] || [ "$version" = "$expected_version" ]; }; then
                    RUNNING_VERSION=$version
                    return 0
                fi
            done
        fi
        sleep 1
    done
    return 1
}

rollback_install() {
    echo -e "${RED}升级失败，正在恢复旧程序: $LAST_BACKUP${NC}"
    # 停服失败时不可覆盖仍在运行的程序。保留备份供后续恢复。
    if ! systemctl stop "$SERVICE_NAME"; then
        echo "回滚受阻：无法停止服务，备份保留在 $LAST_BACKUP"
        return 1
    fi
    if ! cp "$LAST_BACKUP" "$STAGE_DIR/rollback" || ! chmod 755 "$STAGE_DIR/rollback" || \
        ! mv -f "$STAGE_DIR/rollback" "$BINARY_PATH"; then
        echo "回滚受阻：无法恢复旧程序，备份保留在 $LAST_BACKUP"
        return 1
    fi
    systemctl reset-failed "$SERVICE_NAME" 2>/dev/null || true
    if systemctl start "$SERVICE_NAME" && wait_panel_health "$OLD_VERSION" "$OLD_HASH"; then
        echo -e "${GREEN}回滚成功，实际运行版本: ${RUNNING_VERSION}；本次升级失败${NC}"
    else
        echo -e "${RED}旧程序已恢复，但健康检查未通过；本次升级失败${NC}"
        return 1
    fi
}

finish_install() {
    local code=$?
    trap - EXIT
    if [ "${INSTALL_PENDING:-false}" = true ]; then
        if [ "$IS_UPGRADE" = true ] && [ -n "${LAST_BACKUP:-}" ] && [ -f "$LAST_BACKUP" ]; then
            rollback_install || true
        else
            echo -e "${RED}安装失败，请检查 journalctl -u ai -n 50${NC}"
        fi
        code=1
    elif [ "$code" -ne 0 ] && [ "${SERVICE_STOPPED:-false}" = true ] && [ "$SERVICE_WAS_ACTIVE" = true ]; then
        systemctl start "$SERVICE_NAME" || true
    fi
    [ -z "${STAGE_DIR:-}" ] || rm -rf -- "$STAGE_DIR"
    exit "$code"
}

read_entrance() {
    local capability version
    capability=$(timeout -k 1 5 "$BINARY_PATH" --version --security-entrance-capability 2>/dev/null || true)
    version=$(panel_version "$BINARY_PATH" || true)
    # 280–282 已支持入口命令，但没有能力标记；更早版本会把未知命令当作启动服务。
    if [[ "$capability" = *" panel-security-entrance-v1" ]] || \
        [[ "$version" =~ ^1\.4\.(280|281|282)$ ]]; then
        timeout -k 1 5 "$BINARY_PATH" entrance path 2>/dev/null || true
    fi
}
# 安装事务辅助函数结束

# 检测是否为升级（兼容 /www/ai/data/admin.db 与历史路径 /www/ai/admin.db）
IS_UPGRADE=false
if [ -f "$DB_FILE" ] || [ -f "$LEGACY_DB_FILE" ]; then
    IS_UPGRADE=true
fi

if [ "$IS_UPGRADE" = true ]; then
    echo -e "${GREEN}========================================${NC}"
    echo -e "${GREEN}       AI Panel 升级脚本${NC}"
    echo -e "${GREEN}========================================${NC}"
else
    echo -e "${GREEN}========================================${NC}"
    echo -e "${GREEN}       AI Panel 安装脚本${NC}"
    echo -e "${GREEN}========================================${NC}"
fi
echo ""

# 检查是否为 root 用户
if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}错误: 请使用 root 用户运行此脚本${NC}"
    echo "使用方法: sudo bash install.sh"
    exit 1
fi

# 检查系统
if [ ! -f /etc/os-release ]; then
    echo -e "${RED}错误: 不支持的操作系统${NC}"
    exit 1
fi

. /etc/os-release
echo -e "${GREEN}检测到系统: ${ID} ${VERSION_ID}${NC}"

# 检查系统兼容性
case "$ID" in
    ubuntu|debian)
        PKG_MGR="apt-get"
        ;;
    centos|rhel|almalinux|rocky|fedora)
        if command -v dnf &> /dev/null; then
            PKG_MGR="dnf"
        else
            PKG_MGR="yum"
        fi
        ;;
    *)
        if [ -f /etc/debian_version ]; then
            PKG_MGR="apt-get"
        elif [ -f /etc/redhat-release ]; then
            if command -v dnf &> /dev/null; then PKG_MGR="dnf"; else PKG_MGR="yum"; fi
        else
            echo -e "${RED}错误: 不支持的发行版 ${ID}${NC}"
            echo "支持: Ubuntu 20.04+, Debian 10+, CentOS 7+, AlmaLinux/Rocky 8+"
            exit 1
        fi
        ;;
esac

# CentOS 7 EOL 源修复
if [ "$ID" = "centos" ] && [[ "$VERSION_ID" == 7* ]]; then
    echo -e "${YELLOW}检测到 CentOS 7 (EOL)，正在修复软件源...${NC}"
    sed -i 's/mirrorlist=http/#mirrorlist=http/g' /etc/yum.repos.d/CentOS-*.repo 2>/dev/null
    sed -i 's|#baseurl=http://mirror.centos.org|baseurl=http://vault.centos.org|g' /etc/yum.repos.d/CentOS-*.repo 2>/dev/null
    yum clean all 2>/dev/null
    echo -e "${GREEN}CentOS 7 源已修复为 vault.centos.org${NC}"
fi

# 安装基础依赖
echo -e "${YELLOW}检查基础依赖...${NC}"
NEED_PACKAGES=false
for tool in curl wget tar gzip; do
    command -v "$tool" >/dev/null 2>&1 || NEED_PACKAGES=true
done
# 升级时已有依赖不重复调用包管理器，避免与旧面板重启循环中的安装任务争锁。
if [ "$NEED_PACKAGES" = false ]; then
    echo "基础依赖已就绪"
elif [ "$PKG_MGR" = "apt-get" ]; then
    apt-get update -qq 2>/dev/null
    apt-get install -y -qq curl wget tar gzip 2>/dev/null
else
    $PKG_MGR install -y -q curl wget tar gzip 2>/dev/null
fi

if [ "$IS_UPGRADE" = true ]; then
    echo -e "${GREEN}检测到已有安装，将进行升级（保留数据库和配置）${NC}"
fi

# ========== 端口选择（仅全新安装） ==========
check_port_conflict() {
    local port=$1
    if command -v ss &>/dev/null; then
        ss -tlnp 2>/dev/null | grep -q ":${port} " && return 0
    elif command -v netstat &>/dev/null; then
        netstat -tlnp 2>/dev/null | grep -q ":${port} " && return 0
    fi
    return 1
}

gen_random_port() {
    # 范围 20000-60000（共 40001 个端口）
    local port
    local attempts=0
    while [ $attempts -lt 50 ]; do
        port=$(( 20000 + RANDOM * 40001 / 32768 ))
        if [ "$port" -gt 60000 ]; then port=60000; fi
        if [ "$port" -lt 20000 ]; then port=20000; fi
        if ! check_port_conflict "$port"; then
            echo "$port"
            return
        fi
        attempts=$((attempts + 1))
    done
    echo "38899"
}

# ========== 随机密码生成 ==========
# 12 位，字符集：数字 + 大小写字母 + @$& 三种特殊字符
# 排除视觉易混淆字符: 0/O/o, 1/l/I
gen_random_password() {
    local digits='23456789'
    local upper='ABCDEFGHJKLMNPQRSTUVWXYZ'
    local lower='abcdefghjkmnpqrstuvwxyz'
    local special='@$&'
    local all="${digits}${upper}${lower}${special}"
    local password=""
    local i
    password="${password}$(echo "$upper"   | fold -w1 | shuf -n1)"
    password="${password}$(echo "$lower"   | fold -w1 | shuf -n1)"
    password="${password}$(echo "$digits"  | fold -w1 | shuf -n1)"
    password="${password}$(echo "$special" | fold -w1 | shuf -n1)"
    for i in $(seq 1 8); do
        password="${password}${all:$((RANDOM % ${#all})):1}"
    done
    echo "$password" | fold -w1 | shuf | tr -d '\n'
}

if [ "$IS_UPGRADE" = false ]; then
    echo ""
    echo -e "${CYAN}========================================${NC}"
    echo -e "${CYAN}  管理端口设置${NC}"
    echo -e "${CYAN}========================================${NC}"
    echo -e "请输入面板管理端口（建议 ${YELLOW}20000-60000${NC} 之间）"
    echo -e "直接按 ${GREEN}回车${NC} 将在 20000-60000 范围内随机分配一个未被占用的端口"
    echo ""
    read -p "管理端口 [回车随机]: " INPUT_PORT < /dev/tty

    if [ -z "$INPUT_PORT" ]; then
        CURRENT_PORT=$(gen_random_port)
        echo -e "${GREEN}随机分配端口: ${CURRENT_PORT}${NC}"
    else
        if ! [[ "$INPUT_PORT" =~ ^[0-9]+$ ]] || [ "$INPUT_PORT" -lt 1024 ] || [ "$INPUT_PORT" -gt 65535 ]; then
            echo -e "${RED}端口无效（需为 1024-65535），改用随机端口${NC}"
            CURRENT_PORT=$(gen_random_port)
            echo -e "${GREEN}随机分配端口: ${CURRENT_PORT}${NC}"
        elif check_port_conflict "$INPUT_PORT"; then
            echo -e "${RED}端口 ${INPUT_PORT} 已被占用！${NC}"
            if command -v ss &>/dev/null; then
                ss -tlnp 2>/dev/null | grep ":${INPUT_PORT} " | head -1
            fi
            CURRENT_PORT=$(gen_random_port)
            echo -e "${YELLOW}自动切换为随机端口: ${CURRENT_PORT}${NC}"
        else
            CURRENT_PORT="$INPUT_PORT"
            echo -e "${GREEN}使用端口: ${CURRENT_PORT}${NC}"
        fi
    fi

    # 生成随机密码与 12 位随机安全入口（仅全新安装默认启用；存量升级保持原状可在后台按需开启）
    ADMIN_PASS=$(gen_random_password)
    SECURITY_ENTRANCE=""
    if [ -r /dev/urandom ]; then
        SECURITY_ENTRANCE=$(LC_ALL=C tr -dc 'a-z0-9' < /dev/urandom | head -c 12 || true)
    fi
    if [ "${#SECURITY_ENTRANCE}" -lt 12 ]; then
        SECURITY_ENTRANCE=$(printf '%s%s' "$(date +%s)" "$$" | sha256sum | cut -c1-12)
    fi
    echo ""
fi

# 创建目录
echo -e "${YELLOW}创建应用目录...${NC}"
mkdir -p "$APP_DIR" "$DATA_DIR" "$BACKUP_DIR"
chmod 700 "$APP_DIR" "$DATA_DIR" "$BACKUP_DIR"
chown root:root "$APP_DIR" "$DATA_DIR" "$BACKUP_DIR"

# 与目标程序位于同一文件系统，避免 /tmp 的 noexec，并保证替换是原子 rename。
# 私有随机目录和安装锁同时避免下载文件冲突及并发停服/覆盖。
umask 077
exec 9>"$APP_DIR/.install.lock"
flock -n 9 || { echo "另一个安装或升级正在运行"; exit 1; }
STAGE_DIR=$(mktemp -d "$APP_DIR/.install-XXXXXX")
INSTALL_PENDING=false
SERVICE_STOPPED=false
trap finish_install EXIT

# 获取版本信息
echo -e "${YELLOW}获取最新版本信息...${NC}"
VERSION_INFO=$(curl -s "$VERSION_URL")
if [ -z "$VERSION_INFO" ]; then
    echo -e "${RED}错误: 无法获取版本信息${NC}"
    exit 1
fi

LATEST_VERSION=$(echo "$VERSION_INFO" | grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | cut -d'"' -f4)
DOWNLOAD_URL=$(echo "$VERSION_INFO" | grep -o '"download_url"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | cut -d'"' -f4)
CHECKSUM=$(echo "$VERSION_INFO" | grep -o '"checksum"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | cut -d'"' -f4)
if ! [[ "$LATEST_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || \
    ! [[ "$CHECKSUM" =~ ^sha256:[a-fA-F0-9]{64}$ ]] || [[ "$DOWNLOAD_URL" != https://* ]]; then
    echo "错误: 版本元数据缺少有效版本、HTTPS 下载地址或 SHA-256"
    exit 1
fi
echo -e "${GREEN}最新版本: ${LATEST_VERSION}${NC}"

# 下载程序：3 次重试 + 5 分钟超时（短暂网络抖动兜底）
echo -e "${YELLOW}下载程序文件...${NC}"
TMP_FILE="$STAGE_DIR/ai"

DOWNLOAD_OK=false
for attempt in 1 2 3; do
    echo -e "${YELLOW}  尝试 ${attempt}/3 ...${NC}"
    if curl -fL --max-time 300 --retry 0 --progress-bar -o "$TMP_FILE" "$DOWNLOAD_URL"; then
        DOWNLOAD_OK=true
        break
    fi
    echo -e "${YELLOW}  第 ${attempt} 次下载失败，等待 3 秒后重试...${NC}"
    sleep 3
done

if [ "$DOWNLOAD_OK" != "true" ] || [ ! -s "$TMP_FILE" ]; then
    echo -e "${RED}错误: 下载失败（已重试 3 次）${NC}"
    echo "下载 URL: $DOWNLOAD_URL"
    echo "请检查网络或手动下载该文件后放到 $TMP_FILE 再重跑本脚本。"
    rm -f "$TMP_FILE"
    exit 1
fi

# 基本可执行性检测：避免下到 HTML 404 页面也当成二进制
if ! file "$TMP_FILE" 2>/dev/null | grep -qE 'ELF|executable'; then
    if head -c 200 "$TMP_FILE" | grep -qiE '<html|<!doctype|404|not found'; then
        echo -e "${RED}错误: 下载内容像是 HTML 错误页，不是二进制文件${NC}"
        rm -f "$TMP_FILE"
        exit 1
    fi
fi

# 校验文件
if [ -n "$CHECKSUM" ]; then
    echo -e "${YELLOW}校验文件完整性...${NC}"
    EXPECTED_HASH=$(echo "$CHECKSUM" | sed 's/sha256://')
    ACTUAL_HASH=$(sha256sum "$TMP_FILE" | awk '{print $1}')

    if [ "$EXPECTED_HASH" != "$ACTUAL_HASH" ]; then
        echo -e "${RED}错误: 文件校验失败${NC}"
        echo "期望: $EXPECTED_HASH"
        echo "实际: $ACTUAL_HASH"
        rm -f "$TMP_FILE"
        exit 1
    fi
    echo -e "${GREEN}文件校验通过${NC}"
else
    echo -e "${YELLOW}警告: version.json 未提供 checksum，跳过完整性校验${NC}"
fi

# 在停服前验证架构、执行权限及实际版本，失败不会影响旧服务。
chmod 700 "$TMP_FILE"
if [ "$(panel_version "$TMP_FILE" || true)" != "$LATEST_VERSION" ]; then
    echo "错误: 新程序不可执行或版本不匹配，旧服务未变更"
    exit 1
fi
if [ "$RECOVER_LEGACY_SESSION" = true ]; then
    if [ ! -f "$LEGACY_DB_FILE" ] || [ -e "$DB_FILE" ] || [ -L "$DB_FILE" ]; then
        echo "错误: 恢复只适用于存在历史根目录库且目标库尚未建立的失败升级；旧服务未变更"
        exit 1
    fi
    RECOVERY_CAPABILITY=$(timeout -k 1 5 "$TMP_FILE" --version --legacy-session-recovery-capability 2>/dev/null || true)
    if [[ "$RECOVERY_CAPABILITY" != *" panel-legacy-session-recovery-v1" ]]; then
        echo "错误: 发布包不支持安全会话密钥恢复，旧服务未变更"
        exit 1
    fi
fi

# 停止现有服务 + 按端口杀残留进程兜底（v1.4.08 经验：cmdline 不匹配会失败）
CURRENT_PORT_DETECT=$(grep -oP 'Environment=PORT=\K[0-9]+' /etc/systemd/system/ai.service 2>/dev/null || echo "38899")
SERVICE_WAS_ACTIVE=false
if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    SERVICE_WAS_ACTIVE=true
fi
# failed/auto-restart/activating 状态也必须停止，尤其是 281 密钥冲突后的重启循环。
if systemctl cat "$SERVICE_NAME" >/dev/null 2>&1; then
    echo -e "${YELLOW}停止现有服务...${NC}"
    systemctl stop "$SERVICE_NAME"
    SERVICE_STOPPED=true
fi

# 备份旧版本
LAST_BACKUP=""
if [ -f "$BINARY_PATH" ]; then
    echo -e "${YELLOW}备份旧版本...${NC}"
    OLD_VERSION=$(panel_version "$BINARY_PATH" || true)
    OLD_VERSION=${OLD_VERSION:-unknown}
    OLD_HASH=$(sha256sum "$BINARY_PATH" | awk '{print $1}')
    LAST_BACKUP="$BACKUP_DIR/ai_${OLD_VERSION}_$(date +%Y%m%d%H%M%S)"
    cp "$BINARY_PATH" "$LAST_BACKUP"
    # 清理旧备份，保留最近 5 个
    ls -1t "$BACKUP_DIR"/ai_* 2>/dev/null | tail -n +6 | xargs -r rm -f
fi

# 等端口释放；仍占用则按端口杀残留进程
if command -v ss >/dev/null 2>&1; then
    for i in 1 2 3 4 5; do
        if ! ss -tln 2>/dev/null | grep -q ":${CURRENT_PORT_DETECT} "; then
            break
        fi
        sleep 1
    done
    if ss -tln 2>/dev/null | grep -q ":${CURRENT_PORT_DETECT} "; then
        echo -e "${YELLOW}  端口 ${CURRENT_PORT_DETECT} 仍被占用，按端口杀残留进程...${NC}"
        if command -v fuser >/dev/null 2>&1; then
            fuser -k "${CURRENT_PORT_DETECT}/tcp" 2>/dev/null || true
        elif command -v lsof >/dev/null 2>&1; then
            lsof -ti "tcp:${CURRENT_PORT_DETECT}" 2>/dev/null | xargs -r kill -9 2>/dev/null || true
        fi
        sleep 1
    fi
fi

# 历史数据库必须在新进程创建空库前迁移；使用新二进制内置 SQLite，无需 sqlite3 命令。
# 先核验能力，旧二进制收到未知子命令可能直接启动服务，绝不能盲目调用。
if [ -f "$LEGACY_DB_FILE" ] && [ ! -e "$DB_FILE" ]; then
    chmod 700 "$TMP_FILE"
    MIGRATION_CAPABILITY=$(timeout -k 1 5 "$TMP_FILE" --version --legacy-db-migration-capability 2>/dev/null || true)
    MIGRATION_ARGS=()
    if [ "$RECOVER_LEGACY_SESSION" = true ]; then
        MIGRATION_ARGS+=(--recover-session-key)
    fi
    if [[ "$MIGRATION_CAPABILITY" != *" panel-legacy-db-v1" ]] || \
        ! AIP_APP_ROOT="$APP_DIR" AIP_DATA_DIR="$DATA_DIR" "$TMP_FILE" migrate-legacy-db "${MIGRATION_ARGS[@]}"; then
        echo -e "${RED}错误: 历史数据库迁移未完成，已停止升级并保留原程序和数据库${NC}"
        echo "若为 281 失败后遗留的 session.key 冲突，可使用 bash install.sh --recover-legacy-session-key 进行带备份的受控恢复。"
        if [ "$SERVICE_WAS_ACTIVE" = true ]; then
            systemctl start "$SERVICE_NAME" || true
        fi
        rm -f "$TMP_FILE"
        exit 1
    fi
    echo -e "${GREEN}历史数据库已迁移；独立快照备份位于 ${DATA_DIR}/legacy-admin-*.db.backup（确认面板运行正常后，可按需归档清理旧根目录 ${LEGACY_DB_FILE}）${NC}"
fi

# 安装新版本
echo -e "${YELLOW}安装新版本...${NC}"
INSTALL_PENDING=true
mv "$TMP_FILE" "$BINARY_PATH"
chmod 755 "$BINARY_PATH"
chown root:root "$BINARY_PATH"

# 创建或更新 systemd 服务
SERVICE_FILE="/etc/systemd/system/ai.service"
if [ "$IS_UPGRADE" = true ] && [ -f "$SERVICE_FILE" ]; then
    echo -e "${YELLOW}升级模式：保留现有 systemd 配置...${NC}"
    CURRENT_PORT=$(grep -oP 'Environment=PORT=\K[0-9]+' "$SERVICE_FILE" 2>/dev/null || echo "38899")
    echo -e "${GREEN}当前端口: ${CURRENT_PORT}${NC}"
    # 自愈：旧版本写的是 Restart=on-failure，升级时面板被 SIGTERM 杀掉后 systemd 不会拉起 → 卡死。
    # 强制改成 Restart=always（CentOS7/systemd219 必需），保留其余配置不动。
    if grep -q '^Restart=on-failure' "$SERVICE_FILE"; then
        echo -e "${YELLOW}修复 systemd 重启策略: on-failure → always${NC}"
        sed -i 's/^Restart=on-failure/Restart=always/' "$SERVICE_FILE"
    fi
else
    echo -e "${YELLOW}配置 systemd 服务 (端口: ${CURRENT_PORT})...${NC}"
    cat > "$SERVICE_FILE" << SVCEOF
[Unit]
Description=AI Panel - Server Management Panel
After=network.target

[Service]
Type=simple
User=root
Group=root
WorkingDirectory=/www/ai
ExecStart=/www/ai/ai
Restart=always
RestartSec=3
StandardOutput=journal
StandardError=journal

# 安全设置
NoNewPrivileges=false
ProtectSystem=false
ProtectHome=false

# 环境变量
Environment=PORT=${CURRENT_PORT}
Environment=INIT_ADMIN_PASS=${ADMIN_PASS}
Environment=INIT_SECURITY_ENTRANCE=${SECURITY_ENTRANCE}

[Install]
WantedBy=multi-user.target
SVCEOF
fi

# 重载 systemd
systemctl daemon-reload

# 检测并开启防火墙端口
if command -v ufw &> /dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    if ! ufw status | grep -q "${CURRENT_PORT}/tcp"; then
        echo -e "${YELLOW}检测到 UFW 防火墙，开放端口 ${CURRENT_PORT}...${NC}"
        ufw allow ${CURRENT_PORT}/tcp comment 'AI Panel' >/dev/null
        echo -e "${GREEN}✓ UFW 已放行 ${CURRENT_PORT}/tcp${NC}"
    fi
elif command -v firewall-cmd &> /dev/null && systemctl is-active --quiet firewalld; then
    if ! firewall-cmd --list-ports 2>/dev/null | grep -q "${CURRENT_PORT}/tcp"; then
        echo -e "${YELLOW}检测到 Firewalld，开放端口 ${CURRENT_PORT}...${NC}"
        firewall-cmd --permanent --add-port=${CURRENT_PORT}/tcp >/dev/null
        firewall-cmd --reload >/dev/null
        echo -e "${GREEN}✓ Firewalld 已放行 ${CURRENT_PORT}/tcp${NC}"
    fi
fi

# 启动服务
echo -e "${YELLOW}启动服务...${NC}"
echo -e "${YELLOW}检查服务、HTTP 健康状态及实际版本...${NC}"
if ! systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || \
    ! systemctl start "$SERVICE_NAME" || ! wait_panel_health "$LATEST_VERSION" "$ACTUAL_HASH"; then
    exit 1  # EXIT 事务处理执行回滚，禁止进入成功提示或调用旧版入口命令。
fi
INSTALL_PENDING=false
SERVICE_STOPPED=false

# 首次安装：启动后清理 systemd 中的初始密码环境变量
if [ "$IS_UPGRADE" = false ] && [ -n "$ADMIN_PASS" ]; then
    sed -i '/Environment=INIT_ADMIN_PASS=/d' "$SERVICE_FILE"
    systemctl daemon-reload
fi

# ========== IP 检测：公网优先，失败退到内网 ==========
detect_public_ip() {
    local ip=""
    for url in "https://ifconfig.me" "https://ip.sb" "https://ipinfo.io/ip" "https://api.ipify.org"; do
        ip=$(curl -s --max-time 3 "$url" 2>/dev/null | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$')
        if [ -n "$ip" ]; then
            echo "$ip"
            return
        fi
    done
    echo ""
}

# 内网 IP：取 hostname -I 第一个非 lo / 非 link-local 的 IPv4
detect_lan_ip() {
    local ips ip
    ips=$(hostname -I 2>/dev/null)
    for ip in $ips; do
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] \
           && [[ "$ip" != 127.* ]] \
           && [[ "$ip" != 169.254.* ]]; then
            echo "$ip"
            return
        fi
    done
    # 兜底：用 ip 命令
    ip -4 addr show 2>/dev/null | grep -oE 'inet [0-9.]+' | awk '{print $2}' \
        | grep -vE '^(127\.|169\.254\.)' | head -1
}

SERVER_IP=$(detect_public_ip)
IP_KIND=""
if [ -n "$SERVER_IP" ]; then
    IP_KIND="public"
    ACCESS_URL="https://${SERVER_IP}:${CURRENT_PORT}"
else
    SERVER_IP=$(detect_lan_ip)
    if [ -n "$SERVER_IP" ]; then
        IP_KIND="lan"
        ACCESS_URL="https://${SERVER_IP}:${CURRENT_PORT}"
    else
        ACCESS_URL="https://<服务器IP>:${CURRENT_PORT}"
    fi
fi

# 检查服务状态
if systemctl is-active --quiet "$SERVICE_NAME"; then
    ACTIVE_ENTRANCE=$(read_entrance)
    if [ -z "$ACTIVE_ENTRANCE" ] && [ "$IS_UPGRADE" = false ]; then
        ACTIVE_ENTRANCE="${SECURITY_ENTRANCE:-}"
    fi
    FULL_ACCESS_URL="$ACCESS_URL"
    if [ -n "$ACTIVE_ENTRANCE" ]; then
        FULL_ACCESS_URL="${ACCESS_URL}/${ACTIVE_ENTRANCE}"
    fi

    if [ "$IS_UPGRADE" = true ]; then
        echo ""
        echo -e "${GREEN}╔══════════════════════════════════════════════════════════╗${NC}"
        echo -e "${GREEN}║                   ✅  升级完成！                          ║${NC}"
        echo -e "${GREEN}╚══════════════════════════════════════════════════════════╝${NC}"
        echo ""
        echo -e "  版本     : ${GREEN}${LATEST_VERSION}${NC}"
        echo -e "  管理端口 : ${GREEN}${CURRENT_PORT}${NC}"
        if [ "$IP_KIND" = "public" ]; then
            echo -e "  登录地址 : ${GREEN}${FULL_ACCESS_URL}${NC}  ${YELLOW}(公网 IP)${NC}"
        elif [ "$IP_KIND" = "lan" ]; then
            echo -e "  登录地址 : ${GREEN}${FULL_ACCESS_URL}${NC}  ${YELLOW}(内网 IP)${NC}"
            echo -e "             ${YELLOW}未检测到公网 IP；如服务器有公网 IP 请改用公网地址访问${NC}"
        else
            echo -e "  登录地址 : ${GREEN}${FULL_ACCESS_URL}${NC}"
            echo -e "             ${YELLOW}未能自动检测 IP，请替换为实际地址${NC}"
        fi
        if [ -n "$ACTIVE_ENTRANCE" ]; then
            echo -e "  安全入口 : ${GREEN}/${ACTIVE_ENTRANCE}${NC}"
        else
            echo -e "  安全入口 : ${YELLOW}未启用（建议登录后在「面板SSL证书」页面开启）${NC}"
        fi
        echo ""
        echo -e "  ${GREEN}数据库和配置已保留，使用原有账号密码登录即可${NC}"
        echo ""
    else
        echo ""
        echo -e "${GREEN}╔══════════════════════════════════════════════════════════╗${NC}"
        echo -e "${GREEN}║                   🎉  安装完成！                          ║${NC}"
        echo -e "${GREEN}╚══════════════════════════════════════════════════════════╝${NC}"
        echo ""
        echo -e "  版本     : ${GREEN}${LATEST_VERSION}${NC}"
        echo -e "  管理端口 : ${GREEN}${CURRENT_PORT}${NC}"
        echo ""
        echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━ 登录信息 ━━━━━━━━━━━━━━━━━━━━━━${NC}"
        echo ""
        if [ "$IP_KIND" = "public" ]; then
            echo -e "  登录地址 : ${CYAN}${FULL_ACCESS_URL}${NC}  ${YELLOW}(公网 IP)${NC}"
        elif [ "$IP_KIND" = "lan" ]; then
            echo -e "  登录地址 : ${CYAN}${FULL_ACCESS_URL}${NC}  ${YELLOW}(内网 IP)${NC}"
            echo -e "             ${YELLOW}未检测到公网 IP；如服务器有公网/弹性 IP 请改用公网地址${NC}"
        else
            echo -e "  登录地址 : ${CYAN}${FULL_ACCESS_URL}${NC}"
            echo -e "             ${YELLOW}（未能自动检测 IP，请替换为实际地址）${NC}"
        fi
        if [ -n "$ACTIVE_ENTRANCE" ]; then
            echo -e "  安全入口 : ${CYAN}/${ACTIVE_ENTRANCE}${NC}  ${YELLOW}(未携带安全入口访问将返回 404)${NC}"
        fi
        echo -e "  用户名   : ${CYAN}admin${NC}"
        echo -e "  密码     : ${CYAN}${ADMIN_PASS}${NC}"
        echo ""
        echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        echo ""
        echo -e "  ${RED}⚠  请务必复制保存以上登录地址与密码，关闭终端后不再显示${NC}"
        echo ""
        echo -e "  ${CYAN}已自动启用 HTTPS（自签证书）与随机安全入口${NC}"
        echo -e "  浏览器首次访问会显示「不安全」，点击 ${GREEN}「高级」→「继续访问」${NC} 即可进入登录页"
        echo -e "  登录后可在 ${GREEN}「面板SSL证书」${NC} 页面申请正式证书、修改端口或随时修改安全入口"
        echo ""
    fi
    echo "常用命令："
    echo "  systemctl status ai       # 查看状态"
    echo "  systemctl restart ai      # 重启服务"
    echo "  systemctl stop ai         # 停止服务"
    echo "  journalctl -u ai -f       # 查看日志"
    echo "  /www/ai/ai port           # 查看管理端口"
    echo "  /www/ai/ai reset          # 重置管理员密码"
    echo "  /www/ai/ai entrance       # 查看面板安全入口"
    echo "  /www/ai/ai entrance off   # 忘记入口时应急关闭安全入口"
    echo ""
else
    echo -e "${RED}错误: 服务启动失败${NC}"
    echo "请检查日志: journalctl -u ai -n 50"
    exit 1
fi
