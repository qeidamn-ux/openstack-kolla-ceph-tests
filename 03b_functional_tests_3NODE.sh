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
# 03b_functional_tests_3NODE.sh — TEST FUNZIONALI del cloud deployato.
#   Pacchetto "test funzionali". Gira DALL'HOST di deploy, DOPO il 03.
#   Usa lib_topology.sh del pacchetto DEPLOY (DEPLOY_DIR, o cartella sorella
#   OPENSTACK_deploy_*): la topologia ha una sola sorgente.
#
#   ORDINE: 00 -> 01 -> 01b -> 02 -> 03 -> [ QUESTO ]
#
#   Cosa fa (non cambia la configurazione del cloud: crea solo risorse di prova os-*):
#     1. verifica HA (Galera/RabbitMQ/VIP) + servizi + OVN + Ceph backend + Skyline
#     2. verifica Barbican (store/list/delete di un secret)
#     3. SMOKE TEST AUTOSUFFICIENTE (no internet): 2 VM sulla stessa rete tenant
#        (Geneve) che si pingano East-West, esito letto dalla console log; piu'
#        un volume Ceph attaccato. Prova overlay+DHCP+SG+Ceph senza uscita esterna.
#        Conferma anche la MTU tenant = 1500 (path_mtu del 02).
#     4. riepilogo + procedura di test HA failover
#
#   Prerequisito: il 03 deve aver creato openrc, flavor m1.tiny e keypair os-key.
#
#   USO:
#     sudo bash 03b_functional_tests_3NODE.sh
#     sudo bash 03b_functional_tests_3NODE.sh --no-smoke   # salta lo smoke test
#   Esito: exit 0 se tutto OK, 1 se almeno una verifica fallisce.
# =============================================================================
set -uo pipefail

# ============================ CONFIG ========================================
# Localizza il pacchetto DEPLOY (serve lib_topology.sh, sorgente unica della topologia).
# Ordine: $DEPLOY_DIR, questa cartella, cartella sorella OPENSTACK_deploy_*.
_HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -z "${DEPLOY_DIR:-}" ]; then
  if [ -f "$_HERE/lib_topology.sh" ]; then DEPLOY_DIR="$_HERE"
  else DEPLOY_DIR="$(ls -d "$_HERE"/../OPENSTACK_deploy_*/ 2>/dev/null | sort | tail -1)"; fi
fi
if [ ! -f "${DEPLOY_DIR:-/nonexistent}/lib_topology.sh" ]; then
  echo "ERRORE: pacchetto deploy non trovato (manca lib_topology.sh)." >&2
  echo "  Esporta DEPLOY_DIR=/percorso/OPENSTACK_deploy_..." >&2
  exit 1
fi
source "$DEPLOY_DIR/lib_topology.sh"
VENV_PATH="/opt/kolla-venv"
## DAVE - con proxy: le chiamate al VIP/ai nodi (curl locale) restano dirette
# FIX: topo_proxy_url esiste solo nelle versioni del deploy con il supporto proxy ("command not found")
if declare -F topo_proxy_url >/dev/null && [ -n "$(topo_proxy_url)" ]; then
  export no_proxy="$(topo_no_proxy)" NO_PROXY="$(topo_no_proxy)"
fi
## DAVE

# --- rete TENANT di test (Geneve overlay) ---
TEST_NET_NAME="os-test-net"
TEST_SUBNET_CIDR="10.100.0.0/24"
EXPECTED_TENANT_MTU=1500                # deve combaciare col path_mtu del 02

CIRROS_VER="0.6.2"
CIRROS_URL="https://download.cirros-cloud.net/${CIRROS_VER}/cirros-${CIRROS_VER}-x86_64-disk.img"
# =============================================================================

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log_info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }
log_step()  { echo -e "\n${BLUE}=== $* ===${NC}"; }
log_ok()    { echo -e "  ${GREEN}[OK]${NC} $*"; }
log_fail()  { echo -e "  ${RED}[FAIL]${NC} $*"; }

