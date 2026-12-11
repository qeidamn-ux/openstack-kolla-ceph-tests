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
# Prestazioni (PRF), sicurezza (SCR), operativita' (OPS)

need_tv() { [[ -n $TESTVM_IMAGE ]] || { skip "serve TESTVM_IMAGE con fio/iperf3 (tools/make_testvm_image.sh)"; return 1; }; }
tv_vm() {  # tv_vm NOME NODO [flavor]
  vm_ensure "$1" --image "$TESTVM_IMAGE" --user "$TESTVM_USER" --flavor "${3:-$FLAVOR_SMALL}" --host "$2"
}

# ------------------------------------------------------------------ PRF
reg PRF-01 L4 safe
t_PRF_01() {
  local i n p
  for i in "${!NODES[@]}"; do
    n=${NODES[$i]}; p=$(peer_of "$n")
    evn "$n" "ping_ceph_$p" "ping -c 100 -i 0.2 -q $(net_ip $NET_CPUB $(node_idx $p))"
    chk "[$n -> $p] nessuna perdita" last_has ' 0% packet loss'
    metric "rtt_avg_${n}_${p}" "$(grep -Eo '= [0-9.]+/[0-9.]+' <<<"$LAST" | cut -d/ -f2)" ms
  done
}

reg PRF-02 L4 mut
t_PRF_02() {
  local img=$P-bench
  evc crea "rbd create volumes/$img --size 2G"; res_add rbd "volumes/$img"
  evc bench "rbd bench --io-type write --io-size 4K --io-threads 16 --io-total 1G volumes/$img 2>&1 | tail -n 8"
  chk "benchmark concluso" last_rc0
  local iops; iops=$(grep -Eo 'elapsed:.*ops/sec: *[0-9.]+|ops/sec: *[0-9.]+|IOPS: *[0-9.]+' <<<"$LAST" | grep -Eo '[0-9.]+$' | tail -n1)
  metric "rbd_write_iops_4k" "${iops:-?}" iops
  registrato "baseline rbd 4K write: ${iops:-?} IOPS"
}

fio_vol() {  # fio_vol VM PARAMETRI -> output in LAST; richiede un volume su /dev/vdb
  vm_exec "$1" "sudo fio --name=t --filename=/dev/vdb --direct=1 --time_based --group_reporting $2 --output-format=json"
}
prf_fio_setup() {
  local v; fx_all || return 1; need_tv || return 2
  tv_vm pf "${NODES[0]}" "$FLAVOR_MEDIUM" || return 1
  if [[ -z ${PF_VOL:-} ]]; then
    PF_VOL=$(openstack volume create --size 10 -f value -c id "$P-pfv") || return 1; res_add volume "$PF_VOL"
    wait_for 60 3 bash -c "[[ \$(openstack volume show '$PF_VOL' -f value -c status) == available ]]"
    openstack server add volume "$P-pf" "$PF_VOL"; sleep 5
  fi
  vm_wait_ssh pf 300
}
reg PRF-03 L4 mut tv
t_PRF_03() {
  prf_fio_setup; case $? in 2) return;; 1) set_status ERROR "fixture"; return;; esac
  ev_run fio4k "fio randrw 4k iodepth 32, 60 s" fio_vol pf "--rw=randrw --bs=4k --iodepth=32 --runtime=60"
  chk "fio terminato" last_rc0
  local r w lat
  r=$(pyj_s "d['jobs'][0]['read']['iops']"); w=$(pyj_s "d['jobs'][0]['write']['iops']"); lat=$(pyj_s "d['jobs'][0]['read']['clat_ns']['mean']/1e6")
  metric "iops_read_4k" "$r" iops; metric "iops_write_4k" "$w" iops; metric "lat_read_ms" "$lat" ms
  registrato "randrw 4k: read ${r} / write ${w} IOPS, latenza lettura ${lat} ms"
}
pyj_s() { LAST_JSON="$(sed -n '/^{/,$p' <<<"$LAST")" python3 -c 'import json,os,sys
d=json.loads(os.environ["LAST_JSON"]); print(round(float(eval(sys.argv[1])),2))' "$1" 2>/dev/null; }

reg PRF-04 L4 mut tv
t_PRF_04() {
  prf_fio_setup; case $? in 2) return;; 1) set_status ERROR "fixture"; return;; esac
  ev_run fioseq "fio seq read 1M iodepth 16, 60 s" fio_vol pf "--rw=read --bs=1M --iodepth=16 --runtime=60"
  local bw; bw=$(pyj_s "d['jobs'][0]['read']['bw']/1024")
  metric "banda_seq_MBs" "$bw" MB/s; registrato "lettura sequenziale: ${bw} MB/s"
}

