#!/usr/bin/env bash
# App host deployment coordinator. Run locally: bash shell/app-deploy.sh <action> [options].
# Private config is transferred through a mode-700 temporary directory; file bodies
# are never displayed and are removed on exit. No application logs are copied.

set -Eeuo pipefail

SHELL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MYCONF_HOME="$(cd "${SHELL_DIR}/.." && pwd)"
APP_ACTION="${1:-help}"
APP_TARGET_ARG=""
APP_PORT_ARG=""
# The local dispatcher needs fleet helpers. On the target host this script may
# coexist with an older fleet.sh that still executes fleet_main when sourced.
if [ "$APP_ACTION" != remote ]; then
    # shellcheck source=fleet.sh
    source "${SHELL_DIR}/fleet.sh"
    shift || true
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --target|-t)
                [ "$#" -ge 2 ] || die "缺少 --target 的 IP"
                APP_TARGET_ARG="$2"
                shift 2
                ;;
            --port|-p)
                [ "$#" -ge 2 ] || die "缺少 --port 的 SSH 端口"
                APP_PORT_ARG="$2"
                shift 2
                ;;
            --help|-h)
                APP_ACTION=help
                shift
                ;;
            *) die "未知参数: $1" ;;
        esac
    done
fi

OLD_HOST="${APP_OLD_HOST:-64.32.22.150}"
STATIC_HOST="${APP_STATIC_HOST:-8.217.122.83}"
NEW_HOST="${APP_TARGET_ARG:-${APP_NEW_HOST:-}}"
OLD_PORT="${APP_OLD_PORT:-22}"
STATIC_PORT="${APP_STATIC_PORT:-22}"
NEW_PORT="${APP_PORT_ARG:-${APP_NEW_PORT:-22}}"
REMOTE_SCRIPT="/root/work/myconf/shell/app-deploy.sh"

app_usage() {
    cat <<'EOF'
Usage: bash shell/app-deploy.sh <action> [--target <IPv4>] [--port <SSH-port>]

  bootstrap  Install runtimes and create the web directory layout
  code       Clone repos and build app code (after bootstrap and config sync)
  configs    Copy private config and persistent non-log data from the old host
  certs      Copy the api.* cert bundles from the 83 host (83 is the only renewer)
  static     Copy static site data from the 83 host (no logs)
  services   Install app-specific nginx config and systemd units, then start
  ai         Install Hermes + AionUi and GitHub daily job (after code)
  status     Show service states and listening ports (no config contents)
  all        Preflight, then bootstrap, configs, code, static, services, AI, status

--target/-t and --port/-p select the new server; APP_NEW_HOST and APP_NEW_PORT
are accepted as environment-variable equivalents. The target must allow root SSH.
No DNS changes are made. Source services remain running. Logs are not copied.
EOF
}

