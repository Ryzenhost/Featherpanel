#!/bin/bash
# =============================================================================
#  FeatherPanel - menu cài đặt tùy chỉnh
#    1) Cài đặt Panel (Docker, nhập cổng web, tạo tài khoản admin)
#    2) Cập nhật Panel
#    3) Cài Wings cho node (API cổng 8081)
#    4) Cloudflare Tunnel (dán token/lệnh, trỏ tới localhost:8080)
#    5) Gỡ cài đặt Panel
#    0) Thoát
#
#  Cách dùng: đặt install.sh cạnh docker-compose.yml rồi chạy:
#     sudo bash install.sh
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="/opt/featherpanel"
COMPOSE_SRC="${SCRIPT_DIR}/docker-compose.yml"
COMPOSE_FILE="${INSTALL_DIR}/docker-compose.yml"
ENV_FILE="${INSTALL_DIR}/.env"
DEFAULT_PANEL_PORT=8080
WINGS_API_PORT=8081
BACKEND_CONTAINER="featherpanel_backend"
WINGS_CONFIG="/etc/featherpanel/config.yml"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'
info() { echo -e "${BLUE}[*]${NC} $*"; }
ok()   { echo -e "${GREEN}[✓]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
err()  { echo -e "${RED}[✗]${NC} $*"; }

# ---------- kiểm tra môi trường ----------
require_root() {
	if [ "$(id -u)" -ne 0 ]; then
		err "Cần chạy bằng root: sudo bash install.sh"
		exit 1
	fi
}

require_tty() {
	if [ ! -t 0 ]; then
		err "Hãy chạy trực tiếp trong terminal (không dùng pipe)."
		exit 1
	fi
}

require_debian_like() {
	# shellcheck disable=SC1091
	. /etc/os-release 2>/dev/null
	case "${ID:-}${ID_LIKE:-}" in
	*debian* | *ubuntu*) return 0 ;;
	esac
	err "Script chỉ hỗ trợ Debian/Ubuntu."
	return 1
}

confirm() {
	local ans
	read -r -p "$1 [y/N]: " ans
	case "$ans" in
	y | Y | yes | YES | Yes) return 0 ;;
	*) return 1 ;;
	esac
}

ensure_base() {
	if command -v curl >/dev/null 2>&1 && command -v openssl >/dev/null 2>&1 &&
		command -v ss >/dev/null 2>&1 && command -v gpg >/dev/null 2>&1; then
		return 0
	fi
	info "Cài gói cơ bản (curl, openssl, gnupg, iproute2)..."
	apt-get update -qq && apt-get install -y -qq curl ca-certificates gnupg openssl iproute2 >/dev/null 2>&1 ||
		{
			err "Không cài được gói cơ bản."
			return 1
		}
}

ensure_docker() {
	if ! command -v docker >/dev/null 2>&1; then
		info "Chưa có Docker, đang cài bằng get.docker.com..."
		curl -fsSL https://get.docker.com | sh >/dev/null 2>&1 || {
			err "Cài Docker thất bại."
			return 1
		}
	fi
	systemctl enable --now docker >/dev/null 2>&1
	if ! docker compose version >/dev/null 2>&1; then
		apt-get install -y -qq docker-compose-plugin >/dev/null 2>&1 || {
			err "Không cài được docker compose plugin."
			return 1
		}
	fi
	ok "Docker sẵn sàng."
}

port_in_use() {
	ss -ltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1\$"
}

# ---------- tiện ích cấu hình panel ----------
gen_secret() {
	tr -dc 'A-Za-z0-9' </dev/urandom | head -c "${1:-32}"
}

env_value() {
	grep -E "^$1=" "$ENV_FILE" 2>/dev/null | head -n1 | cut -d= -f2-
}

# Gọi docker compose đúng project của panel
dc() {
	docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" "$@"
}

# Tạo docker-compose.yml trong INSTALL_DIR từ file gốc:
#  - đổi mật khẩu root trong healthcheck của MariaDB
#  - thêm REDISCLI_AUTH để healthcheck của Redis (có requirepass) hoạt động
render_compose() {
	local root="$1"
	if [ ! -f "$COMPOSE_SRC" ]; then
		err "Không thấy $COMPOSE_SRC"
		return 1
	fi
	mkdir -p "$INSTALL_DIR"
	awk -v root="$root" '
		{ gsub(/-pfeatherpanel_root/, "-p" root) }
		{ print }
		/container_name: featherpanel_redis/ {
			print "    environment:"
			print "      - REDISCLI_AUTH=${REDIS_PASSWORD}"
		}
	' "$COMPOSE_SRC" >"$COMPOSE_FILE" || return 1
}

