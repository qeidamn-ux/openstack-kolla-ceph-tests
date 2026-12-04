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
# L3 - Keystone (IAM), Glance (IMG), Nova e Placement (CMP), GPU

# ------------------------------------------------------------------ helper condivisi
vm_ensure() {  # vm_ensure NOME [opzioni vm_up]: crea la VM se non esiste ancora in questa esecuzione
  local n=$1
  [[ -n ${VM_ID[$n]:-} ]] && return 0
  fx_all || return 1
  vm_up "$@"
}
cirros_file() {
  if [[ -n $CIRROS_IMG && -r $CIRROS_IMG ]]; then echo "$CIRROS_IMG"; return; fi
  [[ -s $RUN_DIR/cirros.img ]] || curl -sfL -m 180 -o "$RUN_DIR/cirros.img" "$CIRROS_URL" || return 1
  echo "$RUN_DIR/cirros.img"
}
# DAVE: il ping viene avviato dal namespace ovnmeta dell'host dell'osservatore,
# non dentro la VM: il vecchio nohup/SSH perdeva il file e restituiva una perdita vuota.
# DAVE: Nova restituisce 'none' come host per una VM non schedulata: non usarlo come hostname SSH.
# DAVE: il ping deve partire da dentro la VM osservatrice. Il vecchio metodo
# usava il namespace ovnmeta dell'hypervisor e dava 100% di perdita quando la
# VM migrava su un altro nodo (overlay non equivalente al traffico tenant).
obs_ping_start() {   # obs_ping_start NOME_OSS IP CONTA
  local n=$1 ip=$2 cnt=$3
  vm_exec "$n" "rm -f /tmp/$P-ping-$n.txt; nohup ping -c $cnt $ip > /tmp/$P-ping-$n.txt 2>&1 &" >/dev/null 2>&1
}
obs_ping_loss() {    # stampa la percentuale di perdita
  local n=$1
  vm_exec "$n" "i=0; while [ \$i -lt 120 ]; do grep -q 'packet loss' /tmp/$P-ping-$n.txt && break; sleep 1; i=\$((i+1)); done; grep -Eo '[0-9]+([.][0-9]+)?% packet loss' /tmp/$P-ping-$n.txt | tail -n1 | grep -Eo '[0-9]+([.][0-9]+)?'"
}
# crea N VM in blocchi senza attendere; stampa quante diventano ACTIVE; imposta MASS_ERR con quante in ERROR
mass_create() {   # mass_create PREFISSO FLAVOR TOTALE [BLOCCO]
  local pre=$1 flv=$2 tot=$3 blk=${4:-10} made=0 act err i b out
  MASS_ERR=0; MASS_ACTIVE=0
  while (( made < tot )); do
    b=$(( tot - made < blk ? tot - made : blk ))
    openstack server create --flavor "$flv" --image "$FX_IMG" --network "$FX_NET" --key-name "$FX_KEY" \
      --security-group "$FX_SG" --min 1 --max "$b" "$P-$pre-$made" >/dev/null 2>&1 || { MASS_ERR=1; break; }
    made=$((made + b))
    wait_for 600 5 bash -c "! openstack server list -f value -c Name -c Status | grep '$P-$pre' | grep -qE 'BUILD|scheduling'"
    err=$(openstack server list -f value -c Name -c Status | grep "$P-$pre" | grep -c ERROR)
    (( err > 0 )) && { MASS_ERR=$err; break; }
  done
  MASS_ACTIVE=$(openstack server list -f value -c Name -c Status | grep "$P-$pre" | grep -c ACTIVE)
  MASS_TOTAL=$(openstack server list -f value -c Name | grep -c "$P-$pre")
  res_add massprefix "$P-$pre"
  return 0
}
mass_delete() {
  local pre=$1 ids
  ids=$(openstack server list -f value -c ID -c Name | grep "$P-$pre" | awk '{print $1}')
  [[ -n $ids ]] && openstack server delete $ids >/dev/null 2>&1
  wait_for 300 5 bash -c "! openstack server list -f value -c Name | grep -q '$P-$pre'"
}

# ------------------------------------------------------------------ IAM
reg IAM-01 L3 safe
t_IAM_01() {
  evo catalogo catalog list
  chk "catalogo interrogabile" last_rc0
  evo endpoint endpoint list -f json
  chk "tutti gli endpoint puntano al VIP $VIP" test "$(pyj "all('$VIP' in e['URL'] for e in d)")" == True
  info "endpoint rilevati: $(pyj 'len(d)')"
}

