#!/usr/bin/env bash
# =============================================================================
#  🔎 UnifiLAN-Lens – Proxmox-VM-Installer (ntopng-Netzwerk-Tiefenansicht für UniFi-LANs)
#  https://github.com/HatchetMan111/UnifiLAN-LensServer
#
#  Installiert ntopng (https://www.ntop.org, GPLv3, Community-Edition) als
#  kleine Debian-12-VM mit ZWEI Netzwerkadaptern:
#    - net0: Management (vmbr0, DHCP oder statisch) – Web-UI auf Port 3000
#    - net1: Mirror/Monitoring (Bridge vmbr-spiegel oder – im Single-NIC-
#            Modus – die Management-Bridge, KEINE IP)
#            Hier kommt der gespiegelte Verkehr aus dem UniFi-Switch an
#            (Port-Mirroring: Quelle = Uplink zum Gateway, Ziel = freier
#             Switch-Port zur Mirror-NIC des Hosts bzw. im Single-NIC-Modus
#             der Uplink-Port des Hosts selbst).
#  ntopng sieht dann DPI-Flows deines gesamten LANs: Top-Talker, Apps/
#  Kategorien, neue Geräte, Alerts – wie Sniffnet, aber als Dauer-Dienst
#  mit Web-UI statt Desktop-Fenster.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/UnifiLAN-LensServer/main/install/ntopng.sh)"
#  Mit dedizierter Mirror-NIC (empfohlen), z. B.:
#    ... " --mirror-port enp3s0f1"
#  Host mit nur EINER physischen NIC:
#    ... " --single-nic"
#
#  Update / Deinstall / Status / Debug:
#    ... " --update | ... " --uninstall | ... " --status | ... " --debug
# =============================================================================

# shellcheck disable=SC1111,SC2016  # deutsche Anführungszeichen + ONE_LINER-Absicht ist Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
APP_NAME="ntopng"
REPO_OWNER="HatchetMan111"
REPO_NAME="UnifiLAN-LensServer"
VM_ID=""                     # leer = automatisch nächste freie ID (qm+pct)
ID_SCAN_START=240
VM_HOSTNAME="UnifLAN-LENS"
LEGACY_HOSTNAME="ntopng"     # VM-Name früherer Versionen (Find/Dup-Fallback)
VM_STORAGE="local-lvm"
VM_DISK=32                   # GB (Cloud-Image wächst per cloud-init growroot)
VM_CORES=2
VM_MEMORY=4096               # MB – ntopng + redis + RRD-Cache
VM_BRIDGE="vmbr0"            # Management-Bridge (net0)
MIRROR_BRIDGE="vmbr-spiegel" # Monitoring-Bridge (net1, keine IP am Gast)
MIRROR_PORT=""               # optional: physische Host-NIC in der Mirror-Bridge
                             # (das Kabel vom UniFi-Mirror-Zielport endet hier)
SINGLE_NIC=false             # Host mit nur EINER physischen NIC: Mirror-NIC
                             # hängt an der Management-Bridge (vmbr0)
LOCAL_NETS=""                # optional: weitere lokale Netze, z. B. "10.0.0.0/8"
VM_IP="dhcp"                 # oder statisch, z. B. 192.168.1.60/24
VM_GATEWAY=""                # nur bei statischer IP nötig
PORT=3000                    # ntopng-Web-UI (HTTP, nur LAN-intern nutzen!)
MGMT_MAC=""
MIRROR_MAC=""
NTOP_DEB="https://packages.ntop.org/apt-stable/bookworm/all/apt-ntop-stable.deb"
CLOUD_IMAGE_URL="https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-generic-amd64.qcow2"
CLOUD_IMAGE_SUMS="https://cloud.debian.org/images/cloud/bookworm/latest/SHA512SUMS"
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
FORCE_RECREATE=false
ASSUME_YES=false
TMP_DIR=""
SSH_KEY=""
VM_ROOT_PASSWORD=""          # bei Install generiert; bei --update bleibt er
HOST_DNS=""
INTERFACES_FILE="${INTERFACES_FILE:-/etc/network/interfaces}"
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/UnifiLAN-LensServer/main/install/ntopng.sh)"'

SSH_OPTS_BASE=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
               -o ConnectTimeout=10 -o BatchMode=yes -o LogLevel=ERROR)

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Vollständiges Log mitschneiden (Debugging-Anforderung) ─────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    # if statt [[ ]] && – sonst gibt cleanup() bei leerem TMP_DIR Exit-Code 1
    # zurück und überschreibt den eigentlichen Exit-Status des Scripts.
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${VM_ID:-}" ]] && qm status "$VM_ID" &>/dev/null; then
        info "VM-Setup-Log (falls schon erreichbar):"
        vm_ssh "$(get_vm_ip "$VM_ID")" "tail -n 40 /var/log/ntopng-setup.log" 2>/dev/null | sed 's/^/    /' || true
        info "VM $VM_ID wurde NICHT gelöscht – Inspektion: PVE-GUI → VM $VM_ID → Console (oder qm terminal $VM_ID)"
        info "Aufräumen: qm stop $VM_ID && qm destroy $VM_ID --purge"
    fi
    if [[ -n "${VM_ROOT_PASSWORD:-}" ]]; then
        info "VM-Root-Passwort (Console-Login, falls VM existiert): $VM_ROOT_PASSWORD"
    fi
    if [[ -n "${MGMT_MAC:-}" ]]; then
        info "Management-MAC der VM: $MGMT_MAC (im DHCP-Server nach der Lease-IP suchen)"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
find_free_id() {
    # ID-Kollisionen mit CTs UND VMs vermeiden (fehlende Tools werden
    # still übersprungen – im Harness gibt es z. B. kein pct).
    local id="$ID_SCAN_START" occupied=false
    while true; do
        occupied=false
        if command -v qm >/dev/null 2>&1 && qm list 2>/dev/null | awk '{print $1}' | grep -qx "$id"; then
            occupied=true
        fi
        if ! $occupied && command -v pct >/dev/null 2>&1 \
                && pct list 2>/dev/null | awk '{print $1}' | grep -qx "$id"; then
            occupied=true
        fi
        if ! $occupied; then
            break
        fi
        id=$((id + 1))
    done
    echo "$id"
}

find_vm_id_by_hostname() {
    # Aktueller VM-Name zuerst, sonst Legacy-Name früherer Versionen
    # (z. B. die auf ProxSmartHome unter 'ntopng' angelegte VM 240).
    local id=""
    id=$(qm list 2>/dev/null | awk -v h="$VM_HOSTNAME" '$2==h {print $1; exit}' || true)
    if [[ -z "$id" && "$VM_HOSTNAME" != "$LEGACY_HOSTNAME" ]]; then
        id=$(qm list 2>/dev/null | awk -v h="$LEGACY_HOSTNAME" '$2==h {print $1; exit}' || true)
    fi
    echo "$id"
}

get_vm_ip() {
    # qm guest exec liefert JSON ("out-data":"10.0.0.5\n") – das \n ist ein
    # LITERALES Escape in der Ausgabe und muss entfernt werden (sonst landet
    # es in der Summary-URL); || true INNERHALB der Substitution (Grube:
    # pipefail + qm-Fehler würde die Substitution töten).
    # Fallback ohne Guest-Agent: Die Management-MAC ist bekannt – wer im
    # LAN per DHCP eine IP bekam, taucht in der Neighbor-Tabelle der Bridge
    # auf. Das rettet den Erststart, falls der Agent im Image (noch) nicht
    # läuft (Live-Fund ProxSmartHome: nach 120 s keine Agent-Antwort).
    # IPv4 bevorzugen: `hostname -I` liefert zuerst die IPv6-Link-Local-
    # Adresse (fe80::…, aus der MAC gebildet), BEVOR DHCPv4 durch ist
    # (Live-Fund ProxSmartHome). Reihenfolge: IPv4 (Agent) → IPv4 (Neighbor)
    # → fe80-Link-Local (Agent/Neighbor) als letzte Zuflucht für SSH mit Zone.
    local out="" mac="" raw=""
    raw=$(qm guest exec "$1" -- hostname -I 2>/dev/null \
        | sed -n 's/.*"out-data":"\([^"]*\)".*/\1/p' \
        | sed 's/\\n.*//' || true)
    out=$(printf '%s' "$raw" \
        | awk '{for(i=1;i<=NF;i++) if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/){print $i; exit}}' || true)
    if [[ -z "$out" && -n "${MGMT_MAC:-}" ]]; then
        mac=$(printf '%s' "$MGMT_MAC" | tr '[:upper:]' '[:lower:]')
        out=$(ip neigh show dev "$VM_BRIDGE" 2>/dev/null \
            | awk -v m="$mac" '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {for(i=1;i<=NF;i++) if(tolower($i)==m){print $1; exit}}' || true)
    fi
    if [[ -z "$out" ]]; then
        out=$(printf '%s' "$raw" | awk '{print $1}' || true)
    fi
    if [[ -z "$out" && -n "${MGMT_MAC:-}" ]]; then
        out=$(ip neigh show dev "$VM_BRIDGE" 2>/dev/null \
            | awk -v m="$mac" '{for(i=1;i<=NF;i++) if(tolower($i)==m){print $1; exit}}' || true)
    fi
    echo "$out"
}

