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
# L1 - Infrastruttura e sistema operativo (HW), rete fisica e logica (NET)

reg HW-01 L1 safe
t_HW_01() {
  local n out s c r d
  for n in "${NODES[@]}"; do
    evn "$n" inventario 'lscpu; echo "--- free"; free -g; echo "--- lsblk"; lsblk -d -b -n -o NAME,SIZE,TYPE,ROTA,MODEL'
    out=$LAST
    s=$(awk -F: '/^Socket\(s\)/{gsub(/ /,"",$2);print $2}' <<<"$out")
    c=$(awk -F: '/^Core\(s\) per socket/{gsub(/ /,"",$2);print $2}' <<<"$out")
    r=$(awk '/^Mem:/{print $2}' <<<"$out")
    d=$(awk -v e="$EXP_DISK_GB" '$3=="disk"{g=$2/1e9; if(g>e*0.85 && g<e*1.15) n++} END{print n+0}' <<<"$out")
    chk_hw "$n: socket = $EXP_SOCKETS (rilevati $s)" num_eq "${s:-0}" "$EXP_SOCKETS"
    chk_hw "$n: core per socket = $EXP_CORES_PER_SOCKET (rilevati $c)" num_eq "${c:-0}" "$EXP_CORES_PER_SOCKET"
    chk_hw "$n: RAM >= 90% di $EXP_RAM_GB GB (rilevati $r GB)" num_ge "${r:-0}" "$(awk -v e="$EXP_RAM_GB" 'BEGIN{print e*0.9}')"
    chk_hw "$n: almeno $EXP_DISKS dischi da ~$EXP_DISK_GB GB (rilevati $d)" num_ge "${d:-0}" "$EXP_DISKS"
  done
}

reg HW-02 L1 safe
t_HW_02() {
  local n
  for n in "${NODES[@]}"; do
    evn "$n" lsblk 'lsblk -d -o NAME,SIZE,ROTA,MODEL,TYPE'
    chk "$n: nessun virtual disk RAID nei modelli" last_not 'RAID|VIRTUAL|Virtual Disk|LOGICAL VOLUME'
    chk_hw "$n: almeno $EXP_DISKS dischi visibili singolarmente" num_ge "$(grep -c ' disk' <<<"$LAST")" "$EXP_DISKS"
  done
  if have_ipmi; then
    for n in "${NODES[@]}"; do
      ev "redfish_sistemi_$n" redfish "$n" /redfish/v1/Systems
      info "$n: elenco dei sistemi Redfish salvato in evidenza (verificare dal BMC l'assenza di volumi RAID)"
    done
  else
    info "stato in BMC non interrogato (credenziali IPMI/Redfish non configurate): verificare a mano la modalita' Non-RAID"
  fi
}

reg HW-03 L1 safe
t_HW_03() {
  local n
  for n in "${NODES[@]}"; do
    evn "$n" kvm 'ls -l /dev/kvm; lscpu | grep -Ei "virtualization|model name"; grep -cE "vmx|svm" /proc/cpuinfo'
    chk_hw "$n: /dev/kvm presente" last_has '/dev/kvm'
    chk_hw "$n: estensioni di virtualizzazione attive (vmx/svm)" last_has 'Virtualization:.*(VT-x|AMD-V)'
  done
}

reg HW-04 L1 safe
t_HW_04() {
  local n m ref="" cur
  for n in "${NODES[@]}"; do
    evn "$n" hostname 'hostname; hostname -s; getent hosts '"${NODES[*]}"
    chk "$n: hostname breve (senza dominio)" last_eval '[[ "$(head -n1 <<<"$LAST")" == "'"$n"'" ]]'
    # FIX: si escludono le righe di loopback (127.0.1.1 nodeXX di Ubuntu, diversa su ogni nodo) e si
    # cerca il nome come parola intera solo nelle righe di getent, non in quelle di hostname
    cur=$(tail -n +3 <<<"$LAST" | grep -v '^127\.' | sort)
    [[ -z $ref ]] && ref=$cur
    chk "$n: risoluzione dei nomi identica agli altri nodi" test "$cur" == "$ref"
    for m in "${NODES[@]}"; do chk "$n: risolve $m (indirizzo non di loopback)" bash -c 'grep -qw -- "$1" <<<"$2"' _ "$m" "$cur"; done
  done
}