write_env() {
	# $1 cổng web, $2 root MariaDB, $3 pass DB, $4 pass Redis
	mkdir -p "$INSTALL_DIR"
	cat >"$ENV_FILE" <<ENVEOF
FEATHERPANEL_PANEL_PORT=$1
MARIADB_ROOT_PASSWORD=$2
MARIADB_DATABASE=featherpanel
MARIADB_USER=featherpanel
MARIADB_PASSWORD=$3
REDIS_PASSWORD=$4
FRANKENPHP_WORKER=true
ENVEOF
	chmod 600 "$ENV_FILE"
}

wait_healthy() {
	# $1 tên container, $2 thời gian chờ tối đa (giây)
	local name="$1" limit="${2:-300}" waited=0 status
	info "Đợi $name khởi động (tối đa ${limit}s)..."
	while [ "$waited" -lt "$limit" ]; do
		status="$(docker inspect -f '{{.State.Health.Status}}' "$name" 2>/dev/null)"
		if [ "$status" = "healthy" ]; then
			ok "$name đã sẵn sàng."
			return 0
		fi
		sleep 5
		waited=$((waited + 5))
	done
	warn "$name chưa healthy sau ${limit}s. Xem log: docker logs $name"
	return 1
}

show_panel_urls() {
    local ip port ts
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    port="$(env_value FEATHERPANEL_PANEL_PORT)"
    ts="$(tailscale_ip)"
    echo
    ok "Panel đã chạy."
    echo -e "  Truy cập LAN/IP: ${BOLD}http://${ip:-IP_SERVER}:${port}${NC}"
    if [ -n "$ts" ]; then
        echo -e "  Truy cập Tailscale: ${BOLD}http://${ts}:${port}${NC}"
    fi
    echo "  Hoặc qua Cloudflare Tunnel (mục 4) nếu đã gắn domain."
}