DO_SMOKE=1
for arg in "$@"; do
  case "$arg" in
    --no-smoke) DO_SMOKE=0 ;;
    --help|-h)  sed -n '2,25p' "$0"; exit 0 ;;
    *) log_error "Opzione sconosciuta: $arg"; exit 1 ;;
  esac
done

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=30)
ssh_dep()  { ssh "${SSH_OPTS[@]}" -i "$DEPLOY_KEY" "root@${DEPLOY_NODE_IP}" "$@"; }
ssh_node() { local ip="$1"; shift; ssh "${SSH_OPTS[@]}" -i "$DEPLOY_KEY" "root@${ip}" "$@"; }
FAILURES=0

# esegue un blocco 'openstack' sul nodo deploy con venv + admin openrc
osc_block() { ssh_dep "source ${VENV_PATH}/bin/activate; source /root/admin-openrc.sh; $*"; }

# ------------------------- 0. Precheck --------------------------------------
precheck() {
  log_step "Precheck (servono 02 e 03 completati)"
  ssh_dep true >/dev/null 2>&1 || { log_error "${DEPLOY_NODE} irraggiungibile."; exit 1; }
  ssh_dep "test -f /etc/kolla/globals.yml" || { log_error "globals.yml assente: esegui il 02."; exit 1; }
  ssh_dep "test -f /root/admin-openrc.sh" || { log_error "admin-openrc.sh assente: esegui il 03 (configurazione)."; exit 1; }
  if [ "$DO_SMOKE" = 1 ]; then
    osc_block "openstack flavor show m1.tiny >/dev/null 2>&1 && openstack keypair show os-key >/dev/null 2>&1" \
      || { log_error "flavor m1.tiny o keypair os-key assenti: esegui il 03 (configurazione)."; exit 1; }
  fi
  log_ok "nodo di deploy raggiungibile, 02 e 03 completati"
}


# ------------------------- 2. Verifica HA / servizi / OVN / Ceph -------------
verify_platform() {
  log_step "Verifica HA, servizi, OVN, Ceph"
  # FIX: le righe [FAIL] stampate sul nodo remoto non incrementavano FAILURES: exit 0 anche
  # con Galera o OVN rotti. Ora l'output viene raccolto, mostrato e contato.
  local out nf
  out="$(ssh_dep "N_CONTROL=${#CONTROL_NODES[@]} bash -s" << 'ENDSSH'
source /opt/kolla-venv/bin/activate
source /root/admin-openrc.sh

echo "--- MariaDB Galera (atteso ${N_CONTROL}) ---"
DBPASS=$(awk '/^database_password:/{print $2}' /etc/kolla/passwords.yml)
sz=$(docker exec mariadb mysql -uroot -p"$DBPASS" -e "SHOW STATUS LIKE 'wsrep_cluster_size'" 2>/dev/null | awk 'NR==2{print $2}')
[ "$sz" = "$N_CONTROL" ] && echo "  [OK] cluster_size=$sz" || echo "  [FAIL] cluster_size=$sz (atteso $N_CONTROL)"

echo "--- RabbitMQ ---"
# FIX: la riga vuota dopo "Running Nodes" faceva vedere un nodo in meno; ora si contano i nodi
rmq=$(docker exec rabbitmq rabbitmqctl cluster_status 2>/dev/null | awk 'tolower($0) ~ /running nodes/{f=1; next} f && /^$/ && n {f=0} f && /rabbit@/{print; n++}')
echo "$rmq"
nr=$(grep -c 'rabbit@' <<<"$rmq")
[ "$nr" = "$N_CONTROL" ] && echo "  [OK] RabbitMQ: $nr nodi in esecuzione" || echo "  [FAIL] RabbitMQ: $nr nodi in esecuzione (attesi $N_CONTROL)"

echo "--- servizi OpenStack (attesi: keystone glance nova neutron cinderv3 placement heat barbican) ---"
openstack service list -f value -c Name 2>/dev/null | sort | tr '\n' ' '; echo
for s in keystone glance nova neutron cinderv3 placement heat barbican; do
  openstack service list -f value -c Name 2>/dev/null | grep -qix "$s" || echo "  [WARN] servizio '$s' assente"
done

echo "--- OVN ---"
docker ps --format '{{.Names}}' | grep -qE 'ovn_northd|ovn_nb_db|ovn_sb_db' && echo "  [OK] OVN northd + NB/SB attivi" || echo "  [FAIL] container OVN mancanti"
openstack network agent list -f value -c "Agent Type" -c Alive 2>/dev/null | sed 's/^/    /' || true

echo "--- Cinder su Ceph ---"
openstack volume service list -f value -c Binary -c Host -c State 2>/dev/null | grep -i "cinder-volume" | sed 's/^/    /'
openstack volume service list -f value -c Host 2>/dev/null | grep -qi "@rbd" && echo "  [OK] backend cinder-volume@rbd presente" || echo "  [WARN] backend rbd non visto"

echo "--- Ceph ---"
# FIX: lo stato di Ceph era solo stampato; HEALTH_ERR o Ceph irraggiungibile ora contano come FAIL
ch=$(ceph health 2>/dev/null || cephadm shell -- ceph health 2>/dev/null | tail -n1)
case "$ch" in
  HEALTH_OK*)   echo "  [OK] $ch" ;;
  HEALTH_WARN*) echo "  [WARN] $ch" ;;
  *)            echo "  [FAIL] Ceph: ${ch:-non raggiungibile}" ;;
