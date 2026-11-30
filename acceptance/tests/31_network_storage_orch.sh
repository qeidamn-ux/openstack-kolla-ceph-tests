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
# L3 - Neutron/OVN (OVN), Cinder (BLK), Heat (ORC), Barbican (SEC), Horizon (UI), Octavia (LBA)

# riconfigurazione condivisa tra OVN-12 e OPS-01 (si esegue una sola volta per run)
do_reconfigure() {
  if [[ -s $RUN_DIR/reconfigure.log ]]; then
    info "riconfigurazione gia' eseguita in questa sessione (vedere reconfigure.log)"; cp "$RUN_DIR/reconfigure.log" "$T_DIR/${T_ID}_reconfigure_log.txt"; RECONF_RC=$(cat "$RUN_DIR/reconfigure.rc"); return 0
  fi
  evk reconfigure "kolla-ansible reconfigure -i $MULTINODE --configdir $KOLLA_ETC 2>&1 | tail -n 60"
  RECONF_RC=${PIPESTATUS[0]:-$LAST_RC}
  printf '%s\n' "$LAST" >"$RUN_DIR/reconfigure.log"; echo "$LAST_RC" >"$RUN_DIR/reconfigure.rc"
}

# ------------------------------------------------------------------ OVN
reg OVN-01 L3 safe
t_OVN_01() {
  evo agent network agent list -f json
  chk "OVN Controller agent attivo su ${#NODES[@]} nodi" test "$(pyj "len([x for x in d if x['Agent Type'] in ('OVN Controller agent','OVN Controller Gateway agent') and x['Alive']])")" -eq "${#NODES[@]}"
}

reg OVN-02 L3 safe
t_OVN_02() {
  local n
  evn "${NODES[0]}" chassis 'docker exec ovn_sb_db ovn-sbctl show'
  for n in "${NODES[@]}"; do chk "chassis con nome corto $n" last_has "hostname: \"?$n\"?\$"; done
  chk "nessun chassis con FQDN" last_not 'hostname: "?[a-z0-9-]+\.[a-z0-9.-]+"?$'
}

reg OVN-03 L3 mut
t_OVN_03() {
  evo rete network create "$P-tnet" -f value -c id; TNET_ID=$LAST; res_add network "$TNET_ID"
  chk "rete creata" last_rc0
  evo subnet subnet create --network "$TNET_ID" --subnet-range 192.168.50.0/24 -f value -c id "$P-tsub"; TSUB_ID=$LAST; res_add subnet "$TSUB_ID"
  chk "subnet creata" last_rc0
  evo mtu network show "$TNET_ID" -f value -c mtu
  chk "MTU 1500" test "$LAST" -eq 1500
}

reg OVN-04 L3 mut
t_OVN_04() {
  [[ -n ${TNET_ID:-} ]] || t_OVN_03
  evo router router create -f value -c id "$P-r1"; TR_ID=$LAST; res_add router "$TR_ID"
  chk "router creato" last_rc0
  evo aggiungi router add subnet "$TR_ID" "$TSUB_ID"
  chk "subnet collegata al router" last_rc0
  evo stato router show "$TR_ID" -f value -c status
  chk "router ACTIVE" test "$LAST" == ACTIVE
}

reg OVN-05 L3 mut
t_OVN_05() {
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  vm_ensure t1 --host "${NODES[0]}" || { chk "creazione VM" false; return; }
  wait_for 120 4 bash -c "openstack console log show '$P-t1' | grep -q 'successful after'"
  evo console console log show "$P-t1"
  chk "indirizzo assegnato da DHCP" last_has 'lease of [0-9.]+ obtained|eth0.*([0-9]+\.){3}[0-9]+'
  chk "metadata letto (169.254.169.254)" last_has 'successful after|instance-id'
}

reg OVN-06 L3 mut
t_OVN_06() {
  local a=${NODES[0]} b=${NODES[1]} ipb loss
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  vm_ensure ea --host "$a"; vm_ensure eb --host "$b"
  vm_wait_ssh ea 240
  ipb=$(vm_ip eb)
  ev_run ping_ea_eb "ping da ea ($a) a eb ($b)" vm_exec ea "ping -c 10 $ipb"
  loss=$(grep -Eo '[0-9]+% packet loss' <<<"$LAST" | tr -d '%a-z ')
  chk "ping tra VM su nodi diversi senza perdite" test "${loss:-100}" -eq 0
  evn "$a" geneve 'docker exec openvswitch_vswitchd ovs-vsctl show | grep -c geneve'
  chk "tunnel Geneve presenti sul nodo $a" num_ge "${LAST:-0}" 1
  ev_run ping_eb_ea "ping inverso eb -> ea" vm_exec eb "ping -c 5 $(vm_ip ea)"
  chk "ping inverso senza perdite" last_has ' 0% packet loss'
}

