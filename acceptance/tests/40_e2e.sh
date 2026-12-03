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
# L4 - Scenari end-to-end (E2E-01..05)

reg E2E-01 L4 mut
# Smoke test East-West: e' la parte "smoke" di 03b_functional_tests_3NODE.sh (stesso pacchetto TEST).
# Gira dall'host di deploy (usa lib_topology.sh del pacchetto DEPLOY e la sua chiave SSH).
t_E2E_01() {
  local s="$HERE/../03b_functional_tests_3NODE.sh" dd="${DEPLOY_DIR:-}"
  [[ -z $dd && -n ${TOPOLOGY_LIB:-} ]] && dd=$(dirname "$TOPOLOGY_LIB")
  if [[ ! -r $s ]]; then skip "03b_functional_tests_3NODE.sh non trovato accanto a acceptance/ (pacchetto TEST incompleto)"; return; fi
  if [[ -z $dd || ! -r $dd/lib_topology.sh ]]; then skip "pacchetto DEPLOY non trovato (impostare DEPLOY_DIR)"; return; fi
  if [[ $(id -u) -ne 0 ]]; then skip "serve root (il 03b usa la chiave SSH di deploy): lanciare il collaudo come root dall'host di deploy"; return; fi
  EV_TIMEOUT=1800 ev_run smoke "bash 03b_functional_tests_3NODE.sh (smoke test East-West + volume Ceph)" env DEPLOY_DIR="$dd" LAB_MODE="${LAB_MODE:-0}" LAB_KVM="${LAB_KVM:-${LAB_MODE:-0}}" bash "$s" </dev/null
  chk "script terminato (exit 0)" last_rc0
  chk "ping East-West tra VM riuscito (OS_EASTWEST_OK)" last_has 'Ping VM->VM riuscito'
  # il 03b lascia le sue risorse di prova: le togliamo a fine collaudo
  res_add volume os-vol; res_add server os-target; res_add server os-probe
}