reg IAM-02 L3 safe
t_IAM_02() {
  evo token token issue -f value -c id
  chk "token emesso" last_rc0
}

reg IAM-03 L3 safe
t_IAM_03() {
  local p
  evo progetti project list -f value -c Name
  # FIX: "demo" esiste solo se il deploy lo crea: elenco configurabile (EXP_PROJECTS)
  for p in ${EXP_PROJECTS:-admin service}; do chk "progetto $p presente" last_has "^$p\$"; done
  evo assegnazioni role assignment list --names
  chk "il ruolo admin e' assegnato" last_has 'admin'
}

reg IAM-04 L3 mut
t_IAM_04() {
  fx_member || { set_status ERROR "impossibile creare il progetto/utente di prova"; return; }
  evm tutti_i_progetti openstack server list --all-projects
  chk "elenco di tutti i progetti rifiutato (403)" last_rc
  chk "messaggio di divieto (403/Forbidden/not allowed)" bash -c "grep -Eqi '403|forbidden|not allowed|policy' <<<\"$LAST_ERR\""
}

reg IAM-05 L3 mut
t_IAM_05() {
  local i id n=0 netid subid
  fx_all || { set_status ERROR "fixture non disponibili: $LAST"; return; }
  fx_member || { set_status ERROR "progetto di prova non creabile"; return; }
  # FIX: $MEMBER/$PRJ non esistevano e "quota set" non ha --user: la quota non veniva mai impostata
  evo quota quota set --instances 2 "$MEMBER_PRJ"
  chk "quota di 2 istanze impostata sul progetto di prova" last_rc0
  evm rete openstack network create "$P-mnet" -f value -c id; netid=$LAST; res_add network "$netid"
  evm subnet openstack subnet create --network "$netid" --subnet-range 10.78.0.0/24 "$P-msub" -f value -c id; res_add subnet "$LAST"
  for i in 1 2 3; do
    evm "vm$i" openstack server create --flavor "$FLAVOR_TINY" --image "$FX_IMG" --network "$netid" -f value -c id "$P-q$i"
    if last_rc0; then id=$(tail -n1 <<<"$LAST"); res_add server "$id"; n=$((n+1)); fi
  done
  chk "le prime due VM sono accettate (accettate: $n)" test "$n" -eq 2
  # FIX: l'errore di quota arriva su stderr (LAST_ERR), non su stdout
  chk "la terza VM e' rifiutata per quota" bash -c "grep -Eqi 'quota' <<<\"\$1\"" _ "$LAST_ERR"
  evo ripristina_quota quota set --instances 10 "$MEMBER_PRJ"
}

reg IAM-06 L3 mut
t_IAM_06() {
  fx_member || { set_status ERROR "progetto di prova non creabile"; return; }
  evm progetti_visibili openstack project list --my-projects -f value -c Name
  chk "l'utente member vede solo il proprio progetto" test "$LAST" == "$MEMBER_PRJ"
  evm modifica_altro_progetto openstack project set --description x admin
  chk "modifica del progetto admin rifiutata" last_rc
  evm server_propri openstack server list -f value -c Name
  chk "nessuna VM degli altri progetti visibile" last_not "^$P-(t1|obs|a|b)"
}

# ------------------------------------------------------------------ IMG
reg IMG-01 L3 mut
t_IMG_01() {
  local f
  f=$(cirros_file) || { set_status ERROR "file cirros non disponibile (CIRROS_IMG o accesso a CIRROS_URL)"; return; }
  evo carica image create --disk-format qcow2 --container-format bare --file "$f" --public -f value -c id "$P-cirros"
  chk "caricamento riuscito" last_rc0
  IMG1_ID=$(tail -n1 <<<"$LAST"); res_add image "$IMG1_ID"; IMG1_FILE=$f
  evo stato image show "$IMG1_ID" -f value -c status
  chk "stato active" test "$LAST" == active
}

reg IMG-02 L3 mut
t_IMG_02() {
  [[ -n ${IMG1_ID:-} ]] || t_IMG_01
  evc rbd_images 'rbd -p images ls'
  chk "l'ID dell'immagine compare nel pool images" last_has "${IMG1_ID:-xxxxxxxx}"
}

