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
    info "riconfigurazione gia' eseguita in questa sessione (vedere reconfigure.log)"; cp "$RUN_DIR/reconfigure.log" "$T_DIR/${T_ID}_reconfigure_log.txt"; RECONF_RC=$(cat "$RUN_DIR/reconfigure.rc")
    LAST=$(cat "$RUN_DIR/reconfigure.log"); return 0   # FIX: i controlli successivi leggono il log giusto
  fi
  # FIX: con pipefail (nx_raw) LAST_RC e' il codice di kolla-ansible, non di tail
  evk reconfigure "kolla-ansible reconfigure -i $MULTINODE --configdir $KOLLA_ETC 2>&1 | tail -n 60"
  RECONF_RC=$LAST_RC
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
  # FIX: l'esito di creazione e accesso non era controllato: con una VM non ACTIVE (o senza host/IP) il ping
  # non partiva affatto (vm_exec rc 3) e il controllo riportava "perdita ?%" senza dire il perche'
  vm_ensure ea --host "$a" || { chk "VM ea su $a ACTIVE ($LAST)" false; return; }
  vm_ensure eb --host "$b" || { chk "VM eb su $b ACTIVE ($LAST)" false; return; }
  vm_wait_ssh ea 240 || { chk "VM ea raggiungibile in ssh dal namespace metadata entro 240 s" false; return; }
  ipb=$(vm_ip eb)
  # FIX: subito dopo un reconfigure (OVN-12) i primi pacchetti si perdono mentre ARP e flussi OVN si
  # ripopolano: si attende la prima risposta (fino a 30 s) e solo dopo si misura la perdita
  ev_run ping_avvio "attesa della prima risposta da eb" vm_exec ea "for i in \$(seq 1 30); do ping -c 1 -W 1 $ipb >/dev/null && { echo \"prima risposta dopo \$i tentativi\"; exit 0; }; done; echo 'nessuna risposta in 30 tentativi'"
  ev_run ping_ea_eb "ping da ea ($a) a eb ($b)" vm_exec ea "ping -c 10 $ipb"
  # FIX: "12.5% packet loss" veniva letto come 5; e "test -eq" non accetta decimali
  loss=$(grep -Eo '[0-9]+([.][0-9]+)?% packet loss' <<<"$LAST" | grep -Eo '^[0-9.]+' | tail -n1)
  chk "ping tra VM su nodi diversi senza perdite (${loss:-?}%)" num_eq "${loss:-100}" 0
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
  # FIX (blocco 26): l'IP falsificato era fisso (10.77.0.222). In produzione il 9/12 la DHCP aveva dato proprio
  # 10.77.0.222 alla VM eb: la VM ea pingava se stessa e il test dava un falso FAIL. Ora l'IP falsificato e'
  # il piu' alto della subnet di prova non usato da nessuna porta, diverso da quelli delle due VM.
  local spoof used
  used=$(openstack port list --network "$FX_NET" -f value -c "Fixed IP Addresses" 2>/dev/null)
  spoof=$(python3 -c 'import ipaddress,re,sys
n=ipaddress.ip_network(sys.argv[1],strict=False); u=set(re.findall(r"\d+\.\d+\.\d+\.\d+",sys.argv[2]))
print(next((str(h) for h in reversed(list(n.hosts())) if str(h) not in u),""))' "$TEST_CIDR" "$used $ipa $ipb")
  info "IP sorgente falsificato: ${spoof:-?} (VM ea $ipa, VM eb $ipb)"
  if [[ -z $spoof || -z $ipb || $spoof == "$ipb" || $spoof == "$ipa" ]]; then
    chk "IP falsificato libero nella subnet di prova (${spoof:-nessuno})" false
  else
    ev_run spoof_ip "ping con IP sorgente falsificato" vm_exec ea "sudo ip addr add $spoof/32 dev eth0; ping -c 3 -W 2 -I $spoof $ipb; sudo ip addr del $spoof/32 dev eth0"
    chk "IP falsificato scartato dalla port security" last_has '100% packet loss'
  fi
  ev_run spoof_mac "ping con MAC modificato" vm_exec ea "m=\$(cat /sys/class/net/eth0/address); sudo ip link set eth0 address fa:16:3e:de:ad:01; ping -c 3 -W 2 $ipb; sudo ip link set eth0 address \$m"
  chk "MAC falsificato scartato dalla port security" last_has '100% packet loss'
}