reg E2E-02 L4 mut
t_E2E_02() {
  local net sub rt vm vol snap left
  fx_member || { set_status ERROR "progetto/utente di prova non creabili"; return; }
  fx_image || { set_status ERROR "immagine non disponibile"; return; }
  # FIX: risorse con il prefisso del collaudo e registrate per ID (la pulizia gira come admin e per nome
  # non le troverebbe nel progetto member); attese sullo stato al posto di sleep fissi
  local t=$P-t
  evm rete openstack network create -f value -c id "$t-net"; net=$LAST; res_add network "$net"
  chk "rete creata dal tenant" last_rc0
  evm subnet openstack subnet create --network "$net" --subnet-range 172.31.5.0/24 -f value -c id "$t-sub"; sub=$LAST; res_add subnet "$sub"
  evm router openstack router create -f value -c id "$t-rt"; rt=$LAST; res_add router "$rt"
  evm collega openstack router add subnet "$rt" "$sub"
  evm sg openstack security group create -f value -c id "$t-sg"; res_add sg "$LAST"
  evm sgr openstack security group rule create --ingress --protocol icmp "$t-sg"
  evm sgr22 openstack security group rule create --ingress --protocol tcp --dst-port 22 "$t-sg"
  evm key openstack keypair create --public-key "$RUN_DIR/key.pub" "$t-key" 2>/dev/null || { fx_key; }
  evm vm openstack server create --wait --flavor "$FLAVOR_TINY" --image "$FX_IMG" --network "$net" --security-group "$t-sg" --key-name "$t-key" -f value -c id "$t-vm"; vm=$(tail -n1 <<<"$LAST")
  chk "VM creata dal tenant" last_rc0
  [[ -n $vm ]] && res_add server "$vm"
  evm stato openstack server show "$t-vm" -f value -c status
  chk "VM ACTIVE" test "$LAST" == ACTIVE
  evm vol openstack volume create --size 1 -f value -c id "$t-vol"; vol=$LAST; res_add volume "$vol"
  chk "volume available" e2e_member_wait volume "$vol" available 60
  evm att openstack server add volume "$t-vm" "$vol"
  # FIX: se il collegamento falliva, lo scollegamento veniva rifiutato (400) ma il volume era comunque
  # "available" e il controllo risultava OK. Ora si scollega solo un volume collegato e conta l'esito del comando.
  if chk "volume collegato (in-use)" e2e_member_wait volume "$vol" in-use 60; then
    evm det openstack server remove volume "$t-vm" "$vol"
    chk "richiesta di scollegamento accettata" last_rc0
    chk "volume scollegato (available)" e2e_member_wait volume "$vol" available 90
  else
    info "scollegamento non provato: il volume non risulta collegato"
  fi
  evm snap openstack volume snapshot create --volume "$vol" -f value -c id "$t-snap"; snap=$LAST; res_add snapshot "$snap"
  chk "snapshot available" e2e_member_wait "volume snapshot" "$snap" available 120
  evm d1 openstack volume snapshot delete "$snap"
  e2e_member_gone "volume snapshot" "$snap" 120
  evm d2 openstack server delete --wait "$t-vm"
  evm d3 openstack volume delete "$vol"
  e2e_member_gone volume "$vol" 120
  evm d4 openstack router remove subnet "$rt" "$sub"; evm d5 openstack router delete "$rt"
  evm d6 openstack network delete "$net"; evm d7 openstack keypair delete "$t-key"; evm d8 openstack security group delete "$t-sg"
  # FIX: il progetto member e' condiviso con altri test (es. q1/q2 di IAM-05): contano solo le risorse
  # di questo scenario, con il prefisso $t-
  evm resto openstack server list -f value -c Name
  chk "nessuna VM residua dello scenario" bash -c '! grep -q "^$1-" <<<"$2"' _ "$t" "$LAST"
  evm resto2 openstack volume list -f value -c Name
  chk "nessun volume residuo dello scenario" bash -c '! grep -q "^$1-" <<<"$2"' _ "$t" "$LAST"
}
e2e_member_wait() {  # e2e_member_wait "volume"|"volume snapshot" ID STATO TIMEOUT (come utente member)
  local kind=$1 id=$2 want=$3 to=$4
  wait_for "$to" 3 bash -c "[[ \$(OS_USERNAME='$MEMBER_USER' OS_PASSWORD='$MEMBER_PASS' OS_PROJECT_NAME='$MEMBER_PRJ' OS_PROJECT_ID= OS_TENANT_ID= OS_TENANT_NAME= OS_USER_DOMAIN_NAME=\${OS_USER_DOMAIN_NAME:-Default} OS_PROJECT_DOMAIN_NAME=\${OS_PROJECT_DOMAIN_NAME:-Default} OS_PROJECT_DOMAIN_ID= OS_USER_DOMAIN_ID= openstack $kind show '$id' -f value -c status 2>/dev/null) == '$want' ]]"
}
e2e_member_gone() {
  local kind=$1 id=$2 to=$3
  wait_for "$to" 3 bash -c "! OS_USERNAME='$MEMBER_USER' OS_PASSWORD='$MEMBER_PASS' OS_PROJECT_NAME='$MEMBER_PRJ' OS_PROJECT_ID= OS_TENANT_ID= OS_TENANT_NAME= OS_USER_DOMAIN_NAME=\${OS_USER_DOMAIN_NAME:-Default} OS_PROJECT_DOMAIN_NAME=\${OS_PROJECT_DOMAIN_NAME:-Default} OS_PROJECT_DOMAIN_ID= OS_USER_DOMAIN_ID= openstack $kind show '$id' >/dev/null 2>&1"
}

reg E2E-03 L4 mut
t_E2E_03() {
  heat_cli_ok || return
  fx_member || { set_status ERROR "progetto/utente di prova non creabili"; return; }
  fx_image || { set_status ERROR "immagine non disponibile"; return; }
  heat_tpl "$RUN_DIR/e2e3.yaml" ""
  evm crea openstack stack create --wait -t "$RUN_DIR/e2e3.yaml" --parameter "image=$FX_IMG" --parameter "flavor=$FLAVOR_TINY" s-e2e
  evm stato openstack stack show s-e2e -f value -c stack_status
  chk "CREATE_COMPLETE" test "$LAST" == CREATE_COMPLETE
  evm risorse openstack stack resource list s-e2e -f value -c resource_status
  chk "tutte le risorse in CREATE_COMPLETE" last_not 'FAILED|IN_PROGRESS'
  evm cancella openstack stack delete -y --wait s-e2e
  evm elenco openstack stack list -f value -c "Stack Name"
  chk "stack rimosso" last_not 's-e2e'
  evm reti openstack network list -f value -c Name
  chk "nessuna rete residua del template" last_not "$P-hnet"
}

