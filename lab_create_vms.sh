#!/usr/bin/env bash
# Copyright (C) 2026 Davide Marino
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.
# SPDX-License-Identifier: GPL-3.0-or-later
# =============================================================================
# lab_create_vms.sh — Lab con VM annidate per testare la catena (00->03)
#   SENZA baremetal. Gira su un HOST Linux con KVM/libvirt (idealmente >=64 GB
#   RAM e nested virt). Prepara rete e 3 VM che imitano i 3 nodi reali.
#
#   Cosa crea:
#     - bridge trunk osbr0/osbr1 (MTU 9000) per i due bond
#     - VLAN 10 sull'host (osbr0.10 = 10.0.10.1) come gateway mgmt + NAT egress
#     - rete NAT 'os-prov' (192.168.99.0/24) per gli accesso di servizio (NIC prov)
#     - 3 VM Ubuntu 24.04: 5 NIC (1 prov + 2 su osbr0 + 2 su osbr1),
#       1 disco boot + 7 dischi dati qcow2 SPARSE da 1.92 TB (scoperta OSD invariata),
#       cloud-init con bond+VLAN+IP mgmt gia' configurati, utente sudo NOPASSWD e deploy key gia' iniettata.
#
#   Dopo:
#     export LAB_MODE=1
#     # in 00: BOND0_IFACES="e0a e0b"  BOND1_IFACES="e1a e1b"
#     sudo bash 00_bootstrap_baremetal_v2.sh    # (usa gli IP temp gia' impostati)
#     sudo bash 01_prepare_nodes_3NODE.sh ; 01b ; 02 ; 03
#
#   USO:
#     sudo bash lab_create_vms.sh            # crea rete + VM
#     sudo bash lab_create_vms.sh --destroy  # rimuove VM, dischi, reti, bridge
## DAVE
#     sudo bash lab_create_vms.sh --scenario-reale   # VM come i nodi consegnati sul campo:
#         solo bond0 con la VLAN di management (bond0.10), vda (root) + 1 disco dati (vdb),
#         utente sudo CON password, nessuna chiave root, hostname nodo01..03, 4 NIC (niente 'prov').
#         bond1 e le altre VLAN le crea lo script sul nodo (configura_rete_locale.sh).
#         Variabili facoltative:  DATA_DISKS=<n> (default 1)  DATA_DISK_SIZE=<es. 500G> (default 1920G)
## DAVE
# =============================================================================
set -uo pipefail

# ============================ CONFIG ========================================
DEPLOY_KEY="/root/.ssh/id_ed25519_os_3node"   # stessa del 00/lib
IMG_URL="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
POOL_DIR="/var/lib/libvirt/images/os-lab"
BASE_IMG="${POOL_DIR}/noble-base.img"

VM_RAM_MB=16384          # per VM (lab: molto meno dei 512 GB reali)
VM_VCPUS=8
BOOT_GB=40               # 20GB si satura (OpenStack completo + Ceph + ~10GB immagini
                         # container) -> Ceph HEALTH_ERR "low on space". 40 sta comodo.
                         # Sul ferro il boot e' sul BOSS-N1 (480GB): irrilevante.
## DAVE
DATA_DISK_SIZE="${DATA_DISK_SIZE:-1920G}"   # qcow2 SPARSE: appare 1.92TB, consuma ~0 finche' non scrivi
DATA_DISKS="${DATA_DISKS:-}"                 # vuoto = 7 (lab classico) oppure 1 (--scenario-reale)
## DAVE