reg OVN-07 L3 mut tv
t_OVN_07() {
  local a=${NODES[0]} b=${NODES[1]} ipb
  [[ -n $TESTVM_IMAGE ]] || { skip "serve TESTVM_IMAGE con iputils-ping (ping -M do); non disponibile in cirros/BusyBox"; return; }
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  vm_up ma --image "$TESTVM_IMAGE" --user "$TESTVM_USER" --flavor "$FLAVOR_SMALL" --host "$a"
  vm_up mb --image "$TESTVM_IMAGE" --user "$TESTVM_USER" --flavor "$FLAVOR_SMALL" --host "$b"
  vm_wait_ssh ma 300; ipb=$(vm_ip mb)
  ev_run mtu_vm "MTU dell'interfaccia" vm_exec ma "ip -o link show | grep -v lo"
  chk "MTU 1500 nella VM" last_has 'mtu 1500'
  ev_run df_1472 "ping -M do -s 1472" vm_exec ma "ping -M do -s 1472 -c 3 $ipb"
  chk "-s 1472 riesce" last_has ' 0% packet loss'
  ev_run df_1473 "ping -M do -s 1473" vm_exec ma "ping -M do -s 1473 -c 3 -W 2 $ipb"
  chk "-s 1473 fallisce" last_has '100% packet loss|too long|Frag needed|Message too long'
}

reg OVN-08 L3 mut
t_OVN_08() {
  local rid h ip
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  vm_ensure ea --host "${NODES[0]}" || { chk "VM" false; return; }
  h=$(vm_host ea); ip=$(vm_ip ea)
  ev_run ping_ok "ping con regola ICMP" vm_ping_from_ns "$h" "$ip" "$FX_NETID" -c 3 -W 2
  chk "ping consentito" last_has ' 0% packet loss'
  rid=$(openstack security group rule list --protocol icmp --ingress "$P-sg" -f value -c ID | head -n1)
  evo rimuovi security group rule delete "$rid"
  sleep 3
  ev_run ping_bloccato "ping senza regola ICMP" vm_ping_from_ns "$h" "$ip" "$FX_NETID" -c 3 -W 2
  chk "ping bloccato" last_has '100% packet loss'
  evo ripristina security group rule create --ingress --protocol icmp "$P-sg"
  sleep 3
  ev_run ping_di_nuovo "ping con regola ripristinata" vm_ping_from_ns "$h" "$ip" "$FX_NETID" -c 3 -W 2
  chk "ping di nuovo consentito" last_has ' 0% packet loss'
}

reg OVN-09 L3 mut
t_OVN_09() {
  local a=${NODES[0]} b=${NODES[1]} ipb ipa mac
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  vm_ensure ea --host "$a"; vm_ensure eb --host "$b"
  vm_wait_ssh ea 240; ipb=$(vm_ip eb); ipa=$(vm_ip ea)
  ev_run regolare "ping regolare" vm_exec ea "ping -c 3 -W 2 $ipb"
  chk "il traffico regolare passa" last_has ' 0% packet loss'
  ev_run spoof_ip "ping con IP sorgente falsificato" vm_exec ea "sudo ip addr add 10.77.0.222/24 dev eth0; ping -c 3 -W 2 -I 10.77.0.222 $ipb; sudo ip addr del 10.77.0.222/24 dev eth0"
  chk "IP falsificato scartato dalla port security" last_has '100% packet loss'
  ev_run spoof_mac "ping con MAC modificato" vm_exec ea "m=\$(cat /sys/class/net/eth0/address); sudo ip link set eth0 address fa:16:3e:de:ad:01; ping -c 3 -W 2 $ipb; sudo ip link set eth0 address \$m"
  chk "MAC falsificato scartato dalla port security" last_has '100% packet loss'
}

reg OVN-10 L3 mut ext
t_OVN_10() {
  local nid
  fx_all || { set_status ERROR "fixture non disponibili"; return; }

  # se EXT_CIDR non e' specificato, prova a ricavarlo da una rete esterna esistente
  if [[ -z ${EXT_CIDR:-} ]]; then
    evo ext_find_net network list --external -f json
    EXT_NET_ID=$(pyj "next((n.get('ID') or n.get('id','') for n in d), '')")
    if [[ -n ${EXT_NET_ID:-} ]]; then
      evo ext_find_sub subnet list -f json
      EXT_CIDR=$(pyj "next(((s.get('Subnet') or s.get('CIDR') or s.get('subnet_range') or '') for s in d if (s.get('Network') or s.get('Network ID') or s.get('network_id') or '')=='$EXT_NET_ID' and (s.get('Subnet') or s.get('CIDR') or s.get('subnet_range'))), '')")
      info "rete esterna rilevata automaticamente: ${EXT_NET_ID}${EXT_CIDR:+ (subnet $EXT_CIDR)}"
    fi
  fi
  [[ -n ${EXT_CIDR:-} ]] || { skip "subnet tenant non disponibile (EXT_CIDR) [DA CONFERMARE]"; return; }

  # riusa la rete/subnet esterna gia' configurata per EXT_CIDR, se presente
  nid=${EXT_NET_ID:-}
  if [[ -z $nid ]]; then
    evo ext_find subnet list -f json
    nid=$(pyj "next((x.get('Network') or x.get('Network ID') or x.get('network_id','') for x in d if (x.get('Subnet') or x.get('CIDR') or x.get('subnet_range') or '')=='$EXT_CIDR'), '')")
  fi
  if [[ -n $nid ]]; then
    EXT_NET_ID=$nid
    info "uso rete/subnet esterna esistente (rete $nid, CIDR $EXT_CIDR)"
    chk "rete esterna per EXT_CIDR gia' presente ($nid)" test -n "$nid"
  else
    evo ext_net network create --external --provider-network-type flat --provider-physical-network "$EXT_PHYSNET" -f value -c id "$P-provider-ext"; nid=$LAST; res_add network "$nid"
    chk "rete provider flat creata" last_rc0
    evo ext_sub subnet create --network "$nid" --subnet-range "$EXT_CIDR" ${EXT_GW:+--gateway "$EXT_GW"} ${EXT_POOL_START:+--allocation-pool "start=$EXT_POOL_START,end=$EXT_POOL_END"} --no-dhcp -f value -c id "$P-provider-sub"; res_add subnet "$LAST"
    chk "subnet tenant creata" last_rc0
    EXT_NET_ID=$nid
  fi
  vm_up pv --net "$EXT_NET_ID" && info "VM sulla rete provider avviata"
  evo indirizzo server show "$P-pv" -f value -c addresses
  chk "indirizzo dal pool tenant" last_has "${EXT_CIDR%.*}\\."
}