esac

## DAVE
if grep -Eq "^enable_skyline: *[\"']?yes[\"']?" /etc/kolla/globals.yml; then
  echo "--- Skyline ---"
  VIPA=$(awk '/^kolla_internal_vip_address:/{gsub(/"/,"",$2); print $2}' /etc/kolla/globals.yml)
  code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "http://${VIPA}:9999/" 2>/dev/null)
  case "$code" in 200|301|302) echo "  [OK] console Skyline su http://${VIPA}:9999 (HTTP $code)" ;;
                  *) echo "  [WARN] console Skyline non risponde su http://${VIPA}:9999 (HTTP ${code:-nessuna risposta})" ;; esac
fi
## DAVE
ENDSSH
)"
  echo "$out"
  nf=$(grep -c '\[FAIL\]' <<<"$out")
  if [ "$nf" -gt 0 ]; then log_fail "verifica piattaforma: $nf controlli in FAIL"; FAILURES=$((FAILURES+nf)); fi
}

## DAVE
# ------------------------- 3. Verifica Barbican -----------------------------
verify_barbican() {
  log_step "Verifica Barbican (store/list/delete di un secret)"
  local out
  out="$(osc_block "
    href=\$(openstack secret store --name os-selftest --payload 'os-secret-ok' -f value -c 'Secret href' 2>/dev/null)
    [ -n \"\$href\" ] || { echo 'STORE_FAIL'; exit 0; }
    openstack secret get \"\$href\" --payload -f value -c 'Payload' 2>/dev/null
    openstack secret delete \"\$href\" 2>/dev/null
  ")"
  if echo "$out" | grep -q "os-secret-ok"; then
    log_ok "Barbican: secret creato, letto e cancellato (crypto plugin funzionante)"
  else
    log_fail "Barbican non funziona come atteso:"; echo "$out" | sed 's/^/      | /'
    FAILURES=$((FAILURES+1))
  fi
}
## DAVE

download_cirros() {
  log_step "Immagine CirrOS ${CIRROS_VER}"
  local out
  out="$(ssh_dep "CIRROS_URL='${CIRROS_URL}' CIRROS_VER='${CIRROS_VER}' bash -s" << 'ENDSSH'
source /opt/kolla-venv/bin/activate; source /root/admin-openrc.sh
if openstack image show cirros >/dev/null 2>&1; then echo "IMG_OK già presente"; exit 0; fi
f="/tmp/cirros-${CIRROS_VER}.img"
## DAVE - curl (capisce NO_PROXY con subnet, wget no); se il file e' gia' in $f (portato a mano) non scarica
[ -s "$f" ] || curl -fsSL -m 300 -o "$f" "$CIRROS_URL" || { rm -f "$f"; echo "DOWNLOAD_FAIL"; exit 0; }
## DAVE
openstack image create --disk-format qcow2 --container-format bare --public --file "$f" cirros >/dev/null 2>&1 \
  && echo "IMG_OK creata" || echo "IMG_CREATE_FAIL"
ENDSSH
)"
  case "$out" in
    *IMG_OK*)        log_ok "immagine cirros pronta"; return 0 ;;
    *DOWNLOAD_FAIL*) log_warn "download CirrOS fallito: egress verso download.cirros-cloud.net assente (proxy compreso)."
                     log_warn "  Aggiungilo alla richiesta firewall/proxy, oppure copia l'immagine in /tmp/cirros-${CIRROS_VER}.img su ${DEPLOY_NODE} e rilancia. Salto lo smoke test."
                     return 1 ;;
    *)               log_fail "creazione immagine fallita: $out"; FAILURES=$((FAILURES+1)); return 1 ;;
  esac
}

