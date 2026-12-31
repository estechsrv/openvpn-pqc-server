#!/bin/bash
#
# https://github.com/Nyr/openvpn-install
#
# Based on Nyr/openvpn-install, licensed under the MIT License.
# Copyright (c) 2013 Nyr. See LICENSE.
#
# Modified for TCP Only, ML-DSA-87 Certificates (openssl), and strict TLS 1.3/AES-256-GCM.

# ---- Configuration: edit these defaults or pass values through the environment ----
PUBLIC_HOST_OVERRIDE="$PUBLIC_HOST"
PUBLIC_HOST="${PUBLIC_HOST:-vpn.example.com}"      # hostname or IP clients connect to
PUBLIC_PORT="${PUBLIC_PORT:-443}"                  # port clients connect to
OUTPUT_DIR="${OUTPUT_DIR:-/root/openvpn-clients}"  # where generated client profiles are saved
OUTPUT_USER="${OUTPUT_USER:-root}"                 # owner of generated client profiles
VPN_SUBNET="10.8.0.0"                              # tunnel network (/24)
DNS1="${DNS1:-192.0.2.53}"                         # first DNS server pushed to clients
DNS2="${DNS2:-192.0.2.54}"                         # second DNS server pushed to clients
DNS_DOMAIN="${DNS_DOMAIN:-example.com}"            # search domain pushed to clients

# Detect Debian users running the script with "sh" instead of bash
if readlink /proc/$$/exe | grep -q "dash"; then
    echo 'This installer needs to be run with "bash", not "sh".'
    exit
fi

# Discard stdin
read -N 999999 -t 0.001

# Detect OS
if grep -qs "ubuntu" /etc/os-release; then
    os="ubuntu"
    os_version=$(grep 'VERSION_ID' /etc/os-release | cut -d '"' -f 2 | tr -d '.')
    group_name="nogroup"
elif [[ -e /etc/debian_version ]]; then
    os="debian"
    os_version=$(grep -oE '[0-9]+' /etc/debian_version | head -1)
    group_name="nogroup"
elif [[ -e /etc/almalinux-release || -e /etc/rocky-release || -e /etc/centos-release ]]; then
    os="centos"
    os_version=$(grep -shoE '[0-9]+' /etc/almalinux-release /etc/rocky-release /etc/centos-release | head -1)
    group_name="nobody"
elif [[ -e /etc/fedora-release ]]; then
    os="fedora"
    os_version=$(grep -oE '[0-9]+' /etc/fedora-release | head -1)
    group_name="nobody"
else
    echo "This installer seems to be running on an unsupported distribution."
    exit
fi

if [[ "$os" == "ubuntu" && "$os_version" -lt 2204 ]]; then
    echo "Ubuntu 22.04 or higher is required for modern TLS 1.3 support."
    exit
fi

if [[ "$EUID" -ne 0 ]]; then
    echo "This installer needs to be run with superuser privileges."
    exit
fi

if [[ ! -e /dev/net/tun ]] || ! ( exec 7<>/dev/net/tun ) 2>/dev/null; then
    echo "TUN needs to be enabled before running this installer."
    exit
fi

script_dir="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

move_client_config() {
    local client_name=$1
    mkdir -p "$OUTPUT_DIR"
    if [[ -f "$script_dir/$client_name.ovpn" ]]; then
        if [[ ! "$script_dir/$client_name.ovpn" -ef "$OUTPUT_DIR/$client_name.ovpn" ]]; then
            mv "$script_dir/$client_name.ovpn" "$OUTPUT_DIR/$client_name.ovpn"
        fi
        if id "$OUTPUT_USER" > /dev/null 2>&1; then
            chown "$OUTPUT_USER:$(id -gn "$OUTPUT_USER")" "$OUTPUT_DIR/$client_name.ovpn"
        else
            chown root:root "$OUTPUT_DIR/$client_name.ovpn"
        fi
        chmod 600 "$OUTPUT_DIR/$client_name.ovpn"
        echo "Configuration moved to: $OUTPUT_DIR/$client_name.ovpn"
    fi
}