reg OVN-11 L3 mut ext
t_OVN_11() {
  [[ -n ${EXT_NET_ID:-} ]] || t_OVN_10
  [[ -n ${EXT_NET_ID:-} ]] || return
  local fip fipid rid
  evo router router create -f value -c id "$P-rext"; rid=$LAST; res_add router "$rid"
  evo gw router set --external-gateway "$EXT_NET_ID" "$rid"
  evo collega router add subnet "$rid" "$FX_SUB"
  vm_ensure t1 --host "${NODES[0]}"
  evo fip floating ip create -f value -c floating_ip_address -c id "$EXT_NET_ID"
  fip=$(awk 'NR==1{print $1}' <<<"$LAST"); fipid=$(awk 'NR==2{print $1}' <<<"$LAST"); res_add fip "$fipid"
  evo associa server add floating ip "$P-t1" "$fip"
  if [[ -n $EXT_CLIENT_HOST ]]; then ev_run ping_fip "ping del FIP dal client" ssh "${SSH_OPTS[@]}" "$EXT_CLIENT_HOST" "ping -c 5 -W 2 $fip"
  elif [[ -z ${SELF:-} ]]; then ev ping_fip ping -c 5 -W 2 "$fip"
  else info "FIP non verificato dal client (impostare EXT_CLIENT_HOST o eseguire dal bastion)"; return; fi
  chk "FIP raggiungibile dalla rete tenant" last_has ' 0% packet loss|[1-9] received'
}

reg OVN-12 L3 intr heavy
t_OVN_12() {
  do_reconfigure
  chk "kolla-ansible reconfigure senza errori" test "${RECONF_RC:-1}" -eq 0
  t_OVN_02
  t_OVN_06
}

# ------------------------------------------------------------------ BLK
reg BLK-01 L3 safe
t_BLK_01() {
  evo servizi volume service list -f json
  chk "cinder-volume su RBD" last_has 'rbd'
  chk "cinder-scheduler up" test "$(pyj "len([x for x in d if x['Binary']=='cinder-scheduler' and x['State']=='up'])")" -ge 1
}

reg BLK-02 L3 mut
t_BLK_02() {
  evo crea volume create --size 1 -f value -c id "$P-v1"; V1=$LAST; res_add volume "$V1"
  chk "creazione volume" last_rc0
  wait_for 120 3 bash -c "[[ \$(openstack volume show '$V1' -f value -c status) == available ]]"
  evo stato volume show "$V1" -f value -c status
  chk "volume available" test "$LAST" == available
}

reg BLK-03 L3 mut
t_BLK_03() {
  [[ -n ${V1:-} ]] || t_BLK_02
  evc rbd_volumes 'rbd -p volumes ls -l'
  chk "il volume compare nel pool volumes" last_has "volume-$V1"
}

reg BLK-04 L3 mut
t_BLK_04() {
  local before after dev c1 c2
  [[ -n ${V1:-} ]] || t_BLK_02
  vm_ensure t1 --host "${NODES[0]}" || { chk "VM" false; return; }
  vm_wait_ssh t1 240
  before=$(vm_exec t1 'ls /dev/vd?' | tr '\n' ' ')
  evo attach server add volume "$P-t1" "$V1"
  wait_for 60 3 bash -c "[[ \$(openstack volume show '$V1' -f value -c status) == in-use ]]"
  chk "volume in-use" test "$(openstack volume show "$V1" -f value -c status)" == in-use
  sleep 3
  after=$(vm_exec t1 'ls /dev/vd?' | tr '\n' ' ')
  dev=$(comm -13 <(tr ' ' '\n' <<<"$before" | sort) <(tr ' ' '\n' <<<"$after" | sort) | head -n1)
  [[ -n $dev ]] || { chk "device del volume visibile nella VM" false; return; }
  ev_run scrivi "scrittura sul volume ($dev)" vm_exec t1 "sudo mkfs.ext3 -q $dev && sudo mkdir -p /mnt/v && sudo mount $dev /mnt/v && echo os-dato | sudo tee /mnt/v/f >/dev/null && sync && md5sum /mnt/v/f && sudo umount /mnt/v"
  c1=$(awk '{print $1}' <<<"$LAST"); chk "scrittura riuscita" last_rc0
  evo stacca server remove volume "$P-t1" "$V1"; sleep 5
  evo riattacca server add volume "$P-t1" "$V1"; sleep 5
  ev_run rileggi "rilettura dopo il ricollegamento" vm_exec t1 "sudo mount $dev /mnt/v && md5sum /mnt/v/f && sudo umount /mnt/v"
  c2=$(awk '{print $1}' <<<"$LAST")
  chk "il dato resta (checksum $c1)" test -n "$c1" -a "$c1" == "$c2"
  evo stacca2 server remove volume "$P-t1" "$V1"; sleep 5
}

