#!/usr/bin/env bash
set -euo pipefail
umask 077
export LC_ALL=C
readonly default_mtu=1280

die() { echo "ERROR: $*" >&2; exit 1; }
usage() {
    cat <<'HELP'
awg-manager.sh -i -s HOST [-I OUTBOUND_INTERFACE] [-n SUBNET]
  -n private IPv4 /24 network, e.g. 192.168.42.0/24 (default random within 10.0.0.0/8)
awg-manager.sh -u USER [-c|-d|-L|-U] [-p|-q]
awg-manager.sh --status
  -c create, -d delete, -L lock, -U unlock, -p print config, -q print QR
HELP
}

action= output= user= endpoint= iface=
unset network
case ${1:-} in
    --status) action=$1; shift ;;
    --help) usage; exit ;;
esac
while getopts ':icdpqhLUu:I:s:n:' opt; do
    case $opt in
        i|c|d|L|U) [[ -z $action ]] || die 'Choose one action'; action=$opt ;;
        p|q) [[ -z $output ]] || die 'Choose one export format'; output=$opt ;;
        u) user=$OPTARG ;;
        I) iface=$OPTARG ;;
        s) endpoint=$OPTARG ;;
        n) network=$OPTARG ;;
        h) usage; exit ;;
        *) usage >&2; exit 2 ;;
    esac