reg OVN-10 L3 mut ext
t_OVN_10() {
  local nid sid cidr
  fx_all || { set_status ERROR "fixture non disponibili"; return; }

  # DAVE: riusa sempre la rete esterna di produzione. Il test non crea reti
  # provider e non avvia VM collegate direttamente alla rete esterna.
  nid=${EXT_NET_ID:-}
  if [[ -z $nid ]]; then
    evo ext_find_net network list --external -f json
    nid=$(pyj "next((n.get('ID') or n.get('id','') for n in d if not str(n.get('Name') or n.get('name','')).startswith('os-acc-')), '')")
  fi
  [[ -n $nid ]] || { skip "nessuna rete esterna configurata o rilevata"; return; }

  evo ext_find_sub subnet list -f json
  sid=$(pyj "next((s.get('ID') or s.get('id','') for s in d if (s.get('Network') or s.get('Network ID') or s.get('network_id') or '')=='$nid'), '')")
  [[ -n $sid ]] || { skip "nessuna subnet sulla rete esterna $nid"; return; }
  cidr=$(pyj "next(((s.get('Subnet') or s.get('CIDR') or s.get('subnet_range') or '') for s in d if (s.get('ID') or s.get('id',''))=='$sid'), '')")
  [[ -n $cidr ]] || { skip "CIDR non rilevato per la subnet $sid"; return; }

  if [[ -n ${EXT_CIDR:-} && ${EXT_CIDR} != "$cidr" ]]; then
    note "EXT_CIDR configurato ($EXT_CIDR) diverso dalla rete esterna reale ($cidr): uso quest'ultima"
  fi
  EXT_NET_ID=$nid
  EXT_CIDR=$cidr
  info "riuso rete esterna $nid (subnet $sid, CIDR $cidr)"

  chk "rete esterna esistente con subnet ($nid)" test -n "$sid"
  chk "CIDR esterno rilevato ($cidr)" test -n "$cidr"
  # FIX: il catalogo chiede anche "configurazione provider valida", che non veniva controllata
  evo ext_rete network show "$nid" -f json
  chk "rete esterna (router:external)" test "$(pyj "bool(d.get('router:external') or d.get('is_router_external'))")" == True
  chk "tipo provider flat o vlan ($(pyj "d.get('provider:network_type')"))" test "$(pyj "d.get('provider:network_type') in ('flat','vlan')")" == True
  chk "physnet impostata ($(pyj "d.get('provider:physical_network')"))" test "$(pyj "bool(d.get('provider:physical_network'))")" == True
  evo ext_subnet subnet show "$sid" -f json
  chk "subnet esterna con gateway ($(pyj "d.get('gateway_ip')"))" test "$(pyj "bool(d.get('gateway_ip'))")" == True
  chk "subnet esterna con allocation pool" test "$(pyj "bool(d.get('allocation_pools'))")" == True
}

