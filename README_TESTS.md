# OpenStack — pacchetto TEST FUNZIONALI (v1.7)

Data pacchetto: 2026-10-15. Collauda il pacchetto **DEPLOY** della stessa release: non
installa nulla da solo e non contiene `lib_topology.sh`, che resta unica nel deploy.

    test_render.sh                 gate OFFLINE: rende inventory/netplan/globals/spec OSD per fasi 3/6/9
    lab_create_vms.sh              crea (--destroy rimuove, --scenario-reale: nodi con la sola management) le 3 VM nested su un host KVM
    03b_functional_tests_3NODE.sh  verifiche sul cloud deployato: HA, servizi, OVN, Ceph, Barbican,
                                   Skyline, smoke test East-West, volume Ceph
    acceptance/                    collaudo di accettazione: 178 test con evidenze e verbale (vedi sezione 4)

## Come i due pacchetti si trovano

Mettili in cartelle sorelle:

    cartella/
      OPENSTACK_deploy_v1.7_20261015/
      OPENSTACK_tests_v1.7_20261015/

Gli script di questo pacchetto cercano il deploy in `$DEPLOY_DIR`, poi nella propria cartella,
poi in `../OPENSTACK_deploy_*`. Il deploy cerca questo pacchetto in `$TESTS_DIR`, nella propria
cartella, poi in `../OPENSTACK_tests_*`. Se la posizione è diversa, esporta la variabile.

## 1. Gate offline (`test_render.sh`)

Non serve né ferro né VM: genera le configurazioni e ne controlla gli invarianti (189 controlli).
Rilancialo ogni volta che tocchi `lib_topology.sh` del deploy.

    bash test_render.sh </dev/null 2>/dev/null | tail -3      # deve dare PASS=189 FAIL=0

- Dura 1-2 minuti e `tail` stampa solo alla fine: per vederlo scorrere togli il pipe.
- Usa sempre `</dev/null`: con lo stdin aperto un test fa `cat` e può sembrare bloccato.
- Con `2>/dev/null` non vedi tre `JSONDecodeError` in `inv_patch.py`: il test concatena tutti i
  blocchi Python del `04` e il secondo legge JSON che nel test non esiste. L'esito resta PASS.

## 2. Lab su KVM (`lab_create_vms.sh`)

Crea 3 VM Ubuntu 24.04 (`node01-03`, 16 GB RAM e 8 vCPU ciascuna), la rete `os-prov`
(`192.168.99.0/24`), i bridge `osbr0`/`osbr1` e la VLAN 10 sull'host (`osbr0.10`, gateway
`10.0.10.1`). Servono circa 48 GB di RAM liberi e almeno 100 GB di disco reale.

    export LAB_MODE=1
    sudo bash lab_create_vms.sh --destroy      # pulizia: solo node01-03, os-prov, osbr0/1, cartella os-lab
    cd ../OPENSTACK_deploy_v1.7_20261015
    tmux new -s os                              # il deploy dura 2-3 ore
    ./install.sh                                # VM + 00..03 + test funzionali, col banner

### Variante "scenario reale" (`--scenario-reale`)

Per provare il percorso che si fa sul campo, con i nodi consegnati con la sola management:

    sudo bash lab_create_vms.sh --scenario-reale
    # facoltativo: DATA_DISKS=<n> (default 1)  DATA_DISK_SIZE=<es. 500G> (default 1920G)

Le 3 VM nascono con 4 NIC (nessuna `prov`), solo `bond0` (`e0a`+`e0b`, active-backup) con la
VLAN di management chiamata `bond0.10` (10.0.10.11-13), `e1a`/`e1b` libere, `vda` + un disco dati
(`vdb`), hostname `nodo01-03`, utente `ubuntu` / `ChangeMe!` con sudo CON password e nessuna chiave
root. Poi si segue la procedura sul campo da console (`virsh console node01`): `export LAB_MODE=1
LAB_KVM=0`, `ip link del bond0.10`, `configura_rete_locale.sh`, chiavi root a mano,
`configura_topologia.sh`, `install.sh --from-node`. Il comando stampa a fine creazione i valori
da digitare (VLAN 10/20/30/40/50, subnet 10.0.x.0/24, VIP 10.0.10.100). Con `LAB_MODE=0` il 00
segnerebbe `[FAIL] LACP NON formato`, perché i bridge Linux non negoziano LACP: in lab usa `LAB_MODE=1`.
Senza la NIC `prov`, se si perde la rete si rientra solo dalla console.

Se `10.0.10.0/24` è già usata sull'host da un altro lab (lo script lo rileva e si ferma), si può
scegliere un'altra subnet di management, solo con `--scenario-reale`:

    sudo MGMT_NET=10.0.110 bash lab_create_vms.sh --scenario-reale

(`MGMT_NET` = primi 3 ottetti; le VM, il gateway sull'host e il NAT la usano, e il comando finale
stampa i valori da digitare nel wizard). Con `--scenario-reale` non viene creata la rete `os-prov`.
Attenzione: due lab insieme sommano la RAM (le VM del test ne usano 16 GB ciascuna).

`install.sh` e `run_all.sh` (nel deploy) trovano da soli questo pacchetto. `RUN_FUNCTIONAL=0`
salta il `03b`. Senza questo pacchetto, con `LAB_KVM=1` si fermano subito (le VM le crea
`lab_create_vms.sh`: usa `--no-vms` se esistono già); con `LAB_MODE=0` o `LAB_KVM=0` la catena
parte e salta i test.

**Prima di partire, controlla l'host:**

    virsh net-list --all                        # non devono esserci reti con 192.168.99.x o 10.0.x.x
    ip -br addr | grep -E '192\.168\.99\.|10\.0\.10\.|10\.0\.40\.|10\.0\.50\.'     # deve restare vuoto