# nodi: nome -> ultimo ottetto (coerente con lib_topology / 00)
declare -A NODE_OCT=([node01]=11 [node02]=12 [node03]=13)
PROV_NET="192.168.99"    # rete IP temporanei (== TEMP_IPS del 00)
MGMT_GW_IF="osbr0.10"   # VLAN 10 sull'host = gateway mgmt 10.0.10.1
## DAVE
# Subnet di management del lab (primi 3 ottetti). Cambiala se 10.0.10.0/24 e' gia' usata da un altro
# lab sull'host:  sudo MGMT_NET=10.0.110 bash lab_create_vms.sh --scenario-reale
# (solo con --scenario-reale: li' IP e gateway si digitano nel wizard; il lab classico usa i default 10.0.10.x)
MGMT_NET="${MGMT_NET:-10.0.10}"
## DAVE
MAC_PFX="52:54:00:70"    # prefisso MAC (4 ottetti); +oct +nic = MAC valido a 6 ottetti
# =============================================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log(){ echo -e "${GREEN}[INFO]${NC} $*"; }
warn(){ echo -e "${YELLOW}[WARN]${NC} $*"; }
err(){ echo -e "${RED}[ERR]${NC} $*"; }
step(){ echo -e "\n${BLUE}=== $* ===${NC}"; }

[ "$(id -u)" = 0 ] || { err "esegui come root"; exit 1; }

# ------------------------- DESTROY ------------------------------------------
destroy_all() {
  step "Rimozione lab"
  for n in "${!NODE_OCT[@]}"; do
    virsh destroy "$n" 2>/dev/null || true
    virsh undefine "$n" --nvram --remove-all-storage 2>/dev/null || virsh undefine "$n" 2>/dev/null || true
  done
  virsh net-destroy os-prov 2>/dev/null || true
  virsh net-undefine os-prov 2>/dev/null || true
  ip link del "$MGMT_GW_IF" 2>/dev/null || true
  for br in osbr0 osbr1; do ip link del "$br" 2>/dev/null || true; done
  rm -rf "$POOL_DIR"
  log "lab rimosso (bridge, reti, VM, dischi)."
}
## DAVE
SCEN=0
for _a in "$@"; do
  case "$_a" in
    --destroy)         destroy_all; exit 0 ;;
    --scenario-reale)  SCEN=1 ;;
    *) err "opzione sconosciuta: ${_a}  (ammesse: --scenario-reale, --destroy)"; exit 1 ;;
  esac
done
unset _a
if [ "$SCEN" != 1 ] && [ "$MGMT_NET" != "10.0.10" ]; then
  err "MGMT_NET diverso da 10.0.10 e' ammesso solo con --scenario-reale (il lab classico usa i default della lib)"; exit 1
