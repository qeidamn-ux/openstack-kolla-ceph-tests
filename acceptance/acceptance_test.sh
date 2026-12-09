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
# acceptance_test.sh - collaudo di accettazione OpenStack (esegue i test del piano documentato,
# registra esiti ed evidenze, produce il verbale). Da lanciare su node01 o su un bastion.
# Fa parte del pacchetto TEST FUNZIONALI: collauda il pacchetto DEPLOY della stessa release.
#
# Esempi:
#   ./acceptance_test.sh --list
#   ./acceptance_test.sh --run L1,L2 --level 2            # sola lettura, nessun rischio
#   ./acceptance_test.sh --run CEPH,HA-01,OVN               # categorie e singoli test
#   ./acceptance_test.sh --all --yes --out /var/tmp/collaudo # tutto, anche intrusivi e distruttivi
#   ./acceptance_test.sh --record MSK-09=PASS:"nodo spento via IPMI" --run-id 20261014-1030
#   ./acceptance_test.sh --report --run-id 20261014-1030

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
VERSION=1.1

usage() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; cat <<'EOF'

Opzioni:
  --list                 elenca i test (id, livello, classe, tag, titolo)
  --run SEL[,SEL...]     test da eseguire: ID (CEPH-03), categoria (CEPH), intervallo (CEPH-03..CEPH-06)
  --all                  tutti i test, comprese le classi intrusive, distruttive e pesanti
  --level N              solo i test di livello <= N (1..5)
  --intrusive            consente i test che interrompono un servizio (classe intr)
  --destructive          consente gli scenari che spengono nodi (classe dest)
  --heavy                consente i test pesanti (molte VM, carichi lunghi)
  --env baremetal|lab    sovrascrive ENV_TYPE (in lab i test [Bare metal] risultano SKIP)
  --interactive          chiede l'esito dei test manuali durante l'esecuzione
  --yes                  non chiede conferma prima di intrusivi e distruttivi
  --no-gate              prosegue anche se Ceph/API non sono sani all'inizio
  --skip-preflight       prosegue anche se il controllo iniziale dei servizi trova problemi
  --keep                 non elimina le risorse di prova a fine esecuzione
  --conf FILE            file di configurazione (default: acceptance.conf)
  --run-id ID            identificativo dell'esecuzione (default: data e ora)
  --out DIR              cartella dei risultati (default: ./acceptance_out)
  --dry-run              mostra cosa verrebbe eseguito e termina
  --record ID=STATO[:nota]  registra l'esito di un test manuale in un'esecuzione esistente
  --report               rigenera solo il verbale di un'esecuzione esistente (--run-id)
  --cleanup RUNID        elimina le risorse di prova rimaste da un'esecuzione (interrotta o gia' chiusa); esito in pulizia.txt
  --sweep                elimina tutte le risorse con prefisso os-acc- (chiede conferma)
  -h, --help
EOF
}

# ------------------------------------------------------------------ argomenti
SEL=""; SKIP_PF=0; ALL=0; LEVEL=5; OK_INTR=0; OK_DEST=0; OK_HEAVY=0; ENV_OVR=""; INTERACTIVE=0; YES=0; NOGATE=0; KEEP=0
CONF=""; RUNID=""; OUTBASE=""; DRY=0; DO_LIST=0; DO_REPORT=0; CLEAN_ID=""; SWEEP=0; RECORDS=()
while [[ $# -gt 0 ]]; do
  case $1 in
    --list) DO_LIST=1;; --run) SEL=$2; shift;; --all) ALL=1;; --level) LEVEL=$2; shift;;
    --intrusive) OK_INTR=1;; --destructive) OK_DEST=1;; --heavy) OK_HEAVY=1;;
    --env) ENV_OVR=$2; shift;; --interactive) INTERACTIVE=1;; --yes|-y) YES=1;; --no-gate) NOGATE=1;; --skip-preflight) SKIP_PF=1;; --keep) KEEP=1;;
    --conf) CONF=$2; shift;; --run-id) RUNID=$2; shift;; --out) OUTBASE=$2; shift;; --dry-run) DRY=1;;
    --record) RECORDS+=("$2"); shift;; --report) DO_REPORT=1;; --cleanup) CLEAN_ID=$2; shift;; --sweep) SWEEP=1;;
    -h|--help) usage; exit 0;;
    *) echo "opzione sconosciuta: $1" >&2; usage; exit 2;;
  esac; shift