reg HW-05 L1 safe
t_HW_05() {
  local n off leap
  for n in "${NODES[@]}"; do
    evn "$n" chrony 'chronyc tracking'
    leap=$(awk -F: '/^Leap status/{gsub(/ /,"",$2);print $2}' <<<"$LAST")
    off=$(awk '/^System time/{print $4*1000}' <<<"$LAST")
    chk "$n: orologio sincronizzato (leap status: ${leap:-?})" test "${leap:-}" == Normal
    chk "$n: offset < ${CHRONY_MAX_OFFSET_MS} ms (rilevato ${off:-?} ms)" num_le "${off:-9999}" "$CHRONY_MAX_OFFSET_MS"
  done
}

reg HW-06 L1 safe
t_HW_06() {
  local n m
  for m in "${NODES[@]}"; do
    ev "da_runner_a_$m" ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$SSH_USER@$m" true
    chk "SSH a chiave dal runner verso $m" last_rc0
  done
  for m in "${NODES[@]}"; do
    evn "$KOLLA_HOST" "da_${KOLLA_HOST}_a_$m" "ssh -i $KOLLA_SSH_KEY -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@$m true"
    chk "SSH a chiave da $KOLLA_HOST verso $m, senza password" last_rc0
  done
}

reg HW-07 L1 safe
t_HW_07() {
  local n d np
  for n in "${NODES[@]}"; do
    evn "$n" layout 'lsblk -o NAME,SIZE,TYPE,MOUNTPOINTS; echo "--- df"; df -h /var/lib/docker /var/log; echo "--- findmnt"; findmnt -n -o TARGET,SOURCE /var/lib/docker /var/log /'
    chk_hw "$n: /var/lib/docker su volume dedicato" last_eval 'awk "/--- findmnt/{f=1;next}f" <<<"$LAST" | grep -q "^/var/lib/docker"'
    chk_hw "$n: /var/log su volume dedicato" last_has '/var/log'
    evn "$n" dischi_senza_partizioni 'for d in $(lsblk -dn -b -o NAME,SIZE,TYPE | awk -v e='"$EXP_DISK_GB"' '"'"'$3=="disk" && $2/1e9>e*0.85 && $2/1e9<e*1.15{print $1}'"'"'); do echo "$d $(lsblk -n -o TYPE /dev/$d | grep -c part)"; done'
    chk_hw "$n: almeno un disco dati senza partizioni (disco 2)" last_eval 'awk "\$2==0{f=1} END{exit !f}" <<<"$LAST"'
  done
}

reg HW-08 L1 safe
t_HW_08() {
  local n u c
  if [[ -n ${SUITE_EGRESS_CMD:-} ]]; then
    evk egress_suite "$SUITE_EGRESS_CMD"
    chk "controllo di egress della suite riuscito" last_rc0
    return
  fi
  for n in "${NODES[@]}"; do
    ## DAVE - egress: mostra se la prova passa dal proxy
    evn "$n" egress 'for u in '"$EGRESS_URLS"'; do c=$(curl -s -o /dev/null -m 10 -w "%{http_code}" -I "$u") ; echo "$u -> HTTP ${c:-000}"; done; echo "--- proxy: ${https_proxy:-${http_proxy:-nessuno (uscita diretta)}}"; echo "--- ntp/dns"; getent hosts quay.io | head -n1; chronyc sources 2>/dev/null | head -n6'
    ## DAVE
    chk "$n: tutte le destinazioni raggiungibili" last_not 'HTTP 000'
  done
}

# ------------------------------------------------------------------ NET