fi
if ! [[ "$MGMT_NET" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then err "MGMT_NET non valido (servono 3 ottetti, es. 10.0.110)"; exit 1; fi
if [ -z "$DATA_DISKS" ]; then if [ "$SCEN" = 1 ]; then DATA_DISKS=1; else DATA_DISKS=7; fi; fi
## DAVE

# ------------------------- PREFLIGHT ----------------------------------------
step "Preflight host"
for c in virsh virt-install qemu-img wget; do
  command -v "$c" >/dev/null 2>&1 || { err "manca '$c'. Installa: libvirt-daemon-system virtinst qemu-utils wget"; exit 1; }
done
SEEDER=""
command -v cloud-localds >/dev/null 2>&1 && SEEDER="cloud-localds"
[ -z "$SEEDER" ] && command -v genisoimage >/dev/null 2>&1 && SEEDER="genisoimage"
[ -z "$SEEDER" ] && { err "serve cloud-localds (pkg cloud-image-utils) o genisoimage"; exit 1; }
grep -qE 'vmx|svm' /proc/cpuinfo && log "virt annidata: disponibile (host-passthrough)" || \
  warn "niente virt annidata: le VM andranno, ma il 02 usera' comunque qemu (LAB_MODE)"
mkdir -p "$POOL_DIR"

# deploy key (se assente) — la iniettiamo via cloud-init cosi' il 00 va a chiave
## DAVE
# (con --scenario-reale NON si inietta nulla: la chiave root la installa l'operatore a mano)
if [ "$SCEN" = 1 ]; then
  PUBKEY=""
else
## DAVE
if [ ! -f "$DEPLOY_KEY" ]; then
  mkdir -p "$(dirname "$DEPLOY_KEY")"; chmod 700 "$(dirname "$DEPLOY_KEY")"
  ssh-keygen -t ed25519 -N "" -f "$DEPLOY_KEY" -C "os-3node-deploy" >/dev/null
  log "deploy key Ed25519 generata: $DEPLOY_KEY"
fi
PUBKEY="$(cat "${DEPLOY_KEY}.pub")"
## DAVE
fi
## DAVE

# ------------------------- RETE HOST ----------------------------------------
setup_host_network() {
  step "Rete host: bridge trunk, VLAN 10 gateway, NAT egress"
## DAVE
  # Un vecchio lab (o una VPN) che tiene gia' 10.0.10.0/24 su un'altra interfaccia manda il
  # traffico verso i nodi nel posto sbagliato: il cutover del 00 poi fallisce con "No route to host".
  local _i _conf=0
  while read -r _i; do
    [ "$_i" = "$MGMT_GW_IF" ] && continue
    err "l'interfaccia '${_i}' ha gia' un indirizzo ${MGMT_NET}.x: residuo di un altro lab o VPN"
    err "  rimuovila:  sudo ip link del ${_i}   (poi, se e' un bridge, anche quello sotto: ip -br link)"
    _conf=1
  done < <(ip -o -4 addr show | awk -v pfx="${MGMT_NET}." 'index($4,pfx)==1 {print $2}' | sed 's/@.*//' | sort -u)
  while read -r _i; do
    [ "$_i" = "$MGMT_GW_IF" ] && continue
    err "esiste una route ${MGMT_NET}.0/24 su '${_i}' (verrebbe usata al posto di ${MGMT_GW_IF})"
    _conf=1
  done < <(ip -o route show ${MGMT_NET}.0/24 | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1)}}' | sort -u)
  [ "$_conf" = 1 ] && { err "pulisci il conflitto e rilancia."; exit 1; }
## DAVE
  # bridge trunk (plain, inoltrano frame taggati fra le VM), MTU 9000
  for br in osbr0 osbr1; do
    if ! ip link show "$br" >/dev/null 2>&1; then
      ip link add "$br" type bridge; ip link set "$br" mtu 9000; ip link set "$br" up
      log "bridge $br creato (MTU 9000)"
    fi
  done
  # VLAN 10 sull'host su osbr0 = gateway mgmt ${MGMT_NET}.1 (raggiunge i nodi post-cutover)
  if ! ip link show "$MGMT_GW_IF" >/dev/null 2>&1; then
    ip link add link osbr0 name "$MGMT_GW_IF" type vlan id 10
    ip addr add ${MGMT_NET}.1/24 dev "$MGMT_GW_IF"; ip link set "$MGMT_GW_IF" up
    log "gateway mgmt ${MGMT_NET}.1 su $MGMT_GW_IF"
  fi
  # rete NAT provisioning (IP temporanei) — DHCP off, IP dati da cloud-init
## DAVE
  # con --scenario-reale la NIC 'prov' non esiste: niente rete os-prov (evita conflitti con altri lab)
  if [ "$SCEN" != 1 ] && ! virsh net-info os-prov >/dev/null 2>&1; then
## DAVE
    cat > "${POOL_DIR}/os-prov.xml" <<XML
<network>
  <name>os-prov</name>
  <forward mode='nat'/>
  <bridge name='osprov0' stp='on' delay='0'/>
  <ip address='${PROV_NET}.1' netmask='255.255.255.0'/>
</network>
XML
    virsh net-define "${POOL_DIR}/os-prov.xml" >/dev/null
    virsh net-start os-prov >/dev/null; virsh net-autostart os-prov >/dev/null
    log "rete NAT os-prov (${PROV_NET}.0/24)"
  fi
  # egress internet per la mgmt ${MGMT_NET}.0/24 (per pull immagini/apt dai nodi)
  sysctl -qw net.ipv4.ip_forward=1
  UPLINK="$(ip -o -4 route show default | awk '{print $5; exit}')"
  if [ -n "$UPLINK" ] && ! iptables -t nat -C POSTROUTING -s ${MGMT_NET}.0/24 -o "$UPLINK" -j MASQUERADE 2>/dev/null; then
    iptables -t nat -A POSTROUTING -s ${MGMT_NET}.0/24 -o "$UPLINK" -j MASQUERADE
    iptables -A FORWARD -s ${MGMT_NET}.0/24 -j ACCEPT; iptables -A FORWARD -d ${MGMT_NET}.0/24 -j ACCEPT
    log "NAT egress ${MGMT_NET}.0/24 -> $UPLINK"
  fi
}