done
(( ALL )) && { OK_INTR=1; OK_DEST=1; OK_HEAVY=1; [[ -z $SEL ]] && SEL=ALL; }

# ------------------------------------------------------------------ librerie e configurazione
# shellcheck source=lib/framework.sh
source "$HERE/lib/framework.sh"
# valori di default = file di esempio, poi configurazione dell'utente
# shellcheck disable=SC1091
source "$HERE/acceptance.conf.example"
[[ -z $CONF && -r $HERE/acceptance.conf ]] && CONF=$HERE/acceptance.conf
[[ -n $CONF ]] && { [[ -r $CONF ]] || die "configurazione non leggibile: $CONF"; source "$CONF"; }
# --- topologia: sorgente unica = lib_topology.sh del pacchetto DEPLOY --------------------
# Ordine di ricerca: TOPOLOGY_LIB, $DEPLOY_DIR, cartella sorella ../OPENSTACK_deploy_*.
# Se viene trovata, nodi, reti e VLAN derivano da li' (i valori del file di configurazione
# restano il ripiego). Il confronto con le variabili del collaudo e' in map_topology().
if [[ -z $TOPOLOGY_LIB ]]; then
  for _d in "${DEPLOY_DIR:-}" "$HERE"/../../OPENSTACK_deploy_*; do
    [[ -n $_d && -r $_d/lib_topology.sh ]] && TOPOLOGY_LIB=$_d/lib_topology.sh
  done; unset _d