app_load_hosts() {
    fleet_load_env
    [ -n "$NEW_HOST" ] || die "请指定 --target <IPv4> 或设置 APP_NEW_HOST"
    valid_ipv4 "$NEW_HOST" || die "新服务器必须使用 IPv4 地址: ${NEW_HOST}"
    [[ "$NEW_PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$NEW_PORT >= 1 && 10#$NEW_PORT <= 65535 )) \
        || die "SSH 端口无效: ${NEW_PORT}"
    if ! fleet_all_hosts | awk -v target="$NEW_HOST" '$1 == target { found=1 } END { exit !found }'; then
        FLEET_HOSTS="${FLEET_HOSTS}"$'\n'"${NEW_HOST}:${NEW_PORT}:app"
    fi
    fleet_select "$OLD_HOST" >/dev/null
    fleet_select "$STATIC_HOST" >/dev/null
    fleet_select "$NEW_HOST" >/dev/null
}

app_copy_script() {
    fleet_put "$NEW_HOST" "$NEW_PORT" "${SHELL_DIR}/app-deploy.sh" "$REMOTE_SCRIPT"
    fleet_ssh "$NEW_HOST" "$NEW_PORT" "chmod 700 '$REMOTE_SCRIPT'"
}

app_remote() {
    app_copy_script
    fleet_ssh "$NEW_HOST" "$NEW_PORT" "bash '$REMOTE_SCRIPT' remote '$1'"
}

# Check every SSH path before the first mutation so `all` does not partially
# provision a target when one of the source hosts or the target is unreachable.
app_preflight() {
    log "检查源应用机 SSH: ${OLD_HOST}:${OLD_PORT}"
    fleet_ssh "$OLD_HOST" "$OLD_PORT" true || die "源应用机 SSH 不可达"
    log "检查静态文件机 SSH: ${STATIC_HOST}:${STATIC_PORT}"
    fleet_ssh "$STATIC_HOST" "$STATIC_PORT" true || die "静态文件机 SSH 不可达"
    log "检查新服务器 root SSH: ${NEW_HOST}:${NEW_PORT}"
    fleet_ssh "$NEW_HOST" "$NEW_PORT" 'test "$(id -u)" -eq 0' || die "新服务器 SSH 不可达或当前 SSH 用户不是 root"
    log "预检通过；开始部署新服务器"
}

# 源机是生产应用机（内存低、iowait 高），SSH 偶发连接超时——三次运行各有一步
# 因同一现象中断。对源机的每条远程操作做有限重试，避免一次瞬时拒连打断整轮迁移。
app_retry() {
    local tries="${APP_RETRY:-3}" n=0
    until "$@"; do
        n=$((n + 1))
        [ "$n" -ge "$tries" ] && return 1
        warn "源机操作失败（第 ${n} 次），3 秒后重试: ${1}"
        sleep 3
    done
}

app_sync_configs() {
    local tmp src dst mode base remote_tmp
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/appcfg.XXXXXX")"
    chmod 700 "$tmp"
    trap 'rm -rf "$tmp"' EXIT

    # Source path, destination path and mode. bootstrap-prod.yml is intentionally
    # handled only by this script: never cat, grep or log its contents.
    local -a rows=(
        $'/home/web/webroot/companion-agent/server/.env\t/home/web/webroot/companion-agent/server/.env\t600'
        $'/home/web/etc/livekit/config.yaml\t/home/web/etc/livekit/config.yaml\t600'
        $'/home/web/webroot/new-api/.env\t/home/web/webroot/new-api/.env\t600'
        $'/home/web/webroot/job-come/backend/server/.env\t/home/web/webroot/job-come/backend/server/.env\t600'
        $'/home/web/webroot/job-come/frontend/web/.env.production\t/home/web/webroot/job-come/frontend/web/.env.production\t600'
        $'/home/web/webroot/job-come/.data/deploy.env\t/home/web/webroot/job-come/.data/deploy.env\t600'
        $'/home/web/webroot/testserverV/secrets.properties\t/home/web/webroot/testserverV/secrets.properties\t600'
        $'/home/web/webroot/testserverV/vvv-link/src/main/resources/bootstrap-prod.yml\t/home/web/webroot/testserverV/bootstrap-prod.yml\t600'
        $'/home/web/webroot/wordpress/wp-config.php\t/home/web/webroot/wordpress/wp-config.php\t640'
        $'/etc/letsencrypt/live/jc.sspacee.com/fullchain.pem\t/etc/letsencrypt/live/jc.sspacee.com/fullchain.pem\t644'
        $'/etc/letsencrypt/live/jc.sspacee.com/privkey.pem\t/etc/letsencrypt/live/jc.sspacee.com/privkey.pem\t600'
        $'/etc/letsencrypt/live/gpt.sspacee.com/fullchain.pem\t/etc/letsencrypt/live/gpt.sspacee.com/fullchain.pem\t644'
        $'/etc/letsencrypt/live/gpt.sspacee.com/privkey.pem\t/etc/letsencrypt/live/gpt.sspacee.com/privkey.pem\t600'
        $'/etc/letsencrypt/live/sspacee.com/fullchain.pem\t/etc/letsencrypt/live/sspacee.com/fullchain.pem\t644'
        $'/etc/letsencrypt/live/sspacee.com/privkey.pem\t/etc/letsencrypt/live/sspacee.com/privkey.pem\t600'
        $'/root/local/sslkey/ok123find.top.le.crt\t/etc/letsencrypt/live/ok123find.top/fullchain.pem\t644'
        $'/root/local/sslkey/ok123find.top.le.key\t/etc/letsencrypt/live/ok123find.top/privkey.pem\t600'
    )
    for row in "${rows[@]}"; do
        IFS=$'\t' read -r src dst mode <<<"$row"
        base="${src##*/}"
        remote_tmp="/tmp/appcfg-${RANDOM}-${base}"
        app_retry fleet_get "$OLD_HOST" "$OLD_PORT" "$src" "${tmp}/${RANDOM}-${base}" || die "读取源配置失败: $src"
        local_path="$(find "$tmp" -maxdepth 1 -type f -name "*-${base}" -print -quit)"
        [ -n "$local_path" ] || die "临时配置文件丢失: $base"
        fleet_put "$NEW_HOST" "$NEW_PORT" "$local_path" "$remote_tmp" || die "传送配置失败: $base"
        fleet_ssh "$NEW_HOST" "$NEW_PORT" "install -D -o root -g root -m '$mode' '$remote_tmp' '$dst' && rm -f '$remote_tmp'" \
            || die "安装配置失败: $dst"
        rm -f "$local_path"
        printf '配置已部署: %s\n' "$dst"
    done

    # WordPress's custom themes, plugins and uploads are persistent site content,
    # not logs. Stream a filtered archive through a protected temporary file.
    app_retry fleet_ssh "$OLD_HOST" "$OLD_PORT" \
        "tar -czf /tmp/app-migrate-wp-content.tgz --exclude='*/cache' --exclude='*/upgrade' --exclude='*.log' -C /home/web/webroot/wordpress wp-content"
    app_retry fleet_get "$OLD_HOST" "$OLD_PORT" /tmp/app-migrate-wp-content.tgz "${tmp}/wp-content.tgz"
    app_retry fleet_ssh "$OLD_HOST" "$OLD_PORT" "rm -f /tmp/app-migrate-wp-content.tgz"
    fleet_put "$NEW_HOST" "$NEW_PORT" "${tmp}/wp-content.tgz" /tmp/app-migrate-wp-content.tgz
    fleet_ssh "$NEW_HOST" "$NEW_PORT" \
        "mkdir -p /home/web/webroot/wordpress && tar -xzf /tmp/app-migrate-wp-content.tgz -C /home/web/webroot/wordpress && chown -R web:web /home/web/webroot/wordpress/wp-content && rm -f /tmp/app-migrate-wp-content.tgz"

    # New API may be writing SQLite WAL files. Use SQLite's online backup API
    # and transfer only the consistent snapshot; never copy the live DB directly.
    app_retry fleet_ssh "$OLD_HOST" "$OLD_PORT" \
        "python3 -c 'import sqlite3; src=sqlite3.connect(\"file:/home/web/webroot/new-api/one-api.db?mode=ro\", uri=True); dst=sqlite3.connect(\"/tmp/app-migrate-one-api.db\"); src.backup(dst); dst.close(); src.close()' && chmod 600 /tmp/app-migrate-one-api.db" \
        || die "源机无法创建 New API SQLite 一致性备份；停止配置迁移，避免复制不一致数据库"
    app_retry fleet_get "$OLD_HOST" "$OLD_PORT" /tmp/app-migrate-one-api.db "${tmp}/one-api.db"
    app_retry fleet_ssh "$OLD_HOST" "$OLD_PORT" "rm -f /tmp/app-migrate-one-api.db"
    fleet_put "$NEW_HOST" "$NEW_PORT" "${tmp}/one-api.db" /tmp/app-migrate-one-api.db
    fleet_ssh "$NEW_HOST" "$NEW_PORT" \
        "install -o web -g web -m 640 /tmp/app-migrate-one-api.db /home/web/webroot/new-api/one-api.db && rm -f /tmp/app-migrate-one-api.db"

    # Move credentials into the new LiveKit advertised IP and domain endpoint
    # without displaying the config file or secret values.
    fleet_ssh "$NEW_HOST" "$NEW_PORT" \
        "sed -i 's/104\\.160\\.191\\.87/${NEW_HOST}/g' /home/web/etc/livekit/config.yaml; chown web:web /home/web/etc/livekit/config.yaml"
    fleet_ssh "$NEW_HOST" "$NEW_PORT" \
        "chown -R web:web /home/web/webroot/companion-agent /home/web/webroot/job-come /home/web/webroot/new-api"
    trap - EXIT
    rm -rf "$tmp"
}

# The 83 host owns the API's static file tree and the game H5 bundle. Copy only
# these persistent assets; nginx logs and all server logs remain on their source.
app_sync_static() {
    local tmp archive
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/appstatic.XXXXXX")"
    chmod 700 "$tmp"
    archive="/tmp/app-migrate-static-${RANDOM}.tgz"
    app_retry fleet_ssh "$STATIC_HOST" "$STATIC_PORT" \
        "tar -czf '$archive' --exclude='*.log' --exclude='*/logs/*' -C / home/file/html home/web/webroot/files home/web/webroot/plane-duel" \
        || die "无法在静态源机创建资源归档"
    app_retry fleet_get "$STATIC_HOST" "$STATIC_PORT" "$archive" "${tmp}/static.tgz" \
        || die "读取静态资源归档失败"
    app_retry fleet_ssh "$STATIC_HOST" "$STATIC_PORT" "rm -f '$archive'"
    fleet_put "$NEW_HOST" "$NEW_PORT" "${tmp}/static.tgz" /tmp/app-migrate-static.tgz
    fleet_ssh "$NEW_HOST" "$NEW_PORT" \
        "tar -xzf /tmp/app-migrate-static.tgz -C / && chown -R web:web /home/web/webroot/files /home/web/webroot/plane-duel && rm -f /tmp/app-migrate-static.tgz"
    rm -rf "$tmp"
    echo 'Static assets copied; logs were excluded.'
}

# api.* 两个入口的证书只在 83 上签发（单一续期者，见 conf/nginx/app-83/README.md）。
# 新机不自己签，只消费 83 现成的 bundle：api.ok124find.top 属 api.ok123find.top 那组
# （SAN 四个名字），api.sspacee.com 是 83 在 2026-11-27 单独签的一组。
app_sync_certs() {
    local tmp src dst mode base remote_tmp
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/appcert.XXXXXX")"
    chmod 700 "$tmp"
    trap 'rm -rf "$tmp"' EXIT
    local -a rows=(
        $'/etc/letsencrypt/live/api.ok123find.top/fullchain.pem\t/etc/letsencrypt/live/api.ok123find.top/fullchain.pem\t644'
        $'/etc/letsencrypt/live/api.ok123find.top/privkey.pem\t/etc/letsencrypt/live/api.ok123find.top/privkey.pem\t600'
        $'/etc/letsencrypt/live/api.ok123find.top/chain.pem\t/etc/letsencrypt/live/api.ok123find.top/chain.pem\t644'
        $'/etc/letsencrypt/live/api.ok123find.top/cert.pem\t/etc/letsencrypt/live/api.ok123find.top/cert.pem\t644'
        $'/etc/letsencrypt/live/api.sspacee.com/fullchain.pem\t/etc/letsencrypt/live/api.sspacee.com/fullchain.pem\t644'
        $'/etc/letsencrypt/live/api.sspacee.com/privkey.pem\t/etc/letsencrypt/live/api.sspacee.com/privkey.pem\t600'
        $'/etc/letsencrypt/live/api.sspacee.com/chain.pem\t/etc/letsencrypt/live/api.sspacee.com/chain.pem\t644'
        $'/etc/letsencrypt/live/api.sspacee.com/cert.pem\t/etc/letsencrypt/live/api.sspacee.com/cert.pem\t644'
    )
    for row in "${rows[@]}"; do
        IFS=$'\t' read -r src dst mode <<<"$row"
        base="${src##*/}"
        remote_tmp="/tmp/appcert-${RANDOM}-${base}"
        app_retry fleet_get "$STATIC_HOST" "$STATIC_PORT" "$src" "${tmp}/${RANDOM}-${base}" \
            || die "读取证书失败: ${src}（83 上还没有这一组？）"
        local_path="$(find "$tmp" -maxdepth 1 -type f -name "*-${base}" -print -quit)"
        [ -n "$local_path" ] || die "临时证书文件丢失: $base"
        fleet_put "$NEW_HOST" "$NEW_PORT" "$local_path" "$remote_tmp" \
            || app_retry fleet_put "$NEW_HOST" "$NEW_PORT" "$local_path" "$remote_tmp" \
            || die "传送证书失败: $base"
        app_retry fleet_ssh "$NEW_HOST" "$NEW_PORT" "install -D -o root -g root -m '$mode' '$remote_tmp' '$dst' && rm -f '$remote_tmp'" \
            || die "安装证书失败: $dst"
        rm -f "$local_path"
        printf '证书已部署: %s\n' "$dst"
    done
    # 证书内容不打印，只报有效期，便于确认拷的是哪一期。
    fleet_ssh "$NEW_HOST" "$NEW_PORT" \
        "for g in api.ok123find.top api.sspacee.com; do printf '%s ' \"\$g\"; openssl x509 -in /etc/letsencrypt/live/\$g/fullchain.pem -noout -enddate; done"
    trap - EXIT
    rm -rf "$tmp"
}

# The following actions run only on the new host. The local dispatcher sends this
# same script with the 'remote' selector, keeping deployment logic versioned.
remote_bootstrap() {
    [ "$(id -u)" -eq 0 ] || { echo 'run as root' >&2; return 1; }
    . /etc/os-release
    [ "${ID:-}" = ubuntu ] && [ "${VERSION_CODENAME:-}" = noble ] || { echo 'expected Ubuntu noble' >&2; return 1; }
    id web >/dev/null 2>&1 || useradd -m -s /usr/sbin/nologin web
    # node 22：new-api 的 web 构建用 bun（装在 /home/web/local），但 bun 自身、
    # LiveKit 与 Hermes 安装脚本都要 node。上一台是人工用 NodeSource 装的，脚本里
    # 没有这一步，换机就会在 bootstrap 末尾 node --version 处断掉（127）。
    if ! command -v node >/dev/null 2>&1; then
        key="$(mktemp /tmp/nodesource-key.XXXXXX)"
        curl -fsSL --retry 3 https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key -o "$key"
        gpg --batch --yes --dearmor -o /usr/share/keyrings/nodesource.gpg "$key"
        rm -f "$key"
        printf 'deb [signed-by=/usr/share/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main\n' \
            >/etc/apt/sources.list.d/nodesource.list
        apt-get -o DPkg::Lock::Timeout=300 update
        DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y nodejs
    fi
    install -d -o web -g web -m 755 /home/web/work /home/web/soft /home/web/local /home/web/webroot \
        /home/web/etc /home/web/var /home/web/var/run
    apt-get -o DPkg::Lock::Timeout=300 update
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y \
        git rsync curl ca-certificates unzip build-essential pkg-config lsof locales fonts-noto-cjk libgbm1 libxkbcommon0 python3.12-venv python3-pip \
        openjdk-21-jdk-headless maven php8.3-cli php8.3-fpm php8.3-mysql php8.3-mbstring php8.3-xml \
        php8.3-curl php8.3-gd php8.3-zip php8.3-intl php8.3-bcmath php8.3-opcache sqlite3
    php_pool=/etc/php/8.3/fpm/pool.d/web.conf
    install -d -o web -g web /var/log/php-fpm /run/php
    if [ -f /etc/php/8.3/fpm/pool.d/www.conf ]; then
        mv -n /etc/php/8.3/fpm/pool.d/www.conf /etc/php/8.3/fpm/pool.d/www.conf.disabled
    fi
    cat >"$php_pool" <<'POOL'
[web]
user = web
group = web
listen = /home/web/var/run/php.sock
listen.owner = web
listen.group = web
listen.mode = 0660
pm = dynamic
pm.max_children = 12
pm.start_servers = 2
pm.min_spare_servers = 2
pm.max_spare_servers = 4
pm.max_requests = 500
request_terminate_timeout = 120s
catch_workers_output = yes
php_admin_value[error_log] = /var/log/php-fpm/web-error.log
php_admin_flag[log_errors] = on
POOL
    systemctl enable --now php8.3-fpm
    php-fpm8.3 -t
    if [ ! -x /home/web/.local/bin/uv ]; then
        runuser -u web -- python3 -m pip install --user --break-system-packages uv
    fi
    java -version 2>&1 | head -n 1
    php -v | head -n 1
    python3 --version
    node --version
}

remote_code() {
    [ "$(id -u)" -eq 0 ] || { echo 'run as root' >&2; return 1; }
    install -d -o web -g web /home/web/work /home/web/webroot
    # SSH 中断会把 clone 停在半程：.git 存在但没有 HEAD，工作区文件是 0 字节，
    # 后续构建只会报出莫名其妙的解析错误（uv.lock 缺 version、go.mod 缺 module）。
    # 因此 .git 存在但 rev-parse HEAD 失败时删掉重clone，而不是跳过。
    ensure_repo() { # <url> <dir> [branch] [clone-args...]
        local url="$1" dir="$2" branch="${3:-}"; shift 3
        if [ -d "${dir}/.git" ] && runuser -u web -- git -C "$dir" rev-parse HEAD >/dev/null 2>&1 \
            && { [ -z "$branch" ] || [ "$(runuser -u web -- git -C "$dir" branch --show-current)" = "$branch" ]; }; then
            return 0
        fi
        runuser -u web -- rm -rf "$dir"
        if [ -n "$branch" ]; then
            runuser -u web -- git clone --depth 1 --single-branch --branch "$branch" "$url" "$dir"
        else
            runuser -u web -- git clone --depth 1 "$@" "$url" "$dir"
        fi
    }
    ensure_repo https://github.com/themass/agent-docs /home/web/work/agent-docs "" --sparse
    runuser -u web -- git -C /home/web/work/agent-docs sparse-checkout set myproject/companion-agent myproject/job-come libs/agentkit hermes/content-studio-agent/bundle/profile
    ensure_repo https://github.com/themass/new-api.git /home/web/work/new-api ""
    # The production Java service runs this branch; the repo default branch is a different app.
    ensure_repo https://github.com/themass/testserverV.git /home/web/work/testserverV testjava_springboot
    for unit in companion-agent job-come new-api testserverV wordpress; do install -d -o web -g web "/home/web/webroot/$unit"; done
    rsync -a --delete --exclude='.git/' --exclude='.env' --exclude='.env.*' --exclude='*.log' \
        --exclude='logs/' --exclude='.data/' --exclude='.venv/' --exclude='venv/' --exclude='node_modules/' \
        --exclude='__pycache__/' /home/web/work/agent-docs/myproject/companion-agent/ /home/web/webroot/companion-agent/
    rsync -a --delete --exclude='.git/' --exclude='.env' --exclude='.env.*' --exclude='*.log' \
        --exclude='logs/' --exclude='.data/' --exclude='.venv/' --exclude='venv/' --exclude='node_modules/' \
        --exclude='__pycache__/' /home/web/work/agent-docs/myproject/job-come/ /home/web/webroot/job-come/
    rsync -a --delete --exclude='.git/' --exclude='.env' --exclude='.env.*' --exclude='one-api.db' \
        --exclude='*.log' --exclude='logs/' --exclude='node_modules/' --exclude='*.tar.gz' \
        /home/web/work/new-api/ /home/web/webroot/new-api/
    rsync -a --delete --exclude='.git/' --exclude='target/' --exclude='*.log' \
        --exclude='bootstrap-prod.yml' --exclude='secrets.properties' \
        /home/web/work/testserverV/ /home/web/webroot/testserverV/
    install -d -o web -g web /home/web/webroot/wordpress
    if [ ! -f /home/web/webroot/wordpress/wp-includes/version.php ]; then
        tmp=$(mktemp -d /tmp/wordpress.XXXXXX)
        curl -fsSL --retry 3 https://wordpress.org/latest.tar.gz -o "$tmp/wp.tgz"
        tar -xzf "$tmp/wp.tgz" -C "$tmp"
        rsync -a "$tmp/wordpress/" /home/web/webroot/wordpress/
        rm -rf "$tmp"
    fi
    chown -R web:web /home/web/work /home/web/webroot
    runuser -u web -- env PATH=/home/web/.local/bin:/usr/bin:/bin bash -lc 'cd /home/web/webroot/companion-agent/server && uv sync --locked'
    # Install backend dependencies directly. The repository deploy helper also
    # runs Alembic migrations, which must not run during a parallel-host rollout.
    runuser -u web -- bash -lc 'cd /home/web/webroot/job-come/backend/server && /home/web/.local/bin/uv sync --frozen --no-dev --extra export --no-editable && /home/web/.local/bin/uv run playwright install chromium'
    runuser -u web -- bash -lc 'cd /home/web/webroot/job-come && ./scripts/deploy.sh --skip-backend'
    if [ ! -x /home/web/local/go/bin/go ] || [ "$(/home/web/local/go/bin/go version | grep -oE 'go[0-9]+\.[0-9]+' | head -1)" != go1.23 ]; then
        install -d /home/web/local
        tmp=$(mktemp -d /tmp/golang.XXXXXX)
        curl -fsSL --retry 3 https://go.dev/dl/go1.23.4.linux-amd64.tar.gz -o "$tmp/go.tgz"
        rm -rf /home/web/local/go
        tar -xzf "$tmp/go.tgz" -C /home/web/local
        rm -rf "$tmp"
    fi
    export PATH="/home/web/local/go/bin:$PATH"
    # The Go binary embeds web/dist; follow upstream's Bun lockfile/build path.
    if [ ! -x /home/web/local/node_modules/.bin/bun ]; then
        runuser -u web -- bash -lc 'cd /home/web/local && npm install --no-fund --no-audit bun@1'
    fi
    runuser -u web -- bash -lc 'cd /home/web/webroot/new-api/web && /home/web/local/node_modules/.bin/bun install --frozen-lockfile && VITE_REACT_APP_VERSION="$(cat ../VERSION)" /home/web/local/node_modules/.bin/bun run build'
    runuser -u web -- bash -lc 'cd /home/web/webroot/new-api && PATH=/home/web/local/go/bin:$PATH go build -o new-api .'
    # LiveKit release binary is installed independently of the code repositories.
    livekit_version=v1.13.11
    livekit_dir="/home/web/webroot/livekit/${livekit_version}"
    if [ ! -x "${livekit_dir}/livekit-server" ]; then
        tmp=$(mktemp -d /tmp/livekit.XXXXXX)
        curl -fsSL --retry 3 "https://github.com/livekit/livekit-server/releases/download/${livekit_version}/livekit_${livekit_version#v}_linux_amd64.tar.gz" -o "${tmp}/livekit.tgz"
        install -d -o web -g web "${livekit_dir}"
        tar -xzf "${tmp}/livekit.tgz" -C "${livekit_dir}" livekit-server
        rm -rf "${tmp}"
    fi
    ln -sfn "${livekit_version}" /home/web/webroot/livekit/current
    cat >/home/web/webroot/livekit/livekit-server <<'LAUNCHER'
#!/bin/sh
exec /home/web/webroot/livekit/current/livekit-server "$@"
LAUNCHER
    chmod 755 /home/web/webroot/livekit/livekit-server
    chown -R web:web /home/web/webroot/livekit
    runuser -u web -- bash -lc 'cd /home/web/work/testserverV && MAVEN_OPTS=--add-opens=java.base/java.util=ALL-UNNAMED mvn -q -DskipTests package'
    install -D -o web -g web -m 755 /home/web/work/testserverV/vvv-link/target/vvv-link-1.0.0-SNAPSHOT.jar \
        /home/web/webroot/testserverV/vvv-link/target/vvv-link-1.0.0-SNAPSHOT.jar
    chown -R web:web /home/web/webroot /home/web/work
    echo 'Code checkout/build complete; private configs are not printed.'
}

remote_services() {
    [ "$(id -u)" -eq 0 ] || { echo 'run as root' >&2; return 1; }
    local conf=/usr/local/openresty/nginx/conf
    if ! command -v openresty >/dev/null 2>&1; then
        bash /root/work/myconf/shell/infra.sh nginx
    fi
    install -d -o root -g root -m 755 "$conf/server" /etc/letsencrypt/live /var/log/openresty
    # Keep the known OpenResty systemd unit, replace only this new host's vhosts.
    find "$conf/server" -maxdepth 1 -type f -name '*.conf' -delete
    cat >"$conf/nginx.conf" <<'NGINX'
user web;
worker_processes auto;
error_log /var/log/openresty/error.log warn;
pid /usr/local/openresty/nginx/logs/nginx.pid;
events { worker_connections 2048; }
http {
  include mime.types;
  default_type application/octet-stream;
  sendfile on;
  keepalive_timeout 65;
  client_max_body_size 64m;
  map $http_upgrade $connection_upgrade { default upgrade; '' close; }
  include /usr/local/openresty/nginx/conf/server/*.conf;
}
NGINX
    # api 入口的路由细则单独放 api-routes.inc（不匹配 server/*.conf 通配，不会被自动加载），
    # 由 80 与两个 443 vhost 共用一份 —— 与 83 的 conf/api-routes.inc 同一思路，
    # 避免两处路由各自漂移。两个 443 分开是因为证书分两组：api.ok124find.top 属
    # 83 的 api.ok123find.top 组（SAN 四个名字），api.sspacee.com 是 83 单独签的一组。
    cat >"$conf/api-routes.inc" <<'NGINX'
  location ^~ /v1/ { proxy_pass http://companion_api; proxy_http_version 1.1; proxy_set_header Host $host; proxy_set_header X-Real-IP $remote_addr; proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for; proxy_set_header X-Forwarded-Proto $scheme; proxy_buffering off; proxy_cache off; proxy_read_timeout 3600s; client_max_body_size 32m; }
  location = /companion-health { proxy_pass http://companion_api/health; }
  location ^~ /metrics { allow 127.0.0.1; allow 10.0.0.0/8; allow 172.16.0.0/12; allow 192.168.0.0/16; deny all; proxy_pass http://companion_api/metrics; access_log off; }
  location ^~ /vvv/api/game/ws { proxy_http_version 1.1; proxy_set_header Upgrade $http_upgrade; proxy_set_header Connection $connection_upgrade; proxy_set_header Host 127.0.0.1:8888; proxy_read_timeout 300s; proxy_send_timeout 300s; proxy_pass http://vvv_link/api/game/ws; }
  location ^~ /vvv/api/game/v1/ { default_type application/json; expires -1; rewrite ^/vvv(/.*)$ $1 break; proxy_pass http://vvv_link; }
  location = /vvv/api/video/item { default_type application/json; expires -1; rewrite ^/vvv(/.*)$ $1 break; proxy_pass http://vvv_link; }
  location = /vvv/api/chat/ai/file.json { default_type application/json; rewrite ^/vvv(/.*)$ $1 break; proxy_pass http://vvv_link; }
  location = /vvv/api/chat/ai/ocr.json { default_type application/json; rewrite ^/vvv(/.*)$ $1 break; proxy_pass http://vvv_link; }
  location ^~ /vvv/api/chat/ai/local { default_type application/json; rewrite ^/vvv(/.*)$ $1 break; proxy_pass http://vvv_link; }
  location ^~ /vvv/api/chat { default_type application/json; proxy_buffering off; proxy_cache off; proxy_read_timeout 300s; rewrite ^/vvv(/.*)$ $1 break; proxy_pass http://vvv_link; }
  location ^~ /vvv/api/test { default_type application/json; rewrite ^/vvv(/.*)$ $1 break; proxy_pass http://vvv_link; }
  location ^~ /vvv/ { default_type application/json; expires -1; rewrite ^/vvv(/.*)$ $1 break; proxy_pass http://vvv_link; }
  location ^~ /BookManager { proxy_pass http://book_backend; }
  location ^~ /file/ { alias /home/file/html/; }
  location ^~ /image/ { alias /home/web/webroot/files/; }
  location ^~ /soft { alias /home/file/soft; }
  location = /favicon.ico { return 404; }
  location / { root /home/file/html; try_files $uri $uri/ =404; }
NGINX
    cat >"$conf/server/app.conf" <<'NGINX'
upstream jc_web { server 127.0.0.1:3001; keepalive 32; }
upstream jc_api { server 127.0.0.1:8000; keepalive 16; }
upstream vvv_link { server 127.0.0.1:8888; keepalive 32; }
upstream companion_api { server 127.0.0.1:8081; keepalive 16; }
upstream book_backend { server 104.160.191.19:8181; keepalive 16; }
server {
  listen 80; server_name api.sspacee.com api.ok124find.top;
  location /.well-known/acme-challenge/ { root /var/www/letsencrypt; }
  include /usr/local/openresty/nginx/conf/api-routes.inc;
}
# 证书只在 83 上续（单一续期者）；本机用 app-deploy.sh certs 取 bundle。
# 缺文件时 openresty -t 会直接失败，不会静默给出错误默认证书。
server {
  listen 443 ssl; server_name api.ok124find.top;
  ssl_certificate /etc/letsencrypt/live/api.ok123find.top/fullchain.pem;
  ssl_certificate_key /etc/letsencrypt/live/api.ok123find.top/privkey.pem;
  ssl_protocols TLSv1.2 TLSv1.3;
  include /usr/local/openresty/nginx/conf/api-routes.inc;
}
server {
  listen 443 ssl; server_name api.sspacee.com;
  ssl_certificate /etc/letsencrypt/live/api.sspacee.com/fullchain.pem;
  ssl_certificate_key /etc/letsencrypt/live/api.sspacee.com/privkey.pem;
  ssl_protocols TLSv1.2 TLSv1.3;
  include /usr/local/openresty/nginx/conf/api-routes.inc;
}
server {
  listen 80; server_name game.sspacee.com;
  root /home/web/webroot/plane-duel; index index.html;
  location ^~ /vvv/api/game/ws { proxy_http_version 1.1; proxy_set_header Upgrade $http_upgrade; proxy_set_header Connection $connection_upgrade; proxy_set_header Host 127.0.0.1:8888; proxy_read_timeout 300s; proxy_send_timeout 300s; proxy_pass http://vvv_link/api/game/ws; }
  location ^~ /vvv/api/game/v1/ { rewrite ^/vvv(/.*)$ $1 break; default_type application/json; expires -1; proxy_pass http://vvv_link; }
  location / { try_files $uri $uri/ /index.html; expires -1; }
}
server {
  listen 80; server_name file.sspacee.com;
  location ^~ /image/ { alias /home/web/webroot/files/; }
  location / { root /home/file/html; try_files $uri $uri/ =404; }
}
server {
  listen 80; server_name book.sspacee.com;
  root /home/file/book; index index.html;
  location / { try_files $uri $uri/ =404; }
}
server {
  listen 80; server_name livekit.sspacee.com;
  location = /rtc/ { proxy_pass http://127.0.0.1:7880/rtc; proxy_http_version 1.1; proxy_set_header Upgrade $http_upgrade; proxy_set_header Connection $connection_upgrade; proxy_set_header Host $host; proxy_set_header X-Real-IP $remote_addr; proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for; proxy_set_header X-Forwarded-Proto $scheme; proxy_read_timeout 3600s; proxy_send_timeout 3600s; }
  location / { proxy_pass http://127.0.0.1:7880; proxy_http_version 1.1; proxy_set_header Upgrade $http_upgrade; proxy_set_header Connection $connection_upgrade; proxy_set_header Host $host; proxy_set_header X-Real-IP $remote_addr; proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for; proxy_set_header X-Forwarded-Proto $scheme; proxy_read_timeout 3600s; proxy_send_timeout 3600s; }
}
server {
  listen 80; server_name jc.sspacee.com;
  location /api/v1/ { proxy_pass http://jc_api; proxy_http_version 1.1; proxy_set_header Host $host; proxy_set_header X-Real-IP $remote_addr; proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for; proxy_set_header X-Forwarded-Proto $scheme; proxy_buffering off; proxy_read_timeout 3600s; }
  location = /health { proxy_pass http://jc_api/health; }
  location / { proxy_pass http://jc_web; proxy_http_version 1.1; proxy_set_header Host $host; proxy_set_header X-Real-IP $remote_addr; proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for; proxy_set_header X-Forwarded-Proto $scheme; proxy_set_header Upgrade $http_upgrade; proxy_set_header Connection $connection_upgrade; }
}
server {
  listen 443 ssl; server_name jc.sspacee.com;
  ssl_certificate /etc/letsencrypt/live/jc.sspacee.com/fullchain.pem;
  ssl_certificate_key /etc/letsencrypt/live/jc.sspacee.com/privkey.pem;
  ssl_protocols TLSv1.2 TLSv1.3;
  location /api/v1/ { proxy_pass http://jc_api; proxy_http_version 1.1; proxy_set_header Host $host; proxy_set_header X-Forwarded-Proto https; proxy_buffering off; proxy_read_timeout 3600s; }
  location = /health { proxy_pass http://jc_api/health; }
  location / { proxy_pass http://jc_web; proxy_http_version 1.1; proxy_set_header Host $host; proxy_set_header X-Forwarded-Proto https; proxy_set_header Upgrade $http_upgrade; proxy_set_header Connection $connection_upgrade; }
}
server {
  listen 80; server_name gpt.sspacee.com;
  location / { proxy_pass http://127.0.0.1:3000; proxy_http_version 1.1; proxy_set_header Host $host; proxy_set_header X-Real-IP $remote_addr; proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for; proxy_set_header X-Forwarded-Proto $scheme; }
}
server {
  listen 443 ssl; server_name gpt.sspacee.com;
  ssl_certificate /etc/letsencrypt/live/gpt.sspacee.com/fullchain.pem;
  ssl_certificate_key /etc/letsencrypt/live/gpt.sspacee.com/privkey.pem;
  location / { proxy_pass http://127.0.0.1:3000; proxy_http_version 1.1; proxy_set_header Host $host; proxy_set_header X-Forwarded-Proto https; }
}
server {
  listen 80; server_name sspacee.com www.sspacee.com;
  location /.well-known/acme-challenge/ { root /var/www/letsencrypt; }
  location / { return 301 https://jc.sspacee.com$request_uri; }
}
server {
  listen 443 ssl; server_name sspacee.com www.sspacee.com;
  ssl_certificate /etc/letsencrypt/live/sspacee.com/fullchain.pem;
  ssl_certificate_key /etc/letsencrypt/live/sspacee.com/privkey.pem;
  location / { return 301 https://jc.sspacee.com$request_uri; }
}
server {
  listen 80; server_name ok123find.top www.ok123find.top;
  location /.well-known/acme-challenge/ { root /var/www/letsencrypt; }
  location / { return 301 https://$host$request_uri; }
}
server {
  listen 443 ssl; server_name ok123find.top www.ok123find.top;
  ssl_certificate /etc/letsencrypt/live/ok123find.top/fullchain.pem;
  ssl_certificate_key /etc/letsencrypt/live/ok123find.top/privkey.pem;
  root /home/web/webroot/wordpress; index index.php;
  location / { try_files $uri $uri/ /index.php?$args; }
  location ~* \.php$ { try_files $uri =404; fastcgi_pass unix:/home/web/var/run/php.sock; fastcgi_index index.php; fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name; include fastcgi_params; }
  location ~* \.(js|css|gif|jpg|jpeg|png|bmp|swf|woff|woff2|svg|ico|webp)$ { expires 2h; access_log off; }
}
NGINX
    cat >/etc/systemd/system/companion-api.service <<'UNIT'
[Unit]
Description=Companion API
After=network-online.target
Wants=network-online.target
[Service]
Type=exec
User=web
Group=web
WorkingDirectory=/home/web/webroot/companion-agent/server
ExecStart=/home/web/webroot/companion-agent/scripts/run-as-service.sh api
Restart=always
RestartSec=3
TimeoutStopSec=60
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
UNIT
    cat >/etc/systemd/system/companion-voice.service <<'UNIT'
[Unit]
Description=Companion voice worker
After=network-online.target livekit.service
Wants=network-online.target
[Service]
Type=exec
User=web
Group=web
WorkingDirectory=/home/web/webroot/companion-agent/server
ExecStart=/home/web/webroot/companion-agent/scripts/run-as-service.sh voice
Restart=always
RestartSec=3
TimeoutStopSec=30
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
UNIT
    cat >/etc/systemd/system/job-come-api.service <<'UNIT'
[Unit]
Description=JobCome API
After=network-online.target
[Service]
Type=forking
User=web
Group=web
WorkingDirectory=/home/web/webroot/job-come
PIDFile=/home/web/webroot/job-come/.data/run/api.pid
ExecStart=/home/web/webroot/job-come/scripts/backend.sh start
ExecStop=/home/web/webroot/job-come/scripts/backend.sh stop
Restart=on-failure
RestartSec=5
[Install]
WantedBy=multi-user.target
UNIT
    cat >/etc/systemd/system/job-come-web.service <<'UNIT'
[Unit]
Description=JobCome Next.js frontend
After=network-online.target job-come-api.service
[Service]
Type=forking
User=web
Group=web
WorkingDirectory=/home/web/webroot/job-come
PIDFile=/home/web/webroot/job-come/.data/run/web.pid
ExecStart=/home/web/webroot/job-come/scripts/frontend.sh start
ExecStop=/home/web/webroot/job-come/scripts/frontend.sh stop
Restart=on-failure
RestartSec=5
[Install]
WantedBy=multi-user.target
UNIT
    cat >/etc/systemd/system/new-api.service <<'UNIT'
[Unit]
Description=New API Service
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=web
Group=web
WorkingDirectory=/home/web/webroot/new-api
EnvironmentFile=/home/web/webroot/new-api/.env
# 构建出的 new-api（themass/new-api 跟踪上游）只接受 --port/--log-dir，
# 不再认识 --host/--sqlite-path（150 上跑的是旧构建，unit 里那两个参数现在连它自己的 -help 都不列）。
# SQLite 取工作目录下的 one-api.db（configs 已把一致性快照装在那里）。绑定与 150 现状一致（*:3000）。
ExecStart=/home/web/webroot/new-api/new-api --port 3000 --log-dir /home/web/var/log/new-api
Restart=always
RestartSec=5
LimitNOFILE=65535
NoNewPrivileges=true
ReadWritePaths=/home/web/webroot/new-api /home/web/var/log/new-api
[Install]
WantedBy=multi-user.target
UNIT
    cat >/etc/systemd/system/vvv-link.service <<'UNIT'
[Unit]
Description=vvv-link Spring Boot service
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=web
Group=web
WorkingDirectory=/home/web/webroot/testserverV
Environment=JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64
ExecStart=/usr/lib/jvm/java-21-openjdk-amd64/bin/java -Dspring.profiles.active=prod -Dsecrets.file=/home/web/webroot/testserverV/secrets.properties -jar /home/web/webroot/testserverV/vvv-link/target/vvv-link-1.0.0-SNAPSHOT.jar --spring.config.additional-location=file:/home/web/webroot/testserverV/bootstrap-prod.yml
Restart=on-failure
RestartSec=5
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
UNIT
    cat >/etc/systemd/system/livekit.service <<'UNIT'
[Unit]
Description=LiveKit Server
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=web
Group=web
ExecStart=/home/web/webroot/livekit/livekit-server --config /home/web/etc/livekit/config.yaml --bind 127.0.0.1
Restart=on-failure
RestartSec=3
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
UNIT
    install -d -o web -g web /home/web/var/log/new-api /home/web/webroot/livekit /home/file/book /var/www/letsencrypt
    if [ -d /usr/local/openresty ] && [ ! -L /usr/local/openresty ]; then
        mv /usr/local/openresty /home/web/local/openresty
        ln -s /home/web/local/openresty /usr/local/openresty
    fi
    chown root:root /etc/letsencrypt/live
    chmod 755 /etc/letsencrypt/live
    systemctl daemon-reload
    openresty -t
    # Keep the copied voice worker stopped until an explicit service cutover:
    # its LIVEKIT_URL may still resolve to the production cluster and compete for jobs.
    systemctl disable --now companion-voice >/dev/null 2>&1 || true
    systemctl enable openresty php8.3-fpm companion-api livekit new-api job-come-api job-come-web vvv-link
    systemctl restart openresty
    systemctl restart php8.3-fpm
    systemctl restart livekit new-api companion-api job-come-api job-come-web vvv-link
}

remote_ai_services() {
    [ "$(id -u)" -eq 0 ] || { echo 'run as root' >&2; return 1; }
    local profile_source=/home/web/work/agent-docs/hermes/content-studio-agent/bundle/profile
    local profile_home=/home/web/.hermes/profiles/content-studio
    local hermes_bin=/home/web/.local/bin/hermes
    local jobs

    [ -d "$profile_source" ] || { echo 'Content Studio profile source is missing' >&2; return 1; }
    locale-gen en_US.UTF-8 >/dev/null

    if [ ! -x "$hermes_bin" ]; then
        runuser -u web -- env HOME=/home/web bash -lc \
            'set -o pipefail; curl -fsSL --retry 3 https://hermes-agent.nousresearch.com/install.sh | bash -s -- --non-interactive'
    fi
    [ -x "$hermes_bin" ] || { echo 'Hermes installer did not create ~/.local/bin/hermes' >&2; return 1; }

    # AionUi：上游 v2.2.x 的 release 不带任何资产，releases/latest/download/install-web.sh 已 404。
    # 最后一个发布 web tarball 的 tag 是 v2.1.47-final，而安装脚本按 tag 拼文件名
    # （aionui-web-<VERSION>-linux-x86_64.tar.gz），和该 tag 对不上。所以先把资产
    # 按脚本期望的名字落到本地镜像，再用 MIRROR=file:// + VERSION=2.1.47 安装。
    # 安装脚本本身也从 raw 主分支取（release 资产路径不存在了）。
    aionui_ver=2.1.47
    aionui_tag=v2.1.47-final
    aionui_mirror=/tmp/aionui-mirror-${aionui_ver}
    if ! runuser -u web -- bash -c 'command -v aionui-web >/dev/null'; then
        # 注意：脚本拼的路径是 ${MIRROR}/v${VERSION}/...，目录名必须带 v 前缀。
        install -d -m 755 "${aionui_mirror}/v${aionui_ver}"
        for a in "aionui-web-${aionui_ver}-linux-x86_64.tar.gz" "aionui-web-${aionui_ver}-linux-x86_64.tar.gz.sha256"; do
            [ -s "${aionui_mirror}/v${aionui_ver}/${a}" ] \
                || curl -fsSL --retry 3 "https://github.com/iOfficeAI/AionUi/releases/download/${aionui_tag}/${a}" \
                    -o "${aionui_mirror}/v${aionui_ver}/${a}"
        done
        chmod -R a+rX "${aionui_mirror}"
        runuser -u web -- env HOME=/home/web VERSION=${aionui_ver} MIRROR="file://${aionui_mirror}" \
            bash -c 'set -o pipefail; curl -fsSL --retry 3 https://raw.githubusercontent.com/iOfficeAI/AionUi/main/scripts/install-web.sh | bash'
        rm -rf "${aionui_mirror}"
    fi
    runuser -u web -- env HOME=/home/web PATH=/home/web/.local/bin:/usr/local/bin:/usr/bin:/bin \
        bash -c 'command -v aionui-web >/dev/null' \
        || { echo 'AionUi installer did not expose aionui-web on PATH' >&2; return 1; }

    # Deploy only the profile files required for the deterministic GitHub daily report.
    install -d -o web -g web -m 750 \
        "$profile_home" \
        "$profile_home/scripts" \
        "$profile_home/skills/content-studio/lib" \
        "$profile_home/skills/content-studio/github-daily/scripts" \
        "$profile_home/reports" \
        "$profile_home/logs/cron"
    install -o web -g web -m 644 "$profile_source/SOUL.md" "$profile_home/SOUL.md"
    install -o web -g web -m 644 "$profile_source/profile.yaml" "$profile_home/profile.yaml"
    install -o web -g web -m 755 "$profile_source/scripts/content-studio.sh" "$profile_home/scripts/content-studio.sh"
    install -o web -g web -m 755 "$profile_source/scripts/content-studio-daily.sh" "$profile_home/scripts/content-studio-daily.sh"
    install -o web -g web -m 644 "$profile_source/skills/content-studio/lib/paths.sh" "$profile_home/skills/content-studio/lib/paths.sh"
    install -o web -g web -m 644 \
        "$profile_source/skills/content-studio/github-daily/SKILL.md" \
        "$profile_home/skills/content-studio/github-daily/SKILL.md"
    install -o web -g web -m 644 \
        "$profile_source/skills/content-studio/github-daily/scripts/github_trending_snapshot.py" \
        "$profile_home/skills/content-studio/github-daily/scripts/github_trending_snapshot.py"
    install -o web -g web -m 644 \
        "$profile_source/skills/content-studio/github-daily/scripts/generate_daily_report.py" \
        "$profile_home/skills/content-studio/github-daily/scripts/generate_daily_report.py"

    # Hermes ACP is an optional extra; install it so AionUi can launch this Profile.
    [ -d /home/web/.hermes/hermes-agent ] || { echo 'Hermes checkout is missing; ACP setup cannot continue' >&2; return 1; }
    runuser -u web -- env HOME=/home/web PYTHONPATH=/home/web/.hermes/hermes-agent \
        python3 -c "import pm; pm.sync_venv(['acp'], explicit=True)"
    cat >/home/web/.local/bin/hermes-content-studio-acp <<'ACP'
#!/usr/bin/env bash
exec /home/web/.local/bin/hermes --profile content-studio acp "$@"
ACP
    chown web:web /home/web/.local/bin/hermes-content-studio-acp
    chmod 755 /home/web/.local/bin/hermes-content-studio-acp

    cat >/etc/systemd/system/hermes-content-studio.service <<'UNIT'
[Unit]
Description=Hermes Content Studio Gateway
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=web
Group=web
Environment=HOME=/home/web
Environment=PATH=/home/web/.local/bin:/usr/local/bin:/usr/bin:/bin
Environment=HERMES_BIN=/home/web/.local/bin/hermes
WorkingDirectory=/home/web/.hermes/profiles/content-studio
ExecStart=/home/web/.local/bin/hermes --profile content-studio gateway run
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=true
[Install]
WantedBy=multi-user.target
UNIT

    install -d -o web -g web -m 700 /home/web/var/lib/aionui /home/web/var/log/aionui
    touch /home/web/var/log/aionui/console.log
    chown web:web /home/web/var/log/aionui/console.log
    chmod 600 /home/web/var/log/aionui/console.log
    cat >/home/web/local/run-aionui-web <<'RUNNER'
#!/usr/bin/env bash
set -euo pipefail
export HOME=/home/web
export PATH=/home/web/.local/bin:/usr/local/bin:/usr/bin:/bin
export AIONUI_DATA_DIR=/home/web/var/lib/aionui
export AIONUI_LOG_DIR=/home/web/var/log/aionui
exec "$(command -v aionui-web)" start --port 25808 --no-open --data-dir "$AIONUI_DATA_DIR" --log-dir "$AIONUI_LOG_DIR" >>/home/web/var/log/aionui/console.log 2>&1
RUNNER
    chown web:web /home/web/local/run-aionui-web
    chmod 750 /home/web/local/run-aionui-web
    cat >/etc/systemd/system/aionui-web.service <<'UNIT'
[Unit]
Description=AionUi standalone WebUI (loopback only)
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=web
Group=web
Environment=HOME=/home/web
Environment=PATH=/home/web/.local/bin:/usr/local/bin:/usr/bin:/bin
Environment=AIONUI_DATA_DIR=/home/web/var/lib/aionui
Environment=AIONUI_LOG_DIR=/home/web/var/log/aionui
WorkingDirectory=/home/web
ExecStart=/home/web/local/run-aionui-web
Restart=on-failure
RestartSec=10
UMask=0077
NoNewPrivileges=true
[Install]
WantedBy=multi-user.target
UNIT

    systemctl daemon-reload
    systemctl enable --now hermes-content-studio.service aionui-web.service
    jobs="$(runuser -u web -- env HOME=/home/web PATH=/home/web/.local/bin:/usr/local/bin:/usr/bin:/bin \
        "$hermes_bin" --profile content-studio cron list 2>/dev/null || true)"
    if [[ "$jobs" != *github-daily* ]]; then
        runuser -u web -- env HOME=/home/web PATH=/home/web/.local/bin:/usr/local/bin:/usr/bin:/bin \
            "$hermes_bin" --profile content-studio cron create "0 8 * * *" \
            --name github-daily --deliver local --script content-studio-daily.sh --no-agent >/dev/null
        systemctl restart hermes-content-studio.service
    fi
    echo 'Hermes Gateway and AionUi WebUI installed; GitHub daily job is the only scheduled task.'
    echo 'AionUi listens on 127.0.0.1:25808; its first-launch password is in the private console log.'
    echo 'AionUi ACP command: /home/web/.local/bin/hermes-content-studio-acp'
}

remote_status() {
    echo '--- service units ---'
    systemctl --no-pager --plain --type=service list-units --all | grep -E '(openresty|php8.3-fpm|livekit|companion-api|companion-voice|new-api|job-come|vvv-link|hermes-content-studio|aionui-web)' || true
    echo '--- listening sockets ---'
    ss -lntup | grep -E ':(80|443|25808|7880|7881|3478|9090|3000|3001|8000|8081|8082|8888|500[0-9]{2})([[:space:]]|$)' || true
    echo '--- local HTTP probes ---'
    for url in http://127.0.0.1:7880/ http://127.0.0.1:3000/ http://127.0.0.1:3001/health http://127.0.0.1:8000/health http://127.0.0.1:8081/health http://127.0.0.1:25808/; do
        code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 4 "$url" 2>/dev/null || true)"
        printf '%s %s\n' "$code" "${url##*/}"
    done
}

if [ "${1:-}" = remote ]; then
    action="${2:-help}"
    case "$action" in
        bootstrap) remote_bootstrap ;;
        code) remote_code ;;
        services) remote_services ;;
        ai) remote_ai_services ;;
        status) remote_status ;;
        *) app_usage; exit 2 ;;
    esac
    exit $?
fi

action="${APP_ACTION:-help}"
case "$action" in
    help|-h|--help) app_usage; exit 0 ;;
esac
app_load_hosts
case "$action" in
    bootstrap) app_remote bootstrap ;;
    code) app_remote code ;;
    configs) app_sync_configs ;;
    certs) app_sync_certs ;;
    static) app_sync_static ;;
    services) app_remote services ;;
    ai) app_remote ai ;;
    status) app_remote status ;;
    all)
        app_preflight
        app_remote bootstrap
        app_sync_configs
        app_sync_certs
        app_remote code
        app_sync_static
        app_remote services
        app_remote ai
        app_remote status
        ;;
    *) app_usage >&2; exit 2 ;;
esac