# ------------------------- IMMAGINE BASE ------------------------------------
fetch_base_image() {
  step "Immagine base Ubuntu 24.04"
  if [ ! -f "$BASE_IMG" ]; then
    log "scarico cloud image (una volta sola)..."
    wget -q -O "$BASE_IMG" "$IMG_URL" || { err "download immagine fallito"; exit 1; }
  fi
  log "immagine base: $BASE_IMG"
}

# ------------------------- CREAZIONE VM -------------------------------------
create_vm() {
  local n="$1"; local oct="${NODE_OCT[$n]}"; local d="${POOL_DIR}/${n}"
  mkdir -p "$d"
  step "VM ${n} (mgmt finale ${MGMT_NET}.${oct}, temp ${PROV_NET}.${oct})"
## DAVE
  [ "$SCEN" = 1 ] && step "VM ${n} — scenario reale (solo bond0 + VLAN mgmt ${MGMT_NET}.${oct}, ${DATA_DISKS} disco/hi dati)"
## DAVE

  if virsh dominfo "$n" >/dev/null 2>&1; then warn "${n} esiste gia', salto"; return 0; fi

  # disco boot (overlay sull'immagine base) + resize
  qemu-img create -f qcow2 -F qcow2 -b "$BASE_IMG" "${d}/boot.qcow2" "${BOOT_GB}G" >/dev/null
  # 7 dischi dati SPARSE da 1.92 TB (consumo reale ~0)
  local data_args=""
  for i in $(seq 1 "$DATA_DISKS"); do
    qemu-img create -f qcow2 "${d}/data${i}.qcow2" "$DATA_DISK_SIZE" >/dev/null
    data_args+=" --disk path=${d}/data${i}.qcow2,bus=virtio,cache=unsafe,format=qcow2"
  done

  # cloud-init: hostname, utente sudo NOPASSWD, deploy key su root, IP temp statico
  # NB: SOLO hostname corto, NIENTE 'fqdn'. Se il nodo si chiama 'node01.openstack.local'
  # (FQDN), OVS/ovn-controller registra il chassis col FQDN mentre Nova usa il nome
  # corto -> il binding OVN fallisce con "no OVN chassis for host: node01" e nessuna
  # VM parte. Hostname corto ovunque = Nova e OVN concordano nativamente.
  # STESSA REGOLA SUL FERRO: i nodi reali vanno con hostname corto (o FQDN coerente
  # ovunque), mai un mix corto/FQDN. Vedi LLD, nota operativa OVN.
## DAVE
  if [ "$SCEN" = 1 ]; then
  # Come le consegna chi installa: hostname diverso da quello finale (lo cambia
  # configura_rete_locale.sh), utente sudo CON password, nessuna chiave root.
  # preserve_hostname: senza, cloud-init rimetterebbe il vecchio nome a ogni riavvio.
  # La password va come HASH nel campo 'passwd' dell'utente (il meccanismo piu' robusto di
  # cloud-init) E come chpasswd: l'accesso con password e' l'unico di questo scenario.
  local pwh=""
  command -v openssl >/dev/null 2>&1 && pwh="$(openssl passwd -6 'ChangeMe!' 2>/dev/null)"
  local pwline=""; [ -n "$pwh" ] && pwline="    passwd: '${pwh}'"
  cat > "${d}/user-data" <<UD
#cloud-config
preserve_hostname: true
users:
  - name: ubuntu
    sudo: ALL=(ALL) ALL
    shell: /bin/bash
    lock_passwd: false
${pwline}
ssh_pwauth: true
chpasswd:
  expire: false
  list: |
    ubuntu:ChangeMe!
runcmd:
  - [ hostnamectl, set-hostname, "nodo${n#node}" ]
UD
  else
## DAVE
  cat > "${d}/user-data" <<UD
#cloud-config
hostname: ${n}
prefer_fqdn_over_hostname: false
users:
  - name: ubuntu
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    lock_passwd: false
    ssh_authorized_keys:
      - ${PUBKEY}
ssh_pwauth: true
chpasswd:
  expire: false
  users:
    - {name: ubuntu, password: "ChangeMe!", type: text}
runcmd:
  - [ sh, -c, "mkdir -p /root/.ssh && chmod 700 /root/.ssh" ]
  - [ sh, -c, "echo '${PUBKEY}' >> /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys" ]
  - [ sh, -c, "sed -i 's/^#*PermitRootLogin.*/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config" ]
  - [ sh, -c, "systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true" ]
UD
## DAVE
  fi
## DAVE
  ## DAVE - le VM nascono come le consegna il team di installazione: Ubuntu aggiornato,
  ## IP di management sulla VLAN 10 e bond/VLAN GIA' configurati (come farebbe il 00).
  ## La NIC 'prov' resta solo come accesso di servizio dall'host, senza default route.
  ## Il bond usa il MAC della sua prima NIC (filtro anti-spoofing di libvirt).
  if [ "$SCEN" = 1 ]; then
  # Solo bond0 + VLAN di management (chiamata bond0.10, come la chiamerebbero gli installatori,
  # NON vlan10 come nel nostro piano). bond1 e le altre VLAN NON esistono: le crea lo script.
  # Le due NIC di bond1 ci sono ma sono libere, senza bond. Nessuna NIC 'prov'.
  cat > "${d}/network-config" <<NC
version: 2
ethernets:
  e0a: {match: {macaddress: "${MAC_PFX}:${oct}:01"}, set-name: e0a, dhcp4: false, mtu: 9000}
  e0b: {match: {macaddress: "${MAC_PFX}:${oct}:02"}, set-name: e0b, dhcp4: false, mtu: 9000}
  e1a: {match: {macaddress: "${MAC_PFX}:${oct}:03"}, set-name: e1a, dhcp4: false, optional: true}
  e1b: {match: {macaddress: "${MAC_PFX}:${oct}:04"}, set-name: e1b, dhcp4: false, optional: true}
bonds:
  bond0:
    interfaces: [e0a, e0b]
    macaddress: "${MAC_PFX}:${oct}:01"
    mtu: 9000
    parameters: {mode: active-backup, mii-monitor-interval: 100}
vlans:
  bond0.10: {id: 10, link: bond0, mtu: 1500, addresses: [${MGMT_NET}.${oct}/24], routes: [{to: default, via: ${MGMT_NET}.1}], nameservers: {addresses: [8.8.8.8, 1.1.1.1]}}
NC
  else
  cat > "${d}/network-config" <<NC
version: 2
ethernets:
  prov:
    match: {macaddress: "${MAC_PFX}:${oct}:00"}
    set-name: prov
    dhcp4: false
    addresses: [${PROV_NET}.${oct}/24]
  e0a: {match: {macaddress: "${MAC_PFX}:${oct}:01"}, set-name: e0a, dhcp4: false, mtu: 9000}
  e0b: {match: {macaddress: "${MAC_PFX}:${oct}:02"}, set-name: e0b, dhcp4: false, mtu: 9000}
  e1a: {match: {macaddress: "${MAC_PFX}:${oct}:03"}, set-name: e1a, dhcp4: false, mtu: 9000}
  e1b: {match: {macaddress: "${MAC_PFX}:${oct}:04"}, set-name: e1b, dhcp4: false, mtu: 9000}
bonds:
  bond0:
    interfaces: [e0a, e0b]
    macaddress: "${MAC_PFX}:${oct}:01"
    mtu: 9000
    parameters: {mode: active-backup, mii-monitor-interval: 100}
  bond1:
    interfaces: [e1a, e1b]
    macaddress: "${MAC_PFX}:${oct}:03"
    mtu: 9000
    parameters: {mode: active-backup, mii-monitor-interval: 100}
vlans:
  vlan10: {id: 10, link: bond0, mtu: 1500, addresses: [10.0.10.${oct}/24], routes: [{to: default, via: 10.0.10.1}], nameservers: {addresses: [8.8.8.8, 1.1.1.1]}}
  vlan20: {id: 20, link: bond0, mtu: 9000, addresses: [10.0.20.${oct}/24]}
  vlan30: {id: 30, link: bond0, mtu: 1500}
  vlan40: {id: 40, link: bond1, mtu: 9000, addresses: [10.0.40.${oct}/24]}
  vlan50: {id: 50, link: bond1, mtu: 9000, addresses: [10.0.50.${oct}/24]}
NC
  fi
  ## DAVE
  # seed cloud-init
  if [ "$SEEDER" = "cloud-localds" ]; then
    cloud-localds -N "${d}/network-config" "${d}/seed.iso" "${d}/user-data"
  else
    ( cd "$d" && cp user-data meta-data 2>/dev/null; echo "instance-id: ${n}" > meta-data
      genisoimage -output seed.iso -volid cidata -joliet -rock user-data meta-data network-config >/dev/null 2>&1 )
  fi

## DAVE
  # NIC: [prov (rete NAT) solo nel lab classico] + 2 su osbr0 + 2 su osbr1, MAC deterministici
  local -a net_args=()
  [ "$SCEN" = 1 ] || net_args+=(--network network=os-prov,model=virtio,mac="${MAC_PFX}:${oct}:00")
  net_args+=(--network bridge=osbr0,model=virtio,mac="${MAC_PFX}:${oct}:01",mtu.size=9000
             --network bridge=osbr0,model=virtio,mac="${MAC_PFX}:${oct}:02",mtu.size=9000
             --network bridge=osbr1,model=virtio,mac="${MAC_PFX}:${oct}:03",mtu.size=9000
             --network bridge=osbr1,model=virtio,mac="${MAC_PFX}:${oct}:04",mtu.size=9000)
## DAVE
  if virt-install --name "$n" --memory "$VM_RAM_MB" --vcpus "$VM_VCPUS" \
    --cpu host-passthrough --machine q35 \
    --disk path="${d}/boot.qcow2",bus=virtio,format=qcow2 \
    ${data_args} \
    --disk path="${d}/seed.iso",device=cdrom \
    "${net_args[@]}" \
    --os-variant ubuntu24.04 --import --graphics none --noautoconsole >/dev/null; then
    log "${n} creata (RAM ${VM_RAM_MB}MB, ${VM_VCPUS} vCPU, ${DATA_DISKS} dischi dati sparse)"
  else
    err "${n}: virt-install FALLITO"; return 1
  fi
}