reg E2E-04 L4 mut heavy
t_E2E_04() {
  local n=${E2E4_VMS:-15} nearfull used
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  mass_create e4 "$FLAVOR_MEDIUM" "$n" 5
  info "VM create: $MASS_TOTAL, ACTIVE: $MASS_ACTIVE, ERROR: $MASS_ERR"
  # FIX: le VM in ERROR non lasciavano traccia del motivo: si registra il fault di ognuna
  if (( MASS_ACTIVE < n )); then
    ev_run fault "fault delle VM non ACTIVE" bash -c "openstack server list -f value -c ID -c Name -c Status | awk '\$2 ~ /^$P-e4/ && \$3 != \"ACTIVE\"{print \$1}' | while read -r i; do openstack server show \"\$i\" -f value -c name -c status -c fault; done"
  fi
  # FIX: la capacita' di riferimento (E2E4_VMS) e' quella dell'hardware reale: in lab, con VM piccole,
  # il risultato e' un'annotazione e non un FAIL (come gli altri confronti con l'hardware)
  if [[ ${ENV_TYPE:-baremetal} == baremetal ]]; then chk "tutte le $n VM ACTIVE" test "$MASS_ACTIVE" -eq "$n"
  else info "[lab, solo informativo] VM ACTIVE $MASS_ACTIVE su $n richieste (capacita' del lab)"; fi
  evc ceph_df "ceph df -f json"
  evc ceph_osd "ceph osd dump | grep -E 'nearfull_ratio|backfillfull_ratio|full_ratio'"
  nearfull=$(grep -Eo 'nearfull_ratio [0-9.]+' <<<"$LAST" | awk '{print $2}')
  evc ceph_df "ceph df -f json"
  used=$(pyj "d['stats']['total_used_raw_ratio']")
  metric "ceph_raw_used_ratio" "${used:-?}" ""
  chk "utilizzo raw ${used:-?} sotto nearfull ${nearfull:-0.85}" awk -v u="${used:-1}" -v n="${nearfull:-0.85}" 'BEGIN{exit !(u<n)}'
  evc salute "ceph health"
  chk "Ceph senza allarmi di spazio" last_not 'nearfull|full'
  mass_delete e4
}

