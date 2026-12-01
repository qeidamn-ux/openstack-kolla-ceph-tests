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
  evm rete openstack network create -f value -c id "t-net"; net=$LAST
  chk "rete creata dal tenant" last_rc0
  evm subnet openstack subnet create --network "$net" --subnet-range 172.31.5.0/24 -f value -c id t-sub; sub=$LAST
  evm router openstack router create -f value -c id t-rt; rt=$LAST
  evm collega openstack router add subnet "$rt" "$sub"
  evm sg openstack security group create t-sg; evm sgr openstack security group rule create --ingress --protocol icmp t-sg
  evm sgr22 openstack security group rule create --ingress --protocol tcp --dst-port 22 t-sg
  evm key openstack keypair create --public-key "$RUN_DIR/key.pub" t-key 2>/dev/null || { fx_key; }
  evm vm openstack server create --wait --flavor "$FLAVOR_TINY" --image "$FX_IMG" --network "$net" --security-group t-sg --key-name t-key -f value -c id t-vm; vm=$LAST
  chk "VM creata dal tenant" last_rc0
  evm stato openstack server show t-vm -f value -c status
  chk "VM ACTIVE" test "$LAST" == ACTIVE
  evm vol openstack volume create --size 1 -f value -c id t-vol; vol=$LAST
  wait_for 60 3 bash -c "[[ \$(OS_USERNAME=$MEMBER_USER OS_PASSWORD=$MEMBER_PASS OS_PROJECT_NAME=$MEMBER_PRJ OS_PROJECT_ID= OS_TENANT_ID= OS_TENANT_NAME= openstack volume show t-vol -f value -c status) == available ]]"
  evm att openstack server add volume t-vm t-vol; sleep 5
  evm statovol openstack volume show t-vol -f value -c status
  chk "volume collegato (in-use)" test "$LAST" == in-use
  evm det openstack server remove volume t-vm t-vol; sleep 5
  evm snap openstack volume snapshot create --volume t-vol t-snap; sleep 10
  evm snapst openstack volume snapshot show t-snap -f value -c status
  chk "snapshot available" test "$LAST" == available
  evm d1 openstack volume snapshot delete t-snap; sleep 8
  evm d2 openstack server delete --wait t-vm
  evm d3 openstack volume delete t-vol; sleep 5
  evm d4 openstack router remove subnet "$rt" "$sub"; evm d5 openstack router delete "$rt"
  evm d6 openstack network delete "$net"; evm d7 openstack keypair delete t-key; evm d8 openstack security group delete t-sg
  evm resto openstack server list -f value -c Name
  chk "nessuna VM residua" test -z "$LAST"
  evm resto2 openstack volume list -f value -c Name
  chk "nessun volume residuo" test -z "$LAST"
}

reg E2E-03 L4 mut
t_E2E_03() {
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
  chk "tutte le $n VM ACTIVE" test "$MASS_ACTIVE" -eq "$n"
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
t_E2E_05() {
  local f max=${E2E5_MAX_VMS:-60} made rej err exp disk usable_gb
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  usable_gb=$(awk -v t="$EXP_USABLE_TB" 'BEGIN{printf "%d", t*1000}')
  for f in "$FLAVOR_TINY" "$FLAVOR_SMALL" "$FLAVOR_MEDIUM" "$FLAVOR_LARGE"; do
    made=0; rej=""
    disk=$(openstack flavor show "$f" -f value -c disk)
    exp=$(( disk > 0 ? usable_gb / disk : max ))
    while (( made < max )); do
      if ! openstack server create --wait --flavor "$f" --image "$FX_IMG" --network "$FX_NET" --key-name "$FX_KEY" --security-group "$FX_SG" "$P-lim-$f-$made" >"$RUN_DIR/lim.out" 2>&1; then
        rej=$(tr '\n' ' ' <"$RUN_DIR/lim.out" | cut -c1-300); break
      fi
      made=$((made+1))
    done
    echo "flavor=$f disco=${disk}GB create=$made attese_dal_disco=$exp rifiuto='${rej:-nessuno entro il tetto $max}'" >>"$T_DIR/limiti.txt"
    info "flavor $f: $made VM create (attese dal calcolo sul disco: $exp)"
    metric "max_vm_$f" "$made" ""
    res_add massprefix "$P-lim-$f"
    if [[ -n $rej ]]; then chk "[$f] richiesta oltre il limite rifiutata con errore esplicito" test -n "$rej"
    else note "[$f] tetto di sicurezza E2E5_MAX_VMS=$max raggiunto senza rifiuto"; fi
    # FIX: la VM rifiutata ($P-lim-$f-$made) resta in ERROR e non e' una "VM esistente"
    err=$(openstack server list -f value -c Name -c Status | grep "$P-lim-$f-" | grep -v "^$P-lim-$f-$made " | grep -c ERROR)
    chk "[$f] le VM esistenti restano ACTIVE" test "$err" -eq 0
    mass_delete "lim-$f"
  done
  echo "$T_DIR/limiti.txt" >>"$T_DIR/files.lst"
}