# ML-DSA-87 PKI managed with openssl (Easy-RSA cannot issue ML-DSA certificates).
PKI="/etc/openvpn/server/pki"
CERT_DAYS=3650

pki_write_cnf() {
    cat > "$PKI/openssl-ca.cnf" <<EOF
[ ca ]
default_ca = CA_default
[ CA_default ]
dir               = $PKI
database          = \$dir/index.txt
new_certs_dir     = \$dir/issued
serial            = \$dir/serial
private_key       = \$dir/private/ca.key
certificate       = \$dir/ca.crt
default_md        = default
default_days      = $CERT_DAYS
default_crl_days  = $CERT_DAYS
policy            = policy_any
unique_subject    = no
[ policy_any ]
commonName        = supplied
EOF
}

pki_issue() {
    # pki_issue <name> <server|client>
    local name=$1 type=$2 eku
    if [[ "$type" == "server" ]]; then eku="serverAuth"; else eku="clientAuth"; fi
    openssl genpkey -algorithm ML-DSA-87 -out "$PKI/private/$name.key"
    openssl req -new -key "$PKI/private/$name.key" -subj "/CN=$name" -out "$PKI/reqs/$name.csr"
    printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=%s\n' "$eku" > "$PKI/reqs/$name.ext"
    openssl ca -config "$PKI/openssl-ca.cnf" -batch -notext -days "$CERT_DAYS" -extfile "$PKI/reqs/$name.ext" -in "$PKI/reqs/$name.csr" -out "$PKI/issued/$name.crt" > /dev/null 2>&1
    rm -f "$PKI/reqs/$name.csr" "$PKI/reqs/$name.ext"
    chmod 600 "$PKI/private/$name.key" "$PKI/issued/$name.crt"
}

pki_gen_crl() {
    openssl ca -config "$PKI/openssl-ca.cnf" -gencrl -crldays "$CERT_DAYS" -out "$PKI/crl.pem" > /dev/null 2>&1
    install -m 600 -o nobody -g "$group_name" "$PKI/crl.pem" /etc/openvpn/server/crl.pem
}

client_exists() {
    grep -q "^V.*[[:space:]]/CN=$1\$" "$PKI/index.txt"
}

build_client_config() {
    # build_client_config <name>: template + inline ML-DSA-87 cert, key, CA and tls-crypt key
    local name=$1 out="$script_dir/$1.ovpn"
    umask 077
    grep -v '^#' /etc/openvpn/server/client-common.txt > "$out"
    # Override the template's remote host only when PUBLIC_HOST is passed in the environment.
    if [[ -n "$PUBLIC_HOST_OVERRIDE" ]]; then
        sed -i "s|^remote .*|remote $PUBLIC_HOST $PUBLIC_PORT|" "$out"
    fi
    {
        echo "<cert>"
        openssl x509 -in "$PKI/issued/$name.crt"
        echo "</cert>"
        echo "<key>"
        cat "$PKI/private/$name.key"
        echo "</key>"
        echo "<ca>"
        cat /etc/openvpn/server/ca.crt
        echo "</ca>"
        echo "<tls-crypt>"
        cat /etc/openvpn/server/tc.key
        echo "</tls-crypt>"
    } >> "$out"
}