reg IMG-03 L3 mut
t_IMG_03() {
  [[ -n ${IMG1_ID:-} ]] || t_IMG_01
  evo scarica image save --file "$RUN_DIR/img-dl.img" "$IMG1_ID"
  chk "download riuscito" last_rc0
  ev hash_originale sha256sum "$IMG1_FILE"; local a=${LAST%% *}
  ev hash_scaricato sha256sum "$RUN_DIR/img-dl.img"; local b=${LAST%% *}
  chk "hash identico a quello dell'originale" test "$a" == "$b"
  rm -f "$RUN_DIR/img-dl.img"
}

reg IMG-04 L3 mut
t_IMG_04() {
  local f id
  fx_member || { set_status ERROR "progetto di prova non creabile"; return; }
  f=$(cirros_file) || { set_status ERROR "file cirros non disponibile"; return; }
  evo privata image create --disk-format qcow2 --container-format bare --file "$f" --private -f value -c id "$P-privata"
  id=$(tail -n1 <<<"$LAST"); res_add image "$id"
  evm lettura_altro_progetto openstack image show "$id"
  chk "l'immagine privata non e' visibile da un altro progetto" last_rc
}

reg IMG-05 L3 mut heavy
t_IMG_05() {
  local f=$RUN_DIR/grande.raw id t0 t1
  truncate -s 2500M "$f" && dd if=/dev/urandom of="$f" bs=1M count=64 conv=notrunc status=none
  t0=$(date +%s)
  evo carica_grande image create --disk-format raw --container-format bare --file "$f" -f value -c id "$P-grande"
  t1=$(date +%s); id=$(tail -n1 <<<"$LAST"); res_add image "$id"; rm -f "$f"
  chk "caricamento riuscito" last_rc0
  evo stato image show "$id" -f value -c status
  chk "stato active" test "$LAST" == active
  metric "tempo_caricamento_2.5GB" "$((t1 - t0))" "s"
}

# ------------------------------------------------------------------ CMP
reg CMP-01 L3 safe
t_CMP_01() {
  local c
  evo servizi compute service list -f json
  c=$(pyj "len([x for x in d if x['Binary']=='nova-compute' and x['State']=='up'])")
  chk "nova-compute up su almeno ${#COMPUTES[@]} nodi (rilevati ${c:-0})" num_ge "${c:-0}" "${#COMPUTES[@]}"
  chk "nova-scheduler up" test "$(pyj "len([x for x in d if x['Binary']=='nova-scheduler' and x['State']=='up'])")" -ge 1
  chk "nova-conductor up" test "$(pyj "len([x for x in d if x['Binary']=='nova-conductor' and x['State']=='up'])")" -ge 1
}

reg CMP-02 L3 safe
# FIX (blocco 11): da Nova 2.88 "hypervisor list --long" non restituisce piu' vCPUs e Memory MB
# (con il client 6.x i campi mancano del tutto e il test dava sempre KO). vCPU e RAM si leggono
# dall'inventario di Placement (VCPU, MEMORY_MB); se il plugin osc-placement manca, dai campi
# dell'hypervisor quando ci sono, altrimenti dal nodo (nproc, MemTotal).
cmp02_risorse() {   # cmp02_risorse NODO -> imposta CMP02_V (vCPU), CMP02_M (MB), CMP02_SRC (fonte)
  local n=$1 rp v="" m="" src=""
  if [[ -n ${CMP02_RPJ:-} ]]; then
    rp=$(LAST=$CMP02_RPJ pyj "next((x.get('uuid') or x.get('UUID','') for x in d if str(x.get('name') or x.get('Name','')).split('.')[0]=='$n'), '')")
    if [[ -n $rp ]] && evo "inventario_$n" resource provider inventory list "$rp" -f json; then
      v=$(pyj "next((int(x['total']) for x in d if x['resource_class']=='VCPU'), '')")
      m=$(pyj "next((int(x['total']) for x in d if x['resource_class']=='MEMORY_MB'), '')")
      src=placement
    fi
  fi
  if [[ -z $v || -z $m ]]; then
    v=$(LAST=$CMP02_HVJ pyj "next((x.get('vCPUs') for x in d if x['Hypervisor Hostname'].split('.')[0]=='$n' and x.get('vCPUs') is not None), '')")
    m=$(LAST=$CMP02_HVJ pyj "next((x.get('Memory MB') for x in d if x['Hypervisor Hostname'].split('.')[0]=='$n' and x.get('Memory MB') is not None), '')")
    src=hypervisor
  fi
  if [[ -z $v || -z $m ]]; then
    evn "$n" risorse_nodo "nproc --all; awk '/^MemTotal:/{print int(\$2/1024)}' /proc/meminfo"
    v=$(sed -n 1p <<<"$LAST"); m=$(sed -n 2p <<<"$LAST"); src=nodo
  fi
  CMP02_V=$v; CMP02_M=$m; CMP02_SRC=$src
}
t_CMP_02() {
  local n vc v m src
  evo hypervisor hypervisor list --long -f json
  chk "almeno ${#COMPUTES[@]} hypervisor" test "$(pyj "len(d)")" -ge "${#COMPUTES[@]}"
  CMP02_HVJ=$LAST; CMP02_RPJ=""
  if evo resource_provider resource provider list -f json; then CMP02_RPJ=$LAST
  else info "plugin osc-placement assente: vCPU e RAM lette dall'hypervisor o dal nodo"; fi
  vc=$(( EXP_SOCKETS * EXP_CORES_PER_SOCKET * 2 ))
  for n in "${COMPUTES[@]}"; do
    cmp02_risorse "$n"; v=$CMP02_V; m=$CMP02_M; src=$CMP02_SRC
    info "$n: vCPU ${v:-?}, RAM ${m:-?} MB (fonte: ${src:-nessuna})"
    chk_hw "$n: vCPU = $vc (rilevate ${v:-?})" test "${v:-x}" == "$vc"
    chk_hw "$n: RAM >= 90% di $EXP_RAM_GB GB (rilevati ${m:-?} MB)" num_ge "${m:-}" "$(awk -v e="$EXP_RAM_GB" 'BEGIN{print e*1024*0.9}')"
    evn "$n" virt_type 'docker exec nova_compute grep -E "^virt_type" /etc/nova/nova.conf'
    if [[ $ENV_TYPE == baremetal ]]; then chk "$n: virt_type=kvm" last_has 'virt_type *= *kvm'; fi
  done
}