reg OVN-11 L3 mut ext
t_OVN_11() {
  [[ -n ${EXT_NET_ID:-} ]] || t_OVN_10
  [[ -n ${EXT_NET_ID:-} ]] || return
  local fip fipid rid
  # FIX: nessun passo era controllato: senza client esterno il test usciva senza esiti (ERROR "nessun
  # controllo eseguito") anche con router, gateway, FIP e associazione riusciti
  evo router router create -f value -c id "$P-rext"; rid=$LAST; res_add router "$rid"
  chk "router creato" last_rc0 || return
  evo gw router set --external-gateway "$EXT_NET_ID" "$rid"
  chk "gateway esterno impostato sul router" last_rc0
  evo collega router add subnet "$rid" "$FX_SUB"
  chk "subnet tenant collegata al router" last_rc0
  vm_ensure t1 --host "${NODES[0]}" || { chk "VM t1 disponibile" false; return; }
  evo fip floating ip create -f value -c floating_ip_address -c id "$EXT_NET_ID"
  fip=$(awk 'NR==1{print $1}' <<<"$LAST"); fipid=$(awk 'NR==2{print $1}' <<<"$LAST"); res_add fip "$fipid"
  chk "floating IP allocato (${fip:-?})" bash -c '[[ $1 =~ ^[0-9.]+$ ]]' _ "$fip" || return
  evo associa server add floating ip "$P-t1" "$fip"
  chk "floating IP associato alla VM" last_rc0
  evo verifica server show "$P-t1" -f value -c addresses
  chk "il FIP compare negli indirizzi della VM" bash -c 'grep -qwF -- "$1" <<<"$2"' _ "$fip" "$LAST"
  if [[ -n $EXT_CLIENT_HOST ]]; then ev_run ping_fip "ping del FIP dal client" ssh "${SSH_OPTS[@]}" "$EXT_CLIENT_HOST" "ping -c 5 -W 2 $fip"
  elif [[ -z ${SELF:-} ]]; then ev ping_fip ping -c 5 -W 2 "$fip"
  else info "raggiungibilita' del FIP dalla rete esterna non verificata (impostare EXT_CLIENT_HOST o eseguire dal bastion)"; return; fi
  chk "FIP raggiungibile dalla rete tenant" last_has ' 0% packet loss|[1-9] received'
}

reg OVN-12 L3 intr heavy
ovn12_state() { { hc_gate; hc_rabbit_queues; } | grep '^KO|'; return 0; }
ovn12_ready() { [[ -z $(ovn12_state) ]]; }
t_OVN_12() {
  do_reconfigure
  chk "kolla-ansible reconfigure senza errori" test "${RECONF_RC:-1}" -eq 0
  # FIX: il reconfigure completo riavvia RabbitMQ e i servizi OpenStack; le VM create subito dopo finivano in
  # ERROR (MessagingTimeout). Si attende che servizi, Ceph e code RabbitMQ siano di nuovo pronti.
  if ! wait_for "${GATE_WAIT:-300}" 15 ovn12_ready; then
    ev_run dopo_reconfigure "controlli non superati dopo il reconfigure" ovn12_state
    chk "servizi di nuovo pronti entro ${GATE_WAIT:-300} s dal reconfigure" false; return
  fi
  info "servizi pronti ${WAITED:-0} s dopo il reconfigure"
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
  local before dev dev2 c1 c2
  [[ -n ${V1:-} ]] || t_BLK_02
  vm_ensure t1 --host "${NODES[0]}" || { chk "VM" false; return; }
  vm_wait_ssh t1 240
  vol_wait "$V1" available 60
  before=$(vm_disks t1)
  evo attach server add volume "$P-t1" "$V1"
  chk "volume in-use" vol_wait "$V1" in-use 60
  # FIX: il device compare nella VM qualche secondo dopo "in-use": lo si attende invece di sleep 3
  wait_for 30 2 vm_has_new_disk t1 "$before"; dev=$(vm_new_disk t1 "$before")
  [[ -n $dev ]] || { chk "device del volume visibile nella VM" false; return; }
  # FIX: scrittura e rilettura a blocchi (dd), senza filesystem: non dipende da mkfs.ext3 nell'immagine
  ev_run scrivi "scrittura sul volume ($dev)" vm_exec t1 "dd if=/dev/urandom of=/tmp/os-dato bs=64k count=16 2>/dev/null && sudo dd if=/tmp/os-dato of=$dev bs=64k conv=fsync 2>/dev/null && md5sum /tmp/os-dato"
  c1=$(awk '{print $1}' <<<"$LAST"); chk "scrittura riuscita" last_rc0
  evo stacca server remove volume "$P-t1" "$V1"
  # FIX: prima sleep 5: se il distacco non era finito il riattacco falliva ("volume in-use")
  chk "volume di nuovo available dopo il distacco" vol_wait "$V1" available 90
  before=$(vm_disks t1)
  evo riattacca server add volume "$P-t1" "$V1"
  chk "volume di nuovo in-use" vol_wait "$V1" in-use 60
  wait_for 30 2 vm_has_new_disk t1 "$before"; dev2=$(vm_new_disk t1 "$before")
  # FIX: dopo il riattacco il device puo' cambiare nome (es. /dev/vdc): si usa quello nuovo
  info "device prima: $dev, dopo il riattacco: ${dev2:-nessuno}"
  ev_run rileggi "rilettura dopo il ricollegamento (${dev2:-?})" vm_exec t1 "sudo dd if=${dev2:-$dev} bs=64k count=16 2>/dev/null | md5sum"
  c2=$(awk '{print $1}' <<<"$LAST")
  chk "il dato resta (checksum $c1)" test -n "$c1" -a "$c1" == "$c2"
  evo stacca2 server remove volume "$P-t1" "$V1"
  vol_wait "$V1" available 90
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
  vm_up bm1 --host "$a"; vm_up obs_blk08 --host "$b"
  evo vol volume create --size 1 -f value -c id "$P-vm"; v=$LAST; res_add volume "$v"
  wait_for 60 3 bash -c "[[ \$(openstack volume show '$v' -f value -c status) == available ]]"
  evo attach server add volume "$P-bm1" "$v"; sleep 5
  vm_wait_ssh bm1 240; vm_wait_ssh obs_blk08 240; ip=$(vm_ip bm1)
  obs_ping_start obs_blk08 "$ip" 70; sleep 5
  # FIX (blocco 11): microversione 2.30 obbligatoria con --host (come CMP-10)
  evo migra --os-compute-api-version 2.30 server migrate --live-migration --host "$c" --wait "$P-bm1"
  chk "live migration con volume riuscita" last_rc0
  chk "la VM e' su $c" test "$(vm_host bm1)" == "$c"
  evo volume_stato volume show "$v" -f value -c status
  chk "il volume resta collegato (in-use)" test "$LAST" == in-use
  sleep 65; loss=$(obs_ping_loss obs_blk08); metric "perdita_ping" "${loss:-?}" "%"
  vm_down obs_blk08
}

