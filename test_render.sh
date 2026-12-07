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
# test_render.sh — TEST OFFLINE dei generatori di configurazione.
#   NON serve baremetal ne' VM: rende inventory / netplan / globals / reservation
#   / host-map cephadm per le 3 fasi (3/6/9 nodi) e verifica gli invarianti.
#   Cattura la classe di bug piu' probabile: heredoc, interpolazione, topologia.
#
#   Da rilanciare OGNI VOLTA che si tocca lib_topology.sh (es. coi VLAN reali):
#   se qualcosa si rompe, lo si scopre qui invece che a meta' deploy.
#
#   Pacchetto "test funzionali": collauda gli script del pacchetto DEPLOY, che cerca in
#   $DEPLOY_DIR, in questa cartella, oppure in una cartella sorella OPENSTACK_deploy_*.
#
#   USO:  bash test_render.sh </dev/null
#         DEPLOY_DIR=/percorso/OPENSTACK_deploy_... bash test_render.sh </dev/null
#   Richiede: bash, python3 (PyYAML opzionale ma consigliato).
# =============================================================================
set -uo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -z "${DEPLOY_DIR:-}" ]; then
  if [ -f "$DIR/lib_topology.sh" ]; then DEPLOY_DIR="$DIR"
  else DEPLOY_DIR="$(ls -d "$DIR"/../OPENSTACK_deploy_*/ 2>/dev/null | sort | tail -1)"; fi
fi
if [ ! -f "${DEPLOY_DIR:-/nonexistent}/lib_topology.sh" ]; then
  echo "ERRORE: pacchetto deploy non trovato (manca lib_topology.sh)." >&2
  echo "  Esporta DEPLOY_DIR=/percorso/OPENSTACK_deploy_..." >&2
  exit 1
fi
DEPLOY_DIR="$(cd "$DEPLOY_DIR" && pwd)"
PASS=0; FAIL=0
ok(){ echo -e "  \033[0;32m[PASS]\033[0m $*"; PASS=$((PASS+1)); }
ko(){ echo -e "  \033[0;31m[FAIL]\033[0m $*"; FAIL=$((FAIL+1)); }
hdr(){ echo -e "\n\033[0;34m=== $* ===\033[0m"; }

HAVE_YAML=0; python3 -c 'import yaml' 2>/dev/null && HAVE_YAML=1
yaml_ok(){ [ "$HAVE_YAML" = 1 ] && python3 -c "import yaml,sys; yaml.safe_load(open('$1'))" 2>/dev/null; }
# ritorna l'errore del parser (vuoto = valido); usato per messaggi diagnostici
yaml_err(){ python3 -c "import yaml,sys; yaml.safe_load(open(sys.argv[1]))" "$1" 2>&1; }
# dir temporanea PRIVATA (niente collisioni /tmp fra root e utente)
TD="$(mktemp -d)"; trap 'rm -rf "$TD"' EXIT
# FIX (blocco 19): install.sh e run_all.sh lanciano questo controllo con l'ambiente dell'operatore. Il 7/12 in
# lab LAB_MODE=1 esportato e il topology.conf reale (10.0.110.x) nella cartella del deploy davano 3 FAIL
# falsi (bond 802.3ad e MAC "sul ferro", SELF di node02 su 10.0.10.12). I controlli verificano gli script
# con i valori di default: si lavora su una copia del deploy senza topology.conf, ifaces.conf e
# secrets.conf dell'operatore, e senza le variabili di modalita' ereditate (i test le impostano da soli).
unset LAB_MODE LAB_KVM TOPOLOGY_CONF IFACES_CONF TOPO_FORCE_SELF
mkdir -p "$TD/deploy"
tar -C "$DEPLOY_DIR" --exclude=./.git --exclude='./logs-*' --exclude=./topology.conf --exclude=./ifaces.conf \
  --exclude=./secrets.conf -cf - . | tar -C "$TD/deploy" -xf -
DEPLOY_DIR="$TD/deploy"

# imposta i ruoli di una fase e ri-deriva (usa la vera topo_derive della lib)
set_phase() {
  case "$1" in
    3) declare -gA NODE_MGMT_IP=([node01]=10.0.10.11 [node02]=10.0.10.12 [node03]=10.0.10.13)
       CONTROL_NODES=(node01 node02 node03); MON_NODES=(node01 node02 node03)
       MGR_NODES=(node01 node02); COMPUTE_NODES=(node01 node02 node03) ;;
    6) declare -gA NODE_MGMT_IP=([node01]=10.0.10.11 [node02]=10.0.10.12 [node03]=10.0.10.13 \
                                 [node04]=10.0.10.14 [node05]=10.0.10.15 [node06]=10.0.10.16)
       CONTROL_NODES=(node01 node02 node03); MON_NODES=(node01 node02 node03)
       MGR_NODES=(node01 node02); COMPUTE_NODES=(node04 node05 node06) ;;
    9) declare -gA NODE_MGMT_IP=([node01]=10.0.10.11 [node02]=10.0.10.12 [node03]=10.0.10.13 \
                                 [node04]=10.0.10.14 [node05]=10.0.10.15 [node06]=10.0.10.16 \
                                 [node07]=10.0.10.17 [node08]=10.0.10.18 [node09]=10.0.10.19)
       CONTROL_NODES=(node01 node02 node03 node04 node05); MON_NODES=(node01 node02 node03 node04 node05)
       MGR_NODES=(node01 node02 node03); COMPUTE_NODES=(node06 node07 node08 node09) ;;
  esac
  topo_derive
  # NODE_OCTET: il 00 lo costruisce nel suo config block; qui lo ricreo per fase
  declare -gA NODE_OCTET=(); for _k in "${ALL_NODES[@]}"; do NODE_OCTET[$_k]="$(node_octet "$_k")"; done
}

# splicer identico a quello del 01
cat > $TD/os_splice.py <<'PY'
import sys
src,dst,gf=sys.argv[1:4]
blocks={}; cur=None
for line in open(gf):
    line=line.rstrip('\n')
    if line.startswith('@@GROUP '): cur=line.split(' ',1)[1].strip(); blocks[cur]=[]
    elif cur is not None and line.strip(): blocks[cur].append(line)
lines=open(src).read().splitlines(); out=[]; i=0
while i<len(lines):
    s=lines[i].strip()
    if s.startswith('[') and s.endswith(']') and s[1:-1] in blocks:
        out.append(lines[i]); out.extend(blocks[s[1:-1]]); out.append(''); i+=1
        while i<len(lines) and not (lines[i].strip().startswith('[') and lines[i].strip().endswith(']')): i+=1
        continue
    out.append(lines[i]); i+=1
open(dst,'w').write('\n'.join(out)+'\n')
PY
cat > $TD/multinode.tmpl <<'EOF'
[control]
c01
[network]
n01
[compute]
cmp01
[monitoring]
m01
[storage]
s01
[deployment]
localhost ansible_connection=local
[baremetal:children]
control
network
compute
storage
monitoring
[nova-compute:children]
compute
[loadbalancer:children]
network
EOF

# ---- estrai i generatori "puri" dagli script reali (senza SSH) --------------
source "$DEPLOY_DIR/lib_topology.sh"

# generate_netplan da 00 (usa lib + BOND*_IFACES; solo 'cat', nessun SSH)
eval "$(sed -n '/^generate_netplan()/,/^}/p' "$DEPLOY_DIR/00_bootstrap_baremetal_v2.sh")"
BOND0_IFACES="ocp0 pcie0"; BOND1_IFACES="ocp1 pcie1"
declare -A BOND0_OVERRIDE=(); declare -A BOND1_OVERRIDE=()
bond0_of() { echo "${BOND0_OVERRIDE[$1]:-$BOND0_IFACES}"; }
bond1_of() { echo "${BOND1_OVERRIDE[$1]:-$BOND1_IFACES}"; }

# generate_globals da 02: stub di ssh_dep -> scrive in locale
# (ogni altro comando "fallisce": cosi' masakari_flag vede un globals senza enable_masakari)
# STUB_MASAKARI_ON=1 simula un globals.yml gia' presente con enable_masakari: "yes"
ssh_dep() { case "$1" in "cat > /etc/kolla/globals.yml") cat > $TD/globals.rendered ;; *enable_masakari*) cat >/dev/null; [ "${STUB_MASAKARI_ON:-0}" = 1 ] ;; *) cat >/dev/null; return 1 ;; esac; }
type log_info >/dev/null 2>&1 || log_info() { :; }
type log_warn >/dev/null 2>&1 || log_warn() { :; }
eval "$(sed -n '/^masakari_flag()/,/^}/p' "$DEPLOY_DIR/02_deploy_openstack_3NODE.sh")"
eval "$(sed -n '/^generate_globals()/,/^}/p' "$DEPLOY_DIR/02_deploy_openstack_3NODE.sh")"
# variabili che generate_globals si aspetta dal 02
OPENSTACK_RELEASE="2025.1"; VENV_PATH="/opt/kolla-venv"
IFACE_MGMT="$IF_MGMT"; IFACE_TUNNEL="$IF_OVERLAY"
IFACE_STORAGE="$IF_CEPHPUB"; IFACE_EXTERNAL="$IF_EXT"
NEUTRON_GLOBAL_PHYSNET_MTU=1500; NEUTRON_PATH_MTU=1538; BARBICAN_CRYPTO_PLUGIN="simple_crypto"
NOVA_VIRT_TYPE="kvm"; [ "${LAB_MODE:-0}" = 1 ] && NOVA_VIRT_TYPE="qemu"
COORD_BACKEND="redis"   # backend di coordinamento Cinder (come nel 02)
log_step(){ :; }; log_ok(){ :; }