reg BLK-05 L3 mut
t_BLK_05() {
  [[ -n ${V1:-} ]] || t_BLK_02
  wait_for 60 3 bash -c "[[ \$(openstack volume show '$V1' -f value -c status) == available ]]"
  evo estendi volume set --size 2 "$V1"
  wait_for 60 3 bash -c "[[ \$(openstack volume show '$V1' -f value -c status) == available ]]"
  evo dimensione volume show "$V1" -f value -c size
  chk "nuova dimensione 2 GB" test "$LAST" -eq 2
}

reg BLK-06 L3 mut
t_BLK_06() {
  [[ -n ${V1:-} ]] || t_BLK_02
  evo snapshot volume snapshot create --volume "$V1" -f value -c id "$P-s1"; res_add snapshot "$LAST"; local s=$LAST
  wait_for 120 3 bash -c "[[ \$(openstack volume snapshot show '$s' -f value -c status) == available ]]"
  chk "snapshot available" test "$(openstack volume snapshot show "$s" -f value -c status)" == available
  evo clone volume create --snapshot "$s" -f value -c id "$P-v2"; res_add volume "$LAST"; local v=$LAST
  wait_for 120 3 bash -c "[[ \$(openstack volume show '$v' -f value -c status) == available ]]"
  chk "volume derivato available" test "$(openstack volume show "$v" -f value -c status)" == available
}

reg BLK-07 L3 mut
t_BLK_07() {
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  evo bootvol volume create --image "$FX_IMG" --size 1 -f value -c id "$P-bootvol"; local v=$LAST; res_add volume "$v"
  wait_for 180 3 bash -c "[[ \$(openstack volume show '$v' -f value -c status) == available ]]"
  evo server_bfv server create --wait --flavor "$FLAVOR_TINY" --volume "$v" --network "$FX_NET" --security-group "$FX_SG" -f value -c id "$P-bfv2"; res_add server "$P-bfv2"
  chk "VM da volume creata" last_rc0
  evo stato server show "$P-bfv2" -f value -c status
  chk "VM ACTIVE" test "$LAST" == ACTIVE
}

reg BLK-08 L3 mut
t_BLK_08() {
  local a=${NODES[0]} b=${NODES[1]} c=${NODES[2]:-${NODES[1]}} ip loss v
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  vm_up bm1 --host "$a"; vm_up obs --host "$b"
  evo vol volume create --size 1 -f value -c id "$P-vm"; v=$LAST; res_add volume "$v"
  wait_for 60 3 bash -c "[[ \$(openstack volume show '$v' -f value -c status) == available ]]"
  evo attach server add volume "$P-bm1" "$v"; sleep 5
  vm_wait_ssh bm1 240; vm_wait_ssh obs 240; ip=$(vm_ip bm1)
  obs_ping_start obs "$ip" 70; sleep 5
  evo migra server migrate --live-migration --host "$c" --wait "$P-bm1"
  chk "live migration con volume riuscita" last_rc0
  chk "la VM e' su $c" test "$(vm_host bm1)" == "$c"
  evo volume_stato volume show "$v" -f value -c status
  chk "il volume resta collegato (in-use)" test "$LAST" == in-use
  sleep 65; loss=$(obs_ping_loss obs); metric "perdita_ping" "${loss:-?}" "%"
}

reg BLK-09 L3 mut backup
t_BLK_09() {
  local v b
  if [[ ${HAVE_CINDER_BACKUP} == auto ]]; then openstack volume service list -f value -c Binary | grep -q cinder-backup && HAVE_CINDER_BACKUP=yes || HAVE_CINDER_BACKUP=no; fi
  [[ $HAVE_CINDER_BACKUP == yes ]] || { skip "cinder-backup non attivo (enable_cinder_backup)"; return; }
  [[ -n ${V1:-} ]] || t_BLK_02
  wait_for 60 3 bash -c "[[ \$(openstack volume show '$V1' -f value -c status) == available ]]"
  evo backup volume backup create --force -f value -c id "$P-b1" "$V1"; b=$LAST; res_add backup "$b"
  wait_for 600 5 bash -c "[[ \$(openstack volume backup show '$b' -f value -c status) == available ]]"
  chk "backup available" test "$(openstack volume backup show "$b" -f value -c status)" == available
  evo ripristina volume backup restore "$b" "$P-vrest"
  wait_for 600 5 bash -c "[[ \$(openstack volume show '$P-vrest' -f value -c status) == available ]]"
  res_add volume "$P-vrest"
  chk "volume ripristinato available" test "$(openstack volume show "$P-vrest" -f value -c status)" == available
}

reg BLK-10 L3 mut
t_BLK_10() {
  local v
  evo vol volume create --size 1 -f value -c id "$P-vdel"; v=$LAST
  wait_for 60 3 bash -c "[[ \$(openstack volume show '$v' -f value -c status) == available ]]"
  evc prima "rbd -p volumes ls"; chk "il volume e' nel pool prima della cancellazione" last_has "volume-$v"
  evo cancella volume delete "$v"
  wait_for 120 3 bash -c "! openstack volume show '$v' >/dev/null 2>&1"
  evc dopo "rbd -p volumes ls"
  chk "l'immagine non e' piu' presente in rbd" last_not "volume-$v"
}

# ------------------------------------------------------------------ ORC
reg ORC-01 L3 safe
t_ORC_01() {
  evo servizi orchestration service list -f json
  chk "heat-engine up su ${#NODES[@]} nodi" test "$(pyj "len(set(x['Hostname'] for x in d if x['Status']=='up'))")" -ge "${#NODES[@]}"
}

