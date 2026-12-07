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
# L2 - Cluster Ceph (CEPH) e control plane in alta disponibilita' (HA)

DBQ='docker exec mariadb mysql -uroot -p@@DBPASS@@ -N -e'

reg CEPH-01 L2 safe
t_CEPH_01() {
  local m=${#MON_NODES[@]} n=${#NODES[@]} tot up inn md mq
  evc status 'ceph -s'
  chk "HEALTH_OK" last_has 'health: HEALTH_OK'
  # FIX: MON_NODES arriva solo da lib_topology.sh; senza topologia si cercava "mon: 0 daemons".
  # Ora: tutti i MON rilevati sono in quorum, e se la topologia c'e' il numero coincide.
  md=$(sed -nE 's/.*mon: ([0-9]+) daemons, quorum ([^ ]+).*/\1/p' <<<"$LAST" | head -n1)
  mq=$(sed -nE 's/.*mon: [0-9]+ daemons, quorum ([^ ]+).*/\1/p' <<<"$LAST" | head -n1 | tr ',' '\n' | grep -c .)
  chk "tutti i MON in quorum (${mq:-?} su ${md:-?})" bash -c '[[ -n $1 && $1 == "$2" ]] && ! grep -q "out of quorum" <<<"$3"' _ "$md" "$mq" "$LAST"
  (( m > 0 )) && chk "$m MON previsti dalla topologia (rilevati ${md:-?})" test "${md:-x}" == "$m"
  chk "MGR attivo con uno standby" last_eval 'grep -E "mgr:" <<<"$LAST" | grep -q standbys'
  tot=$(sed -nE 's/.*osd: ([0-9]+) osds.*/\1/p' <<<"$LAST" | head -n1)
  up=$(sed -nE 's/.*osds: ([0-9]+) up.*/\1/p' <<<"$LAST" | head -n1)
  inn=$(sed -nE 's/.*, ([0-9]+) in .*/\1/p' <<<"$LAST" | head -n1)
  chk "almeno un OSD per nodo (OSD totali: ${tot:-?} su $n nodi)" num_ge "${tot:-0}" "$n"
  chk "tutti gli OSD up e in (${up:-?} up, ${inn:-?} in su ${tot:-?})" test "${up:-x}" == "${tot:-y}" -a "${inn:-x}" == "${tot:-y}"
}

reg CEPH-02 L2 safe
t_CEPH_02() {
  local n=${#NODES[@]}
  evc osd_tree 'ceph osd tree'
  evc osd_tree_json 'ceph osd tree -f json'
  chk "$n host nell'albero CRUSH" test "$(pyj "len([x for x in d['nodes'] if x['type']=='host'])")" == "$n"
  chk "almeno un OSD per host" test "$(pyj "all(len(x['children'])>=1 for x in d['nodes'] if x['type']=='host')")" == True
  chk "stesso numero di OSD su ogni host" test "$(pyj "len(set(len(x['children']) for x in d['nodes'] if x['type']=='host'))")" == 1
  if [[ ${EXP_OSDS_PER_NODE:-auto} != auto ]]; then
    chk "$EXP_OSDS_PER_NODE OSD per host (EXP_OSDS_PER_NODE)" test "$(pyj "all(len(x['children'])==$EXP_OSDS_PER_NODE for x in d['nodes'] if x['type']=='host')")" == True
  fi
}

reg CEPH-03 L2 safe
t_CEPH_03() {
  local n
  evc orch_ps 'ceph orch ps'
  # FIX (blocco 21): la ricerca di "unknown" in tutta la tabella trovava la colonna VERSION ("<unknown>" per
  # mon.node01 e crash.node03 il 7/12 in lab, con tutti i demoni running): ora conta solo lo stato
  evc orch_ps_stato 'ceph orch ps -f json'
  chk "nessun demone in errore o fermo" bash -c 'python3 -c "import json,sys
d=json.loads(sys.argv[1]); bad=[x.get(\"daemon_type\",\"\")+\".\"+x.get(\"daemon_id\",\"\")+\"=\"+str(x.get(\"status_desc\")) for x in d if x.get(\"status_desc\")!=\"running\"]
print(\" \".join(bad)); sys.exit(1 if bad else 0)" "$1"' _ "$LAST"
  for n in "${NODES[@]}"; do
    evn "$n" ceph_target 'systemctl is-enabled ceph.target'
    chk "$n: ceph.target abilitato" last_has '^enabled'
  done
}

reg CEPH-04 L2 safe
t_CEPH_04() {
  local p
  evc pools 'ceph osd pool ls detail'
  evc pools_json 'ceph osd pool ls detail -f json'
  local pools=(images volumes vms); [[ ${HAVE_CINDER_BACKUP:-auto} == no ]] || pools+=(backups)
  for p in "${pools[@]}"; do
    chk "pool $p: size 3" test "$(pyj "[x['size'] for x in d if x['pool_name']=='$p'][0]")" == 3
    chk "pool $p: min_size 2" test "$(pyj "[x['min_size'] for x in d if x['pool_name']=='$p'][0]")" == 2
    chk "pool $p: applicazione rbd" test "$(pyj "'rbd' in [x['application_metadata'] for x in d if x['pool_name']=='$p'][0]")" == True
  done
}

reg CEPH-05 L2 safe
t_CEPH_05() {
  evc config_dump 'ceph config dump'
  chk "public_network ${CIDR_CPUB}" last_has "public_network +${CIDR_CPUB//./\\.}"
  chk "rete cluster ${CIDR_CCLU}" last_has "cluster_network +${CIDR_CCLU//./\\.}"
}

reg CEPH-06 L2 safe
t_CEPH_06() {
  local u
  evc auth_ls "ceph auth ls | sed -E 's/(key: ).*/\\1<omesso>/'"
  # FIX: client.cinder-backup si controlla solo se il backup e' attivo; client.nova solo se esiste
  # (Kolla usa di default client.cinder anche per Nova: ceph_nova_user = ceph_cinder_user)
  local users="client.glance client.cinder"
  if [[ ${HAVE_CINDER_BACKUP:-auto} == auto ]]; then
    openstack volume service list -f value -c Binary 2>/dev/null | grep -q cinder-backup && HAVE_CINDER_BACKUP=yes || HAVE_CINDER_BACKUP=no
  fi
  [[ $HAVE_CINDER_BACKUP == yes ]] && users+=" client.cinder-backup" || info "cinder-backup non attivo: client.cinder-backup non controllato"
  if cx "ceph auth get client.nova" >/dev/null 2>&1; then users+=" client.nova"
  else info "client.nova assente: Nova usa client.cinder (default di Kolla, ceph_nova_user)"; fi
  for u in $users; do
    evc "auth_$u" "ceph auth get $u | sed -E 's/(key = ).*/\\1<omesso>/'"
    chk "$u con profile rbd" last_has 'profile rbd'
  done
}

reg CEPH-07 L2 mut
t_CEPH_07() {
  evc crea "rbd -p vms create $P-t1 --size 1G"; res_add rbd "vms/$P-t1"
  chk "creazione immagine RBD" last_rc0
  evc elenco "rbd -p vms ls"
  chk "l'immagine compare nell'elenco" last_has "$P-t1"
  evc scrittura "rbd bench --io-type write --io-size 4K --io-total 16M vms/$P-t1"
  chk "scrittura riuscita" last_rc0
  evc cancella "rbd -p vms rm $P-t1"
  chk "cancellazione immagine" last_rc0
}

reg CEPH-08 L2 mut perf
t_CEPH_08() {
  local b l
  evc pool_crea "ceph osd pool create $P-bench 32 && ceph osd pool application enable $P-bench rbd"; res_add pool "$P-bench"
  chk "pool temporaneo creato" last_rc0
  evc scrittura "rados bench -p $P-bench 30 write --no-cleanup"
  b=$(awk '/^Bandwidth \(MB\/sec\)/{print $3}' <<<"$LAST"); l=$(awk '/^Average Latency\(s\)/{print $3}' <<<"$LAST")
  metric "scrittura_banda" "${b:-0}" "MB/s"; metric "scrittura_latenza" "${l:-0}" "s"
  evc lettura "rados bench -p $P-bench 30 seq"
  b=$(awk '/^Bandwidth \(MB\/sec\)/{print $3}' <<<"$LAST"); l=$(awk '/^Average Latency\(s\)/{print $3}' <<<"$LAST")
  metric "lettura_banda" "${b:-0}" "MB/s"; metric "lettura_latenza" "${l:-0}" "s"
  evc pulizia "rados -p $P-bench cleanup; ceph config set mon mon_allow_pool_delete true; ceph osd pool delete $P-bench $P-bench --yes-i-really-really-mean-it; ceph config set mon mon_allow_pool_delete false"
  chk "pool temporaneo rimosso" last_rc0
  [[ ${S_STATUS[$T_ID]:-} == "" ]] && registrato "baseline acquisita"
}

reg CEPH-09 L2 safe
t_CEPH_09() {
  local tot usable
  evc df_json 'ceph df -f json'
  tot=$(pyj "d['stats']['total_bytes']")
  usable=$(awk -v t="${tot:-0}" 'BEGIN{printf "%.2f", t/3/1e12}')
  metric "capacita_utile_replica3" "$usable" "TB"
  chk_hw "capacita' utile ~ $EXP_USABLE_TB TB (calcolata $usable)" num_near "$usable" "$EXP_USABLE_TB" 0.20
  evc osd_df 'ceph osd df'
  evc health_detail 'ceph health detail'
  chk "nessun allarme nearfull" last_not 'NEARFULL|nearfull'
}

reg CEPH-10 L2 intr
t_CEPH_10() {
  local osd pf pid
  evc osd_ls 'ceph osd ls'; osd=$(tail -n1 <<<"$LAST")
  evc img "rbd create vms/$P-c10 --size 512M"; res_add rbd "vms/$P-c10"
  pf=$T_DIR/${T_ID}_io_continuo.txt
  ( cx "timeout 70 rbd bench --io-type write --io-size 4K --io-threads 8 --io-total 100G vms/$P-c10" >"$pf" 2>&1 ) & pid=$!
  sleep 10
  evc stop_osd "ceph orch daemon stop osd.$osd"
  sleep 25
  evc stato_degradato 'ceph -s'
  chk "HEALTH_WARN con PG degradati" last_has 'HEALTH_WARN'
  chk "PG degradati ma attivi" last_has 'active\+undersized\+degraded|active\+undersized'
  chk "nessun PG inattivo o down" last_not 'inactive|stale|incomplete|peering|pgs down|\+down'
  wait "$pid"; echo "$pf" >>"$T_DIR/files.lst"
  chk "I/O continuo durante l'interruzione (bench oltre 60 s)" last_eval 'awk "/^ *[0-9]+ +[0-9]+ +[0-9.]+/{m=\$1} END{exit !(m>=60)}" "'"$pf"'"'
  chk "nessun errore di I/O" bash -c "! grep -qi 'error' '$pf'"
  evc start_osd "ceph orch daemon start osd.$osd"
  if wait_ceph_ok 900; then chk "rientro in HEALTH_OK" true; metric "tempo_rientro" "$WAITED" "s"
  else chk "rientro in HEALTH_OK entro 900 s" false; fi
}

reg CEPH-11 L2 dest bm
reg CEPH-12 L2 intr
t_CEPH_12() {
  local n before
  n=$(other_node)
  # FIX: "ceph orch ps" usa la cache di cephadm (colonna REFRESHED) e dopo il riavvio di Docker mostrava
  # ancora "running": il test passava in 0 s. Ora si confrontano i container Ceph sul nodo prima e dopo.
  # FIX (blocco 20): precondizioni. Il riavvio di Docker si fa solo con tutti i mon nel quorum e senza processi
  # Ceph orfani sul nodo; altrimenti il test non tocca nulla (ERROR con il motivo).
  local orf q
  orf="echo \"container=\$(docker ps -q --filter name=ceph- | wc -l) docker-init=\$(pgrep -fc '[d]ocker-init -- /usr/bin/ceph-')\"; ps -o pid,ppid,lstart,args -p \$(pgrep -fd, '[d]ocker-init -- /usr/bin/ceph-') 2>/dev/null | cut -c1-160"
  evc quorum_prima "ceph mon stat"
  q=$LAST
  if ! [[ $q =~ e[0-9]+:\ ([0-9]+)\ mons ]] || ! grep -Eq "quorum ([^ ]+,){$(( ${BASH_REMATCH[1]:-1} - 1 ))}[^ ,]+" <<<"$q"; then
    set_status ERROR "non tutti i mon sono nel quorum: riavvio di Docker non eseguito ($q)"; return
  fi
  evn "$n" orfani_prima "$orf"
  if ! [[ $LAST =~ container=([0-9]+)\ docker-init=([0-9]+) ]] || (( BASH_REMATCH[2] > BASH_REMATCH[1] )); then
    set_status ERROR "processi Ceph orfani gia' presenti su $n: riavvio di Docker non eseguito (vedere orfani_prima)"; return
  fi
  # FIX (blocco 22): "systemctl restart docker" con Ceph acceso lascia sempre processi Ceph orfani (unita' cephadm
  # con KillMode=none e "docker run --rm"); il 7/12 in lab il quorum e' stato perso, con o senza drop-in.
  # Il test ora prova la procedura sicura installata dal 01b (/usr/local/sbin/riavvia-docker-ceph): ferma
  # ceph-<fsid>.target con Docker acceso, riavvia Docker e riavvia Ceph. Senza procedura il test non tocca nulla.
  local rd=/usr/local/sbin/riavvia-docker-ceph
  evn "$n" procedura "ls -l $rd; ls /etc/systemd/system/ceph-*@.service.d/ 2>&1"
  if ! nx "$n" "test -x $rd" >/dev/null 2>&1; then
    set_status ERROR "$rd assente su $n (installarlo con il 01b, blocco 22): riavvio di Docker non eseguito"; return
  fi
  chk "nessun drop-in 10-docker.conf sulle unita' Ceph di $n (rimosso dal 01b, blocco 22)" bash -c '! grep -q "10-docker.conf" <<<"$1"' _ "$LAST"
  evn "$n" ceph_prima "docker ps --filter name=ceph- --format '{{.Names}}' | sort | xargs -r docker inspect -f '{{.Name}} {{.State.StartedAt}}'"
  before=$LAST
  chk "container Ceph presenti su $n prima della prova" test -n "$before"
  # La procedura ha i propri limiti di tempo (arresto 300 s, Docker 300 s, ripartenza 600 s); il timeout esterno
  # (CEPH12_RESTART_TIMEOUT, default 1500 s) evita comunque un blocco del collaudo.
  evn "$n" riavvio_sicuro "timeout ${CEPH12_RESTART_TIMEOUT:-1500} $rd; echo \"rc=\$?\"; systemctl is-active docker; echo '--- job systemd in coda'; systemctl list-jobs --no-pager --no-legend | head -n 30"
  chk "procedura di riavvio sicuro di Docker riuscita su $n (rc=0)" last_has '^rc=0$'
  chk "docker di nuovo attivo su $n" last_has '^active'
  ceph_node_restarted() {
    local now; now=$(nx "$n" "docker ps --filter name=ceph- --format '{{.Names}}' | sort | xargs -r docker inspect -f '{{.Name}} {{.State.StartedAt}}'" 2>/dev/null)
    # stessi container, tutti in esecuzione, nessuno con l'ora di avvio di prima
    [[ $(awk '{print $1}' <<<"$now") == "$(awk '{print $1}' <<<"$before")" ]] || return 1
    ! grep -qxFf <(printf '%s\n' "$before") <<<"$now"
  }
  if wait_for 300 10 ceph_node_restarted; then chk "demoni Ceph di $n riavviati" true; metric "tempo_riavvio_demoni" "$WAITED" s
  else
    chk "demoni Ceph di $n riavviati entro 300 s" false
    # FIX: prima il test si fermava qui e lasciava il nodo fuori da Ceph per i test successivi.
    # Ora registra perche' le unita' systemd di cephadm non sono ripartite e prova a riavviarle.
    local fsid; fsid=$(cx "ceph fsid" 2>/dev/null | tail -n1)
    # FIX (blocco 20): in produzione nessun intervento automatico (reset-failed/avvio del target): solo
    # evidenze, poi si decide a mano. In lab resta il tentativo, o con CEPH12_RIPRISTINO=yes.
    [[ $ENV_TYPE == baremetal && ${CEPH12_RIPRISTINO:-no} != yes ]] && fsid=""
    evn "$n" unita_ceph "systemctl list-units --all --no-legend 'ceph-*' ; echo '--- failed:'; systemctl --failed --no-legend 'ceph-*'"
    evn "$n" journal_ceph "for u in \$(systemctl --failed --no-legend --plain 'ceph-*' | awk '{print \$1}'); do echo \"== \$u\"; systemctl show -p NRestarts,Result \"\$u\"; journalctl -u \"\$u\" --since '-10 min' --no-pager | tail -n 15; done"
    if [[ -n $fsid ]]; then
      evn "$n" ripristino "systemctl reset-failed 'ceph-$fsid@*'; systemctl start ceph-$fsid.target; sleep 20; systemctl is-active 'ceph-$fsid@*' | sort | uniq -c"
      if wait_for 300 10 ceph_node_restarted; then info "demoni di $n ripartiti dopo reset-failed e avvio del target (intervento del collaudo, non automatico)"
      else info "demoni di $n ancora giu' anche dopo il tentativo di ripristino: intervenire a mano prima di proseguire"; fi
    fi
  fi
  evn "$n" ceph_dopo "docker ps --filter name=ceph- --format '{{.Names}}' | sort | xargs -r docker inspect -f '{{.Name}} {{.State.StartedAt}}'"
  # FIX (blocco 20): il 7/12 in lab dopo il riavvio di Docker i vecchi container Ceph sono rimasti vivi fuori
  # dal controllo di Docker (processi docker-init orfani): un ceph-mon orfano teneva il lock del database e il
  # mon nuovo non partiva. Ogni container Ceph ha un solo docker-init: se i processi sono piu' dei container
  # visibili, ci sono orfani (elenco con ora di avvio nell'evidenza).
  evn "$n" orfani "$orf"
  chk "nessun processo Ceph orfano su $n dopo il riavvio sicuro di Docker" bash -c '[[ $1 =~ container=([0-9]+)\ docker-init=([0-9]+) ]] && (( BASH_REMATCH[2] <= BASH_REMATCH[1] ))' _ "$LAST"
  evc stato_finale "ceph orch ps --hostname $n --refresh; ceph -s"
  evc quorum_dopo "ceph mon stat"
  chk "tutti i mon di nuovo nel quorum" bash -c '[[ $1 =~ e[0-9]+:\ ([0-9]+)\ mons ]] && grep -Eq "quorum ([^ ]+,){$(( BASH_REMATCH[1] - 1 ))}[^ ,]+" <<<"$1"' _ "$LAST"
  if wait_ceph_ok 600; then chk "cluster di nuovo HEALTH_OK" true; else chk "cluster di nuovo HEALTH_OK" false; fi
}

## DAVE
reg CEPH-13 L2 safe
# FIX: comando e conteggio dei mapping dm-crypt di CEPH-13
CEPH13_CMD='echo "## lsblk"; lsblk -rn -o NAME,TYPE,FSTYPE; echo "## dmsetup"; dmsetup ls --target crypt 2>&1 || true'
ceph13_count() {  # stdin: uscita di CEPH13_CMD -> mapping crypt che contengono un OSD
  # Si conta il device crypt con dentro BlueStore (FSTYPE ceph_bluestore): vale sia con l'OSD su LVM
  # (disco -> LV osd-block -> crypt) sia con l'OSD su disco dedicato (disco -> crypt), e non conta
  # cifrature estranee a Ceph (root o swap cifrati). Un crypt con FSTYPE vuoto (blkid senza dati)
  # viene contato solo se non ce ne sono di riconosciuti: lo segnala l'info del test.
  awk '/^## lsblk/{s=1;next} /^## /{s=0}
       s==1 && $2=="crypt" { if ($3=="ceph_bluestore") b++; else if ($3=="") u++ }
       END{print (b>0 ? b : u)+0}'
}
t_CEPH_13() {
  local n o c k nk
  if [[ ${EXP_OSD_ENCRYPTED:-yes} != yes ]]; then skip "cifratura OSD non prevista (EXP_OSD_ENCRYPTED=no)"; return; fi
  evc osd_spec 'ceph orch ls osd --export'
  chk "spec cephadm degli OSD con encrypted: true" last_has 'encrypted: *true'
  for n in "${NODES[@]}"; do
    evc "osd_di_$n" "ceph osd ls-tree $n"
    o=$(grep -c . <<<"$LAST")
    # FIX: conteggio dei mapping dm-crypt che contengono un OSD (ceph13_count), indipendente da LVM o
    # disco dedicato; dmsetup resta nelle evidenze. Se i mapping sono meno degli OSD si riprova per 120 s:
    # dopo un riavvio di Docker o del nodo ceph-volume riapre i LUKS solo quando riparte il container OSD.
    ceph13_crypt() { evn "$n" mapping_crypt "$CEPH13_CMD"; c=$(ceph13_count <<<"$LAST"); [[ $c -ge $o ]]; }
    if ! ceph13_crypt && [[ $o -gt 0 ]]; then
      info "$n: mapping dm-crypt ($c) meno degli OSD ($o): riprovo per 120 s"
      wait_for 120 10 ceph13_crypt
    fi
    info "$n: dispositivi crypt (tutti, anche non Ceph): $(awk '/^## lsblk/{f=1;next} /^## /{f=0} f && $2=="crypt"' <<<"$LAST" | grep -c .); usati per il conteggio: $c"
    chk "$n: un mapping dm-crypt per ogni OSD (OSD: $o, crypt: $c)" test "$o" -gt 0 -a "$c" -ge "$o"
    evn "$n" modulo_dmcrypt 'lsmod | grep -c dm_crypt; command -v cryptsetup'
    chk "$n: modulo dm_crypt e cryptsetup presenti" last_has 'cryptsetup'
  done
  evc chiavi_luks 'ceph config-key ls'
  nk=$(grep -c 'dm-crypt' <<<"$LAST")
  info "chiavi LUKS nel config-key store dei MON: $nk (i valori non vengono letti ne' salvati)"
  chk "chiavi dm-crypt presenti nel config-key store" test "$nk" -gt 0
}
## DAVE

# ------------------------------------------------------------------ HA

reg HA-01 L2 safe
t_HA_01() {
  local n v
  for n in "${CONTROLS[@]}"; do
    evn "$n" galera_size "$DBQ \"SHOW STATUS LIKE 'wsrep_cluster_size'\""
    v=$(awk '{print $2}' <<<"$LAST")
    chk "$n: wsrep_cluster_size = ${#CONTROLS[@]} (rilevato ${v:-?})" num_eq "${v:-0}" "${#CONTROLS[@]}"
  done
}

reg HA-02 L2 safe
t_HA_02() {
  local n
  for n in "${CONTROLS[@]}"; do
    evn "$n" galera_stato "$DBQ \"SHOW STATUS WHERE Variable_name IN ('wsrep_local_state_comment','wsrep_ready')\""
    chk "$n: Synced" last_has 'wsrep_local_state_comment[[:space:]]+Synced'
    chk "$n: wsrep_ready ON" last_has 'wsrep_ready[[:space:]]+ON'
  done
}

reg HA-03 L2 safe
t_HA_03() {
  local r p
  evn "${NODES[0]}" cluster_status 'docker exec rabbitmq rabbitmqctl cluster_status --formatter json'
  r=$(pyj "len(d['running_nodes'])"); p=$(pyj "len(d.get('partitions') or [])")
  if [[ -n $r ]]; then
    # FIX: RabbitMQ gira sui nodi di controllo, non su tutti (6 e 9 nodi)
    chk "${#CONTROLS[@]} nodi RabbitMQ in esecuzione (rilevati $r)" num_eq "$r" "${#CONTROLS[@]}"
    chk "nessuna partizione di rete" test "${p:-0}" == 0
  else
    evn "${NODES[0]}" cluster_status_testo 'docker exec rabbitmq rabbitmqctl cluster_status'
    chk "nodi in esecuzione" test "$(grep -c '^rabbit@' <<<"$(awk '/Running Nodes/{f=1;next}/^$/{f=0}f' <<<"$LAST")")" -ge "${#CONTROLS[@]}"
    chk "nessuna partizione" last_not 'partitions detected'
  fi
}

reg HA-04 L2 safe
t_HA_04() {
  local n
  for n in "${NODES[@]}"; do
    evn "$n" unhealthy 'docker ps --filter health=unhealthy --format "{{.Names}} {{.Status}}"'
    chk "$n: nessun container unhealthy" test -z "$LAST"
    evn "$n" exited 'docker ps -a --filter status=exited --format "{{.Names}} {{.Status}}"'
    chk "$n: nessun container terminato" test -z "$LAST"
  done
}

reg HA-05 L2 safe
t_HA_05() {
  local n c=0 h=""
  for n in "${CONTROLS[@]}"; do
    evn "$n" "vip" "ip -4 addr show $IFN_MGMT"
    if last_has "inet $VIP/"; then c=$((c+1)); h+="$n "; fi
  done
  chk "il VIP $VIP e' presente su un solo nodo (presente su: ${h:-nessuno})" test "$c" -eq 1
}

reg HA-06 L2 intr
t_HA_06() {
  local holder t0 t1 pf tf ppid tpid lost fails new="" start
  holder=$(vip_holder) || { set_status ERROR "VIP non trovato su nessun nodo"; return; }
  info "il VIP $VIP e' su $holder"
  pf=$T_DIR/${T_ID}_ping_vip.txt; tf=$T_DIR/${T_ID}_token_issue.txt
  ping -i 0.2 -c 250 -W 1 "$VIP" >"$pf" 2>&1 & ppid=$!
  ( for _ in $(seq 1 45); do if openstack token issue -f value -c id >/dev/null 2>&1; then echo ok; else echo ko; fi; sleep 1; done ) >"$tf" & tpid=$!
  sleep 5
  t0=$(date +%s.%N)
  evn "$holder" ferma_keepalived 'docker stop keepalived'
  local n
  for _ in $(seq 1 40); do
    for n in "${NODES[@]}"; do [[ $n == "$holder" ]] && continue
      if nx "$n" "ip -4 -o addr show | grep -q ' $VIP/'" 2>/dev/null; then new=$n; break; fi
    done
    [[ -n $new ]] && break; sleep 1
  done
  t1=$(date +%s.%N)
  evn "$holder" riavvia_keepalived 'docker start keepalived'
  wait "$ppid"; wait "$tpid"; echo "$pf" >>"$T_DIR/files.lst"; echo "$tf" >>"$T_DIR/files.lst"
  lost=$(grep -Eo '[0-9]+ received' "$pf" | awk '{print 250-$1}')
  fails=$(grep -c ko "$tf")
  metric "tempo_failover_vip" "$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", b-a}')" "s (rilevazione)"
  metric "pacchetti_persi_ping" "${lost:-?}" "su 250 (0,2 s ciascuno)"
  chk "il VIP passa a un altro nodo (ora su: ${new:-nessuno})" test -n "$new"
  chk "interruzione del ping <= ${HA_FAILOVER_MAX_S} s (${lost:-?} pacchetti persi)" num_le "$(awk -v l="${lost:-9999}" 'BEGIN{print l*0.2}')" "$HA_FAILOVER_MAX_S"
  chk "le API restano disponibili (token non emessi: $fails su 45, ammessi <= 3)" num_le "$fails" 3
}

reg HA-07 L2 dest bm
reg HA-08 L2 dest bm
reg HA-09 L2 dest bm
reg HA-10 L2 dest bm

reg HA-11 L2 safe
t_HA_11() {
  local up
  evo cinder_servizi volume service list -f json
  # FIX: Kolla con Ceph imposta backend_host (es. rbd:volumes): i cinder-volume dei nodi compaiono
  # come UN servizio condiviso. Si controlla che tutti i servizi cinder-volume siano up.
  local tot hosts
  up=$(pyj "len([x for x in d if x['Binary']=='cinder-volume' and x['State']=='up'])")
  tot=$(pyj "len([x for x in d if x['Binary']=='cinder-volume'])")
  hosts=$(pyj "' '.join(x['Host'] for x in d if x['Binary']=='cinder-volume')")
  info "servizi cinder-volume: $hosts"
  chk "almeno un cinder-volume attivo" num_ge "${up:-x}" 1
  chk "tutti i cinder-volume up (${up:-?} su ${tot:-?})" num_eq "${up:-x}" "${tot:-y}"
  chk "backend RBD" last_has 'rbd'
  # con backend_host condiviso l'API non mostra i singoli nodi: si verifica il container su ciascuno
  local n
  for n in "${CONTROLS[@]}"; do
    evn "$n" cinder_volume "docker ps --filter name=^cinder_volume\$ --format '{{.Names}} {{.Status}}'"
    chk "$n: container cinder_volume in esecuzione" last_has '^cinder_volume Up'
    chk "$n: cinder_volume non unhealthy" last_not 'unhealthy'
  done
}