iperf_pair() {  # iperf_pair NOMEA NOMEB -> Gbit/s
  vm_exec "$2" "pkill iperf3; nohup iperf3 -s -D >/dev/null 2>&1" >/dev/null; sleep 2
  ev_run iperf "iperf3 $1 -> $2 (20 s, 4 flussi)" vm_exec "$1" "iperf3 -c $(vm_ip $2) -t 20 -P 4 -J"
  pyj_s "d['end']['sum_received']['bits_per_second']/1e9"
}
reg PRF-05 L4 mut tv
t_PRF_05() {
  need_tv || return; fx_all || { set_status ERROR fixture; return; }
  tv_vm ia "${NODES[0]}" "$FLAVOR_MEDIUM"; tv_vm ib "${NODES[1]}" "$FLAVOR_MEDIUM"; vm_wait_ssh ia 300; vm_wait_ssh ib 300
  local g; g=$(iperf_pair ia ib); metric "banda_overlay_Gbps" "$g" Gbit/s; registrato "overlay Geneve tra host diversi: ${g} Gbit/s"
}
reg PRF-06 L4 mut tv
t_PRF_06() {
  need_tv || return; fx_all || { set_status ERROR fixture; return; }
  tv_vm ic "${NODES[0]}" "$FLAVOR_MEDIUM"; tv_vm id "${NODES[0]}" "$FLAVOR_MEDIUM"; vm_wait_ssh ic 300; vm_wait_ssh id 300
  local g; g=$(iperf_pair ic id); metric "banda_stesso_host_Gbps" "$g" Gbit/s; registrato "VM sullo stesso host: ${g} Gbit/s"
}

reg PRF-07 L4 mut
t_PRF_07() {
  local i t0 t sum=0 max=0 n=10
  fx_all || { set_status ERROR fixture; return; }
  for i in $(seq 1 $n); do
    t0=$(date +%s.%N)
    openstack server create --wait --flavor "$FLAVOR_TINY" --image "$FX_IMG" --network "$FX_NET" --key-name "$FX_KEY" --security-group "$FX_SG" "$P-sv$i" >/dev/null 2>&1 || { chk "creazione VM $i" false; break; }
    t=$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1f", b-a}')
    echo "vm$i $t" >>"$T_DIR/tempi.txt"; res_add server "$P-sv$i"
    sum=$(awk -v s="$sum" -v t="$t" 'BEGIN{print s+t}'); max=$(awk -v m="$max" -v t="$t" 'BEGIN{print (t>m)?t:m}')
  done
  echo "$T_DIR/tempi.txt" >>"$T_DIR/files.lst"
  metric "avvio_medio" "$(awk -v s="$sum" -v n="$n" 'BEGIN{printf "%.1f", s/n}')" s; metric "avvio_max" "$max" s
  registrato "avvio in serie di $n VM: medio $(awk -v s="$sum" -v n="$n" 'BEGIN{printf "%.1f", s/n}') s, massimo $max s"
  mass_delete sv
}

reg PRF-08 L4 mut heavy
t_PRF_08() {
  local n=${PRF8_VMS:-20} t0
  fx_all || { set_status ERROR fixture; return; }
  t0=$(date +%s); mass_create pp "$FLAVOR_TINY" "$n" "$n"
  metric "tempo_totale" "$(( $(date +%s) - t0 ))" s
  chk "tutte le $n VM ACTIVE" test "$MASS_ACTIVE" -eq "$n"
  chk "zero errori" test "$MASS_ERR" -eq 0
  note "creazione parallela di $n VM in $(( $(date +%s) - t0 )) s"
  mass_delete pp
}