heat_tpl() {  # heat_tpl FILE [extra]
  cat >"$1" <<EOF
heat_template_version: 2021-04-16
description: collaudo $P
parameters:
  image: {type: string}
  flavor: {type: string}
resources:
  net: {type: OS::Neutron::Net, properties: {name: $P-hnet}}
  subnet: {type: OS::Neutron::Subnet, properties: {network: {get_resource: net}, cidr: 10.79.0.0/24, name: $P-hsub}}
  vol: {type: OS::Cinder::Volume, properties: {size: 1, name: $P-hvol}}
  server:
    type: OS::Nova::Server
    properties:
      name: $P-hvm
      image: {get_param: image}
      flavor: {get_param: flavor}
      networks: [{network: {get_resource: net}}]
  att: {type: OS::Cinder::VolumeAttachment, properties: {instance_uuid: {get_resource: server}, volume_id: {get_resource: vol}}}
$2
EOF
}

reg ORC-02 L3 mut
t_ORC_02() {
  fx_image || { set_status ERROR "immagine non disponibile"; return; }
  heat_tpl "$RUN_DIR/stack.yaml" ""
  evo crea stack create --wait -t "$RUN_DIR/stack.yaml" --parameter "image=$FX_IMG" --parameter "flavor=$FLAVOR_TINY" "$P-s1"; res_add stack "$P-s1"
  evo stato stack show "$P-s1" -f value -c stack_status
  chk "stack CREATE_COMPLETE" test "$LAST" == CREATE_COMPLETE
}

reg ORC-03 L3 mut
t_ORC_03() {
  [[ -n $(openstack stack show "$P-s1" -f value -c id 2>/dev/null) ]] || t_ORC_02
  heat_tpl "$RUN_DIR/stack2.yaml" "  sg: {type: OS::Neutron::SecurityGroup, properties: {name: $P-hsg}}"
  evo aggiorna stack update --wait -t "$RUN_DIR/stack2.yaml" --parameter "image=$FX_IMG" --parameter "flavor=$FLAVOR_TINY" "$P-s1"
  evo stato stack show "$P-s1" -f value -c stack_status
  chk "stack UPDATE_COMPLETE" test "$LAST" == UPDATE_COMPLETE
  evo cancella stack delete -y --wait "$P-s1"
  evo reti network list -f value -c Name
  chk "tutte le risorse rimosse (rete)" last_not "$P-hnet"
  evo volumi volume list -f value -c Name
  chk "tutte le risorse rimosse (volume)" last_not "$P-hvol"
}

reg ORC-04 L3 mut
t_ORC_04() {
  cat >"$RUN_DIR/stack-ko.yaml" <<EOF
heat_template_version: 2021-04-16
resources:
  net: {type: OS::Neutron::Net, properties: {name: $P-knet}}
  subnet: {type: OS::Neutron::Subnet, properties: {network: {get_resource: net}, cidr: "300.0.0.0/24", name: $P-ksub}}
EOF
  evo crea stack create --wait -t "$RUN_DIR/stack-ko.yaml" "$P-sko"; res_add stack "$P-sko"
  evo stato stack show "$P-sko" -f value -c stack_status
  chk "stack in errore (CREATE_FAILED)" test "$LAST" == CREATE_FAILED
  evo cancella stack delete -y --wait "$P-sko"
  evo reti network list -f value -c Name
  chk "nessuna risorsa orfana dopo la cancellazione" last_not "$P-knet"
}

# ------------------------------------------------------------------ SEC (Barbican)
reg SEC-01 L3 safe
t_SEC_01() { evo elenco secret list; chk "Barbican risponde senza errori" last_rc0; }

reg SEC-02 L3 mut
t_SEC_02() {
  local href
  evo memorizza secret store --name "$P-s1" --payload abc -f value -c "Secret href"; href=$LAST; res_add secret "$href"
  chk "segreto memorizzato" last_rc0
  evo legge secret get "$href" --payload -f value -c Payload
  chk "payload restituito identico" test "$LAST" == abc
  SECRET_HREF=$href
}

reg SEC-03 L3 mut
t_SEC_03() {
  local o
  evo ordine secret order create key --name "$P-k1" --algorithm aes --bit-length 256 --mode cbc -f value -c "Order href"; o=$LAST
  chk "ordine creato" last_rc0
  wait_for 60 2 bash -c "openstack secret order get '$o' -f value -c Status | grep -q ACTIVE"
  evo stato secret order get "$o" -f value -c Status
  chk "ordine ACTIVE" test "$LAST" == ACTIVE
  res_add secret "$(openstack secret order get "$o" -f value -c 'Secret href')"
}

reg SEC-04 L3 mut
t_SEC_04() {
  [[ -n ${SECRET_HREF:-} ]] || t_SEC_02
  fx_member || { set_status ERROR "progetto di prova non creabile"; return; }
  evm lettura_altro_progetto openstack secret get "${SECRET_HREF}" --payload
  chk "accesso negato a un utente di un altro progetto" last_rc
}