for PH in 3 6 9; do
  hdr "FASE ${PH} NODI"
  set_phase "$PH"

  # 1) validazione topologia
  if topo_validate >$TD/tv 2>&1; then ok "topo_validate accetta la topologia"; else ko "topo_validate rifiuta: $(cat $TD/tv)"; fi

  # 2) inventory: ogni host ha ansible_host; control/compute disgiunti se >3
  topo_emit_inventory > $TD/groups.txt
  python3 $TD/os_splice.py $TD/multinode.tmpl $TD/inv.ini $TD/groups.txt
  # ogni nodo compare con ansible_host?
  miss=0; for n in "${ALL_NODES[@]}"; do grep -q "^$n ansible_host=" $TD/inv.ini || miss=$((miss+1)); done
  [ "$miss" = 0 ] && ok "inventory: tutti i ${#ALL_NODES[@]} nodi hanno ansible_host" || ko "inventory: $miss nodi senza ansible_host"
  # [*:children] preservate?
  grep -q "baremetal:children" $TD/inv.ini && grep -q "nova-compute:children" $TD/inv.ini \
    && ok "inventory: mappature [*:children] preservate" || ko "inventory: mappature servizi perse"
  # control/compute disgiunti a >3 nodi
  if [ "$PH" -gt 3 ]; then
    overlap=0
    for n in "${CONTROL_NODES[@]}"; do _in_array "$n" "${COMPUTE_NODES[@]}" && overlap=$((overlap+1)); done
    [ "$overlap" = 0 ] && ok "control e compute DISGIUNTI (control isolato)" || ko "control/compute si sovrappongono ($overlap)"
  else
    ok "fase 3: iperconvergenza totale attesa (control=compute)"
  fi
  # storage = tutti
  [ "${#STORAGE_NODES[@]}" = "${#ALL_NODES[@]}" ] && ok "storage = tutti i nodi (${#STORAGE_NODES[@]})" || ko "storage != tutti"

  # 3) MON/MGR dispari e csv coerente
  _is_odd "${#MON_NODES[@]}" && ok "MON dispari (${#MON_NODES[@]})" || ko "MON pari (${#MON_NODES[@]})"
  [ "$(topo_mon_csv)" = "$(IFS=,; echo "${MON_NODES[*]}")" ] && ok "topo_mon_csv coerente" || ko "topo_mon_csv errata"

  # 4) host-map cephadm valida (parsabile come declare -A)
  hm="$(topo_emit_cephadm_hostmap)"
  ( eval "$hm"; [ "${#H[@]}" = "${#ALL_NODES[@]}" ] ) && ok "host-map cephadm valida (${#ALL_NODES[@]} host)" || ko "host-map cephadm non valida"

  # 5) IP derivati corretti (mgmt/overlay/cephpub/cephclu sullo stesso ottetto)
  n1="${ALL_NODES[0]}"; oct="$(node_octet "$n1")"
  [ "$(overlay_ip "$n1")" = "${OVERLAY_NET}.${oct}" ] && [ "$(cephclu_ip "$n1")" = "${CEPHCLU_NET}.${oct}" ] \
    && ok "IP derivati coerenti per $n1 (ottetto $oct)" || ko "IP derivati incoerenti"

  # 6) netplan del primo nodo: YAML valido + MTU giuste
  generate_netplan "$n1" > "$TD/netplan.yaml"
  if [ "$HAVE_YAML" = 0 ]; then ok "netplan generato (PyYAML assente: salto parse)"
  elif e="$(yaml_err "$TD/netplan.yaml")"; then ok "netplan YAML valido"
  else ko "netplan YAML NON valido — $(echo "$e" | tr '\n' ' ' | tail -c 160)"; fi
  grep -q "id: ${VLAN_OVERLAY}" "$TD/netplan.yaml" && grep -q "mtu: 9000" "$TD/netplan.yaml" \
    && ok "netplan: overlay VID ${VLAN_OVERLAY} + jumbo presenti" || ko "netplan: overlay/MTU mancanti"

  # 7) globals.yml: YAML valido + chiavi chiave
  if [ "$PH" = 3 ]; then   # generate_globals e' il 3-node deploy
    generate_globals
    if [ "$HAVE_YAML" = 0 ]; then ok "globals generato (PyYAML assente)"
    elif e="$(yaml_err "$TD/globals.rendered")"; then ok "globals.yml YAML valido"
    else ko "globals.yml YAML NON valido — $(echo "$e" | tr '\n' ' ' | tail -c 160)"; fi
    if [ "$HAVE_YAML" = 1 ]; then
      python3 - "$NOVA_VIRT_TYPE" "$TD/globals.rendered" <<'PY' && ok "globals: OVN+Barbican+Ceph+virt coerenti" || ko "globals: valori chiave errati"
import yaml,sys
d=yaml.safe_load(open(sys.argv[2]))
assert d['neutron_plugin_agent']=='ovn'
assert d['enable_barbican']=='yes'
assert d['nova_backend_ceph']=='yes'
assert d['nova_compute_virt_type']==sys.argv[1]
assert 'kolla_install_type' not in d
PY
    fi
## DAVE
    ## DAVE - NTP_LOCAL_MASTER: precheck NTP di Kolla disattivato solo in quella modalita'
    grep -q 'prechecks_enable_host_ntp_checks' "$TD/globals.rendered" && ko "globals: precheck NTP disattivato senza NTP_LOCAL_MASTER" || ok "globals: precheck NTP attivo di default"
    NTP_LOCAL_MASTER=node01 generate_globals >/dev/null 2>&1
    grep -q '^prechecks_enable_host_ntp_checks: "false"' "$TD/globals.rendered" && ok "globals: con NTP_LOCAL_MASTER il precheck NTP e' disattivato" || ko "globals: NTP_LOCAL_MASTER non disattiva il precheck NTP"
    if [ "$HAVE_YAML" = 1 ]; then python3 -c "import yaml,sys; yaml.safe_load(open(sys.argv[1]))" "$TD/globals.rendered" 2>/dev/null && ok "globals con NTP_LOCAL_MASTER: YAML valido" || ko "globals con NTP_LOCAL_MASTER: YAML non valido"; fi
    unset NTP_LOCAL_MASTER; generate_globals >/dev/null 2>&1
    ## DAVE
    grep -q 'keepalived_virtual_router_id: "51"' "$TD/globals.rendered" && ok "globals: router id VRRP di default 51" || ko "globals: router id VRRP di default non 51"
    VRRP_ROUTER_ID=77 generate_globals
    grep -q 'keepalived_virtual_router_id: "77"' "$TD/globals.rendered" && ok "globals: VRRP_ROUTER_ID configurabile (77)" || ko "globals: VRRP_ROUTER_ID ignorato"
    generate_globals
## DAVE
    # Masakari: spento alla prima generazione, CONSERVATO se il 04 l'ha gia' acceso
    grep -q '^enable_masakari: "no"' "$TD/globals.rendered" \
      && ok "globals: enable_masakari = no alla prima generazione" || ko "globals: enable_masakari iniziale non e' no"
    STUB_MASAKARI_ON=1 generate_globals
    grep -q '^enable_masakari: "yes"' "$TD/globals.rendered" \
      && ok "globals: rilancio del 02 conserva enable_masakari yes" || ko "globals: il 02 spegne enable_masakari"
    ENABLE_MASAKARI=1 generate_globals
    grep -q '^enable_masakari: "no"' "$TD/globals.rendered" \
      && ok "globals: ENABLE_MASAKARI=1 nell'ambiente NON forza yes (solo il 04 lo accende)" || ko "globals: ENABLE_MASAKARI forza yes dal 02"
    unset ENABLE_MASAKARI STUB_MASAKARI_ON
    # Skyline (requisito funzionale): attivo di default, spegnibile, valore invalido -> yes, una sola chiave
    generate_globals
    grep -q '^enable_skyline: "yes"' "$TD/globals.rendered" \
      && ok "globals: enable_skyline = yes di default" || ko "globals: enable_skyline non e' yes di default"
    [ "$(grep -c '^enable_skyline:' "$TD/globals.rendered")" = 1 ] \
      && ok "globals: enable_skyline compare una sola volta" || ko "globals: enable_skyline duplicato o assente"
    ENABLE_SKYLINE=no generate_globals
    grep -q '^enable_skyline: "no"' "$TD/globals.rendered" \
      && ok "globals: ENABLE_SKYLINE=no lo spegne" || ko "globals: ENABLE_SKYLINE=no ignorato"
    ENABLE_SKYLINE=boh generate_globals
    grep -q '^enable_skyline: "yes"' "$TD/globals.rendered" \
      && ok "globals: ENABLE_SKYLINE non valido -> yes" || ko "globals: ENABLE_SKYLINE non valido accettato"
    if [ "$HAVE_YAML" = 1 ]; then
      python3 -c "import yaml,sys; d=yaml.safe_load(open(sys.argv[1])); assert d['enable_skyline']=='yes' and d['enable_horizon']=='yes'" "$TD/globals.rendered" \
        && ok "globals: Skyline attivo e Horizon resta attivo" || ko "globals: Skyline/Horizon incoerenti"
    fi
    unset ENABLE_SKYLINE
  fi
done

# ---- 04_masakari: sintassi, modalita' per fase, patch inventory ------------
hdr "MASAKARI (04)"
bash -n "$DEPLOY_DIR/04_masakari.sh" && ok "04_masakari.sh: sintassi" || ko "04_masakari.sh: errore di sintassi"
eval "$(awk '/^topo_overlap\(\) \{/,/^\}/' "$DEPLOY_DIR/04_masakari.sh")"
for PH in 3 6 9; do
  set_phase "$PH"
  if topo_overlap; then m=hyperconverged; else m=isolated; fi
  want=isolated; [ "$PH" = 3 ] && want=hyperconverged
  [ "$m" = "$want" ] && ok "fase ${PH} nodi -> modalita' ${m}" || ko "fase ${PH} nodi: modalita' ${m}, attesa ${want}"
done
awk "/<< 'PY'/{f=1;next} /^PY\$/{f=0} f" "$DEPLOY_DIR/04_masakari.sh" > "$TD/inv_patch.py"
[ -s "$TD/inv_patch.py" ] && ok "patch inventory estratta dal 04" || ko "patch inventory non estraibile dal 04"
mk_inv() { printf '%s\n' '[control]' 'node01' '' '[compute]' 'node01' '' '[hacluster:children]' 'control' '' '[hacluster-remote:children]' 'compute' '' '[loadbalancer:children]' 'network' > "$1"; }
mk_inv "$TD/inv1"
r="$(python3 "$TD/inv_patch.py" "$TD/inv1" hyperconverged)"
[ "$r" = CHANGED ] && ok "inventory iperconvergente: modificato" || ko "inventory iperconvergente: $r"
if awk '/^\[hacluster-remote:children\]/{f=1;next} /^\[/{f=0} f&&NF' "$TD/inv1" | grep -q .; then
  ko "iperconvergente: [hacluster-remote] non e' vuoto"; else ok "iperconvergente: [hacluster-remote] vuoto"; fi
grep -q '^\[loadbalancer:children\]' "$TD/inv1" && grep -q '^network' "$TD/inv1" \
  && ok "iperconvergente: altre sezioni intatte" || ko "iperconvergente: sezioni vicine danneggiate"
[ "$(python3 "$TD/inv_patch.py" "$TD/inv1" hyperconverged)" = UNCHANGED ] \
  && ok "patch inventory idempotente" || ko "patch inventory non idempotente"
r="$(python3 "$TD/inv_patch.py" "$TD/inv1" isolated)"
if [ "$r" = CHANGED ] && awk '/^\[hacluster-remote:children\]/{f=1;next} /^\[/{f=0} f&&NF' "$TD/inv1" | grep -qx compute; then
  ok "ritorno a control isolato: [hacluster-remote] = compute"; else ko "ritorno a control isolato fallito ($r)"; fi
printf '[control]\nnode01\n' > "$TD/inv2"; python3 "$TD/inv_patch.py" "$TD/inv2" isolated >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && ok "inventory senza sezione: errore esplicito" || ko "inventory senza sezione non segnalato (rc=$rc)"

# ---- 05_reset: guardie, dry-run non distruttivo, ordine dei passi ------------
hdr "RESET (05)"
bash -n "$DEPLOY_DIR/05_reset.sh" && ok "05_reset.sh: sintassi" || ko "05_reset.sh: errore di sintassi"
mkdir -p "$TD/rbin"
cat > "$TD/rbin/ssh" <<'STUB'
#!/usr/bin/env bash
a=("$@"); ip=""; nf=0; for x in "${a[@]}"; do case "$x" in root@*) ip="${x#root@}";; -n) nf=1;; esac; done
cmd="${a[$((${#a[@]}-1))]}"; [ "$nf" = 0 ] && [ ! -t 0 ] && cat >/dev/null
echo "$ip :: $cmd" >> "$STUB_LOG"
case "$cmd" in
  *"print \$1"*) echo "/dev/sdb";;
  *"ls /var/lib/ceph"*) echo "11111111-2222-3333-4444-555555555555";;
  *"lsblk -no FSTYPE"*) exit 1;;
