#!/bin/bash

# ==============================================================================
# Shared function library for Hysteria2 (QUIC/UDP + optional Salamander OBFS)
# Author: @dna0120
# Version: 5.24.0
# Date: 2026-12-09
# Repository: https://github.com/dna0120/Freedom
# ==============================================================================

HY2_DIR="${HY2_DIR:-/root/hysteria}"
HY2_CONFIG_FILE="${HY2_CONFIG_FILE:-$HY2_DIR/hy2setup_cfg.init}"
HY2_CLIENTS_DIR="${HY2_CLIENTS_DIR:-$HY2_DIR/clients}"
HY2_SERVER_YAML="${HY2_SERVER_YAML:-/etc/hysteria/config.yaml}"
HY2_BIN="${HY2_BIN:-/usr/local/bin/hysteria}"
HY2_CERT_DIR="${HY2_CERT_DIR:-$HY2_DIR/certs}"
HY2_STATS_PORT="${HY2_STATS_PORT:-9999}"
HY2_SINGBOX_UP_MBPS="${HY2_SINGBOX_UP_MBPS:-}"
HY2_SINGBOX_DOWN_MBPS="${HY2_SINGBOX_DOWN_MBPS:-}"
HY2_SINGBOX_MTU="${HY2_SINGBOX_MTU:-1350}"
HY2_COMMON_VERSION="5.24.0"

_HY2_TEMP_FILES=()
_HY2_TEMP_REGISTRY="${HY2_DIR}/.hy2_temp_registry.$$"

_hy2_cleanup() {
    local f
    for f in "${_HY2_TEMP_FILES[@]}"; do
        [[ -f "$f" ]] && rm -f "$f"
    done
    if [[ -n "${_HY2_TEMP_REGISTRY:-}" && -f "$_HY2_TEMP_REGISTRY" && ! -L "$_HY2_TEMP_REGISTRY" ]]; then
        while IFS= read -r f; do
            [[ -n "$f" && -f "$f" ]] && rm -f "$f"
        done < "$_HY2_TEMP_REGISTRY"
        rm -f "$_HY2_TEMP_REGISTRY"
    fi
}

hy2_mktemp() {
    local dir="${1:-}" f
    if [[ -n "$dir" ]]; then
        mkdir -p "$dir" 2>/dev/null
        f=$(mktemp -p "$dir") || return 1
    else
        f=$(mktemp) || return 1
    fi
    _HY2_TEMP_FILES+=("$f")
    [[ -n "${_HY2_TEMP_REGISTRY:-}" ]] && printf '%s\n' "$f" >> "$_HY2_TEMP_REGISTRY" 2>/dev/null
    echo "$f"
}

if ! declare -f log >/dev/null 2>&1; then
    log()       { echo "[INFO] $1"; }
    log_warn()  { echo "[WARN] $1" >&2; }
    log_error() { echo "[ERROR] $1" >&2; }
    log_debug() { echo "[DEBUG] $1"; }
fi

hy2_is_installed() {
    [[ -x "$HY2_BIN" && -f "$HY2_SERVER_YAML" && -f "$HY2_CONFIG_FILE" ]]
}

hy2_ensure_dirs() {
    mkdir -p "$HY2_DIR" "$HY2_CLIENTS_DIR" "$HY2_CERT_DIR" "$(dirname "$HY2_SERVER_YAML")" || return 1
    chmod 700 "$HY2_DIR" "$HY2_CLIENTS_DIR" "$HY2_CERT_DIR" 2>/dev/null || true
}

hy2_acl_yaml_block() {
    if [[ "${HY2_ALLOW_PRIVATE:-0}" == "1" ]]; then
        cat <<'ACL'

acl:
  inline:
    - reject(198.18.0.0/15)
ACL
        return 0
    fi
    cat <<'ACL'

acl:
  inline:
    - reject(10.0.0.0/8)
    - reject(172.16.0.0/12)
    - reject(192.168.0.0/16)
    - reject(127.0.0.0/8)
    - reject(169.254.169.254/32)
    - reject(198.18.0.0/15)
    - reject(::1/128)
    - reject(fc00::/7)
ACL
}

if ! declare -f freedom_install_certbot_deploy_hook >/dev/null 2>&1; then
    freedom_install_certbot_deploy_hook() {
        local hook="/etc/letsencrypt/renewal-hooks/deploy/freedom.sh"
        mkdir -p "$(dirname "$hook")" 2>/dev/null || return 1
        cat > "$hook" <<'EOF'
#!/bin/bash
systemctl reload-or-restart xray 2>/dev/null || true
systemctl reload-or-restart hysteria-server 2>/dev/null || true
EOF
        chmod 755 "$hook" 2>/dev/null || return 1
    }
fi