Altre VM e altre reti libvirt dell'host non vengono toccate dal `--destroy`.

## 3. Test funzionali (`03b_functional_tests_3NODE.sh`)

Si lancia **dopo il 03** (che crea openrc, flavor `m1.tiny` e keypair `os-key`); il precheck lo verifica.

    sudo LAB_MODE=1 bash 03b_functional_tests_3NODE.sh
    sudo LAB_MODE=1 bash 03b_functional_tests_3NODE.sh --no-smoke    # solo verifiche, niente VM di prova

Esce con 0 se tutto è a posto e con 1 se una verifica fallisce. Lo smoke test crea risorse
di prova `os-*` (rete `os-test-net`, VM `os-target`/`os-probe`, volume `os-vol`, immagine `cirros`).
Serve uscita verso `download.cirros-cloud.net` per l'immagine; se manca, lo smoke test si salta.

**Controlli sulla cifratura degli OSD (fase `01b` del deploy):**

    lsblk -o NAME,TYPE /dev/<disco-dati>        # sotto il volume ceph--... deve esserci una riga "crypt"

## 4. Collaudo di accettazione (`acceptance/`)

178 test del piano di collaudo accettato, ciascuno con esito, controlli, comandi eseguiti e output come
evidenza; a fine esecuzione produce il verbale (HTML, Markdown, CSV, JSON) con i criteri di accettazione e lo
spazio per le firme. Legge nodi, reti e VLAN dalla `lib_topology.sh` del pacchetto DEPLOY (cartella sorella).
Il provider Octavia e' configurabile (`LB_PROVIDER=ovn`, default, oppure `amphora`); lo stato del fencing
Masakari e' rilevato da `MSK-14` e registrato come `LIMITE` nella Fase A senza `fence_ipmilan`.

    source /opt/kolla-venv/bin/activate; source /root/admin-openrc.sh   # client openstack + credenziali (su node01)
    cd acceptance
    bash selfcheck.sh                                  # offline, 10 controlli: deve dare FAIL=0
    cp acceptance.conf.example acceptance.conf         # adattare OPENRC, BMC_HOSTS, EXT_*, TESTVM_IMAGE
    export LAB_MODE=1                                  # solo in lab
    ./acceptance_test.sh --run L1,L2 --level 2         # sola lettura: primo passo
    ./acceptance_test.sh --all --yes --out /var/tmp/collaudo    # tutto, in finestra di collaudo

Aggiunti rispetto al piano originale: **CEPH-13** (OSD cifrati) e **UI-03** (console Skyline); adattati a questa
release SCR-07, MSK-01, MSK-06, E2E-01 e i conteggi degli OSD (elenco completo in `acceptance/README.md`).
In `LAB_MODE=1` i confronti con l'hardware reale sono solo annotazioni. E2E-01 lancia il `03b`: va eseguito
come root dall'host di deploy.

### Uscita internet solo da proxy

- Il `03b` e il collaudo non configurano il proxy: usano quello dell'ambiente (`/etc/environment` scritto da `configura_proxy.sh`; dopo averlo lanciato rientrare dal login). Con un proxy presente impostano `NO_PROXY` dalla topologia (VIP, nodi, BMC, subnet), cosi' le chiamate al cluster non passano dal proxy.
- L'unico download dei test e' l'immagine CirrOS (`download.cirros-cloud.net`). Se il proxy non lo consente: copiare il file `cirros-<versione>-x86_64-disk.img` sul nodo di deploy come `/tmp/cirros-<versione>.img` (il `03b` lo usa senza scaricare) oppure impostare `CIRROS_IMG` nel collaudo.
- Eseguendo il collaudo da un host fuori dai nodi con un proxy impostato, il proxy e' ignorato per VIP e BMC grazie a `NO_PROXY`; se la topologia non e' disponibile, `NO_PROXY_EXTRA` aggiunge voci.

## 5. Intoppi già incontrati

| Sintomo | Causa | Soluzione |
| --- | --- | --- |
| `Failed to start network os-prov` / `already in use by interface ...` | Bridge o rete di un lab precedente sulla stessa subnet `192.168.99.0/24` | Rimuovi rete e bridge residui (`virsh net-undefine`, `ip link del`), poi `--destroy` e rilancia |
| Il gate si ferma dopo `i cicli sui dischi leggono da fd 3` | Un test legge dal terminale | Usa `</dev/null` |
| `... \| tail -3` non stampa nulla | `tail` aspetta la fine del gate (1-2 minuti) | Aspetta, o togli il pipe |
| `lab_create_vms.sh` scrive `rete NAT os-prov` dopo un errore di `virsh` | Lo script non si ferma al primo errore di `virsh` | Controlla `virsh net-list --all`: `os-prov` deve essere `active` |
| `ERRORE: pacchetto deploy non trovato` | Il deploy non è in una cartella sorella | `export DEPLOY_DIR=/percorso/OPENSTACK_deploy_...` |

## Non provato

La separazione in due pacchetti è verificata solo offline (sintassi, coerenza di funzioni e
variabili con lo script originale, rilevamento reciproco delle cartelle, gate 189/189). Il `03b`
e il flusso `install.sh` con entrambi i pacchetti non sono ancora stati eseguiti su un lab vero.

Il collaudo di accettazione è provato solo con `ssh`, `openstack`, `ceph` e `curl` simulati e con
`acceptance/selfcheck.sh`: nessun test è stato eseguito su un cluster. Gli scenari distruttivi
(spegnimento di nodi dal BMC) vanno provati prima in lab.