reg NET-01 L1 safe bm
# FIX (blocco 11): bastava "MII Status: up" sui due slave. In produzione bond1 di node01 e node02 aveva
# un solo slave nell'aggregatore attivo (cavi incrociati tra i port-channel dello switch) e NET-01
# risultava PASS. Ora si controlla anche che tutti gli slave stiano nell'aggregatore attivo e che
# vedano lo stesso port-channel (stessa chiave LACP del partner).
bond_lacp() {   # analizza $LAST (/proc/net/bonding/BOND): imposta BL_SLAVE BL_PORTE BL_FUORI BL_CHIAVI
  local r
  r=$(awk '
    /^Active Aggregator Info:/ { act=1; next }
    act && /Aggregator ID:/    { aid=$NF }
    act && /Number of ports:/  { np=$NF }
    /^Slave Interface:/        { act=0; s=$3; ns++; sl[ns]=s; inp=0; next }
    s != "" && /^Aggregator ID:/ { ag[s]=$NF }
    s != "" && /details partner lacp pdu:/ { inp=1 }
    s != "" && inp && /oper key:/ { pk[s]=$NF; inp=0 }
    END {
      fuori=""; nk=0
      for (i=1;i<=ns;i++) { x=sl[i]; if (ag[x] != aid) fuori=fuori (fuori==""?"":",") x
        if (pk[x] != "" && !(pk[x] in vist)) { vist[pk[x]]=1; nk++; chiavi=chiavi (chiavi==""?"":",") pk[x] } }
      printf "%d|%d|%s|%s|%d\n", ns, np, fuori, chiavi, nk
    }' <<<"$LAST")
  IFS='|' read -r BL_SLAVE BL_PORTE BL_FUORI BL_CHIAVI BL_NCHIAVI <<<"$r"
}
t_NET_01() {
  local n b
  for n in "${NODES[@]}"; do
    for b in "$BOND_API" "$BOND_CEPH"; do
      evn "$n" "bond_$b" "cat /proc/net/bonding/$b"
      chk "$n/$b: modo 802.3ad" last_has 'IEEE 802.3ad'
      chk "$n/$b: due slave con MII Status up" test "$(grep -c '^MII Status: up' <<<"$LAST")" -ge 3
      chk "$n/$b: partner LACP presente" last_eval '! grep -q "Partner Mac Address: 00:00:00:00:00:00" <<<"$LAST" && grep -q "Partner Mac Address" <<<"$LAST"'
      bond_lacp
      chk "$n/$b: tutti gli slave nell'aggregatore attivo (porte attive ${BL_PORTE:-0} su ${BL_SLAVE:-0}${BL_FUORI:+, fuori: $BL_FUORI})" \
        test -z "$BL_FUORI" -a "${BL_PORTE:-0}" -eq "${BL_SLAVE:-0}" -a "${BL_SLAVE:-0}" -ge 2
      chk "$n/$b: slave sullo stesso port-channel dello switch (chiavi LACP del partner: ${BL_CHIAVI:-nessuna})" \
        test "${BL_NCHIAVI:-0}" -eq 1
    done
  done
}

reg NET-02 L1 safe bm
t_NET_02() {
  local n v b
  declare -A map=([$VLAN_MGMT]=$BOND_API [$VLAN_OVL]=$BOND_API [$VLAN_EXT]=$BOND_API [$VLAN_CPUB]=$BOND_CEPH [$VLAN_CCLU]=$BOND_CEPH)
  declare -A nm=([$VLAN_MGMT]=$IFN_MGMT [$VLAN_OVL]=$IFN_OVL [$VLAN_EXT]=$IFN_EXT [$VLAN_CPUB]=$IFN_CPUB [$VLAN_CCLU]=$IFN_CCLU)
  for n in "${NODES[@]}"; do
    for v in "${!map[@]}"; do
      b=${map[$v]}
      evn "$n" "vlan$v" "ip -d link show ${nm[$v]}"
      chk "$n: ${nm[$v]} con ID $v" last_has "802.1Q id $v"
      chk "$n: ${nm[$v]} appartiene a $b" last_has "${nm[$v]}@$b"
    done
  done
}

reg NET-03 L1 safe bm
t_NET_03() {
  local n v want m
  for n in "${NODES[@]}"; do
    evn "$n" mtu 'ip -o link show'
    local -A nm=([$VLAN_MGMT]=$IFN_MGMT [$VLAN_OVL]=$IFN_OVL [$VLAN_EXT]=$IFN_EXT [$VLAN_CPUB]=$IFN_CPUB [$VLAN_CCLU]=$IFN_CCLU)
    for v in $VLAN_OVL $VLAN_CPUB $VLAN_CCLU $VLAN_MGMT $VLAN_EXT; do
      m=$(sed -n "s/^[0-9]*: ${nm[$v]}[@:].* mtu \([0-9]*\).*/\1/p" <<<"$LAST" | head -n1)
      case $v in "$VLAN_OVL"|"$VLAN_CPUB"|"$VLAN_CCLU") want=9000;; *) want=1500;; esac
      chk "$n: ${nm[$v]} MTU $want (rilevato ${m:-assente})" test "${m:-0}" == "$want"
    done
  done
}

