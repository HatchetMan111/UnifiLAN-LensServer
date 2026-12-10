# 🔎 UnifiLAN-Lens – Netzwerk-Tiefenansicht für dein UniFi-LAN

One-Click-Installer (Proxmox VE) für die tiefere Sicht auf dein UniFi-Netzwerk: **UnifiLAN-Lens** setzt [ntopng](https://www.ntop.org/products/traffic-analysis/ntopng/) (GPLv3, Community-Edition) als kleine VM mit **zwei Netzwerkadaptern** auf — Management plus Mirror-NIC für den gespiegelten UniFi-Switch-Verkehr:

- **net0 – Management:** Web-UI im Browser (`http://<VM-IP>:3000`), DHCP oder statisch
- **net1 – Mirror:** eine eigene Bridge (`vmbr-spiegel`) **ohne IP** – hier kommt der gespiegelte Verkehr aus deinem UniFi-Switch an

ntopng analysiert dann den Traffic deines **gesamten LANs** (DPI): Top-Talker, Apps/Kategorien, neue Geräte, aktive Verbindungen, Geografie/ASN der Gegenstellen, Alerts – mit Historie (RRD-Zeitreihen + redis-Prefs überleben Neustarts). Das ist die tiefere Sicht, die UniFis Dashboard (nur Summen pro Gerät/App) nicht liefert.

```
                        ┌── Uplink ──► Gateway/Router ──► Internet
UniFi-Switch ───────────┤
   │                    └── Mirror-Kopie (RX+TX des Uplinks)
   │  freier Ziel-Port ── Kabel ──► Proxmox NIC2 (in vmbr-spiegel)
   │                                      │
   │                            VM net1 (Mirror-NIC, promisc, keine IP)
   │                            VM net0 (Management, DHCP) ──► Browser :3000
   └── Clients / APs / NAS / TV …
```

## Voraussetzungen

- Proxmox VE (Host-Zugriff als `root`)
- **Zweite physische NIC** im Proxmox-Host (für das Mirror-Kabel) — der Installer nimmt sie per `--mirror-port <nic>` in die Mirror-Bridge auf. **Oder nur eine NIC:** dann mit `--single-nic` installieren (siehe unten) — die Mirror-NIC der VM hängt dann an der Management-Bridge und der UniFi-Mirror-Zielport ist der Switch-Port, an dem der Host selbst hängt. Kein Kabelumbau nötig.
- UniFi-Switch mit **Port-Mirroring**-Support (die meisten USW-Modelle) und ein freier Switch-Port als Mirror-Ziel (im Single-NIC-Modus: der Uplink-Port des Proxmox-Hosts selbst)

## Installation

Auf dem **Proxmox-Host als root** ausführen:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/UnifiLAN-LensServer/main/install/ntopng.sh)" -- --mirror-port enp3s0f1
```

( `<nic>` = die zweite NIC des Hosts, an der später das Mirror-Kabel endet. Namen physischer NICs: `ls /sys/class/net` filtern auf echte Hardware (kein `vmbr*`/`veth*`/`tap*`/`wlp*`), z. B. `enp3s0f1`.)

**Nur eine physische NIC im Host?** Dann stattdessen:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/UnifiLAN-LensServer/main/install/ntopng.sh)" -- --single-nic
```

Im Single-NIC-Modus hängt die Mirror-NIC der VM an der Management-Bridge (`vmbr0`); die gespiegelten Pakete kommen über die bestehende Uplink-Leitung des Hosts in die Bridge zurück und werden dort an die Monitor-NIC geflutet. Als UniFi-Mirror-Ziel dient dann der Switch-Port, an dem der Proxmox-Host selbst hängt (siehe nächster Abschnitt).

Übrigens: Wer trotzdem mit einem falschen `--mirror-port <nic>` startet, wird auf einem Host mit nur einer physischen NIC **automatisch** in den Single-NIC-Modus geschaltet (mit Warnung) statt abzubrechen.

Der Installer legt vollautomatisch an: Debian-12-Cloud-Image (SHA-512-geprüft) → VM (2 vCPU, 4096 MB, 32 GB, `onboot`) → Mirror-Bridge `vmbr-spiegel` inkl. Eintrag in `/etc/network/interfaces` → in der VM ntopng aus dem offiziellen ntop-Stable-Repo + redis, Mirror-NIC **per MAC erkannt** und promiscuous geschaltet, Management-CIDR als lokale Netze übernommen.

Danach:

1. **Web-UI öffnen:** `http://<VM-IP>:3000` — Login **`admin` / `admin`** → sofort eigenes Passwort setzen (Menü → Settings → Users).
2. **UniFi-Mirror einrichten** (nächster Abschnitt).
3. Nach wenigen Sekunden erscheinen Clients, Flows und Top-Talker in der UI.

## UniFi-Port-Mirroring einrichten

1. UniFi Network Application öffnen → **Devices** → deinen Switch auswählen → Tab **Ports**.
2. **Port Mirroring** öffnen (je nach UI-Version: ⋯-Menü / Zahnrad am Port → *Port Mirroring* → *Create/New*).
3. Regel anlegen:
   - **Destination Port:** ein freier Switch-Port (an dem später das Kabel zum Proxmox hängt) — **im Single-NIC-Modus:** der Switch-Port, an dem der Proxmox-Host selbst hängt (dessen Uplink)
   - **Source Port:** der **Uplink zum Gateway/Router**
   - **Direction:** **beide** Richtungen (RX und TX)
4. **Kabel:** Mirror-Ziel-Port des Switches → zweite NIC des Proxmox-Hosts (`--mirror-port`). Im Single-NIC-Modus ist kein neues Kabel nötig — der Host ist bereits am Ziel-Port eingesteckt.
5. Fertig — die Spiegelung ist aktiv, sobald der Switch provisioniert ist.

Hinweise:

- Die Mirror-Kopie enthält alles, was über den Gateway-Uplink läuft (Internetverkehr **und** WLAN-Clients). Verkehr zwischen zwei Geräten *innerhalb* desselben Switches, der nie zum Gateway will, sieht auch ntopng nicht — das ist die Grenze jeder Spiegelung an einer Stelle.
- Ältere Switch-Modelle erlauben pro Ziel-Port nur **eine** Quelle — dann ist der Gateway-Uplink die richtige Wahl.
- Ist das gespiegelte Volumen größer als die Geschwindigkeit des Ziel-Ports (z. B. 2,5-Gbit-LAN → 1-Gbit-Mirror), verwirft der Switch Kopien. Die Statistik bleibt brauchbar, Zähler sind dann Untergrenzen.
- Getaggte VLANs auf dem Uplink werden von ntopng dekodiert; die VLAN-CIDRs ggf. unter **Settings → Interfaces → Local networks** ergänzen, damit sie als „lokal“ gelten.

## Optionen

| Option | Default | Beschreibung |
|---|---|---|
| `--id ID` | nächste freie ab 240 | VM-ID (CTs + VMs werden mitgeprüft) |
| `--hostname NAME` | `UnifLAN-LENS` | VM-Name/Hostname (frühere Versionen: `ntopng` wird erkannt und beim Update umbenannt) |
| `--storage NAME` | `local-lvm` | Storage für die Disk |
| `--disk GB` | `32` | Disk-Größe |
| `--cores N` | `2` | vCPUs |
| `--memory MB` | `4096` | RAM |
| `--bridge BR` | `vmbr0` | Management-Bridge (net0) |
| `--mirror-bridge BR` | `vmbr-spiegel` | Mirror-Bridge (net1, keine IP); wird bei Bedarf angelegt |
| `--mirror-port NIC` | *(keine)* | Physische Host-NIC in der Mirror-Bridge (Kabel vom UniFi-Zielport) |
| `--single-nic` | aus | Host mit nur einer physischen NIC: Mirror-NIC an Management-Bridge; UniFi-Ziel = Host-Uplink-Port |
| `--local-nets LISTE` | *(Auto: Mgmt-CIDR)* | Weitere lokale Netze, z. B. `"10.0.0.0/8"` |
| `--ip CIDR` | `dhcp` | Statische Management-IP, z. B. `192.168.1.60/24` |
| `--gateway GW` | | Gateway für statische IP |
| `--port PORT` | `3000` | Web-UI-Port (HTTP!) |
| `--force` | | Bestehende VM mit gleichem Hostname löschen + neu anlegen |
| `--yes` / `-y` | | Rückfragen überspringen |
| `--update` | | ntopng/redis in der VM erneuern (Daten/Prefs bleiben) |
| `--uninstall` | | VM löschen (Mirror-Bridge bleibt auf dem Host bestehen) |
| `--status` | | Status anzeigen (VM, Services, Web-UI, Mirror-Paketzähler) |
| `--debug` | | Vollständiges `bash -x`-Trace |

