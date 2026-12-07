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
# framework.sh - funzioni comuni del collaudo (registro test, evidenze, controlli, fixture)
# Caricato da acceptance_test.sh; non va eseguito direttamente.

# ---------------------------------------------------------------- registro
declare -a T_ORDER=()
declare -A T_LEVEL=() T_CLASS=() T_TAGS=() T_TITLE=() T_COME=() T_ATTESO=() T_CHAP=()
declare -A T_SCEN=() SCEN_FN=() SCEN_IDS=() SCEN_CLASS=() SCEN_TITLE=()
declare -A S_STATUS=() S_NOTE=() S_START=() S_STEP=() S_CLOSED=()

# reg ID LIVELLO CLASSE [tag...]
#   CLASSE: safe (sola lettura) | mut (crea e poi elimina risorse) | intr (interrompe un servizio)
#           dest (spegne nodi) | man (azione manuale dell'operatore)
#   TAG: bm (solo bare metal) heavy ext gpu octavia backup tv (richiede immagine di test)
reg() {
  local id=$1 lvl=$2 cls=$3; shift 3
  T_ORDER+=("$id"); T_LEVEL[$id]=$lvl; T_CLASS[$id]=$cls; T_TAGS[$id]=" $* "
}
# scen NOME CLASSE "ID ID ..." FUNZIONE "titolo": un unico scenario produce i risultati di piu' ID
scen() {
  local name=$1 cls=$2 ids=$3 fn=$4 title=$5 i
  SCEN_FN[$name]=$fn; SCEN_IDS[$name]=$ids; SCEN_CLASS[$name]=$cls; SCEN_TITLE[$name]=$title
  for i in $ids; do T_SCEN[$i]=$name; done
}
has_tag() { [[ ${T_TAGS[$1]:-} == *" $2 "* ]]; }

load_catalog() {
  local f=$1 id t c a ch
  [[ -r $f ]] || return 0
  while IFS=$'\t' read -r id t c a ch; do
    [[ $id == id ]] && continue
    T_TITLE[$id]=$t; T_COME[$id]=$c; T_ATTESO[$id]=$a; T_CHAP[$id]=$ch
  done <"$f"
}


## DAVE - NO_PROXY per il collaudo: attivo solo se nell'ambiente c'e' un proxy
setup_no_proxy() {
  [[ -n ${https_proxy:-${HTTPS_PROXY:-${http_proxy:-${HTTP_PROXY:-}}}} ]] || return 0
  local l
  if (( ${TOPO_FROM_LIB:-0} )) && declare -F topo_no_proxy >/dev/null; then l=$(topo_no_proxy)
  else
    l="localhost,127.0.0.1,::1,${VIP:-}"
    local n; for n in "${NODES[@]:-}"; do l+=",$n"; done
    for n in "${NET_MGMT:-}" "${NET_OVL:-}" "${NET_CPUB:-}" "${NET_CCLU:-}"; do [[ -n $n ]] && l+=",$n.0/24"; done
  fi
  local b; for b in "${BMC_HOSTS[@]:-}"; do [[ -n $b ]] && l+=",$b"; done
  l+="${NO_PROXY_EXTRA:+,$NO_PROXY_EXTRA}"
  export no_proxy="${no_proxy:+$no_proxy,}$l" NO_PROXY="${NO_PROXY:+$NO_PROXY,}$l"
}
## DAVE
# ---------------------------------------------------------------- log
log()  { printf '%s %s\n' "$(date +%T)" "$*" | tee -a "${RUN_DIR:-/dev/null}/runner.log" >&2; }
warn() { log "ATTENZIONE: $*"; }
die()  { log "ERRORE: $*"; exit 2; }
elapsed_fmt() { local s=$1; printf '%dm%02ds' $((s/60)) $((s%60)); }

# ---------------------------------------------------------------- contesto del test
use_test() {
  T_ID=$1; T_DIR=$EVID_DIR/$T_ID; mkdir -p "$T_DIR"
  [[ -n ${S_START[$T_ID]:-} ]] || S_START[$T_ID]=$(date +%s)
  STEP=${S_STEP[$T_ID]:-0}
}
set_status() { S_STATUS[$T_ID]=$1; [[ -n ${2:-} ]] && S_NOTE[$T_ID]="${S_NOTE[$T_ID]:+${S_NOTE[$T_ID]} | }$2"; return 0; }
note()   { S_NOTE[$T_ID]="${S_NOTE[$T_ID]:+${S_NOTE[$T_ID]} | }$*"; }
skip()   { set_status SKIP "$*"; }
limite() { set_status LIMITE "$*"; }          # limite noto: va nel verbale come limite, non come FAIL
registrato() { set_status REGISTRATO "$*"; }  # baseline di prestazioni acquisita
info()   { echo "INFO|$*" >>"$T_DIR/checks"; }

# chk "descrizione" comando...   (OK se il comando restituisce 0)
chk() {
  local d=$1; shift
  if "$@"; then echo "OK|$d" >>"$T_DIR/checks"; return 0
  else echo "KO|$d" >>"$T_DIR/checks"; return 1; fi
}
# controlli sull'ultimo output
last_has() { grep -Eq -- "$1" <<<"$LAST"; }
last_not() { ! grep -Eq -- "$1" <<<"$LAST"; }
last_eval() { LAST="$LAST" bash -c "$1"; }   # espressione bash che usa $LAST
last_rc0() { [[ ${LAST_RC:-1} -eq 0 ]]; }
last_rc()  { [[ ${LAST_RC:-1} -ne 0 ]]; }
# numeri
# FIX: un valore vuoto o non numerico fa fallire il confronto (prima valeva 0)
is_num() { [[ $1 =~ ^-?[0-9]+([.][0-9]+)?$ ]]; }
num_eq() { is_num "$1" && is_num "$2" && awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0==b+0)}'; }
num_ge() { is_num "$1" && is_num "$2" && awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0>=b+0)}'; }
num_le() { is_num "$1" && is_num "$2" && awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0<=b+0)}'; }
num_near() { is_num "$1" && is_num "$2" && awk -v a="$1" -v b="$2" -v t="${3:-0.15}" 'BEGIN{d=a-b; if(d<0)d=-d; exit !(d<=b*t)}'; }

# chk_hw: confronto con le dimensioni dell'hardware reale (CPU, RAM, dischi, capacita', velocita').
# Sul ferro e' un controllo vero; in ambiente lab (VM piccole) viene solo annotato.
chk_hw() {
  if [[ ${ENV_TYPE:-baremetal} == baremetal ]]; then chk "$@"
  else info "[lab, solo informativo] $1"; return 0; fi
}