reg PRF-09 L4 mut tv heavy
t_PRF_09() {
  prf_fio_setup; case $? in 2) return;; 1) set_status ERROR fixture; return;; esac
  local base load b l
  ev_run fio_base "latenza fio di riferimento" fio_vol pf "--rw=randread --bs=4k --iodepth=8 --runtime=30"
  base=$(pyj_s "d['jobs'][0]['read']['clat_ns']['mean']/1e6")
  vm_exec pf "sudo nohup fio --name=l --filename=/dev/vdb --direct=1 --rw=randread --bs=4k --iodepth=8 --time_based --runtime=90 --output=/tmp/l.json --output-format=json >/dev/null 2>&1 &" >/dev/null
  sleep 5; mass_create pc "$FLAVOR_TINY" 10 10; sleep 85
  ev_run fio_carico "latenza fio durante l'avvio di 10 VM" vm_exec pf "cat /tmp/l.json"
  load=$(pyj_s "d['jobs'][0]['read']['clat_ns']['mean']/1e6")
  metric "lat_base_ms" "$base" ms; metric "lat_carico_ms" "$load" ms
  registrato "latenza fio: ${base} ms a riposo, ${load} ms durante l'avvio di 10 VM"
  local h; for h in "${NODES[@]}"; do evn "$h" "dmesg_$h" "dmesg -T | grep -ci 'out of memory\|oom-kill' || true"; chk "[$h] nessun OOM kill" last_has '^0$'; done
  mass_delete pc
}

reg PRF-10 L4 safe
t_PRF_10() {
  local t0 fails
  t0=$(date +%s)
  ev_run token100 "100 emissioni di token in parallelo (20 alla volta)" bash -c 'seq 1 100 | xargs -P 20 -I{} sh -c "openstack token issue -f value -c id >/dev/null 2>&1 && echo ok || echo ko" | sort | uniq -c'
  fails=$(grep -E ' ko$' <<<"$LAST" | awk '{print $1}')
  chk "nessun errore" test "${fails:-0}" -eq 0
  metric "durata_100_token" "$(( $(date +%s) - t0 ))" s
  evn "${NODES[0]}" cpu_db "docker stats --no-stream --format '{{.Name}} {{.CPUPerc}}' mariadb rabbitmq"
  info "CPU osservata: $(tr '\n' ' ' <<<"$LAST")"
  note "100 token in $(( $(date +%s) - t0 )) s, errori: ${fails:-0}"
}