fi
# FIX (blocco 26): SUITE_DIR (pacchetto DEPLOY sul nodo di deploy, per MSK-14 e OPS-05) vuoto = cartella in cui
# e' stato trovato lib_topology.sh. In produzione il 9/12 MSK-14 era SKIP solo perche' SUITE_DIR non era impostato.
# I test controllano che lo script esista davvero sul nodo di deploy prima di usarlo.
[[ -z ${SUITE_DIR:-} && -n $TOPOLOGY_LIB && -r $TOPOLOGY_LIB ]] && SUITE_DIR=$(cd "$(dirname "$TOPOLOGY_LIB")" && pwd)
TOPO_FROM_LIB=0
map_topology() {
  [[ -n $TOPOLOGY_LIB && -r $TOPOLOGY_LIB ]] || return 0
  # shellcheck disable=SC1090
  source "$TOPOLOGY_LIB" || return 0
  declare -p NODE_MGMT_IP >/dev/null 2>&1 || return 0
  NODES=("${ALL_NODES[@]}")
  COMPUTES=("${COMPUTE_NODES[@]}"); CONTROLS=("${CONTROL_NODES[@]}")
  NET_MGMT=$MGMT_NET; NET_OVL=$OVERLAY_NET; NET_CPUB=$CEPHPUB_NET; NET_CCLU=$CEPHCLU_NET
  VLAN_OVL=$VLAN_OVERLAY; VLAN_CPUB=$VLAN_CEPHPUB; VLAN_CCLU=$VLAN_CEPHCLU; GW_MGMT=$MGMT_GW
  KOLLA_HOST=$DEPLOY_NODE; CEPH_HOST=${MON_NODES[0]}
  ## DAVE - nomi delle interfacce (bond/VLAN) dalla topologia: possono non chiamarsi bond0/vlan<ID>
  BOND_API=$IF_BOND0; BOND_CEPH=$IF_BOND1
  IFN_MGMT=$IF_MGMT; IFN_OVL=$IF_OVERLAY; IFN_EXT=$IF_EXT; IFN_CPUB=$IF_CEPHPUB; IFN_CCLU=$IF_CEPHCLU
  CIDR_CPUB=$CEPH_PUBLIC_CIDR; CIDR_CCLU=$CEPH_CLUSTER_CIDR
  ## DAVE
  TOPO_FROM_LIB=1
}
map_topology
## DAVE - con proxy nell'ambiente, VIP/nodi/BMC/subnet restano fuori dal proxy (altrimenti falsi KO)
setup_no_proxy
## DAVE
## DAVE - ripiego se la topologia non c'e': nomi standard vlan<ID>
: "${IFN_MGMT:=vlan$VLAN_MGMT}" "${IFN_OVL:=vlan$VLAN_OVL}" "${IFN_EXT:=vlan$VLAN_EXT}" "${IFN_CPUB:=vlan$VLAN_CPUB}" "${IFN_CCLU:=vlan$VLAN_CCLU}"
IF_CPUB=${IF_CPUB:-$IFN_CPUB}
: "${CIDR_CPUB:=$NET_CPUB.0/24}" "${CIDR_CCLU:=$NET_CCLU.0/24}"
## DAVE
## DAVE - valori di riserva per un acceptance.conf creato prima di queste variabili
: "${MGMT_INTERNAL_PORTS:=1984 5900-5999 6032 6379 6640 6643 6644 8022 8023 9101 11211 16509 16641 26379 61313}"
: "${CEPH_NET_PORTS:=3300 6789 6800-7300 8765}"
## DAVE
[[ -n ${COMPUTES+x} ]] || COMPUTES=("${NODES[@]}")
[[ -n ${CONTROLS+x} ]] || CONTROLS=("${NODES[@]}")
[[ -n $ENV_OVR ]] && ENV_TYPE=$ENV_OVR
# lab creato con LAB_MODE=1 (lab_create_vms.sh): i test [Bare metal] non si applicano
[[ -z $ENV_OVR && ${LAB_MODE:-0} == 1 ]] && ENV_TYPE=lab
IPMI_PASS=${ACC_IPMI_PASS:-$IPMI_PASS}
SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -o LogLevel=ERROR)
# chiave SSH di deploy (stessa del 03b): senza, da un nodo l'accesso agli altri nodi non e' a chiave
[[ -z ${SSH_KEY:-} && -n ${DEPLOY_KEY:-} ]] && SSH_KEY=$DEPLOY_KEY
[[ -n ${SSH_KEY:-} && -r $SSH_KEY ]] && SSH_OPTS+=(-i "$SSH_KEY")
OUTBASE=${OUTBASE:-$PWD/acceptance_out}
RUNID=${RUNID:-$(date +%Y%m%d-%H%M)}
P=os-acc-${RUNID//[^0-9]/}
RUN_DIR=$OUTBASE/$RUNID; EVID_DIR=$RUN_DIR/evidence
export P RUN_DIR EVID_DIR

for f in "$HERE"/tests/*.sh; do source "$f"; done
load_catalog "$HERE/share/catalog.tsv"

# ------------------------------------------------------------------ elenco
lvl_n() { echo "${T_LEVEL[$1]#L}"; }
if (( DO_LIST )); then
  printf '%-8s %-3s %-5s %-14s %s\n' ID LIV CLASSE TAG TITOLO
  for id in "${T_ORDER[@]}"; do
    printf '%-8s %-3s %-5s %-14s %s%s\n' "$id" "${T_LEVEL[$id]}" "${T_CLASS[$id]}" "$(echo ${T_TAGS[$id]})" "${T_TITLE[$id]:-}" "${T_SCEN[$id]:+  [scenario ${T_SCEN[$id]}]}"
  done
  echo "(${#T_ORDER[@]} test registrati)"; exit 0
fi

# ------------------------------------------------------------------ pulizia / sweep / report / record
need_os() {
  [[ -n ${OS_AUTH_URL:-} ]] || { [[ -r $OPENRC ]] && source "$OPENRC"; }
  os_ok || die "autenticazione OpenStack non riuscita (caricare l'openrc o impostare OPENRC)"
}
if [[ -n $CLEAN_ID ]]; then
  need_os; RUN_DIR=$OUTBASE/$CLEAN_ID; [[ -d $RUN_DIR ]] || die "esecuzione non trovata: $RUN_DIR"
  detect_self() { :; }; CEPH_MODE=${CEPH_MODE:-remote}; cleanup_run "$RUN_DIR"; exit 0
fi
if (( SWEEP )); then
  need_os
  echo "Verranno eliminate TUTTE le risorse con nome che inizia per 'os-acc-' (server, volumi, snapshot, stack, router, reti, SG, keypair)."
  (( YES )) || { read -r -p "Scrivere SI per continuare: " a; [[ $a == SI ]] || exit 1; }
  for s in $(openstack server list --all-projects --name '^os-acc-' -f value -c ID); do openstack server delete "$s"; done
  for s in $(openstack stack list -f value -c ID -c "Stack Name" | awk '$2 ~ /^os-acc-/{print $1}'); do openstack stack delete -y --wait "$s"; done
  for s in $(openstack volume snapshot list --all-projects -f value -c ID -c Name | awk '$2 ~ /^os-acc-/{print $1}'); do openstack volume snapshot delete --force "$s"; done
  for s in $(openstack volume list --all-projects -f value -c ID -c Name | awk '$2 ~ /^os-acc-/{print $1}'); do openstack volume set --state available "$s"; openstack volume delete --purge "$s"; done
  # DAVE: i load balancer OVN lasciano porte ovn-lb:vip / ovn-lb-hm che bloccano la rete.
  for s in $(openstack loadbalancer list -f value -c id -c name | awk '$2 ~ /^os-acc-/{print $1}'); do
    openstack loadbalancer delete --cascade "$s" 2>/dev/null || openstack loadbalancer delete "$s" 2>/dev/null || true
  done
  for s in $(openstack router list -f value -c ID -c Name | awk '$2 ~ /^os-acc-/{print $1}'); do
    openstack router unset --external-gateway "$s" 2>/dev/null
    # DAVE: non fidarsi di 'port list --router': in questa CLI non elenca
    # sempre le interfacce e il router resta bloccato dal device_owner.
    # Rimuovi prima tutte le subnet della fixture dal router.
    for sn in $(openstack subnet list -f value -c ID -c Name | awk '$2 ~ /^os-acc-/{print $1}'); do
      openstack router remove subnet "$s" "$sn" 2>/dev/null || true
    done
    # Poi elimina eventuali porte ancora agganciate al router (JSON, non colonne posizionali).
    for p in $(ROUTER_ID="$s" openstack port list -f json | python3 -c 'import json,os,sys
d=json.load(sys.stdin); r=os.environ["ROUTER_ID"]
[print(x.get("ID") or x.get("id","")) for x in d if (x.get("Device ID") or x.get("device_id") or "")==r]' 2>/dev/null); do
      openstack port delete "$p" 2>/dev/null || true
    done
    openstack router delete "$s" 2>/dev/null || true
  done
  for s in $(openstack network list -f value -c ID -c Name | awk '$2 ~ /^os-acc-/{print $1}'); do openstack network delete "$s"; done
  for s in $(openstack security group list -f value -c ID -c Name | awk '$2 ~ /^os-acc-/{print $1}'); do openstack security group delete "$s"; done
  for s in $(openstack keypair list -f value -c Name | grep '^os-acc-'); do openstack keypair delete "$s"; done
  for s in $(openstack user list -f value -c Name | grep '^os-acc-'); do openstack user delete "$s"; done
  for s in $(openstack project list -f value -c Name | grep '^os-acc-'); do openstack project delete "$s"; done
  echo "sweep terminato"; exit 0
fi
if [[ ${#RECORDS[@]} -gt 0 || $DO_REPORT -eq 1 ]]; then
  [[ -d $RUN_DIR ]] || die "esecuzione non trovata: $RUN_DIR (usare --run-id e --out)"
  for r in "${RECORDS[@]}"; do
    id=${r%%=*}; rest=${r#*=}; st=${rest%%:*}; nt=""; [[ $rest == *:* ]] && nt=${rest#*:}
    st=$(tr a-z A-Z <<<"$st"); [[ $st =~ ^(PASS|FAIL|SKIP|LIMITE)$ ]] || die "stato non valido per $id: $st (PASS|FAIL|SKIP|LIMITE)"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$st" "esito registrato dall'operatore $(whoami) il $(date '+%F %T')${nt:+: $nt}" "$(date +%s)" 0 0 0 >>"$RUN_DIR/results.tsv"
    echo "registrato $id = $st"
  done
  python3 "$HERE/report.py" "$RUN_DIR" "$HERE/share/catalog.tsv" && exit 0 || exit 1
fi

# ------------------------------------------------------------------ preparazione ambiente
mkdir -p "$EVID_DIR"; : >"$RUN_DIR/results.tsv"; : >"$RUN_DIR/metrics.tsv"
exec 3>&2

detect_self() {
  local h n ip; h=$(hostname -s)
  SELF=""
  for n in "${NODES[@]}"; do [[ $h == "$n" ]] && SELF=$n; done
  if [[ -z $SELF ]]; then
    for n in "${!NODES[@]}"; do
      ip=$(net_ip "$NET_MGMT" "$n")
      ip -4 -o addr show 2>/dev/null | grep -q " $ip/" && SELF=${NODES[$n]}
    done
  fi
  RUNNER_KIND=$([[ -n $SELF ]] && echo "nodo $SELF" || echo "bastion $(hostname -s)")
}
preflight() {
  local n bad="" c
  detect_self
  log "collaudo v$VERSION - esecuzione $RUNID da $RUNNER_KIND - ambiente $ENV_TYPE"
## DAVE
  # il client openstack sta nel venv Kolla: se non e' nel PATH lo attivo da solo (e cosi' l'operatore non deve farlo)
  if ! type -P openstack >/dev/null && [[ -r ${KOLLA_VENV:-/opt/kolla-venv}/bin/activate ]]; then
    source "${KOLLA_VENV:-/opt/kolla-venv}/bin/activate" && log "client openstack non nel PATH: attivato il venv ${KOLLA_VENV:-/opt/kolla-venv}"
  fi
  type -P openstack >/dev/null || die "comando 'openstack' non trovato: attivare il venv (source ${KOLLA_VENV:-/opt/kolla-venv}/bin/activate) e caricare l'openrc"
## DAVE
  for c in ssh python3 curl; do command -v $c >/dev/null || die "comando mancante: $c"; done
  if [[ -z ${OS_AUTH_URL:-} ]]; then
    if [[ -r $OPENRC ]]; then source "$OPENRC"; elif [[ -r /etc/kolla/admin-openrc.sh ]]; then source /etc/kolla/admin-openrc.sh; fi
  fi
  os_ok || die "autenticazione OpenStack non riuscita: caricare l'openrc (OPENRC=$OPENRC)"
  # FIX (blocco 11): avviso subito se il client non ha il plugin Heat (i test ORC e E2E-03 andrebbero in ERROR)
  openstack stack list -f value -c ID >/dev/null 2>&1 || warn "il client openstack non ha i comandi 'stack' (plugin python-heatclient): ORC-02..04 ed E2E-03 risulteranno ERROR"
  export OS_CLIENT_CONFIG_FILE=${OS_CLIENT_CONFIG_FILE:-}
  for n in "${NODES[@]}"; do
    [[ $n == "$SELF" ]] && continue
    node_alive "$n" || bad+="$n "
  done
  [[ -z $bad ]] || { (( NOGATE )) && warn "nodi non raggiungibili via ssh: $bad" || die "nodi non raggiungibili via ssh come $SSH_USER: $bad(usare --no-gate per proseguire)"; }
  if ceph -s >/dev/null 2>&1; then CEPH_MODE=local
  elif nx "$CEPH_HOST" "cephadm shell -- ceph -s" >/dev/null 2>&1; then CEPH_MODE=cephadm
  else CEPH_MODE=none; warn "client Ceph non disponibile: i test CEPH risulteranno in errore"; fi
  export CEPH_MODE
  [[ $CEPH_MODE == none ]] || { ceph_health_ok || { (( NOGATE )) && warn "Ceph non e' in HEALTH_OK" || die "Ceph non e' in HEALTH_OK all'avvio (usare --no-gate per proseguire)"; }; }
## DAVE
  # controllo iniziale dei servizi: Nova, Neutron, Cinder, Galera, RabbitMQ (nodi e copie delle code stream), Ceph, container
  local ko
  log "controllo iniziale dei servizi (risultato in preflight.txt)"
  hc_all >"$RUN_DIR/preflight.txt" 2>&1
  ko=$(grep -c '^KO|' "$RUN_DIR/preflight.txt")
  grep '^KO|' "$RUN_DIR/preflight.txt" | while IFS='|' read -r _ d; do log "  KO  $d"; done
  if (( ko > 0 )); then
    if (( SKIP_PF )); then warn "controllo iniziale: $ko problemi, si prosegue per --skip-preflight (i test coinvolti possono risultare ERROR o FAIL)"
    else die "controllo iniziale: $ko problemi nei servizi (dettaglio in $RUN_DIR/preflight.txt). Risolvere e rilanciare, oppure usare --skip-preflight"; fi
  else log "controllo iniziale: $(grep -c '^OK|' "$RUN_DIR/preflight.txt") controlli OK"; fi
## DAVE
  for id in "${T_ORDER[@]}"; do printf '%s\t%s\t%s\t%s\n' "$id" "${T_LEVEL[$id]}" "${T_CLASS[$id]}" "$(echo ${T_TAGS[$id]})"; done >"$RUN_DIR/registry.tsv"
  # informazioni di contesto per il verbale
  {
    echo "esecuzione: $RUNID"; echo "versione pacchetto: $VERSION"; echo "eseguita da: $RUNNER_KIND, utente $(whoami)"
    echo "inizio: $(date -Is)"; echo "ambiente: $ENV_TYPE"; echo "nodi: ${NODES[*]}  VIP: $VIP"
    echo "openstack client: $(openstack --version 2>&1)"
    [[ $CEPH_MODE != none ]] && { echo "ceph:"; cx "ceph versions" 2>/dev/null | head -n 20; }
    echo "servizi compute:"; openstack compute service list 2>&1
  } >"$RUN_DIR/ambiente.txt"
  grep -vEi 'pass|secret' "${CONF:-/dev/null}" >"$RUN_DIR/configurazione_usata.txt" 2>/dev/null
}

# ------------------------------------------------------------------ selezione
selected() {   # selected ID -> 0 se rientra nella selezione richiesta
  local id=$1 tok cat lo hi
  [[ $(lvl_n "$id") -le $LEVEL ]] || return 1
  [[ -z $SEL || $SEL == ALL ]] && return 0
  IFS=',' read -ra toks <<<"$SEL"
  for tok in "${toks[@]}"; do
    case $tok in
      ALL) return 0;;
      L[1-5]) [[ ${T_LEVEL[$id]} == "$tok" ]] && return 0;;
      *..*) lo=${tok%%..*}; hi=${tok##*..}; [[ ${id%%-*} == "${lo%%-*}" ]] && [[ $id > $lo || $id == "$lo" ]] && [[ $id < $hi || $id == "$hi" ]] && return 0;;
      *-*) [[ $id == "$tok" ]] && return 0;;
      *) [[ ${id%%-*} == "$tok" ]] && return 0;;
    esac
  done; return 1
}
gate_reason() {   # motivo per cui un test selezionato non viene eseguito (stringa vuota = si esegue)
  local id=$1 cls=${T_CLASS[$id]}
  case $cls in
    intr) (( OK_INTR )) || { echo "richiede --intrusive (interrompe temporaneamente un servizio)"; return; };;
    dest) (( OK_DEST )) || { echo "richiede --destructive (spegne nodi)"; return; };;
  esac
  has_tag "$id" heavy && ! (( OK_HEAVY )) && { echo "richiede --heavy (carico elevato o molte VM)"; return; }
  has_tag "$id" bm && [[ $ENV_TYPE != baremetal ]] && { echo "[Bare metal]: non eseguibile in ambiente $ENV_TYPE"; return; }
  has_tag "$id" gpu && [[ -z $GPU_NODE ]] && { echo "nessun nodo GPU configurato (GPU_NODE)"; return; }
  if has_tag "$id" ext && [[ -z ${EXT_CIDR:-} && -z ${EXT_CLIENT_HOST:-} ]] && [[ $id != SCR-01 ]]; then
    openstack network list --external -f value -c ID 2>/dev/null | grep -q . || { echo "rete provider/tenant non configurata (EXT_CIDR) [DA CONFERMARE]"; return; }
  fi
  echo ""
}

# ------------------------------------------------------------------ esecuzione
sanit() { tr '\t\n\r' '   ' <<<"$1"; }
finalize() {
  # FIX: "local id=$1 st=${S_STATUS[$id]}" espande $id PRIMA di assegnarlo: funzionava solo perche'
  # i chiamanti hanno a loro volta una variabile "id" con lo stesso valore
  local id=$1; local st=${S_STATUS[$id]:-} nt=${S_NOTE[$id]:-} ko=0 ok=0 f=$EVID_DIR/$id/checks s0 dur
  [[ -f $f ]] && { ko=$(grep -c '^KO|' "$f"); ok=$(grep -c '^OK|' "$f"); }
  if [[ -z $st ]]; then
    if (( ko > 0 )); then st=FAIL; elif (( ok > 0 )); then st=PASS
    elif grep -q '^INFO|\[lab, solo informativo\]' "$f" 2>/dev/null; then st=SKIP; nt="${nt:+$nt | }confronto con l'hardware reale non applicabile in lab (valori rilevati in evidenza)"
    else st=ERROR; nt="${nt:+$nt | }nessun controllo eseguito"; fi
  elif (( ko > 0 )) && [[ $st != FAIL && $st != ERROR && $st != NOTRUN ]]; then
    # FIX: un controllo KO vince sempre (prima LIMITE/SKIP/MANUALE nascondevano un FAIL)
    [[ $st == PASS || $st == REGISTRATO ]] || nt="${nt:+$nt | }$ko controlli KO: esito $st sostituito da FAIL"
    st=FAIL
  fi
  s0=${S_START[$id]:-$(date +%s)}; dur=$(( $(date +%s) - s0 ))
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$st" "$(sanit "$nt")" "$s0" "$dur" "$ok" "$ko" >>"$RUN_DIR/results.tsv"
  S_CLOSED[$id]=1
  log "$(printf '%-8s %-10s %s' "$id" "$st" "$(sanit "${nt:0:100}")")"
}
mark() {   # mark ID STATO "motivo"
  use_test "$1"; S_STATUS[$1]=$2; S_NOTE[$1]=$3; finalize "$1"
}
run_one() {
  local id=$1 fn=t_${1//-/_}
  use_test "$id"
  log ">>> $id ${T_TITLE[$id]:-}"
  if declare -F "$fn" >/dev/null; then "$fn"; else S_STATUS[$id]=ERROR; S_NOTE[$id]="funzione $fn non implementata"; fi
  finalize "$id"
}
run_scenario() {
  local name=$1 id
  CUR_SCEN=$name
  log ">>> scenario $name: ${SCEN_TITLE[$name]} (${SCEN_IDS[$name]})"
  "${SCEN_FN[$name]}"
  for id in ${SCEN_IDS[$name]}; do
    selected "$id" || { [[ -n ${S_CLOSED[$id]:-} ]] || mark "$id" NOTRUN "non selezionato"; continue; }
    [[ -n ${S_CLOSED[$id]:-} ]] && continue
    use_test "$id"
    [[ -n ${S_STATUS[$id]:-} || -s $EVID_DIR/$id/checks ]] || { S_STATUS[$id]=ERROR; S_NOTE[$id]="non valutato dallo scenario $name"; }
    finalize "$id"
  done
}

# FIX: con le quote di default (10 istanze, 20 vCPU) i test con molte VM fallivano per quota
# (E2E-04, PRF-07/08) o passavano scambiando la quota per risorse finite (CMP-12).
# Il collaudo alza le quote del progetto in uso e le ripristina a fine esecuzione.
QUOTA_KEYS="instances cores ram volumes gigabytes snapshots ports"
quota_raise() {
  [[ ${RAISE_QUOTA:-yes} == yes ]] || return 0
  local prj=${OS_PROJECT_NAME:-admin} k args=()
  openstack quota show -f json "$prj" >"$RUN_DIR/quota_prima.json" 2>/dev/null || { warn "quote di $prj non leggibili: lasciate invariate"; return 0; }
  for k in $QUOTA_KEYS; do args+=(--$k -1); done
  if openstack quota set "${args[@]}" "$prj" >/dev/null 2>&1; then log "quote di $prj portate a illimitate (ripristino a fine esecuzione)"; QUOTA_RAISED=$prj
  else warn "quote di $prj non modificabili: i test con molte VM possono fallire per quota"; fi
}
quota_restore() {
  [[ -n ${QUOTA_RAISED:-} && -s $RUN_DIR/quota_prima.json ]] || return 0
  local args
  # quota show -f json: dizionario {risorsa: limite} oppure lista [{Resource, Limit}] secondo la versione del client
  args=$(QUOTA_KEYS="$QUOTA_KEYS" python3 -c 'import json,os,sys
d=json.load(open(sys.argv[1]))
if isinstance(d,list): d={x.get("Resource"):x.get("Limit") for x in d}
print(" ".join("--%s %s" % (k,d[k]) for k in os.environ["QUOTA_KEYS"].split() if isinstance(d.get(k),int)))' "$RUN_DIR/quota_prima.json" 2>/dev/null)
  # shellcheck disable=SC2086
  [[ -n $args ]] && openstack quota set $args "$QUOTA_RAISED" >/dev/null 2>&1 && log "quote di $QUOTA_RAISED ripristinate" || warn "ripristino delle quote di $QUOTA_RAISED non riuscito: valori originali in quota_prima.json"
}
do_cleanup() {
  [[ -n ${CLEANED:-} ]] && return; CLEANED=1
  quota_restore
  declare -F baseline_collect >/dev/null && [[ -e $RUN_DIR/baseline.on ]] && baseline_collect
  if (( KEEP )); then log "--keep: risorse di prova lasciate (pulizia con ./acceptance_test.sh --cleanup $RUNID)"; return; fi
  cleanup_run "$RUN_DIR"
}
on_int() { warn "interrotto: pulizia delle risorse di prova"; INTERRUPTED=1; do_cleanup; finish 130; }
finish() {
  local rc=${1:-0}
  python3 "$HERE/report.py" "$RUN_DIR" "$HERE/share/catalog.tsv" || warn "generazione del verbale non riuscita"
  local fail; fail=$(awk -F'\t' '$2=="FAIL"||$2=="ERROR"' "$RUN_DIR/results.tsv" | wc -l)
  log "terminato: risultati in $RUN_DIR (verbale: report.html, report.md, results.csv, pacchetto .tar.gz)"
  (( rc == 0 && fail > 0 )) && rc=1
  exit $rc
}
trap on_int INT TERM
## DAVE
# Prima di ogni test intrusivo e di ogni scenario distruttivo: servizi OpenStack up e Ceph HEALTH_OK.
# Si attende fino a GATE_WAIT secondi (un test precedente puo' aver lasciato un servizio in ripresa);
# se l'ambiente non torna pronto i test non vengono eseguiti e risultano ERROR con il motivo.
env_ready() { ! hc_gate | grep -q '^KO|'; }
env_gate() {   # env_gate ETICHETTA -> 0 se si puo' eseguire; altrimenti GATE_WHY contiene il motivo
  GATE_WHY=""; (( NOGATE )) && return 0
  env_ready && return 0
  log "$1: ambiente non pronto, attendo fino a ${GATE_WAIT:-300} s"
  wait_for "${GATE_WAIT:-300}" 15 env_ready && return 0
  GATE_WHY="ambiente non pronto prima del test: $(hc_gate | awk -F'|' '$1=="KO"{printf "%s%s", (c++?"; ":""), $2}')"
  hc_gate >>"$RUN_DIR/gate_falliti.txt"; return 1
}
## DAVE

main() {
  local id plan_s=() plan_m=() plan_i=() plan_scen=() skipped=0 r name seen=" "
  preflight
  # --- piano
  for id in "${T_ORDER[@]}"; do
    selected "$id" || continue
    r=$(gate_reason "$id")
    if [[ -n $r ]]; then
      if [[ ${T_CLASS[$id]} == dest || ${T_CLASS[$id]} == intr ]] && [[ $r == richiede* ]]; then GATED+=("$id"); mark_later+=("$id|NOTRUN|$r")
      else mark_later+=("$id|SKIP|$r"); fi
      continue
    fi
    if [[ -n ${T_SCEN[$id]:-} ]]; then
      name=${T_SCEN[$id]}; [[ $seen == *" $name "* ]] || { plan_scen+=("$name"); seen+="$name "; }
      continue
    fi
    case ${T_CLASS[$id]} in intr) plan_i+=("$id");; *) plan_s+=("$id");; esac
  done
  log "piano: ${#plan_s[@]} test base, ${#plan_i[@]} intrusivi, ${#plan_scen[@]} scenari distruttivi, ${#mark_later[@]} non eseguiti per le impostazioni"
  if (( DRY )); then
    printf 'BASE: %s\nINTRUSIVI: %s\nSCENARI: %s\n' "${plan_s[*]}" "${plan_i[*]}" "${plan_scen[*]}"
    printf 'NON ESEGUITI:\n'; printf '  %s\n' "${mark_later[@]}"; exit 0
  fi
  # --- conferme
  if (( ${#plan_i[@]} + ${#plan_scen[@]} > 0 )) && ! (( YES )); then
    echo
    echo "ATTENZIONE: l'esecuzione comprende test che interrompono servizi (${plan_i[*]:-nessuno}) e scenari che spengono nodi (${plan_scen[*]:-nessuno})."
    echo "Verificare di essere nella finestra di collaudo concordata e che i dati sui nodi non siano critici."
    read -r -p "Scrivere SI per continuare: " r; [[ $r == SI ]] || { log "annullato dall'operatore"; exit 1; }
  fi
  quota_raise   # dopo dry-run e conferme: da qui in poi il ripristino e' garantito da do_cleanup
  # --- esecuzione: base (sola lettura e creazione/eliminazione), poi intrusivi, poi scenari
  for r in "${mark_later[@]}"; do IFS='|' read -r id st why <<<"$r"; mark "$id" "$st" "$why"; done
  for id in "${plan_s[@]}"; do run_one "$id"; done
  for id in "${plan_i[@]}"; do
    if env_gate "$id"; then run_one "$id"; else mark "$id" ERROR "$GATE_WHY"; fi
  done
  # test manuali dei livelli alti non selezionati restano elencati nel verbale (stato NOTRUN) se non toccati
  for name in "${plan_scen[@]}"; do
    if env_gate "scenario $name"; then run_scenario "$name"; continue; fi
    for id in ${SCEN_IDS[$name]}; do
      [[ -n ${S_CLOSED[$id]:-} ]] && continue
      if selected "$id"; then mark "$id" ERROR "$GATE_WHY"; else mark "$id" NOTRUN "non selezionato"; fi
    done
  done
  do_cleanup
  finish 0
}
main
