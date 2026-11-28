#!/bin/bash
# Gost 转发管理脚本：安装、明文转发、relay+tls 加解密

Green_font_prefix="\033[32m"
Red_font_prefix="\033[31m"
Font_color_suffix="\033[0m"
Info="${Green_font_prefix}[信息]${Font_color_suffix}"
Error="${Red_font_prefix}[错误]${Font_color_suffix}"
Tip="${Green_font_prefix}[注意]${Font_color_suffix}"
gost_conf_path="/etc/gost/config.json"
raw_conf_path="/etc/gost/rawconf"
gost_service_path="/etc/systemd/system/gost.service"
gost_service_legacy="/usr/lib/systemd/system/gost.service"
release=""
os_pretty=""
bit=""
ct_new_ver=""

function check_root() {
    [[ $EUID != 0 ]] && echo -e "${Error} 请使用 root 权限运行此脚本。" && exit 1
}

function pause_menu() {
    echo
    read -r -p "按回车返回菜单..." _
}

function require_gost() {
    if ! command -v gost >/dev/null 2>&1 || [[ ! -x /usr/bin/gost ]]; then
        echo -e "${Error} 未检测到 Gost，请先选择 1 安装。"
        return 1
    fi
    return 0
}

function ensure_gost_dir() {
    mkdir -p /etc/gost
    touch "$raw_conf_path"
}

# 将本机架构映射为 gost 发行包后缀
function normalize_arch() {
    local machine
    machine=$(uname -m)
    case "$machine" in
        x86_64|amd64) bit="amd64" ;;
        aarch64|arm64) bit="arm64" ;;
        armv8*|armv8l) bit="arm64" ;;
        armv7*|armhf) bit="armv7" ;;
        armv6*) bit="armv6" ;;
        armv5*) bit="armv5" ;;
        i386|i686|x86) bit="386" ;;
        *)
            echo -e "${Tip} 未能自动识别芯片架构: ${machine}"
            echo "请输入: amd64 / 386 / armv5 / armv6 / armv7 / arm64"
            read -r bit
            case "$bit" in
                amd64|386|armv5|armv6|armv7|arm64) ;;
                armv8) bit="arm64" ;;
                *)
                    echo -e "${Error} 不支持的架构: $bit"
                    return 1
                    ;;
            esac
            ;;
    esac
    return 0
}

function has_systemd() {
    command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

# 按 /etc/os-release 识别系统，决定用 apt / dnf / yum / apk
function detect_os() {
    local id="" like=""
    os_pretty=""
    if [[ -r /etc/os-release ]]; then
        id=$(. /etc/os-release && printf '%s' "${ID:-}")
        like=$(. /etc/os-release && printf '%s' "${ID_LIKE:-}")
        os_pretty=$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-$ID}")
    fi
    case "$id" in
        ubuntu|debian|raspbian|linuxmint|deepin|kali)
            release="debian"
            ;;
        centos|rhel|rocky|almalinux|fedora|ol|amzn|opencloudos|alinux|anolis|kylin)
            release="centos"
            ;;
        alpine)
            release="alpine"
            ;;
        *)
            if [[ "$like" == *rhel* || "$like" == *fedora* || "$like" == *centos* ]]; then
                release="centos"
            elif [[ "$like" == *debian* || "$like" == *ubuntu* ]]; then
                release="debian"
            elif [[ -f /etc/redhat-release ]]; then
                release="centos"
            elif grep -q -E -i "debian|ubuntu" /etc/issue 2>/dev/null; then
                release="debian"
            else
                release="debian"
            fi
            ;;
    esac
    if [[ -z "$os_pretty" ]]; then
        os_pretty="$release"
    fi
}

function check_sys() {
    detect_os
    normalize_arch
}

function pkg_install() {
    case "$release" in
        centos)
            if command -v dnf >/dev/null 2>&1; then
                dnf install -y "$@"
            else
                yum install -y "$@"
            fi
            ;;
        alpine)
            apk add --no-cache "$@"
            ;;
        *)
            apt-get update -y && apt-get install -y "$@"
            ;;
    esac
}