## DAVE
reg SEC-05 L3 mut
t_SEC_05() {
  local v
  evo tipo volume type create --encryption-provider luks --encryption-cipher aes-xts-plain64 --encryption-key-size 256 --encryption-control-location front-end "$P-enc"
  if last_rc; then limite "cifratura dei volumi non disponibile (key manager Barbican non configurato in Cinder/Nova)"; return; fi
  res_add vtype "$P-enc"
  evo vol volume create --size 1 --type "$P-enc" -f value -c id "$P-venc"; v=$LAST; res_add volume "$v"
  wait_for 120 3 bash -c "[[ \$(openstack volume show '$v' -f value -c status) == available ]]"
  chk "volume cifrato creato" test "$(openstack volume show "$v" -f value -c status)" == available
  vm_ensure t1 --host "${NODES[0]}" || return
  evo attach server add volume "$P-t1" "$v"; sleep 6
  chk "volume cifrato collegabile" test "$(openstack volume show "$v" -f value -c status)" == in-use
  evo stacca server remove volume "$P-t1" "$v"
}
## DAVE

# ------------------------------------------------------------------ UI
reg UI-01 L3 safe
t_UI_01() {
  local jar=$RUN_DIR/hz.jar tok
  ev_run home "curl -sI http://$VIP/" curl -sI -m 10 "http://$VIP/"
  chk "risposta 200 o 302" last_has 'HTTP/[0-9.]+ (200|302)'
  ev_run login_page "pagina di login" curl -s -m 10 -c "$jar" "http://$VIP/auth/login/"
  tok=$(grep -Eo "name=['\"]csrfmiddlewaretoken['\"] value=['\"][^'\"]+" <<<"$LAST" | grep -Eo "[^'\"]+$" | head -n1)
  if [[ -n $tok && -n ${OS_PASSWORD:-} ]]; then
    ev_run login "login come ${OS_USERNAME:-admin}" curl -s -o /dev/null -m 15 -b "$jar" -c "$jar" -e "http://$VIP/auth/login/" \
      -d "csrfmiddlewaretoken=$tok&username=${OS_USERNAME:-admin}&password=${OS_PASSWORD}&domain=${OS_USER_DOMAIN_NAME:-Default}&region=default" \
      -w '%{http_code} %{redirect_url}' "http://$VIP/auth/login/"
    chk "login riuscito (redirect alla dashboard)" last_has '^302 '
  else
    info "login non automatizzabile (token CSRF o password mancanti): eseguirlo dal browser"
  fi
}

reg UI-02 L3 man
t_UI_02() {
  manual "Da browser su http://$VIP/ come admin: creare una rete, una VM e un volume dal progetto di prova; aprire i pannelli di Heat (Orchestration) e Barbican (Key Manager).
Atteso: operazioni completate senza errori. Allegare gli screenshot e registrare l'esito con --record."
}

## DAVE
reg UI-03 L3 safe
t_UI_03() {
  local code
  if ! nx "$KOLLA_HOST" "grep -Eq '^enable_skyline: *\"yes\"' /etc/kolla/globals.yml" 2>/dev/null; then skip "Skyline non abilitato (enable_skyline) nel deploy"; return; fi
  evn "$KOLLA_HOST" container_skyline 'docker ps --format "{{.Names}} {{.Status}}" | grep -i skyline'
  chk "container Skyline attivo sul nodo $KOLLA_HOST" last_has 'skyline'
  ev_run console "curl -sI http://$VIP:9999/" curl -sI -m 15 "http://$VIP:9999/"
  chk "console Skyline sul VIP:9999 risponde (200/301/302)" last_has 'HTTP/[0-9.]+ (200|301|302)'
  # login via API di Skyline con le credenziali admin dell'openrc (se disponibili)
  if [[ -n ${OS_PASSWORD:-} ]]; then
    ev_run login "login Skyline come ${OS_USERNAME:-admin}" curl -s -o /dev/null -m 20 -w '%{http_code}' -H 'Content-Type: application/json' \
      -d "{\"region\":\"RegionOne\",\"domain\":\"${OS_USER_DOMAIN_NAME:-Default}\",\"username\":\"${OS_USERNAME:-admin}\",\"password\":\"${OS_PASSWORD}\"}" \
      "http://$VIP:9999/api/openstack/skyline/api/v1/login"
    code=$LAST
    info "risposta del login Skyline: HTTP $code (percorso API da confermare al primo giro)"
    chk "login Skyline accettato (HTTP 200)" test "$code" == 200
  else
    info "login Skyline non automatizzabile (OS_PASSWORD assente): eseguirlo dal browser"
  fi
}
## DAVE


# ------------------------------------------------------------------ LBA (Octavia)
# Provider configurabile: di default ovn (ILB distribuito, senza amphora).
# Con amphora si mantengono HTTP + ROUND_ROBIN + failover; con ovn si usano
# TCP + SOURCE_IP_PORT + healthmonitor TCP e la rotta al VIP via gateway.
lba_provider() { echo "${LB_PROVIDER:-ovn}"; }
lba_ready() {
  if [[ $HAVE_OCTAVIA == auto ]]; then openstack loadbalancer provider list >/dev/null 2>&1 && HAVE_OCTAVIA=yes || HAVE_OCTAVIA=no; fi
  [[ $HAVE_OCTAVIA == yes ]] || { skip "Octavia non installato (milestone successiva)"; return 1; }
  local prov; prov=$(lba_provider)
  openstack loadbalancer provider list -f value -c name 2>/dev/null | grep -qx "$prov" || { skip "provider Octavia '$prov' non disponibile"; return 1; }
  return 0
}
# La subnet del VIP OVN deve essere collegata a un router: senza gateway il
# client non ha chi risponda all'ARP e il VIP risulta irraggiungibile.
lba_router() {
  [[ $(lba_provider) == ovn ]] || return 0
  local gw rid
  gw=$(openstack subnet show "$FX_SUB" -f value -c gateway_ip) || return 1
  [[ -n $gw ]] || { LAST="subnet $FX_SUB senza gateway"; return 1; }
  if openstack port list -f value -c id --fixed-ip ip-address="$gw" | grep -q .; then return 0; fi
  evo router create router create -f value -c id "$P-lbr"; rid=$LAST
  res_add router "$rid"
  evo router_subnet router add subnet "$rid" "$FX_SUB"
  chk "router collegato alla subnet del VIP" last_rc0
}