if [[ ! -e /etc/openvpn/server/server.conf ]]; then
    clear
    echo 'Welcome to the Hardened TCP-Only OpenVPN installer (TLS 1.3 Only)'
    
    if [[ $(ip -4 addr | grep inet | grep -vEc '127(\.[0-9]{1,3}){3}') -eq 1 ]]; then
        ip=$(ip -4 addr | grep inet | grep -vE '127(\.[0-9]{1,3}){3}' | cut -d '/' -f 1 | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}')
    else
        ip -4 addr | grep inet | grep -vE '127(\.[0-9]{1,3}){3}' | cut -d '/' -f 1 | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}' | nl -s ') '
        read -p "IPv4 address [1]: " ip_number
        [[ -z "$ip_number" ]] && ip_number="1"
        ip=$(ip -4 addr | grep inet | grep -vE '127(\.[0-9]{1,3}){3}' | cut -d '/' -f 1 | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}' | sed -n "$ip_number"p)
    fi

    protocol=tcp
    echo
    echo "What port should the OpenVPN server listen on? (TCP)"
    read -p "Port [1194]: " port
    [[ -z "$port" ]] && port="1194"

    echo
    echo "Enter a name for the first client:"
    read -p "Name [client]: " unsanitized_client
    client=$(sed 's/[^0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_-]/_/g' <<< "$unsanitized_client")
    [[ -z "$client" ]] && client="client"

    # Install dependencies
    if [[ "$os" = "debian" || "$os" = "ubuntu" ]]; then
        apt-get update
        apt-get install -y --no-install-recommends openvpn openssl ca-certificates iptables wget
    else
        dnf install -y epel-release
        dnf install -y openvpn openssl ca-certificates tar firewalld wget
    fi

    # Initialize PKI with ML-DSA-87 certificates (openssl)
    umask 077
    mkdir -p "$PKI"/{issued,private,reqs}
    chmod 700 "$PKI"
    printf '01\n' > "$PKI/serial"
    : > "$PKI/index.txt"
    printf 'unique_subject = no\n' > "$PKI/index.txt.attr"
    pki_write_cnf
    openssl genpkey -algorithm ML-DSA-87 -out "$PKI/private/ca.key"
    openssl req -new -x509 -key "$PKI/private/ca.key" -subj "/CN=OpenVPN-MLDSA87-CA" -days "$CERT_DAYS" -out "$PKI/ca.crt" \
        -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign"
    pki_issue server server
    openvpn --genkey secret "$PKI/tc.key"

    cp "$PKI/ca.crt" "$PKI/issued/server.crt" "$PKI/private/server.key" "$PKI/tc.key" /etc/openvpn/server/
    chmod 600 /etc/openvpn/server/{ca.crt,server.crt,server.key,tc.key}
    chmod o+x /etc/openvpn/server/

    # Generate server.conf
    echo "local $ip
port $port
proto tcp-server
dev tun
ca ca.crt
cert server.crt
key server.key
dh none
# Security Enhancements
auth SHA512
cipher AES-256-GCM
data-ciphers AES-256-GCM
tls-server
tls-version-min 1.3
tls-ciphersuites TLS_AES_256_GCM_SHA384
tls-groups SecP384r1MLKEM1024:X25519MLKEM768:X25519
tls-crypt tc.key
# Subnet & Topology
topology subnet
server $VPN_SUBNET 255.255.255.0
push \"dhcp-option DNS $DNS1\"
push \"dhcp-option DNS $DNS2\"
push \"dhcp-option DOMAIN $DNS_DOMAIN\"
push \"redirect-gateway def1 bypass-dhcp\"
ifconfig-pool-persist ipp.txt
keepalive 10 120
user nobody
group $group_name
persist-key
persist-tun
verb 3
crl-verify crl.pem" > /etc/openvpn/server/server.conf

    # Forwarding
    echo 'net.ipv4.ip_forward=1' > /etc/sysctl.d/99-openvpn-forward.conf
    echo 1 > /proc/sys/net/ipv4/ip_forward

    # Firewall rules
    if systemctl is-active --quiet firewalld.service; then
        firewall-cmd --add-port="$port"/tcp
        firewall-cmd --zone=trusted --add-source=$VPN_SUBNET/24
        firewall-cmd --permanent --add-port="$port"/tcp
        firewall-cmd --permanent --zone=trusted --add-source=$VPN_SUBNET/24
        firewall-cmd --direct --add-rule ipv4 nat POSTROUTING 0 -s $VPN_SUBNET/24 ! -d $VPN_SUBNET/24 -j SNAT --to "$ip"
        firewall-cmd --permanent --direct --add-rule ipv4 nat POSTROUTING 0 -s $VPN_SUBNET/24 ! -d $VPN_SUBNET/24 -j SNAT --to "$ip"
    else
        iptables_path=$(command -v iptables)
        echo "[Unit]