function Installation_dependency() {
    local need=()
    command -v gzip >/dev/null 2>&1 || need+=(gzip)
    command -v tar >/dev/null 2>&1 || need+=(tar)
    if ! command -v wget >/dev/null 2>&1 && ! command -v curl >/dev/null 2>&1; then
        need+=(wget)
    fi
    if [[ ${#need[@]} -gt 0 ]]; then
        echo -e "${Info} 正在安装依赖: ${need[*]}"
        pkg_install "${need[@]}"
    fi
}

function http_get() {
    local url=$1
    if command -v wget >/dev/null 2>&1; then
        wget --no-check-certificate -qO- -t2 -T8 "$url"
    elif command -v curl >/dev/null 2>&1; then
        curl -fsSL --insecure --connect-timeout 8 "$url"
    fi
}

function http_download() {
    local url=$1
    local dest=$2
    if command -v wget >/dev/null 2>&1; then
        wget --no-check-certificate -t3 -T20 -O "$dest" "$url"
    elif command -v curl >/dev/null 2>&1; then
        curl -fL --insecure --connect-timeout 15 --retry 3 -o "$dest" "$url"
    else
        echo -e "${Error} 未找到 wget 或 curl，无法下载。"
        return 1
    fi
}

function fetch_gost_version() {
    local raw tag
    raw=$(http_get "https://api.github.com/repos/ginuerzh/gost/releases/latest")
    tag=$(printf '%s\n' "$raw" | grep '"tag_name"' | head -n 1 | awk -F '"' '{print $4}' | sed 's/^v//')
    if [[ -z "$tag" ]]; then
        ct_new_ver="2.12.0"
        echo -e "${Tip} 无法获取最新版本，回退使用 v${ct_new_ver}"
    else
        ct_new_ver="$tag"
    fi
}

# 写入 systemd 单元并清掉旧路径，避免两份 unit 打架
function write_gost_service() {
    mkdir -p /etc/systemd/system
    cat << 'EOF_SVC' > "$gost_service_path"
[Unit]
Description=gost
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
LimitNOFILE=65536
ExecStart=/usr/bin/gost -C /etc/gost/config.json
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF_SVC
    chmod 644 "$gost_service_path"
    rm -f "$gost_service_legacy"
}

function enable_gost_service() {
    if ! has_systemd; then
        echo -e "${Tip} 当前系统没有 systemd，已装好二进制，未注册系统服务。启动命令：/usr/bin/gost -C ${gost_conf_path}"
        return 1
    fi
    systemctl daemon-reload
    systemctl enable gost
    systemctl restart gost
    if systemctl is-active --quiet gost; then
        echo -e "${Info} 已写入 systemd 服务并设置开机自启，当前状态：运行中。"
        return 0
    fi
    echo -e "${Error} 服务已注册，但启动失败，请执行: systemctl status gost"
    return 1
}

function remove_gost_service() {
    if has_systemd || command -v systemctl >/dev/null 2>&1; then
        systemctl stop gost 2>/dev/null
        systemctl disable gost 2>/dev/null
        rm -f "$gost_service_path" "$gost_service_legacy"
        systemctl daemon-reload 2>/dev/null
        systemctl reset-failed gost 2>/dev/null
        echo -e "${Info} 已停止并移除 systemd 服务（含旧路径）。"
    else
        rm -f "$gost_service_path" "$gost_service_legacy"
        echo -e "${Info} 未检测到 systemd，已删除服务文件（如有）。"
    fi
}

# 按架构和版本下载二进制（新包名优先，旧 gz 兜底）
function install_gost_binary() {
    local tmpdir tarball url old_url found
    tmpdir=$(mktemp -d /tmp/gost-dl-XXXXXX)
    tarball="${tmpdir}/gost.pkg"

    echo -e "${Info} 开始下载 Gost v${ct_new_ver}（${bit}）..."
    url="https://github.com/ginuerzh/gost/releases/download/v${ct_new_ver}/gost_${ct_new_ver}_linux_${bit}.tar.gz"
    if http_download "$url" "$tarball"; then
        tar -xzf "$tarball" -C "$tmpdir" || {
            echo -e "${Error} 解压失败。"
            rm -rf "$tmpdir"
            return 1
        }
        found=$(find "$tmpdir" -type f -name gost -print -quit)
        if [[ -z "$found" ]]; then
            echo -e "${Error} 压缩包中未找到 gost 可执行文件。"
            rm -rf "$tmpdir"
            return 1
        fi
        mv -f "$found" /usr/bin/gost
    else
        echo -e "${Tip} 新包名下载失败，尝试旧版文件名..."
        old_url="https://github.com/ginuerzh/gost/releases/download/v${ct_new_ver}/gost-linux-${bit}-${ct_new_ver}.gz"
        if ! http_download "$old_url" "$tarball"; then
            echo -e "${Error} 下载 Gost 失败，请检查网络或架构。"
            rm -rf "$tmpdir"
            return 1
        fi
        if ! gzip -dc "$tarball" > /usr/bin/gost; then
            echo -e "${Error} 解压旧版 gzip 包失败。"
            rm -f /usr/bin/gost
            rm -rf "$tmpdir"
            return 1
        fi
    fi
    chmod 755 /usr/bin/gost
    rm -rf "$tmpdir"
    return 0
}

function Install_ct() {
    check_root
    check_sys || return
    echo -e "${Info} 识别到系统：${os_pretty}，包管理：${release}，架构：${bit}"
    Installation_dependency
    fetch_gost_version
    install_gost_binary || return
    ensure_gost_dir
    if [[ ! -f "$gost_conf_path" ]]; then
        generate_config_json
    fi
    write_gost_service
    enable_gost_service || true
    if [[ -x /usr/bin/gost ]]; then
        echo -e "${Info} Gost v${ct_new_ver}（${bit}）安装完成。"
    else
        echo -e "${Error} Gost 安装失败！"
    fi
}

function checknew() {
    if ! require_gost; then
        return
    fi
    local current_ver yn bak rule_count
    current_ver=$(gost -V 2>&1 | awk '{print $2}')
    echo "你的 gost 当前版本为: ${current_ver}"
    echo -e "${Tip} 更新只替换 /usr/bin/gost，不会改 /etc/gost 里的规则和 config.json。"
    read -r -p "是否重新下载覆盖更新？(y/n): " yn
    if [[ "$yn" != "y" && "$yn" != "Y" ]]; then
        return
    fi
    check_sys || return
    Installation_dependency
    fetch_gost_version
    # 先整目录备份，更新过程不删、不重写配置
    bak=$(mktemp -d /tmp/gost-conf-XXXXXX)
    if [[ -d /etc/gost ]]; then
        cp -a /etc/gost/. "$bak/"
    fi
    if ! install_gost_binary; then
        echo -e "${Error} 更新失败，原二进制和配置都未改动。"
        rm -rf "$bak"
        return
    fi
    write_gost_service
    # 若意外动过配置，从备份原样拷回（不重新生成 JSON）
    mkdir -p /etc/gost
    if [[ -n "$(ls -A "$bak" 2>/dev/null)" ]]; then
        cp -a "$bak/." /etc/gost/
    fi
    rm -rf "$bak"
    enable_gost_service || true
    rule_count=0
    if [[ -s "$raw_conf_path" ]]; then
        rule_count=$(sed '/^[[:space:]]*$/d' "$raw_conf_path" | wc -l)
    fi
    echo -e "${Info} 已更新为 Gost v${ct_new_ver}（${bit}）。"
    echo -e "${Info} 配置保持原样：${raw_conf_path} 与 ${gost_conf_path} 未重写，当前规则 ${rule_count} 条。"
}

function Uninstall_ct() {
    echo -e "${Tip} 卸载会同时清除程序、systemd 服务和全部配置（不可恢复）："
    echo -e "  - ${gost_conf_path}"
    echo -e "  - ${raw_conf_path}"
    echo -e "  - /etc/gost 整个目录"
    local confirm
    read -r -p "确认彻底卸载并删除配置？(y/n): " confirm
    if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
        echo -e "${Info} 已取消卸载，配置未改动。"
        return
    fi

    remove_gost_service
    rm -f /usr/bin/gost /usr/local/bin/gost

    # 正式配置
    rm -f "$gost_conf_path" "$raw_conf_path"
    rm -rf /etc/gost

    # 更新/安装过程留下的临时备份，避免卸完还能恢复出旧规则
    rm -rf /tmp/gost /tmp/gost-conf-* /tmp/gost-raw-* /tmp/gost-dl-* 2>/dev/null

    if [[ -e /etc/gost || -e "$gost_conf_path" || -e "$raw_conf_path" ]]; then
        echo -e "${Error} 配置仍有残留，请手动检查 /etc/gost"
        return
    fi
    echo -e "${Info} 已卸载：程序、服务、规则和配置均已清除。"
}

# 把目标地址拼成 gost URL 可用的 host:port（IPv6 加中括号）
function host_port() {
    local host=$1
    local port=$2
    if [[ "$host" == \[*\] ]]; then
        printf '%s:%s' "$host" "$port"
    elif [[ "$host" == *:* ]]; then
        printf '[%s]:%s' "$host" "$port"
    else
        printf '%s:%s' "$host" "$port"
    fi
}

function json_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    printf '%s' "$s"
}

function compact_rawconf() {
    [[ -f "$raw_conf_path" ]] || return 0
    local tmp
    tmp=$(mktemp /tmp/gost-raw-XXXXXX)
    sed '/^[[:space:]]*$/d' "$raw_conf_path" > "$tmp"
    mv -f "$tmp" "$raw_conf_path"
}

# 解析 rawconf 一行：类型/端口#地址#端口
function parse_raw_line() {
    local line=$1
    if [[ "$line" != */*#*#* ]]; then
        return 1
    fi
    rule_type="${line%%/*}"
    local rest="${line#*/}"
    rule_lport="${rest%%#*}"
    local rest2="${rest#*#}"
    rule_host="${rest2%%#*}"
    rule_rport="${rest2#*#}"
    if [[ -z "$rule_type" || -z "$rule_lport" || -z "$rule_host" || -z "$rule_rport" ]]; then
        return 1
    fi
    return 0
}

function generate_config_json() {
    ensure_gost_dir
    compact_rawconf

    local serve_nodes=()
    local chain_routes=()
    local dest node_json route lport_esc dest_esc
    local rule_type="" rule_lport="" rule_host="" rule_rport=""

    if [[ -f "$raw_conf_path" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ -z "${line//[[:space:]]/}" ]] && continue
            if ! parse_raw_line "$line"; then
                echo -e "${Error} 已跳过格式错误的规则: $line"
                continue
            fi
            dest=$(host_port "$rule_host" "$rule_rport")
            lport_esc=$(json_escape "$rule_lport")
            dest_esc=$(json_escape "$dest")

            case "$rule_type" in
                tcp)
                    node_json=$(printf '"tcp://:%s/%s"' "$lport_esc" "$dest_esc")
                    serve_nodes+=("$node_json")
                    ;;
                udp)
                    node_json=$(printf '"udp://:%s/%s"' "$lport_esc" "$dest_esc")
                    serve_nodes+=("$node_json")
                    ;;
                tcpudp|nonencrypt)
                    node_json=$(printf '"tcp://:%s/%s"' "$lport_esc" "$dest_esc")
                    serve_nodes+=("$node_json")
                    node_json=$(printf '"udp://:%s/%s"' "$lport_esc" "$dest_esc")
                    serve_nodes+=("$node_json")
                    ;;
                decrypt)
                    node_json=$(printf '"relay+tls://:%s/%s"' "$lport_esc" "$dest_esc")
                    serve_nodes+=("$node_json")
                    ;;
                encrypt)
                    route=$(printf '        {
            "Retries": 0,
            "ServeNodes": [
                "tcp://:%s",
                "udp://:%s"
            ],
            "ChainNodes": [
                "relay+tls://%s"
            ]
        }' "$lport_esc" "$lport_esc" "$dest_esc")
                    chain_routes+=("$route")
                    ;;
                *)
                    echo -e "${Error} 已跳过未知类型: $rule_type"
                    ;;
            esac
        done < "$raw_conf_path"
    fi

    {
        echo "{"
        echo "    \"Debug\": false,"
        echo "    \"Retries\": 0,"
        echo "    \"ServeNodes\": ["
        local i sn_len=${#serve_nodes[@]}
        for ((i = 0; i < sn_len; i++)); do
            if [[ $i -eq $((sn_len - 1)) ]]; then
                echo "        ${serve_nodes[$i]}"
            else
                echo "        ${serve_nodes[$i]},"
            fi
        done
        echo "    ],"
        echo "    \"Routes\": ["
        local rn_len=${#chain_routes[@]}
        for ((i = 0; i < rn_len; i++)); do
            if [[ $i -eq $((rn_len - 1)) ]]; then
                echo "${chain_routes[$i]}"
            else
                echo "${chain_routes[$i]},"
            fi
        done
        echo "    ]"
        echo "}"
    } > "$gost_conf_path"
}

function is_port() {
    [[ "$1" =~ ^[1-9][0-9]*$ ]] && [[ "$1" -le 65535 ]]
}

function listen_port_used() {
    local p=$1
    local line rule_type="" rule_lport="" rule_host="" rule_rport=""
    [[ -f "$raw_conf_path" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "${line//[[:space:]]/}" ]] && continue
        parse_raw_line "$line" || continue
        if [[ "$rule_lport" == "$p" ]]; then
            return 0
        fi
    done < "$raw_conf_path"
    return 1
}

# 从 ss/netstat 输出里判断某端口是否已在监听（避免 80 误伤 8080）
function _port_in_listen_list() {
    local port=$1
    local list=$2
    printf '%s\n' "$list" | awk -v p="$port" '
        {
            n = split($0, a, /:/)
            if (n >= 1 && a[n] == p) { found = 1; exit }
        }
        END { exit !found }
    '
}

function system_port_holders() {
    local port=$1
    local proto=$2
    if command -v ss >/dev/null 2>&1; then
        if [[ "$proto" == "tcp" ]]; then
            ss -lntH 2>/dev/null | awk '{print $4}'
        else
            ss -lnuH 2>/dev/null | awk '{print $4}'
        fi
    elif command -v netstat >/dev/null 2>&1; then
        if [[ "$proto" == "tcp" ]]; then
            netstat -lnt 2>/dev/null | awk 'NR>2 {print $4}'
        else
            netstat -lnu 2>/dev/null | awk 'NR>2 {print $4}'
        fi
    fi
}

function system_port_used() {
    local port=$1
    local proto=$2
    local list
    list=$(system_port_holders "$port" "$proto")
    [[ -z "$list" ]] && return 1
    _port_in_listen_list "$port" "$list"
}

# 静默判断端口是否已被脚本规则或系统占用
function listen_port_busy() {
    local port=$1
    local mode=$2
    if listen_port_used "$port"; then
        return 0
    fi
    case "$mode" in
        tcp)
            system_port_used "$port" "tcp" && return 0
            ;;
        udp)
            system_port_used "$port" "udp" && return 0
            ;;
        *)
            system_port_used "$port" "tcp" && return 0
            system_port_used "$port" "udp" && return 0
            ;;
    esac
    return 1
}

