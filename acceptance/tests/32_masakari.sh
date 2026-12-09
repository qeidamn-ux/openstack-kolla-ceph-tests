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
# L3 - Masakari (MSK-01..06 senza spegnere nodi; MSK-07..13 sono negli scenari distruttivi, file 50)
## DAVE

msk_ready() {
  if [[ $HAVE_MASAKARI == auto ]]; then
    openstack segment list >/dev/null 2>&1 && HAVE_MASAKARI=yes || HAVE_MASAKARI=no
  fi
  [[ $HAVE_MASAKARI == yes ]] && return 0
  skip "Masakari non installato o API non raggiungibile (enable_masakari)"; return 1
}
# Fase A (senza fencing) o Fase B (fence_ipmilan). auto legge la configurazione
# effettiva del container masakari_hostmonitor; puo' essere forzato da acceptance.conf.
msk_no_fencing() {
  if [[ -n ${MASAKARI_NO_FENCING:-} && ${MASAKARI_NO_FENCING} != auto ]]; then
    [[ ${MASAKARI_NO_FENCING} == yes ]]; return
  fi
  local hm n=${CONTROLS[0]:-${NODES[0]}}
  hm=$(nx "$n" "docker exec masakari_hostmonitor grep -E '^disable_ipmi_check' /etc/masakari-monitors/masakari-monitors.conf" 2>/dev/null) || return 1
  [[ $hm =~ [Tt]rue ]]
}
# segmento di failover da usare: quello esistente con tutti i nodi, altrimenti ne crea uno e lo lascia (serve agli scenari)
MSK_SEG=""
msk_segment() {
  [[ -n $MSK_SEG ]] && return 0
  MSK_SEG=$(openstack segment list -f value -c uuid -c name | awk '{print $1}' | head -n1)
  if [[ -z $MSK_SEG ]]; then
    MSK_SEG=$(openstack segment create os-seg auto compute -f value -c uuid) || return 1
    MSK_SEG_CREATED=1
    local n
    for n in "${COMPUTES[@]}"; do openstack segment host create "$n" COMPUTE SSH False False "$MSK_SEG" >/dev/null || return 1; done
  fi
}
# VM protetta da Masakari
msk_vm() {  # msk_vm NOME NODO
  vm_ensure "$1" --host "$2" --property HA_Enabled=True || return 1
  openstack server set --property HA_Enabled=True "$P-$1" >/dev/null 2>&1
  return 0
}

# FIX (blocco 13): dopo HA-06 Masakari ha ricevuto in lab una notifica COMPUTE_HOST STOPPED per node02,
# finita in errore, e node02 e' rimasto on_maintenance=True. Masakari non recupera le VM di un host in
# manutenzione: i test di recupero risultavano FAIL per un ambiente non pronto, non per un difetto.
msk_in_manutenzione() {   # una riga per ogni host Masakari con on_maintenance=True: "host uuid segmento"
  local s
  for s in $(openstack segment list -f value -c uuid 2>/dev/null); do
    openstack segment host list "$s" -f json 2>/dev/null | python3 -c 'import json,sys
for h in json.load(sys.stdin):
    v = h.get("on_maintenance", h.get("On Maintenance"))
    if v in (True, "True", "true", 1, "1"):
        print(h.get("name") or h.get("Name"), h.get("uuid") or h.get("UUID"), sys.argv[1])' "$s"
  done
  return 0
}
msk_host_pronti() {   # ERROR "ambiente non pronto" se un host Masakari e' in manutenzione
  ev_run manutenzione "host Masakari con on_maintenance=True" msk_in_manutenzione
  [[ -z $LAST ]] && return 0
  MSK_MAINT_MSG="ambiente non pronto: host Masakari in manutenzione (on_maintenance=True): $(awk '{printf "%s%s", (NR>1?", ":""), $1}' <<<"$LAST"). Ripristino: openstack segment host update --on_maintenance False <segmento> <host> ($(awk '{printf "%s%s %s", (NR>1?"; ":""), $3, $2}' <<<"$LAST"))"
  set_status ERROR "$MSK_MAINT_MSG"
  return 1
}