# metrica numerica da riportare nel verbale
metric() { printf '%s\t%s\t%s\t%s\n' "$T_ID" "$1" "$2" "${3:-}" >>"$RUN_DIR/metrics.tsv"; info "metrica $1 = $2 ${3:-}"; }

# ---------------------------------------------------------------- esecuzione con evidenza
# core: ev_run ETICHETTA DESCRIZIONE comando...
ev_run() {
  local label=$1 desc=$2; shift 2
  STEP=$((STEP+1)); S_STEP[$T_ID]=$STEP
  local f; f=$(printf '%s/%s_%02d_%s.txt' "$T_DIR" "$T_ID" "$STEP" "${label//[^A-Za-z0-9_.-]/_}")
  local t0 t1 rc out err
  out=$(mktemp); err=$(mktemp)
  { echo "# $(date -Is)  eseguito da $(hostname -s)"; echo "# COMANDO: $desc"; echo "# ---"; } >"$f"
  t0=$(date +%s.%N)
  if [[ -n ${EV_TIMEOUT:-} && $(type -t "$1") == file ]]; then timeout "$EV_TIMEOUT" "$@" >"$out" 2>"$err"; else "$@" >"$out" 2>"$err"; fi
  rc=$?
  t1=$(date +%s.%N)
  cat "$out" >>"$f"
  [[ -s $err ]] && { echo "# --- stderr"; cat "$err"; } >>"$f"
  LAST_SECS=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", b-a}')
  echo "# RC: $rc  durata: ${LAST_SECS}s" >>"$f"
  LAST=$(cat "$out"); LAST_ERR=$(cat "$err"); LAST_RC=$rc; LAST_FILE=$f
  rm -f "$out" "$err"
  echo "$f" >>"$T_DIR/files.lst"
  return $rc
}
ev()  { local l=$1; shift; ev_run "$l" "$*" "$@"; }
# evn NODO ETICHETTA "comando shell"  (eseguito sul nodo)
evn() { local n=$1 l=$2; shift 2; ev_run "${l}_$n" "[$n] $*" nx "$n" "$*"; }
# evs ETICHETTA "comando shell"  (in locale, con bash -c)
evs() { local l=$1; shift; ev_run "$l" "$*" bash -c "$*"; }
# openstack con timeout implicito
evo() { local l=$1; shift; ev_run "$l" "openstack $*" openstack "$@"; }
# comando da kolla host (deploy host)
evk() { local l=$1; shift; ev_run "$l" "[$KOLLA_HOST] $*" nx "$KOLLA_HOST" "source $KOLLA_VENV/bin/activate 2>/dev/null; cd $KOLLA_ETC 2>/dev/null; $*"; }
# ceph/rbd/rados (cx = ceph exec)
evc() { local l=$1; shift; ev_run "$l" "ceph-host: $*" cx "$*"; }
# su tutti i nodi: evall ETICHETTA "comando"; riempie OUT_N[nodo] e RC_N[nodo]
declare -A OUT_N=() RC_N=()
evall() {
  local l=$1; shift; local n rc all=""; local worst=0
  for n in "${NODES[@]}"; do
    if evn "$n" "$l" "$*"; then rc=0; else rc=$?; fi
    OUT_N[$n]=$LAST; RC_N[$n]=$rc; (( rc > worst )) && worst=$rc
    all+="== $n ==
$LAST
"
  done
  LAST=$all; return $worst
}
# ripete un comando finche' riesce (o scade il tempo): wait_for TIMEOUT STEP comando...
wait_for() {
  local to=$1 st=$2; shift 2; local t0=$SECONDS
  while ! "$@" >/dev/null 2>&1; do
    (( SECONDS - t0 >= to )) && return 1
    sleep "$st"
  done
  WAITED=$((SECONDS - t0)); return 0
}