# ------------------------------------------------------------------ SCR
port_allowed() { local p=$1 list=${2:-$ALLOWED_PORTS} a lo hi; for a in $list; do if [[ $a == *-* ]]; then lo=${a%-*}; hi=${a#*-}; (( p>=lo && p<=hi )) && return 0; else [[ $p == "$a" ]] && return 0; fi; done; return 1; }
# FIX: prima si guardava solo il numero di porta: servizi interni legati a loopback o alla sola rete di
# management risultavano "non previsti". Ora conta l'indirizzo d'ascolto:
#  - loopback (127.0.0.0/8, ::1, %lo)            -> ignorata
#  - rete di management (nodo o VIP)              -> ALLOWED_PORTS + MGMT_INTERNAL_PORTS
#  - reti Ceph (public e cluster)                 -> ALLOWED_PORTS + CEPH_NET_PORTS
#  - tutte le interfacce (0.0.0.0, ::, *) o altre -> solo ALLOWED_PORTS
scr01_classify() {  # stdin: righe "indirizzo:porta processo" -> righe "porta_non_prevista indirizzo processo"
  local addr port proc
  while read -r addr proc; do
    port=${addr##*:}; addr=${addr%:*}; addr=${addr#[}; addr=${addr%]}
    [[ $addr == 127.* || $addr == ::1 || $addr == *%lo ]] && continue
    # FIX (blocco 26): 35672-35682 sono le porte di distribuzione degli strumenti CLI di RabbitMQ
    # (rabbitmqctl / rabbitmq-diagnostics dell'healthcheck): aperte per pochi secondi, non sono servizi.
    [[ $port =~ ^[0-9]+$ ]] && (( port >= 35672 && port <= 35682 )) && continue
    if [[ $addr == "$NET_MGMT".* || $addr == "$VIP" ]]; then port_allowed "$port" || port_allowed "$port" "$MGMT_INTERNAL_PORTS" || echo "$port $addr $proc"
    elif [[ $addr == "$NET_CPUB".* || $addr == "$NET_CCLU".* ]]; then port_allowed "$port" || port_allowed "$port" "$CEPH_NET_PORTS" || echo "$port $addr $proc"
    else port_allowed "$port" || echo "$port $addr $proc"; fi
  done
}
reg SCR-01 L4 safe
t_SCR_01() {
  local n bad="" out ALLOWED_PORTS=$ALLOWED_PORTS
  # FIX (blocco 14): con Octavia l'API load-balancer ascolta sulla 9876 (haproxy sul VIP e
  # octavia_api sui nodi). Se Octavia e' nel catalogo la porta e' prevista anche se manca in ALLOWED_PORTS.
  if [[ " $ALLOWED_PORTS " != *" 9876 "* ]] && openstack endpoint list --service load-balancer -f value -c ID 2>/dev/null | grep -q .; then
    ALLOWED_PORTS+=" 9876"; info "Octavia presente: porta 9876 (API load-balancer) aggiunta alle porte previste"
  fi
  for n in "${NODES[@]}"; do
    evn "$n" ss "ss -H -tlnp | awk '{p=\$6; sub(/^users:\\(\\(\"/,\"\",p); sub(/\".*/,\"\",p); print \$4, p}' | sort -u"
    grep -Eq ':(3567[2-9]|3568[0-2]) ' <<<"$LAST" && info "$n: porta temporanea degli strumenti CLI di RabbitMQ (35672-35682) aperta durante la verifica: non conteggiata"
    out=$(scr01_classify <<<"$LAST" | sort -un | awk -v n="$n" '{printf "%s:%s(%s su %s) ", n, $1, $3, $2}')
    bad+=$out
  done
  echo "porte non previste: ${bad:-nessuna}" >"$T_DIR/porte_non_previste.txt"; echo "$T_DIR/porte_non_previste.txt" >>"$T_DIR/files.lst"
  chk "solo porte previste dal capitolo 3 (${bad:-nessuna anomalia})" test -z "$bad"
  if command -v nmap >/dev/null && [[ -z ${SELF:-} || -n $EXT_CLIENT_HOST ]]; then
    ev_run nmap "nmap dei nodi dalla rete del collaudo" nmap -Pn -p 1-10000 --open "$(net_ip $NET_MGMT 0)" "$(net_ip $NET_MGMT 1)" "$(net_ip $NET_MGMT 2)"
  else info "scansione nmap non eseguita (nmap assente o runner su un nodo): ripeterla dalla rete tenant"; fi
}

reg SCR-02 L4 safe
t_SCR_02() {
  ev_run tls "curl -kI https://$VIP:5000" curl -skI -m 8 "https://$VIP:5000"
  if last_has 'HTTP/'; then chk "TLS attivo sulle API" true
  else limite "TLS non attivo sulle API: debito tecnico noto, da ripetere dopo l'attivazione"; fi
}

reg SCR-03 L4 safe
t_SCR_03() {
  evn "$KOLLA_HOST" stat "stat -c '%a %U' /etc/kolla/passwords.yml"
  chk "permessi 600, proprietario root" last_has '^600 root$'
}

reg SCR-04 L4 safe
t_SCR_04() {
  local n
  evall sshd "sshd -T 2>/dev/null | grep -Ei '^(permitrootlogin|passwordauthentication|pubkeyauthentication)'"
  for n in "${NODES[@]}"; do
    LAST=${OUT_N[$n]}
    chk "[$n] root solo a chiave (prohibit-password/without-password)" last_has 'permitrootlogin (prohibit-password|without-password|forced-commands-only)'
    info "[$n] $(grep -i passwordauthentication <<<"$LAST") (scelta da registrare nel verbale)"
  done
}

reg SCR-05 L4 mut
t_SCR_05() {
  fx_member || { set_status ERROR "utente member non creabile"; return; }
  evm user_create openstack user create "$P-x"
  chk "creazione utente rifiutata (403)" last_rc
  LAST="$LAST $LAST_ERR"; chk "messaggio di autorizzazione (403)" last_has '403|not authorized|Forbidden|policy'
}

reg SCR-06 L4 mut
t_SCR_06() {
  local ip_a net2 sub2 vm2 ip_b h
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  fx_member || { set_status ERROR "progetto di prova non creabile"; return; }
  vm_ensure ea --host "${NODES[0]}" || { chk "VM admin non disponibile" false; return; }
  vm_wait_ssh ea 240; ip_a=$(vm_ip ea)
  # FIX: nomi con prefisso e risorse registrate; IP reale della VM (prima 172.31.77.3 fisso) e un
  # controllo positivo: la VM deve rispondere dalla SUA rete, altrimenti il 100% di perdita non prova
  # l'isolamento ma solo che la VM non e' raggiungibile
  evm net2 openstack network create -f value -c id "$P-t-net2"; net2=$LAST; res_add network "$net2"
  evm sub2 openstack subnet create --network "$net2" --subnet-range 172.31.77.0/24 "$P-t-sub2" -f value -c id; sub2=$LAST; res_add subnet "$sub2"
  # FIX: senza security group la VM prende il default del progetto, che blocca ICMP in ingresso: il
  # controllo positivo falliva sempre. Con ICMP aperto il 100% di perdita dal progetto admin prova davvero
  # l'isolamento di rete, non un filtro del security group.
  evm sg2 openstack security group create -f value -c id "$P-t-sg2"; res_add sg "$LAST"
  evm sg2_icmp openstack security group rule create --ingress --protocol icmp "$P-t-sg2"
  evm vm2 openstack server create --wait --flavor "$FLAVOR_TINY" --image "$FX_IMG" --network "$net2" --security-group "$P-t-sg2" -f value -c id "$P-t-vm2"; vm2=$(tail -n1 <<<"$LAST")
  chk "VM del secondo progetto creata" last_rc0
  [[ -n $vm2 ]] && res_add server "$vm2"
  ip_b=$(openstack server show "$vm2" -f value -c addresses 2>/dev/null | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n1)
  h=$(openstack server show "$vm2" -f value -c 'OS-EXT-SRV-ATTR:host' 2>/dev/null)
  info "VM del secondo progetto: ${ip_b:-?} su ${h:-?}"
  wait_for 120 5 bash -c "openstack console log show '$vm2' 2>/dev/null | grep -q 'login:'"
  ev_run controllo_positivo "ping verso ${ip_b:-?} dalla sua rete (namespace ovnmeta)" vm_ping_from_ns "$h" "$ip_b" "$net2" -c 3 -W 2
  chk "la VM del secondo progetto risponde nella propria rete" last_has ' 0% packet loss|[1-3] received'
  ev_run da_a_b "ping dal progetto admin verso ${ip_b:-?}" vm_exec ea "ping -c 3 -W 2 ${ip_b:-172.31.77.3}"
  chk "nessuna comunicazione tra i progetti" last_has '100% packet loss|Network is unreachable|unreachable'
  evm d1 openstack server delete --wait "$vm2"; evm d2 openstack network delete "$net2"
}

## DAVE
reg SCR-07 L4 safe
t_SCR_07() {
  evc osd_spec "ceph orch ls osd --export 2>/dev/null | grep -iE 'service_id|encrypted' || echo 'encrypted: non impostato'"
  if last_has 'encrypted: *true'; then chk "cifratura OSD attiva (spec cephadm con encrypted: true)" true
  else limite "cifratura a riposo non attiva (deploy con OSD_ENCRYPT=no): decisione da registrare nel verbale (non modificabile dopo la creazione degli OSD)"; fi
  info "verifica per OSD (mapping dm-crypt e chiavi LUKS): vedere CEPH-13"
}
## DAVE

reg SCR-08 L4 safe
t_SCR_08() {
  evall upg "apt list --upgradable 2>/dev/null | grep -vc '^Listing'"
  local n; for n in "${NODES[@]}"; do info "[$n] pacchetti aggiornabili: $(tr -d '\n' <<<"${OUT_N[$n]}")"; done
  manual "Confrontare l'elenco dei pacchetti aggiornabili (allegato) e la configurazione dei nodi con la baseline di hardening concordata; indicare gli scostamenti accettati."
}

scr09_count_cmd() { echo "grep -rEhi 'authentication failure|failed to authenticate|Could not find user|The request you have made requires authentication' \$(docker volume inspect kolla_logs -f '{{.Mountpoint}}')/keystone 2>/dev/null | wc -l"; }
reg SCR-09 L4 mut
t_SCR_09() {
  local n found=0
  declare -gA SCR09_BEFORE=()
  for n in "${NODES[@]}"; do SCR09_BEFORE[$n]=$(nx "$n" "$(scr09_count_cmd)" 2>/dev/null); is_num "${SCR09_BEFORE[$n]}" || unset 'SCR09_BEFORE[$n]'; done
  ev_run login_ko "login Keystone con password errata" bash -c "OS_PASSWORD=sbagliata_$RANDOM openstack token issue"
  chk "login rifiutato" last_rc
  sleep 3
  # FIX: prima bastava un vecchio errore di login nei log; ora si conta quante righe compaiono DOPO il
  # tentativo (conteggio prima/dopo su ogni nodo)
  for n in "${NODES[@]}"; do
    [[ -n ${SCR09_BEFORE[$n]:-} ]] || continue
    evn "$n" "log_$n" "$(scr09_count_cmd)"
    info "$n: righe di errore di autenticazione prima ${SCR09_BEFORE[$n]}, dopo ${LAST:-?}"
    is_num "$LAST" && (( LAST > SCR09_BEFORE[$n] )) && found=1
  done
  chk "l'evento compare nei log di Keystone" test "$found" -eq 1
}

scr10_ok() { local x; for x in "$@"; do [[ $x =~ $ALLOWED_IMAGE_REGEX ]] && return 0; done; return 1; }
reg SCR-10 L4 safe
t_SCR_10() {
  local n img names bad=""
  for n in "${NODES[@]}"; do
    # FIX: cephadm avvia i container per ID dell'immagine (es. af0c5903e901): l'ID si risolve nei suoi
    # tag e digest, e l'immagine e' ammessa se almeno uno di questi rientra in ALLOWED_IMAGE_REGEX
    evn "$n" img_tag "docker ps --format '{{.Image}}' | sort -u | while read -r i; do printf '%s ' \"\$i\"; docker image inspect -f '{{join .RepoTags \" \"}} {{join .RepoDigests \" \"}}' \"\$i\" 2>/dev/null; echo; done"
    while read -r img names; do
      [[ -z $img ]] && continue
      scr10_ok "$img" $names || bad+="$n:$img "
    done <<<"$LAST"
  done
  echo "immagini non previste: ${bad:-nessuna}" >"$T_DIR/immagini_non_previste.txt"; echo "$T_DIR/immagini_non_previste.txt" >>"$T_DIR/files.lst"
  chk "solo immagini quay.io/openstack.kolla:2025.1 e Ceph previste (${bad:-nessuna anomalia})" test -z "$bad"
}

# ------------------------------------------------------------------ OPS
reg OPS-01 L4 intr heavy
t_OPS_01() {
  do_reconfigure
  chk "kolla-ansible reconfigure terminato senza errori" test "${RECONF_RC:-1}" -eq 0
  chk "failed=0 in tutti i nodi" last_eval '! grep -E "failed=[1-9]|unreachable=[1-9]" <<<"$LAST"'
  ev_run api "API dopo la riconfigurazione" api_ports_ok; chk "API in risposta" last_rc0
}

reg OPS-02 L4 mut
t_OPS_02() {
  local d t0
  t0=$(nx "$KOLLA_HOST" "date +%s" 2>/dev/null); t0=${t0:-$(date +%s)}
  evk abilitato "grep -E '^[[:space:]]*enable_mariabackup[[:space:]]*:' $KOLLA_ETC/globals.yml || echo 'enable_mariabackup non impostato (default: no)'"
  EV_TIMEOUT=1800 evk backup "kolla-ansible mariadb-backup -i $MULTINODE --configdir $KOLLA_ETC 2>&1 | tail -n 30"
  chk "comando di backup terminato" last_rc0
  # FIX: con il backup non abilitato il playbook salta tutti i task ed esce con 0: prima risultava
  # "backup terminato". Ora serve almeno un task eseguito (ok/changed oltre al gather) nel PLAY RECAP.
  chk "il playbook ha eseguito il backup (nel PLAY RECAP almeno un changed; se e' tutto skipped manca enable_mariabackup: yes)" bash -c 'grep -qE "changed=[1-9]" <<<"$1"' _ "$LAST"
  # FIX: niente "docker run alpine" (serve internet per scaricarla): si legge il volume dal suo mountpoint
  for d in "${CONTROLS[@]}"; do
    # FIX: la 2025.1 scrive i backup in sottocartelle full-<data>-<n>/incr-...: si cercano i file reali
    # (oltre 1 KiB, cosi' last_full_file non conta) in tutto il volume, qualunque sia la struttura
    # FIX (blocco 14): contano solo i file scritti da QUESTO backup. Il 4/12 in lab il playbook ha
    # saltato tutto (enable_mariabackup assente) ma "file di backup presente" era OK per un backup del 3/12.
    evn "$d" "files" "mp=\$(docker volume inspect mariadb_backup -f '{{.Mountpoint}}' 2>/dev/null) && [ -n \"\$mp\" ] && { echo '--- scritti da questo backup'; find \"\$mp\" -type f -size +1k -newermt @$t0 -printf '%TY-%Tm-%Td %TH:%TM %s %P\\n' 2>&1 | sort | tail -n 5; echo '--- ultimi file nel volume'; find \"\$mp\" -type f -size +1k -printf '%TY-%Tm-%Td %TH:%TM %s %P\\n' 2>&1 | sort | tail -n 3; }"
    [[ -n $(sed -n '/^--- scritti/,/^--- ultimi/p' <<<"$LAST" | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2} ') ]] && break
  done
  chk "file di backup scritto da questo backup" bash -c '[[ -n $(sed -n "/^--- scritti/,/^--- ultimi/p" <<<"$1" | grep -E "^[0-9]{4}-[0-9]{2}-[0-9]{2} ") ]]' _ "$LAST"
}

reg OPS-03 L4 man
t_OPS_03() { manual "Ripristinare l'ultimo backup (kolla-ansible mariadb-backup / procedura 'mariabackup --prepare' del manuale operativo) su un ambiente di PROVA, non sul cluster in esercizio. Atteso: servizi di nuovo coerenti con i dati ripristinati. Allegare i log della procedura."; }

reg OPS-04 L4 mut
t_OPS_04() {
  local d=$RUN_DIR/cfg-backup.tar.gz
  evn "$KOLLA_HOST" tar "tar czf /tmp/$P-cfg.tgz /etc/kolla /etc/ceph 2>/dev/null; ls -l /tmp/$P-cfg.tgz; sha256sum /tmp/$P-cfg.tgz"
  res_add nodefile "$KOLLA_HOST:/tmp/$P-cfg.tgz"
  chk "archivio creato" last_rc0
  if [[ -n $BACKUP_DEST ]]; then
    evn "$KOLLA_HOST" copia "scp -o BatchMode=yes /tmp/$P-cfg.tgz $BACKUP_DEST"
    chk "archivio copiato fuori dai nodi ($BACKUP_DEST)" last_rc0
  else
    manual "Copiare /etc/kolla (incluso passwords.yml) e i keyring Ceph (/etc/ceph) fuori dai nodi, in una custodia approvata. Archivio di prova generato in /tmp/$P-cfg.tgz su $KOLLA_HOST (rimosso a fine collaudo); impostare BACKUP_DEST per l'invio automatico."
  fi
}

reg OPS-05 L4 safe
t_OPS_05() {
  local s=""; [[ -n ${SUITE_DIR:-} ]] && s=$(nx "$KOLLA_HOST" "ls $SUITE_DIR/00_*.sh 2>/dev/null | head -n1")
  # FIX (blocco 26): con "| tail" il codice di uscita era quello di tail (sempre 0); ora pipefail. LAB_MODE
  # passato esplicitamente (sul nodo non e' esportato): in lab il 00 non deve fare i controlli del ferro.
  # FIX (blocco 27): con solo le ultime 40 righe il motivo del FAIL del 00 poteva restare fuori dall'evidenza
  # (produzione 9/12: "1 problema" senza la riga [FAIL] relativa). Ora prima della coda si riportano tutte le
  # righe [FAIL]/[ERROR]/[WARN] dell'uscita completa (anche quella completa resta sul nodo di deploy).
  if [[ -n $s ]]; then evk verify "f=/var/tmp/acc_ops05_00_verify.log; cd $SUITE_DIR && sudo LAB_MODE=$([[ $ENV_TYPE == lab ]] && echo 1 || echo 0) bash $s --verify-only >\$f 2>&1; rc=\$?; echo \"--- righe FAIL/ERROR/WARN (uscita completa in \$f)\"; sed 's/\\x1b\\[[0-9;]*m//g' \$f | grep -E '\\[(FAIL|ERROR|WARN)\\]'; echo '--- ultime 40 righe'; tail -n 40 \$f; exit \$rc"; chk "00 --verify-only senza errori" last_rc0
  else info "script 00 del pacchetto deploy non trovato sul nodo (SUITE_DIR=${SUITE_DIR:-non impostato}): verifica rapida eseguita con i comandi diretti"; fi
  evc ceph "ceph -s"; chk "Ceph HEALTH_OK" last_has 'HEALTH_OK'
  evo srv compute service list; chk "servizi compute elencati" last_rc0
  evo agt network agent list; chk "agenti di rete elencati" last_rc0
  evo vol volume service list; chk "servizi volume elencati" last_rc0
  # FIX: last_rc0 leggeva il codice di "volume service list", non di api_ports_ok
  ev_run porte "porte API sul VIP" api_ports_ok; chk "porte API sul VIP" last_rc0
}

reg OPS-06 L4 safe
t_OPS_06() {
  local n u
  evall df "df -hP /var/log /var/lib/docker | tail -n +2"
  for n in "${NODES[@]}"; do
    for u in $(grep -Eo '[0-9]+%' <<<"${OUT_N[$n]}" | tr -d %); do [[ $u -lt 80 ]] || { chk "[$n] filesystem oltre l'80%" false; }; done
    chk "[$n] spazio sotto l'80%" last_eval "! awk '{gsub(\"%\",\"\",\$5); if(\$5+0>=80) f=1} END{exit !f}' <<<\"$(printf '%s' "${OUT_N[$n]}")\""
  done
}

reg OPS-07 L4 man
t_OPS_07() { manual "In LAB: provare il passaggio da 3 a 6 nodi con lib_topology.sh. Atteso: nuovi nodi in Ceph e OpenStack, HEALTH_OK. Il percorso non e' ancora validato: registrare l'esito come informazione, non come requisito."; }
reg OPS-08 L4 man
t_OPS_08() { manual "Eseguire la procedura di pulizia (reset) sull'hardware dopo il porting nella suite. Atteso: nodi ripuliti e reinstallabili. ATTENZIONE: distruttivo, fuori dalla finestra di collaudo."; }
reg OPS-09 L4 man
t_OPS_09() { manual "Cronometrare le fasi 00-03 durante l'installazione sull'hardware e riportare i tempi (es. con 'time' o i timestamp dei log della suite). Atteso: tempi registrati nel verbale."; }