reg MSK-01 L3 safe
t_MSK_01() {
  msk_ready || return
  local n c
  evall masakari "docker ps --format '{{.Names}}'"
  for n in "${CONTROLS[@]}"; do
    LAST=${OUT_N[$n]}
    for c in masakari_api masakari_engine masakari_hostmonitor hacluster_corosync hacluster_pacemaker; do
      chk "[$n] $c" last_has "^$c\$"
    done
  done
  for n in "${COMPUTES[@]}"; do
    LAST=${OUT_N[$n]}
    chk "[$n] masakari_instancemonitor" last_has '^masakari_instancemonitor$'
    [[ " ${CONTROLS[*]} " == *" $n "* ]] || chk "[$n] hacluster_pacemaker_remote" last_has '^hacluster_pacemaker_remote$'
  done
}

reg MSK-02 L3 mut
t_MSK_02() {
  msk_ready || return
  msk_segment
  evo segmenti segment list -f json
  chk "esiste un segmento con metodo auto" test "$(pyj "len([s for s in d if s.get('recovery_method')=='auto'])")" -ge 1
  evo host segment host list "$MSK_SEG" -f json
  chk "il segmento contiene ${#COMPUTES[@]} host (i nodi compute)" test "$(pyj 'len(d)')" -eq "${#COMPUTES[@]}"
  # FIX (blocco 13): un host rimasto in manutenzione non viene piu' protetto da Masakari
  chk "nessun host del segmento in manutenzione ($(pyj "', '.join(h.get('name','?') for h in d if h.get('on_maintenance') in (True,'True','true')) or 'nessuno'"))" \
    test "$(pyj "len([h for h in d if h.get('on_maintenance') in (True,'True','true')])")" -eq 0
  [[ -n ${MSK_SEG_CREATED:-} ]] && note "segmento os-seg creato dal collaudo e lasciato in esercizio (necessario ai test MSK-07..13)"
  # validazione: la creazione di un secondo segmento con metodo non valido deve essere rifiutata
  # FIX: nome con il prefisso del collaudo e registrato per la pulizia, se per errore venisse accettato
  ev_run metodo_errato "segmento con recovery_method non valido" openstack segment create "$P-bad" invalid compute
  chk "metodo non valido rifiutato" last_rc
  last_rc0 && res_add segment "$P-bad"
  return 0
}

reg MSK-03 L3 mut
t_MSK_03() {
  msk_ready || return
  local a=${COMPUTES[0]} b=${COMPUTES[1]} ip loss migra_rc obs_host
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  msk_vm m3 "$a" || { chk "creazione VM m3" false; return; }
  # FIX: prima il nome "obs" era gia' usato da CMP-10/BLK-08: server show andava in errore
  # ("More than one Server") e l'osservatore risultava "non schedulato"
  vm_up obs_msk03 --host "$b" || { chk "creazione VM osservatrice" false; return; }
  obs_host=$(vm_host obs_msk03)
  [[ -n $obs_host && $obs_host != none ]] || { chk "osservatore schedulato" false; return; }
  vm_wait_ssh m3 240; vm_wait_ssh obs_msk03 240
  ip=$(vm_ip m3)
  evo disabilita compute service set --disable --disable-reason "collaudo MSK-03" "$a" nova-compute
  obs_ping_start obs_msk03 "$ip" 60; sleep 3
  evo migra server migrate --live-migration --wait "$P-m3"; migra_rc=$LAST_RC
  evo riabilita compute service set --enable "$a" nova-compute
  # DAVE: LAST_RC dopo 'riabilita' non era piu' quello della migrazione.
  chk "migrazione riuscita" num_eq "$migra_rc" 0
  chk "la VM non e' piu' su $a" test "$(vm_host m3)" != "$a"
  chk "VM ACTIVE" test "$(vm_status m3)" == ACTIVE
  sleep 60
  # DAVE: conserva l'evidenza del ping anche quando la perdita non viene misurata.
  ev_run ping "perdita di pacchetti misurata dall'osservatore" obs_ping_loss obs_msk03
  loss=$LAST
  metric "perdita_ping" "${loss:-?}" "%"
  chk "perdita di pacchetti contenuta (<=10%)" num_le "${loss:-100}" 10
}