reg CMP-03 L3 safe
t_CMP_03() {
  local u placement tok first
  if openstack resource provider list -f value -c uuid >/dev/null 2>&1; then
    evo provider resource provider list -f json
    chk "almeno ${#COMPUTES[@]} resource provider" test "$(pyj "len(d)")" -ge "${#COMPUTES[@]}"
    # FIX: prima si accettava qualsiasi "reserved" > 0 (anche DISK_GB/VCPU) e solo dell'ultimo provider
    for u in $(pyj "' '.join(x['uuid'] for x in d)"); do
      evo "inventario_${u:0:8}" resource provider inventory list "$u" -f json
      chk "provider ${u:0:8}: MEMORY_MB con riserva > 0" test "$(pyj "[int(x.get('reserved') or 0) for x in d if x.get('resource_class')=='MEMORY_MB'][0] > 0")" == True
    done
    info "verificare in evidenza: allocation_ratio come configurati"
  else
    placement=$(openstack endpoint list --service placement --interface internal -f value -c URL 2>/dev/null | head -n1)
    placement=${placement%/}
    if [[ -z $placement ]]; then skip "client placement (osc-placement) assente ed endpoint placement non trovato"; return; fi
    tok=$(openstack token issue -f value -c id 2>/dev/null)
    ev_run provider "placement: resource providers (API)" curl -sf -H "X-Auth-Token: $tok" -H "OpenStack-API-Version: placement 1.12" "$placement/resource_providers"
    chk "almeno ${#COMPUTES[@]} resource provider" test "$(pyj "len(d.get('resource_providers', []))")" -ge "${#COMPUTES[@]}"
    u=$(pyj "' '.join(x['uuid'] for x in d.get('resource_providers', []))")
    first=""; for first in $u; do break; done
    if [[ -n $first ]]; then
      ev_run "inventario_${first:0:8}" "placement: inventories $first (API)" curl -sf -H "X-Auth-Token: $tok" -H "OpenStack-API-Version: placement 1.12" "$placement/resource_providers/$first/inventories"
      chk "inventario MEMORY_MB con riserva > 0" test "$(pyj "int(d.get('inventories',{}).get('MEMORY_MB',{}).get('reserved',0)) > 0")" == True
    else
      chk "inventario MEMORY_MB con riserva > 0" false
    fi
    info "fallback: inventario letto via API Placement (osc-placement non installato)"
  fi
}

reg CMP-04 L3 safe
t_CMP_04() {
  local f
  evo flavor flavor list -f value -c Name
  for f in "$FLAVOR_TINY" "$FLAVOR_SMALL" "$FLAVOR_MEDIUM" "$FLAVOR_LARGE"; do chk "flavor $f presente" last_has "^$f\$"; done
}