# 从指定端口起找下一个空闲口，到顶后从 1024 再绕一圈
function find_free_listen_port() {
    local start=$1
    local mode=$2
    local p=$start
    while [[ "$p" -le 65535 ]]; do
        if ! listen_port_busy "$p" "$mode"; then
            printf '%s' "$p"
            return 0
        fi
        p=$((p + 1))
    done
    p=1024
    while [[ "$p" -lt "$start" ]]; do
        if ! listen_port_busy "$p" "$mode"; then
            printf '%s' "$p"
            return 0
        fi
        p=$((p + 1))
    done
    return 1
}

function read_protocol() {
    echo -e "=========================================================="
    echo -e "请选择转发模式: "
    echo -e "  ${Green_font_prefix}[1] 纯 TCP 转发${Font_color_suffix} (推荐: VLESS, Trojan, SS 等协议)"
    echo -e "  ${Green_font_prefix}[2] 纯 UDP 转发${Font_color_suffix} (推荐: Hysteria2, WireGuard 等协议)"
    echo -e "  ${Green_font_prefix}[3] TCP+UDP 双转${Font_color_suffix} (不确定时使用)"
    echo -e "  ${Green_font_prefix}[4] 加密转发${Font_color_suffix} (本机明文进，relay+tls 加密后送到对端解密机)"
    echo -e "  ${Green_font_prefix}[5] 解密接收${Font_color_suffix} (本机接加密流量，解密后再转到目标)"
    echo -e "=========================================================="
    local numprotocol
    read -r -p "请输入序号 [1-5]: " numprotocol
    case "$numprotocol" in
        1) flag_a="tcp" ;;
        2) flag_a="udp" ;;
        3) flag_a="tcpudp" ;;
        4) flag_a="encrypt" ;;
        5) flag_a="decrypt" ;;
        *)
            echo -e "${Error} 输入错误，已取消。"
            return 1
            ;;
    esac
    return 0
}