reg NET-04 L1 safe bm
t_NET_04() {
  local n p i net ipx
  for n in "${NODES[@]}"; do
    p=$(peer_of "$n"); i=$(node_idx "$p")
    for net in "$NET_CPUB" "$NET_OVL" "$NET_CCLU"; do
      ipx=$(net_ip "$net" "$i")
      evn "$n" "jumbo_${net##*.}" "ping -M do -s 8972 -c 3 -W 2 $ipx"
      chk "$n -> $ipx: ping -s 8972 senza perdita" last_has ' 0% packet loss'
      evn "$n" "oltre_${net##*.}" "ping -M do -s 8973 -c 2 -W 2 $ipx"
      chk "$n -> $ipx: con -s 8973 deve fallire" last_rc
    done
  done
}

reg NET-05 L1 safe bm
t_NET_05() {
  local n p ipx
  for n in "${NODES[@]}"; do
    p=$(peer_of "$n"); ipx=$(net_ip "$NET_MGMT" "$(node_idx "$p")")
    evn "$n" ping1500 "ping -M do -s 1472 -c 3 -W 2 $ipx"
    chk "$n -> $ipx: ping -s 1472 senza perdita" last_has ' 0% packet loss'
  done
}

reg NET-06 L1 safe bm
t_NET_06() {
  local n p ipx g
  for n in "${NODES[@]}"; do
    p=$(peer_of "$n"); ipx=$(net_ip "$NET_CPUB" "$(node_idx "$p")")
    if ! nx "$n" 'command -v iperf3' >/dev/null 2>&1 || ! nx "$p" 'command -v iperf3' >/dev/null 2>&1; then
      nx "$n" 'apt-get install -y -qq iperf3 >/dev/null 2>&1'; nx "$p" 'apt-get install -y -qq iperf3 >/dev/null 2>&1'
    fi
    if ! nx "$p" 'command -v iperf3' >/dev/null 2>&1; then skip "iperf3 non installabile sui nodi"; return; fi
    nx "$p" 'pkill iperf3; nohup iperf3 -s -1 -D >/dev/null 2>&1'; sleep 2
    evn "$n" "iperf_$p" "iperf3 -c $ipx -P 4 -t 10"
    # FIX: l'unita' ($7) era ignorata: "940 Mbits/sec" valeva 940 Gbit/s. Ora si converte in Gbit/s.
    g=$(awk 'function gb(v,u){ if(u~/^Kbits/) return v/1e6; if(u~/^Mbits/) return v/1e3; if(u~/^bits/) return v/1e9; return v }
             /\[SUM\].*receiver/{r=gb($6,$7)} /\[SUM\]/{l=gb($6,$7)} END{ if(r!="") printf "%.2f", r; else if(l!="") printf "%.2f", l }' <<<"$LAST")
    metric "banda_${n}_${p}" "${g:-0}" "Gbit/s"
    chk_hw "$n -> $p: banda vicina a ${EXP_LINK_GBPS} Gb/s (>= 80%)" num_ge "${g:-0}" "$(awk -v e="$EXP_LINK_GBPS" 'BEGIN{print e*0.8}')"
  done
}

reg NET-07 L1 intr bm
# FIX (blocco 11): il 18/11 su node02 uno slave di bond1 era gia' senza link e la prova ha abbattuto
# l'unico rimasto (bond giu', 79% di perdita). Ora prima della prova si verifica che il bond abbia
# due porte nell'aggregatore attivo; se e' gia' degradato la prova non viene eseguita (ERROR).
# Dopo il ripristino si attende (fino a NET07_RIENTRO s) che lo slave rientri nell'aggregatore.
net07_rientrato() { LAST=$(nx "$1" "cat /proc/net/bonding/$BOND_CEPH" 2>/dev/null); bond_lacp; [[ -z $BL_FUORI && ${BL_PORTE:-0} -ge 2 ]]; }
t_NET_07() {
  local n port pf loss pid
  n=$(other_node)
  evn "$n" bond_prima "cat /proc/net/bonding/$BOND_CEPH"
  bond_lacp
  if [[ -n $BL_FUORI || ${BL_PORTE:-0} -lt 2 ]]; then
    set_status ERROR "$n/$BOND_CEPH gia' degradato prima della prova (porte attive ${BL_PORTE:-0} su ${BL_SLAVE:-0}${BL_FUORI:+, fuori: $BL_FUORI}): abbattere uno slave isolerebbe il nodo. Correggere il bond (vedi NET-01) e rilanciare"
    return
  fi
  evn "$n" slave "cat /sys/class/net/$BOND_CEPH/bonding/slaves"
  port=$(awk '{print $1}' <<<"$LAST")
  [[ -n $port ]] || { set_status ERROR "slave di $BOND_CEPH non trovato su $n"; return; }
  info "link abbattuto: $n:$port (bond $BOND_CEPH); ripristino automatico dopo 20 s"
  pf=$T_DIR/${T_ID}_ping_durante.txt
  ping -i 0.2 -c 150 -W 1 "$(net_ip "$NET_CPUB" "$(node_idx "$n")")" >"$pf" 2>&1 &
  pid=$!
  nx "$n" "nohup bash -c 'sleep 2; ip link set $port down; sleep 20; ip link set $port up' >/dev/null 2>&1 &"
  sleep 9
  evn "$n" bond_durante "cat /proc/net/bonding/$BOND_CEPH"
  chk "durante la prova il bond resta attivo con uno slave" last_has 'MII Status: up'
  chk "durante la prova uno slave risulta down" last_has 'MII Status: down'
  wait "$pid"; echo "$pf" >>"$T_DIR/files.lst"
  loss=$(grep -Eo '[0-9.]+% packet loss' "$pf" | cut -d% -f1)
  chk "perdita di pacchetti <= 10% (rilevata ${loss:-?}%)" num_le "${loss:-100}" 10
  sleep 5
  evn "$n" ripristino "cat /proc/net/bonding/$BOND_CEPH"
  chk "ripristino: due slave up" test "$(grep -c '^MII Status: up' <<<"$LAST")" -ge 3
  wait_for "${NET07_RIENTRO:-90}" 5 net07_rientrato "$n"
  evn "$n" aggregatore_finale "cat /proc/net/bonding/$BOND_CEPH"
  bond_lacp
  chk "ripristino: entrambi gli slave di nuovo nell'aggregatore LACP entro ${NET07_RIENTRO:-90} s${BL_FUORI:+ (fuori: $BL_FUORI)}" \
    test -z "$BL_FUORI" -a "${BL_PORTE:-0}" -ge 2
}

reg NET-08 L1 man bm
t_NET_08() {
  manual "Concordare con chi opera la rete la disabilitazione delle porte verso UNO dei due switch di accesso.
Durante la prova, da ogni nodo:
  cat /proc/net/bonding/bond0 /proc/net/bonding/bond1     # ciascun bond deve restare attivo con 1 slave
  curl -s http://$VIP:5000/v3 ; ceph -s                    # API e Ceph senza interruzione
Salvare le uscite e registrare l'esito con:  acceptance_test.sh --run-id <RUN_ID> --out <cartella> --record NET-08=PASS:\"nota\""
}

reg NET-09 L1 mut bm
t_NET_09() {
  local n i
  n=$CEPH_HOST
  evc img_crea "rbd create vms/$P-n9 --size 256M"; res_add rbd "vms/$P-n9"
  nx "$n" "rm -f /tmp/$P-tcpdump.txt; nohup bash -c 'timeout 25 tcpdump -ni $BOND_API -c 20 \"portrange 6800-7300\" >/tmp/$P-tcpdump.txt 2>&1' >/dev/null 2>&1 &"
  sleep 2
  evc rbd_bench "rbd bench --io-type write --io-size 4K --io-total 64M vms/$P-n9"
  sleep 3
  # DAVE: tcpdump scrive il riepilogo "N packets captured" solo quando termina.
  # Il vecchio codice faceva cat prima di pkill, quindi il summary non c'era mai
  # e il test dava FAIL anche con zero pacchetti Ceph su $BOND_API.
  evn "$n" tcpdump_bond0 "pkill -TERM tcpdump 2>/dev/null || true; for i in 1 2 3 4 5; do grep -q 'packets captured' /tmp/$P-tcpdump.txt && break; sleep 1; done; cat /tmp/$P-tcpdump.txt"
  chk "nessun pacchetto Ceph su $BOND_API" last_has '(^|[^0-9])0 packets captured'
  evc img_rm "rbd rm vms/$P-n9"
}

reg NET-10 L1 safe
t_NET_10() {
  ev ping_vip ping -c 3 -W 2 "$VIP"
  chk "il VIP $VIP risponde al ping" last_has ' 0% packet loss|[12] received'
  ev keystone curl -s -m 8 "http://$VIP:5000/v3"
  chk "Keystone restituisce il documento JSON di versione" last_has '"version"'
}

reg NET-11 L1 safe
# FIX (blocco 25): oltre alla default route si controlla da dove il nodo esce davvero verso internet
# ("ip route get"): verso un indirizzo pubblico, verso quay.io e verso il proxy (se configurato in
# /etc/environment) l'uscita deve essere l'interfaccia di management ($IFN_MGMT) con l'IP di management
# del nodo come sorgente. Una seconda default route su un'altra interfaccia (provider, storage) e' KO.
NET11_DEST=${NET11_DEST:-1.1.1.1}
NET11_CMD='echo "--- default"; ip -4 route show default
p=$(. /etc/environment 2>/dev/null; echo "${https_proxy:-${HTTPS_PROXY:-${http_proxy:-${HTTP_PROXY:-}}}}")
ph=$(echo "$p" | sed -E "s#^[a-zA-Z]+://##; s#^[^@]*@##; s#[:/].*##")
echo "--- proxy: ${ph:-nessuno}"
dd="@DEST@ $(getent ahostsv4 quay.io | awk "NR==1{print \$1}")"
[ -n "$ph" ] && dd="$dd $(getent ahostsv4 "$ph" | awk "NR==1{print \$1}")"
echo "--- uscita"
for d in $dd; do case $d in 127.*) continue;; esac; echo "$d => $(ip -4 route get "$d" 2>&1 | head -n1)"; done'
t_NET_11() {
  local n i src
  for i in "${!NODES[@]}"; do
    n=${NODES[$i]}
    evn "$n" route "ip route; ping -c 2 -W 2 $GW_MGMT"
    chk "$n: default via $GW_MGMT" last_has "default via $GW_MGMT"
    chk "$n: gateway di management raggiungibile" last_has '[12] received'
    src=$(net_ip "$NET_MGMT" "$i")
    evn "$n" uscita_internet "${NET11_CMD//@DEST@/$NET11_DEST}"
    chk "$n: ogni default route passa da $GW_MGMT su $IFN_MGMT" bash -c '
      d=$(awk "/^--- default/{f=1;next} /^---/{f=0} f" <<<"$1")
      [[ -n $d ]] && ! grep -v -- "via $2 dev $3\b" <<<"$d" | grep -q .' _ "$LAST" "$GW_MGMT" "$IFN_MGMT"
    chk "$n: verso internet esce da $IFN_MGMT con sorgente $src" bash -c '
      u=$(awk "/^--- uscita/{f=1;next} f" <<<"$1")
      [[ -n $u ]] && ! grep -v -- "dev $2 .*src $3\b" <<<"$u" | grep -q .' _ "$LAST" "$IFN_MGMT" "$src"
  done
}

reg NET-12 L1 safe ext
t_NET_12() {
  local p c host bad=0 out=""
  if [[ -n $EXT_CLIENT_HOST ]]; then
    ev_run api_dal_client "porte API dal client $EXT_CLIENT_HOST" ssh "${SSH_OPTS[@]}" "$EXT_CLIENT_HOST" \
      "for p in ${API_PORTS[*]}; do c=\$(curl -s -o /dev/null -m 6 -w '%{http_code}' http://$VIP:\$p/); echo \"porta \$p: HTTP \${c:-000}\"; done"
  elif [[ -z ${SELF:-} ]]; then
    ev_run api_dal_runner "porte API dal runner (bastion)" api_ports_ok
  else
    skip "eseguire dal bastion sulla rete tenant oppure impostare EXT_CLIENT_HOST"; return
  fi
  chk "tutte le porte API raggiungibili sul VIP" last_not 'HTTP 000|nessuna risposta'
}