reg MSK-04 L3 mut
t_MSK_04() {
  msk_ready || return
  local a=${COMPUTES[0]} v ids i errs left err0 nuove vms
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  msk_vm d1 "$a"; msk_vm d2 "$a"
  evo vol volume create --size 1 -f value -c id "$P-vdrain"; v=$LAST; res_add volume "$v"
  wait_for 60 3 bash -c "[[ \$(openstack volume show '$v' -f value -c status) == available ]]"
  evo attach server add volume "$P-d1" "$v"; vol_wait "$v" in-use 60
  vm_wait_ssh d1 240
  vm_exec d1 "sudo mkfs.ext3 -q /dev/vdb && sudo mkdir -p /mnt/v && sudo mount /dev/vdb /mnt/v && sudo sh -c 'nohup sh -c \"while :; do date +%s >> /mnt/v/io.log; sync; sleep 1; done\" >/dev/null 2>&1 &'" >/dev/null
  sleep 5
  evo disabilita compute service set --disable --disable-reason "collaudo MSK-04" "$a" nova-compute
  # FIX: prima si migravano TUTTE le VM del nodo (anche di altri progetti e SHUTOFF, che non si
  # migrano a caldo): "left" restava > 0 e in esercizio si spostavano VM non di prova.
  # Ora si svuotano solo le VM ACTIVE del collaudo; le altre sono elencate in evidenza.
  ev_run vm_sul_nodo "VM presenti su $a prima dello svuotamento" openstack server list --host "$a" --all-projects -f value -c ID -c Name -c Status
  ids=$(awk -v p="$P-" 'index($2,p)==1 && $3=="ACTIVE"{print $1}' <<<"$LAST"); vms=$LAST
  info "VM non del collaudo su $a (non spostate): $(awk -v p="$P-" 'index($2,p)!=1{print $2"("$3")"}' <<<"$LAST" | tr '\n' ' ')"
  chk "VM del collaudo da svuotare presenti su $a" test -n "$ids"
  # FIX (blocco 14): si confrontano solo le VM in ERROR comparse durante lo svuotamento (prima contava
  # anche aa4, messa in ERROR apposta da CMP-11) e ogni migrazione rifiutata lascia in evidenza il motivo
  err0=$(openstack server list --all-projects --status ERROR -f value -c ID 2>/dev/null | sort)
  errs=0
  for i in $ids; do
    if ! openstack server migrate --live-migration "$i" >/dev/null 2>"$T_DIR/migra_err.txt"; then
      errs=$((errs+1))
      ev_run "rifiutata_$i" "migrazione rifiutata: $(awk -v id="$i" '$1==id{print $2}' <<<"$vms")" cat "$T_DIR/migra_err.txt"
    fi
  done
  rm -f "$T_DIR/migra_err.txt"
  wait_for 600 5 bash -c "[[ -z \$(openstack server list --host '$a' --all-projects -f value -c ID -c Status | grep -E 'MIGRATING') ]]"
  left=0; [[ -n $ids ]] && left=$(openstack server list --host "$a" --all-projects -f value -c ID | grep -cxF "$ids")
  evo riabilita compute service set --enable "$a" nova-compute
  chk "richieste di migrazione accettate (rifiutate: $errs)" test "$errs" -eq 0
  chk "nessuna VM del collaudo resta su $a (restano: $left)" test "$left" -eq 0
  evo errori server list --all-projects --status ERROR -f value -c ID -c Name
  nuove=$(awk 'NR==FNR{v[$1]=1; next} !($1 in v){print $2}' <(printf '%s\n' "$err0") <(printf '%s\n' "$LAST") | grep -v '^$' | paste -sd' ')
  chk "nessuna VM finita in ERROR durante lo svuotamento${nuove:+ ($nuove)}" test -z "$nuove"
  sleep 3
  # FIX: il file e' scritto da root (sudo sh): la lettura senza sudo dava "Permission denied" e il gap non
  # veniva misurato (KO anche con I/O regolare)
  ev_run io_log "campioni scritti durante lo svuotamento" vm_exec d1 "sudo wc -l /mnt/v/io.log; sudo awk 'NR>1{d=\$1-p; if(d>m)m=d} {p=\$1} END{print \"max_gap_s\",m}' /mnt/v/io.log"
  chk "I/O sul volume continuato (gap massimo <= 15 s)" last_eval 'g=$(grep -Eo "max_gap_s [0-9]+" <<<"$LAST" | cut -d" " -f2); [ "${g:-99}" -le 15 ]'
}