## DAVE
# FIX: le opzioni --wait del client openstack (server create/migrate/resize, stack, load balancer, delete)
# non hanno un limite: una risorsa ferma in BUILD o PENDING bloccava l'intero collaudo. Ogni chiamata con
# --wait passa da timeout (OS_WAIT_TIMEOUT, default 900 s): allo scadere il comando esce con codice 124.
# type -P trova il client vero; la funzione vale anche dentro as_member/evm e, con export -f, nei bash -c.
openstack() {
  local a rc
  for a in "$@"; do
    if [[ $a == --wait ]]; then
      timeout "${OS_WAIT_TIMEOUT:-900}" "$(type -P openstack)" "$@"; rc=$?
      (( rc == 124 )) && echo "openstack: nessuna risposta entro ${OS_WAIT_TIMEOUT:-900} s (--wait interrotto)" >&2
      return $rc
    fi
  done
  command openstack "$@"
}
export -f openstack
# FIX (blocco 11): il 21/11 il client usato non aveva il plugin Heat ("stack create ... is not an
# openstack command") e ORC-02/03/04 risultavano FAIL come se Heat non funzionasse.
heat_cli_ok() {   # vero se il client openstack ha i comandi "stack"; altrimenti ERROR esplicito
  if openstack stack list -f value -c ID >/dev/null 2>"${TMPDIR:-/tmp}/heat_cli.$$"; then rm -f "${TMPDIR:-/tmp}/heat_cli.$$"; return 0; fi
  if grep -q 'is not an openstack command' "${TMPDIR:-/tmp}/heat_cli.$$"; then
    set_status ERROR "client openstack senza plugin Heat (python-heatclient): installarlo nel venv del client e rilanciare"
  else
    set_status ERROR "comando 'openstack stack list' non riuscito: $(head -c 200 "${TMPDIR:-/tmp}/heat_cli.$$")"
  fi
  rm -f "${TMPDIR:-/tmp}/heat_cli.$$"; return 1
}
## DAVE
# ---------------------------------------------------------------- accesso ai nodi
# password di MariaDB: letta una volta sola dal nodo di deploy (passwords.yml esiste solo li');
# nei comandi si scrive @@DBPASS@@: viene sostituita solo all'esecuzione e non finisce nelle evidenze
dbpass() {
  [[ -n ${_DBP:-} ]] || _DBP=$(nx_raw "$KOLLA_HOST" "awk '/^database_password:/{print \$2}' /etc/kolla/passwords.yml")
  printf '%s' "$_DBP"
}
nx_raw() {
  # FIX: pipefail, altrimenti "comando | tail" restituisce sempre il codice di tail (0)
  local n=$1; shift; local cmd="set -o pipefail; $*"
  if [[ -n ${SELF:-} && $n == "$SELF" ]]; then
    bash -lc "$cmd"
  else
    ssh "${SSH_OPTS[@]}" "$SSH_USER@$n" "bash -lc $(printf '%q' "$cmd")"
  fi
}
nx() {  # nx NODO "comando"
  local n=$1; shift; local cmd="$*"
  if [[ $cmd == *@@DBPASS@@* ]]; then local p; p=$(dbpass); cmd=${cmd//@@DBPASS@@/$p}; fi
  nx_raw "$n" "$cmd"
}
node_idx() { local i; for i in "${!NODES[@]}"; do [[ ${NODES[$i]} == "$1" ]] && { echo "$i"; return; }; done; echo -1; }
net_ip() { # net_ip PREFISSO INDICE -> 10.0.40.12 (ultimo ottetto = quello dell'IP di management del nodo)
  ## DAVE - con la topologia caricata l'IP del nodo viene da li' (topology.conf: puo' non seguire lo schema)
  if (( ${TOPO_FROM_LIB:-0} )) && declare -F overlay_ip >/dev/null; then
    case "$1" in
      "$NET_MGMT") mgmt_ip "${NODES[$2]}" ;;
      "$NET_OVL")  overlay_ip "${NODES[$2]}" ;;
      "$NET_CPUB") cephpub_ip "${NODES[$2]}" ;;
      "$NET_CCLU") cephclu_ip "${NODES[$2]}" ;;
      *) echo "$1.$(node_octet "${NODES[$2]}")" ;;
    esac
  ## DAVE
  elif (( ${TOPO_FROM_LIB:-0} )); then echo "$1.$(node_octet "${NODES[$2]}")"
  else echo "$1.$((HOST_OCTET_BASE + $2 + 1))"; fi
}
peer_of() { local i; i=$(node_idx "$1"); echo "${NODES[$(( (i+1) % ${#NODES[@]} ))]}"; }
other_node() { # un nodo diverso da quelli indicati (e preferibilmente da SELF e CEPH_HOST)
  local c n skipl=" $* "
  for n in "${NODES[@]}"; do
    [[ $skipl == *" $n "* ]] && continue
    [[ $n == "${SELF:-}" || $n == "$CEPH_HOST" ]] && continue
    echo "$n"; return
  done
  for n in "${NODES[@]}"; do [[ $skipl == *" $n "* ]] || { echo "$n"; return; }; done
}
node_alive() { ssh "${SSH_OPTS[@]}" -o ConnectTimeout=4 "$SSH_USER@$1" true 2>/dev/null; }

# ceph: usa il client locale se funziona, altrimenti cephadm shell sul nodo CEPH_HOST
cx() {
  # FIX: senza limite un MON che non risponde (o cephadm shell bloccato) fermava il collaudo:
  # ogni comando Ceph ha CEPH_CMD_TIMEOUT secondi (default 180), poi esce con codice 124
  local t=${CEPH_CMD_TIMEOUT:-180}
  if [[ $CEPH_MODE == local ]]; then timeout "$t" bash -c "set -o pipefail; $*"
  # FIX: lo stderr del comando (errori di rbd/rados) resta visibile; si scarta solo quello di cephadm
  else nx "$CEPH_HOST" "timeout $t cephadm shell -- bash -c $(printf '%q' "set -o pipefail; { $*; } 2>&1") 2>/dev/null"; fi
}

# ---------------------------------------------------------------- BMC / IPMI
ipmi() { # ipmi NODO azione   (azione: status|on|off|soft|cycle)
  local n=$1 a=$2 i; i=$(node_idx "$n")
  local host=${BMC_HOSTS[$i]:-}
  [[ -n $host && -n ${IPMI_USER:-} && -n ${IPMI_PASS:-} ]] || return 99
  IPMI_PASSWORD="$IPMI_PASS" ipmitool -I lanplus -H "$host" -U "$IPMI_USER" -E chassis power "$a"
}
have_ipmi() { command -v ipmitool >/dev/null 2>&1 && [[ -n ${BMC_HOSTS[0]:-} && -n ${IPMI_USER:-} && -n ${IPMI_PASS:-} ]]; }
redfish() { # redfish NODO percorso
  local n=$1 p=$2 i; i=$(node_idx "$n")
  curl -sk -m 20 -u "$IPMI_USER:$IPMI_PASS" "https://${BMC_HOSTS[$i]}$p"
}

# ---------------------------------------------------------------- operazioni manuali
# manual "istruzioni"   (se --interactive chiede l'esito, altrimenti registra MANUALE)
manual() {
  local instr=$1
  printf '%s\n' "$instr" >"$T_DIR/${T_ID}_istruzioni.txt"
  echo "$T_DIR/${T_ID}_istruzioni.txt" >>"$T_DIR/files.lst"
  if [[ ${INTERACTIVE:-0} -eq 1 && -t 0 ]]; then
    echo; echo "=== $T_ID - ${T_TITLE[$T_ID]:-} (azione manuale) ==="; echo "$instr"; echo
    local r nt
    read -r -p "Esito [p=PASS f=FAIL s=salta, invio=lascia da fare]: " r
    case $r in
      p|P) read -r -p "Nota/evidenza (opzionale): " nt; echo "OK|esito dichiarato dall'operatore: ${nt:-nessuna nota}" >>"$T_DIR/checks"; set_status PASS "manuale, operatore $(whoami)${nt:+: $nt}";;
      f|F) read -r -p "Motivo: " nt; echo "KO|esito dichiarato dall'operatore: ${nt:-nessuna nota}" >>"$T_DIR/checks"; set_status FAIL "manuale: $nt";;
      s|S) set_status SKIP "saltato dall'operatore";;
      *)   set_status MANUALE "azione manuale da eseguire";;
    esac
  else
    set_status MANUALE "azione manuale: vedere ${T_ID}_istruzioni.txt; registrare l'esito con --record"
  fi
}