done
shift "$((OPTIND-1))"
[[ $# == 0 && -n $action$output ]] || { usage >&2; exit 2; }
[[ $action == i || -z $endpoint$iface ]] || die 'Use -s/-I with -i'
[[ $action == i || ! -v network ]] || die 'Use -n with -i'
[[ -z $output || -z $action || $action == c ]] || die 'Invalid export combination'

cd "${AWG_DIR:-/etc/amnezia/amneziawg}"
exec 9>.manager.lock
flock -n 9 || die 'Another operation is in progress'
work=$(mktemp -d .manager.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
server=awg0.conf
unit=awg-quick@awg0
shopt -s nullglob
valid_user() { [[ $1 =~ ^[A-Za-z0-9_][A-Za-z0-9_.@+-]*$ && $1 != awg0 ]]; }
require_awg31() {
    awg --version | grep -Eq '^amneziawg-tools v3\.1([. ]|$)' &&
        amneziawg-go --version | grep -Eq '^amneziawg-go v3\.1([. ]|$)' ||
        die 'AWG 3.1 tools and daemon are required'
}

# Read only the interface section. Never evaluate config values as shell code.
field() {
    awk -v key="$1" '
        { sub(/#.*/, ""); gsub(/^[ \t]+|[ \t\r]+$/, "") }
        /^\[/ { inside = (tolower($0) == "[interface]"); next }
        inside && index($0,"=") {
            name=$0; sub(/[ \t]*=.*/, "", name)
            if (tolower(name)==tolower(key)) {
                if (++seen>1) exit 2
                sub(/^[^=]*=[ \t]*/, ""); print
            }
        }' "$2"
}

params=(Jc Jmin Jmax S1 S2 S3 S4 H1 H2 H3 H4
        HeaderProtectionKey RandomTrailers DisableCookies ContentPaddingAddition RekeyAfterTime RekeyTimeout
        RejectAfterTime KeepaliveTimeout MaxHandshakeAttempts)
declare -A values
load_profile() {
    local key val file=$1
    values=()
    awk -v fields="${params[*]}" '
        BEGIN {n=split(fields,names," "); for(i=1;i<=n;i++) keys[tolower(names[i])]=names[i]}
        {sub(/#.*/, ""); gsub(/^[ \t]+|[ \t\r]+$/, "")}
        /^\[/ {inside=(tolower($0)=="[interface]"); next}
        inside && index($0,"=") {
            k=$0; sub(/[ \t]*=.*/, "", k); k=keys[tolower(k)]
            if (!k) next
            sub(/^[^=]*=[ \t]*/, "")
            if (++seen[k]>1 || !length($0)) exit 1
            print k, $0
        }' "$file" > "$work/params" || die "Duplicate or empty parameter in $file"
    while read -r key val; do values[$key]=$val; done < "$work/params"
    [[ ${values[HeaderProtectionKey]:-} =~ ^[A-Za-z0-9+/]{43}=$ ]] || die 'Invalid HeaderProtectionKey'
    for key in RandomTrailers DisableCookies; do
        [[ ${values[$key]:-} =~ ^(on|off)$ ]] || die "Missing or invalid AWG 3.1 parameter: $key"
    done
    for key in S1 S2 S3 S4; do
        val=${values[$key]:-}
        [[ $val =~ ^[0-9]{1,5}$ ]] && ((10#$val >= 12 && 10#$val <= 65535)) ||
            die "Invalid $key for header protection"
    done
}

render_params() {
    local key
    for key in "${params[@]}"; do
        if [[ -n ${values[$key]:-} ]]; then printf '%s = %s\n' "$key" "${values[$key]}"; fi
    done
}

generate_params() {
    local key start end
    values[Jc]=$((4 + RANDOM % 9))
    values[Jmin]=$((64 + RANDOM % 100))
    values[Jmax]=$((500 + RANDOM % 500))
    start=5
    for key in H1 H2 H3 H4; do
        start=$((start + RANDOM + 1))
        end=$((start + (RANDOM << 13) + RANDOM + 1))
        values[$key]=$start-$end
        start=$end
    done
    # Random trailers work best with the same padding for every packet type.
    local padding=$((12 + RANDOM % 21))
    for key in S1 S2 S3 S4; do values[$key]=$padding; done
    values[RandomTrailers]=on
    values[DisableCookies]=off
    values[HeaderProtectionKey]=$(awg genkey)
}

generate_signature() {
    local domains=(
        "cloudflare.com" "ajax.googleapis.com" "cdn.jsdelivr.net" "fonts.gstatic.com"
        "s3.amazonaws.com" "fastly.net" "akamai.net" "akamaized.net"
        "googleapis.com" "gstatic.com" "googleusercontent.com"
        "cloudfront.net" "azureedge.net" "windowsupdate.com"

        "captive.apple.com" "time.apple.com" "connectivitycheck.gstatic.com"
        "clients3.google.com" "msftconnecttest.com" "dns.msftncsi.com"
        "ntp.ubuntu.com" "pool.ntp.org" "push.apple.com"

        "microsoft.com" "apple.com" "amazon.com" "google.com"
        "facebook.com" "whatsapp.net" "office.com"
        "icloud.com" "outlook.com" "live.com"

        "yandex.ru" "ya.ru" "mail.ru" "vk.com" "ok.ru"
        "sberbank.ru" "gosuslugi.ru" "wildberries.ru"
        "st.ozone.ru" "ir.ozone.ru" "p.ozon.ru"
        "a.wb.ru" "basket-19.wbbasket.ru" "basket-38.wbbasket.ru"
        "statcheker.yandex.ru" "static.dzeninfra.ru" "yastatic.net"

        "baidu.com" "qq.com" "wechat.com" "taobao.com"
        "aljazeera.net" "binance.com"
    )
    local domain=${domains[RANDOM % ${#domains[@]}]}
    local -a labels
    local label i qname= qtype=0001
    IFS=. read -ra labels <<< "$domain"
    for label in "${labels[@]}"; do
        printf -v qname '%s%02x' "$qname" "${#label}"
        for ((i=0; i<${#label}; i++)); do
            printf -v qname '%s%02x' "$qname" "'${label:i:1}"
        done
    done
    if ((RANDOM % 2)); then qtype=001c; fi

    # AWG supplies the two-byte transaction ID. One recursive IN query, no records.
    printf 'I1 = <r 2><b 0x01000001000000000000%s00%s0001>\n' "$qname" "$qtype"
}

verify_live() {
    local key actual
    awg showconf awg0 > "$work/live" || return 1
    for key in HeaderProtectionKey RandomTrailers DisableCookies; do
        actual=$(field "$key" "$work/live") || return 1
        [[ ${values[$key]} == "$actual" ]] || return 1
    done
}

valid_subnet() {
    local octet='(0|[1-9][0-9]?|1[0-9]{2}|2[0-4][0-9]|25[0-5])'
    [[ $1 =~ ^(10\.$octet|172\.(1[6-9]|2[0-9]|3[01])|192\.168)\.$octet$ ]]
}

init_server() {
    [[ ! -e $server ]] || die 'Already initialized. Use --status'
    [[ $endpoint =~ ^[a-zA-Z0-9._-]+$ || $endpoint =~ ^\[[a-fA-F0-9:]+\]$ ]] || die 'Invalid or missing host'
    if [[ -v network ]]; then
        subnet=${network%.0/24}
        [[ $network == *.0/24 ]] && valid_subnet "$subnet" ||
            die 'Expected a private IPv4 /24 network, e.g. 192.168.42.0/24'
    else
        subnet=10.$((RANDOM % 256)).$((RANDOM % 256))
    fi
    if [[ -z $iface ]]; then
        iface=$(ip -4 route show default | awk '/ dev / && !found {for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); found=1;break}}')
    fi
    [[ $iface =~ ^[a-zA-Z0-9_.:-]+$ ]] || die 'Invalid outbound interface'
    mkdir -p keys/awg0
    if [[ ! -f keys/awg0/private.key ]]; then
        awg genkey > "$work/private"
        mv "$work/private" keys/awg0/private.key
    fi
    awg pubkey < keys/awg0/private.key > "$work/public"
    mv "$work/public" keys/awg0/public.key
    generate_params
    cat > "$work/$server" <<EOF
[Interface]
Address = $subnet.1/24
MTU = $default_mtu
ListenPort = $((10000 + ((RANDOM << 15 | RANDOM) % 55000)))
PrivateKey = $(<keys/awg0/private.key)
PostUp = iptables -t nat -A POSTROUTING -o $iface -j MASQUERADE
PostDown = iptables -t nat -D POSTROUTING -o $iface -j MASQUERADE
EOF
    render_params >> "$work/$server"
    load_profile "$work/$server"
    sysctl -w net.ipv4.ip_forward=1
    printf '%s\n' "$endpoint" > keys/.server
    mv "$work/$server" "$server"
    if ! systemctl enable --now "$unit" || ! verify_live; then
        systemctl disable --now "$unit" || true
        mv "$server" "$work/failed"
        die 'Startup failed. Check journalctl -u awg-quick@awg0 and installed AWG versions'
    fi
    echo 'Initialized AWG 3.1'
}

sync_server() {
    awg-quick strip awg0 > "$work/stripped" &&
        awg syncconf awg0 "$work/stripped" && verify_live
}

# Managed servers use .1 on a /24, including legacy 10.10.10.1/24.
load_subnet() {
    local address
    address=$(field Address "$server")
    subnet=${address%.1/24}
    [[ $address == *.1/24 ]] && valid_subnet "$subnet" || die 'Invalid server address'
}

new_ip() {
    local files=(keys/*/*.conf) i
    local -A used=()
    local ip
    # Saved client addresses stay reserved while the peer is locked.
    awk '/^[ \t]*(Address|AllowedIPs)[ \t]*=/ {
        sub(/#.*/, ""); sub(/^[^=]*=/, ""); gsub(/[ \t\r]/, "")
        n=split($0, ips, ",")
        for (i=1; i<=n; i++) {
            sub(/\/.*/, "", ips[i])
            if (length(ips[i])) print ips[i]
        }
    }' "$server" "${files[@]}" > "$work/ips" || die 'Cannot read assigned addresses'
    while read -r ip; do used[$ip]=1; done < "$work/ips"
    for ((i=2; i<=254; i++)); do
        ip=$subnet.$i
        if [[ ! ${used[$ip]:-} ]]; then
            echo "$ip/32"
            return 0
        fi
    done
    die 'No free addresses'
}

create_client() {
    local ip port
    port=$(field ListenPort "$server")
    [[ $port =~ ^[0-9]+$ && -s keys/.server ]] || die 'Missing endpoint or port'
    ip=$(new_ip)
    mkdir "$work/client"
    awg genkey > "$work/client/private.key"
    awg pubkey < "$work/client/private.key" > "$work/client/public.key"
    awg genpsk > "$work/client/psk.key"
    cat > "$work/client/$user.conf" <<EOF
[Interface]
PrivateKey = $(<"$work/client/private.key")
Address = $ip
MTU = $default_mtu
DNS = 1.1.1.1, 1.0.0.1
EOF
    render_params >> "$work/client/$user.conf"
    generate_signature >> "$work/client/$user.conf"
    cat >> "$work/client/$user.conf" <<EOF

[Peer]
PublicKey = $(<keys/awg0/public.key)
Endpoint = $(<keys/.server):$port
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 20
PresharedKey = $(<"$work/client/psk.key")
EOF
}

change_peer() {
    local dir=$1 ip
    cp "$server" "$work/old"
    if [[ $action == c || $action == U ]]; then
        if grep -Fxq "# BEGIN $user" "$server"; then
            [[ $action == U ]] && return 0
            die 'Peer already present'
        fi
        ip=$(field Address "$dir/$user.conf")
        [[ $ip =~ ^"${subnet}."([2-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-4])/32$ &&
            -s $dir/public.key && -s $dir/psk.key ]] || die 'Invalid peer files'
        cp "$server" "$work/new"
        cat >> "$work/new" <<EOF

# BEGIN $user
[Peer]
PublicKey = $(<"$dir/public.key")
AllowedIPs = $ip
PresharedKey = $(<"$dir/psk.key")
# END $user
EOF
    else
        awk -v user="$user" '
            $0=="# BEGIN "user {skip=1}
            !skip {print}
            $0=="# END "user {skip=0}
            END {if(skip) exit 1}' "$server" > "$work/new"
    fi
    mv "$work/new" "$server"
    if ! sync_server; then
        mv "$work/old" "$server"
        sync_server || echo 'Failed to restore live interface' >&2
        die 'Peer change failed'
    fi
}

require_awg31
if [[ $action == i ]]; then init_server; exit; fi
[[ -s $server && -s keys/awg0/public.key ]] || die 'Initialize the server first'
load_profile "$server"
if [[ $action == --status ]]; then
    echo 'Managed profile: AWG 3.1'
    awg --version
    amneziawg-go --version
    verify_live || die 'Interface down or AWG 3.1 settings mismatch'
    exit
fi
valid_user "$user" || die 'Invalid or reserved user identifier'
dir=keys/$user
conf=$dir/$user.conf
[[ ! -L $dir && ! -L $conf ]] || die 'Unexpected symlink'
if [[ $action == c || $action == U ]]; then load_subnet; fi
if [[ $action == c && ! -e $dir ]]; then
    create_client
    change_peer "$work/client"
    mv "$work/client" "$dir"
fi
[[ -s $conf ]] || die 'Missing client configuration'
if [[ $action == U || -n $output ]]; then
    for key in HeaderProtectionKey RandomTrailers; do
        client_value=$(field "$key" "$conf")
        [[ $client_value == "${values[$key]}" ]] || die "Client $key does not match the AWG 3.1 server"
    done
fi
case $action in
    d) change_peer "$dir"; mv "$dir" "$work/deleted" ;;
    L|U) change_peer "$dir" ;;
esac
case $output in
    p) cat "$conf" ;;
    q) qrencode -t ansiutf8 < "$conf" ;;
esac