esac
exit 0
STUB
chmod +x "$TD/rbin/ssh"
cp "$DEPLOY_DIR/05_reset.sh" "$DEPLOY_DIR/lib_topology.sh" "$TD/"; sed -i 's/sleep 10/sleep 0/' "$TD/05_reset.sh"
rr() { ( cd "$TD" && TOPO_FORCE_SELF="${TOPO_FORCE_SELF-}" STUB_LOG="$TD/rlog" PATH="$TD/rbin:$PATH" timeout 60 bash 05_reset.sh "$@" ) </dev/null >"$TD/rout" 2>&1; }
: > "$TD/rlog"
( cd "$TD" && env -u LAB_MODE TOPO_FORCE_SELF= STUB_LOG="$TD/rlog" PATH="$TD/rbin:$PATH" bash 05_reset.sh --level all --dry-run ) >"$TD/rout" 2>&1 </dev/null
[ $? -ne 0 ] && grep -q "Esporta LAB_MODE" "$TD/rout" \
  && ok "05: senza LAB_MODE esplicito rifiuta" || ko "05: parte senza LAB_MODE"
LAB_MODE=1 rr; [ $? -ne 0 ] && ok "05: senza --level rifiuta" || ko "05: parte senza --level"
LAB_MODE=1 rr --level boh; [ $? -ne 0 ] && ok "05: livello sconosciuto rifiutato" || ko "05: accetta un livello inventato"
: > "$TD/rlog"; LAB_MODE=0 rr --level all --dry-run; rc=$?
[ $rc = 0 ] && ok "05: dry-run livello all termina" || ko "05: dry-run fallito (rc=$rc)"
if grep -qE "destroy|rm-cluster|wipefs|rm -rf|docker rm|pool rm|vgremove|genpwd" "$TD/rlog"; then
  ko "05: il dry-run ha emesso comandi distruttivi"; else ok "05: il dry-run non emette comandi distruttivi"; fi
: > "$TD/rlog"; printf 'si\n' | ( cd "$TD" && TOPO_FORCE_SELF= STUB_LOG="$TD/rlog" PATH="$TD/rbin:$PATH" LAB_MODE=0 timeout 60 bash 05_reset.sh --level ceph ) >"$TD/rout" 2>&1
grep -qE "destroy|rm-cluster|wipefs|docker rm" "$TD/rlog" \
  && ko "05: sul ferro la frase sbagliata NON ha fermato il reset" || ok "05: sul ferro la frase sbagliata ferma tutto"
: > "$TD/rlog"; printf 'DISTRUGGI ceph node01 node02 node03\n' | ( cd "$TD" && TOPO_FORCE_SELF= STUB_LOG="$TD/rlog" PATH="$TD/rbin:$PATH" LAB_MODE=0 timeout 60 bash 05_reset.sh --level ceph --yes ) >"$TD/rout" 2>&1
[ "$(grep -c 'rm-cluster' "$TD/rlog")" = 3 ] && ok "05: frase giusta -> rm-cluster su 3 nodi" || ko "05: rm-cluster non su 3 nodi"
last="$(grep 'rm-cluster' "$TD/rlog" | tail -1 | cut -d' ' -f1)"
[ "$last" = "10.0.10.11" ] && ok "05: il nodo di deploy (con la CLI Ceph) e' l'ultimo" || ko "05: ordine rm-cluster errato (ultimo=$last)"
[ "$(grep -n 'destroy' "$TD/rlog" | head -1 | cut -d: -f1)" -lt "$(grep -n 'rm-cluster' "$TD/rlog" | head -1 | cut -d: -f1)" ] \
  && ok "05: OpenStack distrutto prima di Ceph" || ko "05: Ceph smontato prima di OpenStack"
: > "$TD/rlog"; LAB_MODE=1 rr --level openstack --yes
grep -qE "rm-cluster|wipefs|pool rm" "$TD/rlog" && ko "05: livello openstack tocca Ceph" || ok "05: livello openstack lascia Ceph intatto"

## DAVE
# ---- lancio DA UN NODO del cluster: rilevamento SELF e flag --from-node -------
hdr "LANCIO DA UN NODO (SELF / --from-node)"
mkdir -p "$TD/ipbin"
cat > "$TD/ipbin/ip" <<'STUB'
#!/usr/bin/env bash
# finto 'ip -o -4 addr show': IP locale scelto da STUB_LOCAL_IP
echo "2: vlan10    inet ${STUB_LOCAL_IP:-192.168.1.50}/24 brd 10.0.10.255 scope global vlan10"
STUB
cat > "$TD/ipbin/hostname" <<'STUB'
#!/usr/bin/env bash
# finto hostname: il test non deve dipendere dal nome della macchina su cui gira
echo "${STUB_HOSTNAME:-host-esterno}"
STUB
chmod +x "$TD/ipbin/ip" "$TD/ipbin/hostname"
selfof() { ( env STUB_LOCAL_IP="$1" PATH="$TD/ipbin:$PATH" LAB_MODE=0 bash -c 'source "$1/lib_topology.sh"; echo "[$SELF]"' _ "$DEPLOY_DIR" ) 2>/dev/null; }
[ "$(selfof 10.0.10.12)" = "[node02]" ] && ok "SELF: l'IP di management locale identifica il nodo (node02)" || ko "SELF: node02 non riconosciuto"
[ "$(selfof 192.168.1.50)" = "[]" ] && ok "SELF: host esterno -> vuoto" || ko "SELF: host esterno scambiato per un nodo"
[ "$(TOPO_FORCE_SELF=node03 LAB_MODE=0 bash -c 'source "$1/lib_topology.sh"; echo "[$SELF]"' _ "$DEPLOY_DIR" 2>/dev/null)" = "[node03]" ] \
  && ok "SELF: TOPO_FORCE_SELF forza il nodo (solo test)" || ko "SELF: override non rispettato"

: > "$TD/rlog"; TOPO_FORCE_SELF=node01 LAB_MODE=0 rr --level openstack
rc=$?; { [ $rc -ne 0 ] && grep -q "from-node" "$TD/rout" && [ ! -s "$TD/rlog" ]; } \
  && ok "05 da un nodo senza --from-node: rifiuta senza toccare nulla" || ko "05 da un nodo parte senza --from-node (rc=$rc)"
: > "$TD/rlog"; TOPO_FORCE_SELF=node01 LAB_MODE=0 rr --level all --dry-run; rc=$?
[ $rc = 0 ] && ok "05 da un nodo: --dry-run ammesso senza flag" || ko "05 da un nodo: dry-run rifiutato (rc=$rc)"
: > "$TD/rlog"; TOPO_FORCE_SELF=node01 LAB_MODE=1 rr --level openstack --from-node --yes; rc=$?
{ grep -q "nodo di lancio" "$TD/rout" && grep -q destroy "$TD/rlog"; } \
  && ok "05 --from-node su un nodo: parte e avvisa che il nodo di lancio viene ripulito" || ko "05 --from-node su un nodo non funziona (rc=$rc)"
TOPO_FORCE_SELF= LAB_MODE=1 rr --level openstack --from-node --dry-run; rc=$?
[ $rc -ne 0 ] && ok "05 --from-node su host esterno: rifiuta" || ko "05 --from-node accettato su host esterno"

( cd "$DEPLOY_DIR" && TOPO_FORCE_SELF=node01 LAB_MODE=0 timeout 30 bash 00_bootstrap_baremetal_v2.sh ) </dev/null >"$TD/o00" 2>&1; rc=$?
{ [ $rc -ne 0 ] && grep -q "from-node" "$TD/o00"; } && ok "00 da un nodo senza --from-node: rifiuta (niente cutover)" || ko "00 da un nodo parte senza --from-node (rc=$rc)"
( cd "$DEPLOY_DIR" && TOPO_FORCE_SELF= LAB_MODE=0 timeout 30 bash 00_bootstrap_baremetal_v2.sh --from-node ) </dev/null >"$TD/o00" 2>&1; rc=$?
[ $rc -ne 0 ] && ok "00 --from-node su host esterno: rifiuta" || ko "00 --from-node accettato su host esterno"
( cd "$DEPLOY_DIR" && TOPO_FORCE_SELF=node01 LAB_MODE=0 timeout 30 bash run_all.sh ) </dev/null >"$TD/o00" 2>&1; rc=$?
{ [ $rc -ne 0 ] && grep -q "from-node" "$TD/o00"; } && ok "run_all da un nodo senza --from-node: rifiuta" || ko "run_all da un nodo parte senza --from-node (rc=$rc)"
( cd "$DEPLOY_DIR" && TOPO_FORCE_SELF= LAB_MODE=0 timeout 30 bash run_all.sh --from-node ) </dev/null >"$TD/o00" 2>&1; rc=$?
[ $rc -ne 0 ] && ok "run_all --from-node su host esterno: rifiuta" || ko "run_all --from-node accettato su host esterno"
## DAVE

## DAVE
# ---- nomi delle interfacce parametrizzabili (bond/VLAN con nomi qualsiasi) ------
hdr "NOMI INTERFACCE (IF_*, ifaces.conf, --detect-ifaces)"
mkdir -p "$TD/ipdet"
cat > "$TD/ipdet/ip" <<'STUB'
#!/usr/bin/env bash
# finto 'ip' di un nodo. STUB_SCHEME: default (vlan10/bond0) | custom (nomi liberi) | mixed (node02 diverso)
o=${STUB_OCT:-11}; sch=${STUB_SCHEME:-custom}
nm() {
  if [ "$sch" = default ]; then
    case $1 in mgmt) echo vlan10;; ovl) echo vlan20;; ext) echo vlan30;; cpub) echo vlan40;; cclu) echo vlan50;; b0) echo bond0;; b1) echo bond1;; esac
  else
    case $1 in mgmt) { [ "$sch" = mixed ] && [ "$o" = 12 ] && echo mgmtx; } || echo mgmt;; ovl) echo ovl;; ext) echo ext;; cpub) echo cpub;; cclu) echo cclu;; b0) echo team0;; b1) echo team1;; esac
  fi
}
par() { case $1 in mgmt|ovl|ext) nm b0;; *) nm b1;; esac; }
line() { echo "9: $(nm $1)@$(par $1): <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc noqueue state UP mode DEFAULT group default qlen 1000\    link/ether aa:bb:cc:dd:ee:0$o brd ff:ff:ff:ff:ff:ff promiscuity 0 minmtu 0 maxmtu 65535 \    vlan protocol 802.1Q id $2 <REORDER_HDR> addrgenmode eui64 numtxqueues 1"; }
case "$*" in
  "-o -4 addr show")
    echo "1: lo    inet 127.0.0.1/8 scope host lo"
    echo "2: $(nm mgmt)    inet 10.0.10.$o/24 brd 10.0.10.255 scope global $(nm mgmt)"
    echo "3: $(nm ovl)    inet 10.0.20.$o/24 brd 10.0.20.255 scope global $(nm ovl)"
    echo "4: $(nm cpub)    inet 10.0.40.$o/24 brd 10.0.40.255 scope global $(nm cpub)"
    echo "5: $(nm cclu)    inet 10.0.50.$o/24 brd 10.0.50.255 scope global $(nm cclu)" ;;
  "-o link show dev "*)
    for r in mgmt ovl cpub cclu ext; do [ "$(nm $r)" = "${5}" ] && { case $r in mgmt) id=10;; ovl) id=20;; ext) id=30;; cpub) id=40;; cclu) id=50;; esac; line $r $id; }; done ;;
  "-o -4 addr show scope global")
    echo "2: $(nm mgmt)    inet 10.0.10.$o/24 brd 10.0.10.255 scope global $(nm mgmt)"
    echo "3: $(nm ovl)    inet 10.0.20.$o/24 brd 10.0.20.255 scope global $(nm ovl)" ;;
  "-o -4 addr show dev "*|"-d -o link show dev "*)
    x="${@: -1}"; [ "$x" = "global" ] && x="${@: -3:1}"
    for r in mgmt ovl cpub cclu ext; do [ "$(nm $r)" = "$x" ] && { case $r in mgmt) id=10;; ovl) id=20;; ext) id=30;; cpub) id=40;; cclu) id=50;; esac
      case "$1 $2 $3" in "-o -4 addr") echo "2: $x    inet 10.0.$((id)).$o/24 scope global $x";; *) line $r $id;; esac; }; done ;;
  "-o route show default") echo "default via 10.0.10.1 dev $(nm mgmt) proto static" ;;
  "-d -o link show type vlan")
    line mgmt 10; line ovl 20; line ext 30; line cpub 40; line cclu 50 ;;