reg LBA-01 L3 safe octavia
t_LBA_01() {
  lba_ready || return
  local prov; prov=$(lba_provider)
  evo provider loadbalancer provider list -f value -c name
  chk "provider $prov presente" last_has "^${prov}$"
}

reg LBA-02 L3 mut octavia
t_LBA_02() {
  lba_ready || return; fx_all || { set_status ERROR "fixture non disponibili"; return; }
  lba_router || { set_status ERROR "router per il VIP OVN non disponibile"; return; }
  evo crea loadbalancer create --vip-network-id "$FX_NETID" --vip-subnet-id "$FX_SUB" \
    --provider "$(lba_provider)" --name "$P-lb1" --wait -f value -c id; LB_ID=$LAST; res_add lb "$LB_ID"
  evo stato loadbalancer show "$LB_ID" -f value -c provisioning_status
  chk "provisioning_status ACTIVE" test "$LAST" == ACTIVE
}

reg LBA-03 L3 mut octavia
t_LBA_03() {
  lba_ready || return
  [[ -n ${LB_ID:-} ]] || t_LBA_02
  [[ -n ${LB_ID:-} ]] || return
  lba_router || { set_status ERROR "router per il VIP OVN non disponibile"; return; }
  local i vip names proto alg health gw h base dev src srcs
  printf '#!/bin/sh\nwhile true; do echo -e "HTTP/1.1 200 OK\\r\\n\\r\\n$(hostname)" | nc -l -p 80; done &\n' >"$RUN_DIR/web.sh"
  vm_up w1 --user-data "$RUN_DIR/web.sh" --host "${NODES[0]}" || { chk "creazione VM w1" false; return; }
  vm_up w2 --user-data "$RUN_DIR/web.sh" --host "${NODES[1]}" || { chk "creazione VM w2" false; return; }
  # DAVE: --wait restituisce la VM ACTIVE ma l'indirizzo puo' non essere ancora
  # popolato; senza questa attesa vm_ip w2 era vuoto e il secondo membro non veniva creato.
  vm_wait_ssh w1 240; vm_wait_ssh w2 240
  openstack security group rule create --ingress --protocol tcp --dst-port 80 "$FX_SG" >/dev/null 2>&1
  if [[ $(lba_provider) == ovn ]]; then
    proto=TCP; alg=SOURCE_IP_PORT; health=TCP
    note "provider OVN: ROUND_ROBIN e health HTTP non supportati; uso TCP + SOURCE_IP_PORT"
  else
    proto=HTTP; alg=ROUND_ROBIN; health=HTTP
  fi
  evo listener loadbalancer listener create --protocol "$proto" --protocol-port 80 --name "$P-l1" --wait "$LB_ID"
  evo pool loadbalancer pool create --lb-algorithm "$alg" --listener "$P-l1" --protocol "$proto" --name "$P-p1" --wait
  for i in w1 w2; do evo "membro_$i" loadbalancer member create --subnet-id "$FX_SUB" --address "$(vm_ip $i)" --protocol-port 80 --wait "$P-p1"; done
  evo health loadbalancer healthmonitor create --type "$health" --delay 5 --timeout 3 --max-retries 3 --wait "$P-p1"
  evo vip loadbalancer show "$LB_ID" -f value -c vip_address; vip=$LAST
  sleep 20
  h=$(vm_host w1)
  if [[ $(lba_provider) == ovn ]]; then
    gw=$(openstack subnet show "$FX_SUB" -f value -c gateway_ip)
    ev_run rotta_vip "OVN: rotta al VIP $vip via gateway $gw" nx "$h" "ip netns exec ovnmeta-$FX_NETID ip route replace $vip/32 via $gw"
    # DAVE: SOURCE_IP_PORT in OVN e' un hash a 5 tuple. Variare solo la porta
    # sorgente puo' mantenere lo stesso bucket: aggiungo IP sorgente dedicati
    # al namespace ovnmeta e vario anche quelli.
    base=${gw%.*}
    dev=$(nx "$h" "ip netns exec ovnmeta-$FX_NETID ip -o -4 route get $gw | awk '{for(i=1;i<=NF;i++) if(\$i==\"dev\"){print \$(i+1); exit}}'")
    [[ -n $dev ]] || { set_status ERROR "interfaccia ovnmeta non trovata per il gateway $gw"; return; }
    ev_run src_ip "OVN: IP sorgente aggiunti per variare l'hash" nx "$h" "for ip in $base.201 $base.202 $base.203 $base.204; do ip netns exec ovnmeta-$FX_NETID ip addr add \$ip/24 dev $dev 2>/dev/null || true; done; ip netns exec ovnmeta-$FX_NETID ip -4 -o addr show dev $dev"
    ev_run membri_stato "stato membri dopo health monitor" openstack loadbalancer member list "$P-p1"
    # DAVE: l'ambiente ha http_proxy=10.173.119.123:8080 e no_proxy non copre
    # la rete tenant: senza --noproxy tutte le curl al VIP escono dal proxy.
    for i in w1 w2; do
      ev_run "web_$i" "verifica server web su $i" nx "$h" "ip netns exec ovnmeta-$FX_NETID curl --noproxy '*' -sS -m 5 http://$(vm_ip "$i")/ 2>&1"
    done
    ev_run curl_vip_diag "diagnostico curl al VIP" nx "$h" "ip netns exec ovnmeta-$FX_NETID curl --noproxy '*' -v -m 6 http://$vip/ 2>&1"
    vm_ping_from_ns "$h" "$vip" "$FX_NETID" -c 1 >/dev/null 2>&1 || true
    # DAVE: include anche l'IP legittimo del namespace (.2): gli IP aggiunti
    # possono essere scartati dalla port security di OVN.
    srcs=("$base.2" "$base.201" "$base.202" "$base.203" "$base.204")
    names=$(for i in $(seq 1 25); do src=${srcs[$(( (i - 1) % 5 ))]}; nx "$h" "ip netns exec ovnmeta-$FX_NETID curl --noproxy '*' -s -m 4 --interface $src --local-port $((41000+i)) http://$vip/"; done \
      | sed -E 's/<[^>]*>//g' | sort -u)
    note "SOURCE_IP_PORT e' un hash su ip/porte, non un round-robin: variati sia IP sorgente sia porta sorgente"
  else
    names=$(for i in $(seq 1 10); do vm_ping_from_ns "$h" "$vip" "$FX_NETID" -c 1 >/dev/null 2>&1; nx "$h" "ip netns exec ovnmeta-$FX_NETID curl --noproxy '*' -s -m 4 http://$vip/"; done | sort -u)
  fi
  echo "$names" >"$T_DIR/${T_ID}_risposte.txt"; echo "$T_DIR/${T_ID}_risposte.txt" >>"$T_DIR/files.lst"
  chk "richieste distribuite su due membri" test "$(grep -c . <<<"$names")" -ge 2
  # DAVE: libera subito le VM di prova: restare vive fino alla cleanup finale
  # puo' far fallire la creazione dell'osservatore MSK-03 sullo stesso compute.
  vm_down w1; vm_down w2
}