# ------------------------- MAIN ---------------------------------------------
setup_host_network
fetch_base_image
FAILED=0
for n in node01 node02 node03; do create_vm "$n" || FAILED=$((FAILED+1)); done
if [ "$FAILED" -ne 0 ]; then
  err "${FAILED} VM non create. Pulisci e riprova:  sudo bash lab_create_vms.sh --destroy"
  exit 1
fi

## DAVE
if [ "$SCEN" = 1 ]; then
cat <<EOF

+--------------------------------------------------------------+
   Lab SCENARIO REALE pronto — 3 VM come i nodi consegnati
+--------------------------------------------------------------+
  Stato dei nodi: SOLO bond0 con la VLAN di management 'bond0.10' (${MGMT_NET}.11/.12/.13 /24,
  gateway ${MGMT_NET}.1 con NAT). bond1, le altre VLAN e le chiavi root NON ci sono.
  Dischi: vda (root) + ${DATA_DISKS} disco/hi dati (vdb...) da ${DATA_DISK_SIZE}. NIC: e0a e0b (bond0), e1a e1b (liberi).
  Hostname: nodo01/02/03 (li rinomina configura_rete_locale.sh).
  Utente: ubuntu / ChangeMe!  (sudo CON password). Nessuna NIC 'prov': se perdi la rete,
  si rientra SOLO dalla console:   virsh console node01      (uscita: Ctrl + ])

  Come nella procedura sul campo, su ogni nodo:
    1. dal host, copia il pacchetto:   scp -r <pacchetto> ubuntu@${MGMT_NET}.11:/home/ubuntu/
    2. console:  sudo -i ; export LAB_MODE=1 LAB_KVM=0 ; cd <pacchetto> ; chmod +x *.sh
    3. console:  ip link del bond0.10        (toglie la VLAN di management degli installatori)
    4. console:  bash configura_rete_locale.sh        (node02/03: copia prima topology.conf e ifaces.conf, usa --usa-piano)
       Valori del lab: VLAN mgmt 10, overlay 20, external 30, Ceph public 40, Ceph cluster 50;
       subnet ${MGMT_NET}.0/24, 10.0.20.0/24, 10.0.30.0/24 (external, senza IP), 10.0.40.0/24, 10.0.50.0/24;
       gateway ${MGMT_NET}.1, DNS 8.8.8.8, VIP ${MGMT_NET}.100; porte bond0: e0a e0b; porte bond1: e1a e1b.
    5. chiavi root a mano (procedura), poi:  bash configura_topologia.sh  (External: subnet/gateway/pool a piacere)
    6. in tmux:  export LAB_MODE=1 LAB_KVM=0 ; ./install.sh --from-node

  Distruggere tutto:  sudo bash lab_create_vms.sh --destroy