esac
STUB
chmod +x "$TD/ipdet/ip"
detect_run() { # $1 = schema; stampa "rc=.. mgmt=.. b0=.. b1=.. ext=.."
  ( unset IF_MGMT IF_OVERLAY IF_EXT IF_CEPHPUB IF_CEPHCLU IF_BOND0 IF_BOND1
    export IFACES_CONF="$TD/ifaces.$1" LAB_MODE=0 STUB_SCHEME="$1"
    source "$DEPLOY_DIR/lib_topology.sh" >/dev/null 2>&1
    declare -A NODE_OCTET=(); for k in "${ALL_NODES[@]}"; do NODE_OCTET[$k]="$(node_octet "$k")"; done
    NODES=("${ALL_NODES[@]}")
    final_ip() { echo "${NODE_MGMT_IP[$1]}"; }
    ssh_key() { local ip="$1"; shift; STUB_OCT="${ip##*.}" PATH="$TD/ipdet:$PATH" "$@"; }
    log_step(){ :; }; log_ok(){ :; }; log_warn(){ :; }; log_fail(){ :; }
    eval "$(sed -n '/^phase_detect()/,/^}/p' "$DEPLOY_DIR/00_bootstrap_baremetal_v2.sh")"
    phase_detect; echo "rc=$? mgmt=$IF_MGMT b0=$IF_BOND0 b1=$IF_BOND1 ext=$IF_EXT cpub=$IF_CEPHPUB"
  ) 2>/dev/null | tail -n1
}
r="$(detect_run custom)"
[ "$r" = "rc=0 mgmt=mgmt b0=team0 b1=team1 ext=ext cpub=cpub" ] && ok "rilevamento: nomi liberi letti dai nodi (mgmt, team0/team1, ext, cpub)" || ko "rilevamento nomi liberi: '$r'"
[ -s "$TD/ifaces.custom" ] && ok "rilevamento: nomi diversi dai default -> ifaces.conf scritto" || ko "rilevamento: ifaces.conf non scritto"
r="$(detect_run default)"
{ [ "$r" = "rc=0 mgmt=vlan10 b0=bond0 b1=bond1 ext=vlan30 cpub=vlan40" ] && [ ! -e "$TD/ifaces.default" ]; } \
  && ok "rilevamento: nomi standard (vlan10/bond0) -> nessun ifaces.conf" || ko "rilevamento nomi standard: '$r'"
r="$(detect_run mixed)"
case "$r" in rc=1*) ok "rilevamento: nomi diversi tra i nodi -> errore (Kolla vuole lo stesso nome)";; *) ko "rilevamento nomi disomogenei non rifiutato: '$r'";; esac
[ "$(IFACES_CONF="$TD/ifaces.custom" LAB_MODE=0 bash -c 'source "$1/lib_topology.sh"; echo "$IF_MGMT $IF_BOND0 $IF_CEPHPUB $IF_EXT"' _ "$DEPLOY_DIR" 2>/dev/null)" = "mgmt team0 cpub ext" ] \
  && ok "lib: ifaces.conf letto (IF_*)" || ko "lib: ifaces.conf non letto"
[ "$(IFACES_CONF="$TD/ifaces.custom" IF_MGMT=zzz LAB_MODE=0 bash -c 'source "$1/lib_topology.sh"; echo "$IF_MGMT"' _ "$DEPLOY_DIR" 2>/dev/null)" = "zzz" ] \
  && ok "lib: la variabile d'ambiente ha la precedenza su ifaces.conf" || ko "lib: l'ambiente non ha la precedenza"
[ "$(IFACES_CONF="$TD/non-esiste" LAB_MODE=0 bash -c 'source "$1/lib_topology.sh"; echo "$IF_MGMT $IF_BOND1 $IF_EXT"' _ "$DEPLOY_DIR" 2>/dev/null)" = "vlan10 bond1 vlan30" ] \
  && ok "lib: senza ifaces.conf i default sono bond0/bond1/vlan<ID>" || ko "lib: default errati"
( unset IF_MGMT IF_OVERLAY IF_EXT IF_CEPHPUB IF_CEPHCLU IF_BOND0 IF_BOND1   # il lib e' gia' stato caricato sopra
  export IFACES_CONF="$TD/ifaces.custom" LAB_MODE=0
  source "$DEPLOY_DIR/lib_topology.sh" >/dev/null 2>&1
  declare -A NODE_OCTET=(); for k in "${ALL_NODES[@]}"; do NODE_OCTET[$k]="$(node_octet "$k")"; done
  BOND0_IFACES="e0a e0b"; BOND1_IFACES="e1a e1b"; declare -A BOND0_OVERRIDE=() BOND1_OVERRIDE=()
  bond0_of() { echo "${BOND0_OVERRIDE[$1]:-$BOND0_IFACES}"; }; bond1_of() { echo "${BOND1_OVERRIDE[$1]:-$BOND1_IFACES}"; }
  eval "$(sed -n '/^generate_netplan()/,/^}/p' "$DEPLOY_DIR/00_bootstrap_baremetal_v2.sh")"
  generate_netplan node01 > "$TD/netplan.custom.yaml" ) 2>/dev/null
{ grep -q '^    team0:' "$TD/netplan.custom.yaml" && grep -q '^    mgmt:' "$TD/netplan.custom.yaml" && grep -q 'link: team1' "$TD/netplan.custom.yaml" && ! grep -q 'vlan10' "$TD/netplan.custom.yaml"; } \
  && ok "netplan: bond e VLAN con i nomi rilevati (team0, mgmt, link: team1)" || ko "netplan: nomi non applicati"
if [ "$HAVE_YAML" = 1 ]; then yaml_ok "$TD/netplan.custom.yaml" && ok "netplan con nomi liberi: YAML valido" || ko "netplan con nomi liberi: YAML non valido"; fi
## DAVE

## DAVE
# ---- piano IP libero (topology.conf) e procedura guidata configura_topologia.sh -------
hdr "PIANO IP DAI NODI (topology.conf, configura_topologia.sh)"
WZ="$TD/wz"; mkdir -p "$WZ/facts" "$WZ/out"
mkfacts() { # nodo mgmt overlay cpub cclu [vid-mgmt]
cat > "$WZ/facts/$1.facts" <<EOF
HOST|$1
IFACE|ovl|172.20.8.$3/24|9000|130|team0
IFACE|mgmt|172.20.5.$2/23|1500|${6:-120}|team0
IFACE|cclu|172.20.10.$5/24|9000|150|team1
IFACE|cpub|172.20.9.$4/24|9000|140|team1
VLAN|mgmt|${6:-120}|team0
VLAN|ovl|130|team0
VLAN|ext|160|team0
VLAN|cpub|140|team1
VLAN|cclu|150|team1
DEFROUTE|mgmt|172.20.4.1
DNS|10.1.1.1 10.1.1.2
EOF
}
mkfacts node01 101 31 7 7; mkfacts node02 102 32 17 17; mkfacts node03 103 33 27 27
printf '\n\n\n\n\n\n\n172.20.5.200\n\ns\n' | TOPOLOGY_OUT_DIR="$WZ/out" bash "$DEPLOY_DIR/configura_topologia.sh" --facts-dir "$WZ/facts" >"$WZ/log" 2>&1; rc=$?
{ [ $rc = 0 ] && [ -s "$WZ/out/topology.conf" ] && [ -s "$WZ/out/ifaces.conf" ]; } && ok "configura_topologia: piano non standard (172.20.x, /23, ottetti diversi) rilevato e scritto" || ko "configura_topologia fallita (rc=$rc): $(tail -3 "$WZ/log")"
r="$( unset IF_MGMT IF_OVERLAY IF_EXT IF_CEPHPUB IF_CEPHCLU IF_BOND0 IF_BOND1 CEPH_PUBLIC_CIDR CEPH_CLUSTER_CIDR
      TOPOLOGY_CONF="$WZ/out/topology.conf" IFACES_CONF="$WZ/out/ifaces.conf" LAB_MODE=0 bash -c 'source "$1/lib_topology.sh"; echo "$(mgmt_ip node02) $(overlay_ip node03) $(cephpub_ip node03) $(cephclu_ip node01) $BOOTSTRAP_MON_IP $CEPH_PUBLIC_CIDR $VIP $MGMT_GW $VLAN_MGMT $IF_BOND1 $DEPLOY_NODE_IP"' _ "$DEPLOY_DIR" 2>/dev/null )"
[ "$r" = "172.20.5.102 172.20.8.33 172.20.9.27 172.20.10.7 172.20.9.7 172.20.9.0/24 172.20.5.200 172.20.4.1 120 team1 172.20.5.101" ] \
  && ok "lib: topology.conf letto (IP per nodo, CIDR Ceph, VIP, gateway, VLAN ID, bond)" || ko "lib: topology.conf non applicato: '$r'"
r="$( unset IF_MGMT IF_OVERLAY IF_EXT IF_CEPHPUB IF_CEPHCLU IF_BOND0 IF_BOND1; TOPOLOGY_CONF="$WZ/out/non-esiste" LAB_MODE=0 bash -c 'source "$1/lib_topology.sh"; echo "$(mgmt_ip node02) $(overlay_ip node02) $VIP"' _ "$DEPLOY_DIR" 2>/dev/null )"
[ "$r" = "10.0.10.12 10.0.20.12 10.0.10.100" ] && ok "lib: senza topology.conf restano i default (10.0.x, stesso ottetto)" || ko "lib: default alterati: '$r'"
( unset IF_MGMT IF_OVERLAY IF_EXT IF_CEPHPUB IF_CEPHCLU IF_BOND0 IF_BOND1 CEPH_PUBLIC_CIDR CEPH_CLUSTER_CIDR
  export TOPOLOGY_CONF="$WZ/out/topology.conf" IFACES_CONF="$WZ/out/ifaces.conf" LAB_MODE=0
  source "$DEPLOY_DIR/lib_topology.sh" >/dev/null 2>&1
  declare -A NODE_OCTET=(); for k in "${ALL_NODES[@]}"; do NODE_OCTET[$k]="$(node_octet "$k")"; done
  BOND0_IFACES="e0a e0b"; BOND1_IFACES="e1a e1b"; declare -A BOND0_OVERRIDE=() BOND1_OVERRIDE=()
  bond0_of() { echo "${BOND0_OVERRIDE[$1]:-$BOND0_IFACES}"; }; bond1_of() { echo "${BOND1_OVERRIDE[$1]:-$BOND1_IFACES}"; }
  eval "$(sed -n '/^generate_netplan()/,/^}/p' "$DEPLOY_DIR/00_bootstrap_baremetal_v2.sh")"
  generate_netplan node01 > "$WZ/netplan.yaml" ) 2>/dev/null
{ grep -q 'addresses: \[172.20.5.101/23\]' "$WZ/netplan.yaml" && grep -q 'addresses: \[172.20.9.7/24\]' "$WZ/netplan.yaml" \
  && grep -q 'via: 172.20.4.1' "$WZ/netplan.yaml" && grep -q 'id: 120' "$WZ/netplan.yaml"; } \
  && ok "netplan: IP, prefisso /23, gateway e VLAN ID dal piano rilevato" || ko "netplan: piano rilevato non applicato"