# 冲突则自动改到下一个空闲端口，实际端口写入规则，菜单 8 可见
function read_listen_port() {
    local mode=$1
    local port="" wanted="" chosen=""
    listen_port_changed=""
    listen_port_wanted=""
    while true; do
        read -r -p "请输入 [本机监听端口] (例: 10126，直接回车取消): " port
        port=${port//[[:space:]]/}
        if [[ -z "$port" ]]; then
            echo -e "${Info} 已取消添加。"
            return 1
        fi
        if ! is_port "$port"; then
            echo -e "${Error} 本机监听端口无效，应为 1-65535，请重新输入。"
            continue
        fi
        wanted="$port"
        if ! listen_port_busy "$wanted" "$mode"; then
            flag_b="$wanted"
            listen_port_changed=""
            listen_port_wanted="$wanted"
            return 0
        fi
        chosen=$(find_free_listen_port "$wanted" "$mode")
        if [[ -z "$chosen" ]]; then
            echo -e "${Error} 从 ${wanted} 起找不到空闲端口，已取消添加。"
            return 1
        fi
        echo -e "${Tip} 端口 ${wanted} 已被占用，已自动改为 ${chosen}。"
        echo -e "${Tip} 以实际端口为准，可在菜单 8 查看。"
        if [[ "$mode" == "encrypt" || "$mode" == "decrypt" ]]; then
            echo -e "${Tip} 加解密对端请改用这个新端口：${chosen}"
        fi
        flag_b="$chosen"
        listen_port_changed="1"
        listen_port_wanted="$wanted"
        return 0
    done
}

function add_conf() {
    if ! require_gost; then
        return
    fi
    ensure_gost_dir
    flag_a=""
    if ! read_protocol; then
        return
    fi
    case "$flag_a" in
        encrypt)
            echo -e "${Tip} 加密机：本机听明文；目标填解密机 IP 和它的解密监听端口。"
            ;;
        decrypt)
            echo -e "${Tip} 解密机：本机听加密流量；目标填最终要转到的 IP 和端口。"
            ;;
    esac

    local flag_b="" flag_c flag_d
    if ! read_listen_port "$flag_a"; then
        return
    fi
    read -r -p "请输入 [目标域名或IP] (例: hk1-r.link-t7.com): " flag_c
    read -r -p "请输入 [目标端口] (例: 10126): " flag_d

    flag_c=${flag_c//[[:space:]]/}
    flag_d=${flag_d//[[:space:]]/}

    if ! is_port "$flag_d"; then
        echo -e "${Error} 目标端口无效，应为 1-65535。"
        return
    fi
    if [[ -z "$flag_c" || "$flag_c" == *"#"* || "$flag_c" == *"/"* ]]; then
        echo -e "${Error} 目标地址不能为空，且不能包含 # 或 /。"
        return
    fi

    printf '%s/%s#%s#%s\n' "$flag_a" "$flag_b" "$flag_c" "$flag_d" >> "$raw_conf_path"
    generate_config_json
    systemctl restart gost
    echo -e "\n${Info} 新节点添加成功，Gost 服务已重启生效！"
    if [[ -n "$listen_port_changed" ]]; then
        echo -e "${Tip} 本机实际监听端口是 ${flag_b}（你填的 ${listen_port_wanted} 冲突已自动更换），菜单 8 里能看到。"
    else
        echo -e "${Info} 本机监听端口：${flag_b}"
    fi
}

function show_all_conf() {
    echo -e "\n======================= 当前 GOST 转发规则 ======================="
    if [[ ! -s "$raw_conf_path" ]]; then
        echo -e "  [当前暂无任何配置]"
    else
        echo -e "${Tip} 本地端口是实际监听口；添加时若冲突，这里显示自动改过之后的端口。"
        printf " %-4s | %-12s | %-8s | %s\n" "序号" "转发类型" "本地端口" "目标地址:端口"
        echo -e "------------------------------------------------------------------"
        local i=1
        local line type_str
        local rule_type="" rule_lport="" rule_host="" rule_rport=""
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ -z "${line//[[:space:]]/}" ]] && continue
            if ! parse_raw_line "$line"; then
                printf " %-4s | %-21b | %-8s | %s\n" "[$i]" "\033[31m格式错误\033[0m" "-" "$line"
                ((i++))
                continue
            fi
            type_str=""
            case "$rule_type" in
                tcp) type_str="\033[36m纯 TCP\033[0m" ;;
                udp) type_str="\033[35m纯 UDP\033[0m" ;;
                tcpudp|nonencrypt) type_str="\033[33mTCP+UDP\033[0m" ;;
                encrypt) type_str="\033[32m加密转发\033[0m" ;;
                decrypt) type_str="\033[34m解密接收\033[0m" ;;
                *) type_str="\033[31m未知\033[0m" ;;
            esac
            printf " %-4s | %-21b | %-8s | %s:%s\n" "[$i]" "$type_str" "$rule_lport" "$rule_host" "$rule_rport"
            ((i++))
        done < "$raw_conf_path"
    fi
    echo -e "==================================================================\n"
}