vm_ssh() {
    # ssh in die VM (Key von cloud-init). Nur aufrufen, wenn VM läuft + IP da.
    # IPv6-Link-Local braucht eine Zonen-ID (fe80::…%vmbr0).
    local ip="$1" cmd="$2"
    case "$ip" in
        fe80:*) ip="${ip}%${VM_BRIDGE}" ;;
    esac
    ssh "${SSH_OPTS_BASE[@]}" -i "$SSH_KEY" "root@${ip}" "$cmd"
}

vm_scp() {
    local ip="$1" src="$2" dst="$3" target=""
    case "$ip" in
        # ACHTUNG: scp will die Zone LITERAL (%vmbr0) im eckigen Host –
        # %25 ist nur die URL-Kodierung (curl, s. u.) und lässt OpenSSH
        # sonst die Zone nicht auflösen (Live-Fund ProxSmartHome).
        fe80:*) target="root@[${ip}%${VM_BRIDGE}]:${dst}" ;;
        *)      target="root@${ip}:${dst}" ;;
    esac
    scp "${SSH_OPTS_BASE[@]}" -i "$SSH_KEY" "$src" "$target"
}

ensure_vm_running() {
    # Verwaltungs-Pfade (--update/--status-IP-Teil) müssen eine GESTOPPTE VM
    # selbst starten – qm guest exec auf gestoppter VM schlägt fehl.
    local id="$1"
    if qm status "$id" 2>/dev/null | grep -q "status: running"; then
        return 0
    fi
    info "VM ist gestoppt – starte sie ..."
    qm start "$id"
    wait_for_vm_agent "$id"
}

wait_for_vm_agent() {
    # Nach qm start aktiv pollen (DHCP + qemu-guest-agent brauchen 10-60 s) –
    # nicht blind sleep (Grube 4). IPv4 sofort akzeptieren; eine reine
    # Link-Local-Adresse (fe80::) erst nach ~30 s als Notnagel (SSH mit Zone,
    # das In-VM-Setup fordert dann DHCP nach – Live-Fund ProxSmartHome).
    local id="$1" tries=0 ip="" draw=""
    info "Warte auf qemu-guest-agent + Netzwerk in der VM ..."
    while true; do
        ip=$(get_vm_ip "$id")
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            ok "VM-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ "$ip" == fe80:* && $tries -ge 15 ]]; then
            warn "Nur IPv6-Link-Local ($ip) nach ~30 s – versuche SSH über fe80%${VM_BRIDGE} (das In-VM-Setup fordert DHCP nach)"
            ok "VM-IP (Link-Local): $ip"
            return 0
        fi
        if [[ $tries -ge 120 ]]; then
            err "VM hat nach 240 s keine IP über den Guest-Agent geliefert."
            info "Prüfe: qm guest exec $id -- hostname -I   (Agent installiert?)"
            info "und DHCP am Bridge-Interface ($VM_BRIDGE) – MAC der VM: ${MGMT_MAC:-unbekannt}"
            info "Console-Check: qm terminal $id → cloud-init status / ip a / systemctl status qemu-guest-agent"
            info "Guest-Diagnose (falls Agent antwortet):"
            draw=$(qm guest exec "$id" -- ip -o addr 2>/dev/null | sed -n 's/.*"out-data":"\([^"]*\)".*/\1/p' | sed 's/\\n/\n/g' || true)
            if [[ -n "$draw" ]]; then
                printf '%s\n' "$draw" | head -n 15 | sed 's/^/    ip│ /' || true
            fi
            draw=$(qm guest exec "$id" -- cloud-init status 2>/dev/null | sed -n 's/.*"out-data":"\([^"]*\)".*/\1/p' | sed 's/\\n/\n/g' || true)
            if [[ -n "$draw" ]]; then
                printf '%s\n' "$draw" | head -n 10 | sed 's/^/    cloud-init│ /' || true
            fi
            return 1
        fi
        if [[ $((tries % 30)) -eq 0 ]]; then
            info "… noch keine IP nach ~$((tries * 2)) s (Guest-Agent oder Neighbor-Fallback, MAC ${MGMT_MAC:-?})"
        fi
        sleep "${WAIT_SLEEP_SEC:-2}"
    done
}

mac_of_net() {
    # MAC aus `qm config` für net0/net1 herauslesen (Update/Status).
    local id="$1" net="$2"
    qm config "$id" 2>/dev/null | grep -E "^${net}:" \
        | grep -oiE "([0-9a-f]{2}:){5}[0-9a-f]{2}" | head -1 || true
}