create_admin() {
	local u e f l p1 p2
	echo
	info "Tạo tài khoản admin"
	read -r -p "Username admin [admin]: " u
	u="${u:-admin}"
	read -r -p "Email admin: " e
	while ! [[ "$e" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; do
		read -r -p "Email không hợp lệ, nhập lại: " e
	done
	read -r -p "Tên [Feather]: " f
	f="${f:-Feather}"
	read -r -p "Họ [Admin]: " l
	l="${l:-Admin}"
	while true; do
		read -r -s -p "Mật khẩu (tối thiểu 8 ký tự): " p1
		echo
		read -r -s -p "Nhập lại mật khẩu: " p2
		echo
		if [ "$p1" = "$p2" ] && [ "${#p1}" -ge 8 ]; then
			break
		fi
		warn "Mật khẩu không khớp hoặc quá ngắn, thử lại."
	done
	# Role 4 = admin (theo deploy/demo/bootstrap.sh)
	if docker exec "$BACKEND_CONTAINER" php /var/www/html/cli saas createuser "$u" "$e" "$f" "$l" "$p1" 4 >/dev/null 2>&1; then
		ok "Đã tạo admin: $u"
	else
		err "Tạo admin thất bại (có thể user đã tồn tại hoặc backend chưa sẵn sàng)."
		return 1
	fi
}

# ---------- 1) cài panel ----------
install_panel() {
	if [ -f "$ENV_FILE" ]; then
		warn "Panel đã được cài tại $INSTALL_DIR. Dùng mục 2 để cập nhật."
		return 1
	fi
	ensure_base || return 1
	ensure_docker || return 1
	if [ ! -f "$COMPOSE_SRC" ]; then
		err "Không thấy docker-compose.yml cạnh install.sh."
		return 1
	fi

	local port
	while true; do
		read -r -p "Nhập cổng web panel [${DEFAULT_PANEL_PORT}]: " port
		port="${port:-$DEFAULT_PANEL_PORT}"
		if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
			warn "Cổng không hợp lệ."
			continue
		fi
		if port_in_use "$port"; then
			warn "Cổng $port đang được dùng, chọn cổng khác."
			continue
		fi
		break
	done

	local root db redis
	root="$(gen_secret 24)"
	db="$(gen_secret 24)"
	redis="$(gen_secret 24)"

	mkdir -p "$INSTALL_DIR/mysql/init"
	write_env "$port" "$root" "$db" "$redis"
	render_compose "$root" || return 1

	info "Tải image và khởi động panel (lần đầu có thể mất vài phút)..."
	dc pull || {
		err "Pull image thất bại (kiểm tra mạng / ghcr.io)."
		return 1
	}
	dc up -d || {
		err "docker compose up thất bại."
		return 1
	}

	wait_healthy featherpanel_backend 600
	create_admin
	show_panel_urls
}

# ---------- 2) cập nhật ----------
update_panel() {
	if [ ! -f "$ENV_FILE" ]; then
		err "Chưa cài panel (chọn mục 1 trước)."
		return 1
	fi
	ensure_docker || return 1

	# Làm mới file compose từ bản mới nhất trong thư mục script, giữ mật khẩu hiện tại
	if [ -f "$COMPOSE_SRC" ]; then
		render_compose "$(env_value MARIADB_ROOT_PASSWORD)" || return 1
	fi

	info "Tải image mới nhất..."
	dc pull || {
		err "Pull image thất bại."
		return 1
	}
	dc up -d --remove-orphans || {
		err "Cập nhật thất bại."
		return 1
	}
	wait_healthy featherpanel_backend 600
	ok "Đã cập nhật panel."
}

# ---------- tailscale ----------
tailscale_ip() {
    command -v tailscale >/dev/null 2>&1 || return 1
    tailscale ip -4 2>/dev/null | head -n1
}

install_tailscale() {
    ensure_base || return 1
    if ! command -v tailscale >/dev/null 2>&1; then
        info "Cài Tailscale..."
        curl -fsSL https://tailscale.com/install.sh | sh >/dev/null 2>&1 || {
            err "Cài Tailscale thất bại."
            return 1
        }
    fi
    systemctl enable --now tailscaled >/dev/null 2>&1
    if [ -z "$(tailscale_ip)" ]; then
        info "Đăng nhập Tailscale: mở link hiện ra trên trình duyệt để xác thực máy này."
        tailscale up || {
            err "tailscale up thất bại."
            return 1
        }
    fi
    local ip
    ip="$(tailscale_ip)"
    if [ -z "$ip" ]; then
        err "Chưa lấy được IPv4 Tailscale."
        return 1
    fi
    ok "Tailscale IPv4 của máy này: $ip"
    echo "  Dùng IP này cho: Panel URL của Wings, Public Hostname của Cloudflare Tunnel, hoặc mở panel: http://${ip}:$(env_value FEATHERPANEL_PANEL_PORT)"
}

# ---------- 3) wings ----------
add_mythical_repo() {
    local keyring=/etc/apt/keyrings/mythicalsystems.gpg
    local list=/etc/apt/sources.list.d/mythicalsystems.list
    if [ ! -s "$keyring" ]; then
        install -d -m 0755 /etc/apt/keyrings
        curl -fsSL https://apt.mythicalsystems.org/repository/keys/public.gpg |
            gpg --batch --dearmor -o "$keyring" || {
            err "Không tải được khóa APT MythicalSystems."
            return 1
        }
        chmod 0644 "$keyring"
    fi
    echo "deb [arch=$(dpkg --print-architecture) signed-by=$keyring] https://apt.mythicalsystems.org/repository/MythicalSystems/ stable main" >"$list"
    apt-get update -qq || {
        err "apt update thất bại."
        return 1
    }
}

check_wings_port() {
    if [ ! -f "$WINGS_CONFIG" ]; then
        warn "Chưa thấy $WINGS_CONFIG (có thể cấu hình chưa hoàn tất)."
        return 1
    fi
    local p
    p="$(awk '/^api:/{a=1; next} a && /^[^ \t]/{a=0} a && /^[ \t]+port:/{print $2; exit}' "$WINGS_CONFIG")"
    if [ "$p" = "$WINGS_API_PORT" ]; then
        ok "Wings đang dùng cổng API $p."
    else
        warn "Cổng API Wings hiện là '${p:-không rõ}', cần là $WINGS_API_PORT."
        warn "Sửa mục 'api: port:' trong $WINGS_CONFIG thành $WINGS_API_PORT rồi chạy: systemctl restart featherwings"
    fi
}

install_wings() {
    ensure_base || return 1
    ensure_docker || return 1 # Wings chạy game server trong Docker

    if ! command -v featherwings >/dev/null 2>&1; then
        add_mythical_repo || return 1
        apt-get install -y featherwings >/dev/null 2>&1 || {
            err "Cài featherwings từ APT thất bại."
            return 1
        }
        ok "Đã cài FeatherWings."
    else
        warn "FeatherWings đã có sẵn, bỏ qua bước cài gói."
    fi
    systemctl enable featherwings >/dev/null 2>&1

    local port ts url choice token_id token_secret
    port="$(env_value FEATHERPANEL_PANEL_PORT)"
    port="${port:-$DEFAULT_PANEL_PORT}"
    ts="$(tailscale_ip)"

    echo
    echo "Chọn Panel URL để Wings kết nối:"
    echo "  1) http://127.0.0.1:${port}   (panel cùng máy)"
    if [ -n "$ts" ]; then
        echo "  2) http://${ts}:${port}   (Tailscale)"
    else
        echo "  2) Tailscale (chưa bật, chọn mục 6 trước nếu muốn dùng)"
    fi
    echo "  3) Nhập URL khác"
    read -r -p "Chọn [1]: " choice
    case "$choice" in
    2)
        if [ -n "$ts" ]; then
            url="http://${ts}:${port}"
        else
            warn "Chưa có Tailscale, dùng localhost."
            url="http://127.0.0.1:${port}"
        fi
        ;;
    3)
        read -r -p "Nhập Panel URL (vd https://panel.example.com): " url
        ;;
    *)
        url="http://127.0.0.1:${port}"
        ;;
    esac
    url="${url%/}"
    if [ -z "$url" ]; then
        err "Panel URL trống."
        return 1
    fi

    echo
    info "Trong panel: Admin → Nodes → tạo node, đặt cổng API là ${WINGS_API_PORT}, rồi copy Token ID và Token."
    while true; do
        read -r -p "Token ID: " token_id
        token_id="$(printf '%s' "$token_id" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        read -r -p "Token: " token_secret
        token_secret="$(printf '%s' "$token_secret" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        if [ -n "$token_id" ] && [ -n "$token_secret" ]; then
            break
        fi
        warn "Token ID hoặc Token đang trống, nhập lại (dán xong nhấn Enter 1 lần)."
    done

    local help
    help="$(featherwings configure --help 2>&1)"
    if grep -q -- '--token-id' <<<"$help" && grep -qE -- '--token([ =,]|$)' <<<"$help"; then
        info "Cấu hình Wings tự động..."
        featherwings configure --panel-url "$url" --token-id "$token_id" --token "$token_secret" || {
            err "featherwings configure thất bại. Xem lỗi phía trên."
            return 1
        }
    else
        warn "Bản featherwings này không có cờ --token-id/--token, chuyển sang wizard."
        echo "  Panel URL: $url"
        echo "  Token ID : $token_id"
        echo "  Token    : $token_secret"
        featherwings configure --panel-url "$url"
    fi

    systemctl restart featherwings >/dev/null 2>&1
    check_wings_port
    if systemctl is-active --quiet featherwings; then
        ok "Wings đang chạy."
    else
        warn "Wings chưa chạy. Kiểm tra: journalctl -u featherwings -n 50"
    fi
}