reg CMP-05 L3 mut
t_CMP_05() {
  local t0 t1
  fx_all || { set_status ERROR "fixture non disponibili: $LAST"; return; }
  t0=$(date +%s)
  vm_ensure t1 --host "${NODES[0]}"
  chk "VM creata e ACTIVE" last_rc0
  t1=$(date +%s); metric "tempo_avvio" "$((t1 - t0))" "s"
  chk "avvio in meno di 120 s" num_le "$((t1 - t0))" 120
  wait_for 120 4 bash -c "openstack console log show '$P-t1' | grep -q 'login:'"
  evo console_log console log show "$P-t1"
  chk "la console arriva al login" last_has 'login:'
}

reg CMP-06 L3 mut
t_CMP_06() {
  vm_ensure t1 --host "${NODES[0]}" || { set_status ERROR "VM t1 non creabile"; return; }
  evc rbd_vms 'rbd -p vms ls'
  chk "il disco della VM compare nel pool vms" last_has "${VM_ID[t1]}"
}

reg CMP-07 L3 mut
t_CMP_07() {
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  printf '#!/bin/sh\necho OS_USERDATA_OK\n' >"$RUN_DIR/ud.sh"
  vm_up ud --user-data "$RUN_DIR/ud.sh" || { chk "creazione VM con userdata" false; return; }
  wait_for 120 4 bash -c "openstack console log show '$P-ud' | grep -q OS_USERDATA_OK"
  evo console_log console log show "$P-ud"
  chk "userdata eseguito" last_has 'OS_USERDATA_OK'
  vm_wait_ssh ud 180
  ev_run ssh_chiave "accesso ssh con la keypair" vm_exec ud 'echo chiave_ok'
  chk "chiave installata (accesso ssh con la keypair)" last_has chiave_ok
}

reg CMP-08 L3 mut
t_CMP_08() {
  local url
  vm_ensure t1 --host "${NODES[0]}" || { set_status ERROR "VM t1 non creabile"; return; }
  evo console_url console url show -f value -c url "$P-t1"
  url=$LAST
  chk "URL della console emesso" last_has '^https?://'
  ev_run noVNC "apertura dell'URL" curl -s -o /dev/null -m 10 -w '%{http_code}' "$url"
  chk "noVNC risponde (HTTP 200)" last_has '^200$'
}

reg CMP-09 L3 mut
t_CMP_09() {
  vm_ensure t1 --host "${NODES[0]}" || { set_status ERROR "VM t1 non creabile"; return; }
  evo stop server stop "$P-t1"; vm_wait_status t1 SHUTOFF 120
  chk "stop -> SHUTOFF" test "$(vm_status t1)" == SHUTOFF
  evo start server start "$P-t1"; vm_wait_status t1 ACTIVE 120
  chk "start -> ACTIVE" test "$(vm_status t1)" == ACTIVE
  evo reboot server reboot --wait "$P-t1"
  chk "reboot -> ACTIVE" test "$(vm_status t1)" == ACTIVE
  evo resize server resize --flavor "$FLAVOR_SMALL" --wait "$P-t1"
  vm_wait_status t1 VERIFY_RESIZE 300
  chk "resize -> VERIFY_RESIZE" test "$(vm_status t1)" == VERIFY_RESIZE
  evo conferma server resize confirm "$P-t1"; vm_wait_status t1 ACTIVE 120
  chk "conferma del resize -> ACTIVE" test "$(vm_status t1)" == ACTIVE
  evo rebuild server rebuild --image "$FX_IMG" --wait "$P-t1"
  chk "rebuild -> ACTIVE" test "$(vm_status t1)" == ACTIVE
  VM_IPC=()
}