EOF
exit 0
fi
## DAVE

cat <<EOF

+--------------------------------------------------------------+
   Lab pronto — 3 VM che imitano i nodi reali
+--------------------------------------------------------------+
  Nodi (mgmt):  10.0.10.11 / .12 / .13   gia' su bond0 + VLAN 10/20/30/40/50
                (come consegnati dal team di installazione; utente ubuntu / ChangeMe!)
  Accesso servizio (solo debug): ${PROV_NET}.11 / .12 / .13 su NIC 'prov', senza default route
  Gateway mgmt: 10.0.10.1 (su ${MGMT_GW_IF}, con NAT verso internet)
  Deploy key:   ${DEPLOY_KEY} (gia' iniettata su root@ delle VM)

  Attendi ~1-2 min il primo boot (cloud-init), poi verifica:
    ssh -i ${DEPLOY_KEY} root@10.0.10.11 'hostname; cat /proc/net/bonding/bond0 | head -5'

  Poi: copia i due pacchetti e la deploy key su node01 e lancia da LI' (in tmux):
    LAB_MODE=1 LAB_KVM=1 ./run_all.sh --from-node
  (oppure, dall'host, la catena classica: sudo LAB_MODE=1 LAB_KVM=1 bash 00_bootstrap_baremetal_v2.sh ...)

  Note lab (attese, non bug):
    - i bond sono active-backup (i bridge non fanno LACP): il 00 lo sa
    - il 02 usa qemu se manca la virt annidata
    - la external verso internet resta fuori scope (test East-West nel 03)

  Distruggere tutto:  sudo bash lab_create_vms.sh --destroy
EOF