# ---------- 4) cloudflare tunnel ----------
install_cloudflared() {
	if command -v cloudflared >/dev/null 2>&1; then
		return 0
	fi
	local keyring=/usr/share/keyrings/cloudflare-public-v2.gpg
	install -d -m 0755 /usr/share/keyrings
	curl -fsSL https://pkg.cloudflare.com/cloudflare-public-v2.gpg | tee "$keyring" >/dev/null || return 1
	echo "deb [signed-by=$keyring] https://pkg.cloudflare.com/cloudflared any main" >/etc/apt/sources.list.d/cloudflared.list
	apt-get update -qq && apt-get install -y -qq cloudflared >/dev/null 2>&1
}

extract_tunnel_token() {
	# Nhận vào: cả lệnh "sudo cloudflared service install <token>" hoặc chỉ token
	local input="$1" token
	token="$(printf '%s' "$input" | grep -oE 'eyJ[A-Za-z0-9+/=_-]+' | head -n1)"
	if [ -z "$token" ]; then
		token="${input##* }"
	fi
	printf '%s' "$token"
}

setup_cloudflare_tunnel() {
    ensure_base || return 1
    if ! install_cloudflared; then
        err "Không cài được cloudflared."
        return 1
    fi

    echo
    info "Trên Cloudflare Zero Trust: Networks → Tunnels → Create tunnel → chọn Debian → copy lệnh."
    echo "Dán lệnh (hoặc chỉ token) rồi nhấn Enter:"
    local input token
    read -r input
    token="$(extract_tunnel_token "$input")"
    if [ "${#token}" -lt 20 ]; then
        err "Token không hợp lệ."
        return 1
    fi

    if systemctl list-unit-files 2>/dev/null | grep -q '^cloudflared\.service'; then
        warn "Đã có service cloudflared, sẽ thay bằng token mới."
        systemctl stop cloudflared >/dev/null 2>&1
        cloudflared service uninstall >/dev/null 2>&1
    fi

    if ! cloudflared service install "$token"; then
        err "cloudflared service install thất bại."
        return 1
    fi
    systemctl enable --now cloudflared >/dev/null 2>&1

    if systemctl is-active --quiet cloudflared; then
        ok "Cloudflare Tunnel đang chạy."
    else
        warn "Service cloudflared chưa chạy. Kiểm tra: systemctl status cloudflared"
    fi

    local port ts
    port="$(env_value FEATHERPANEL_PANEL_PORT)"
    port="${port:-$DEFAULT_PANEL_PORT}"
    ts="$(tailscale_ip)"
    echo
    echo "Bước cuối trên Cloudflare dashboard, mục Public Hostname của tunnel:"
    echo -e "  Service: ${BOLD}HTTP${NC}    URL: ${BOLD}localhost:${port}${NC}  (mặc định)"
    if [ -n "$ts" ]; then
        echo -e "  Hoặc dùng Tailscale:   URL: ${BOLD}${ts}:${port}${NC}"
    fi
    if [ ! -f "$ENV_FILE" ]; then
        warn "Panel chưa được cài (mục 1). Hãy cài panel trước để trang hoạt động."
    fi
}