function delete_conf() {
    if ! require_gost; then
        return
    fi
    show_all_conf
    if [[ ! -s "$raw_conf_path" ]]; then
        return
    fi
    local numdelete
    read -r -p "请输入要删除的规则序号 (输入 0 取消): " numdelete
    if ! [[ "$numdelete" =~ ^[0-9]+$ ]] || [[ "$numdelete" -le 0 ]]; then
        echo -e "${Info} 已取消删除。"
        return
    fi

    local i=0 lineno=0 target_line=0 line
    while IFS= read -r line || [[ -n "$line" ]]; do
        ((lineno++))
        [[ -z "${line//[[:space:]]/}" ]] && continue
        ((i++))
        if [[ "$i" -eq "$numdelete" ]]; then
            target_line=$lineno
            break
        fi
    done < "$raw_conf_path"

    if [[ "$target_line" -eq 0 ]]; then
        echo -e "${Error} 序号不存在。"
        return
    fi

    local confirm
    read -r -p "确认删除第 ${numdelete} 条规则？(y/n): " confirm
    if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
        echo -e "${Info} 已取消删除。"
        return
    fi

    sed -i "${target_line}d" "$raw_conf_path"
    compact_rawconf
    generate_config_json
    systemctl restart gost
    echo -e "${Info} 规则 ${numdelete} 已删除，服务已重启。"
}