# ------------------------- 6. Smoke test end-to-end (OVN) -------------------
smoke_test() {
  log_step "Smoke test AUTOSUFFICIENTE (no internet): 2 VM East-West + volume Ceph"
  local out
  out="$(ssh_dep "TEST_NET_NAME='${TEST_NET_NAME}' TEST_SUBNET_CIDR='${TEST_SUBNET_CIDR}' \
                  EXPECTED_TENANT_MTU='${EXPECTED_TENANT_MTU}' bash -s" << 'ENDSSH'
source /opt/kolla-venv/bin/activate; source /root/admin-openrc.sh
set -e

# rete tenant overlay (Geneve) + subnet con DHCP (nessun router, nessun external:
# il test e' interno alla rete tenant, non serve uscita)
openstack network show "$TEST_NET_NAME" >/dev/null 2>&1 || openstack network create "$TEST_NET_NAME" >/dev/null
openstack subnet show "${TEST_NET_NAME}-subnet" >/dev/null 2>&1 || \
  openstack subnet create --network "$TEST_NET_NAME" --subnet-range "$TEST_SUBNET_CIDR" \
    "${TEST_NET_NAME}-subnet" >/dev/null

# CONFERMA MTU (il path_mtu del 02 deve dare reti tenant a EXPECTED_TENANT_MTU)
mtu=$(openstack network show "$TEST_NET_NAME" -f value -c mtu 2>/dev/null)
[ "$mtu" = "$EXPECTED_TENANT_MTU" ] && echo "MTU_OK $mtu" || echo "MTU_WARN $mtu (atteso $EXPECTED_TENANT_MTU)"

# ICMP intra-tenant sul security group default (di norma il default consente gia'
# il traffico dalla stessa SG; lo rendiamo esplicito per non avere falsi negativi)
openstack security group rule list default -f value 2>/dev/null | grep -qi "icmp" || \
  openstack security group rule create --proto icmp --remote-group default default >/dev/null 2>&1 || true

NETID=$(openstack network show "$TEST_NET_NAME" -f value -c id)

# VM BERSAGLIO: si limita a esistere e rispondere ai ping
# FIX: una os-target rimasta da un'esecuzione precedente (es. SHUTOFF dopo uno spegnimento del lab)
# veniva riusata: "VM bersaglio non ACTIVE" e niente ping. Se non e' ACTIVE si elimina e si ricrea.
st0=$(openstack server show os-target -f value -c status 2>/dev/null || echo "")
if [ -n "$st0" ] && [ "$st0" != "ACTIVE" ]; then
  echo "  [INFO] os-target esistente in stato $st0: la ricreo"
  openstack server delete --wait os-target >/dev/null 2>&1 || true
fi
openstack server show os-target >/dev/null 2>&1 || \
  openstack server create --image cirros --flavor m1.tiny --nic net-id="$NETID" --key-name os-key os-target >/dev/null
for i in $(seq 1 40); do
  st=$(openstack server show os-target -f value -c status 2>/dev/null || echo "")
  { [ "$st" = "ACTIVE" ] || [ "$st" = "ERROR" ]; } && break; sleep 5
done
echo "TARGET_STATUS $st"
TIP=$(openstack server show os-target -f value -c addresses 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -1)
echo "TARGET_IP $TIP"

# VM PROBE: userdata che pinga il bersaglio e SCRIVE L'ESITO SULLA CONSOLE.
# Cosi' il test e' completamente automatico: niente SSH, niente floating IP,
# niente internet. Leggiamo la console log per l'esito.
if [ "$st" = "ACTIVE" ] && [ -n "$TIP" ]; then
  cat > /tmp/os_probe_ud.sh <<UD
#!/bin/sh
sleep 25
if ping -c 4 -W 2 $TIP >/dev/null 2>&1; then echo "OS_EASTWEST_OK"; else echo "OS_EASTWEST_FAIL"; fi
UD
  # FIX: una os-probe rimasta da un'esecuzione precedente ha ancora OS_EASTWEST_OK nella console:
  # il test passava senza pingare nulla. La probe si ricrea sempre, su un host diverso dal bersaglio
  # (cosi' il ping attraversa davvero il tunnel Geneve).
  openstack server delete --wait os-probe >/dev/null 2>&1 || true
  THOST=$(openstack server show os-target -f value -c OS-EXT-SRV-ATTR:host 2>/dev/null || true)
  PHOST=$(openstack compute service list --service nova-compute -f value -c Host -c State 2>/dev/null | awk -v t="$THOST" '$2=="up" && $1!=t{print $1; exit}' || true)
  AZ=""; [ -n "$PHOST" ] && AZ="--availability-zone nova:$PHOST"
  echo "PROBE_HOST ${PHOST:-qualsiasi} (bersaglio su ${THOST:-?})"
  # shellcheck disable=SC2086
  openstack server create --image cirros --flavor m1.tiny --nic net-id="$NETID" $AZ \
      --key-name os-key --user-data /tmp/os_probe_ud.sh os-probe >/dev/null
  for i in $(seq 1 40); do
    st2=$(openstack server show os-probe -f value -c status 2>/dev/null || echo "")
    { [ "$st2" = "ACTIVE" ] || [ "$st2" = "ERROR" ]; } && break; sleep 5
  done
  echo "PROBE_STATUS $st2"
  # attendo che lo userdata abbia scritto l'esito sulla console (~fino a 4 min)
  for i in $(seq 1 24); do
    clog=$(openstack console log show os-probe 2>/dev/null || echo "")
    echo "$clog" | grep -q "OS_EASTWEST_OK"   && { echo "EASTWEST_OK"; break; }
    echo "$clog" | grep -q "OS_EASTWEST_FAIL" && { echo "EASTWEST_FAIL"; break; }
    sleep 10
  done
fi

# TEST CEPH: volume RBD creato e attaccato al bersaglio (Cinder+Ceph end-to-end)
openstack volume show os-vol >/dev/null 2>&1 || openstack volume create --size 1 os-vol >/dev/null
for i in $(seq 1 20); do
  vst=$(openstack volume show os-vol -f value -c status 2>/dev/null || echo "")
  case "$vst" in available|in-use|error) break;; esac; sleep 3