# ---------------------------------------------------------------- registro risorse e pulizia
res_add() { echo "$1|$2" >>"$RUN_DIR/resources.txt"; }   # tipo|identificativo
# FIX (blocco 16): il 4/12 in lab (run 0955) la pulizia ha lasciato 5 VM, reti, immagini e il progetto
# member. Il registro veniva letto con "tac | while read": la prima voce nodefile lanciava ssh (via nx),
# che leggeva lo standard input e si mangiava tutte le righe successive; il ciclo finiva senza errori.
# Ora: il registro si legge dal descrittore 3 e ogni cancellazione ha stdin da /dev/null; l'esito di
# ogni voce (OK, GIA' ASSENTE, KO con l'errore) va in pulizia.txt; alla fine si cercano le risorse col
# prefisso del run ancora presenti. --cleanup funziona anche su un run gia' chiuso (resources.txt.done).
cleanup_one() {   # cleanup_one TIPO IDENTIFICATIVO
  local t=$1 i=$2 s
    case $t in
      server)   openstack server delete --wait "$i" ;;
      volume)   openstack volume set --state available "$i" 2>/dev/null; openstack volume delete --purge "$i" ;;
      snapshot) openstack volume snapshot delete --force "$i" ;;
      backup)   openstack volume backup delete --force "$i" ;;
      image)    openstack image delete "$i" ;;
      fip)      openstack floating ip delete "$i" ;;
      router)   openstack router unset --external-gateway "$i" 2>/dev/null
                # FIX: -f value non stampa JSON; si legge interfaces_info in JSON
                for s in $(openstack router show "$i" -f json -c interfaces_info 2>/dev/null | python3 -c 'import json,sys
for x in json.load(sys.stdin).get("interfaces_info") or []: print(x.get("subnet_id",""))' 2>/dev/null); do openstack router remove subnet "$i" "$s"; done
                openstack router delete "$i" ;;
      port)     openstack port delete "$i" ;;
      routersub) openstack router remove subnet "${i%%:*}" "${i#*:}" ;;   # interfaccia aggiunta a un router (blocco 18)
      subnet)   openstack subnet delete "$i" ;;
      network)  openstack network delete "$i" ;;
      sg)       openstack security group delete "$i" ;;
      keypair)  openstack keypair delete "$i" ;;
      flavor)   openstack flavor delete "$i" ;;
      stack)    openstack stack delete -y --wait "$i" ;;
      secret)   openstack secret delete "$i" ;;
      sgroup)   openstack server group delete "$i" ;;
      lb)       openstack loadbalancer delete --cascade --wait "$i" ;;
      aggregate) openstack aggregate delete "$i" ;;
      user)     openstack user delete "$i" ;;
      project)  openstack project delete "$i" ;;
      segment)  openstack segment delete "$i" ;;
      vtype)    openstack volume type delete "$i" ;;
      rbd)      cx "rbd rm $i" ;;
      pool)     cx "ceph config set mon mon_allow_pool_delete true; ceph osd pool delete $i $i --yes-i-really-really-mean-it; ceph config set mon mon_allow_pool_delete false" ;;
      nodefile) nx "${i%%:*}" "rm -rf ${i#*:}" ;;
      localfile) rm -rf "$i" ;;
      massprefix) for s in $(openstack server list --name "^$i" -f value -c ID); do openstack server delete "$s"; done ;;
      *) echo "tipo di risorsa sconosciuto: $t"; return 2 ;;
    esac
}
cleanup_rimaste() {   # cleanup_rimaste PREFISSO -> righe "tipo nome" delle risorse ancora presenti
  local pre=$1 l t c k
  local -a q=(
    "server|server list --all-projects|Name" "volume|volume list --all-projects|Name"
    "snapshot|volume snapshot list --all-projects|Name" "backup|volume backup list --all-projects|Name"
    "image|image list|Name" "stack|stack list|Stack Name" "lb|loadbalancer list|name"
    "router|router list|Name" "network|network list|Name" "sg|security group list|Name"
    "keypair|keypair list|Name" "flavor|flavor list --all|Name" "project|project list|Name" "user|user list|Name")
  for l in "${q[@]}"; do
    IFS='|' read -r t c k <<<"$l"
    # shellcheck disable=SC2086
    openstack $c -f value -c "$k" </dev/null 2>/dev/null | grep -F -- "$pre" | sed "s/^/$t /"
  done
}
cleanup_run() {
  local dir=$1 f=$1/resources.txt t i rc out n=0 ko=0 gia=0 rim pre pf=$1/pulizia.txt
  # --cleanup su un run gia' chiuso: si rilegge il registro archiviato (le voci gia' cancellate risultano GIA' ASSENTE)
  [[ -s $f ]] || f=$f.done
  [[ -s $f ]] || return 0
  pre=os-acc-$(basename "$dir" | tr -cd '0-9')
  log "pulizia risorse di prova ($(wc -l <"$f") voci, esito in pulizia.txt)"
  echo "# pulizia del $(date '+%F %T') da $(basename "$f")" >>"$pf"
  while IFS='|' read -r t i <&3; do
    [[ -n $t ]] || continue
    n=$((n+1))
    out=$(cleanup_one "$t" "$i" </dev/null 2>&1); rc=$?
    if (( rc == 0 )); then echo "OK|$t|$i" >>"$pf"
    elif grep -Eqi "no .*(found|exists)|not found|could not be found|does not exist|no such file|404" <<<"$out"; then
      gia=$((gia+1)); echo "GIA' ASSENTE|$t|$i" >>"$pf"
    else ko=$((ko+1)); echo "KO|$t|$i|rc=$rc|$(tr '\n' ' ' <<<"$out" | cut -c1-300)" >>"$pf"; fi
  done 3< <(tac "$f")
  rim=$(cleanup_rimaste "$pre")
  { echo "# risorse con prefisso $pre ancora presenti:"; echo "${rim:-nessuna}"; } >>"$pf"
  [[ $f == *.done ]] || mv "$f" "$f.done"
  log "pulizia: $n voci, $((n-ko-gia)) cancellate, $gia gia' assenti, $ko non riuscite"
  (( ko )) && warn "pulizia: $ko cancellazioni non riuscite (dettagli in $pf)"
  [[ -z $rim ]] || warn "pulizia: risorse del run ancora presenti: $(wc -l <<<"$rim") (elenco in $pf; riprovare con --cleanup $(basename "$dir"))"
  return 0
}

# ---------------------------------------------------------------- fixture OpenStack
FX_NET=""; FX_NETID=""; FX_SUB=""; FX_KEY=""; FX_SG=""; FX_IMG=""; FX_IMGUSER=""
declare -A KEY_ON_HOST=()

os_ok() { openstack token issue -f value -c id >/dev/null 2>&1; }