# ---------- 5) gỡ panel ----------
uninstall_panel() {
	if [ ! -f "$ENV_FILE" ]; then
		warn "Không thấy panel tại $INSTALL_DIR."
		return 1
	fi
	if ! confirm "Gỡ panel (dừng và xóa container)?"; then
		info "Đã hủy."
		return 0
	fi
	dc down || warn "docker compose down có lỗi."

	if confirm "Xóa LUÔN dữ liệu (database, file, cấu hình)? Không khôi phục được"; then
		dc down -v >/dev/null 2>&1
		rm -rf "$INSTALL_DIR"
		ok "Đã gỡ panel và xóa toàn bộ dữ liệu."
	else
		ok "Đã gỡ container. Dữ liệu được giữ lại; chọn mục 2 để bật lại."
	fi
	warn "Wings và Cloudflare Tunnel không bị gỡ. Nếu cần, gỡ thủ công."
}

# ---------- menu ----------
print_menu() {
    echo -e "${BOLD}==========  FeatherPanel - Menu cài đặt  ==========${NC}"
    if [ -f "$ENV_FILE" ]; then
        echo -e "  Panel: ${GREEN}đã cài${NC} (cổng $(env_value FEATHERPANEL_PANEL_PORT))"
    else
        echo -e "  Panel: ${YELLOW}chưa cài${NC}"
    fi
    local ts
    ts="$(tailscale_ip)"
    if [ -n "$ts" ]; then
        echo -e "  Tailscale: ${GREEN}${ts}${NC}"
    else
        echo -e "  Tailscale: ${YELLOW}chưa bật${NC}"
    fi
    echo
    echo "  1) Cài đặt Panel"
    echo "  2) Cập nhật Panel"
    echo "  3) Cài Wings cho node (nhập Panel URL + Token ID/Token, cài tự động)"
    echo "  4) Cloudflare Tunnel (dán token, trỏ localhost hoặc IP Tailscale:${DEFAULT_PANEL_PORT})"
    echo "  5) Gỡ cài đặt Panel"
    echo "  6) Cài / bật Tailscale (lấy IPv4 Tailscale)"
    echo "  0) Thoát"
    echo "=========================================================="
}

main() {
    require_root
    require_tty
    require_debian_like || exit 1

    while true; do
        clear
        print_menu
        local choice
        read -r -p "Chọn [0-6]: " choice
        echo
        case "$choice" in
        1) install_panel ;;
        2) update_panel ;;
        3) install_wings ;;
        4) setup_cloudflare_tunnel ;;
        5) uninstall_panel ;;
        6) install_tailscale ;;
        0)
            echo "Thoát."
            exit 0
            ;;
        *) warn "Lựa chọn không hợp lệ." ;;
        esac
        echo
        read -r -p "Nhấn Enter để về menu..." _
    done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