Beispiel mit statischer IP und weiteren LANs:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/UnifiLAN-LensServer/main/install/ntopng.sh)" -- --mirror-port enp3s0f1 --ip 192.168.1.60/24 --gateway 192.168.1.1 --local-nets "10.0.0.0/16,172.16.0.0/12"
```

## Betrieb

```bash
# Status (VM, ntopng/redis aktiv?, Web-UI?, Mirror-Paketzähler)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/UnifiLAN-LensServer/main/install/ntopng.sh)" -- --status

# Update (ntopng aus dem Stable-Repo erneuern; Zeitreihen/Prefs bleiben)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/UnifiLAN-LensServer/main/install/ntopng.sh)" -- --update

# Deinstallieren (VM weg; Bridge vmbr-spiegel bleibt – bei Bedarf manuell aus /etc/network/interfaces entfernen)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/UnifiLAN-LensServer/main/install/ntopng.sh)" -- --uninstall
```

In der UI lohnen sich v. a.: **Hosts** (Top-Talker), **Flows** (aktive Verbindungen mit Kategorie/DPI), **Interfaces → Mirror-NIC** (Gesamtverkehr, Top-Apps) und **Alerts** (z. B. neues Gerät im Netz, übermäßiger Traffic eines Hosts).

## Fehlersuche

| Symptom | Prüfen |
|---|---|
| UI leer / 0 Pakete auf der Mirror-NIC | UniFi-Mirror-Regel aktiv? Richtung RX+TX? Kabel Switch-Zielport → Host-NIC2 gesteckt? NIC in `vmbr-spiegel`? Im Gast: `cat /etc/ntopng/mirror-iface.name`, `ip -s link show dev <iface>`, Test: `tcpdump -i <iface> -c 20` (in der VM-Console) |
| `--status` zeigt Paketzähler > 0, aber UI zeigt keine Hosts | kurz warten (DNS/DPI braucht ein paar Sekunden); Interface in der UI ist die Mirror-NIC (`-i=` in `/etc/ntopng/ntopng.conf.d/10-mirror.conf`) |
| Alle Hosts gelten als „remote“ | Management-CIDR wurde nicht übernommen → unter Settings → Interfaces → Local networks die LAN-CIDRs eintragen |
| Mirror-NIC heißt falsch (nach Hardwaretausch in der VM) | Interface wird per MAC erkannt; bei geänderter Mirror-MAC in `qm config <id>` einfach `--update` laufen lassen |
| Login vergessen | Default ist `admin`/`admin` — wenn geändert: redis-Prefs der VM sichern/zurücksetzen (VM-Console: `systemctl stop ntopng redis-server; redis-cli FLUSHALL` setzt Prefs zurück, **löscht aber auch alle User**) |

## Sicherheit

- Die Web-UI läuft über **HTTP** (Port 3000) — nur im LAN/VPN nutzen, **nie** ohne Schutz ins Internet exposen.
- **`admin`/`admin` sofort ändern.** Zusätzlich kannst du in ntopng HTTPS (Port 3001) mit eigenem Zertifikat aktivieren (Settings → UI).
- Die VM sieht den gespiegelten LAN-Verkehr — behandle sie wie einen Sensor im Netz: eigene IP in einem Management-VLAN ist ideal, Firewall-Regeln der Bridge (PVE-Firewall) bei Bedarf aktivieren.
- VM-Root-Passwort steht in der Installations-Summary (nur für die PVE-Konsole der VM).

## Was diese Lösung **nicht** ist

- Kein Ersatz für UniFi (Geräteinventar, WLAN, Routing bleiben UniFi) und kein Sniffnet-Ersatz am Desktop (PCAPs sezieren, Prozess-Zuordnung auf *einem* PC macht weiterhin Sniffnet/Wireshark lokal).
- Kein Voll-Mitschnitt: ntopng analysiert Flows/DPI live, speichert aber keine PCAPs. Für Beweise `tcpdump` direkt auf der Mirror-NIC in der VM fahren.

## Testergebnis / Stand

Mock-Harness (kein Proxmox-Host nötig): **13 Cases / 86 Assertions grün**, ShellCheck sauber. Live-Lauf auf einem echten Proxmox-Host mit UniFi-Switch steht noch aus.

Upstream: [ntopng](https://github.com/ntop/ntopng) (GPLv3) · Paketquelle: offizielles ntop-Stable-APT-Repo (`packages.ntop.org/apt-stable`).