After=network-online.target
[Service]
Type=oneshot
ExecStart=$iptables_path -w 5 -t nat -A POSTROUTING -s $VPN_SUBNET/24 ! -d $VPN_SUBNET/24 -j SNAT --to $ip
ExecStart=$iptables_path -w 5 -I INPUT -p tcp --dport $port -j ACCEPT
ExecStart=$iptables_path -w 5 -I FORWARD -s $VPN_SUBNET/24 -j ACCEPT
ExecStart=$iptables_path -w 5 -I FORWARD -m state --state RELATED,ESTABLISHED -j ACCEPT
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target" > /etc/systemd/system/openvpn-iptables.service
        systemctl enable --now openvpn-iptables.service
    fi

    # Client Template (PUBLIC_HOST and PUBLIC_PORT, TCP)
    echo "client
dev tun
proto tcp
remote $PUBLIC_HOST $PUBLIC_PORT
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
# Modern Security Settings
auth SHA512
cipher AES-256-GCM
tls-client
tls-version-min 1.3
tls-ciphersuites TLS_AES_256_GCM_SHA384
tls-groups SecP384r1MLKEM1024:X25519MLKEM768:X25519
ignore-unknown-option block-outside-dns
verb 3" > /etc/openvpn/server/client-common.txt

    # Generate first client and CRL, then start the service
    pki_issue "$client" client
    pki_gen_crl
    systemctl enable --now openvpn-server@server.service
    build_client_config "$client"
    move_client_config "$client"
    echo "Finished! OpenVPN is installed and hardened (TCP Only)."
else
    clear
    echo "OpenVPN Management"
    echo "1) Add a new client"
    echo "2) Revoke an existing client"
    echo "3) Show existing clients"
    echo "4) Remove OpenVPN"
    echo "5) Exit"
    read -p "Option: " option
    case "$option" in
        1)
            echo
            read -p "Name: " unsanitized_client
            client=$(sed 's/[^0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_-]/_/g' <<< "$unsanitized_client")
            if [[ -z "$client" ]] || client_exists "$client" || [[ "$client" == "server" || "$client" == "ca" ]]; then
                echo "Invalid or already used client name."
            else
                pki_issue "$client" client
                build_client_config "$client"
                move_client_config "$client"
            fi
        ;;
        2)
            number_of_clients=$(tail -n +2 "$PKI/index.txt" | grep "^V" | grep -vc '[[:space:]]/CN=server$')
            [[ "$number_of_clients" = 0 ]] && echo "No clients found." && exit
            tail -n +2 "$PKI/index.txt" | grep "^V" | grep -v '[[:space:]]/CN=server$' | cut -d '=' -f 2 | nl -s ') '
            read -p "Client Number: " client_number
            client=$(tail -n +2 "$PKI/index.txt" | grep "^V" | grep -v '[[:space:]]/CN=server$' | cut -d '=' -f 2 | sed -n "$client_number"p)
            if [[ ! "$client_number" =~ ^[0-9]+$ ]] || [[ -z "$client" ]]; then
                echo "Invalid client number."
                client=""
            fi
            if [[ -z "$client" ]]; then
                :
            else
                openssl ca -config "$PKI/openssl-ca.cnf" -revoke "$PKI/issued/$client.crt" > /dev/null 2>&1
                pki_gen_crl
                echo "$client revoked."
            fi
        ;;
        3)
            echo "--- Active Clients ---"
            tail -n +2 "$PKI/index.txt" | grep "^V" | grep -v '[[:space:]]/CN=server$' | cut -d '=' -f 2
            echo "----------------------"
            read -p "Press Enter to return..."
        ;;
        4)
            read -p "Confirm removal? [y/N]: " remove
            if [[ "$remove" =~ ^[yY]$ ]]; then
                systemctl disable --now openvpn-server@server.service
                rm -rf /etc/openvpn/server
                echo "OpenVPN removed."
            fi
        ;;
        5) exit ;;
    esac
fi