reg BLK-09 L3 mut backup
t_BLK_09() {
  local v b
  if [[ ${HAVE_CINDER_BACKUP} == auto ]]; then openstack volume service list -f value -c Binary | grep -q cinder-backup && HAVE_CINDER_BACKUP=yes || HAVE_CINDER_BACKUP=no; fi
  [[ $HAVE_CINDER_BACKUP == yes ]] || { skip "cinder-backup non attivo (enable_cinder_backup)"; return; }
  [[ -n ${V1:-} ]] || t_BLK_02
  wait_for 60 3 bash -c "[[ \$(openstack volume show '$V1' -f value -c status) == available ]]"
  # FIX: il nome va con --name (posizionale c'e' solo il volume): la CLI rifiutava il comando e il test
  # attendeva comunque 2 x 600 s. Ora si controlla l'esito della creazione prima di qualsiasi attesa.
  evo backup volume backup create --force --name "$P-b1" -f value -c id "$V1"; b=$LAST
  chk "richiesta di backup accettata" bash -c '[[ $1 == 0 && -n $2 ]]' _ "$LAST_RC" "$b" || return
  res_add backup "$b"
  wait_for 600 5 bash -c "[[ \$(openstack volume backup show '$b' -f value -c status) =~ ^(available|error)\$ ]]"
  chk "backup available" test "$(openstack volume backup show "$b" -f value -c status)" == available || return
  evo ripristina volume backup restore "$b" "$P-vrest"
  chk "richiesta di ripristino accettata" last_rc0 || return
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
  heat_cli_ok || return
  fx_image || { set_status ERROR "immagine non disponibile"; return; }
  heat_tpl "$RUN_DIR/stack.yaml" ""
  evo crea stack create --wait -t "$RUN_DIR/stack.yaml" --parameter "image=$FX_IMG" --parameter "flavor=$FLAVOR_TINY" "$P-s1"; res_add stack "$P-s1"
  evo stato stack show "$P-s1" -f value -c stack_status
  chk "stack CREATE_COMPLETE" test "$LAST" == CREATE_COMPLETE
}