reg LBA-04 L3 mut octavia
t_LBA_04() {
  lba_ready || return
  if [[ $(lba_provider) == ovn ]]; then
    skip "provider OVN: load balancer distribuito, non esiste un'amphora da failover"
    note "la ridondanza e' verificata da LBA-03 (due membri) e LBA-05 (FIP sulla porta VIP)"
    return 0
  fi
  [[ -n ${LB_ID:-} ]] || t_LBA_02
  evo failover loadbalancer failover --wait "$LB_ID"
  wait_for 300 5 bash -c "[[ \$(openstack loadbalancer show '$LB_ID' -f value -c provisioning_status) == ACTIVE ]]"
  chk "torna ACTIVE dopo il failover dell'amphora" test "$(openstack loadbalancer show "$LB_ID" -f value -c provisioning_status)" == ACTIVE
}

reg LBA-05 L3 mut octavia ext
t_LBA_05() {
  lba_ready || return
  [[ $(lba_provider) == ovn ]] || { skip "LBA-05 verifica il VIP OVN"; return 0; }
  case ${LB_FIP:-auto} in no) skip "LB_FIP=no"; return 0;; esac
  [[ -n ${LB_ID:-} ]] || t_LBA_02
  [[ -n ${EXT_NET_ID:-} ]] || t_OVN_10
  [[ -n ${EXT_NET_ID:-} ]] || { skip "rete esterna non disponibile (EXT_CIDR/EXT_NET_ID)"; return 0; }
  local vp fip fipid rid
  rid=$(openstack router list -f value -c id -c name | awk -v r="$P-lbr" '$2==r{print $1}')
  if [[ -z $rid ]]; then
    evo fip_router router create -f value -c id "$P-lbr-ext"; rid=$LAST; res_add router "$rid"
    evo fip_gw router set --external-gateway "$EXT_NET_ID" "$rid"
    evo fip_sub router add subnet "$rid" "$FX_SUB"
  else
    evo fip_gw router set --external-gateway "$EXT_NET_ID" "$rid"
  fi
  evo vip_port loadbalancer show "$LB_ID" -f value -c vip_port_id; vp=$LAST
  chk "porta VIP trovata" test -n "$vp" || return 0
  evo fip floating ip create -f value -c floating_ip_address -c id "$EXT_NET_ID"
  fip=$(awk 'NR==1{print $1}' <<<"$LAST"); fipid=$(awk 'NR==2{print $1}' <<<"$LAST"); res_add fip "$fipid"
  evo fip_assoc floating ip set --port "$vp" "$fipid"
  chk "FIP associata alla porta del VIP" last_rc0
  if [[ -n ${EXT_CLIENT_HOST:-} ]]; then
    ev_run fip_http "HTTP sul FIP del VIP" ssh "${SSH_OPTS[@]}" "$EXT_CLIENT_HOST" "curl -s -m 8 -o /dev/null -w '%{http_code}' http://$fip/"
    chk "FIP del VIP risponde HTTP" last_has '^(200|30[0-9])$'
  else
    note "EXT_CLIENT_HOST non impostato: FIP creata e associata ma non verificata dal client esterno"
  fi
}