fx_image() {   # immagine di prova (cirros): usa quella presente o la carica
  [[ -n $FX_IMG ]] && return 0
  if openstack image show "$IMAGE_NAME" >/dev/null 2>&1; then FX_IMG=$IMAGE_NAME; FX_IMGUSER=$IMAGE_USER; return 0; fi
  local f=$CIRROS_IMG
  if [[ -z $f || ! -r $f ]]; then
    f=$RUN_DIR/cirros.img
    curl -sfL -m 120 -o "$f" "$CIRROS_URL" || { LAST="immagine cirros non disponibile (impostare CIRROS_IMG)"; return 1; }
  fi
  openstack image create --disk-format qcow2 --container-format bare --public --file "$f" "$IMAGE_NAME" >/dev/null || return 1
  FX_IMG=$IMAGE_NAME; FX_IMGUSER=$IMAGE_USER; return 0
}
fx_key() {
  [[ -n $FX_KEY ]] && return 0
  [[ -r $RUN_DIR/key ]] || ssh-keygen -q -t ed25519 -N '' -f "$RUN_DIR/key" >/dev/null
  openstack keypair create --public-key "$RUN_DIR/key.pub" "$P-key" >/dev/null || return 1
  res_add keypair "$P-key"; FX_KEY=$P-key
}
fx_sg() {
  [[ -n $FX_SG ]] && return 0
  openstack security group create "$P-sg" --description "collaudo" >/dev/null || return 1
  res_add sg "$P-sg"
  openstack security group rule create --ingress --protocol icmp "$P-sg" >/dev/null
  openstack security group rule create --ingress --protocol tcp --dst-port 22 "$P-sg" >/dev/null
  openstack security group rule create --ingress --protocol tcp --dst-port 5001 "$P-sg" >/dev/null
  openstack security group rule create --ingress --protocol udp --dst-port 5001 "$P-sg" >/dev/null
  openstack security group rule create --ingress --remote-group "$P-sg" --protocol any "$P-sg" >/dev/null 2>&1
  FX_SG=$P-sg
}
fx_net() {
  [[ -n $FX_NET ]] && return 0
  FX_NETID=$(openstack network create "$P-net" -f value -c id) || return 1
  res_add network "$P-net"
  FX_SUB=$(openstack subnet create --network "$P-net" --subnet-range "$TEST_CIDR" "$P-sub" -f value -c id) || return 1
  res_add subnet "$P-sub"; FX_NET=$P-net
}
fx_all() { fx_image && fx_key && fx_sg && fx_net; }

# vm_up NOME [--flavor F] [--image I] [--host NODO] [--user U] [--vol ID] [altri argomenti openstack]
# Crea la VM, attende ACTIVE; imposta VM_ID. Il risultato e' in LAST.
vm_up() {
  local name=$1; shift
  local flavor=$FLAVOR_TINY img=$FX_IMG user=$FX_IMGUSER host="" net=$FX_NET extra=() pref=0 args=("$@")
  while [[ $# -gt 0 ]]; do
    case $1 in
      --flavor) flavor=$2; shift 2;;
      --image) img=$2; shift 2;;
      --user) user=$2; shift 2;;
      --host) host=$2; shift 2;;
      # FIX (blocco 15): host preferito, non obbligatorio: se la VM va in ERROR su quell'host (per esempio
      # memoria esaurita) la si ricrea lasciando scegliere lo scheduler
      --host-preferito) host=$2; pref=1; shift 2;;
      --net) net=$2; shift 2;;
      *) extra+=("$1"); shift;;
    esac
  done
  local az=(); [[ -n $host ]] && az=(--availability-zone "nova:$host")
  # FIX: due server con lo stesso nome rendono ambigui server show/vm_host/vm_ip ("More than one Server")
  if [[ -n ${VM_ID[$name]:-} ]] || openstack server show "$P-$name" -f value -c id >/dev/null 2>&1; then
    LAST="server $P-$name gia' esistente in questa esecuzione: usare un nome univoco o vm_down"; LAST_RC=1; return 1
  fi
  # FIX: con --host Nova salta i filtri dello scheduler e invia la richiesta al nova-compute di quell'host
  # anche se e' giu': la VM resta in BUILD per sempre. Prima si controlla il compute; se non e' pronto
  # il test risulta ERROR (ambiente non pronto), non FAIL.
  if [[ -n $host ]] && (( pref )) && ! compute_up "$host"; then
    info "VM $name: nova-compute su $host non e' enabled/up; la VM viene creata dove sceglie lo scheduler"
    host=""; az=()
  fi
  if [[ -n $host ]] && ! compute_up "$host"; then
    ev_run "compute_$host" "stato di nova-compute su $host" openstack compute service list --service nova-compute --host "$host"
    [[ -n ${T_ID:-} ]] && set_status ERROR "ambiente non pronto: nova-compute su $host non e' enabled/up (VM $name non creata)"
    LAST="nova-compute su $host non e' enabled/up"; LAST_RC=2; return 2
  fi
  VM_USER[$name]=$user
  # FIX: "server create --wait" non ha timeout: una VM bloccata in BUILD fermava tutto il collaudo.
  # Ora si crea senza --wait e si attende ACTIVE per VM_BUILD_TIMEOUT secondi (ERROR esce subito).
  if ! ev "vm_$name" openstack server create -f value -c id --flavor "$flavor" --image "$img" \
        --network "$net" --key-name "$FX_KEY" --security-group "$FX_SG" "${az[@]}" "${extra[@]}" "$P-$name"; then
    res_add server "$P-$name"; return 1
  fi
  VM_ID[$name]=$(tail -n1 <<<"$LAST"); res_add server "$P-$name"
  if ! wait_for "${VM_BUILD_TIMEOUT:-300}" 5 vm_build_done "$name"; then
    VM_ST="timeout ${VM_BUILD_TIMEOUT:-300} s"
  fi
  if [[ $VM_ST != ACTIVE ]]; then
    ev_run "vm_${name}_stato" "stato di $P-$name dopo la creazione ($VM_ST)" \
      openstack server show "$P-$name" -c status -c OS-EXT-SRV-ATTR:host -c fault -f yaml
    # FIX (blocco 15): il 4/12 in lab il campo fault non e' comparso (solo status ERROR e host null) e il
    # motivo non si vedeva. Si salvano anche gli eventi dell'istanza: per un admin contengono il
    # messaggio e il traceback (per esempio NoValidHost dallo scheduler).
    ev_run "vm_${name}_motivo" "eventi e motivo dell'errore di $P-$name" vm_motivo "$name"
    local mot; mot=$(grep -Eo "No valid host[^.\"']*" <<<"$LAST" | head -n1)
    [[ -n $mot ]] || mot=$(grep -Eo "(Insufficient [^\"']*|[A-Za-z.]+(Error|Exception|Failed): [^\"']{0,120})" <<<"$LAST" | head -n1)
    if (( pref )) && [[ $VM_ST == ERROR ]]; then
      info "VM $name: creazione su $host fallita (${mot:-motivo non disponibile}); nuovo tentativo con l'host scelto dallo scheduler"
      vm_down "$name"
      local a=() i=0
      while (( i < ${#args[@]} )); do
        if [[ ${args[i]} == --host-preferito ]]; then i=$((i+2)); else a+=("${args[i]}"); i=$((i+1)); fi
      done
      vm_up "$name" "${a[@]}"; return
    fi
    LAST="VM $P-$name non ACTIVE: $VM_ST${mot:+ ($mot)}"; LAST_RC=1; return 1
  fi
  LAST=${VM_ID[$name]}; LAST_RC=0; return 0
}
# vm_motivo NOME: fault e azioni dell'istanza con il loro esito (eventi con traceback, visibili da admin)
vm_motivo() {
  local r
  openstack server show "$P-$1" -f json 2>/dev/null | python3 -c 'import json,sys
d=json.load(sys.stdin); f=d.get("fault")
print("fault:", json.dumps(f, ensure_ascii=False) if f else "(assente)")' 2>/dev/null
  for r in $(openstack server event list "$P-$1" -f value -c "Request ID" 2>/dev/null); do
    echo "--- evento $r"
    openstack server event show "$P-$1" "$r" -f json 2>/dev/null | python3 -c 'import json,sys
d=json.load(sys.stdin)
print("azione:", d.get("action"), "| messaggio:", d.get("message"))
for e in d.get("events") or []:
    print("  ", e.get("event"), e.get("result"), (e.get("traceback") or "").strip().splitlines()[-1:] )' 2>/dev/null
  done
  # FIX (blocco 17): in lab il 4/12 (run 1203) fault assente ed eventi "Success" senza traceback, mentre
  # nova-compute aveva PortBindingFailed su tutti e tre i nodi: si cerca l'eccezione nei log dei compute
  local id n e
  id=$(openstack server show "$P-$1" -f value -c id 2>/dev/null)
  [[ -n $id ]] || return 0
  for n in "${COMPUTES[@]}"; do
    e=$(nx "$n" "grep -h '$id' ${NOVA_LOG_DIR:-/var/log/kolla/nova}/nova-compute.log 2>/dev/null | grep ' ERROR ' | grep -Eo '[A-Za-z_.]+(Exception|Error|Failed): .*' | tail -n1" </dev/null 2>/dev/null)
    [[ -n $e ]] && echo "nova-compute $n: $e"
  done
  return 0
}
# vm_build_done NOME: 0 quando la VM e' ACTIVE o ERROR (stato in VM_ST), 1 mentre e' in BUILD
vm_build_done() { VM_ST=$(openstack server show "$P-$1" -f value -c status 2>/dev/null); [[ $VM_ST == ACTIVE || $VM_ST == ERROR ]]; }
declare -A VM_ID=() VM_USER=() VM_IPC=() VM_HOSTC=()
vm_ip()   { local n=$1; [[ -n ${VM_IPC[$n]:-} ]] || VM_IPC[$n]=$(openstack server show "$P-$n" -f value -c addresses | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n1); echo "${VM_IPC[$n]}"; }
vm_host() { openstack server show "$P-$1" -f value -c OS-EXT-SRV-ATTR:host; }
vm_status() { openstack server show "$P-$1" -f value -c status; }
vm_down() { openstack server delete --wait "$P-$1" >/dev/null 2>&1; unset 'VM_IPC[$1]' 'VM_ID[$1]'; }
# esecuzione dentro la VM, dal namespace ovnmeta dell'hypervisor che la ospita
vm_exec() {  # vm_exec NOME "comando"  [rete-id]
  local n=$1 cmd=$2 netid=${3:-$FX_NETID} h ip u
  # FIX: vm_ip chiamata in $(...) riempiva la cache in una subshell, quindi la cache non serviva mai
  h=$(vm_host "$n"); vm_ip "$n" >/dev/null; ip=${VM_IPC[$n]:-}; u=${VM_USER[$n]:-$FX_IMGUSER}
  [[ -n $h && -n $ip ]] || return 3
  if [[ -z ${KEY_ON_HOST[$h]:-} ]]; then
    if [[ -n ${SELF:-} && $h == "$SELF" ]]; then cp "$RUN_DIR/key" "/tmp/$P-key"
    else scp "${SSH_OPTS[@]}" -q "$RUN_DIR/key" "$SSH_USER@$h:/tmp/$P-key"; fi
    nx "$h" "chmod 600 /tmp/$P-key"; res_add nodefile "$h:/tmp/$P-key"; KEY_ON_HOST[$h]=1
  fi
  nx "$h" "ip netns exec ovnmeta-$netid ssh -i /tmp/$P-key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=6 -o BatchMode=yes -o LogLevel=ERROR $u@$ip $(printf '%q' "$cmd")"
}
vm_ping_from_ns() { # ping dal namespace ovnmeta (senza ssh) verso l'IP di una VM
  local h=$1 ip=$2 netid=${3:-$FX_NETID}; shift 3
  nx "$h" "ip netns exec ovnmeta-$netid ping $* $ip"
}
# FIX: attese sullo stato dei volumi invece di sleep fissi (BLK-04, SEC-05, E2E-02, MSK-04)
vol_wait() { local v=$1 want=$2 to=${3:-120}; wait_for "$to" 3 bash -c "[[ \$(openstack volume show '$v' -f value -c status 2>/dev/null) == '$want' ]]"; }
snap_wait() { local v=$1 want=$2 to=${3:-120}; wait_for "$to" 3 bash -c "[[ \$(openstack volume snapshot show '$v' -f value -c status 2>/dev/null) == '$want' ]]"; }
vm_disks() { vm_exec "$1" 'ls /dev/vd? 2>/dev/null' | sort; }
vm_new_disk() { comm -13 <(printf '%s\n' "$2") <(vm_disks "$1") | grep . | head -n1; }   # vm_new_disk NOME "elenco prima"
vm_has_new_disk() { [[ -n $(vm_new_disk "$1" "$2") ]]; }
vm_wait_ssh() { local n=$1 to=${2:-240}; wait_for "$to" 5 vm_exec "$n" true; }
vm_wait_status() { local n=$1 want=$2 to=${3:-300}; wait_for "$to" 3 bash -c "[[ \$(openstack server show '$P-$n' -f value -c status) == '$want' ]]"; }

# ---------------------------------------------------------------- utenti e progetti temporanei
MEMBER_PRJ=""; MEMBER_USER=""; MEMBER_PASS=""
fx_member() {
  [[ -n $MEMBER_USER ]] && return 0
  MEMBER_PASS=$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 20)
  openstack project create "$P-prj" >/dev/null || return 1; res_add project "$P-prj"
  openstack user create --password "$MEMBER_PASS" --project "$P-prj" "$P-member" >/dev/null || return 1; res_add user "$P-member"
  openstack role add --project "$P-prj" --user "$P-member" member >/dev/null || return 1
  MEMBER_PRJ=$P-prj; MEMBER_USER=$P-member
}
as_member() {   # as_member comando openstack ...
  OS_USERNAME=$MEMBER_USER OS_PASSWORD=$MEMBER_PASS OS_PROJECT_NAME=$MEMBER_PRJ \
  OS_PROJECT_ID="" OS_TENANT_ID="" OS_TENANT_NAME="" OS_USER_DOMAIN_NAME=${OS_USER_DOMAIN_NAME:-Default} \
  OS_PROJECT_DOMAIN_NAME=${OS_PROJECT_DOMAIN_NAME:-Default} OS_PROJECT_DOMAIN_ID="" OS_USER_DOMAIN_ID="" \
  "$@"
}
evm() { local l=$1; shift; ev_run "$l" "[come $MEMBER_USER] $*" as_member "$@"; }

# ---------------------------------------------------------------- verifiche di servizio (usate da piu' test)
vip_holder() {
  local n
  for n in "${NODES[@]}"; do
    if nx "$n" "ip -4 -o addr show | grep -q ' $VIP/'" 2>/dev/null; then echo "$n"; return 0; fi
  done; return 1
}
api_ports_ok() {   # ogni porta API risponde sul VIP (qualsiasi codice HTTP != 000)
  local p bad=0 c
  for p in "${API_PORTS[@]}"; do
    c=$(curl -s -o /dev/null -m 6 -w '%{http_code}' "http://$VIP:$p/") || c=000
    [[ $c == 000 ]] && { echo "porta $p: nessuna risposta"; bad=1; } || echo "porta $p: HTTP $c"
  done; return $bad
}
ceph_health_ok() { cx "ceph health" 2>/dev/null | grep -q '^HEALTH_OK'; }
wait_ceph_ok() { wait_for "${1:-600}" 10 ceph_health_ok; }
wait_node_up() { wait_for "${2:-900}" 10 node_alive "$1"; }
wait_node_down() { wait_for "${2:-180}" 3 bash -c "! ssh ${SSH_OPTS[*]} -o ConnectTimeout=3 $SSH_USER@$1 true 2>/dev/null"; }
## DAVE
# ---------------------------------------------------------------- stato dei servizi (controllo iniziale e gate)
# Ogni hc_* stampa righe "OK|descrizione" oppure "KO|descrizione". Il runner le usa all'avvio
# (preflight.txt) e prima dei test intrusivi e degli scenari distruttivi.
HC_DBQ='docker exec mariadb mysql -uroot -p@@DBPASS@@ -N -e'
# hc_parse TIPO: legge il JSON di "compute service list", "volume service list" o "network agent list"
hc_parse() {
  python3 -c 'import json,sys
kind=sys.argv[1]
try: d=json.load(sys.stdin)
except Exception: print("KO|%s: risposta non leggibile" % kind); sys.exit()
g=lambda x,*k: next((x[i] for i in k if i in x), None)
bad=[]; n=0
for x in d:
    if kind=="agenti Neutron":
        name="%s@%s" % (g(x,"Agent Type","agent_type"), g(x,"Host","host"))
        en=g(x,"State","admin_state_up","Admin State Up"); en = en in (True,"UP","True","true",None)
        alive=g(x,"Alive","is_alive","alive"); ok = alive in (True,":-)","True","true")
    else:
        name="%s@%s" % (g(x,"Binary","binary"), g(x,"Host","host"))
        en=(g(x,"Status","status") or "enabled")=="enabled"
        ok=(g(x,"State","state") or "")=="up"
    if not en: continue
    n+=1
    if not ok: bad.append(name)
if not n: print("KO|%s: nessun servizio abilitato trovato" % kind)
elif bad: print("KO|%s: %d su %d giu\x27 (%s)" % (kind,len(bad),n,", ".join(bad)))
else: print("OK|%s: %d su %d up" % (kind,n,n))' "$1"
}
# FIX (blocco 12): un solo errore momentaneo dell'API (il 4/12 su "compute service list") dava
# "KO|servizi Nova: risposta non leggibile" e fermava il collaudo, mentre un attimo dopo il comando
# funzionava; lo stderr veniva scartato e in preflight.txt non restava il motivo. Ora ogni elenco
# viene richiesto fino a HC_RETRY volte a HC_RETRY_WAIT secondi di distanza, e l'errore vero di ogni
# tentativo fallito finisce nell'output come riga INFO| (quindi in preflight.txt e gate_falliti.txt).
hc_os_list() {   # hc_os_list TIPO [--opzionale] ARGOMENTI-OPENSTACK...
  local kind=$1 opt=0 i n=${HC_RETRY:-3} out err rc ultimo=""; shift
  [[ ${1:-} == --opzionale ]] && { opt=1; shift; }
  (( n >= 1 )) || n=1
  err=$(mktemp)
  for (( i = 1; i <= n; i++ )); do
    out=$(openstack "$@" -f json 2>"$err"); rc=$?
    if (( rc == 0 )) && python3 -c 'import json,sys; json.loads(sys.stdin.read())' <<<"$out" 2>/dev/null; then
      (( i > 1 )) && echo "INFO|$kind: risposta valida al tentativo $i di $n"
      rm -f "$err"; hc_parse "$kind" <<<"$out"; return 0
    fi
    # servizio opzionale (Cinder) non installato: nessun controllo, come prima
    if (( opt )) && grep -qiE 'is not an openstack command|endpoint.*not found|EndpointNotFound|no (public )?endpoint' "$err"; then
      rm -f "$err"; return 0
    fi
    ultimo=$( { tr -s '\n\r\t' '   ' <"$err"; [[ -s $err ]] || printf 'codice di uscita %s, output non JSON: %s' "$rc" "$(head -c 200 <<<"$out" | tr -s '\n\r\t' '   ')"; } | head -c 400)
    echo "INFO|$kind, tentativo $i di $n non riuscito (rc=$rc): ${ultimo:-nessun messaggio}"
    (( i < n )) && sleep "${HC_RETRY_WAIT:-5}"
  done
  rm -f "$err"
  echo "KO|$kind: risposta non leggibile dopo $n tentativi (ultimo errore: ${ultimo:-nessun messaggio})"
}
hc_os_services() {
  hc_os_list "servizi Nova" compute service list
  hc_os_list "agenti Neutron" network agent list
  hc_os_list "servizi Cinder" --opzionale volume service list
}
hc_galera() {
  local n out sz st
  for n in "${CONTROLS[@]}"; do
    out=$(nx "$n" "$HC_DBQ \"SHOW STATUS WHERE Variable_name IN ('wsrep_cluster_size','wsrep_local_state_comment')\"" 2>/dev/null)
    sz=$(awk '$1=="wsrep_cluster_size"{print $2}' <<<"$out"); st=$(awk '$1=="wsrep_local_state_comment"{print $2}' <<<"$out")
    if [[ $sz == "${#CONTROLS[@]}" && $st == Synced ]]; then echo "OK|Galera su $n: $sz nodi, Synced"
    else echo "KO|Galera su $n: cluster_size=${sz:-?} (attesi ${#CONTROLS[@]}), stato=${st:-?}"; fi
  done
}
hc_rabbit() {
  local out r p
  out=$(nx "${CONTROLS[0]}" "docker exec rabbitmq rabbitmqctl cluster_status --formatter json" 2>/dev/null)
  r=$(python3 -c 'import json,sys; d=json.load(sys.stdin); print(len(d["running_nodes"]), len(d.get("partitions") or []))' <<<"$out" 2>/dev/null)
  read -r r p <<<"$r"
  if [[ $r == "${#CONTROLS[@]}" && ${p:-0} == 0 ]]; then echo "OK|RabbitMQ: $r nodi in esecuzione, nessuna partizione"
  else echo "KO|RabbitMQ: nodi in esecuzione ${r:-?} (attesi ${#CONTROLS[@]}), partizioni ${p:-?}"; fi
}
# FIX: un nodo RabbitMQ puo' risultare nel cluster senza la copia locale di una coda stream (es. dopo un suo
# fermo le code ricreate restano solo sugli altri nodi): i servizi di quel nodo falliscono con "stream queue
# 'compute_fanout' ... does not have a running replica on the local node" e restano in riconnessione, e le
# richieste che arrivano a quel nodo si fermano. Ogni stream deve avere una copia in linea su ogni nodo; per le
# code quorum una copia mancante riduce solo la ridondanza e viene riportata senza fermare il collaudo.
hc_rabbit_queues() {
  local out res tot nbad det nq
  out=$(nx "${CONTROLS[0]}" "docker exec rabbitmq rabbitmqctl cluster_status --formatter json; echo; docker exec rabbitmq rabbitmqctl list_queues name type members online --formatter json -q" 2>/dev/null)
  res=$(python3 -c '
import json,sys
dec=json.JSONDecoder(); t=sys.stdin.read().strip(); cs,k=dec.raw_decode(t); qs,_=dec.raw_decode(t[k:].strip())
nodes=set(cs["running_nodes"]); short=lambda xs: ",".join(sorted(x.split("@")[-1] for x in xs))
st=[q for q in qs if q.get("type")=="stream"]; bad=[]; qlow=0
for q in qs:
    miss=nodes-(set(q.get("members") or []) & set(q.get("online") or []))
    if q.get("type")=="stream" and miss: bad.append("%s (manca su %s)" % (q["name"], short(miss)))
    elif q.get("type")=="quorum" and miss: qlow+=1
print(len(st), len(bad), qlow, "; ".join(bad[:5]))' <<<"$out" 2>/dev/null)
  read -r tot nbad nq det <<<"$res"
  if [[ -z $tot ]]; then echo "KO|RabbitMQ: elenco delle code non leggibile"
  elif (( nbad == 0 )); then echo "OK|RabbitMQ: $tot code stream con una copia su ogni nodo (code quorum con ridondanza ridotta: $nq)"
  else echo "KO|RabbitMQ: $nbad code stream senza copia su qualche nodo: $det"; fi
}
hc_ceph() {
  [[ ${CEPH_MODE:-none} == none ]] && { echo "KO|Ceph: client non disponibile"; return; }
  local h; h=$(cx "ceph health" 2>/dev/null | tail -n1)
  [[ $h == HEALTH_OK* ]] && echo "OK|Ceph: HEALTH_OK" || echo "KO|Ceph: ${h:-stato non leggibile}"
}
hc_containers() {  # container unhealthy, fermi o in riavvio su ogni nodo (PREFLIGHT_IGNORE: regex di nomi da ignorare)
  local n out bad
  for n in "${NODES[@]}"; do
    out=$(nx "$n" "docker ps -a --format '{{.Names}}|{{.Status}}'" 2>/dev/null) || { echo "KO|container su $n: docker non interrogabile"; continue; }
    bad=$(awk -F'|' -v ign="${PREFLIGHT_IGNORE:-}" '(ign=="" || $1 !~ ign) && $2 ~ /unhealthy|^Exited|^Restarting|^Dead|^Created/ {printf "%s%s (%s)", (c++?", ":""), $1, $2}' <<<"$out")
    [[ -z $bad ]] && echo "OK|container su $n: $(grep -c . <<<"$out") senza problemi" || echo "KO|container su $n: $bad"
  done
}
hc_all()  { hc_os_services; hc_galera; hc_rabbit; hc_rabbit_queues; hc_ceph; hc_containers; }
hc_gate() { hc_os_services; hc_ceph; }   # versione rapida prima di intrusivi e scenari
compute_up() { openstack compute service list --service nova-compute --host "$1" -f value -c Status -c State 2>/dev/null | grep -q '^enabled up$'; }
## DAVE
galera_size() { nx "$1" "docker exec mariadb mysql -uroot -p@@DBPASS@@ -N -e \"SHOW STATUS LIKE 'wsrep_cluster_size'\" 2>/dev/null" | awk '{print $2}'; }

# pyj 'espressione python su d': legge il JSON in $LAST (stampa il risultato; vuoto se errore)
pyj() {
  LAST_JSON="$LAST" python3 -c 'import json,os,sys
d=json.loads(os.environ["LAST_JSON"])
print(eval(sys.argv[1]))' "$1" 2>/dev/null
}
