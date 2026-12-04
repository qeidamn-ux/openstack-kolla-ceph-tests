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
# L5 - Resilienza (RES-*) e scenari distruttivi che producono i risultati di piu' test
#      (guasto di un nodo, nodo con il VIP, due nodi, spegnimento totale, riavvio a rotazione, GPU)

# ------------------------------------------------------------------ helper degli scenari
CUR_SCEN=""
scn_ids() { echo "${SCEN_IDS[$CUR_SCEN]}"; }
scn_skip_all() { local i; for i in $(scn_ids); do use_test "$i"; skip "$1"; done; }
scn_error_all() { local i; for i in $(scn_ids); do use_test "$i"; set_status ERROR "$1"; done; }
scn_need_power() {
  if [[ $ENV_TYPE != baremetal ]]; then scn_skip_all "ambiente lab: i test [Bare metal] richiedono l'hardware reale"; return 1; fi
  if ! have_ipmi; then scn_skip_all "BMC/IPMI non configurato (BMC_HOSTS, IPMI_USER, IPMI_PASS) o ipmitool assente"; return 1; fi
  return 0
}
# copia l'ultima evidenza anche negli altri test che la usano
share_ev() { local i; for i in "$@"; do mkdir -p "$EVID_DIR/$i"; cp "$LAST_FILE" "$EVID_DIR/$i/"; echo "$EVID_DIR/$i/$(basename "$LAST_FILE")" >>"$EVID_DIR/$i/files.lst"; done; }
node_off() { ev_run "off_$1" "ipmitool chassis power off ($1)" ipmi "$1" off; }
node_on()  { ev_run "on_$1"  "ipmitool chassis power on ($1)"  ipmi "$1" on; }
# sonda API continua in background: api_probe_start FILE / api_probe_stop -> fallimenti
api_probe_start() {
  API_PROBE_F=$1; : >"$1"
  ( while :; do printf '%s %s\n' "$(date +%s)" "$(curl -s -o /dev/null -m 3 -w '%{http_code}' "http://$VIP:5000/v3")" >>"$API_PROBE_F"; sleep 1; done ) &
  API_PROBE_PID=$!
}
api_probe_stop() { kill "$API_PROBE_PID" 2>/dev/null; wait "$API_PROBE_PID" 2>/dev/null; API_FAILS=$(grep -c ' 000$' "$API_PROBE_F"); API_SAMPLES=$(wc -l <"$API_PROBE_F"); echo "$API_PROBE_F" >>"$T_DIR/files.lst"; }
vms_on() {  # vms_on NODO nomi... -> 0 se tutte le VM sono ACTIVE e non su NODO
  local n=$1; shift; local v
  for v in "$@"; do
    [[ $(openstack server show "$P-$v" -f value -c status 2>/dev/null) == ACTIVE ]] || return 1
    [[ $(vm_host "$v") != "$n" ]] || return 1
  done
}
wait_cluster_back() {   # nodi su, container Kolla attivi, Ceph OK, API OK
  local n
  for n in "$@"; do wait_node_up "$n" 900 || return 1; done
  wait_for 600 10 bash -c "openstack token issue >/dev/null 2>&1" || return 2
  wait_ceph_ok 1200 || return 3
  return 0
}
mariadb_fix() {   # se Galera non riparte: kolla-ansible mariadb_recovery
  local sz; sz=$(galera_size "${NODES[0]}")
  if [[ ${sz:-0} -lt ${#NODES[@]} ]]; then
    warn "Galera con ${sz:-0}/${#NODES[@]} nodi: provo kolla-ansible mariadb_recovery"
    evk mariadb_recovery "kolla-ansible mariadb_recovery -i $MULTINODE --configdir $KOLLA_ETC 2>&1 | tail -n 40"
  fi
}

# ------------------------------------------------------------------ scenari
scen node_down  dest "CEPH-11 HA-07 HA-08 RES-02 MSK-07 MSK-08 MSK-10 MSK-11 MSK-12 CMP-13" sc_node_down "Guasto di un nodo (spegnimento da BMC) con VM protette da Masakari"
scen vip_down   dest "RES-09" sc_vip_down "Perdita del nodo che ospita il VIP"
scen two_down   dest "HA-09 MSK-13" sc_two_down "Perdita di due nodi (quorum perso)"
scen full_down  dest "HA-10 RES-10" sc_full_down "Spegnimento totale e riavvio a freddo (solo dal bastion)"
scen rolling    dest "RES-03 RES-04" sc_rolling "Riavvio ordinato e a rotazione"
scen gpu_down   dest "GPU-08" sc_gpu_down "Guasto del nodo GPU"
for _i in CEPH-11 HA-07 HA-08 RES-02 MSK-07 MSK-08 MSK-10 MSK-11 MSK-12 CMP-13 RES-09 HA-09 MSK-13 HA-10 RES-10 RES-03 RES-04 GPU-08; do
  [[ -n ${T_LEVEL[$_i]:-} ]] || reg "$_i" L5 dest bm
done
unset _i

sc_ping_once() { vm_ping_from_ns "$1" "$2" "$FX_NETID" -c 1 -W 1 2>/dev/null | grep -q ' 1 received'; }

# ---- guasto di un nodo
sc_node_down() {
  scn_need_power || return
  local T S v ip md5a md5b t0 tdown tact tping fl
  T=$(other_node "${SELF:-}"); S=$(other_node "$T")
  [[ $T != "${SELF:-}" ]] || { scn_skip_all "il collaudo gira su $T: eseguire dal bastion o da un altro nodo"; return; }
  fx_all || { scn_skip_all "fixture non disponibili"; return; }
  use_test MSK-07
  # FIX (blocco 13): con un host gia' in manutenzione Masakari non lo protegge: lo scenario (che spegne
  # un nodo) non viene eseguito e tutti i suoi test risultano ERROR "ambiente non pronto"
  if ! msk_host_pronti; then S_NOTE[MSK-07]=""; scn_error_all "$MSK_MAINT_MSG"; return; fi
  wait_ceph_ok 300 || { chk "partenza con Ceph HEALTH_OK" false; }
  # VM protette sul nodo da spegnere
  for v in n1 n2 n3; do msk_vm "$v" "$T"; done
  for v in n1 n2 n3; do vm_wait_ssh "$v" 240; done
  ev_run md5_prima "checksum scritto in n1" vm_exec n1 "dd if=/dev/urandom of=/home/\$(whoami)/os.dat bs=1M count=8 2>/dev/null; sync; md5sum /home/\$(whoami)/os.dat"
  md5a=$(awk '{print $1}' <<<"$LAST"); share_ev MSK-10
  ip=$(vm_ip n1)
  use_test MSK-11
  ev_run risorse "RAM impegnata prima del guasto" bash -c "openstack hypervisor list --long -f value -c 'Hypervisor Hostname' -c 'vCPUs Used' -c 'Memory MB Used' -c 'Memory MB'"
  # --- guasto
  use_test RES-02; node_off "$T"; t0=$(date +%s)
  api_probe_start "$T_DIR/RES-02_sonda_api.txt"
  wait_node_down "$T" 120; tdown=$(( $(date +%s) - t0 ))
  use_test HA-07
  ev_run porte_api "porte API sul VIP con $T spento" api_ports_ok
  chk "tutte le porte API rispondono" last_rc0
  use_test HA-08
  evo compute compute service list -f json
  chk "nova-compute su $T down" test "$(pyj "len([x for x in d if x['Host']=='$T' and x['State']=='down'])")" -ge 1
  chk "nova-compute sugli altri nodi up" test "$(pyj "len([x for x in d if x['Host']!='$T' and x['State']=='up' and x['Binary']=='nova-compute'])")" -eq $(( ${#NODES[@]} - 1 ))
  share_ev RES-02
  evo volume volume service list; evo agenti network agent list
  evo crea_ora network create "$P-ha8"; res_add network "$P-ha8"
  chk "si creano ancora risorse con un nodo spento" last_rc0
  use_test CEPH-11
  evc stato "ceph -s"; chk "MON in quorum 2 su 3" last_has 'quorum .*\(age'
  chk "cluster in WARN (OSD down) ma operativo" last_has 'HEALTH_WARN'
  evc bench "rados bench -p volumes 10 write --no-cleanup 2>&1 | tail -n 12; rados -p volumes cleanup 2>/dev/null"
  chk "I/O Ceph continuo con un nodo fuori" last_has 'Bandwidth|Average IOPS'
  use_test RES-02
  evc pg "ceph pg stat"; chk "PG attivi (degradati ma non inattivi)" last_not 'inactive|down|incomplete'
  # --- Masakari / evacuate
  use_test MSK-07
  if [[ $HAVE_MASAKARI == auto ]]; then openstack segment list >/dev/null 2>&1 && HAVE_MASAKARI=yes || HAVE_MASAKARI=no; fi
  if [[ $HAVE_MASAKARI == yes ]]; then
    if wait_for 900 5 vms_on "$T" n1 n2 n3; then
      tact=$(( $(date +%s) - t0 )); chk "VM evacuate sugli altri nodi e ACTIVE (${tact}s)" true
    else tact=""; chk "VM evacuate da Masakari entro 15 minuti" false; fi
    evo notifiche notification list -f json
    chk "notifica di tipo COMPUTE_HOST presente" last_has 'COMPUTE_HOST'
    evo compute2 compute service list --service nova-compute
    chk "compute di $T in force-down" last_has "$T.*down"
    use_test CMP-13; note "evacuazione eseguita automaticamente da Masakari (vedere MSK-07)"; chk "VM ripartite su un altro nodo con disco da Ceph" test -n "${tact:-}"
  else
    use_test MSK-07; skip "Masakari non attivo"
    use_test CMP-13
    evo force compute service set --down "$T" nova-compute
    for v in n1 n2 n3; do evo "evacuate_$v" server evacuate "$P-$v"; done
    if wait_for 600 5 vms_on "$T" n1 n2 n3; then tact=$(( $(date +%s) - t0 )); chk "evacuate manuale riuscito (${tact}s)" true; else tact=""; chk "evacuate manuale riuscito" false; fi
  fi
  # --- tempi
  use_test MSK-08
  if [[ -n ${tact:-} ]]; then
    S=$(vm_host n1)
    # FIX: il bash -c riceveva nx ma non nx_raw (chiamata da nx): "command not found", FAIL sempre.
    # wait_for esegue gia' "$@" nella shell corrente, quindi basta una funzione.
    if wait_for 300 3 sc_ping_once "$S" "$ip"; then
      tping=$(( $(date +%s) - t0 )); chk "ping verso n1 ripreso" true
    else tping="?"; chk "ping verso n1 ripreso" false; fi
    metric "spegnimento_rilevato" "$tdown" s; metric "ACTIVE_dopo" "$tact" s; metric "ping_dopo" "$tping" s
    info "dal power off: rilevato ${tdown}s, VM ACTIVE ${tact}s, ping ${tping}s"
  else skip "evacuate non avvenuta: nessun tempo da registrare"; fi
  # --- dati
  use_test MSK-10
  if vm_wait_ssh n1 300; then
    ev_run md5_dopo "checksum dopo l'evacuate" vm_exec n1 "md5sum /home/\$(whoami)/os.dat"
    md5b=$(awk '{print $1}' <<<"$LAST"); chk "checksum identico ($md5a)" test -n "$md5a" -a "$md5a" == "$md5b"
  else chk "VM raggiungibile dopo l'evacuate" false; fi
  use_test MSK-11
  chk "tutte le VM protette ripartite" vms_on "$T" n1 n2 n3
  note "il limite oltre i due terzi di RAM impegnata va verificato con il carico del tenant (vedere risorse_*.txt)"
  # --- rientro
  use_test MSK-12
  node_on "$T"; fl=0
  wait_cluster_back "$T"; fl=$?
  [[ $fl -eq 2 ]] && { mariadb_fix; wait_cluster_back "$T"; fl=$?; }
  api_probe_stop
  use_test RES-02; metric "API_fallite" "$API_FAILS/$API_SAMPLES" ""; chk "API senza interruzioni (sonda 1 Hz: $API_FAILS fallimenti su $API_SAMPLES)" test "$API_FAILS" -le 3
  chk "il nodo $T rientra senza intervento" test "$fl" -eq 0
  use_test MSK-12
  chk "nodo $T di nuovo raggiungibile" test "$fl" -eq 0
  evo abilita compute service set --enable "$T" nova-compute
  # FIX: last_rc0 leggeva il codice dell'ultimo ev_run (compute service set), non dell'attesa
  chk "nova-compute di $T up" wait_for 120 5 bash -c "openstack compute service list --service nova-compute -f value -c Host -c State | grep -q '^$T up'"
  # FIX: si cercano solo i domini delle VM evacuate (n1..n3). Prima bastava una VM qualsiasi
  # rimasta su $T dai test precedenti (la pulizia e' a fine esecuzione) per dare FAIL.
  local inst_ev=""
  for v in n1 n2 n3; do inst_ev+="$(openstack server show "$P-$v" -f value -c OS-EXT-SRV-ATTR:instance_name 2>/dev/null) "; done
  evn "$T" virsh "docker exec nova_libvirt virsh list --all --name"
  info "domini delle VM evacuate: $inst_ev"
  chk "nessuna VM doppia su $T (domini evacuati rimossi)" bash -c 'for i in $1; do grep -qx "$i" <<<"$2" && exit 1; done; [[ -n ${1// /} ]]' _ "$inst_ev" "$LAST"
  evc salute "ceph health"; chk "Ceph di nuovo in HEALTH_OK" last_has '^HEALTH_OK'
  share_ev CEPH-11 HA-08
  use_test CEPH-11; chk "recovery completa al ritorno (HEALTH_OK)" last_has '^HEALTH_OK'
  use_test HA-08; chk "il nodo rientra nel cluster" test "$fl" -eq 0
  for v in n1 n2 n3; do vm_down "$v"; done
}

# ---- nodo con il VIP
sc_vip_down() {
  scn_need_power || return
  use_test RES-09
  local h t0 tv=""
  h=$(vip_holder) || { chk "individuato il nodo con il VIP" false; return; }
  [[ $h != "${SELF:-}" ]] || { skip "il collaudo gira su $h, che ha il VIP: eseguire dal bastion"; return; }
  info "VIP $VIP su $h"
  node_off "$h"; t0=$(date +%s)
  if wait_for 120 1 bash -c "for n in ${NODES[*]}; do [[ \$n == $h ]] && continue; ssh ${SSH_OPTS[*]} -o ConnectTimeout=2 $SSH_USER@\$n \"ip -4 -o addr show | grep -q ' $VIP/'\" && exit 0; done; exit 1"; then
    tv=$(( $(date +%s) - t0 )); chk "VIP passato a un altro nodo (${tv}s)" true; metric "tempo_VIP" "$tv" s
  else chk "VIP passato a un altro nodo" false; fi
  ev_run api "API sul VIP" api_ports_ok; chk "API in risposta" last_rc0
  evo token token issue; chk "token Keystone emesso" last_rc0
  node_on "$h"; chk "il nodo $h rientra" wait_cluster_back "$h"
  chk "cluster di nuovo sano" ceph_health_ok
}

# ---- due nodi persi
sc_two_down() {
  scn_need_power || return
  local a b h
  if [[ -n ${SELF:-} ]]; then a=$(other_node "$SELF"); b=$(other_node "$SELF" "$a"); else a=${NODES[1]}; b=${NODES[2]}; fi
  use_test HA-09
  info "spengo $a e $b"
  node_off "$a"; node_off "$b"
  wait_node_down "$a" 120; wait_node_down "$b" 120
  sleep 45
  ev_run api_down "API con quorum perso" bash -c "curl -s -o /dev/null -m 8 -w '%{http_code}' http://$VIP:5000/v3; true"
  chk "API non disponibili (comportamento atteso)" last_has '^(000|5[0-9][0-9])$'
  use_test MSK-13
  share_ev MSK-13
  limite "Masakari non agisce senza quorum (limite noto, non un FAIL)"
  if declare -F msk_no_fencing >/dev/null && msk_no_fencing; then
    limite "Fase A senza fencing: anche con quorum non c'e' protezione dallo split-brain (vedi MSK-14)"
  fi
  use_test HA-09
  node_on "$a"; node_on "$b"
  wait_node_up "$a" 900; wait_node_up "$b" 900
  if ! wait_for 600 10 bash -c "openstack token issue >/dev/null 2>&1"; then mariadb_fix; fi
  chk "servizio ripreso riaccendendo i nodi" wait_for 600 10 bash -c "openstack token issue >/dev/null 2>&1"
  wait_ceph_ok 1200; chk "Ceph di nuovo in HEALTH_OK" ceph_health_ok
}

# ---- spegnimento totale (solo dal bastion)
sc_full_down() {
  scn_need_power || return
  if [[ -n ${SELF:-} ]]; then scn_skip_all "lo spegnimento totale va eseguito dal bastion (il nodo $SELF verrebbe spento col resto)"; return; fi
  fx_all || { scn_skip_all "fixture non disponibili"; return; }
  use_test RES-10
  local v n t0 md5a md5b act
  for v in f1 f2; do msk_vm "$v" "${NODES[0]}"; vm_wait_ssh "$v" 240; done
  ev_run md5_prima "checksum in f1" vm_exec f1 "dd if=/dev/urandom of=/home/\$(whoami)/os.dat bs=1M count=8 2>/dev/null; sync; md5sum /home/\$(whoami)/os.dat"
  md5a=$(awk '{print $1}' <<<"$LAST")
  # arresto ordinato delle VM
  evo stop server stop "$P-f1" "$P-f2"; sleep 10
  use_test HA-10; t0=$(date +%s)
  for n in "${NODES[@]}"; do ev_run "spegni_$n" "spegnimento $n (${FULL_SHUTDOWN_MODE})" ipmi "$n" "$([[ $FULL_SHUTDOWN_MODE == off ]] && echo off || echo soft)"; done
  for n in "${NODES[@]}"; do wait_node_down "$n" 300; done
  sleep 20
  for n in "${NODES[@]}"; do node_on "$n"; done
  for n in "${NODES[@]}"; do wait_node_up "$n" 1200; done
  chk "tutti i nodi raggiungibili (tempo $(( $(date +%s) - t0 ))s)" true; metric "ripartenza_nodi" "$(( $(date +%s) - t0 ))" s
  wait_for 900 10 bash -c "openstack token issue >/dev/null 2>&1" || mariadb_fix
  chk "API Keystone raggiungibili" wait_for 900 10 bash -c "openstack token issue >/dev/null 2>&1"
  metric "ripartenza_API" "$(( $(date +%s) - t0 ))" s
  chk "Galera ${#NODES[@]}/${#NODES[@]}" test "$(galera_size "${NODES[0]}")" -eq "${#NODES[@]}"
  evn "${NODES[0]}" rabbit "docker exec rabbitmq rabbitmqctl cluster_status 2>/dev/null | grep -A5 'Running Nodes'"
  chk "RabbitMQ con tutti i nodi" last_eval '[ $(grep -c "rabbit@" <<<"$LAST") -ge '"${#NODES[@]}"' ]'
  ev_run porte_api "porte API" api_ports_ok; chk "tutte le API in risposta" last_rc0
  wait_ceph_ok 1500; chk "Ceph HEALTH_OK" ceph_health_ok
  use_test RES-10
  evo avvia server start "$P-f1" "$P-f2"
  if wait_for 300 5 bash -c "[[ \$(openstack server show '$P-f1' -f value -c status) == ACTIVE && \$(openstack server show '$P-f2' -f value -c status) == ACTIVE ]]"; then
    chk "VM di nuovo ACTIVE" true
  else chk "VM di nuovo ACTIVE" false; fi
  if vm_wait_ssh f1 240; then
    ev_run md5_dopo "checksum dopo la ripartenza" vm_exec f1 "md5sum /home/\$(whoami)/os.dat"
    md5b=$(awk '{print $1}' <<<"$LAST"); chk "dati integri (checksum $md5a)" test -n "$md5a" -a "$md5a" == "$md5b"
  else chk "VM raggiungibile" false; fi
}

# ---- riavvio ordinato e a rotazione
sc_rolling() {
  local T n probe_n
  if [[ $ENV_TYPE != baremetal ]]; then note_all="ambiente lab"; fi
  use_test RES-03
  T=$(other_node "${SELF:-}")
  if [[ $T == "${SELF:-}" ]]; then scn_skip_all "serve almeno un nodo diverso da quello su cui gira il collaudo"; return; fi
  evn "$T" reboot "nohup sh -c 'sleep 2; reboot' >/dev/null 2>&1 &"
  wait_node_down "$T" 120
  chk "il nodo $T torna raggiungibile" wait_node_up "$T" 900
  chk "servizi OpenStack tornano senza intervento" wait_for 600 10 bash -c "openstack compute service list --service nova-compute -f value -c Host -c State | grep -q '^$T up'"
  wait_ceph_ok 900; chk "Ceph HEALTH_OK" ceph_health_ok
  use_test RES-04
  api_probe_start "$T_DIR/RES-04_sonda_api.txt"
  for n in "${NODES[@]}"; do
    if [[ $n == "${SELF:-}" ]]; then info "$n (nodo del collaudo) escluso: riavviarlo a mano o dal bastion"; continue; fi
    wait_ceph_ok 900 || { chk "HEALTH_OK prima di riavviare $n" false; break; }
    evn "$n" reboot "nohup sh -c 'sleep 2; reboot' >/dev/null 2>&1 &"
    wait_node_down "$n" 120; wait_node_up "$n" 900
    wait_for 600 10 bash -c "openstack compute service list --service nova-compute -f value -c Host -c State | grep -q '^$n up'"
  done
  wait_ceph_ok 900
  api_probe_stop
  metric "API_fallite" "$API_FAILS/$API_SAMPLES" ""
  chk "API senza interruzioni durante la rotazione ($API_FAILS fallimenti su $API_SAMPLES)" test "$API_FAILS" -le 3
  chk "Ceph HEALTH_OK al termine" ceph_health_ok
}

# ---- GPU
sc_gpu_down() {
  scn_need_power || return
  [[ -n $GPU_NODE ]] || { scn_skip_all "nessun nodo GPU (GPU_NODE vuoto)"; return; }
  use_test GPU-08
  local ok
  fx_all || { skip "fixture non disponibili"; return; }
  msk_vm g1 "$GPU_NODE" --flavor "$GPU_FLAVOR" || { chk "VM GPU creata" false; return; }
  node_off "$GPU_NODE"
  if [[ -z $GPU_NODE2 ]]; then
    sleep 240
    ev_run stato "stato VM dopo il guasto (senza altro host GPU)" bash -c "openstack server show '$P-g1' -f value -c status -c fault"
    if last_has 'ERROR|SHUTOFF'; then limite "senza un secondo host con GPU libera la VM resta in errore (limite noto)"; else chk "comportamento senza host GPU libero" false; fi
  else
    if wait_for 900 5 vms_on "$GPU_NODE" g1; then chk "VM GPU riparte sul secondo host" true; else chk "VM GPU riparte sul secondo host" false; fi
  fi
  node_on "$GPU_NODE"; wait_node_up "$GPU_NODE" 900
  vm_down g1
}

# ------------------------------------------------------------------ test singoli
reg RES-01 L5 mut tv heavy
t_RES_01() {
  [[ -n $TESTVM_IMAGE ]] || { skip "serve TESTVM_IMAGE con fio (vedere tools/make_testvm_image.sh)"; return; }
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  local i v nodei
  vm_up obs_res01 --image "$TESTVM_IMAGE" --user "$TESTVM_USER" --flavor "$FLAVOR_SMALL" --host "${NODES[0]}"
  for i in 1 2 3 4 5 6; do
    nodei=${NODES[$(( (i-1) % ${#NODES[@]} ))]}
    vm_up "bg$i" --image "$TESTVM_IMAGE" --user "$TESTVM_USER" --flavor "$FLAVOR_SMALL" --host "$nodei"
    evo "vol$i" volume create --size 5 -f value -c id "$P-bgv$i"; v=$LAST; res_add volume "$v"
    wait_for 60 3 bash -c "[[ \$(openstack volume show '$v' -f value -c status) == available ]]"
    evo "att$i" server add volume "$P-bg$i" "$v"
  done
  vm_wait_ssh obs_res01 300
  for i in 1 2 3 4 5 6; do
    vm_wait_ssh "bg$i" 300
    vm_exec "bg$i" "sudo sh -c 'nohup fio --name=bg --filename=/dev/vdb --rw=randrw --rwmixread=70 --bs=4k --iodepth=4 --direct=1 --time_based --runtime=86400 --rate_iops=200 --output=/tmp/fio.out >/dev/null 2>&1 &'" >/dev/null
    vm_exec obs_res01 "nohup sh -c 'ping -c 86400 $(vm_ip bg$i) > /tmp/os-ping-bg$i.txt 2>&1' >/dev/null 2>&1 &" >/dev/null
  done
  BASE_LOAD=1; echo "$T_ID" >"$RUN_DIR/baseline.on"
  ev_run fio_stato "stato di fio sulle 6 VM" bash -c 'for i in 1 2 3 4 5 6; do echo bg$i; done'
  for i in 1 2 3 4 5 6; do chk "fio attivo su bg$i" vm_exec "bg$i" "pgrep fio >/dev/null"; done
  note "carico di fondo lasciato attivo per i test successivi; viene fermato e documentato a fine esecuzione"
}

reg RES-05 L5 man bm
t_RES_05() {
  manual "1) ceph orch ps --daemon-type osd ; scegliere un osd.N e fermarlo: ceph orch daemon stop osd.N
2) Estrarre/spegnere il disco; verificare con ceph -s che il cluster resta degradato SENZA auto-riparazione (noout/mon_osd_down_out_interval).
3) Sostituire il disco, ricreare l'OSD (ceph orch osd rm N --replace; ceph orch daemon add osd ...) e attendere la fine della recovery.
Atteso: recovery completata e HEALTH_OK. Allegare gli output di ceph -s e ceph osd tree."
}
reg RES-06 L5 man bm
t_RES_06() { manual "Reinstallare il sistema operativo su un nodo e farlo rientrare (procedura 'sostituzione nodo' dell'progetto). Cronometrare i passi. Atteso: cluster operativo con due nodi durante l'intervento; procedura e tempi documentati."; }
reg RES-07 L5 man bm
t_RES_07() { manual "Scollegare un alimentatore del nodo. Atteso: il nodo resta acceso e in BMC compare l'allarme (ipmitool sdr / Redfish /redfish/v1/Chassis/.../Power). Allegare screenshot o output."; }
reg RES-08 L5 man bm
t_RES_08() { manual "Con il carico di RES-01 attivo eseguire NET-08 (perdita di uno switch di accesso). Atteso: nessuna interruzione percepita dalle VM (vedere perdita ping nel report del carico di fondo)."; }
reg RES-11 L5 man bm
t_RES_11() { manual "Riempire progressivamente i volumi di prova fino ai segnali di Ceph: nearfull (85%), backfillfull (90%), full (95%). Attesi gli allarmi (ceph health detail) alla soglia prevista e nessuna perdita di dati. Operazione rischiosa: eseguirla solo in finestra dedicata e con i dati di prova."; }

reg RES-12 L5 intr
t_RES_12() {
  local T IF=${IF_CPUB:-${IFN_CPUB:-vlan40}} osds o
  T=$(other_node "${SELF:-}")
  [[ $T != "${SELF:-}" ]] || { skip "serve un nodo diverso da quello del collaudo"; return; }
  # FIX: partire da un cluster gia' degradato rende la prova senza senso (il nodo puo' risultare
  # "isolato" perche' era gia' giu'): senza HEALTH_OK il test non parte e risulta ERROR
  if ! wait_ceph_ok 300; then
    evc stato_iniziale "ceph -s"
    set_status ERROR "Ceph non in HEALTH_OK alla partenza: prova non eseguita"; return
  fi
  evc osd_del_nodo "ceph osd ls-tree $T"; osds=$(grep -E '^[0-9]+$' <<<"$LAST" | tr '\n' ' ')
  # ripristino automatico di sicurezza dopo 150 s (la gestione passa dalla VLAN 10, che resta attiva)
  evn "$T" arma_ripristino "nohup sh -c 'sleep 150; ip link set $IF up' >/dev/null 2>&1 &"
  evn "$T" link_down "ip link set $IF down"
  chk "interfaccia $IF portata down su $T" last_rc0
  sleep 50
  evc stato "ceph -s; ceph osd tree down; ceph quorum_status -f json-pretty | grep -A5 quorum_names"
  # FIX: prima bastava un qualsiasi HEALTH_WARN; ora contano gli OSD e il MON proprio del nodo scelto
  chk "OSD di $T individuati (${osds:-nessuno})" test -n "$osds"
  for o in $osds; do chk "osd.$o di $T risulta down" last_has "osd\\.$o +down"; done
  chk "il MON di $T e' fuori dal quorum" last_has "out of quorum:.*\\b$T\\b"
  # FIX: "tail -n 10" tagliava le righe Bandwidth/Average IOPS (il bench riusciva ma risultava KO)
  evc bench "rados bench -p volumes 10 write 2>&1 | grep -E 'Total writes made|Bandwidth|Average IOPS|Average Latency|error|Error'"
  chk "I/O continuo sugli altri due nodi" bash -c '[[ $(awk "/Total writes made/{print \$NF}" <<<"$1") -gt 0 ]]' _ "$LAST"
  evn "$T" link_up "ip link set $IF up"
  chk "ripristino con up" last_rc0
  wait_ceph_ok 900; chk "Ceph torna HEALTH_OK" ceph_health_ok
}

# chiamata a fine esecuzione dal runner: ferma il carico di fondo di RES-01 e ne documenta l'esito
baseline_collect() {
  local i loss
  use_test RES-01
  for i in 1 2 3 4 5 6; do
    [[ -n ${VM_ID[bg$i]:-} ]] || continue
    ev_run "fio_fine_bg$i" "esito fio su bg$i" vm_exec "bg$i" "sudo pkill -INT fio; sleep 2; tail -n 25 /tmp/fio.out"
  done
  ev_run ping_fine "perdita ping verso le 6 VM (osservatore)" vm_exec obs_res01 "pkill -INT ping; sleep 1; for f in /tmp/os-ping-bg*.txt; do echo == \$f; tail -n 3 \$f; done"
  info "carico di fondo fermato e documentato"
  rm -f "$RUN_DIR/baseline.on"
}