hy2_valid_name() {
    local n="$1"
    [[ "$n" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
    (( ${#n} >= 1 && ${#n} <= 15 ))
}

hy2_urlencode() {
    local s="$1" out="" i c hex
    for (( i=0; i<${#s}; i++ )); do
        c="${s:i:1}"
        case "$c" in
            [a-zA-Z0-9._~-]) out+="$c" ;;
            *) printf -v hex '%%%02X' "'$c"; out+="$hex" ;;
        esac
    done
    printf '%s' "$out"
}

# Always emit a double-quoted scalar: an unquoted name like 01 is read back as
# a number, which silently breaks the userpass map and yields auth errors.
hy2_yaml_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '"%s"' "$s"
}

hy2_json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

hy2_random_udp_port() {
    echo $(( (RANDOM % 16384) + 49152 ))
}

hy2_udp_port_free() {
    local port="$1"
    [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] || return 1
    (( port <= 65535 )) || return 1
    if ss -lun 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"; then
        return 1
    fi
    return 0
}

hy2_pick_free_udp_port() {
    local p i
    for i in $(seq 1 40); do
        p="$(hy2_random_udp_port)"
        if hy2_udp_port_free "$p"; then
            echo "$p"
            return 0
        fi
    done
    return 1
}

hy2_get_public_ip() {
    local ip svc
    if [[ -n "${HY2_ENDPOINT:-}" ]]; then
        printf '%s\n' "$HY2_ENDPOINT"
        return 0
    fi
    for svc in \
        "https://api.ipify.org" \
        "https://ifconfig.me/ip" \
        "https://icanhazip.com"; do
        ip="$(curl -4 -fsS --max-time 8 "$svc" 2>/dev/null | tr -d '[:space:]')"
        [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { printf '%s\n' "$ip"; return 0; }
    done
    return 1
}

hy2_rand_password() {
    openssl rand -base64 18 2>/dev/null | tr -d '/+=' | head -c 22
    echo
}

hy2_generate_self_signed() {
    local cn="${1:-hysteria.local}"
    hy2_ensure_dirs || return 1
    # A SAN is required by modern TLS stacks; CN alone is no longer accepted.
    openssl req -x509 -newkey rsa:2048 -nodes -days 825 \
        -keyout "$HY2_CERT_DIR/server.key" \
        -out "$HY2_CERT_DIR/server.crt" \
        -subj "/CN=${cn}" \
        -addext "subjectAltName=DNS:${cn}" >/dev/null 2>&1 \
        || openssl req -x509 -newkey rsa:2048 -nodes -days 825 \
            -keyout "$HY2_CERT_DIR/server.key" \
            -out "$HY2_CERT_DIR/server.crt" \
            -subj "/CN=${cn}" >/dev/null 2>&1 \
        || return 1
    chmod 600 "$HY2_CERT_DIR/server.key" "$HY2_CERT_DIR/server.crt"
    HY2_TLS_CERT="$HY2_CERT_DIR/server.crt"
    HY2_TLS_KEY="$HY2_CERT_DIR/server.key"
}

# Certificate fingerprint for pinning. Clients that refuse to trust a
# self-signed certificate (most iOS apps) accept it when it is pinned.
hy2_cert_fingerprint() {
    local cert="${1:-${HY2_TLS_CERT:-}}" out
    [[ -f "$cert" ]] || return 1
    out="$(openssl x509 -in "$cert" -noout -fingerprint -sha256 2>/dev/null)" || return 1
    printf '%s' "${out#*=}"
}

hy2_issue_acme_or_self() {
    local domain="$1" email="${2:-admin@$1}"
    local live="/etc/letsencrypt/live/${domain}"
    hy2_ensure_dirs || return 1

    if [[ -z "$domain" ]]; then
        hy2_generate_self_signed "hysteria.local" || return 1
        HY2_INSECURE=1
        HY2_SNI="hysteria.local"
        return 0
    fi

    if [[ -f "$live/fullchain.pem" && -f "$live/privkey.pem" ]]; then
        HY2_TLS_CERT="$live/fullchain.pem"
        HY2_TLS_KEY="$live/privkey.pem"
        HY2_INSECURE=0
        HY2_SNI="$domain"
        HY2_DOMAIN="$domain"
        return 0
    fi

    if ! command -v certbot >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq certbot >/dev/null 2>&1 || true
    fi
    if command -v certbot >/dev/null 2>&1; then
        log "Requesting Let's Encrypt cert for Hysteria domain $domain..."
        if certbot certonly --standalone --non-interactive --agree-tos \
            --register-unsafely-without-email \
            --deploy-hook "systemctl reload-or-restart hysteria-server" \
            -d "$domain" >/dev/null 2>&1 \
            || certbot certonly --standalone --non-interactive --agree-tos \
                --deploy-hook "systemctl reload-or-restart hysteria-server" \
                -m "$email" -d "$domain" >/dev/null 2>&1; then
            if [[ -f "$live/fullchain.pem" && -f "$live/privkey.pem" ]]; then
                HY2_TLS_CERT="$live/fullchain.pem"
                HY2_TLS_KEY="$live/privkey.pem"
                HY2_INSECURE=0
                HY2_SNI="$domain"
                HY2_DOMAIN="$domain"
                freedom_install_certbot_deploy_hook || true
                return 0
            fi
        fi
        log_warn "ACME failed for $domain — using self-signed (client needs insecure=1)."
    fi
    hy2_generate_self_signed "$domain" || return 1
    HY2_INSECURE=1
    HY2_SNI="$domain"
    HY2_DOMAIN="$domain"
}

hy2_save_config() {
    hy2_ensure_dirs || return 1
    local tmp
    tmp="$(hy2_mktemp "$HY2_DIR")" || return 1
    cat > "$tmp" <<EOF
export HY2_PORT=${HY2_PORT}
export HY2_DOMAIN='${HY2_DOMAIN:-}'
export HY2_SNI='${HY2_SNI:-}'
export HY2_TLS_CERT='${HY2_TLS_CERT}'
export HY2_TLS_KEY='${HY2_TLS_KEY}'
export HY2_INSECURE=${HY2_INSECURE:-1}
export HY2_OBFS='${HY2_OBFS:-}'
export HY2_MASQUERADE='${HY2_MASQUERADE:-https://www.microsoft.com/}'
export HY2_ENDPOINT='${HY2_ENDPOINT:-}'
export HY2_ALLOW_PRIVATE=${HY2_ALLOW_PRIVATE:-0}
export HY2_SERVER_UP_MBPS=${HY2_SERVER_UP_MBPS:-0}
export HY2_SERVER_DOWN_MBPS=${HY2_SERVER_DOWN_MBPS:-0}
export HY2_STATS_PORT=${HY2_STATS_PORT:-9999}
export HY2_STATS_SECRET='${HY2_STATS_SECRET:-}'
EOF
    chmod 600 "$tmp"
    mv -f "$tmp" "$HY2_CONFIG_FILE"
}

hy2_load_config() {
    [[ -f "$HY2_CONFIG_FILE" ]] || return 1
    # shellcheck source=/dev/null
    source "$HY2_CONFIG_FILE"
    : "${HY2_PORT:=}" "${HY2_DOMAIN:=}" "${HY2_SNI:=}"
    : "${HY2_TLS_CERT:=}" "${HY2_TLS_KEY:=}" "${HY2_INSECURE:=1}"
    : "${HY2_OBFS:=}" "${HY2_MASQUERADE:=https://www.microsoft.com/}" "${HY2_ENDPOINT:=}"
    : "${HY2_ALLOW_PRIVATE:=0}"
    : "${HY2_SERVER_UP_MBPS:=0}" "${HY2_SERVER_DOWN_MBPS:=0}"
    : "${HY2_STATS_PORT:=9999}" "${HY2_STATS_SECRET:=}"
}

hy2_default_singbox_up() {
    if [[ "${HY2_SINGBOX_UP_MBPS:-}" =~ ^[1-9][0-9]*$ ]]; then
        printf '%s\n' "$HY2_SINGBOX_UP_MBPS"
    elif [[ "${HY2_SERVER_DOWN_MBPS:-0}" =~ ^[1-9][0-9]*$ ]]; then
        printf '%s\n' "$HY2_SERVER_DOWN_MBPS"
    else
        printf '30\n'
    fi
}

hy2_default_singbox_down() {
    if [[ "${HY2_SINGBOX_DOWN_MBPS:-}" =~ ^[1-9][0-9]*$ ]]; then
        printf '%s\n' "$HY2_SINGBOX_DOWN_MBPS"
    elif [[ "${HY2_SERVER_UP_MBPS:-0}" =~ ^[1-9][0-9]*$ ]]; then
        printf '%s\n' "$HY2_SERVER_UP_MBPS"
    else
        printf '80\n'
    fi
}

# In Hysteria2 server config, bandwidth.up caps client download and bandwidth.down
# caps client upload. Omitted when both are 0 (unlimited).
hy2_bandwidth_yaml_block() {
    local sup="${HY2_SERVER_UP_MBPS:-0}" sdown="${HY2_SERVER_DOWN_MBPS:-0}"
    local has_up=0 has_down=0
    [[ "$sup" =~ ^[1-9][0-9]*$ ]] && has_up=1
    [[ "$sdown" =~ ^[1-9][0-9]*$ ]] && has_down=1
    (( has_up == 0 && has_down == 0 )) && return 0
    printf '\nbandwidth:\n'
    [[ "$has_up" -eq 1 ]] && printf '  up: %s mbps\n' "$sup"
    [[ "$has_down" -eq 1 ]] && printf '  down: %s mbps\n' "$sdown"
    return 0
}

hy2_tune_udp_buffers() {
    local target=16777216 conf="/etc/sysctl.d/99-hysteria2.conf" k cur tmp
    local desired
    desired=$(cat <<EOF
net.core.rmem_max = ${target}
net.core.wmem_max = ${target}
EOF
)
    if [[ -d /etc/sysctl.d && -w /etc/sysctl.d ]]; then
        if [[ ! -f "$conf" ]] || [[ "$(cat "$conf" 2>/dev/null || true)" != "$desired" ]]; then
            tmp="$(hy2_mktemp /etc/sysctl.d)" || true
            if [[ -n "${tmp:-}" ]]; then
                printf '%s\n' "$desired" > "$tmp"
                chmod 644 "$tmp"
                mv -f "$tmp" "$conf"
            fi
        fi
    fi
    command -v sysctl >/dev/null 2>&1 || return 0
    for k in net.core.rmem_max net.core.wmem_max; do
        cur="$(sysctl -n "$k" 2>/dev/null || echo 0)"
        [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
        if (( cur < target )); then
            sysctl -w "${k}=${target}" >/dev/null 2>&1 || true
        fi
    done
    return 0
}

hy2_userpass_yaml() {
    local f name user pass
    shopt -s nullglob
    for f in "$HY2_CLIENTS_DIR"/*.meta; do
        name="$(basename "$f" .meta)"
        # shellcheck source=/dev/null
        source "$f"
        user="${HY2_CLIENT_USER:-$name}"
        pass="${HY2_CLIENT_PASS:-}"
        [[ -n "$pass" ]] || continue
        printf '    %s: %s\n' "$(hy2_yaml_escape "$user")" "$(hy2_yaml_escape "$pass")"
    done
    shopt -u nullglob
}

hy2_render_server_config() {
    hy2_ensure_dirs || return 1
    [[ -n "${HY2_PORT:-}" && -f "${HY2_TLS_CERT:-}" && -f "${HY2_TLS_KEY:-}" ]] || return 1
    local tmp users_block obfs_block
    users_block="$(hy2_userpass_yaml)"
    if [[ -z "$users_block" ]]; then
        # Keep auth section valid with a disabled placeholder until first client.
        users_block="    \"_bootstrap\": $(hy2_yaml_escape "$(hy2_rand_password | tr -d '\n')")"
    fi
    obfs_block=""
    if [[ -n "${HY2_OBFS:-}" ]]; then
        obfs_block=$(cat <<OBFS
obfs:
  type: salamander
  salamander:
    password: $(hy2_yaml_escape "$HY2_OBFS")
OBFS
)
    fi
    local acl_block bw_block stats_port
    acl_block="$(hy2_acl_yaml_block)"
    bw_block="$(hy2_bandwidth_yaml_block)"
    stats_port="${HY2_STATS_PORT:-9999}"
    [[ "$stats_port" =~ ^[1-9][0-9]{0,4}$ ]] && (( stats_port <= 65535 )) || stats_port=9999
    if [[ -z "${HY2_STATS_SECRET:-}" ]]; then
        HY2_STATS_SECRET="$(hy2_rand_password | tr -d '\n')"
        [[ -f "$HY2_CONFIG_FILE" ]] && hy2_save_config || true
    fi
    tmp="$(hy2_mktemp "$(dirname "$HY2_SERVER_YAML")")" || return 1
    cat > "$tmp" <<EOF
listen: :${HY2_PORT}

tls:
  cert: $(hy2_yaml_escape "$HY2_TLS_CERT")
  key: $(hy2_yaml_escape "$HY2_TLS_KEY")

auth:
  type: userpass
  userpass:
${users_block}

${obfs_block}
${acl_block}
${bw_block}

trafficStats:
  listen: 127.0.0.1:${stats_port}
  secret: $(hy2_yaml_escape "$HY2_STATS_SECRET")

masquerade:
  type: proxy
  proxy:
    url: $(hy2_yaml_escape "$HY2_MASQUERADE")
    rewriteHost: true
EOF
    chmod 600 "$tmp"
    mv -f "$tmp" "$HY2_SERVER_YAML"
    chmod 600 "$HY2_SERVER_YAML"
}

hy2_apply_config() {
    hy2_render_server_config || return 1
    hy2_tune_udp_buffers || true
    if [[ "${HY2_ALLOW_PRIVATE:-0}" != "1" ]]; then
        log "Hysteria2 ACL: blocking private/loopback/link-local egress (set HY2_ALLOW_PRIVATE=1 to allow LAN)."
    fi
    if systemctl list-unit-files hysteria-server.service >/dev/null 2>&1; then
        systemctl enable hysteria-server.service >/dev/null 2>&1 || true
        systemctl restart hysteria-server.service || return 1
    elif [[ -x "$HY2_BIN" ]]; then
        log_warn "hysteria-server.service missing — binary present at $HY2_BIN"
        return 1
    fi
    return 0
}

hy2_share_link() {
    local name="$1" user="$2" pass="$3"
    local host sni insecure enc_name enc_obfs fp query
    host="$(hy2_get_public_ip 2>/dev/null || true)"
    [[ -n "$host" ]] || host="${HY2_ENDPOINT:-127.0.0.1}"
    if [[ -n "${HY2_DOMAIN:-}" && "${HY2_INSECURE:-1}" == "0" ]]; then
        host="$HY2_DOMAIN"
    fi
    sni="${HY2_SNI:-$host}"
    insecure="${HY2_INSECURE:-1}"
    enc_name="$(hy2_urlencode "$name")"
    query="insecure=${insecure}&sni=$(hy2_urlencode "$sni")"
    if [[ "$insecure" == "1" ]]; then
        fp="$(hy2_cert_fingerprint 2>/dev/null || true)"
        [[ -n "$fp" ]] && query+="&pinSHA256=$(hy2_urlencode "$fp")"
    fi
    if [[ -n "${HY2_OBFS:-}" ]]; then
        enc_obfs="$(hy2_urlencode "$HY2_OBFS")"
        query+="&obfs=salamander&obfs-password=${enc_obfs}"
    fi
    printf 'hysteria2://%s:%s@%s:%s/?%s#%s\n' \
        "$(hy2_urlencode "$user")" "$(hy2_urlencode "$pass")" \
        "$host" "$HY2_PORT" "$query" "$enc_name"
}

hy2_write_client_files() {
    local name="$1" user="$2" pass="$3"
    local host link tmp
    host="$(hy2_get_public_ip 2>/dev/null || true)"
    [[ -n "$host" ]] || host="${HY2_ENDPOINT:-127.0.0.1}"
    [[ -n "${HY2_DOMAIN:-}" && "${HY2_INSECURE:-1}" == "0" ]] && host="$HY2_DOMAIN"
    link="$(hy2_share_link "$name" "$user" "$pass")"
    printf 'HY2_CLIENT_NAME=%s\nHY2_CLIENT_USER=%s\nHY2_CLIENT_PASS=%s\n' \
        "$name" "$user" "$pass" > "$HY2_CLIENTS_DIR/${name}.meta"
    chmod 600 "$HY2_CLIENTS_DIR/${name}.meta"
    local insecure_yaml="false" fp=""
    if [[ "${HY2_INSECURE:-1}" == "1" ]]; then
        insecure_yaml="true"
        fp="$(hy2_cert_fingerprint 2>/dev/null || true)"
    fi
    tmp="$(hy2_mktemp "$HY2_CLIENTS_DIR")" || return 1
    cat > "$tmp" <<EOF
server: $(hy2_yaml_escape "${host}:${HY2_PORT}")
auth: $(hy2_yaml_escape "${user}:${pass}")
tls:
  sni: $(hy2_yaml_escape "$HY2_SNI")
  insecure: ${insecure_yaml}
EOF
    if [[ -n "$fp" ]]; then
        printf '  pinSHA256: %s\n' "$(hy2_yaml_escape "$fp")" >> "$tmp"
    fi
    if [[ -n "${HY2_OBFS:-}" ]]; then
        cat >> "$tmp" <<EOF
obfs:
  type: salamander
  salamander:
    password: $(hy2_yaml_escape "$HY2_OBFS")
EOF
    fi
    chmod 600 "$tmp"
    mv -f "$tmp" "$HY2_CLIENTS_DIR/${name}.yaml"
    printf '%s\n' "$link" > "$HY2_CLIENTS_DIR/${name}.url"
    chmod 600 "$HY2_CLIENTS_DIR/${name}.url"
    hy2_write_singbox_client_file "$name" "$user" "$pass" >/dev/null || true
    printf '%s\n' "$link"
}

hy2_write_singbox_client_file() {
    local name="$1" user="$2" pass="$3"
    local up_mbps="${4:-$(hy2_default_singbox_up)}"
    local down_mbps="${5:-$(hy2_default_singbox_down)}"
    local mtu="${6:-${HY2_SINGBOX_MTU:-1350}}"
    local host sni insecure_json obfs_block tmp out_file

    [[ "$up_mbps" =~ ^[1-9][0-9]*$ ]] || { log_error "Invalid upload bandwidth (Mbps): $up_mbps"; return 1; }
    [[ "$down_mbps" =~ ^[1-9][0-9]*$ ]] || { log_error "Invalid download bandwidth (Mbps): $down_mbps"; return 1; }
    [[ "$mtu" =~ ^[0-9]+$ ]] && (( mtu >= 1280 && mtu <= 1500 )) || { log_error "Invalid sing-box MTU (1280-1500): $mtu"; return 1; }

    host="$(hy2_get_public_ip 2>/dev/null || true)"
    [[ -n "$host" ]] || host="${HY2_ENDPOINT:-127.0.0.1}"
    [[ -n "${HY2_DOMAIN:-}" && "${HY2_INSECURE:-1}" == "0" ]] && host="$HY2_DOMAIN"
    sni="${HY2_SNI:-$host}"
    if [[ "${HY2_INSECURE:-1}" == "1" ]]; then
        insecure_json="true"
    else
        insecure_json="false"
    fi

    obfs_block=""
    if [[ -n "${HY2_OBFS:-}" ]]; then
        obfs_block=$(cat <<EOF
      "obfs": {
        "type": "salamander",
        "password": "$(hy2_json_escape "$HY2_OBFS")"
      },
EOF
)
        obfs_block+=$'\n'
    fi

    out_file="$HY2_CLIENTS_DIR/${name}-singbox.json"
    tmp="$(hy2_mktemp "$HY2_CLIENTS_DIR")" || return 1
    cat > "$tmp" <<EOF
{
  "log": {
    "level": "warn",
    "timestamp": true
  },
  "dns": {
    "servers": [
      {
        "tag": "remote",
        "type": "https",
        "server": "1.1.1.1",
        "path": "/dns-query",
        "detour": "proxy"
      },
      {
        "tag": "fakeip",
        "type": "fakeip",
        "inet4_range": "198.18.0.0/15"
      }
    ],
    "rules": [
      {
        "query_type": [
          "A",
          "AAAA"
        ],
        "server": "fakeip"
      }
    ],
    "final": "remote",
    "strategy": "ipv4_only"
  },
  "inbounds": [
    {
      "type": "tun",
      "tag": "tun-in",
      "address": [
        "172.19.0.1/30"
      ],
      "mtu": ${mtu},
      "auto_route": true,
      "strict_route": true,
      "stack": "gvisor"
    }
  ],
  "outbounds": [
    {
      "type": "hysteria2",
      "tag": "proxy",
      "server": "$(hy2_json_escape "$host")",
      "server_port": ${HY2_PORT},
      "up_mbps": ${up_mbps},
      "down_mbps": ${down_mbps},
      "password": "$(hy2_json_escape "${user}:${pass}")",
${obfs_block}      "tls": {
        "enabled": true,
        "server_name": "$(hy2_json_escape "$sni")",
        "insecure": ${insecure_json}
      }
    },
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "rules": [
      {
        "action": "sniff",
        "timeout": "300ms"
      },
      {
        "protocol": "dns",
        "action": "hijack-dns"
      },
      {
        "protocol": "quic",
        "action": "reject"
      },
      {
        "network": "udp",
        "port": 443,
        "action": "reject"
      },
      {
        "ip_is_private": true,
        "outbound": "direct"
      }
    ],
    "final": "proxy",
    "auto_detect_interface": true
  },
  "experimental": {
    "cache_file": {
      "enabled": true,
      "store_fakeip": true
    }
  }
}
EOF
    chmod 600 "$tmp"
    mv -f "$tmp" "$out_file"
}

hy2_export_singbox() {
    local name="$1"
    local up_mbps="${2:-}"
    local down_mbps="${3:-}"
    local mtu="${4:-${HY2_SINGBOX_MTU:-1350}}"
    local user pass
    hy2_valid_name "$name" || { log_error "Invalid client name"; return 1; }
    hy2_client_exists "$name" || { log_error "Client '$name' not found"; return 1; }
    hy2_load_config || { log_error "Hysteria2 is not configured"; return 1; }
    [[ -n "$up_mbps" ]] || up_mbps="$(hy2_default_singbox_up)"
    [[ -n "$down_mbps" ]] || down_mbps="$(hy2_default_singbox_down)"
    # shellcheck source=/dev/null
    source "$HY2_CLIENTS_DIR/${name}.meta"
    user="${HY2_CLIENT_USER:-$name}"
    pass="${HY2_CLIENT_PASS:-}"
    [[ -n "$pass" ]] || { log_error "Missing credentials for client '$name'"; return 1; }
    hy2_write_singbox_client_file "$name" "$user" "$pass" "$up_mbps" "$down_mbps" "$mtu" || return 1
    printf '%s\n' "$HY2_CLIENTS_DIR/${name}-singbox.json"
}

hy2_set_bandwidth() {
    local client_up="${1:-}" client_down="${2:-}"
    if [[ -n "$client_up" && ! "$client_up" =~ ^[0-9]+$ ]]; then
        log_error "Invalid client upload cap (Mbps, 0=unlimited): $client_up"
        return 1
    fi
    if [[ -n "$client_down" && ! "$client_down" =~ ^[0-9]+$ ]]; then
        log_error "Invalid client download cap (Mbps, 0=unlimited): $client_down"
        return 1
    fi
    hy2_load_config || { log_error "Hysteria2 is not configured"; return 1; }
    [[ -n "$client_down" ]] && HY2_SERVER_UP_MBPS=$((10#$client_down))
    [[ -n "$client_up" ]] && HY2_SERVER_DOWN_MBPS=$((10#$client_up))
    hy2_save_config || return 1
    hy2_apply_config || return 1
    hy2_refresh_client_files >/dev/null || true
    return 0
}

hy2_client_exists() {
    [[ -f "$HY2_CLIENTS_DIR/${1}.meta" ]]
}

# Port, SNI or obfs changes invalidate every issued profile, so rewrite them.
hy2_refresh_client_files() {
    local f name user pass count=0
    shopt -s nullglob
    for f in "$HY2_CLIENTS_DIR"/*.meta; do
        name="$(basename "$f" .meta)"
        # shellcheck source=/dev/null
        source "$f"
        user="${HY2_CLIENT_USER:-$name}"
        pass="${HY2_CLIENT_PASS:-}"
        [[ -n "$pass" ]] || continue
        hy2_write_client_files "$name" "$user" "$pass" >/dev/null || continue
        if command -v qrencode >/dev/null 2>&1; then
            qrencode -t png -o "$HY2_CLIENTS_DIR/${name}.png" \
                < "$HY2_CLIENTS_DIR/${name}.url" 2>/dev/null || true
        fi
        count=$((count + 1))
    done
    shopt -u nullglob
    [[ "$count" -gt 0 ]] && log "Refreshed $count Hysteria2 client profile(s)."
    return 0
}

hy2_add_client() {
    local name="$1" user pass
    hy2_valid_name "$name" || { log_error "Invalid client name"; return 1; }
    hy2_client_exists "$name" && { log_error "Client '$name' already exists"; return 1; }
    hy2_load_config || { log_error "Hysteria2 is not configured"; return 1; }
    user="$name"
    pass="$(hy2_rand_password | tr -d '\n')"
    [[ -n "$pass" ]] || { log_error "Password generation failed"; return 1; }
    hy2_write_client_files "$name" "$user" "$pass" >/dev/null || return 1
    hy2_apply_config || return 1
    hy2_share_link "$name" "$user" "$pass"
}

hy2_remove_client() {
    local name="$1"
    hy2_client_exists "$name" || { log_error "Client '$name' not found"; return 1; }
    rm -f "$HY2_CLIENTS_DIR/${name}.meta" \
          "$HY2_CLIENTS_DIR/${name}.yaml" \
          "$HY2_CLIENTS_DIR/${name}-singbox.json" \
          "$HY2_CLIENTS_DIR/${name}.url" \
          "$HY2_CLIENTS_DIR/${name}.png"
    hy2_load_config || return 1
    hy2_apply_config
}

hy2_list_clients() {
    local f name user
    shopt -s nullglob
    for f in "$HY2_CLIENTS_DIR"/*.meta; do
        name="$(basename "$f" .meta)"
        # shellcheck source=/dev/null
        source "$f"
        user="${HY2_CLIENT_USER:-$name}"
        printf '%s\t%s\n' "$name" "$user"
    done
    shopt -u nullglob
}

hy2_maybe_open_ufw() {
    command -v ufw >/dev/null 2>&1 || return 0
    ufw status 2>/dev/null | grep -qi 'Status: active' || return 0
    ufw allow "${HY2_PORT}/udp" comment "Hysteria2 QUIC" >/dev/null 2>&1 || true
}

hy2_maybe_close_ufw() {
    command -v ufw >/dev/null 2>&1 || return 0
    [[ -n "${HY2_PORT:-}" ]] && ufw delete allow "${HY2_PORT}/udp" >/dev/null 2>&1 || true
}

_hy2_status_metrics() {
    local stats_port="${HY2_STATS_PORT:-9999}"
    local stats_secret="${HY2_STATS_SECRET:-}"
    local api_active=0 obfs_enabled=0
    local clients_tmp traffic_tmp online_tmp journal_tmp

    [[ -n "${HY2_OBFS:-}" ]] && obfs_enabled=1

    clients_tmp="$(hy2_mktemp)" || return 1
    traffic_tmp="$(hy2_mktemp)" || return 1
    online_tmp="$(hy2_mktemp)" || return 1
    journal_tmp="$(hy2_mktemp)" || return 1
    : > "$clients_tmp"
    : > "$traffic_tmp"
    : > "$online_tmp"
    : > "$journal_tmp"

    hy2_list_clients > "$clients_tmp"

    if systemctl is-active --quiet hysteria-server 2>/dev/null && command -v ss >/dev/null 2>&1; then
        if ss -lnt 2>/dev/null | grep -qE "127\.0\.0\.1:${stats_port}[[:space:]]"; then
            api_active=1
        fi
    fi

    if [[ -z "$stats_secret" && -r "$HY2_SERVER_YAML" ]]; then
        stats_secret="$(awk '/^trafficStats:/{f=1;next} f && /^[[:space:]]+secret:/{sub(/^[[:space:]]+secret:[[:space:]]*/,""); gsub(/^"|"$|\r/,""); print; exit} f && /^[^[:space:]]/{f=0}' "$HY2_SERVER_YAML" 2>/dev/null || true)"
    fi

    if [[ "$api_active" -eq 1 ]] && command -v curl >/dev/null 2>&1; then
        curl -fsS --max-time 2 -H "Authorization: ${stats_secret}" "http://127.0.0.1:${stats_port}/traffic" > "$traffic_tmp" 2>/dev/null || true
        curl -fsS --max-time 2 -H "Authorization: ${stats_secret}" "http://127.0.0.1:${stats_port}/online" > "$online_tmp" 2>/dev/null || true
    fi

    if command -v journalctl >/dev/null 2>&1; then
        journalctl -u hysteria-server -n 2000 --output=short-unix --no-pager > "$journal_tmp" 2>/dev/null || true
    fi

    if command -v python3 >/dev/null 2>&1; then
        python3 - "$api_active" "$obfs_enabled" "$clients_tmp" "$traffic_tmp" "$online_tmp" "$journal_tmp" <<'PY'
import json
import re
import sys
import time
from pathlib import Path

def read_text_file(p: str) -> str:
    path = Path(p)
    return path.read_text(encoding="utf-8", errors="ignore") if path.is_file() else ""

api_active = sys.argv[1] == "1"
obfs_enabled = sys.argv[2] == "1"
clients_raw = read_text_file(sys.argv[3])
traffic_raw = read_text_file(sys.argv[4])
online_raw = read_text_file(sys.argv[5])
journal_raw = read_text_file(sys.argv[6])

def fmt_bytes(n: int) -> str:
    val = float(max(0, n))
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if val < 1024.0 or unit == "TB":
            return f"{int(val)} B" if unit == "B" else f"{val:.1f} {unit}"
        val /= 1024.0
    return f"{n} B"

def fmt_ago(ts: float, now: float) -> str:
    if ts <= 0:
        return "never"
    diff = max(0, int(now - ts))
    if diff < 60:
        return f"{diff}s ago"
    if diff < 3600:
        return f"{diff // 60}m ago"
    if diff < 86400:
        h = diff // 3600
        m = (diff % 3600) // 60
        return f"{h}h {m}m ago"
    d = diff // 86400
    h = (diff % 86400) // 3600
    return f"{d}d {h}h ago"

def strip_port(addr: str) -> str:
    addr = addr.strip()
    if addr.startswith("["):
        addr = addr.rsplit("]:", 1)[0].lstrip("[")
    else:
        parts = addr.rsplit(":", 1)
        if len(parts) == 2 and parts[1].isdigit():
            addr = parts[0]
    if addr.startswith("::ffff:"):
        addr = addr[7:]
    return addr

clients = []
for line in clients_raw.splitlines():
    if not line.strip():
        continue
    parts = line.split("\t")
    name = parts[0]
    user = parts[1] if len(parts) > 1 and parts[1] else name
    clients.append({"name": name, "user": user})

traffic_map = {}
if traffic_raw.strip():
    try:
        tdata = json.loads(traffic_raw)
        if isinstance(tdata, dict):
            traffic_map = tdata
    except Exception:
        pass

online_map = {}
if online_raw.strip():
    try:
        odata = json.loads(online_raw)
        if isinstance(odata, dict):
            online_map = odata
    except Exception:
        pass

last_ip = {}
last_ts = {}
active_addrs = {}
j_re = re.compile(r"^(\d+(?:\.\d+)?)\s+\S+\s+hysteria\[\d+\]:\s*(.*)$")
for line in journal_raw.splitlines():
    m = j_re.match(line.strip())
    if not m:
        continue
    ts = float(m.group(1))
    msg = m.group(2)
    if "server up and running" in msg:
        active_addrs.clear()
        continue
    bidx = msg.find("{")
    if bidx == -1:
        continue
    try:
        obj = json.loads(msg[bidx:])
    except Exception:
        continue
    if not isinstance(obj, dict) or "id" not in obj:
        continue
    uid = str(obj["id"])
    addr = str(obj.get("addr", "") or "")
    ip = strip_port(addr) if addr else ""
    if ip and ts >= last_ts.get(uid, 0.0):
        last_ts[uid] = ts
        last_ip[uid] = ip
    if "client connected" in msg and addr:
        active_addrs.setdefault(uid, {})[addr] = ip
    elif "client disconnected" in msg and addr:
        active_addrs.get(uid, {}).pop(addr, None)

proto_label = "Hysteria2+Salamander" if obfs_enabled else "Hysteria2"
now = time.time()
online_users = 0
total_sessions = 0
rows = []

for c in clients:
    cname = c["name"]
    uid = c["user"]
    if api_active:
        sess = int(online_map.get(uid, 0) or 0)
        is_online = sess > 0
        if not is_online:
            active_addrs.pop(uid, None)
    else:
        sess = len(active_addrs.get(uid, {}))
        is_online = sess > 0

    if is_online:
        online_users += 1
        total_sessions += sess

    oips = list(dict.fromkeys(ip for ip in active_addrs.get(uid, {}).values() if ip))
    if is_online and oips:
        ip_disp = ", ".join(oips[:3]) + (f" (+{len(oips)-3})" if len(oips) > 3 else "")
    elif uid in last_ip:
        ip_disp = f"{last_ip[uid]} (last)"
    else:
        ip_disp = "-"

    ts_val = last_ts.get(uid, 0.0)
    if api_active:
        tentry = traffic_map.get(uid) or {}
        up_b = int(tentry.get("tx", 0) or 0)
        dn_b = int(tentry.get("rx", 0) or 0)
        traf_disp = f"{fmt_bytes(up_b)} / {fmt_bytes(dn_b)}"
    else:
        traf_disp = "n/a"

    rows.append((
        cname,
        proto_label,
        "YES" if is_online else "no",
        str(sess),
        ip_disp,
        fmt_ago(ts_val, now),
        traf_disp,
    ))

print(f"Clients: {len(clients)} (Online: {online_users}, Active sessions: {total_sessions})")
if api_active:
    tot_up = sum(int((v or {}).get("tx", 0) or 0) for v in traffic_map.values() if isinstance(v, dict))
    tot_dn = sum(int((v or {}).get("rx", 0) or 0) for v in traffic_map.values() if isinstance(v, dict))
    print(f"Traffic (since restart): UP {fmt_bytes(tot_up)} / DOWN {fmt_bytes(tot_dn)}")
else:
    print("Stats API: inactive (run reconfigure or --update to enable per-client traffic & online stats)")

if rows:
    print("")
    headers = ("CLIENT", "PROTO", "ONLINE", "SESSIONS", "IP(S)", "LAST SEEN", "TRAFFIC (UP / DOWN)")
    widths = [max(len(h), *(len(r[i]) for r in rows)) for i, h in enumerate(headers)]
    fmt = "  ".join(f"{{:<{w}}}" for w in widths)
    print(fmt.format(*headers))
    print("  ".join("-" * w for w in widths))
    for r in rows:
        print(fmt.format(*r))
PY
    else
        local n
        n="$(sed '/^$/d' "$clients_tmp" | wc -l | tr -d ' ')"
        echo "Clients: ${n}"
        [[ -s "$clients_tmp" ]] && cat "$clients_tmp"
    fi
}

hy2_status() {
    local stats_port="${HY2_STATS_PORT:-9999}"
    local since=""
    echo "Hysteria binary: ${HY2_BIN} $( [[ -x $HY2_BIN ]] && echo OK || echo MISSING )"
    if systemctl is-active --quiet hysteria-server 2>/dev/null; then
        since="$(systemctl show -p ActiveEnterTimestamp --value hysteria-server 2>/dev/null || true)"
        if [[ -n "$since" ]]; then
            echo "Service: running (since ${since})"
        else
            echo "Service: running"
        fi
    else
        echo "Service: NOT running"
    fi
    if hy2_load_config; then
        stats_port="${HY2_STATS_PORT:-9999}"
        echo "UDP port: ${HY2_PORT}"
        echo "SNI: ${HY2_SNI}"
        echo "Domain: ${HY2_DOMAIN:-none}"
        echo "Insecure TLS: ${HY2_INSECURE}"
        echo "Salamander OBFS: $( [[ -n ${HY2_OBFS:-} ]] && echo enabled || echo disabled )"
        if [[ "${HY2_SERVER_UP_MBPS:-0}" =~ ^[1-9][0-9]*$ || "${HY2_SERVER_DOWN_MBPS:-0}" =~ ^[1-9][0-9]*$ ]]; then
            local dl_disp="unlimited" ul_disp="unlimited"
            [[ "${HY2_SERVER_UP_MBPS:-0}" =~ ^[1-9][0-9]*$ ]] && dl_disp="${HY2_SERVER_UP_MBPS} Mbps"
            [[ "${HY2_SERVER_DOWN_MBPS:-0}" =~ ^[1-9][0-9]*$ ]] && ul_disp="${HY2_SERVER_DOWN_MBPS} Mbps"
            echo "Bandwidth cap: client DL ${dl_disp} / client UL ${ul_disp} (server up/down)"
        else
            echo "Bandwidth cap: unlimited"
        fi
        echo "Masquerade: ${HY2_MASQUERADE}"
        echo "TLS cert: ${HY2_TLS_CERT}"
        if [[ "${HY2_INSECURE:-1}" == "1" ]]; then
            echo "Cert pin (SHA256): $(hy2_cert_fingerprint 2>/dev/null || echo unavailable)"
        fi
    else
        echo "Config: not found ($HY2_CONFIG_FILE)"
    fi
    _hy2_status_metrics
    if command -v ss >/dev/null 2>&1 && [[ -n "${HY2_PORT:-}" ]]; then
        echo ""
        echo "Listening sockets:"
        ss -lun | grep -E ":${HY2_PORT}[[:space:]]" || true
        ss -lnt | grep -E "127\.0\.0\.1:${stats_port}[[:space:]]" || true
    fi
}