gen_mac() {
    # Lokal administrierte MAC (02:...) – stabil für die Mirror-Erkennung
    # im Gast (Interface wird per MAC identifiziert, nicht per Name).
    # MAC = 6 Oktette: 02 + 5 Zufallsbytes (10 Hex-Zeichen!).
    local hex=""
    hex=$(openssl rand -hex 5 2>/dev/null || true)
    if [[ -z "$hex" || ${#hex} -ne 10 ]]; then
        hex=$(printf '%02x%02x%02x%02x%02x' $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)))
    fi
    echo "02:${hex:0:2}:${hex:2:2}:${hex:4:2}:${hex:6:2}:${hex:8:2}"
}

validate_ifname() {
    # Linux-IFNAMSIZ = 15 Zeichen; Bridge-/Port-Namen hart auf erlaubte
    # Zeichen prüfen, bevor sie in /etc/network/interfaces landen.
    [[ "$1" =~ ^[A-Za-z0-9._-]{1,15}$ ]]
}

physical_nics() {
    # Echte steckbare NICs des Hosts: haben einen /sys-Device-Link (PCI/USB)
    # und sind kein WLAN (phy80211) – veth/tap/vmbr/tun/fliegen raus.
    local d iface out=""
    for d in /sys/class/net/*; do
        iface=$(basename "$d")
        case "$iface" in
            lo|vmbr*|veth*|tap*|tun*|docker*|br-*|virbr*|wl*) continue ;;
        esac
        [[ -e "$d/phy80211" ]] && continue
        [[ -L "$d/device" ]] || continue
        out="${out} ${iface}"
    done
    echo "${out# }"
}

auto_single_nic() {
    # Host mit genau EINER physischen NIC: statt abzubrechen automatisch in
    # den Single-NIC-Modus wechseln (mit Warnung). Rückgabe 1 = nicht möglich
    # (mehrere/keine physischen NICs) → Aufrufer entscheidet (die).
    local phys=""
    phys=$(physical_nics)
    if [[ -z "$phys" || "$phys" == *" "* ]]; then
        return 1
    fi
    warn "$1"
    warn "Dieser Host hat nur eine physische NIC ($phys) – schalte automatisch in den Single-NIC-Modus (Mirror-NIC an $VM_BRIDGE, UniFi-Ziel = Host-Uplink-Port)."
    SINGLE_NIC=true
    MIRROR_PORT=""
    MIRROR_BRIDGE="$VM_BRIDGE"
    ok "Single-NIC-Modus: Mirror-NIC (net1) an Management-Bridge $VM_BRIDGE"
    return 0
}

ensure_mirror_bridge() {
    header "🌉 Mirror-Bridge $MIRROR_BRIDGE"
    validate_ifname "$MIRROR_BRIDGE" || die "Ungültiger Bridge-Name: $MIRROR_BRIDGE"
    if [[ -n "$MIRROR_PORT" ]]; then
        validate_ifname "$MIRROR_PORT" || die "Ungültiger Port-Name: $MIRROR_PORT"
        if ! ip link show dev "$MIRROR_PORT" >/dev/null 2>&1; then
            if auto_single_nic "Mirror-Port '$MIRROR_PORT' existiert auf diesem Host nicht."; then
                return 0
            fi
            die "Mirror-Port '$MIRROR_PORT' existiert auf diesem Host nicht.\n  Physische NICs dieses Hosts: $(physical_nics)\n  Mit --mirror-port <name aus der Liste> oder --single-nic neu starten:\n    ${ONE_LINER} --single-nic"
        fi
        if [[ -e "/sys/class/net/${VM_BRIDGE}/brif/${MIRROR_PORT}" ]]; then
            if auto_single_nic "Mirror-Port '$MIRROR_PORT' ist bereits Member der Management-Bridge $VM_BRIDGE – eine NIC kann nicht in zwei Bridges hängen."; then
                return 0
            fi
            die "Mirror-Port '$MIRROR_PORT' ist bereits Member der Management-Bridge $VM_BRIDGE – eine NIC kann nicht in zwei Bridges hängen.\n  Für Single-NIC-Hosts stattdessen:  ${ONE_LINER} --single-nic"
        fi
    fi
    if [[ "$MIRROR_BRIDGE" == "$VM_BRIDGE" ]]; then
        warn "Management- und Mirror-NIC hängen an derselben Bridge ($VM_BRIDGE) – für den Mirror-Empfang ist eine dedizierte NIC/Bridge sauberer (UniFi-Mirror-Zielport muss physisch ankommen)."
    fi
    if ip link show dev "$MIRROR_BRIDGE" >/dev/null 2>&1; then
        ok "Bridge $MIRROR_BRIDGE existiert bereits"
        if [[ -n "$MIRROR_PORT" ]] && ! grep -qE "bridge-ports.*(^|[[:space:]])$MIRROR_PORT([[:space:]]|$)" "$INTERFACES_FILE" 2>/dev/null; then
            warn "Bridge existiert, Port $MIRROR_PORT ist in der Stanza nicht als bridge-ports eingetragen – ggf. in der PVE-GUI unter Node → Netzwerk prüfen."
        fi
        return 0
    fi
    local ports="none"
    if [[ -n "$MIRROR_PORT" ]]; then
        ports="$MIRROR_PORT"
    fi
    mkdir -p "$(dirname "$INTERFACES_FILE")"
    touch "$INTERFACES_FILE"
    if ! grep -qE "^auto[[:space:]]+${MIRROR_BRIDGE}$" "$INTERFACES_FILE"; then
        cat >> "$INTERFACES_FILE" <<EOF

auto $MIRROR_BRIDGE
iface $MIRROR_BRIDGE inet manual
        bridge-ports $ports
        bridge-stp off
        bridge-fd 0
EOF
        ok "Bridge-Stanza in $INTERFACES_FILE eingetragen (bridge-ports $ports)"
    fi
    if command -v ifup >/dev/null 2>&1; then
        ifup "$MIRROR_BRIDGE" 2>/dev/null || warn "ifup $MIRROR_BRIDGE fehlgeschlagen – nach der Installation einmal 'ifreload -a' ausführen."
    else
        warn "ifup nicht gefunden – Bridge mit 'ifreload -a' aktivieren."
    fi
    if ip link show dev "$MIRROR_BRIDGE" >/dev/null 2>&1; then
        ok "Bridge $MIRROR_BRIDGE ist aktiv"
    else
        warn "Bridge $MIRROR_BRIDGE noch nicht aktiv – vor dem UniFi-Mirror ggf. 'ifreload -a' auf dem Host ausführen."
    fi
    if [[ -z "$MIRROR_PORT" && "$MIRROR_BRIDGE" != "$VM_BRIDGE" ]]; then
        warn "Keine physische Mirror-NIC in der Bridge: Der UniFi-Mirror-Zielport braucht ein Kabel in eine Host-NIC (Installation mit --mirror-port <nic> wiederholen oder NIC in der PVE-GUI der Bridge $MIRROR_BRIDGE zuordnen)."
    fi
}

verify_vm_dns() {
    # apt/Downloads in der VM brauchen Namensauflösung – flaky DNS abfangen
    # (3 Erfolge in Folge; sonst Fallback + Freeze, Grube 11/11a).
    local ip="$1" ok_count=0 tries=0
    info "Prüfe DNS in der VM (3x hintereinander) ..."
    while true; do
        if vm_ssh "$ip" "getent hosts cloud.debian.org packages.ntop.org >/dev/null 2>&1"; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS in der VM funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS in der VM defekt – schreibe Fallback-Nameserver ($ns_list)"
    vm_ssh "$ip" "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf
        mkdir -p /etc/dhcp/dhclient-enter-hooks.d
        printf 'make_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns"
    if vm_ssh "$ip" "getent hosts cloud.debian.org packages.ntop.org >/dev/null 2>&1"; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt"
        return 0
    fi
    die "DNS in der VM weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: qm guest exec $VM_ID -- getent hosts cloud.debian.org\n  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

wait_for_ssh() {
    # SSH-Key-Login probieren, bis der Cloud-Init-User bereit ist.
    local ip="$1" tries=0
    info "Warte auf SSH-Zugang (cloud-init) ..."
    while true; do
        if vm_ssh "$ip" "echo ssh-ok" 2>/dev/null | grep -q "ssh-ok"; then
            ok "SSH-Zugang steht"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 90 ]]; then
            err "SSH-Login nach 180 s nicht möglich (Cloud-Init fertig?)."
            info "Prüfe: qm console $VM_ID   (PVE-GUI noVNC) – Login-Fehler dort lesen."
            return 1
        fi
        sleep 2
    done
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): erstes Argument nach dem Script-String landet in $0 –
    # Optionen dennoch erkennen ($0-Fallback). ACHTUNG Live-Fund: bei der
    # üblichen Aufrufform `bash -c "..." -- --option wert` ist $0 exakt "--"
    # und muss wie ein Separator übersprungen werden (nicht als Option werten).
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --)              i=$((i+1)) ;;
            --id)            VM_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)      VM_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)       VM_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --disk)          VM_DISK="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)         VM_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)        VM_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)        VM_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --mirror-bridge) MIRROR_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --mirror-port)   MIRROR_PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --single-nic)    SINGLE_NIC=true; i=$((i+1)) ;;
            --local-nets)    LOCAL_NETS="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --ip)            VM_IP="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --gateway)       VM_GATEWAY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --port)          PORT="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --force)         FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)        ASSUME_YES=true; i=$((i+1)) ;;
            --update)        UPDATE=true; i=$((i+1)) ;;
            --uninstall)     UNINSTALL=true; i=$((i+1)) ;;
            --status)        STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)         set -x; i=$((i+1)) ;;
            --help|-h)       print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (--help zeigt alle Optionen)" ;;
        esac
    done
}

print_help() {
    cat <<EOF
📡 ntopng – Proxmox-Installer (Netzwerk-Tiefenansicht als VM mit Mirror-NIC)

Installation:   bash -c "\$(wget -qLO - https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/main/install/ntopng.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --mirror-port enp3s0f1):
  --id ID              VM-ID (Default: nächste freie ab 240, CTs+VMs)
  --hostname NAME      VM-Name/Hostname (Default: UnifLAN-LENS)
  --storage NAME       Storage für Disk (Default: local-lvm)
  --disk GB            Disk-Größe (Default: 32)
  --cores N            vCPUs (Default: 2)
  --memory MB          RAM (Default: 4096)
  --bridge BR          Management-Bridge net0 (Default: vmbr0)
  --mirror-bridge BR   Mirror-Bridge net1, keine IP (Default: vmbr-spiegel,
                       wird bei Bedarf inkl. Stanza in /etc/network/interfaces angelegt)
  --mirror-port NIC    Physische Host-NIC in der Mirror-Bridge, an der das Kabel
                       vom UniFi-Mirror-Zielport endet (empfohlen, z. B. enp3s0f1)
  --single-nic         Host hat nur EINE physische NIC: Mirror-NIC (net1) hängt
                       an der Management-Bridge; UniFi-Mirror-Ziel = der
                       Switch-Port, an dem dieser Host selbst hängt
  --local-nets LISTE   Weitere lokale Netze für ntopng, z. B. "10.0.0.0/8"
  --ip CIDR            Statt DHCP, z. B. 192.168.1.60/24 (+ --gateway …)
  --gateway GW         Gateway für statische IP
  --port PORT          ntopng-Web-UI-Port (Default: 3000, HTTP nur LAN-intern!)
  --force              Vorhandene VM mit gleichem Hostname löschen und neu anlegen
  --yes / -y           Rückfragen überspringen
  --update             ntopng/redis in der VM erneuern (Daten/Prefs bleiben)
  --uninstall          VM stoppen und löschen (Mirror-Bridge bleibt bestehen)
  --status             Status anzeigen
  --debug              Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --debug
EOF
}

# ── In-VM-Setup-Script (idempotent) ────────────────────────────────────────
# QUOTETER Heredoc ('INNEREOF'): keine Host-Expansion – Werte kommen als
# Umgebungsvariablen via ssh env (Grube 14a: kein Doppel-Escaping).
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# ntopng In-VM-Setup (idempotent – safe für Update & Re-Run)
# Installiert: ntop-APT-Repo (stable) + ntopng + redis, konfiguriert ntopng
# auf die Mirror-NIC (net1, per MAC erkannt) mit HTTP-UI auf ${PORT}.
# =============================================================================
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C

echo ">>> DNS der VM härten (DHCP kann resolv.conf zerschießen) ..."
mkdir -p /etc/dhcp/dhclient-enter-hooks.d
printf '# ntopng-VM: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns
if ! getent hosts packages.ntop.org >/dev/null 2>&1; then
    printf 'nameserver %s\n' ${HOST_DNS:-1.1.1.1} > /etc/resolv.conf
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' >> /etc/resolv.conf
fi

echo ">>> IPv4 auf der Management-NIC sicherstellen (nötig für apt/Internet) ..."
# Falls cloud-init kein DHCPv4 konfiguriert hat (Live-Fund ProxSmartHome:
# nur fe80 auf der NIC), hier per DHCP-Client nachhelfen – Mirror-NIC (per
# MAC) aussparen, die bekommt bewusst keine IP.
if ! ip -o -4 addr show scope global 2>/dev/null | grep -q "inet "; then
    MIRROR_WANT_EARLY=$(printf '%s' "${MIRROR_MAC:-}" | tr '[:upper:]' '[:lower:]')
    for d in /sys/class/net/*; do
        iface=$(basename "$d")
        [[ "$iface" == "lo" ]] && continue
        mac=$(cat "$d/address" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)
        if [[ -n "$MIRROR_WANT_EARLY" && "$mac" == "$MIRROR_WANT_EARLY" ]]; then
            continue
        fi
        echo "    keine IPv4 – DHCP-Versuch auf $iface ..."
        # Ausgabe sichtbar lassen (Setup-Log): DHCP-Erfolg/-Fehler ist die
        # entscheidende Diagnose, ob Gast- oder UniFi-Seite klemmt.
        if command -v dhclient >/dev/null 2>&1; then
            timeout 30 dhclient -v "$iface" || true
        elif command -v dhcpcd >/dev/null 2>&1; then
            timeout 30 dhcpcd -w "$iface" || true
        else
            echo "    weder dhclient noch dhcpcd im Image vorhanden"
        fi
        break
    done
fi
if ip -o -4 addr show scope global 2>/dev/null | grep -q "inet "; then
    echo "    IPv4 vorhanden: $(ip -o -4 addr show scope global 2>/dev/null | awk '{print $4}' | head -1)"
else
    echo "    WARNUNG: weiterhin keine IPv4 – apt-Schritte werden ohne Netz fehlschlagen (DHCP/UniFi-Link prüfen)"
    echo "    Netzwerkzustand der VM zur Diagnose:"
    ip -o addr show 2>/dev/null | head -n 20 || true
    ip route show 2>/dev/null || true
    cloud-init status 2>/dev/null || true
fi

wait_for_apt_lock() {
    # apt-daily/unattended-upgrades im Hintergrund hält sonst den dpkg-Lock
    # und unsere apt-Aufrufe sterben mit Exit 100 (Live-Fund ProxSmartHome).
    # Vor jedem apt Schritt kurz warten, bis kein apt/dpkg mehr läuft.
    local tries=0
    while pgrep -x apt-get >/dev/null 2>&1 || pgrep -x apt >/dev/null 2>&1 || pgrep -x dpkg >/dev/null 2>&1; do
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            echo "    WARNUNG: apt/dpkg-Lock nach ~120 s immer noch gehalten – mache weiter (apt-Meldung wird sichtbar)"
            return 0
        fi
        echo "    warte auf apt-Lock (anderer apt/dpkg-Prozess läuft) ..."
        sleep "${WAIT_SLEEP_SEC:-2}"
    done
}

echo ">>> Basis-Pakete (Guest-Agent, Zeit, Capture-Tools) ..."
wait_for_apt_lock
apt-get update -qq
apt-get install -y -qq qemu-guest-agent ca-certificates curl wget iproute2 ethtool >/dev/null
systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true
systemctl enable --now systemd-timesyncd >/dev/null 2>&1 || true

echo ">>> Mirror-NIC erkennen (per MAC ${MIRROR_MAC:-?}) ..."
MIRROR_WANT=$(printf '%s' "${MIRROR_MAC:-}" | tr '[:upper:]' '[:lower:]')
MIRROR_IFACE=""
for d in /sys/class/net/*; do
    iface=$(basename "$d")
    [[ "$iface" == "lo" ]] && continue
    mac=$(cat "$d/address" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)
    if [[ -n "$MIRROR_WANT" && "$mac" == "$MIRROR_WANT" ]]; then
        MIRROR_IFACE="$iface"
        break
    fi
done
if [[ -z "$MIRROR_IFACE" ]]; then
    # Fallback: erstes Interface OHNE IPv4-Adresse (die Mirror-NIC bekommt
    # per Design keine IP) – sonst erstes Nicht-lo-Interface.
    for d in /sys/class/net/*; do
        iface=$(basename "$d")
        [[ "$iface" == "lo" ]] && continue
        if ! ip -4 addr show dev "$iface" 2>/dev/null | grep -q "inet "; then
            MIRROR_IFACE="$iface"
            break
        fi
    done
fi
if [[ -z "$MIRROR_IFACE" ]]; then
    for d in /sys/class/net/*; do
        iface=$(basename "$d")
        [[ "$iface" != "lo" ]] && { MIRROR_IFACE="$iface"; break; }
    done
fi
if [[ -z "$MIRROR_IFACE" ]]; then
    echo "FEHLER: Keine Mirror-NIC gefunden (/sys/class/net nur lo?)."
    echo "  Interfaces: $(ls /sys/class/net)"
    exit 8
fi
echo "    Mirror-NIC: $MIRROR_IFACE (MAC $(cat "/sys/class/net/$MIRROR_IFACE/address" 2>/dev/null))"

# Management-Netz für --local-networks (alles andere wäre sonst „remote"):
MGMT_IFACE=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -1)
LOCAL_AUTO=""
if [[ -n "$MGMT_IFACE" ]]; then
    LOCAL_AUTO=$(ip -o -4 addr show dev "$MGMT_IFACE" 2>/dev/null | awk '{print $4}' | head -1 || true)
fi
LOCAL_NETS_ALL="${LOCAL_AUTO:-}"
if [[ -n "${LOCAL_NETS:-}" ]]; then
    if [[ -n "$LOCAL_NETS_ALL" ]]; then
        LOCAL_NETS_ALL="${LOCAL_NETS_ALL},${LOCAL_NETS}"
    else
        LOCAL_NETS_ALL="${LOCAL_NETS}"
    fi
fi
echo "    Lokale Netze: ${LOCAL_NETS_ALL:-<Auto-Erkennung durch ntopng>}"

echo ">>> ntop-APT-Repo (stable, bookworm) eintragen ..."
cd /tmp
curl -fsSL --retry 3 "${NTOP_DEB_URL:-https://packages.ntop.org/apt-stable/bookworm/all/apt-ntop-stable.deb}" -o apt-ntop-stable.deb
# Ausgabe sichtbar lassen: postinst macht apt update – Fehler sonst unsichtbar
wait_for_apt_lock
apt-get install -y -qq ./apt-ntop-stable.deb
rm -f ./apt-ntop-stable.deb
# Das Paket legt ntop-stable.list an (NICHT ntop.list – Live-Fund); wir
# akzeptieren jede ntop*.list, damit Paket-Umbenennungen nicht brechen.
if ! compgen -G "/etc/apt/sources.list.d/ntop*.list" >/dev/null; then
    echo "FEHLER: ntop-Repo fehlt (keine /etc/apt/sources.list.d/ntop*.list)."
    echo "  Prüfe: ls /etc/apt/sources.list.d/  + cat /etc/apt/sources.list.d/ntop* 2>/dev/null"
    exit 9
fi

echo ">>> ntopng + redis installieren ..."
wait_for_apt_lock
apt-get update -qq
wait_for_apt_lock
apt-get install -y -qq ntopng
ntopng --version | head -1 || true
systemctl enable redis-server.service >/dev/null 2>&1 \
    || systemctl enable redis.service >/dev/null 2>&1 || true

echo ">>> ntopng konfigurieren (Mirror-NIC $MIRROR_IFACE, HTTP-Port ${PORT}) ..."
mkdir -p /etc/ntopng/ntopng.conf.d /var/lib/ntopng
# Das Debian-Paket legt eine Default-Conf mit HTTPS (3001) an – für die
# einfache LAN-UI auf HTTP (3000) umschalten (URL bleibt LAN-intern!).
if [[ ! -f /etc/ntopng/ntopng.conf ]]; then
    printf -- '-w=0\n-W=3001\n' > /etc/ntopng/ntopng.conf
fi
sed -i -E "s/^ *-w=.*/-w=${PORT}/; s/^ *-W=.*/-W=0/" /etc/ntopng/ntopng.conf
cat > /etc/ntopng/ntopng.conf.d/10-mirror.conf <<CONFEOF
-i=$MIRROR_IFACE
--redis=127.0.0.1:6379
-d=/var/lib/ntopng
$( [[ -n "$LOCAL_NETS_ALL" ]] && printf -- '--local-networks=%s\n' "$LOCAL_NETS_ALL")
--max-num-flows=131072
CONFEOF
printf '%s\n' "$MIRROR_IFACE" > /etc/ntopng/mirror-iface.name

# Mirror-NIC hochfahren + promiscuous (auch bei gespiegeltem Unicast) –
# per systemd-Drop-in bei jedem Start, Offloads für saubere Zähler aus.
# WICHTIG 'up': die NIC hat keine IP-Config (cloud-init lässt sie DOWN),
# pcap-Open auf down -> "Unable to open interface … [22] Invalid argument"
# und ntopng beendet sich vor dem Webserver-Start (Live-Fund ProxSmartHome).
mkdir -p /etc/systemd/system/ntopng.service.d
cat > /etc/systemd/system/ntopng.service.d/mirror.conf <<UNITEEOF
[Service]
ExecStartPre=-/bin/ip link set dev $MIRROR_IFACE up promisc on
ExecStartPre=-/bin/sh -c 'ethtool -K $MIRROR_IFACE gro off gso off tso off rx off tx off >/dev/null 2>&1 || true'
UNITEEOF
ip link set dev "$MIRROR_IFACE" up promisc on 2>/dev/null || true

echo ">>> Services aktivieren (redis + ntopng) ..."
systemctl daemon-reload
systemctl enable ntopng.service >/dev/null 2>&1 || true
systemctl restart redis-server.service 2>/dev/null \
    || systemctl restart redis.service 2>/dev/null || true
systemctl restart ntopng.service

echo ">>> Setup abgeschlossen. Log: /var/log/ntopng-setup.log"
echo "    Mirror-NIC: $MIRROR_IFACE"
INNEREOF
}

run_inner_setup() {
    local ip="$1"
    header "⚙️  Installation in der VM $VM_ID (ntopng + redis)"
    # DNS des Hosts in die VM bringen (dort resolvert das Setup garantiert –
    # der DHCP-DNS des Zielnetzes kann flaky sein, siehe verify_vm_dns).
    HOST_DNS=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
               | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    write_inner_script
    vm_scp "$ip" "$TMP_DIR/setup-inner.sh" "/root/setup-inner.sh"
    # tee-Pipe-Grube: exit ${PIPESTATUS[0]} rechnet im remote-bash – deshalb
    # der remote-Aufruf als EIN String-Argument (Expansion remote).
    vm_ssh "$ip" "env PORT=\"$PORT\" HOST_DNS=\"$HOST_DNS\" MIRROR_MAC=\"$MIRROR_MAC\" MGMT_MAC=\"$MGMT_MAC\" LOCAL_NETS=\"$LOCAL_NETS\" NTOP_DEB_URL=\"$NTOP_DEB\" \
        bash /root/setup-inner.sh 2>&1 | tee /var/log/ntopng-setup.log; exit \${PIPESTATUS[0]}"
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ip="$1" tries=0 code=""

    header "✅ Verifikation"

    # redis läuft (Unit-Name je nach Release redis-server oder redis)
    tries=0
    while true; do
        if vm_ssh "$ip" "systemctl is-active --quiet redis-server.service || systemctl is-active --quiet redis.service" 2>/dev/null; then
            ok "redis läuft (ntopng-Speicher-Backend)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "redis läuft nicht.\n  Debug: qm guest exec $VM_ID -- journalctl -u redis-server -e"
        fi
        sleep 2
    done

    # ntopng-Dienst aktiv?
    tries=0
    while ! vm_ssh "$ip" "systemctl is-active --quiet ntopng.service" 2>/dev/null; do
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            die "ntopng.service läuft nicht.\n  Debug: qm guest exec $VM_ID -- journalctl -u ntopng -e"
        fi
        sleep 2
    done
    ok "Service ntopng.service läuft"

    # Web-UI antwortet (in der VM UND von außen; ntopng liefert 200 oder
    # einen Redirect auf die Login-Seite – beides ist „erreichbar“).
    # Erststart kann auf ausgelasteten Hosts >60 s dauern (Live-Fund
    # ProxSmartHome: Service aktiv, HTTP nach 60 s noch 000) → 180 s geben.
    tries=0
    while true; do
        code=$(vm_ssh "$ip" "curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:${PORT}/" || true)
        if [[ "$code" == "200" || "$code" == "302" ]]; then
            ok "ntopng antwortet in der VM (HTTP $code auf Port $PORT)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 90 ]]; then
            err "ntopng antwortet nicht (letzter HTTP-Code: ${code:-unbekannt})."
            info "ntopng-Diagnose aus der VM (Journal + lauschende Ports):"
            vm_ssh "$ip" "journalctl -u ntopng -n 40 --no-pager 2>/dev/null; echo ---PORTS---; ss -tlnp 2>/dev/null | head -n 25" 2>/dev/null | sed 's/^/    /' || true
            die "ntopng Web-UI nicht erreichbar (s. Diagnose oben).\n  Debug: qm guest exec $VM_ID -- journalctl -u ntopng -e"
        fi
        if [[ $((tries % 30)) -eq 0 ]]; then
            info "… Web-UI noch nicht bereit nach ~$((tries * 2)) s (ntopng-Erststart kann dauern)"
        fi
        sleep "${WAIT_SLEEP_SEC:-2}"
    done

    # War die Management-IP nur Link-Local, hat das In-VM-Setup evtl. eine
    # IPv4 nachgefordert – für den Host-Check frisch auflösen.
    if [[ "$ip" == fe80:* ]]; then
        local refreshed_ip=""
        refreshed_ip=$(get_vm_ip "$VM_ID")
        if [[ "$refreshed_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            ip="$refreshed_ip"
            ok "VM-IP nach Setup: $ip (IPv4)"
        fi
    fi
    local curl_host="$ip"
    case "$ip" in
        fe80:*) curl_host="[${ip}%25${VM_BRIDGE}]" ;;
    esac

    tries=0
    while true; do
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "http://${curl_host}:${PORT}/" || true)
        if [[ "$code" == "200" || "$code" == "302" ]]; then
            ok "ntopng vom Proxmox-Host erreichbar (http://${curl_host}:${PORT}/)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 45 ]]; then
            die "ntopng vom Host aus nicht erreichbar (HTTP-Code: ${code:-unbekannt}).\n  Firewall am Router/PVE? Port $PORT auf die VM freigeben."
        fi
        sleep "${WAIT_SLEEP_SEC:-2}"
    done

    # Mirror-NIC + erste Pakete? (kein Die – der UniFi-Mirror wird oft erst
    # NACH der Installation verkabelt; dann ist Zählerstand 0 korrekt.)
    local miface pkts
    miface=$(vm_ssh "$ip" "cat /etc/ntopng/mirror-iface.name 2>/dev/null" 2>/dev/null | head -1 || true)
    if [[ -n "$miface" && "$miface" =~ ^[A-Za-z0-9._-]+$ ]]; then
        pkts=$(vm_ssh "$ip" "cat /sys/class/net/${miface}/statistics/rx_packets 2>/dev/null" 2>/dev/null | head -1 || true)
        if [[ "${pkts:-0}" =~ ^[0-9]+$ ]] && [[ "$pkts" -gt 0 ]]; then
            ok "Mirror-NIC $miface empfängt Verkehr ($pkts Pakete) – UniFi-Mirror liefert"
        else
            warn "Mirror-NIC $miface: noch 0 empfangene Pakete."
            warn "UniFi-Port-Mirroring + Kabel Switch-Mirror-Zielport → Host-NIC in Bridge $MIRROR_BRIDGE prüfen (siehe README)."
        fi
    else
        warn "Mirror-NIC-Name aus der VM nicht lesbar – in der UI unter Interfaces prüfen."
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "🔎 $VM_HOSTNAME ist bereit!"

    local ip
    ip=$(get_vm_ip "$VM_ID")
    if [[ -z "$ip" ]]; then
        ip="<VM-IP>"
    fi

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Web-UI:     http://${ip}:${PORT}/   (Login: admin / admin)${NC}"
    echo -e "  ${GREEN}  🔑 VM-Root-PW: ${VM_ROOT_PASSWORD:-<unverändert>}  (nur für die Rescue-Konsole)${NC}"
    echo -e "  ${GREEN}  🌉 Mirror:     NIC2 = Bridge $MIRROR_BRIDGE (MAC $MIRROR_MAC)${NC}"
    echo -e "  ${GREEN}  📁 Daten:      /var/lib/ntopng + redis (in der VM)${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte:${NC}"
    echo "  1. Web-UI öffnen → Login admin/admin → SOFORT eigenes Passwort setzen"
    echo "     (Menu → Settings → Users)."
    echo "  2. UniFi: eine Switch-Port-Mirroring-Regel anlegen:"
    echo "       Quelle:      Uplink-Port zum Gateway/Router (beide Richtungen)"
    if $SINGLE_NIC; then
        echo "       Ziel:        der Switch-Port, an dem DIESER Proxmox-Host hängt"
        echo "                    (Single-NIC-Modus: Die Spiegel-Kopien kommen über die"
        echo "                     Host-Uplink-Leitung in Bridge $MIRROR_BRIDGE zurück und"
        echo "                     werden dort an die Monitor-NIC der VM geflutet.)"
    else
        echo "       Ziel:        freier Switch-Port, per Kabel verbunden mit der"
        echo "                    Mirror-NIC dieses Proxmox-Hosts (Bridge $MIRROR_BRIDGE)"
        if [[ -n "$MIRROR_PORT" ]]; then
            echo "       (Mirror-NIC auf dem Host: $MIRROR_PORT)"
        else
            echo "                    Hinweis: Installations-Host ohne --mirror-port –"
            echo "                    dedizierte NIC der Bridge $MIRROR_BRIDGE in der PVE-GUI zuordnen."
        fi
    fi
    echo "  3. Nach wenigen Sekunden erscheinen Clients/Flows/Top-Talker in der UI."
    echo "     >1 eigene VLANs? In ntopng unter Settings → Interfaces → Local networks"
    echo "     die LAN-CIDRs eintragen."
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  VM-Logs:   qm guest exec ${VM_ID} -- journalctl -u ntopng -e"
    echo ""
    warn "Hinweis: Web-UI läuft über HTTP (Port $PORT) – nur im LAN/VPN nutzen,"
    warn "nie ohne Schutz ins Internet exponieren. admin/admin sofort ändern!"
    warn "Spiegel-Volumen > Zielport-Speed (z. B. 2,5G-LAN → 1G-Mirror) verwirft Kopien – Statistik bleibt trotzdem brauchbar."
}

# ── Cloud-Image ────────────────────────────────────────────────────────────
# Setzt CLOUD_IMG_FILE (global) – NICHT per $(...) aufrufen, sonst würden die
# Log-Zeilen in die Variable eingesaugt statt ausgegeben.
ensure_cloud_image() {
    header "🧱 Debian-12-Cloud-Image (vollautomatisch, kein Install-Menü)"
    local img_dir="/var/lib/vz/template/cloud"
    local img_file="${img_dir}/debian-12-generic-amd64.qcow2"
    CLOUD_IMG_FILE="$img_file"
    mkdir -p "$img_dir"
    if [[ -f "$img_file" ]]; then
        info "Cloud-Image vorhanden – prüfe SHA-512 ..."
        local tmp_sums expected actual
        tmp_sums=$(mktemp)
        if wget -qO "$tmp_sums" "$CLOUD_IMAGE_SUMS" 2>/dev/null \
            && expected=$(grep -F " debian-12-generic-amd64.qcow2" "$tmp_sums" | awk '{print $1}') \
            && [[ -n "$expected" ]]; then
            actual=$(sha512sum "$img_file" | awk '{print $1}')
            if [[ "$actual" == "$expected" ]]; then
                ok "Cloud-Image verifiziert (SHA-512)"
                rm -f "$tmp_sums"
                return 0
            fi
            warn "SHA-512 weicht ab – lade das Image neu ..."
            rm -f "$img_file"
        fi
        rm -f "$tmp_sums"
    fi
    info "Lade Cloud-Image (${CLOUD_IMAGE_URL}) ..."
    wget -qO "${img_file}.part" "$CLOUD_IMAGE_URL"
    local expected actual
    expected=$(wget -qO- "$CLOUD_IMAGE_SUMS" | grep -F " debian-12-generic-amd64.qcow2" | awk '{print $1}' || true)
    if [[ -z "$expected" ]]; then
        die "SHA-512-Summe für das Cloud-Image nicht gefunden (${CLOUD_IMAGE_SUMS})."
    fi
    actual=$(sha512sum "${img_file}.part" | awk '{print $1}')
    if [[ "$actual" != "$expected" ]]; then
        die "Cloud-Image-SHA-512 stimmt NICHT:\n  erwartet: $expected\n  erhalten: $actual\n  Download wiederholen oder Mirror prüfen."
    fi
    mv "${img_file}.part" "$img_file"
    ok "Cloud-Image geladen + SHA-512 verifiziert"
}

ensure_storage() {
    # Preflight VOR jeder Mutation (Live-Fund ProxSmartHome: 'local-lvm' auf
    # dem Host nicht vorhanden → qm create lief schon, Disk-Import knallte).
    if ! command -v pvesm >/dev/null 2>&1; then
        warn "pvesm nicht gefunden – Storage-Prüfung übersprungen."
        return 0
    fi
    local status_out present=""
    status_out=$(pvesm status 2>/dev/null || true)
    if [[ -n "$status_out" ]] && printf '%s\n' "$status_out" | awk -v s="$VM_STORAGE" '$1==s {found=1} END {exit !found}'; then
        ok "Storage '$VM_STORAGE' vorhanden"
        return 0
    fi
    present=$(printf '%s\n' "$status_out" | awk 'NR>1 && NF>=2 {printf "%s(%s) ", $1, $2}')
    die "Storage '$VM_STORAGE' existiert auf diesem Host nicht.\n  Vorhandene Storages: ${present:-<keine aus pvesm status lesbar>}\n  Mit passendem Storage neu starten, z. B.:  ${ONE_LINER} --storage <name>"
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "📡 Installiere ntopng (VM, Management + Mirror-NIC, UI auf Port ${PORT})"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v qm >/dev/null 2>&1; then
        die "qm nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi
    if ! command -v ssh >/dev/null 2>&1 || ! command -v scp >/dev/null 2>&1; then
        die "ssh/scp nicht gefunden – openssh-client wird benötigt."
    fi

    # Bereits vorhanden? (Name-Spalte bei `qm list` ist Feld 2 – auch den
    # Legacy-Namen früherer Versionen mitzählen, sonst entsteht ein Duplikat)
    local all_ids existing
    all_ids=$(qm list 2>/dev/null | awk -v h="$VM_HOSTNAME" -v l="$LEGACY_HOSTNAME" '($2==h || $2==l) {print $1}' | tr '\n' ' ' | sed 's/ $//')
    if [[ -n "$all_ids" ]]; then
        existing=${all_ids%% *}
        if [[ "$all_ids" == *" "* ]]; then
            warn "MEHRERE VMs mit Hostname '$VM_HOSTNAME': $all_ids"
            warn "--force löscht nur $existing – überzählige vorher manuell räumen:"
            warn "  qm stop <ID> && qm destroy <ID> --purge   (für jede doppelte ID)"
        fi
        if $FORCE_RECREATE; then
            warn "VM $existing ($VM_HOSTNAME) existiert – --force: lösche und lege neu an (nächste freie ID)."
            warn "Alle Daten in dieser VM (ntopng-Zeitreihen/Prefs) gehen verloren!"
            qm stop "$existing" 2>/dev/null || true
            qm destroy "$existing" --purge
        else
            die "VM $all_ids mit Hostname '$VM_HOSTNAME' existiert bereits.\n  Update (dieselbe VM, Daten bleiben):  ${ONE_LINER} --update\n  Neu aufsetzen (löscht VM, wählt nächste freie ID):  ${ONE_LINER} --force\n  Doppelte manuell räumen:  qm stop <ID> && qm destroy <ID> --purge"
        fi
    fi

    # Management-Bridge existiert? (Mirror-Bridge wird ggf. angelegt)
    if ! ip link show dev "$VM_BRIDGE" >/dev/null 2>&1; then
        die "Management-Bridge '$VM_BRIDGE' existiert nicht.\n  Vorhanden: $(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | grep -E '^vmbr' | tr '\n' ' ')"
    fi
    ensure_storage
    if $SINGLE_NIC; then
        # Host mit nur einer physischen NIC: net1 hängt wie net0 an der
        # Management-Bridge. Der UniFi-Mirror-Zielport ist dann der Switch-
        # Port dieses Hosts selbst – die gespiegelten Frames kommen über
        # dessen Uplink in die Bridge zurück und werden dort an net1
        # geflutet (unbekanntes Unicast) bzw. als Broadcast/Multicast
        # ohnehin verteilt. Keine zweite Bridge/NIC/Stanza nötig.
        if [[ -n "$MIRROR_PORT" ]]; then
            warn "--mirror-port wird im --single-nic-Modus ignoriert"
            MIRROR_PORT=""
        fi
        MIRROR_BRIDGE="$VM_BRIDGE"
        info "Single-NIC-Modus: Mirror-NIC (net1) an Management-Bridge $VM_BRIDGE"
    else
        ensure_mirror_bridge
    fi

    # Cloud-Image, ID, SSH-Key, Root-Passwort, MACs
    ensure_cloud_image
    local img_file="$CLOUD_IMG_FILE"

    if [[ -z "$VM_ID" ]]; then
        VM_ID=$(find_free_id)
        info "Nächste freie VM-ID: $VM_ID"
    fi
    SSH_KEY="$TMP_DIR/ntopng_vm_key"
    ssh-keygen -t ed25519 -N "" -f "$SSH_KEY" -C "unifilan-lens-installer" >/dev/null
    # Key persistent ablegen: überlebt Fehlversuche (TMP_DIR wird gelöscht) –
    # --update/--status späterer Läufe brauchen denselben Key wie cloud-init.
    cp "$SSH_KEY" "/root/${APP_NAME}-vm.key" 2>/dev/null || true
    chmod 600 "/root/${APP_NAME}-vm.key" 2>/dev/null || true
    VM_ROOT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
    if [[ -z "$VM_ROOT_PASSWORD" ]]; then
        VM_ROOT_PASSWORD="nt-$(date +%s)"
    fi
    MGMT_MAC=$(gen_mac)
    MIRROR_MAC=$(gen_mac)
    info "Management-MAC: $MGMT_MAC · Mirror-MAC: $MIRROR_MAC"

    # VM anlegen – net0 = Management, net1 = Mirror (silent, keine IP)
    # KEIN --cputype/--cpu: heißt je nach PVE-Version anders (7: cputype,
    # 9: cpu) und ein Sensor-VM braucht kein Host-CPU-Feature – weglassen
    # ist auf jeder Version korrekt (Live-Fund ProxSmartHome: Unknown option).
    # MAC als virtio=<MAC> (kanonisches PVE-Netzformat wie in `qm config`) –
    # ein mac=-Property existiert im Schema nicht (Live-Fund Nr. 2).
    header "🚀 Erzeuge VM $VM_ID ($VM_HOSTNAME)"
    qm create "$VM_ID" \
        --name "$VM_HOSTNAME" \
        --cores "$VM_CORES" \
        --memory "$VM_MEMORY" \
        --net0 "virtio=${MGMT_MAC},bridge=${VM_BRIDGE},firewall=0" \
        --net1 "virtio=${MIRROR_MAC},bridge=${MIRROR_BRIDGE},firewall=0" \
        --agent enabled=1 \
        --ostype l26 \
        --vga std \
        --serial0 socket \
        --onboot 1
    ok "VM $VM_ID angelegt (2 NICs: Management + Mirror)"

    # Disk importieren (Grube 5: Referenz aus der Import-Ausgabe nehmen, nicht raten)
    # Ausgabe IMMER sichtbar machen – früher wurde sie in der Variablen
    # geschluckt und der Fehler war unsichtbar (Live-Fund ProxSmartHome).
    local imported_ref="" import_out="" import_rc=0
    import_out=$(qm importdisk "$VM_ID" "$img_file" "$VM_STORAGE" 2>&1) || import_rc=$?
    if [[ -n "$import_out" ]]; then
        printf '%s\n' "$import_out" | tail -n 5 | sed 's/^/    qm-importdisk│ /'
    fi
    # Slot und Disk-Referenz GETRENNT parsen – beide Ausgabeformate abdecken:
    #   alt: "Imported disk as 'unused0:local-lvm:vm-240-disk-1'"
    #   neu: "unused0: successfully imported disk 'local-lvm:vm-240-disk-0'"
    # (Live-Fund ProxSmartHome, PVE9: Import war erfolgreich, nur der Regex
    #  auf die zusammenhängende Form passte nicht mehr.)
    local disk_ref="" unused_slot=""
    disk_ref=$(printf '%s' "$import_out" \
        | grep -oE "[A-Za-z0-9._-]+:vm-${VM_ID}-disk-[0-9]+" | head -1 || true)
    unused_slot=$(printf '%s' "$import_out" \
        | grep -oE "unused[0-9]+" | head -1 || true)
    if [[ -n "$disk_ref" && -n "$unused_slot" ]]; then
        imported_ref="${unused_slot}:${disk_ref}"
    elif [[ -n "$disk_ref" ]]; then
        imported_ref="$disk_ref"
    fi
    if [[ $import_rc -ne 0 || -z "$disk_ref" ]]; then
        die "Disk-Import fehlgeschlagen (qm-Exit-Code ${import_rc}).\n  Storage '$VM_STORAGE' vorhanden und beschreibbar? Genug freier Platz?\n  qm-Ausgabe (letzte Zeilen):\n$(printf '%s\n' "$import_out" | tail -n 5 | sed 's/^/    /')"
    fi
    qm set "$VM_ID" --scsihw virtio-scsi-pci \
        --scsi0 "${imported_ref#unused*:},discard=on,iothread=1"
    qm disk resize "$VM_ID" scsi0 "${VM_DISK}G"

    # cloud-init NUR für net0 (ipconfig0); net1 bleibt bewusst ohne ipconfig,
    # damit der Gast dort keine IP konfiguriert (reine Spiegel-Senke).
    # Boot-Reihenfolge GEQUOTET mit Semikolon (Grube 5).
    # Cloudinit-Laufwerk auf DENSELBEN Storage wie die Disk (nicht hart
    # 'local'): 'local' hat auf vielen Hosts kein images-Content aktiviert →
    # qm start scheitert an der ISO-Regenerierung (Live-Fund ProxSmartHome).
    # Der Disk-Storage kann images garantiert (Import oben lief durch).
    qm set "$VM_ID" \
        --ide2 "${VM_STORAGE}:cloudinit" \
        --boot "order=scsi0;ide2" \
        --ciuser root \
        --cipassword "$VM_ROOT_PASSWORD" \
        --sshkeys "${SSH_KEY}.pub" \
        --ipconfig0 "ip=${VM_IP}${VM_GATEWAY:+,gateway=${VM_GATEWAY}}"
    ok "Cloud-Init konfiguriert (root + SSH-Key, ${VM_DISK} GB Disk, nur net0 mit IP)"

    qm start "$VM_ID"
    ok "VM $VM_ID gestartet"

    wait_for_vm_agent "$VM_ID"
    local vm_ip
    vm_ip=$(get_vm_ip "$VM_ID")

    wait_for_ssh "$vm_ip"
    verify_vm_dns "$vm_ip"
    HOST_DNS=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null \
               | awk '{print $2}' | grep -v '^127\.' | head -1 || true)

    run_inner_setup "$vm_ip"
    verify_installation "$vm_ip"
    print_summary
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update ntopng (Repo + ntopng + redis in der VM)"

    local vm_id
    vm_id=$(find_vm_id_by_hostname || true)
    if [[ -z "$vm_id" ]]; then
        die "Keine VM mit Hostname '$VM_HOSTNAME' gefunden.\n  Erst installieren:  ${ONE_LINER}"
    fi
    VM_ID="$vm_id"
    # VM unter Legacy-Namen gefunden? In den aktuellen Namen umbenennen.
    local cur_name=""
    cur_name=$(qm config "$VM_ID" 2>/dev/null | awk -F': ' '$1=="name" {print $2; exit}' || true)
    if [[ -n "$cur_name" && "$cur_name" != "$VM_HOSTNAME" ]]; then
        info "VM heißt noch '$cur_name' – benenne um in '$VM_HOSTNAME'"
        qm set "$VM_ID" --name "$VM_HOSTNAME"
    fi
    MGMT_MAC=$(mac_of_net "$VM_ID" net0)
    MIRROR_MAC=$(mac_of_net "$VM_ID" net1)
    # Echte Mirror-Bridge aus der VM-Konfig ableiten (Single-NIC-VM: vmbr0) –
    # sonst zeigt die Summary die falschen UniFi-Anweisungen (2-NIC-Text).
    local net1_bridge=""
    net1_bridge=$(qm config "$VM_ID" 2>/dev/null | grep -E '^net1:' | grep -oE 'bridge=[^,[:space:]]+' | head -1 | cut -d= -f2 || true)
    if [[ -n "$net1_bridge" ]]; then
        MIRROR_BRIDGE="$net1_bridge"
        if [[ "$MIRROR_BRIDGE" == "$VM_BRIDGE" ]]; then
            SINGLE_NIC=true
        fi
    fi
    if [[ -z "$MIRROR_MAC" ]]; then
        die "VM $VM_ID hat keine net1 (Mirror-NIC) in der qm-Konfig.\n  Erwartet: net1 auf Bridge $MIRROR_BRIDGE.\n  Reparatur: VM in der PVE-GUI um eine zweite NIC (Bridge $MIRROR_BRIDGE) ergänzen oder per --force neu aufsetzen."
    fi
    info "Mirror-MAC aus qm-Konfig: $MIRROR_MAC"

    ensure_vm_running "$VM_ID"
    # Auch bei schon laufender VM auf die IPv4 warten (DHCP/Agent können
    # nach einem Fehlversuch noch nicht fertig sein) statt einmal zu prüfen.
    wait_for_vm_agent "$VM_ID"
    local vm_ip
    vm_ip=$(get_vm_ip "$VM_ID")
    if [[ -z "$vm_ip" ]]; then
        die "VM $VM_ID hat keine IPv4 (Guest-Agent?).\n  Debug: qm guest exec $VM_ID -- hostname -I"
    fi
    wait_for_ssh "$vm_ip"
    verify_vm_dns "$vm_ip"

    run_inner_setup "$vm_ip"
    verify_installation "$vm_ip"

    ok "Update abgeschlossen – ntopng-Daten (/var/lib/ntopng, redis-Prefs) blieben erhalten."
    print_summary
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere ntopng"

    local vm_id
    vm_id=$(find_vm_id_by_hostname || true)
    if [[ -z "$vm_id" ]]; then
        warn "Keine VM mit Hostname '$VM_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    VM_ID="$vm_id"

    warn "VM $vm_id ($VM_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "Darin: ntopng-Zeitreihen, Prefs und redis-Daten!"
    warn "Die Mirror-Bridge $MIRROR_BRIDGE auf dem Host bleibt bestehen (bei Bedarf manuell in /etc/network/interfaces entfernen)."
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    qm stop "$vm_id" 2>/dev/null || true
    qm destroy "$vm_id" --purge
    ok "VM $vm_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status ntopng"

    local vm_id
    vm_id=$(find_vm_id_by_hostname || true)
    if [[ -z "$vm_id" ]]; then
        warn "Keine VM mit Hostname '$VM_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    VM_ID="$vm_id"

    qm list 2>/dev/null | awk -v id="$vm_id" '$1==id {print "VM:         " $1 " – " $2 " – " $3 " – " $4 " MB RAM – uptime " $5 " min"}'
    # --status startet eine gestoppte VM NICHT – nur melden.
    if ! qm status "$vm_id" 2>/dev/null | grep -q "status: running"; then
        warn "VM ist gestoppt – Web-GUI nicht erreichbar."
        info "Starten:  qm start $vm_id   |   Update inkl. Start:  ${ONE_LINER} --update"
        return 0
    fi

    local ip code
    ip=$(get_vm_ip "$vm_id")
    if [[ -z "$ip" ]]; then
        warn "VM hat keine IP (läuft der Guest-Agent?)."
        return 0
    fi

    for unit in ntopng redis-server; do
        if vm_ssh "$ip" "systemctl is-active --quiet ${unit}.service" 2>/dev/null; then
            ok "Service:   ${unit}.service läuft"
        else
            err "Service:   ${unit}.service läuft NICHT"
            info "Logs:      qm guest exec $vm_id -- journalctl -u ${unit} -e"
        fi
    done

    if vm_ssh "$ip" "systemctl is-active --quiet redis.service" 2>/dev/null; then
        ok "Service:   redis.service läuft"
    fi

    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "http://${ip}:${PORT}/" || true)
    if [[ "$code" == "200" || "$code" == "302" ]]; then
        ok "Web-GUI:   http://${ip}:${PORT}/"
    else
        warn "Web-GUI:   HTTP-Code ${code:-unbekannt} von http://${ip}:${PORT}/"
    fi

    local miface pkts
    miface=$(vm_ssh "$ip" "cat /etc/ntopng/mirror-iface.name 2>/dev/null" 2>/dev/null | head -1 || true)
    if [[ -n "$miface" && "$miface" =~ ^[A-Za-z0-9._-]+$ ]]; then
        pkts=$(vm_ssh "$ip" "cat /sys/class/net/${miface}/statistics/rx_packets 2>/dev/null" 2>/dev/null | head -1 || true)
        echo "Mirror-NIC: ${miface} (empfangene Pakete seit Boot: ${pkts:-unbekannt})"
        if [[ "${pkts:-0}" == "0" ]]; then
            warn "Noch keine Pakete auf der Mirror-NIC – UniFi-Port-Mirroring + Kabel prüfen."
        fi
    else
        warn "Mirror-NIC-Name aus der VM nicht lesbar."
    fi
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)

# Persistenter VM-Key aus einem früheren Installationslauf (Update/Status)
if [[ -z "$SSH_KEY" && -f "/root/${APP_NAME}-vm.key" ]]; then
    SSH_KEY="/root/${APP_NAME}-vm.key"
fi

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi
