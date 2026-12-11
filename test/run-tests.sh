#!/usr/bin/env bash
# =============================================================================
# UnifiLAN-Lens Mock-Harness (kein Proxmox-Host nötig)
#
# Läuft als unprivilegierter User: `unshare -rm` mappt den User auf root
# (EUID 0 → Root-Prüfung des Production-Scripts testbar) und isoliert die
# Schreibpfade per Mount-Namespace (tmpfs über /etc, /var/lib, /root,
# /usr/local/bin, /var/log; INTERFACES_FILE zeigt auf einen State-Pfad).
# Alle qm/wget/curl/ssh/scp/apt-get/systemctl/ip/ifup-Aufrufe werden über
# test/fakebin gemockt – die "VM" ist der Namespace selbst (ssh-Mock führt
# die remote-Befehle lokal aus; die Sandbox-NIC tailscale0 ohne IPv4 spielt
# die Mirror-NIC, weil die Mock-MACs dort nicht existieren).
#
# Aufruf:   test/run-tests.sh            (alle Cases)
#           test/run-tests.sh <name> ... (nur bestimmte Cases)
# =============================================================================
# shellcheck disable=SC2329  # Case-/Assert-Funktionen werden dynamisch aufgerufen
set -uo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$HARNESS_DIR")"
FAKEBIN="$HARNESS_DIR/fakebin"
ASSETS="$REPO/tests/assets"
SELF="$(readlink -f "${BASH_SOURCE[0]}")"
WORK="/tmp/ntopng-harness.$$"
INSTALLER="$REPO/install/ntopng.sh"
export INTERFACES_FILE="${INTERFACES_FILE:-}"

PASS=0
FAIL=0
FAILED_CASES=()

# ── Assertions ─────────────────────────────────────────────────────────────
ok()   { echo "OK   $*" >> "$RESULTS_FILE"; }
fail() { echo "FAIL $*" >> "$RESULTS_FILE"; }

assert_eq() {
    local got="$1" want="$2" msg="$3"
    if [[ "$got" == "$want" ]]; then ok "$msg"; else fail "$msg (got=[$got] want=[$want])"; fi
}

assert_contains() {
    local hay="$1" needle="$2" msg="$3"
    if grep -qF -- "$needle" <<< "$hay"; then ok "$msg"; else fail "$msg (fehlt: [$needle])"; fi
}

assert_not_contains() {
    local hay="$1" needle="$2" msg="$3"
    if grep -qF -- "$needle" <<< "$hay"; then fail "$msg (enthalten: [$needle])"; else ok "$msg"; fi
}

assert_file() {
    if [[ -e "$1" ]]; then ok "$2"; else fail "$2 (Datei fehlt: $1)"; fi
}

assert_file_contains() {
    if grep -qF -- "$2" "$1" 2>/dev/null; then ok "$3"; else fail "$3 (fehlt in $1: [$2])"; fi
}

# ── Installer-Lauf (innerhalb NS) ──────────────────────────────────────────
run_installer() {
    OUT=$(INTERFACES_FILE="$INTERFACES_FILE" bash "$INSTALLER" "$@" < /dev/null 2>&1)
    RC=$?
    # OUT für die Eltern-Auswertung weglegen (der NS-Kindprozess teilt seine
    # Variablen nicht mit run_case) – Datei neben dem Results-Log.
    printf '%s' "$OUT" > "${RESULTS_FILE}.out"
}

# ── Presets (State-Seeding, läuft im NS) ───────────────────────────────────
seed_preset() {
    local preset="$1"
    mkdir -p "$HARNESS_STATE/vms" "$HARNESS_STATE/systemd" "$HARNESS_STATE/ip-links"
    # Management-Bridge existiert auf dem "Host" immer
    touch "$HARNESS_STATE/ip-links/vmbr0"
    # Storages: Default local-lvm + local (Preset nostorage: nur local)
    if [[ "$preset" == "nostorage" ]]; then
        printf 'local dir\n' > "$HARNESS_STATE/storages"
    else
        printf 'local-lvm lvmthin\nlocal dir\n' > "$HARNESS_STATE/storages"
    fi
    case "$preset" in
        fresh) ;;
        nostorage) ;;
        mirrorport)
            touch "$HARNESS_STATE/ip-links/enp9s0f0"
            ;;
        occupied240)
            printf 'running other-vm 10.0.0.240\n' > "$HARNESS_STATE/vms/240"
            ;;
        dup)
            printf 'running ntopng 10.0.0.245\n' > "$HARNESS_STATE/vms/245"
            ;;
        existing-stopped)
            printf 'stopped ntopng 10.0.0.243\n' > "$HARNESS_STATE/vms/243"
            ;;
        status-running)
            printf 'running UnifLAN-LENS 10.0.0.42\n' > "$HARNESS_STATE/vms/244"
            touch "$HARNESS_STATE/systemd/ntopng.service.active" \
                  "$HARNESS_STATE/systemd/redis-server.service.active"
            mkdir -p /etc/ntopng
            # tailscale0 existiert in der Sandbox ohne IPv4 (Mirror-Simulat)
            printf 'tailscale0\n' > /etc/ntopng/mirror-iface.name
            touch "$HARNESS_STATE/ip-links/vmbr-spiegel"
            ;;
        status-stopped)
            printf 'stopped UnifLAN-LENS 10.0.0.42\n' > "$HARNESS_STATE/vms/244"
            ;;
        uninstall)
            printf 'running UnifLAN-LENS 10.0.0.246\n' > "$HARNESS_STATE/vms/246"
            ;;
        *)
            echo "unbekanntes Preset: $preset" >&2
            exit 64
            ;;
    esac
}

# ── Cases (laufen im NS; non_root bewusst nicht) ───────────────────────────
case_fresh_install() {
    run_installer
    assert_eq "$RC" 0 "Install-Exit-Code 0"
    assert_contains "$OUT" "UnifLAN-LENS ist bereit!" "Summary erscheint"
    assert_contains "$OUT" "http://10.0.0.42:3000/" "Summary zeigt VM-IP + UI-Port 3000"
    assert_contains "$OUT" "admin / admin" "Default-Login in Summary genannt"
    assert_contains "$OUT" "MockRootPW1234" "generiertes VM-Root-PW in Summary"
    assert_contains "$OUT" "Cloud-Image geladen + SHA-512 verifiziert" "Cloud-Image mit SHA-512 geprüft"
    assert_contains "$OUT" "redis läuft (ntopng-Speicher-Backend)" "redis verifiziert"
    assert_contains "$OUT" "Service ntopng.service läuft" "ntopng-Service verifiziert"
    assert_contains "$OUT" "ntopng antwortet in der VM (HTTP 302 auf Port 3000)" "UI-Check in der VM"
    assert_contains "$OUT" "ntopng vom Proxmox-Host erreichbar" "UI-Check vom Host"

    # VM-Erzeugung: 2 NICs, Management + Mirror
    local c
    c=$(cat "$HARNESS_STATE/qm-create-240.args" 2>/dev/null || echo "")
    assert_contains "$c" "--name UnifLAN-LENS" "VM heißt 'UnifLAN-LENS'"
    assert_contains "$c" "--cores 2" "2 vCPUs"
    assert_contains "$c" "--memory 4096" "RAM 4096 MB"
    assert_contains "$c" "--onboot 1" "onboot=1 (Reboot-sicher)"
    assert_contains "$c" "--agent enabled=1" "Guest-Agent aktiviert"
    assert_not_contains "$c" "cputype" "KEIN --cputype (PVE9 kennt es nicht mehr, CPU-Features unnötig)"
    assert_contains "$c" "virtio=02:aa:bb:cc:dd:01,bridge=vmbr0,firewall=0" "net0 Management auf vmbr0 mit MAC (virtio=<MAC>, 6 Oktette)"
    assert_contains "$c" "virtio=02:aa:bb:cc:dd:02,bridge=vmbr-spiegel,firewall=0" "net1 Mirror auf vmbr-spiegel mit eigener MAC"
    assert_not_contains "$c" "mac=" "KEIN mac=-Property (Schema kennt es nicht, Live-Fund ProxSmartHome)"

    # cloud-init-Konfiguration: NUR net0 bekommt eine IP (kein ipconfig1!)
    local s
    s=$(cat "$HARNESS_STATE/qm-set-240.args" 2>/dev/null || echo "")
    assert_contains "$s" "--ide2 local-lvm:cloudinit" "cloud-init-Drive auf VM-Storage (nicht hart local)"
    assert_contains "$s" "order=scsi0;ide2" "Boot-Reihenfolge gequotet mit Semikolon (Grube 5)"
    assert_contains "$s" "--ciuser root" "root per cloud-init"
    assert_contains "$s" "--sshkeys" "Installer-SSH-Key an cloud-init"
    assert_contains "$s" "ipconfig0 ip=dhcp" "DHCP nur für net0"
    assert_not_contains "$s" "ipconfig1" "KEIN ipconfig1 (Mirror-NIC bleibt ohne IP)"
    assert_contains "$s" "scsi0 local-lvm:vm-240-disk-1" "importierte Disk als scsi0"
    assert_contains "$s" "discard=on" "Disk-Import übernommen (discard)"

    # Mirror-Bridge-Stanza angelegt (ohne physischen Port)
    assert_file_contains "$INTERFACES_FILE" "auto vmbr-spiegel" "Bridge-Stanza in interfaces"
    assert_file_contains "$INTERFACES_FILE" "bridge-ports none" "Bridge ohne Port wenn kein --mirror-port"
    assert_file_contains "$INTERFACES_FILE" "bridge-stp off" "STP aus (Mirror-Bridge)"
    assert_file_contains "$INTERFACES_FILE" "iface vmbr-spiegel inet manual" "Bridge inet manual (keine IP)"

    # In-VM-Installation
    local aptlog
    aptlog=$(cat "$HARNESS_STATE/apt-get.log" 2>/dev/null || echo "")
    assert_contains "$aptlog" "apt-ntop-stable.deb" "ntop-Repo-Deb installiert"
    assert_contains "$aptlog" "ntopng" "ntopng per apt installiert"
    assert_file /etc/apt/sources.list.d/ntop-stable.list "ntop-APT-Quelle vorhanden (echter Paket-Dateiname)"
    assert_file_contains /etc/ntopng/ntopng.conf "-w=3000" "HTTP-Port 3000 in ntopng.conf"
    assert_file_contains /etc/ntopng/ntopng.conf "-W=0" "HTTPS-Default 3001 deaktiviert"
    assert_file_contains /etc/ntopng/ntopng.conf.d/10-mirror.conf "-i=" "Mirror-Interface in conf.d gesetzt"
    assert_file_contains /etc/ntopng/ntopng.conf.d/10-mirror.conf "--redis=127.0.0.1:6379" "redis-Anbindung gesetzt"
    assert_file_contains /etc/ntopng/ntopng.conf.d/10-mirror.conf "--local-networks=" "lokale Netze auto (Mgmt-CIDR)"
    assert_file_contains /etc/ntopng/ntopng.conf.d/10-mirror.conf "--max-num-flows=131072" "Flow-Limit für 4-GB-VM"
    assert_file /etc/ntopng/mirror-iface.name "Mirror-Interface-Name gespeichert"
    assert_file_contains /etc/systemd/system/ntopng.service.d/mirror.conf "up promisc on" "Up+Promisc-Drop-in für Mirror-NIC (down = pcap EINVAL)"
}

case_id_skip() {
    run_installer
    assert_eq "$RC" 0 "Install-Exit-Code 0 (ID-Skip)"
    assert_file "$HARNESS_STATE/qm-create-241.args" "belegte ID 240 übersprungen → VM 241"
}

case_mirror_port() {
    run_installer --mirror-port enp9s0f0
    assert_eq "$RC" 0 "Install-Exit-Code 0 (Mirror-Port)"
    assert_file_contains "$INTERFACES_FILE" "bridge-ports enp9s0f0" "Mirror-NIC als bridge-ports eingetragen"
    assert_contains "$OUT" "Mirror-NIC auf dem Host: enp9s0f0" "Summary nennt Mirror-NIC"
    assert_contains "$OUT" "Bridge vmbr-spiegel ist aktiv" "Bridge via ifup aktiviert"
}

case_single_nic() {
    # Live-Fund (ProxSmartHome): Host hat nur EINE physische NIC (enp1s0 in
    # vmbr0) – --single-nic hängt net1 an die Management-Bridge, keine
    # vmbr-spiegel-Stanza, UniFi-Ziel = Switch-Port des Hosts selbst.
    run_installer --single-nic
    assert_eq "$RC" 0 "Install-Exit-Code 0 (--single-nic)"
    assert_contains "$OUT" "Single-NIC-Modus: Mirror-NIC (net1) an Management-Bridge vmbr0" "Single-NIC-Modus angekündigt"
    local c
    c=$(cat "$HARNESS_STATE/qm-create-240.args" 2>/dev/null || echo "")
    assert_contains "$c" "virtio=02:aa:bb:cc:dd:01,bridge=vmbr0,firewall=0" "Single-NIC: net0 auf vmbr0"
    assert_contains "$c" "virtio=02:aa:bb:cc:dd:02,bridge=vmbr0,firewall=0" "Single-NIC: net1 ebenfalls auf vmbr0"
    if grep -q "vmbr-spiegel" "$INTERFACES_FILE" 2>/dev/null; then
        fail "Single-NIC: KEINE vmbr-spiegel-Stanza angelegt"
    else
        ok "Single-NIC: KEINE vmbr-spiegel-Stanza angelegt"
    fi
    assert_contains "$OUT" "Switch-Port, an dem DIESER Proxmox-Host hängt" "Summary: UniFi-Ziel = Host-Port"
}

case_mirror_port_autosingle() {
    # Live-Fund (ProxSmartHome): User kopiert --mirror-port enp3s0f1 (README-
    # Beispiel), Host hat aber nur enp1s0. Statt Abbruch: Auto-Single-NIC.
    # Die Sandbox hat mit eno1 genau eine physische NIC (/sys device-Link).
    run_installer --mirror-port enp3s0f1
    assert_eq "$RC" 0 "Auto-Single-NIC → Install läuft durch (kein Abbruch)"
    assert_contains "$OUT" "Mirror-Port 'enp3s0f1' existiert auf diesem Host nicht" "Warnung nennt den falschen Port"
    assert_contains "$OUT" "schalte automatisch in den Single-NIC-Modus" "Auto-Umschaltung wird angekündigt"
    local c
    c=$(cat "$HARNESS_STATE/qm-create-240.args" 2>/dev/null || echo "")
    assert_contains "$c" "virtio=02:aa:bb:cc:dd:02,bridge=vmbr0,firewall=0" "Auto-Single: net1 auf Management-Bridge vmbr0"
    assert_contains "$OUT" "Switch-Port, an dem DIESER Proxmox-Host hängt" "Summary: UniFi-Ziel = Host-Port"
}

case_update_stopped() {
    run_installer --update
    assert_eq "$RC" 0 "Update-Exit-Code 0"
    assert_contains "$OUT" "Mirror-MAC aus qm-Konfig: 02:AA:BB:CC:DD:02" "Update liest Mirror-MAC aus qm config"
    assert_contains "$OUT" "benenne um in 'UnifLAN-LENS'" "Legacy-VM 'ntopng' wird gefunden und umbenannt"
    assert_file_contains "$HARNESS_STATE/qm-set-243.args" "--name UnifLAN-LENS" "Rename via qm set ausgeführt"
    assert_contains "$OUT" "VM ist gestoppt – starte sie" "gestoppte VM wird für Update gestartet"
    assert_contains "$OUT" "Update abgeschlossen" "Update-Summary erscheint"
    assert_contains "$OUT" "Bridge vmbr-spiegel" "Summary zeigt aus qm config abgeleitete Mirror-Bridge"
    assert_file_contains /etc/ntopng/ntopng.conf.d/10-mirror.conf "-i=" "Update schreibt Mirror-Config neu"
}

case_status_running() {
    run_installer --status
    assert_eq "$RC" 0 "Status-Exit-Code 0"
    assert_contains "$OUT" "Status ntopng" "Status-Header"
    assert_contains "$OUT" "ntopng.service läuft" "Status: ntopng aktiv"
    assert_contains "$OUT" "redis-server.service läuft" "Status: redis aktiv"
    assert_contains "$OUT" "Web-GUI:" "Status: Web-GUI genannt"
    assert_contains "$OUT" "Mirror-NIC: tailscale0" "Status: Mirror-NIC + Paketzähler"
}

case_status_stopped() {
    run_installer --status
    assert_eq "$RC" 0 "Status-stopped-Exit-Code 0"
    assert_contains "$OUT" "VM ist gestoppt" "Status meldet gestoppte VM"
    assert_contains "$OUT" "qm start 244" "Status gibt Start-Befehl an"
}

case_uninstall_yes() {
    run_installer --uninstall --yes
    assert_eq "$RC" 0 "Uninstall-Exit-Code 0"
    assert_contains "$OUT" "VM 246 entfernt" "VM gelöscht gemeldet"
    assert_contains "$OUT" "Mirror-Bridge vmbr-spiegel auf dem Host bleibt bestehen" "Bridge-Hinweis beim Löschen"
    if [[ -e "$HARNESS_STATE/vms/246" ]]; then
        fail "VM-State 246 entfernt"
    else
        ok "VM-State 246 entfernt"
    fi
}

case_dup_hostname() {
    run_installer
    assert_eq "$RC" 1 "Duplikat-Hostname → Exit 1"
    assert_contains "$OUT" "existiert bereits" "Duplikat wird mit Update-Hinweis abgewiesen"
}

case_options_custom() {
    run_installer --cores 4 --memory 8192 --port 3001 --local-nets 10.0.0.0/8
    assert_eq "$RC" 0 "Install-Exit-Code 0 (Custom-Optionen)"
    local c
    c=$(cat "$HARNESS_STATE/qm-create-240.args" 2>/dev/null || echo "")
    assert_contains "$c" "--cores 4" "Custom: 4 vCPUs"
    assert_contains "$c" "--memory 8192" "Custom: 8192 MB RAM"
    assert_file_contains /etc/ntopng/ntopng.conf "-w=3001" "Custom: UI-Port 3001"
    assert_file_contains /etc/ntopng/ntopng.conf.d/10-mirror.conf "10.0.0.0/8" "Custom: lokale Netze ergänzt"
    assert_contains "$OUT" "http://10.0.0.42:3001/" "Custom: Summary-Port 3001"
}

case_help() {
    run_installer --help
    assert_eq "$RC" 0 "Help-Exit-Code 0"
    assert_contains "$OUT" "--mirror-port" "Help listet --mirror-port"
    assert_contains "$OUT" "--mirror-bridge" "Help listet --mirror-bridge"
    assert_contains "$OUT" "--local-nets" "Help listet --local-nets"
    assert_contains "$OUT" "UnifLAN-LENS" "Help nennt Default-VM-Namen"
}

case_zero_fallback() {
    # bash -c "$(cat installer)" --status: $0 ist "--status" – Installer muss
    # die Option trotzdem erkennen ($0-Fallback).
    OUT=$(INTERFACES_FILE="$INTERFACES_FILE" bash -c "$(cat "$INSTALLER")" --status < /dev/null 2>&1)
    RC=$?
    assert_eq "$RC" 0 "Exit-Code 0 (\$0-Fallback)"
    assert_contains "$OUT" "Status ntopng" "Option wurde als --status erkannt"
}

case_dashdash_install() {
    # Live-Fund (ProxSmartHome): bash -c "$(...)" -- --mirror-port <nic> –
    # hier ist $0 exakt "--" und darf NICHT als "Unbekannte Option" sterben.
    OUT=$(INTERFACES_FILE="$INTERFACES_FILE" bash -c "$(cat "$INSTALLER")" -- --mirror-port enp9s0f0 < /dev/null 2>&1)
    RC=$?
    assert_eq "$RC" 0 "Exit-Code 0 (\$0='--' + --mirror-port)"
    assert_not_contains "$OUT" "Unbekannte Option" "kein Parse-Abbruch an '--'"
    assert_contains "$OUT" "UnifLAN-LENS ist bereit!" "Install läuft mit '--'-Aufrufform durch"
    assert_file_contains "$INTERFACES_FILE" "bridge-ports enp9s0f0" "Mirror-Port nach '--' korrekt übernommen"
}

case_storage_missing() {
    # Live-Fund (ProxSmartHome): Default-Storage local-lvm existiert nicht.
    # Preflight muss VOR der VM-Erstellung abbrechen und Alternativen zeigen.
    run_installer --single-nic
    assert_eq "$RC" 1 "fehlender Storage → Exit 1"
    assert_contains "$OUT" "Storage 'local-lvm' existiert auf diesem Host nicht" "Preflight-Meldung nennt den Storage"
    assert_contains "$OUT" "local(dir)" "vorhandene Storages werden gelistet"
    if [[ -e "$HARNESS_STATE/qm-create-240.args" ]]; then
        fail "keine VM angelegt (Preflight vor qm create)"
    else
        ok "keine VM angelegt (Preflight vor qm create)"
    fi
}

case_import_fail_output() {
    # qm importdisk scheitert → die qm-Fehlermeldung MUSS sichtbar sein
    # (früher wurde sie in der Variablen geschluckt, Live-Fund).
    run_installer --single-nic
    assert_eq "$RC" 1 "Import-Fehler → Exit 1"
    assert_contains "$OUT" "Disk-Import fehlgeschlagen (qm-Exit-Code 9)" "Fehlermeldung mit qm-Exit-Code"
    assert_contains "$OUT" "mock-qm-importdisk-FEHLER" "qm-Ausgabe wird mitgedruckt statt geschluckt"
    assert_contains "$OUT" "qm-importdisk│" "Import-Ausgabe als Block sichtbar"
}

case_import_new_format() {
    # Live-Fund (ProxSmartHome, PVE9): Import erfolgreich, aber Ausgabe
    # "unused0: successfully imported disk 'local-lvm:vm-240-disk-0'" –
    # Slot + Ref getrennt parsen, Disk als scsi0 übernehmen.
    run_installer --single-nic
    assert_eq "$RC" 0 "Install-Exit-Code 0 (neues Import-Format)"
    assert_contains "$OUT" "successfully imported disk 'local-lvm:vm-240-disk-0'" "neues Format in Ausgabe sichtbar"
    assert_contains "$OUT" "UnifLAN-LENS ist bereit!" "Install läuft mit neuem Format durch"
    local s
    s=$(cat "$HARNESS_STATE/qm-set-240.args" 2>/dev/null || echo "")
    assert_contains "$s" "scsi0 local-lvm:vm-240-disk-0" "Disk-Ref korrekt als scsi0 übernommen"
}

case_guest_agent_fallback() {
    # Live-Fund (ProxSmartHome): Guest-Agent meldet sich nicht (qm guest exec
    # tot), aber die VM hat per DHCP eine IP – Neighbor-Tabelle per MAC muss
    # sie finden, sonst hängt der Installer 240 s im Warten.
    run_installer --single-nic
    assert_eq "$RC" 0 "Install-Exit-Code 0 (Agent tot, IP per Neighbor)"
    assert_contains "$OUT" "VM-IP: 10.0.0.99" "IP aus Neighbor-Fallback übernommen"
    assert_contains "$OUT" "http://10.0.0.99:3000/" "Summary zeigt Fallback-IP"
    assert_contains "$OUT" "UnifLAN-LENS ist bereit!" "Install läuft trotz totem Agent durch"
    assert_file /root/ntopng-vm.key "SSH-Key persistent für spätere --update-Läufe gesichert"
}

case_guest_ipv6_first() {
    # Live-Fund (ProxSmartHome): hostname -I liefert zuerst fe80::… (aus der
    # MAC), die IPv4-DHCP-Adresse folgt. Installer muss IPv4 wählen statt
    # mit der Link-Local-Adresse SSH zu versuchen.
    run_installer --single-nic
    assert_eq "$RC" 0 "Install-Exit-Code 0 (IPv6-first)"
    assert_contains "$OUT" "VM-IP: 10.0.0.42" "IPv4 statt fe80:: gewählt"
    assert_not_contains "$OUT" "VM-IP: fe80::" "keine Link-Local als VM-IP akzeptiert"
    assert_contains "$OUT" "http://10.0.0.42:3000/" "Summary zeigt IPv4-URL"
}

case_guest_fe80_only() {
    # Live-Fund: VM hat NUR fe80 (kein DHCPv4, Neighbor leer) – Installer
    # akzeptiert Link-Local nach ~30 s und geht per SSH mit Zone-ID rein;
    # das In-VM-Setup fordert DHCP nach. WAIT_SLEEP_SEC=0 hält den Case kurz.
    export WAIT_SLEEP_SEC=0
    run_installer --single-nic
    assert_eq "$RC" 0 "Install-Exit-Code 0 (nur Link-Local)"
    assert_contains "$OUT" "Nur IPv6-Link-Local" "fe80-Akzeptanz mit Warnung"
    assert_contains "$OUT" "VM-IP (Link-Local): fe80::" "Link-Local als VM-IP übernommen"
    assert_contains "$OUT" "UnifLAN-LENS ist bereit!" "Install läuft über fe80-SSH durch"
    assert_file_contains "$HARNESS_STATE/scp-calls.log" "[fe80::82:f4ff:fe6f:fcc1%vmbr0]" "scp-Ziel mit literaler Zone (% statt %25)"
}

case_http_dead_diagnostics() {
    # Live-Fund: Service aktiv, aber Web-UI antwortet nicht (HTTP 000) –
    # Installer muss nach der Wartezeit Journal+Ports aus der VM drucken
    # statt nur "Debug: schau selbst" zu sagen. WAIT_SLEEP_SEC=0 hält den
    # Case kurz (90 Versuche ohne echtes Warten).
    export WAIT_SLEEP_SEC=0
    run_installer --single-nic
    assert_eq "$RC" 1 "HTTP tot → Exit 1 nach Wartezeit"
    assert_contains "$OUT" "ntopng-Diagnose aus der VM" "Diagnose-Block wird gedruckt"
    assert_contains "$OUT" "mock-journalctl-ntopng-line" "Journal-Auszug aus der VM enthalten"
    assert_contains "$OUT" "---PORTS---" "Port-Liste aus der VM enthalten"
    assert_contains "$OUT" "ntopng Web-UI nicht erreichbar" "klare Fehlermeldung am Ende"
}

case_apt_lock_waits() {
    # Live-Fund (ProxSmartHome): apt-daily haelt den dpkg-Lock, unser
    # apt-Aufruf stirbt mit Exit 100. Installer muss auf den Lock warten
    # statt abzubrechen. WAIT_SLEEP_SEC=1 haelt den Case kurz (Halter 5 s).
    export WAIT_SLEEP_SEC=1
    run_installer --single-nic
    assert_eq "$RC" 0 "Install-Exit-Code 0 trotz gehaltenem apt-Lock"
    assert_contains "$OUT" "warte auf apt-Lock" "Lock-Warten wird angekündigt"
    assert_contains "$OUT" "UnifLAN-LENS ist bereit!" "Install läuft nach Lock-Freigabe durch"
}

case_error_chain() {
    run_installer
    assert_eq "$RC" 9 "qm create-Fehler → Exit-Code 9 durchgereicht"
    assert_contains "$OUT" "Installationsfehler – Exit-Code 9" "on_error: Exit-Code genannt"
    assert_contains "$OUT" "Fehlgeschlagener Befehl: qm create" "on_error: fehlgeschlagener Befehl genannt"
    assert_contains "$OUT" "Letzte Logzeilen" "on_error: Log-Auszug"
    assert_contains "$OUT" "--debug" "on_error: bash -x-Hinweis mit exaktem Befehl"
    assert_contains "$OUT" "VM-Root-Passwort (Console-Login, falls VM existiert): MockRootPW1234" "on_error: Root-PW für Console-Diagnose"
}

case_non_root() {
    # Läuft bewusst AUSSERHALB des unshare-NS (dort wäre man root):
    OUT=$(bash "$INSTALLER" < /dev/null 2>&1)
    RC=$?
    assert_eq "$RC" 1 "nicht-root → Exit 1"
    assert_contains "$OUT" "Bitte als root ausführen" "Root-Prüfung greift"
}

# ── NS-Runner (host-seitig) ────────────────────────────────────────────────
declare -A PRESETS=(
    [fresh_install]=fresh [id_skip]=occupied240 [mirror_port]=mirrorport
    [single_nic]=fresh [mirror_port_autosingle]=fresh
    [storage_missing]=nostorage [import_fail_output]=fresh [import_new_format]=fresh
    [guest_agent_fallback]=fresh [guest_ipv6_first]=fresh [guest_fe80_only]=fresh
    [http_dead_diagnostics]=fresh [apt_lock_waits]=fresh
    [update_stopped]=existing-stopped [status_running]=status-running
    [status_stopped]=status-stopped [uninstall_yes]=uninstall
    [dup_hostname]=dup [options_custom]=fresh [help]=fresh
    [zero_fallback]=status-running [dashdash_install]=mirrorport [error_chain]=fresh
)
declare -A DNS_MODES=(
    [fresh_install]=ok
)
declare -A FAIL_CREATE=(
    [error_chain]=1
)
declare -A FAIL_IMPORT=(
    [import_fail_output]=1
)
declare -A IMPORT_FORMAT=(
    [import_new_format]=neu
)
declare -A GUEST_NOAGENT=(
    [guest_agent_fallback]=1
)
declare -A GUEST_V6FIRST=(
    [guest_ipv6_first]=1
)
declare -A GUEST_V6ONLY=(
    [guest_fe80_only]=1
)
declare -A HTTP_DEAD=(
    [http_dead_diagnostics]=1
)
declare -A APT_HOLD=(
    [apt_lock_waits]=1
)
declare -A NEIGH_IP=(
    [guest_fe80_only]=""
)

run_case() {
    local name="$1"
    local preset="${PRESETS[$name]:-fresh}"
    local state="$WORK/state-$name"
    rm -rf "$state"
    mkdir -p "$state"
    RESULTS_FILE="$WORK/results-$name.log"
    : > "$RESULTS_FILE"
    export HARNESS_STATE="$state" HARNESS_ASSETS="$ASSETS" RESULTS_FILE \
        FAKEBIN_PATH="$FAKEBIN" INTERFACES_FILE="$state/interfaces" \
        HARNESS_DNS_MODE="${DNS_MODES[$name]:-ok}" HARNESS_FAIL_CREATE="${FAIL_CREATE[$name]:-0}" \
        HARNESS_FAIL_IMPORT="${FAIL_IMPORT[$name]:-0}" \
        HARNESS_IMPORT_FORMAT="${IMPORT_FORMAT[$name]:-alt}" \
        HARNESS_GUEST_NOAGENT="${GUEST_NOAGENT[$name]:-0}" HARNESS_NEIGH_IP="${NEIGH_IP[$name]-10.0.0.99}" \
        HARNESS_GUEST_V6FIRST="${GUEST_V6FIRST[$name]:-0}" HARNESS_GUEST_V6ONLY="${GUEST_V6ONLY[$name]:-0}" \
        HARNESS_HTTP_DEAD="${HTTP_DEAD[$name]:-0}" HARNESS_APT_HOLD="${APT_HOLD[$name]:-0}"

    if [[ "$name" == "non_root" ]]; then
        # Läuft bewusst ohne unshare (EUID bleibt unprivilegiert)
        "case_non_root"
    else
        unshare -rm bash "$SELF" --ns-setup --inner "$name" "$preset" < /dev/null
    fi

    # Ergebnis auswerten
    local o x
    o=$(grep -c '^OK' "$RESULTS_FILE" || true)
    x=$(grep -c '^FAIL' "$RESULTS_FILE" || true)
    if [[ "$x" -eq 0 ]]; then
        PASS=$((PASS + 1))
        echo "  ✔ $name  ($o Assertions)"
    else
        FAIL=$((FAIL + 1))
        FAILED_CASES+=("$name")
        echo "  ✘ $name  ($x von $((o + x)) Assertions fehlgeschlagen)"
        grep '^FAIL' "$RESULTS_FILE" | sed 's/^/      /'
        # Installer-Ausgabe bei Fehler mitliefern (Debugging: vollständige
        # Fehlerkette statt nur FAIL-Zeilen) – vom NS-Kind via .out-Datei.
        if [[ -f "${RESULTS_FILE}.out" ]]; then
            tail -n 25 "${RESULTS_FILE}.out" | sed 's/^/      OUT│ /'
        fi
    fi
}

CASES=(
    fresh_install
    id_skip
    mirror_port
    single_nic
    mirror_port_autosingle
    storage_missing
    import_fail_output
    import_new_format
    guest_agent_fallback
    guest_ipv6_first
    guest_fe80_only
    http_dead_diagnostics
    apt_lock_waits
    update_stopped
    status_running
    status_stopped
    uninstall_yes
    dup_hostname
    options_custom
    help
    zero_fallback
    dashdash_install
    error_chain
    non_root
)

cleanup() {
    rm -rf "$WORK"
}
trap cleanup EXIT

# ── Inner-Dispatch: läuft INNERHALB des unshare-Mount-Namespace ────────────
MODE="${1:-host}"
if [[ "$MODE" == "--ns-setup" || "$MODE" == "--inner" ]]; then
    if [[ "$MODE" == "--ns-setup" ]]; then
        shift
        mount --make-rprivate /
        # tmpfs NUR auf existierenden Mountpoints (innerhalb des User-NS darf
        # NS-root keine Verzeichnisse unter fremd-owned Pfaden anlegen).
        # /etc komplett als tmpfs (ntopng.conf, dhcp-Hook, systemd-Drop-in,
        # resolv.conf) – darüber liegt dann ein minimales Gerüst.
        # /home bleibt real – sonst würden Installer, Mocks und Assets
        # unterhalb von $REPO unsichtbar.
        mount -t tmpfs tmpfs /etc
        mkdir -p /etc/apt/sources.list.d /etc/dhcp /etc/ntopng \
                 /etc/systemd/system /etc/network /etc/alternatives
        # /usr/bin/awk ist ein alternatives-Symlink nach /etc – ohne ihn ist
        # awk im NS tot (Installer nutzt awk überall).
        ln -s /usr/bin/mawk /etc/alternatives/awk 2>/dev/null \
            || ln -s /usr/bin/gawk /etc/alternatives/awk 2>/dev/null || true
        # passwd/group-Minimum (ssh-keygen verlangt einen User-Eintrag für uid 0)
        printf 'root:x:0:0:root:/root:/bin/bash\n' > /etc/passwd
        printf 'root:x:0:\n' > /etc/group
        printf 'nameserver 1.1.1.1\n' > /etc/resolv.conf
        mount -t tmpfs tmpfs /var/lib
        mkdir -p /var/lib/vz/template/cloud
        mount -t tmpfs tmpfs /root
        mount -t tmpfs tmpfs /opt
        mount -t tmpfs tmpfs /usr/local/bin
        mount -t tmpfs tmpfs /var/log
        # Installer-Kopie nach /root (bleibt im NS sichtbar, /home unangetastet)
        cp "$INSTALLER" /root/ntopng-installer.sh
        INSTALLER=/root/ntopng-installer.sh
    fi
    shift  # --inner Flag ablegen
    CASE_NAME="${1:?Case-Name fehlt}"
    PRESET="${2:?Preset fehlt}"
    shift 2
    export PATH="$FAKEBIN:$PATH"
    seed_preset "$PRESET"
    "case_$CASE_NAME"
    exit 0
fi

# ── Main (host-seitig) ─────────────────────────────────────────────────────

echo "🧪 UnifiLAN-Lens Mock-Harness"
echo "   Installer: $INSTALLER"

# Fixtures: dummy-qcow2 (deterministisch, damit die SHA-512-Verifikation passt)
head -c 1048576 /dev/zero > "$ASSETS/dummy.qcow2" 2>/dev/null || true
printf 'ntopng-proxmox-dummy-qcow2\n' >> "$ASSETS/dummy.qcow2"

echo ""
SELECTED=("${CASES[@]}")
if [[ $# -gt 0 ]]; then
    SELECTED=("$@")
fi
for name in "${SELECTED[@]}"; do
    run_case "$name"
done

echo ""
echo "════════════════════════════════════════"
if [[ $FAIL -eq 0 ]]; then
    echo "✅ ALLE ${PASS} TESTS BESTANDEN"
    echo "════════════════════════════════════════"
    exit 0
else
    echo "❌ ${FAIL} von $((PASS + FAIL)) Tests fehlgeschlagen:"
    for c in "${FAILED_CASES[@]}"; do
        echo "   ✘ $c"
    done
    echo "════════════════════════════════════════"
    exit 1
fi