done
if [ "$vst" = "available" ] && [ "$st" = "ACTIVE" ]; then
  openstack server add volume os-target os-vol >/dev/null 2>&1 || true
  for i in $(seq 1 20); do
    vst=$(openstack volume show os-vol -f value -c status 2>/dev/null || echo "")
    [ "$vst" = "in-use" ] && break; sleep 3
  done
fi
echo "VOLUME_STATUS $vst"
openstack server list --name os- -f value -c Name -c Status -c Networks 2>/dev/null | sed 's/^/    /'
ENDSSH
)"
  echo "$out" | grep -vE "^(MTU_|TARGET_|PROBE_STATUS|EASTWEST_|VOLUME_)" | sed 's/^/  /'
  echo "$out" | grep -q "MTU_OK"          && log_ok "MTU tenant = ${EXPECTED_TENANT_MTU} (path_mtu del 02 confermato)" || echo "$out" | grep MTU_WARN | sed 's/^/  [WARN] /'
  echo "$out" | grep -q "TARGET_STATUS ACTIVE" && log_ok "VM bersaglio ACTIVE (Nova+KVM+Ceph)" || { log_fail "VM bersaglio non ACTIVE"; FAILURES=$((FAILURES+1)); }
  if echo "$out" | grep -q "EASTWEST_OK"; then
    log_ok "Ping VM->VM riuscito: overlay Geneve + DHCP + security group OK (senza internet)"
  else
    log_fail "Ping East-West non riuscito/concluso:"; echo "$out" | grep -E "TARGET_IP|PROBE_STATUS|EASTWEST_FAIL" | sed 's/^/      /'
    FAILURES=$((FAILURES+1))
  fi
  echo "$out" | grep -q "VOLUME_STATUS in-use" && log_ok "Volume Ceph RBD attaccato (Cinder+Ceph end-to-end)" || log_warn "volume Ceph non risultato in-use (verifica manuale)"
}