reg MSK-05 L3 intr
# FIX (blocco 13): "virsh destroy" genera l'evento LIFECYCLE/STOPPED_DESTROYED, che masakari-engine
# scarta per costruzione (masakari/engine/instance_events.py, 2025.1: per LIFECYCLE gestisce solo
# STOPPED_FAILED) anche con process_all_instances=true. In lab la notifica arrivava e finiva "ignored",
# e il test risultava FAIL come se Masakari non funzionasse. Un crash vero e' la morte del processo
# qemu: kill -9 genera STOPPED_FAILED. Le evidenze distinguono ora "notifica ignorata da Masakari"
# (evento non gestito) da "notifica elaborata ma VM non ripartita".
t_MSK_05() {
  msk_ready || return
  local a=${COMPUTES[0]} inst sid prima nid st ev
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  msk_host_pronti || return
  msk_vm c5 "$a"; vm_wait_ssh c5 240
  inst=$(openstack server show "$P-c5" -f value -c OS-EXT-SRV-ATTR:instance_name)
  sid=$(openstack server show "$P-c5" -f value -c id)
  [[ -n $inst && -n $sid ]] || { set_status ERROR "istanza libvirt della VM c5 non trovata"; return; }
  # si conta solo cio' che succede DOPO il guasto: notifiche VM gia' presenti escluse
  prima=$(msk_vm_notif_ids | paste -sd' ')
  evn "$a" kill_qemu "p=\$(pgrep -f -- 'guest=$inst[,]' | head -n1); [ -n \"\$p\" ] || { echo 'processo qemu di $inst non trovato' >&2; exit 1; }; ps -o pid=,args= -p \$p | cut -c1-160; kill -9 \$p && echo \"SIGKILL inviato al qemu \$p\""
  chk "processo qemu dell'istanza terminato con SIGKILL (crash simulato)" last_rc0 || return
  if wait_for 180 5 msk_vm_notif_nuova "$sid" "$prima"; then
    nid=$MSK_NID
    chk "nuova notifica VM per l'istanza dall'instancemonitor (${WAITED}s)" true
  else
    chk "nuova notifica VM per l'istanza dall'instancemonitor entro 180 s" false
    evo notifiche notification list -f json
    return
  fi
  # attesa dell'esito dell'engine: new/running -> finished, ignored, failed o error
  wait_for 300 5 msk_notif_conclusa "$nid"
  evo notifica notification show "$nid" -f json
  read -r st ev _ < <(msk_notif_campi <<<"$LAST")
  info "notifica $nid: evento $ev, stato $st"
  case $st in
    ignored)
      chk "notifica elaborata da masakari-engine (stato ignored: evento $ev non gestito da Masakari, nessun recupero avviato)" false
      note "notifica ignorata da Masakari (evento $ev): non e' un mancato riavvio della VM"
      evo notifiche notification list -f json
      return;;
    finished)
      chk "notifica elaborata da masakari-engine (evento $ev, stato finished)" true;;
    *)
      chk "notifica elaborata da masakari-engine (evento $ev, stato ${st:-?})" false;;
  esac
  # il dominio dopo il crash e' "shut off": tornare "running" richiede un riavvio vero
  if wait_for 420 5 msk_vm_back c5 "$inst"; then
    chk "la VM torna ACTIVE con il dominio libvirt in esecuzione (tempo ${WAITED}s)" true; metric "recupero_vm" "$WAITED" s
  else
    chk "VM non ripartita: non torna ACTIVE con il dominio in esecuzione entro 420 s (notifica ${st:-?})" false
  fi
  evo notifiche notification list -f json
}
# legge il JSON di "notification show" (anche con payload restituito come testo) e stampa
# "stato evento/vir_domain_event instance_uuid"
msk_notif_campi() { python3 -c 'import json,sys,ast
d=json.loads(sys.stdin.read() or "{}")
p=d.get("payload") or {}
if isinstance(p,str):
    try: p=json.loads(p)
    except Exception:
        try: p=ast.literal_eval(p)
        except Exception: p={}
print(d.get("status","?"), "%s/%s" % (p.get("event","?"), p.get("vir_domain_event","?")), p.get("instance_uuid","?"))' 2>/dev/null || echo "? ?/? ?"; }
msk_vm_notif_ids() { openstack notification list -f json 2>/dev/null | python3 -c 'import json,sys
for x in json.load(sys.stdin):
    if x.get("type")=="VM": print(x.get("notification_uuid"))' 2>/dev/null; return 0; }
msk_vm_notif_nuova() {   # msk_vm_notif_nuova SERVER_ID "ID GIA' PRESENTI": imposta MSK_NID
  local id
  for id in $(msk_vm_notif_ids); do
    [[ " $2 " == *" $id "* ]] && continue
    if [[ $(openstack notification show "$id" -f json 2>/dev/null | msk_notif_campi | awk '{print $3}') == "$1" ]]; then
      MSK_NID=$id; return 0
    fi
  done
  return 1
}
msk_notif_conclusa() { [[ $(openstack notification show "$1" -f value -c status 2>/dev/null) =~ ^(finished|ignored|failed|error)$ ]]; }
msk_vm_back() {   # msk_vm_back NOME ISTANZA_LIBVIRT
  local h; [[ $(vm_status "$1") == ACTIVE ]] || return 1
  h=$(vm_host "$1"); [[ -n $h && $h != none ]] || return 1
  nx "$h" "docker exec nova_libvirt virsh domstate $2" 2>/dev/null | grep -qx running
}

reg MSK-06 L3 intr
# nel deploy non c'e' il processmonitor: un processo morto lo riporta su chi gestisce il container.
# FIX (blocco 14): nelle versioni recenti di Kolla i container possono essere gestiti da unita' systemd
# (kolla-<nome>-container.service): il riavvio lo fa systemd e RestartCount di Docker resta invariato.
# In lab il 4/12 nova_compute era ripartito (servizio up, heartbeat recente) ma il test dava KO perche'
# guardava solo RestartCount. Ora conta un nuovo avvio del container (StartedAt cambiato e in esecuzione), da
# chiunque sia fatto, e l'evidenza registra chi lo gestisce.
msk_restarted() { local s r; read -r s r < <(nx "$1" "docker inspect -f '{{.State.StartedAt}} {{.State.Running}}' nova_compute"); [[ -n $s && $s != "$2" && $r == true ]]; }
msk_compute_up() { [[ $(openstack compute service list --service nova-compute --host "$1" -f value -c State 2>/dev/null) == up ]]; }
t_MSK_06() {
  msk_ready || return
  local a=${COMPUTES[0]} st0 chi
  evn "$a" gestore "docker inspect -f 'StartedAt={{.State.StartedAt}} RestartCount={{.RestartCount}} restart_policy={{.HostConfig.RestartPolicy.Name}}' nova_compute; systemctl list-units --all --no-legend --plain 'kolla-nova_compute*' 2>/dev/null; true"
  st0=$(grep -o 'StartedAt=[^ ]*' <<<"$LAST" | cut -d= -f2)
  chi=$(grep -q 'kolla-nova_compute' <<<"$LAST" && echo "systemd (kolla-nova_compute-container.service)" || echo "restart policy di Docker ($(grep -o 'restart_policy=[^ ]*' <<<"$LAST" | cut -d= -f2))")
  # Docker tratta "docker kill" come un arresto manuale e non applica la restart policy;
  # un crash vero si simula con SIGKILL al processo principale del container
  evn "$a" kill_compute "kill -9 \$(docker inspect -f '{{.State.Pid}}' nova_compute)"
  chk "processo principale di nova_compute terminato (SIGKILL)" last_rc0
  if wait_for 240 5 msk_restarted "$a" "${st0:-x}"; then
    chk "nova_compute riavviato automaticamente da $chi (${WAITED}s)" true; metric "riavvio_processo" "$WAITED" s
  else
    chk "nova_compute riavviato automaticamente entro 240 s (gestore: $chi)" false
    nx "$a" "systemctl start kolla-nova_compute-container.service 2>/dev/null || docker start nova_compute" >/dev/null 2>&1   # ripristino
  fi
  evn "$a" dopo "docker inspect -f 'StartedAt={{.State.StartedAt}} RestartCount={{.RestartCount}} Running={{.State.Running}}' nova_compute"
  wait_for 180 5 msk_compute_up "$a"
  evo servizio compute service list --service nova-compute -f json
  chk "nova-compute su $a risulta up" test "$(pyj "len([x for x in d if x['Host']=='$a' and x['State']=='up'])")" -eq 1
  note "nessun processmonitor nel deploy (container hacluster + hostmonitor + instancemonitor): il riavvio del processo e' compito di $chi"
}

reg MSK-09 L5 man bm
t_MSK_09() {
  if msk_no_fencing; then
    limite "Fencing non attivo (Fase A, disable_ipmi_check=true): il test di fencing non e' eseguibile e lo split-brain non e' protetto"
    note "stato del fencing verificato da MSK-14; per la produzione serve la Fase B con fence_ipmilan sulla VLAN BMC"
    return 0
  fi
  manual "Fencing. Scollegare i due link di bond0 di UN nodo mantenendolo alimentato (porte dello switch in shutdown o cavi), con VM protette da Masakari sul nodo.
Atteso: il nodo viene spento via IPMI PRIMA dell'evacuate; nessuna VM duplicata; un solo client scrive sul volume (rbd status <pool>/<immagine> mostra un solo watcher).
Allegare: openstack notification list, ipmitool chassis power status, rbd status prima e dopo."
}

reg MSK-14 L3 safe
t_MSK_14() {
  msk_ready || return
  [[ -n ${SUITE_DIR:-} ]] || { skip "SUITE_DIR non configurato: impossibile eseguire 04_masakari.sh --verify"; return; }
  nx "$KOLLA_HOST" "test -f '$SUITE_DIR/04_masakari.sh'" >/dev/null 2>&1 \
    || { skip "04_masakari.sh non trovato in $SUITE_DIR su $KOLLA_HOST (impostare SUITE_DIR)"; return; }
  local nofence=0
  msk_no_fencing && nofence=1
  local opts=(--verify)
  (( nofence )) && opts+=(--accept-no-fencing)
  evk verify "cd '$SUITE_DIR' && sudo LAB_MODE=$([[ $ENV_TYPE == lab ]] && echo 1 || echo 0) bash 04_masakari.sh ${opts[*]}"
  chk "04_masakari.sh --verify senza errori" last_rc0
  chk "Masakari operativo" last_has 'Masakari operativo'
  if (( nofence )); then
    chk "fencing non attivo dichiarato dal deploy" last_has 'FENCING NON ATTIVO'
    limite "Fase A senza fencing (disable_ipmi_check=true): split-brain non protetto; serve Fase B (fence_ipmilan)"
  else
    chk "fencing attivo (Fase B)" last_not 'FENCING NON ATTIVO'
  fi
}
## DAVE