[ "$HAVE_YAML" = 1 ] && { yaml_ok "$WZ/netplan.yaml" && ok "netplan con piano rilevato: YAML valido" || ko "netplan con piano rilevato: YAML non valido"; }
mkfacts node03 103 33 27 27 125     # VLAN ID di management diverso sul terzo nodo
printf '\n\n\n\n\n\n\n172.20.5.200\n\ns\n' | TOPOLOGY_OUT_DIR="$WZ/out2" bash "$DEPLOY_DIR/configura_topologia.sh" --facts-dir "$WZ/facts" >"$WZ/log2" 2>&1; rc=$?
{ [ $rc -ne 0 ] && [ ! -e "$WZ/out2/topology.conf" ]; } && ok "configura_topologia: VLAN ID diverso tra i nodi -> errore, nessun file scritto" || ko "configura_topologia: incoerenza non rilevata (rc=$rc)"
mkdir -p "$WZ/out3"; mkfacts node03 103 33 27 27
printf '\n\n\n\n\n\n\n172.20.5.101\n172.20.5.200\n\nn\n' | TOPOLOGY_OUT_DIR="$WZ/out3" bash "$DEPLOY_DIR/configura_topologia.sh" --facts-dir "$WZ/facts" >"$WZ/log3" 2>&1
{ grep -q "coincide con l'IP di un nodo" "$WZ/log3" && [ ! -e "$WZ/out3/topology.conf" ]; } && ok "configura_topologia: VIP uguale all'IP di un nodo rifiutato; risposta N = nessun file" || ko "configura_topologia: VIP/annullamento non gestiti"
# ---- rete External: facoltativa; se manca non si scrive nulla e il 03 non la crea ----
{ ! grep -q '^EXT_' "$WZ/out/topology.conf" && grep -q 'External non definita' "$WZ/out/topology.conf" && grep -q 'NON DEFINITA' "$WZ/log"; } \
  && ok "configura_topologia: External non fornita -> nessun valore scritto, avviso" || ko "configura_topologia: External non fornita gestita male"
mkdir -p "$WZ/out4"
printf '\n\n\n\n\n\n\n172.20.5.200\n203.0.113.0/27\n203.0.113.1\n203.0.113.10\n203.0.113.30\ns\n' | TOPOLOGY_OUT_DIR="$WZ/out4" bash "$DEPLOY_DIR/configura_topologia.sh" --facts-dir "$WZ/facts" >"$WZ/log4" 2>&1; rc=$?
r="$( unset EXT_SUBNET_CIDR EXT_GATEWAY EXT_FIP_START EXT_FIP_END IF_MGMT IF_OVERLAY IF_EXT IF_CEPHPUB IF_CEPHCLU IF_BOND0 IF_BOND1
      TOPOLOGY_CONF="$WZ/out4/topology.conf" IFACES_CONF="$WZ/out4/ifaces.conf" LAB_MODE=0 bash -c 'source "$1/lib_topology.sh"; echo "$EXT_SUBNET_CIDR $EXT_GATEWAY $EXT_FIP_START $EXT_FIP_END"' _ "$DEPLOY_DIR" 2>/dev/null )"
{ [ $rc = 0 ] && [ "$r" = "203.0.113.0/27 203.0.113.1 203.0.113.10 203.0.113.30" ]; } && ok "configura_topologia: External fornita -> scritta in topology.conf e letta dalla lib" || ko "configura_topologia: External non scritta/letta (rc=$rc, '$r')"
r="$( EXT_SUBNET_CIDR=198.51.100.0/24 TOPOLOGY_CONF="$WZ/out4/topology.conf" IFACES_CONF="$WZ/out4/ifaces.conf" LAB_MODE=0 bash -c 'source "$1/lib_topology.sh"; echo "$EXT_SUBNET_CIDR"' _ "$DEPLOY_DIR" 2>/dev/null )"
[ "$r" = "198.51.100.0/24" ] && ok "External: una variabile d'ambiente ha la precedenza su topology.conf" || ko "External: precedenza ambiente non rispettata ('$r')"
mkdir -p "$WZ/out5"
printf '\n\n\n\n\n\n\n172.20.5.200\n203.0.113.0/27\n203.0.113.20\n203.0.113.10\n203.0.113.30\n\ns\n' | TOPOLOGY_OUT_DIR="$WZ/out5" bash "$DEPLOY_DIR/configura_topologia.sh" --facts-dir "$WZ/facts" >"$WZ/log5" 2>&1
{ grep -q 'il gateway cade dentro il pool' "$WZ/log5" && ! grep -q '^EXT_' "$WZ/out5/topology.conf"; } && ok "configura_topologia: gateway dentro il pool rifiutato (poi External non definita)" || ko "configura_topologia: controllo gateway/pool assente"
# 03: senza External definita non crea la rete e non apre nessuna sessione ssh
ext03="$( YELLOW=''; NC=''; log_step(){ :; }; ssh_dep(){ echo SSH_CALLED; }
          eval "$(sed -n '/^ext_defined()/p' "$DEPLOY_DIR/03_configure_openstack_3NODE.sh")"
          eval "$(sed -n '/^create_external_network()/,/^}/p' "$DEPLOY_DIR/03_configure_openstack_3NODE.sh")"
          log_ok(){ echo LOG_OK; }; EXT_NET_NAME=provider-ext; EXT_DNS=8.8.8.8
          EXT_SUBNET_CIDR=""; EXT_GATEWAY=""; EXT_FIP_START=""; EXT_FIP_END=""; create_external_network 2>&1
          EXT_SUBNET_CIDR=10.9.0.0/27; EXT_GATEWAY=10.9.0.1; EXT_FIP_START=10.9.0.10; EXT_FIP_END=10.9.0.20; echo ---; create_external_network 2>&1 )"
{ grep -q 'NON definita' <<<"${ext03%%---*}" && ! grep -q 'SSH_CALLED\|LOG_OK' <<<"${ext03%%---*}" && grep -q 'SSH_CALLED' <<<"${ext03##*---}"; } \
  && ok "03: External non definita -> rete NON creata e avviso; definita -> viene creata" || ko "03: gestione External non definita errata: $(tr '\n' ' ' <<<"$ext03" | cut -c1-200)"
hard_ext="$(grep -nE '^EXT_(SUBNET_CIDR|GATEWAY|FIP_START|FIP_END)="?[0-9]{1,3}\.' "$DEPLOY_DIR/03_configure_openstack_3NODE.sh" || true)"
[ -z "$hard_ext" ] && ok "03: parametri della rete esterna non cablati" || ko "03: parametri della rete esterna cablati: $hard_ext"
# ---- configura_rete_locale.sh (rete configurata a mano da console), in --dry-run ----
RL="$TD/rl"; rm -rf "$RL"; mkdir -p "$RL"; cp "$DEPLOY_DIR"/lib_topology.sh "$DEPLOY_DIR"/00_bootstrap_baremetal_v2.sh "$DEPLOY_DIR"/configura_rete_locale.sh "$RL/"
rl_in() { printf 'pa0 pa1\npb0 pb1\n412\n409\n408\n410\n411\n10.77.5.0/26\n172.30.19.0/24\n172.30.17.0/24\n172.30.18.0/24\n10.77.5.1\n\n10.77.5.11\n10.77.5.12\n10.77.5.13\n\n\n\n\n\n\n\n\n\n10.77.5.60\ns\n%s\n' "$1"; }
rl_in 1 | bash "$RL/configura_rete_locale.sh" --dry-run >"$RL/log" 2>&1; rc=$?
{ [ $rc = 0 ] && grep -q 'addresses: \[10.77.5.11/26\]' "$RL/dry-run/60-openstack.yaml" && grep -q 'id: 412' "$RL/dry-run/60-openstack.yaml" \
  && grep -q 'interfaces: \[pa0, pa1\]' "$RL/dry-run/60-openstack.yaml" && grep -q 'interfaces: \[pb0, pb1\]' "$RL/dry-run/60-openstack.yaml"; } \
  && ok "configura_rete_locale (dry-run): netplan con VLAN ID, /26, IP e porte inseriti" || ko "configura_rete_locale: netplan non conforme (rc=$rc): $(tail -3 "$RL/log" | tr '\n' ' ')"
[ "$HAVE_YAML" = 1 ] && { yaml_ok "$RL/dry-run/60-openstack.yaml" && ok "configura_rete_locale: netplan YAML valido" || ko "configura_rete_locale: netplan YAML non valido"; }
grep -q 'vlan412' "$RL/dry-run/ifaces.conf" && grep -q 'VLAN_EXT=408' "$RL/dry-run/topology.conf" && ok "configura_rete_locale: scrive topology.conf e ifaces.conf coerenti" || ko "configura_rete_locale: topology.conf/ifaces.conf errati"
## DAVE
grep -q 'mode: 802.3ad' "$RL/dry-run/60-openstack.yaml" && ok "configura_rete_locale: senza LAB_MODE il bond e' 802.3ad (ferro)" || ko "configura_rete_locale: bond non 802.3ad sul ferro"
rl_in 1 | LAB_MODE=1 LAB_KVM=0 bash "$RL/configura_rete_locale.sh" --dry-run >"$RL/log4" 2>&1
{ grep -q 'mode: active-backup' "$RL/dry-run/60-openstack.yaml" && ! grep -q '802.3ad' "$RL/dry-run/60-openstack.yaml"; } \
  && ok "configura_rete_locale: con LAB_MODE=1 i bond sono active-backup (lab)" || ko "configura_rete_locale: LAB_MODE=1 ignorato, bond ancora 802.3ad"
mkdir -p "$TD/ethstub"; printf '#!/bin/sh\necho "Permanent address: 52:54:00:11:22:33"\n' > "$TD/ethstub/ethtool"; chmod +x "$TD/ethstub/ethtool"
rl_in 1 | PATH="$TD/ethstub:$PATH" LAB_MODE=1 LAB_KVM=0 bash "$RL/configura_rete_locale.sh" --dry-run >"$RL/log5" 2>&1
grep -q 'macaddress: 52:54:00:11:22:33' "$RL/dry-run/60-openstack.yaml" && ok "configura_rete_locale: in lab (LAB_MODE=1) i bond usano il MAC della prima porta" || ko "configura_rete_locale: MAC del bond non impostato in lab"
rl_in 1 | PATH="$TD/ethstub:$PATH" bash "$RL/configura_rete_locale.sh" --dry-run >"$RL/log6" 2>&1
! grep -q 'macaddress:' "$RL/dry-run/60-openstack.yaml" && ok "configura_rete_locale: sul ferro nessun MAC forzato sul bond" || ko "configura_rete_locale: MAC forzato sul bond anche sul ferro"
## DAVE
cp "$RL/dry-run/topology.conf" "$RL/topology.conf"; rm -rf "$RL/dry-run"
printf 'pa0 pa1\npb0 pb1\n2\n' | bash "$RL/configura_rete_locale.sh" --dry-run --usa-piano >"$RL/log2" 2>&1
grep -q 'addresses: \[10.77.5.12/26\]' "$RL/dry-run/60-openstack.yaml" && grep -q 'addresses: \[172.30.17.12/24\]' "$RL/dry-run/60-openstack.yaml" \
  && ok "configura_rete_locale --usa-piano: nodo 2 prende i propri IP dal piano" || ko "configura_rete_locale --usa-piano: IP del nodo 2 errati"
rl_in 1 | sed 's|^10.77.5.1$|10.99.0.1|' | bash "$RL/configura_rete_locale.sh" --dry-run >"$RL/log3" 2>&1
grep -q 'deve essere un IPv4 dentro 10.77.5.0/26' "$RL/log3" && ok "configura_rete_locale: gateway fuori dalla subnet di management rifiutato" || ko "configura_rete_locale: gateway esterno alla subnet accettato"
f="$( PATH="$TD/ipdet:$PATH" STUB_OCT=11 STUB_SCHEME=custom bash "$DEPLOY_DIR/configura_topologia.sh" --facts 2>/dev/null )"
{ grep -q '^IFACE|mgmt|10.0.10.11/24|1500|10|team0$' <<<"$f" && grep -q '^VLAN|ext|30|team0$' <<<"$f" && grep -q '^DEFROUTE|mgmt|10.0.10.1$' <<<"$f"; } \
  && ok "configura_topologia --facts: legge interfacce, VLAN e rotta di default" || ko "configura_topologia --facts: output inatteso: $(head -4 <<<"$f" | tr '\n' ' ')"
## DAVE

# ---- 01b: cifratura OSD (dm-crypt/LUKS) -------------------------------------
hdr "CEPH OSD CIFRATI (01b)"
bash -n "$DEPLOY_DIR/01b_setup_ceph_3NODE.sh" && ok "01b_setup_ceph_3NODE.sh: sintassi" || ko "01b_setup_ceph_3NODE.sh: errore di sintassi"
grep -q '^OSD_ENCRYPT="${OSD_ENCRYPT:-yes}"' "$DEPLOY_DIR/01b_setup_ceph_3NODE.sh" \
  && ok "01b: OSD_ENCRYPT e' yes di default" || ko "01b: OSD_ENCRYPT non e' yes di default"
for v in boh no yes; do
  want=yes; [ "$v" = no ] && want=no
  got="$( OSD_ENCRYPT=$v; eval "$(sed -n '/^OSD_ENCRYPT=/,/^esac/p' "$DEPLOY_DIR/01b_setup_ceph_3NODE.sh")" >/dev/null 2>&1; echo "$OSD_ENCRYPT" )"
  [ "$got" = "$want" ] && ok "01b: OSD_ENCRYPT=$v -> $got" || ko "01b: OSD_ENCRYPT=$v -> $got (atteso $want)"
done
eval "$(sed -n '/^render_osd_spec()/,/^}/p' "$DEPLOY_DIR/01b_setup_ceph_3NODE.sh")"
render_osd_spec node01 $'/dev/sdb\n/dev/sdc\n/dev/sdd' > "$TD/osdspec.yaml"
if [ "$HAVE_YAML" = 1 ]; then
  python3 - "$TD/osdspec.yaml" <<'PY' && ok "spec OSD: YAML valido, encrypted=true, 3 device, host node01" || ko "spec OSD: contenuto errato"
import yaml,sys
d=yaml.safe_load(open(sys.argv[1]))
assert d['service_type']=='osd' and d['service_id']=='osd_enc_node01'
assert d['placement']['hosts']==['node01']
assert d['spec']['encrypted'] is True
assert d['spec']['data_devices']['paths']==['/dev/sdb','/dev/sdc','/dev/sdd']
PY
else
  grep -q 'encrypted: true' "$TD/osdspec.yaml" && ok "spec OSD generato (PyYAML assente: salto parse)" || ko "spec OSD senza encrypted: true"
fi
# regressione: ssh dentro il ciclo consumava lo stdin -> solo il 1o disco di ogni nodo. Ora fd 3.
[ "$(grep -c 'read -r dev <&3' "$DEPLOY_DIR/01b_setup_ceph_3NODE.sh")" = 2 ] \
  && ok "01b: i cicli sui dischi leggono da fd 3 (ssh non consuma lo stdin)" || ko "01b: cicli sui dischi senza fd 3"
eval "$(sed -n '/^verify_osd_encryption()/,/^}/p' "$DEPLOY_DIR/01b_setup_ceph_3NODE.sh")"
log_step() { :; }; log_error() { :; }; log_warn() { :; }; log_info() { echo "$*"; }
# node_exec finto che LEGGE lo stdin come ssh. La funzione gira con stdin=/dev/null: senza, su un
# terminale interattivo 'cat' aspetta la tastiera e il gate sembra bloccato.
vsetup() { OSD_ENCRYPT=yes; OSD_NODES=(node01); declare -gA MGMT_IPS=([node01]=1.1.1.1); declare -gA OSD_SELECTED=([node01]=$'/dev/sdb\n/dev/sdc'); }
n_ok="$( vsetup; node_exec() { cat >/dev/null; return 0; }; verify_osd_encryption </dev/null 2>&1 | grep -c 'cifrato (crypt)' )"
[ "$n_ok" = 2 ] && ok "verify: tutti e 2 i dischi controllati (nessun disco saltato)" || ko "verify: controllati ${n_ok}/2 dischi"
( vsetup; node_exec() { case "$*" in *sdc*) return 1;; *) return 0;; esac; }; verify_osd_encryption </dev/null >/dev/null 2>&1 )
[ $? -ne 0 ] && ok "verify: un disco non cifrato ferma lo script" || ko "verify: disco non cifrato NON rilevato"
( vsetup; OSD_ENCRYPT=no; node_exec() { return 1; }; verify_osd_encryption </dev/null >/dev/null 2>&1 )
[ $? -eq 0 ] && ok "verify: con OSD_ENCRYPT=no non controlla nulla" || ko "verify: con OSD_ENCRYPT=no ha fallito"

# ---- sintassi degli script di questo pacchetto -----------------------------
hdr "PACCHETTO TEST"
bash -n "$DIR/03b_functional_tests_3NODE.sh" && ok "03b_functional_tests_3NODE.sh: sintassi" || ko "03b_functional_tests_3NODE.sh: errore di sintassi"
bash -n "$DIR/lab_create_vms.sh" && ok "lab_create_vms.sh: sintassi" || ko "lab_create_vms.sh: errore di sintassi"

## DAVE
# ---- novita' per il campo: NTP, password da secrets.conf, banner, router id ----
hdr "NOVITA' PER IL CAMPO"
# NTP: default Ubuntu, sostituibile da topology.conf (NTP_SERVERS_CSV)
if grep -q '^NTP_SERVERS=("ntp.ubuntu.com"' "$DEPLOY_DIR/00_bootstrap_baremetal_v2.sh" && ! grep -q '\.it\.pool\.ntp' "$DEPLOY_DIR/00_bootstrap_baremetal_v2.sh"; then ok "00: NTP di default = server Ubuntu"; else ko "00: NTP di default non Ubuntu"; fi
n="$( NTP_SERVERS_CSV="ntp1.esempio.lan, ntp2.esempio.lan"; eval "$(sed -n '/^NTP_SERVERS=(/p;/^\[ -n "\${NTP_SERVERS_CSV/p' "$DEPLOY_DIR/00_bootstrap_baremetal_v2.sh")"; echo "${#NTP_SERVERS[@]} ${NTP_SERVERS[0]} ${NTP_SERVERS[1]}" )"
[ "$n" = "2 ntp1.esempio.lan ntp2.esempio.lan" ] && ok "00: NTP_SERVERS_CSV (topology.conf) sostituisce i server" || ko "00: NTP_SERVERS_CSV non applicato ($n)"
# password: default da lab, override da secrets.conf, valori pericolosi rifiutati
sec_run() {  # sec_run <script> <marker> <var> <file|-> -> stampa "rc valore"
  local scr="$1" mk="$2" var="$3" f="$4" blk out rc
  blk="$(sed -n "/^# Password .*${mk}/,/^## DAVE/p" "$DEPLOY_DIR/$scr")"
  if [ "$f" = "-" ]; then out="$(SECRETS_CONF=/nonexistent bash -c "$blk"$'\n'"echo \"\$$var\"" 2>/dev/null)"; rc=$?
  else out="$(SECRETS_CONF="$f" bash -c "$blk"$'\n'"echo \"\$$var\"" 2>/dev/null)"; rc=$?; fi
  echo "$rc $out"
}
printf 'DASHBOARD_PASS="Nuova+Pass_2026"\n' > "$TD/sec_ok.conf"; printf 'DASHBOARD_PASS="ha spazio1"\n' > "$TD/sec_bad.conf"; printf 'DASHBOARD_PASS="corta1"\n' > "$TD/sec_short.conf"
[ "$(sec_run 01b_setup_ceph_3NODE.sh "dashboard Ceph" DASHBOARD_PASS -)" = "0 Ceph@Lab2026!" ] && ok "01b: senza secrets.conf resta la password da laboratorio" || ko "01b: default della dashboard cambiato"
[ "$(sec_run 01b_setup_ceph_3NODE.sh "dashboard Ceph" DASHBOARD_PASS "$TD/sec_ok.conf")" = "0 Nuova+Pass_2026" ] && ok "01b: secrets.conf imposta la password della dashboard" || ko "01b: secrets.conf ignorato"
[ "$(sec_run 01b_setup_ceph_3NODE.sh "dashboard Ceph" DASHBOARD_PASS "$TD/sec_bad.conf" | cut -c1)" = "1" ] && ok "01b: password con spazi rifiutata" || ko "01b: password con spazi accettata"
[ "$(sec_run 01b_setup_ceph_3NODE.sh "dashboard Ceph" DASHBOARD_PASS "$TD/sec_short.conf" | cut -c1)" = "1" ] && ok "01b: password troppo corta rifiutata" || ko "01b: password corta accettata"
printf 'DEMO_PASS="Demo+Pass_2026"\n' > "$TD/sec_demo.conf"; printf 'DEMO_PASS="a$b12345"\n' > "$TD/sec_demo_bad.conf"
[ "$(sec_run 03_configure_openstack_3NODE.sh "utente 'demo'" DEMO_PASS -)" = "0 demo" ] && ok "03: senza secrets.conf resta demo/demo (lab)" || ko "03: default demo cambiato"
[ "$(sec_run 03_configure_openstack_3NODE.sh "utente 'demo'" DEMO_PASS "$TD/sec_demo.conf")" = "0 Demo+Pass_2026" ] && ok "03: secrets.conf imposta la password demo" || ko "03: secrets.conf ignorato"
[ "$(sec_run 03_configure_openstack_3NODE.sh "utente 'demo'" DEMO_PASS "$TD/sec_demo_bad.conf" | cut -c1)" = "1" ] && ok "03: password con \$ rifiutata" || ko "03: password con \$ accettata"
[ -f "$DEPLOY_DIR/secrets.conf.example" ] && ok "pacchetto: secrets.conf.example presente" || ko "pacchetto: manca secrets.conf.example"
# banner finale: nessun indirizzo da lab cablato
! grep -q '10\.0\.10\.100' "$DEPLOY_DIR/run_all.sh" "$DEPLOY_DIR/install.sh" && ok "run_all/install: nessun VIP da lab cablato nel banner" || ko "run_all/install: VIP da lab ancora nel banner"
grep -q 'creata dal 03b' "$DEPLOY_DIR/04_masakari.sh" && ok "04: indica che cirros e os-test-net vengono dal 03b" || ko "04: dice ancora che li crea il 03"

# ---- proxy e LACP rate ----
r="$( TOPOLOGY_CONF=/nonexistent LAB_MODE=0 bash -c 'source "$1/lib_topology.sh" >/dev/null 2>&1; echo "$BOND_PARAMS"' _ "$DEPLOY_DIR" )"
case "$r" in *"lacp-rate: slow"*) ok "lib: lacp-rate di default slow";; *) ko "lib: lacp-rate di default non slow ($r)";; esac
r="$( LACP_RATE=fast TOPOLOGY_CONF=/nonexistent LAB_MODE=0 bash -c 'source "$1/lib_topology.sh" >/dev/null 2>&1; echo "$BOND_PARAMS"' _ "$DEPLOY_DIR" )"
case "$r" in *"lacp-rate: fast"*) ok "lib: LACP_RATE=fast accettato";; *) ko "lib: LACP_RATE=fast ignorato ($r)";; esac
r="$( LACP_RATE=boh TOPOLOGY_CONF=/nonexistent LAB_MODE=0 bash -c 'source "$1/lib_topology.sh" >/dev/null 2>&1; echo "$BOND_PARAMS"' _ "$DEPLOY_DIR" 2>/dev/null )"
case "$r" in *"lacp-rate: slow"*) ok "lib: LACP_RATE non valido -> slow";; *) ko "lib: LACP_RATE non valido non gestito ($r)";; esac
np="$( TOPOLOGY_CONF=/nonexistent LAB_MODE=0 bash -c 'source "$1/lib_topology.sh" >/dev/null 2>&1; topo_no_proxy' _ "$DEPLOY_DIR" )"
vip="$( TOPOLOGY_CONF=/nonexistent LAB_MODE=0 bash -c 'source "$1/lib_topology.sh" >/dev/null 2>&1; echo $VIP' _ "$DEPLOY_DIR" )"
case ",$np," in *",$vip,"*) ok "proxy: NO_PROXY contiene il VIP";; *) ko "proxy: NO_PROXY senza VIP";; esac
case "$np" in *node01*node02*node03*) ok "proxy: NO_PROXY contiene i nomi dei nodi";; *) ko "proxy: NO_PROXY senza nodi";; esac
case "$np" in *localhost*127.0.0.1*) ok "proxy: NO_PROXY contiene localhost";; *) ko "proxy: NO_PROXY senza localhost";; esac
case "$np" in */2[0-9]*) ok "proxy: NO_PROXY contiene le subnet del cluster";; *) ko "proxy: NO_PROXY senza subnet";; esac
r="$( NO_PROXY_EXTRA=reg.esempio.lan TOPOLOGY_CONF=/nonexistent LAB_MODE=0 bash -c 'source "$1/lib_topology.sh" >/dev/null 2>&1; topo_no_proxy' _ "$DEPLOY_DIR" )"
case "$r" in *reg.esempio.lan) ok "proxy: NO_PROXY_EXTRA aggiunto";; *) ko "proxy: NO_PROXY_EXTRA ignorato";; esac
r="$( TOPOLOGY_CONF=/nonexistent LAB_MODE=0 https_proxy=http://px.esempio.lan:3128 bash -c 'source "$1/lib_topology.sh" >/dev/null 2>&1; topo_proxy_url' _ "$DEPLOY_DIR" )"
[ "$r" = "http://px.esempio.lan:3128" ] && ok "proxy: letto da https_proxy" || ko "proxy: https_proxy non letto ($r)"
r="$( PROXY_URL=http://a.lan:8080 https_proxy=http://b.lan:1 TOPOLOGY_CONF=/nonexistent LAB_MODE=0 bash -c 'source "$1/lib_topology.sh" >/dev/null 2>&1; topo_proxy_url' _ "$DEPLOY_DIR" )"
[ "$r" = "http://a.lan:8080" ] && ok "proxy: PROXY_URL ha la precedenza sull'ambiente" || ko "proxy: precedenza PROXY_URL errata ($r)"
# configura_proxy.sh
bash -n "$DEPLOY_DIR/configura_proxy.sh" && ok "configura_proxy.sh: sintassi" || ko "configura_proxy.sh: errore di sintassi"
PXD="$TD/px"; rm -rf "$PXD"; mkdir -p "$PXD"; cp "$DEPLOY_DIR/configura_proxy.sh" "$DEPLOY_DIR/lib_topology.sh" "$PXD/"
( cd "$PXD" && TOPOLOGY_CONF=/nonexistent LAB_MODE=0 bash configura_proxy.sh --proxy http://px.esempio.lan:3128 --dry-run >/dev/null 2>&1 ); rc=$?
[ "$rc" = 0 ] && [ -f "$PXD/dry-run-proxy/node01/environment.proxy" ] && ok "configura_proxy: --dry-run scrive i file senza toccare nulla" || ko "configura_proxy: --dry-run fallito (rc=$rc)"
grep -q '^HTTPS_PROXY="http://px.esempio.lan:3128"' "$PXD/dry-run-proxy/node01/environment.proxy" && grep -q '^no_proxy=.*node02' "$PXD/dry-run-proxy/node01/environment.proxy" && ok "configura_proxy: /etc/environment con proxy e no_proxy" || ko "configura_proxy: environment errato"
grep -q 'Environment="NO_PROXY=' "$PXD/dry-run-proxy/node01/http-proxy.conf" && grep -q 'Acquire::https::Proxy "http://px.esempio.lan:3128"' "$PXD/dry-run-proxy/node01/95proxy" && ok "configura_proxy: drop-in Docker e apt" || ko "configura_proxy: drop-in Docker/apt errati"
( cd "$PXD" && TOPOLOGY_CONF=/nonexistent LAB_MODE=0 bash configura_proxy.sh --proxy 'http://x y' >/dev/null 2>&1 ); [ "$?" != 0 ] && ok "configura_proxy: proxy con spazi rifiutato" || ko "configura_proxy: proxy non valido accettato"
( cd "$PXD" && env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY TOPOLOGY_CONF=/nonexistent LAB_MODE=0 bash configura_proxy.sh --dry-run >/dev/null 2>&1 ); [ "$?" != 0 ] && ok "configura_proxy: senza proxy non fa niente (errore chiaro)" || ko "configura_proxy: senza proxy prosegue"
# 00: controllo egress via proxy (curl simulato)
EGB="$TD/egress.sh"; awk "/ssh_key \"\\\$fip\" bash -s -- \"\\\$\{VIP\}\" <<'EOF'/{f=1;next} f&&/^EOF\$/{exit} f" "$DEPLOY_DIR/00_bootstrap_baremetal_v2.sh" > "$EGB"
[ -s "$EGB" ] && ok "00: blocco egress con proxy presente" || ko "00: blocco egress con proxy non trovato"
mkdir -p "$TD/stubbin"; printf '#!/bin/bash\nfor a in "$@"; do case "$a" in *quay.io*) printf 401; exit 0;; *pypi*) printf 000; exit 1;; esac; done; printf 200\n' > "$TD/stubbin/curl"; chmod +x "$TD/stubbin/curl"
o="$( PATH="$TD/stubbin:$PATH" https_proxy=http://p:1 no_proxy="a,10.9.9.9,b" bash "$EGB" 10.9.9.9 2>&1 )"
echo "$o" | grep -q '\[OK\] https://quay.io/v2/' && ok "00: 401 su quay.io via proxy = raggiungibile" || ko "00: quay.io via proxy non riconosciuto"
echo "$o" | grep -q '\[FAIL\] https://pypi.org' && ok "00: pypi non raggiungibile via proxy segnalato" || ko "00: errore pypi via proxy non segnalato"
o="$( PATH="$TD/stubbin:$PATH" https_proxy=http://p:1 no_proxy="localhost" bash "$EGB" 10.9.9.9 2>&1 )"
echo "$o" | grep -q 'no_proxy non contiene il VIP' && ok "00: no_proxy senza VIP segnalato" || ko "00: no_proxy senza VIP non segnalato"
## DAVE - 00: retry sul controllo egress
FL="$TD/flaky"; rm -rf "$FL"; mkdir -p "$FL"
printf '#!/bin/bash\nf="%s/n"\nfor a in "$@"; do case "$a" in *docker.com*) c=$(cat "$f" 2>/dev/null || echo 0); c=$((c+1)); echo $c > "$f"; [ "$c" -lt 3 ] && { printf 000; exit 1; };; esac; done; printf 200\n' "$FL" > "$FL/curl"; chmod +x "$FL/curl"
o="$( PATH="$FL:$PATH" https_proxy=http://p:1 no_proxy="a,10.9.9.9" bash "$EGB" 10.9.9.9 2>&1 )"
echo "$o" | grep -q '\[OK\] https://download.docker.com' && echo "$o" | grep -q 'tentativo' && ok "00 egress: un errore intermittente viene ritentato (con avviso)" || ko "00 egress: retry non funzionante"
echo "$o" | grep -q '\[FAIL\] https://pypi.org' && ko "00 egress: falso FAIL dopo retry" || ok "00 egress: nessun FAIL se il retry riesce"
o="$( PATH="$TD/stubbin:$PATH" https_proxy=http://p:1 no_proxy="a,10.9.9.9" bash "$EGB" 10.9.9.9 2>&1 )"
echo "$o" | grep -q 'dopo 3 tentativi' && ok "00 egress: un blocco vero fallisce dopo 3 tentativi" || ko "00 egress: blocco vero non segnalato"
## DAVE

## DAVE - 00 egress: con tutti gli endpoint OK il blocco deve uscire con 0 (regressione: il retry lo faceva uscire con 1)
AOK="$TD/allok"; rm -rf "$AOK"; mkdir -p "$AOK"; printf '#!/bin/bash\nprintf 200\n' > "$AOK/curl"; chmod +x "$AOK/curl"
( PATH="$AOK:$PATH" https_proxy=http://p:1 no_proxy="a,10.9.9.9" bash "$EGB" 10.9.9.9 >/dev/null 2>&1 ); [ "$?" = 0 ] && ok "00 egress: tutto OK = exit 0" || ko "00 egress: exit != 0 con tutti gli endpoint OK"
printf '#!/bin/bash\nf="%s/n"\nfor a in "$@"; do case "$a" in *docker.com*) c=$(cat "$f" 2>/dev/null || echo 0); c=$((c+1)); echo $c > "$f"; [ "$c" -lt 2 ] && { printf 000; exit 1; };; esac; done; printf 200\n' "$AOK" > "$AOK/curl"
( PATH="$AOK:$PATH" https_proxy=http://p:1 no_proxy="a,10.9.9.9" bash "$EGB" 10.9.9.9 >/dev/null 2>&1 ); [ "$?" = 0 ] && ok "00 egress: riuscito al 2o tentativo = exit 0" || ko "00 egress: exit != 0 dopo un retry riuscito"
## DAVE

## DAVE - 00: il jumbo KO conta nel gate
JB="$(awk '/il jumbo che non passa ora CONTA/{f=1} f{print} f&&/^      ## DAVE$/{exit}' "$DEPLOY_DIR/00_bootstrap_baremetal_v2.sh")"
echo "$JB" | grep -q 'exit \\\$bad' && echo "$JB" | grep -q 'FAILURES=\$((FAILURES+1))' && echo "$JB" | grep -q 'for a in 1 2 3' && ok "00: jumbo KO incrementa i problemi del gate (con 3 tentativi)" || ko "00: il jumbo KO non blocca il gate"
## DAVE

## DAVE - 01: ramo stable/<rel> rinominato in unmaintained/<rel>
KD="$TD/kreq"; rm -rf "$KD"; mkdir -p "$KD/bin" "$KD/share/kolla-ansible"
printf -- '---\ncollections:\n  - name: https://opendev.org/openstack/ansible-collection-kolla\n    type: git\n    version: stable/2025.1\n' > "$KD/share/kolla-ansible/requirements.yml"
printf '#!/bin/bash\nfor a in "$@"; do [ "$a" = "unmaintained/2025.1" ] && exit 0; done; exit 2\n' > "$KD/bin/git"; chmod +x "$KD/bin/git"
awk '/^## DAVE - dopo il passaggio di un rilascio/{f=1} f{print} f&&/^## DAVE$/{exit}' "$DEPLOY_DIR/01_prepare_nodes_3NODE.sh" | sed 's/\\\$/$/g' > "$KD/blk.sh"
PATH="$KD/bin:$PATH" VENV_PATH="$KD" bash "$KD/blk.sh" >/dev/null 2>&1
grep -q 'version: unmaintained/2025.1' "$KD/share/kolla-ansible/requirements.yml" && ok "01: stable/2025.1 inesistente -> unmaintained/2025.1 nel requirements.yml" || ko "01: requirements.yml non corretto"
printf '#!/bin/bash\nexit 0\n' > "$KD/bin/git"; printf -- '    version: stable/2025.1\n' > "$KD/share/kolla-ansible/requirements.yml"
PATH="$KD/bin:$PATH" VENV_PATH="$KD" bash "$KD/blk.sh" >/dev/null 2>&1
grep -q 'version: stable/2025.1' "$KD/share/kolla-ansible/requirements.yml" && ok "01: se stable/2025.1 esiste il requirements.yml resta invariato" || ko "01: requirements.yml modificato senza motivo"
## DAVE

# 01: drop-in Docker prima dell'avvio
grep -n 'DOCKER_PROXY_SNIPPET' "$DEPLOY_DIR/01_prepare_nodes_3NODE.sh" | tail -1 | grep -q . && awk '/^\$\{DOCKER_PROXY_SNIPPET\}/{a=NR} /^systemctl enable --now docker/{b=NR} END{exit !(a&&b&&a<b)}' "$DEPLOY_DIR/01_prepare_nodes_3NODE.sh" && ok "01: il drop-in proxy di Docker e' scritto prima dell'avvio" || ko "01: drop-in proxy Docker assente o dopo l'avvio"
## DAVE
## DAVE - verifica_rete_nodi.sh
bash -n "$DEPLOY_DIR/verifica_rete_nodi.sh" && ok "verifica_rete_nodi.sh: sintassi" || ko "verifica_rete_nodi.sh: errore di sintassi"
VRD="$TD/vr"; rm -rf "$VRD"; mkdir -p "$VRD/bin"; cp "$DEPLOY_DIR/verifica_rete_nodi.sh" "$DEPLOY_DIR/lib_topology.sh" "$VRD/"
printf '#!/bin/bash\nwhile [ $# -gt 0 ]; do case "$1" in -o|-i) shift 2;; root@*) shift; break;; *) shift;; esac; done\nexec "$@"\n' > "$VRD/bin/ssh"
printf '#!/bin/bash\nsz=0;cnt=1\nwhile [ $# -gt 0 ]; do case "$1" in -s) sz=$2;shift 2;; -c) cnt=$2;shift 2;; -M|-i|-W) shift 2;; *) ip=$1;shift;; esac; done\nrx=$cnt; [ "$sz" -gt 1472 ] && [ "$ip" = "$BADIP" ] && rx=0\necho "$cnt packets transmitted, $rx received, 0%% packet loss, time 1ms"\n' > "$VRD/bin/ping"
printf '#!/bin/bash\necho "     rx_crc_errors.nic: 0"\n' > "$VRD/bin/ethtool"
chmod +x "$VRD"/bin/*
VR_OUT="$( cd "$VRD" && PATH="$VRD/bin:$PATH" BADIP=10.0.20.12 TOPOLOGY_CONF=/nonexistent LAB_MODE=0 bash verifica_rete_nodi.sh --count 3 2>&1 )"; VR_RC=$?
[ "$VR_RC" = 1 ] && ok "verifica_rete_nodi: esce con 1 se una prova e' KO" || ko "verifica_rete_nodi: rc=$VR_RC (atteso 1)"
echo "$VR_OUT" | grep -q "PING KO  overlay -> node02 .*8972B:3/3" && ok "verifica_rete_nodi: rileva la perdita jumbo sull'overlay" || ko "verifica_rete_nodi: perdita jumbo non rilevata"
echo "$VR_OUT" | grep -q "PING ok  mgmt -> node02 .*1472B:0/3" && ok "verifica_rete_nodi: mgmt senza perdita risulta ok" || ko "verifica_rete_nodi: falso KO sulla mgmt"
( cd "$VRD" && TOPOLOGY_CONF=/nonexistent bash verifica_rete_nodi.sh --count 1 >/dev/null 2>&1 ); [ $? = 1 ] && ok "verifica_rete_nodi: --count non valido rifiutato" || ko "verifica_rete_nodi: --count 1 accettato"
## DAVE

## DAVE - 00: NTP_LOCAL_MASTER
NTPB="$(awk '/## DAVE - NTP_LOCAL_MASTER/{f=1} f{print} f&&/^    ## DAVE$/{exit}' "$DEPLOY_DIR/00_bootstrap_baremetal_v2.sh")"
ntp_render() { ( export LAB_MODE=0 TOPOLOGY_CONF=/nonexistent; . "$DEPLOY_DIR/lib_topology.sh" >/dev/null 2>&1
    servers_conf="server pool.esempio iburst
"; n="$1"; NTP_LOCAL_MASTER="${2:-}"; NTP_SERVERS_CSV="${3:-}"
    eval "$NTPB"; printf '%s' "$node_conf" ); }
R_M="$(ntp_render node01 node01)"; R_C="$(ntp_render node02 node01)"; R_D="$(ntp_render node02 "")"; R_U="$(ntp_render node01 node01 a.esempio)"
echo "$R_M" | grep -q "^local stratum 10" && echo "$R_M" | grep -q "^allow .*/" && ! echo "$R_M" | grep -q pool.esempio && ok "00 NTP master: local stratum + allow, senza pool irraggiungibili" || ko "00 NTP master: configurazione master errata"
echo "$R_C" | grep -qE "^server [0-9.]+ iburst$" && ! echo "$R_C" | grep -q "local stratum" && ok "00 NTP master: gli altri nodi puntano al master" || ko "00 NTP master: client errato"
echo "$R_D" | grep -q "pool.esempio" && ! echo "$R_D" | grep -q "local stratum" && ok "00 NTP: senza NTP_LOCAL_MASTER invariato" || ko "00 NTP: comportamento di default alterato"
echo "$R_U" | grep -q pool.esempio && echo "$R_U" | grep -q "^local stratum 10" && ok "00 NTP master: con NTP_SERVERS_CSV usa i server a monte + local di ripiego" || ko "00 NTP master: upstream non combinato con local"
## DAVE

## DAVE - 00: scarto orario compensato (non dipende dalla lentezza di SSH)
SKB="$(awk '/local off_ref=""/{f=1} f{print} f&&/^  ## DAVE$/{exit}' "$DEPLOY_DIR/00_bootstrap_baremetal_v2.sh")"
SKD="$TD/skew"; rm -rf "$SKD"; mkdir -p "$SKD/bin"
cat > "$SKD/bin/ssh" <<'SKEOF'
#!/bin/bash
for a in "$@"; do [ "$a" = "-O" ] && exit 0; done
sleep 0.2
case "$*" in *1.1.1.c*) k=$SK_C;; *) k=0;; esac
python3 -c "import time;print('%.9f'%(time.time()+$k))"
SKEOF
chmod +x "$SKD/bin/ssh"
{ echo 'log_ok(){ echo "OK $*"; }; log_fail(){ echo "FAIL $*"; }; FAILURES=0; SSH_OPTS=(); DEPLOY_KEY=x; NODES=(a b c); final_ip(){ echo 1.1.1.$1; }'
  echo 'f(){'; echo "$SKB"; echo '}'; echo 'f'; } > "$SKD/t.sh"
SK_OK="$(PATH="$SKD/bin:$PATH" SK_C=0.01 bash "$SKD/t.sh" 2>&1)"; SK_KO="$(PATH="$SKD/bin:$PATH" SK_C=0.6 bash "$SKD/t.sh" 2>&1)"
echo "$SK_OK" | grep -q "^FAIL" && ko "00 scarto: falso positivo con SSH lento" || ok "00 scarto: nessun falso positivo con SSH lento"
echo "$SK_KO" | grep -q "^FAIL c" && ok "00 scarto: rileva uno scarto reale di 0.6s" || ko "00 scarto: scarto reale non rilevato"
## DAVE

## DAVE - pacchetto test: supporto proxy (03b, collaudo, endpoint CirrOS)
TST_DIR="$(cd "$(dirname "$0")" && pwd)"
grep -v '^\s*#' "$TST_DIR/03b_functional_tests_3NODE.sh" | grep -q 'wget' && ko "03b: usa ancora wget (non capisce le subnet in NO_PROXY)" || ok "03b: scarica CirrOS con curl, non wget"
grep -q 'export no_proxy="$(topo_no_proxy)"' "$TST_DIR/03b_functional_tests_3NODE.sh" && ok "03b: con proxy imposta NO_PROXY dalla topologia" || ko "03b: NO_PROXY non impostato"
grep -q 'download.cirros-cloud.net/"' "$DEPLOY_DIR/00_bootstrap_baremetal_v2.sh" && grep -q 'cirros.*non raggiungibile: serve solo al 03b' "$DEPLOY_DIR/00_bootstrap_baremetal_v2.sh" && ok "00: controlla l'endpoint CirrOS come avviso non bloccante" || ko "00: endpoint CirrOS mancante o bloccante"
grep -q 'download.cirros-cloud.net' "$DEPLOY_DIR/configura_proxy.sh" && ok "configura_proxy --verify: controlla l'endpoint CirrOS" || ko "configura_proxy --verify: senza endpoint CirrOS"
SNP="$(awk '/^setup_no_proxy\(\)/{f=1} f{print} f&&/^}/{exit}' "$TST_DIR/acceptance/lib/framework.sh")"
snp_run() { ( eval "$SNP"; VIP=10.9.9.10; NODES=(n1 n2); NET_MGMT=10.9.9; NET_OVL=10.9.8; NET_CPUB=10.9.7; NET_CCLU=10.9.6; BMC_HOSTS=(10.9.5.1)
    unset https_proxy HTTPS_PROXY http_proxy HTTP_PROXY no_proxy NO_PROXY; [ -n "${1:-}" ] && export https_proxy="$1"; setup_no_proxy; echo "NP=${no_proxy:-}" ); }
SNP_ON="$(snp_run http://px.esempio:3128)"; SNP_OFF="$(snp_run "")"
echo "$SNP_ON" | grep -q '10.9.9.10' && echo "$SNP_ON" | grep -q 'n2' && echo "$SNP_ON" | grep -q '10.9.5.1' && echo "$SNP_ON" | grep -q '10.9.9.0/24' && ok "collaudo: con proxy NO_PROXY contiene VIP, nodi, BMC e subnet" || ko "collaudo: NO_PROXY incompleto ($SNP_ON)"
[ "$SNP_OFF" = "NP=" ] && ok "collaudo: senza proxy l'ambiente non cambia" || ko "collaudo: senza proxy NO_PROXY alterato ($SNP_OFF)"
grep -q 'download.cirros-cloud.net' "$TST_DIR/acceptance/acceptance.conf.example" && ok "collaudo: CirrOS tra gli endpoint di egress" || ko "collaudo: CirrOS non negli endpoint di egress"
for _f in 03b_functional_tests_3NODE.sh acceptance/lib/framework.sh acceptance/acceptance_test.sh acceptance/tests/10_infra.sh acceptance/acceptance.conf.example; do
  n=$(grep -c '^\s*## DAVE' "$TST_DIR/$_f"); [ $((n%2)) = 0 ] && ok "marcatori DAVE pari in $_f ($n)" || ko "marcatori DAVE dispari in $_f ($n)"
done
## DAVE

hdr "RISULTATO"
echo "  PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" = 0 ] && { echo -e "  \033[0;32mTutti i generatori rendono correttamente nelle 3 fasi.\033[0m"; exit 0; } \
                || { echo -e "  \033[0;31mCi sono regressioni: vedi [FAIL] sopra.\033[0m"; exit 1; }