print_summary() {
  echo ""
  if [ "$FAILURES" -eq 0 ]; then
    cat << EOF
+--------------------------------------------------------------+
   [OK] 03b — Test funzionali superati
+--------------------------------------------------------------+
  Verificato: HA control plane, OVN, Ceph backend, Barbican, VM East-West (no internet)
  Nota      : floating IP verso internet FUORI SCOPE (decisione di progetto).

  Procedura test HA failover in fondo all'output.
EOF
  else
    cat << EOF
+--------------------------------------------------------------+
   [!] 03b completato con ${FAILURES} problema/i — rivedi sopra
+--------------------------------------------------------------+
EOF
  fi


  local vip_master="${CONTROL_NODES[0]}"
  cat << EOF

  ── TEST HA FAILOVER (manuale) ─────────────────────────────
  1. Trova il nodo con il VIP:
       for n in ${CONTROL_NODES[*]}; do
         ssh -i ${DEPLOY_KEY} root@\$(...) "ip -o addr | grep ${VIP} && echo \$n"
       done
  2. Spegni quel nodo control (es. ${vip_master}):  virsh/ipmi power off
  3. Verifica che il VIP migri e Horizon risponda:
       ping ${VIP} ; curl -s -o /dev/null -w '%{http_code}' http://${VIP}
  4. Galera deve mantenere il quorum (atteso $(( ${#CONTROL_NODES[@]} - 1 )) nodi):
       docker exec mariadb mysql -uroot -p\$DBPASS -e "SHOW STATUS LIKE 'wsrep_cluster_size'"
  5. Riaccendi il nodo e verifica il ritorno a ${#CONTROL_NODES[@]}.
     [OK] HA se: VIP migra, quorum mantenuto, VM esistenti continuano a girare.
EOF
}

main() {
  log_step "03b Test funzionali"
  topo_validate || { log_error "Topologia non valida (lib_topology.sh)"; exit 1; }
  precheck
  verify_platform
  ## DAVE
  verify_barbican
  ## DAVE
  if [ "$DO_SMOKE" = 1 ]; then
    if download_cirros; then smoke_test; else log_warn "smoke test saltato (immagine CirrOS non disponibile)"; fi
  else
    log_warn "smoke test saltato (--no-smoke)"
  fi
  print_summary
  [ "$FAILURES" -eq 0 ] || exit 1
}

main