reg CMP-10 L3 mut
t_CMP_10() {
  local a b c loss ip
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  [[ ${#NODES[@]} -ge 3 ]] || { skip "servono almeno 3 nodi"; return; }
  a=${NODES[0]}; b=${NODES[1]}; c=${NODES[2]}
  vm_up lm --host "$a" || { chk "creazione VM lm" false; return; }
  vm_up obs_cmp10 --host "$b" || { chk "creazione VM osservatrice" false; return; }
  vm_wait_ssh obs_cmp10 240; vm_wait_ssh lm 240
  ip=$(vm_ip lm)
  obs_ping_start obs_cmp10 "$ip" 70; sleep 5
  # FIX (blocco 11): con --host il client richiede la microversione 2.30 ("--os-compute-api-version
  # 2.30 or greater is required when using --host"): senza, la migrazione non partiva mai.
  evo migrazione --os-compute-api-version 2.30 server migrate --live-migration --host "$c" --wait "$P-lm"
  chk "migrazione completata" last_rc0
  chk "la VM e' ACTIVE su $c" test "$(vm_status lm)|$(vm_host lm)" == "ACTIVE|$c"
  sleep 70
  loss=$(obs_ping_loss obs_cmp10)
  metric "perdita_ping_migrazione" "${loss:-?}" "%"
  chk "interruzione minima (perdita <= 5%)" num_le "${loss:-100}" 5
  # FIX: ogni test ha il proprio osservatore; lo si libera subito per non occupare il compute
  vm_down obs_cmp10
}

reg CMP-11 L3 mut
t_CMP_11() {
  local g i fail
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  evo gruppo server group create --policy anti-affinity -f value -c id "$P-ag"; g=$LAST; res_add sgroup "$g"
  for i in 1 2 3; do vm_up "aa$i" --hint "group=$g"; done
  evo host_vm server list --name "$P-aa" -f value -c Name -c Host
  chk "tre VM su tre host diversi" test "$(for i in 1 2 3; do vm_host "aa$i"; done | sort -u | wc -l)" -eq 3
  vm_up aa4 --hint "group=$g"
  chk "la quarta VM fallisce" last_rc
  evo quarta server show "$P-aa4" -f value -c status -c fault
  chk "quarta VM in ERROR (nessun host valido)" last_has 'ERROR'
  # FIX (blocco 14): le VM del gruppo anti-affinity restavano fino alla pulizia finale. In lab il 4/12
  # MSK-04 ha provato a spostare aa1 da node01 (impossibile: gli altri due host hanno gia' aa2 e aa3)
  # e ha contato aa4 (in ERROR per scelta di questo test) come "VM in errore".
  for i in 1 2 3 4; do vm_down "aa$i"; done
}

reg CMP-12 L3 mut heavy
t_CMP_12() {
  local n h tot used res bad=0
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  mass_create fill "$FLAVOR_LARGE" 400 10
  info "VM ACTIVE: $MASS_ACTIVE; in ERROR: $MASS_ERR"
  chk "il rifiuto avviene a risorse finite (almeno una VM in ERROR)" test "${MASS_ERR:-0}" -gt 0
  # FIX: prima un rifiuto per quota contava come "risorse finite": ora serve il fault NoValidHost
  ev_run fault "fault delle VM in ERROR" bash -c "for s in \$(openstack server list --name '^$P-fill' --status ERROR -f value -c ID); do openstack server show \$s -f value -c fault; done"
  chk "fault NoValidHost (risorse esaurite, non quota)" last_has 'No valid host|NoValidHost'

  evo hypervisor hypervisor list --long -f json
  for n in "${NODES[@]}"; do
    tot=$(pyj "[x['Memory MB'] for x in d if x['Hypervisor Hostname'].split('.')[0]=='$n'][0]")
    used=$(pyj "[x['Memory MB Used'] for x in d if x['Hypervisor Hostname'].split('.')[0]=='$n'][0]")
    info "$n: RAM impegnata $used MB su $tot MB"
    chk "$n: resta almeno la RAM riservata (usata <= totale)" num_le "${used:-0}" "${tot:-0}"
  done
  evn "${NODES[0]}" dmesg_oom 'dmesg | grep -ci "out of memory"'
  chk "nessun OOM kill" last_has '^0$'
  mass_delete fill
}

reg CMP-13 L3 dest bm

# ------------------------------------------------------------------ GPU
gpu_ready() {
  [[ -n $GPU_NODE ]] && return 0
  skip "nessun nodo GPU configurato (GPU_NODE)"; return 1
}
gpu_bdfs() { nx "$GPU_NODE" "lspci -D -d 10de: | grep -iE 'vga|3d|display' | awk '{print \$1}'"; }

reg GPU-01 L3 safe gpu bm
t_GPU_01() {
  gpu_ready || return
  evn "$GPU_NODE" lspci 'lspci -nn | grep -i nvidia'
  chk "$GPU_COUNT GPU NVIDIA visibili" test "$(grep -ciE 'vga|3d|display' <<<"$LAST")" -eq "$GPU_COUNT"
  chk "modello GPU atteso (GPU_MODEL_REGEX)" last_has "$GPU_MODEL_REGEX"
  evn "$GPU_NODE" nvidia_smi 'nvidia-smi --query-gpu=name,memory.total,power.limit --format=csv 2>&1'
  if last_rc0; then
    chk "memoria per GPU attesa (GPU_MEM_REGEX)" last_has "$GPU_MEM_REGEX"
    chk "limite di potenza atteso (GPU_POWER_REGEX)" last_has "$GPU_POWER_REGEX"
  else
    info "driver nvidia non caricato sull'host (atteso con vfio-pci, vedere GPU-03)"
  fi
}

reg GPU-02 L3 safe gpu bm
t_GPU_02() {
  gpu_ready || return
  local b groups=""
  evn "$GPU_NODE" iommu_dmesg 'dmesg | grep -iE "AMD-Vi|IOMMU" | head -n 20'
  chk "IOMMU attivo" last_has 'AMD-Vi|IOMMU.*enabled|DMAR'
  for b in $(gpu_bdfs); do
    evn "$GPU_NODE" "gruppo_$b" "readlink /sys/bus/pci/devices/$b/iommu_group"
    groups+="${LAST##*/} "
  done
  chk "ogni GPU in un gruppo IOMMU separato" test "$(tr ' ' '\n' <<<"$groups" | sed '/^$/d' | sort -u | wc -l)" -eq "$GPU_COUNT"
}

reg GPU-03 L3 safe gpu bm
t_GPU_03() {
  gpu_ready || return
  local b
  for b in $(gpu_bdfs); do
    evn "$GPU_NODE" "driver_$b" "lspci -k -s $b"
    chk "$b: driver in uso vfio-pci" last_has 'Kernel driver in use: vfio-pci'
    chk "$b: nessun driver nvidia sull'host" last_not 'Kernel driver in use: nvidia'
  done
}

reg GPU-04 L3 safe gpu
t_GPU_04() {
  gpu_ready || return
  evn "$GPU_NODE" nova_pci 'docker exec nova_compute grep -E "^(device_spec|passthrough_whitelist|alias)" /etc/nova/nova.conf'
  chk "device_spec/whitelist e alias PCI configurati" last_has 'device_spec|passthrough_whitelist'
  evo flavor flavor show "$GPU_FLAVOR" -f json
  chk "flavor $GPU_FLAVOR con pci_passthrough:alias" last_has 'pci_passthrough:alias'
  evo aggregati aggregate list --long
  chk "nodo GPU in un host aggregate dedicato" last_has "$GPU_NODE"
  evo provider resource provider list --name "$GPU_NODE" -f value -c uuid
  evo inventario resource provider inventory list "$LAST"
  # FIX: prima bastava una cifra qualsiasi uguale a GPU_COUNT in una riga PCI/CUSTOM
  chk "lo scheduler vede $GPU_COUNT dispositivi PCI" bash -c 'grep -E "PCI|CUSTOM" <<<"$1" | grep -Eq "(^|[^0-9])$2([^0-9]|\$)"' _ "$LAST" "$GPU_COUNT"
}

reg GPU-05 L3 mut gpu bm
t_GPU_05() {
  gpu_ready || return
  [[ -n $GPU_IMAGE ]] || { manual "Creare una VM dal flavor $GPU_FLAVOR con un'immagine che contiene il driver NVIDIA, poi lanciare nvidia-smi nella VM.
Atteso: GPU visibile con la memoria prevista. Per automatizzare impostare GPU_IMAGE (immagine con driver) e GPU_IMAGE_USER."; return; }
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  vm_up gpu1 --flavor "$GPU_FLAVOR" --image "$GPU_IMAGE" --user "$GPU_IMAGE_USER" || { chk "creazione VM GPU" false; return; }
  vm_wait_ssh gpu1 300
  ev_run nvidia_smi_vm "nvidia-smi nella VM" vm_exec gpu1 'nvidia-smi --query-gpu=name,memory.total --format=csv'
  chk "GPU visibile nella VM" last_has "$GPU_MODEL_REGEX"
  chk "memoria per GPU attesa" last_has "$GPU_MEM_REGEX"
}

reg GPU-06 L3 mut gpu
t_GPU_06() {
  gpu_ready || return
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  local i
  for i in $(seq 1 "$GPU_COUNT"); do vm_up "g$i" --flavor "$GPU_FLAVOR" --host "$GPU_NODE" --image "$FX_IMG"; chk "VM GPU $i ACTIVE" last_rc0; done
  vm_up "g$((GPU_COUNT+1))" --flavor "$GPU_FLAVOR" --image "$FX_IMG"
  chk "la VM oltre le GPU disponibili fallisce (NoValidHost)" last_rc
  vm_down "g$((GPU_COUNT+1))"
  vm_down g1
  vm_up gnew --flavor "$GPU_FLAVOR" --image "$FX_IMG"
  chk "dopo la cancellazione la GPU torna disponibile" last_rc0
}

reg GPU-07 L3 mut gpu
t_GPU_07() {
  gpu_ready || return
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  vm_ensure gmig --flavor "$GPU_FLAVOR" --host "$GPU_NODE" --image "$FX_IMG" || { chk "creazione VM GPU" false; return; }
  # FIX: l'API accetta la richiesta (202) e la migrazione fallisce dopo: si verifica che la VM resti sull'host
  local h0; h0=$(vm_host gmig)
  evo live_migration server migrate --live-migration --wait "$P-gmig"
  wait_for 120 5 bash -c "[[ \$(openstack server show '$P-gmig' -f value -c status) != MIGRATING ]]"
  chk "live migration non eseguita (VM ancora su $h0)" test "$(vm_host gmig)" == "$h0"
  evo stato server show "$P-gmig" -f value -c status
  chk "la VM resta ACTIVE" test "$LAST" == ACTIVE
  note "limite del passthrough PCI: nessuna live migration con GPU assegnata (da riportare nel verbale)"
}

reg GPU-08 L3 dest gpu bm
reg GPU-09 L3 man gpu
t_GPU_09() {
  manual "[DA CONFERMARE] Provare in laboratorio con driver e licenza NVIDIA vGPU: creare VM con un profilo vGPU e controllare 'nvidia-smi vgpu' sull'host.
Il supporto di Nova per la vGPU/MIG sul modello di GPU in uso non e' confermato."
}

reg GPU-10 L3 mut gpu heavy bm
t_GPU_10() {
  gpu_ready || return
  [[ -n $GPU_IMAGE ]] || { manual "Eseguire un carico CUDA su entrambe le GPU per almeno un'ora ($GPU_STRESS_CMD), controllando 'nvidia-smi -q -d PERFORMANCE' e le temperature da BMC."; return; }
  local i thr
  vm_ensure gpu1 --flavor "$GPU_FLAVOR" --image "$GPU_IMAGE" --user "$GPU_IMAGE_USER" || { chk "VM GPU" false; return; }
  vm_wait_ssh gpu1 300
  vm_exec gpu1 "nohup sh -c '$GPU_STRESS_CMD' >/tmp/stress.log 2>&1 &"
  for i in $(seq 1 $(( GPU_STRESS_SECS / 60 ))); do
    sleep 60
    ev_run "perf_$i" "nvidia-smi -q -d PERFORMANCE" vm_exec gpu1 'nvidia-smi -q -d PERFORMANCE'
    if last_has 'SW Power Cap +: Active|HW Slowdown +: Active|HW Thermal Slowdown +: Active|HW Power Brake Slowdown +: Active'; then thr=1; fi
    have_ipmi && ev_run "temp_$i" "sdr temperature" ipmitool -I lanplus -H "${BMC_HOSTS[0]}" -U "$IPMI_USER" -E sdr type Temperature
  done
  chk "nessun throttling per potenza o temperatura" test "${thr:-0}" -eq 0
}

reg GPU-11 L3 mut gpu
t_GPU_11() {
  gpu_ready || return
  fx_all || { set_status ERROR "fixture non disponibili"; return; }
  vm_ensure gr1 --flavor "$GPU_FLAVOR" --host "$GPU_NODE" --image "$FX_IMG" || { chk "creazione VM GPU" false; return; }
  vm_wait_ssh gr1 240
  ev_run gpu_in_vm "dispositivi PCI NVIDIA nella VM" vm_exec gr1 'grep -l 0x10de /sys/bus/pci/devices/*/vendor'
  chk "la GPU e' vista dalla VM" last_has '/sys/bus/pci'
  vm_down gr1
  vm_up gr2 --flavor "$GPU_FLAVOR" --host "$GPU_NODE" --image "$FX_IMG"
  chk "GPU riassegnata a una nuova VM senza riavviare l'host" last_rc0
  vm_wait_ssh gr2 240
  ev_run gpu_in_vm2 "dispositivi PCI NVIDIA nella nuova VM" vm_exec gr2 'grep -l 0x10de /sys/bus/pci/devices/*/vendor'
  chk "la nuova VM vede la GPU" last_has '/sys/bus/pci'
}