reg E2E-05 L4 mut heavy
# compute con meno di E2E5_MIN_FREE_MB di MemAvailable: stampa "nodo (N MB)" per ciascuno, niente se tutto ok
e2e5_low_mem() {
  local n m
  for n in "${COMPUTES[@]}"; do
    m=$(nx "$n" "awk '/^MemAvailable:/{print int(\$2/1024)}' /proc/meminfo" 2>/dev/null)
    [[ $m =~ ^[0-9]+$ ]] && (( m < ${E2E5_MIN_FREE_MB:-3072} )) && printf '%s (%s MB) ' "$n" "$m"
  done
  return 0
}
t_E2E_05() {
  local f max=${E2E5_MAX_VMS:-60} made rej stuck err exp disk usable_gb low
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  # FIX: in laboratorio i compute sono VM con poca RAM che ospitano anche controller e Ceph; Nova assegna
  # piu' RAM di quella fisica (ram_allocation_ratio) e riempire i nodi portava all'OOM (1 dicembre: uccisi
  # RabbitMQ e l'avvio dell'OSD su node01). In lab: tetto E2E5_MAX_VMS_LAB e arresto quando un compute
  # scende sotto E2E5_MIN_FREE_MB di memoria disponibile. Su bare metal il test resta invariato.
  if [[ ${ENV_TYPE:-baremetal} == lab ]]; then
    max=${E2E5_MAX_VMS_LAB:-10}
    info "[lab] al massimo $max VM per flavor; arresto se un compute scende sotto ${E2E5_MIN_FREE_MB:-3072} MB disponibili"
  fi
  usable_gb=$(awk -v t="$EXP_USABLE_TB" 'BEGIN{printf "%d", t*1000}')
  for f in "$FLAVOR_TINY" "$FLAVOR_SMALL" "$FLAVOR_MEDIUM" "$FLAVOR_LARGE"; do
    made=0; rej=""; stuck=""
    disk=$(openstack flavor show "$f" -f value -c disk)
    exp=$(( disk > 0 ? usable_gb / disk : max ))
    res_add massprefix "$P-lim-$f"
    # FIX: "server create --wait" non ha timeout: una VM ferma in BUILD (es. nova-compute di un nodo giu')
    # bloccava il collaudo, e il rifiuto registrato era solo "Error creating server: <nome>", senza fault.
    # Ora: creazione senza --wait e attesa di ACTIVE per VM_BUILD_TIMEOUT secondi.
    #  - errore del comando (quota, policy)       -> rifiuto esplicito "API"
    #  - VM in ERROR con fault (es. No valid host) -> rifiuto esplicito "scheduler" (capacita' esaurita)
    #  - VM ancora in BUILD allo scadere          -> NON e' un rifiuto: anomalia, controllo KO
    low=""
    while (( made < max )); do
      if [[ ${ENV_TYPE:-baremetal} == lab ]] && low=$(e2e5_low_mem) && [[ -n $low ]]; then break; fi
      if ! openstack server create --flavor "$f" --image "$FX_IMG" --network "$FX_NET" --key-name "$FX_KEY" --security-group "$FX_SG" "$P-lim-$f-$made" >"$RUN_DIR/lim.out" 2>&1; then
        rej="API: $(tr '\n' ' ' <"$RUN_DIR/lim.out" | cut -c1-300)"; break
      fi
      if ! wait_for "${VM_BUILD_TIMEOUT:-300}" 5 vm_build_done "lim-$f-$made"; then
        stuck="$P-lim-$f-$made ancora in ${VM_ST:-BUILD} dopo ${VM_BUILD_TIMEOUT:-300} s"
        openstack server show "$P-lim-$f-$made" -c status -c OS-EXT-SRV-ATTR:host -c fault -f yaml >>"$T_DIR/limiti.txt" 2>&1
        break
      fi
      if [[ $VM_ST == ERROR ]]; then
        rej="scheduler: $(openstack server show "$P-lim-$f-$made" -f value -c fault 2>/dev/null | tr '\n' ' ' | cut -c1-300)"; break
      fi
      made=$((made+1))
    done
    echo "flavor=$f disco=${disk}GB create=$made attese_dal_disco=$exp rifiuto='${rej:-nessuno}' bloccata='${stuck:-no}' memoria_bassa='${low:-no}'" >>"$T_DIR/limiti.txt"
    info "flavor $f: $made VM create (attese dal calcolo sul disco: $exp)"
    metric "max_vm_$f" "$made" ""
    if [[ -n $low ]]; then note "[$f] fermato dopo $made VM: memoria disponibile sotto soglia su $low (limite del laboratorio, non della piattaforma)"
    elif [[ -n $stuck ]]; then chk "[$f] ogni richiesta finisce ACTIVE o rifiutata entro ${VM_BUILD_TIMEOUT:-300} s ($stuck)" false
    elif [[ -n $rej ]]; then chk "[$f] richiesta oltre il limite rifiutata con errore esplicito ($rej)" bash -c '[[ $1 == API:* ]] || grep -qiE "valid host|quota|insufficient|exceed" <<<"$1"' _ "$rej"
    else note "[$f] tetto di sicurezza di $max VM raggiunto senza rifiuto"; fi
    # FIX: la VM rifiutata ($P-lim-$f-$made) resta in ERROR e non e' una "VM esistente"
    err=$(openstack server list -f value -c Name -c Status | grep "$P-lim-$f-" | grep -v "^$P-lim-$f-$made " | grep -c ERROR)
    chk "[$f] le VM esistenti restano ACTIVE" test "$err" -eq 0
    mass_delete "lim-$f"
  done
  echo "$T_DIR/limiti.txt" >>"$T_DIR/files.lst"
}