function clear_all_conf() {
    if ! require_gost; then
        return
    fi
    ensure_gost_dir
    local confirm
    read -r -p "确定要清空所有规则吗？这不可恢复！(y/n): " confirm
    if [[ "$confirm" == "y" || "$confirm" == "Y" ]]; then
        : > "$raw_conf_path"
        generate_config_json
        systemctl restart gost
        echo -e "${Info} 已清空所有规则并重启服务。"
    fi
}

function Start_ct() {
    require_gost || return
    systemctl start gost && echo -e "${Info} Gost 已启动"
}

function Stop_ct() {
    require_gost || return
    systemctl stop gost && echo -e "${Info} Gost 已停止"
}

function Restart_ct() {
    require_gost || return
    systemctl restart gost && echo -e "${Info} Gost 已重启"
}

function show_menu() {
    clear
    echo -e "================================================================="
    echo -e "                  Gost 转发管理面板 (Pro Max)                    "
    echo -e "================================================================="
    echo -e " ${Green_font_prefix} 1.${Font_color_suffix} 安装 Gost          ${Green_font_prefix} 4.${Font_color_suffix} 启动 Gost         ${Green_font_prefix} 7.${Font_color_suffix} 新增转发节点"
    echo -e " ${Green_font_prefix} 2.${Font_color_suffix} 更新 Gost          ${Green_font_prefix} 5.${Font_color_suffix} 停止 Gost         ${Green_font_prefix} 8.${Font_color_suffix} 查看现有节点"
    echo -e " ${Red_font_prefix} 3.${Font_color_suffix} 卸载 Gost          ${Green_font_prefix} 6.${Font_color_suffix} 重启 Gost         ${Green_font_prefix} 9.${Font_color_suffix} 删除单个节点"
    echo -e "                                              ${Red_font_prefix}10.${Font_color_suffix} 清空所有节点 (慎用)"
    echo -e " "
    echo -e " ${Green_font_prefix} 0.${Font_color_suffix} 退出脚本"
    echo -e "================================================================="
}

check_root
while true; do
    show_menu
    read -r -p "请输入数字 [0-10]: " num
    case "$num" in
        1) Install_ct; pause_menu ;;
        2) checknew; pause_menu ;;
        3) Uninstall_ct; pause_menu ;;
        4) Start_ct; pause_menu ;;
        5) Stop_ct; pause_menu ;;
        6) Restart_ct; pause_menu ;;
        7) add_conf; pause_menu ;;
        8) show_all_conf; pause_menu ;;
        9) delete_conf; pause_menu ;;
        10) clear_all_conf; pause_menu ;;
        0) exit 0 ;;
        *) echo -e "${Error} 请输入正确数字"; pause_menu ;;
    esac
done