reg ORC-03 L3 mut
t_ORC_03() {
  heat_cli_ok || return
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
  heat_cli_ok || return
  cat >"$RUN_DIR/stack-ko.yaml" <<EOF
heat_template_version: 2021-04-16
resources:
  net: {type: OS::Neutron::Net, properties: {name: $P-knet}}
  subnet: {type: OS::Neutron::Subnet, properties: {network: {get_resource: net}, cidr: "300.0.0.0/24", name: $P-ksub}}
EOF
  evo crea stack create --wait -t "$RUN_DIR/stack-ko.yaml" "$P-sko"; res_add stack "$P-sko"
  # FIX: Heat puo' rifiutare il CIDR gia' in validazione (HTTP 400): lo stack non nasce e prima
  # "stack show" vuoto dava FAIL. Entrambi i casi sono un errore gestito correttamente.
  if openstack stack show "$P-sko" -f value -c id >/dev/null 2>&1; then
    evo stato stack show "$P-sko" -f value -c stack_status
    chk "stack in errore (CREATE_FAILED)" test "$LAST" == CREATE_FAILED
    evo cancella stack delete -y --wait "$P-sko"
  else
    LAST="$LAST_ERR"
    chk "template rifiutato in validazione con un errore esplicito" last_has '[Ii]nvalid|ERROR|[Ee]rror|400|[Bb]ad [Rr]equest'
  fi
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
  evo attach server add volume "$P-t1" "$v"
  # FIX: attesa dello stato invece di sleep 6 (l'attach di un volume cifrato richiede piu' tempo)
  chk "volume cifrato collegabile" vol_wait "$v" in-use 120
  evo stacca server remove volume "$P-t1" "$v"
  vol_wait "$v" available 90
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
  if ! nx "$KOLLA_HOST" "grep -Eq '^enable_skyline: *[\"]?yes[\"]?' /etc/kolla/globals.yml" 2>/dev/null; then skip "Skyline non abilitato (enable_skyline) nel deploy"; return; fi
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
  # FIX: la ricerca era su tutto il cloud: in esercizio un'altra rete con lo stesso CIDR (stesso gateway)
  # faceva credere che la subnet di prova avesse gia' un router. Senza router il VIP OVN non risponde
  # all'ARP ("No route to host" dal client). Ora si cerca il gateway solo nella subnet di prova.
  if openstack port list -f value -c id --fixed-ip subnet="$FX_SUB",ip-address="$gw" | grep -q .; then return 0; fi
  # FIX: l'etichetta era doppia ("evo router create router create"): il client riceveva "create router create"
  # e stampava l'aiuto. Il ramo non era mai stato eseguito prima del 2 dicembre (vedi la ricerca del gateway).
  evo router router create -f value -c id "$P-lbr"; rid=$LAST
  chk "router per il VIP creato" bash -c '[[ $1 == 0 && -n $2 ]]' _ "$LAST_RC" "$rid" || return 1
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

# diagnosi del data-plane di LBA-03 (blocco 14): separa "backend che non rispondono" da "LB che non inoltra"
lba03_diagnosi() {   # lba03_diagnosi VIP
  local vip=$1 i ip ok=0 nid c=${CONTROLS[0]:-${NODES[0]}}
  for i in w1 w2; do
    ip=$(vm_ip "$i")
    ev_run "diretto_$i" "richiesta HTTP diretta da lbc al membro $i ($ip:80), senza LB" vm_exec lbc \
      "http_proxy= https_proxy= all_proxy= no_proxy='*' wget -q -O- -T 4 http://$ip/ 2>&1"
    if grep -q "$i" <<<"$LAST"; then ok=$((ok+1)); info "membro $i ($ip) risponde direttamente al client"
    else info "membro $i ($ip) NON risponde direttamente al client: ${LAST:0:120}"; fi
  done
  nid=$(openstack network show "$FX_NETID" -f value -c id 2>/dev/null)
  evn "$c" ovn_lb "docker exec ovn_nb_db ovn-nbctl --no-leader-only lb-list; echo '--- load balancer sullo switch neutron-$nid'; docker exec ovn_nb_db ovn-nbctl --no-leader-only ls-lb-list neutron-$nid"
  evn "$c" ovn_service_monitor "docker exec ovn_sb_db ovn-sbctl --no-leader-only --columns=ip,port,logical_port,status list service_monitor"
  if (( ok == 2 )); then
    # FIX (blocco 17): in lab il 4/12 (run 1228) membri raggiungibili e service_monitor online, ma il VIP in
    # timeout; in produzione il 2/12 lo stesso scenario passava. Si raccoglie quanto serve per distinguere
    # "ARP del VIP senza risposta" (porta VIP DOWN/unbound, NB_Global ignore_lsp_down) da "NAT/conntrack".
    local vp vmac lp lmac lip arp
    vp=$(openstack loadbalancer show "$LB_ID" -f value -c vip_port_id 2>/dev/null)
    ev_run porta_vip "porta del VIP $vip: stato, binding e MAC" openstack port show "$vp" -f yaml -c id -c status -c device_owner -c binding_host_id -c binding_vif_type -c mac_address -c fixed_ips
    vmac=$(grep -Eo '([0-9a-f]{2}:){5}[0-9a-f]{2}' <<<"$LAST" | head -n1)
    evn "$c" ovn_porta_vip "echo '--- lsp-get-up / lsp-get-addresses / lsp-get-type $vp'; docker exec ovn_nb_db ovn-nbctl --no-leader-only lsp-get-up $vp; docker exec ovn_nb_db ovn-nbctl --no-leader-only lsp-get-addresses $vp; docker exec ovn_nb_db ovn-nbctl --no-leader-only lsp-get-type $vp; echo '--- NB_Global options'; docker exec ovn_nb_db ovn-nbctl --no-leader-only get NB_Global . options; echo '--- chassis'; docker exec ovn_sb_db ovn-sbctl --no-leader-only --columns=name,hostname list Chassis"
    ev_run arp_client "tabella ARP di lbc dopo una richiesta al VIP" vm_exec lbc \
      "http_proxy= https_proxy= all_proxy= no_proxy='*' wget -q -O /dev/null -T 3 http://$vip/ 2>/dev/null; cat /proc/net/arp"
    arp=$(awk -v v="$vip" '$1==v{print $4}' <<<"$LAST")
    read -r lp lmac < <(openstack port list --server "$P-lbc" -f value -c ID -c "MAC Address" 2>/dev/null | head -n1)
    lip=$(vm_ip lbc)
    if [[ -n $lp && -n $lmac && -n $vmac ]]; then
      # ovn-trace legge il DB sud dai remote del cluster (quelli di ovn-controller): sul socket locale di un
      # follower non si collegherebbe; timeout per non bloccare il test
      # FIX (blocco 18): in lab ovn-controller usa i relay del DB sud (porta 16641), che non possono essere
      # leader: ovn-trace falliva con "relay database server cannot be a leader". Si usa il DB sud vero
      # (porta OVN_SB_PORT, default 6642) sugli stessi indirizzi.
      local sb="sb=\$(docker exec openvswitch_vswitchd ovs-vsctl get Open_vSwitch . external_ids:ovn-remote | tr -d '\"' | sed -E 's/:(16641|${OVN_SB_RELAY_PORT:-16641})(,|\$)/:${OVN_SB_PORT:-6642}\2/g'); timeout 30 docker exec ovn_sb_db ovn-trace --db=\"\$sb\""
      evn "$c" ovn_trace_arp "$sb --minimal neutron-$nid 'inport==\"$lp\" && eth.src==$lmac && eth.dst==ff:ff:ff:ff:ff:ff && arp.op==1 && arp.sha==$lmac && arp.spa==$lip && arp.tha==00:00:00:00:00:00 && arp.tpa==$vip' 2>&1 | tail -n 40"
      # FIX (blocco 21): senza --lb-dst ovn-trace si ferma a ct_lb_mark; con il primo membro segue il pacchetto
      # dopo il DNAT fino alla porta di uscita
      evn "$c" ovn_trace_tcp "$sb --minimal --ct=new --lb-dst=$(vm_ip w1):80 neutron-$nid 'inport==\"$lp\" && eth.src==$lmac && eth.dst==$vmac && ip4.src==$lip && ip4.dst==$vip && ip.ttl==64 && tcp.src==40000 && tcp.dst==80' 2>&1 | tail -n 40"
    fi
    if [[ -z $arp || $arp == 00:00:00:00:00:00 ]]; then
      note "diagnosi LBA-03: i membri rispondono direttamente ma il client non risolve il MAC del VIP $vip (ARP senza risposta): vedere porta_vip e ovn_porta_vip (porta DOWN, ignore_lsp_down) e ovn_trace_arp"
    else
      note "diagnosi LBA-03: il client risolve il MAC del VIP $vip ($arp) ma le connessioni non arrivano ai membri: NAT/conntrack del load balancer OVN sul nodo, vedere ovn_trace_tcp, ovn_lb e ovn_service_monitor"
    fi
  else
    note "diagnosi LBA-03: $((2-ok)) membri su 2 non rispondono nemmeno direttamente: web server dei membri o security group, non il load balancer"
  fi
}
# FIX (blocco 18): LBA-03 provava il VIP solo da un client nella stessa subnet. La demo (e l'uso reale)
# passa dal router (FIP -> router -> LB): ora un secondo client, lbr, su un'altra subnet collegata allo
# stesso router, interroga il VIP. Risultato in LBA03_ROUTED (risposte), 1 se non provato.
lba03_routed() {   # lba03_routed VIP
  local vip=$1 gw rid nid sid
  LBA03_ROUTED=""
  gw=$(openstack subnet show "$FX_SUB" -f value -c gateway_ip 2>/dev/null)
  # FIX (blocco 21): "port list" non ha la colonna device_id (il 7/12 in lab rid era vuoto e il passo veniva
  # saltato anche con il router presente): si prende la porta del gateway e poi il suo device_id
  local gp; gp=$(openstack port list -f value -c ID --fixed-ip subnet="$FX_SUB",ip-address="$gw" 2>/dev/null | head -n1)
  [[ -n $gp ]] && rid=$(openstack port show "$gp" -f value -c device_id 2>/dev/null)
  [[ -n $rid ]] || { info "nessun router sulla subnet del VIP: client su un'altra subnet non provato"; return 1; }
  evo rete_client2 network create "$P-lbnet2" -f value -c id; nid=$LAST
  [[ $LAST_RC == 0 && -n $nid ]] || return 1
  res_add network "$nid"
  evo subnet_client2 subnet create --network "$nid" --subnet-range "${LB_CIDR2:-10.81.0.0/24}" "$P-lbsub2" -f value -c id; sid=$LAST
  [[ $LAST_RC == 0 && -n $sid ]] || return 1
  res_add subnet "$sid"
  evo router_client2 router add subnet "$rid" "$sid"
  [[ $LAST_RC == 0 ]] || return 1
  res_add routersub "$rid:$sid"
  vm_up lbr --net "$P-lbnet2" --host-preferito "${NODES[2]:-${NODES[0]}}" || { info "client lbr non creato: $LAST"; return 1; }
  wait_for 240 5 vm_exec lbr true "$nid"
  ev_run vip_da_altra_subnet "5 richieste HTTP al VIP da lbr (altra subnet, tramite il router)" vm_exec lbr \
    "for k in 1 2 3 4 5; do http_proxy= https_proxy= all_proxy= no_proxy='*' wget -q -O- -T 4 http://$vip/; done 2>&1" "$nid"
  LBA03_ROUTED=$LAST
  vm_down lbr
  return 0
}
reg LBA-03 L3 mut octavia
t_LBA_03() {
  lba_ready || return
  [[ -n ${LB_ID:-} ]] || t_LBA_02
  [[ -n ${LB_ID:-} ]] || return
  lba_router || { set_status ERROR "router per il VIP OVN non disponibile"; return; }
  local i vip names proto alg health
  # FIX (blocco 15): per LBA-03 l'host delle VM non conta (il LB OVN distribuisce su qualunque chassis):
  # gli host sono solo preferiti, cosi' un compute pieno non impedisce di provare il data-plane
  printf '#!/bin/sh\nwhile true; do echo -e "HTTP/1.1 200 OK\\r\\n\\r\\n$(hostname)" | nc -l -p 80; done &\n' >"$RUN_DIR/web.sh"
  vm_up w1 --user-data "$RUN_DIR/web.sh" --host-preferito "${NODES[0]}" || { chk "creazione VM w1 ($LAST)" false; return; }
  vm_up w2 --user-data "$RUN_DIR/web.sh" --host-preferito "${NODES[1]}" || { chk "creazione VM w2 ($LAST)" false; return; }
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
  # DAVE: le richieste vengono generate DENTRO le VM, quindi sulla rete tenant:
  # non passano dalla rete di management ne' dal proxy HTTP dell'ambiente.
  # Due VM = due IP sorgente diversi, sufficienti per variare l'hash SOURCE_IP_PORT.
  # DAVE: verifica API-based, come da procedura test_lab: listener/pool/membri
  # con operating_status ONLINE. Il data-plane HTTP non e' garantito in questo
  # ambiente (porta 80 bloccata a monte), quindi le risposte restano evidenza
  # informativa e non fanno fallire il test.
  ev_run membri_stato "stato membri dopo health monitor" openstack loadbalancer member list "$P-p1"
  chk "due membri ONLINE" test "$(grep -c ONLINE <<<"$LAST")" -ge 2
  # FIX: le richieste partivano dai membri stessi (w1 -> VIP -> w1 e' un hairpin, che OVN gestisce
  # solo con hairpin_snat) e l'esito non contava: il LB poteva non inoltrare nulla e il test passava.
  # Ora un client separato (lbc, non membro) fa 10 richieste; con LBA_DATAPLANE=no resta informativo.
  names=""
  if vm_up lbc --host-preferito "${NODES[2]:-${NODES[0]}}" && vm_wait_ssh lbc 240; then
    ev_run vip_da_client "10 richieste HTTP al VIP da lbc (non membro)" vm_exec lbc \
      "for k in 1 2 3 4 5 6 7 8 9 10; do http_proxy= https_proxy= all_proxy= no_proxy='*' wget -q -O- -T 4 http://$vip/; done 2>&1"
    names=$LAST
    # FIX (blocco 14): in lab il 4/12 il VIP non rispondeva e dalle evidenze non si capiva se
    # mancassero i backend o l'inoltro del LB. Se il VIP non risponde a tutte le richieste, il client
    # interroga direttamente i membri e si salvano load balancer e service monitor di OVN.
    if ! grep -q "w1" <<<"$names" || ! grep -q "w2" <<<"$names"; then lba03_diagnosi "$vip"; fi
  fi
  vm_down lbc
  echo "$names" >"$T_DIR/${T_ID}_risposte.txt"; echo "$T_DIR/${T_ID}_risposte.txt" >>"$T_DIR/files.lst"
  if [[ ${LBA_DATAPLANE:-yes} == yes ]]; then
    chk "il VIP risponde via HTTP al client" bash -c 'grep -q "w[12]" <<<"$1"' _ "$names"
    chk "risposte da entrambi i membri (w1 e w2)" bash -c 'grep -q "w1" <<<"$1" && grep -q "w2" <<<"$1"' _ "$names"
  else
    note "LBA_DATAPLANE=no: risposte HTTP solo informative ($(grep -c 'w[12]' <<<"$names") su 10)"
  fi
  if [[ ${LBA_ROUTED:-yes} == yes ]] && lba03_routed "$vip"; then
    if [[ ${LBA_DATAPLANE:-yes} == yes ]]; then
      chk "il VIP risponde a un client su un'altra subnet, tramite il router" bash -c 'grep -q "w[12]" <<<"$1"' _ "$LBA03_ROUTED"
    else
      note "LBA_DATAPLANE=no: client su altra subnet $(grep -c 'w[12]' <<<"$LBA03_ROUTED") risposte su 5"
    fi
  fi
  # DAVE: libera subito le VM di prova: restare vive fino alla cleanup finale
  # puo' far fallire la creazione dell'osservatore MSK-03 sullo stesso compute.
  # FIX: LBA-05 interroga il VIP via FIP dal client esterno: se deve farlo, i backend servono ancora
  if declare -F selected >/dev/null && selected LBA-05 && [[ -n ${EXT_CLIENT_HOST:-} ]]; then
    note "w1/w2 mantenute per LBA-05 (le libera LBA-05)"
  else
    vm_down w1; vm_down w2
  fi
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
  vm_down w1; vm_down w2
}
