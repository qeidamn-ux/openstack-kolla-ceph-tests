# acceptance — collaudo automatico OpenStack (v1.7)

Esegue i **178 test** del piano di test accettato,
registra per ciascuno **esito, controlli, comandi eseguiti e output (evidenze)** e produce il **verbale**
con la valutazione dei criteri di accettazione e lo spazio per le firme.

Fa parte del **pacchetto TEST FUNZIONALI** e collauda il **pacchetto DEPLOY** della stessa release:
nodi, reti, VLAN e VIP vengono letti dalla `lib_topology.sh` del deploy (cartella sorella
`../../OPENSTACK_deploy_*`, oppure `DEPLOY_DIR`). Se il deploy non si trova valgono i valori di
`acceptance.conf`.

Si lancia da **node01** (host di deploy) oppure da un **bastion** (qualsiasi host Linux con `ssh` come root
verso i nodi, il client `openstack` e le credenziali admin). Dal bastion sono eseguibili anche gli scenari
che spengono tutti i nodi; da node01 no (il collaudo si spegnerebbe insieme al nodo).

## Contenuto

| Percorso | Funzione |
|---|---|
| `acceptance_test.sh` | runner (CLI, selezione, conferme, esecuzione, pulizia, verbale) |
| `acceptance.conf.example` | tutti i parametri, con i valori del progetto; copiare in `acceptance.conf` |
| `lib/framework.sh` | registro dei test, evidenze, controlli, fixture (rete, immagine, VM), accesso ai nodi |
| `tests/*.sh` | i test, per area (infrastruttura, piattaforma, identità/calcolo, rete/storage, Masakari, E2E, resilienza, prestazioni/sicurezza/operatività) |
| `share/catalog.tsv` | titolo, comando e risultato atteso di ogni test |
| `report.py` | genera `report.html`, `report.md`, `results.csv`, `results.json`, `manifest.sha256`, `.tar.gz` |
| `tools/make_testvm_image.sh` | prepara l'immagine `os-testvm` (fio, iperf3, ping completo) |
| `selfcheck.sh` | controllo offline del pacchetto (sintassi, catalogo, conteggio, termini vietati) |

## Uso rapido

```bash
cd OPENSTACK_tests_v1.7_20261015/acceptance
bash selfcheck.sh                           # offline: deve dare FAIL=0
cp acceptance.conf.example acceptance.conf  # adattare almeno OPENRC, BMC_HOSTS, EXT_*, TESTVM_IMAGE
source /opt/kolla-venv/bin/activate        # client 'openstack' (il runner lo attiva da solo se manca, ma conviene farlo)
source /root/admin-openrc.sh                # credenziali; oppure impostare OPENRC nel file di configurazione
export ACC_IPMI_PASS='...'                  # password del BMC (non scriverla nel file)

./acceptance_test.sh --list                        # elenco dei test
./acceptance_test.sh --run L1,L2 --level 2         # sola lettura: nessun rischio, ottimo primo passo
./acceptance_test.sh --run CEPH,HA,OVN,BLK         # intere categorie
./acceptance_test.sh --run CEPH-03..CEPH-06        # intervallo
./acceptance_test.sh --all --yes --out /var/tmp/collaudo   # tutto, in finestra di collaudo
```

Su un lab creato con `lab_create_vms.sh` esporta `LAB_MODE=1`: l'ambiente passa a `lab` da solo.
I risultati sono in `<out>/<run-id>/`: `report.html` (da aprire/stampare), `results.csv`, la cartella
`evidence/<ID>/` con un file per comando eseguito (data, host, comando, output, codice di uscita, durata) e il
file `checks` con i controlli superati/non superati. A fine esecuzione viene creato
`acceptance_collaudo_<run-id>.tar.gz` da consegnare con il verbale.

## Classi di test e protezioni

| Classe | Cosa fa | Come si abilita |
|---|---|---|
| `safe` | sola lettura | sempre |
| `mut` | crea e poi elimina risorse con prefisso `os-acc-<run>` (rete, VM, volumi, ...) | sempre |
| `intr` | interrompe per pochi secondi un servizio (keepalived, nova-compute, link di rete, `reconfigure`) | `--intrusive` |
| `dest` | spegne nodi dal BMC o li riavvia (scenari: nodo, VIP, due nodi, spegnimento totale, rotazione) | `--destructive` (+ conferma `SI`, o `--yes`) |
| `man` | azione manuale: il test registra istruzioni e stato **MANUALE** | `--interactive` per rispondere in linea, oppure `--record` |
| tag `heavy` | molte VM o carichi lunghi (E2E-04/05, PRF-08/09, OPS-01, RES-01) | `--heavy` |
| tag `bm` | richiede l'hardware reale: in `ENV_TYPE=lab` risulta SKIP | `--env baremetal` |

In ambiente `lab` i confronti con le dimensioni dell'hardware reale (CPU, RAM, dischi, capacità, banda, volumi
dedicati) non sono controlli ma annotazioni: il test risulta SKIP se contiene solo quelli.

All'avvio il runner controlla i servizi (Nova, agenti Neutron, Cinder, Galera, RabbitMQ con le copie delle code stream su ogni nodo, Ceph, container unhealthy o fermi) e scrive `preflight.txt`: con un problema si ferma, salvo `--skip-preflight`. Gli elenchi dei servizi Nova, Neutron e Cinder vengono richiesti fino a `HC_RETRY` volte, a `HC_RETRY_WAIT` secondi di distanza, cosi' un errore momentaneo dell'API non ferma il collaudo; l'errore di ogni tentativo fallito resta in `preflight.txt` come riga `INFO|`. Prima di ogni test intrusivo e di ogni scenario distruttivo verifica servizi OpenStack up e Ceph in `HEALTH_OK`, attendendo fino a `GATE_WAIT` secondi; se l'ambiente non torna pronto quei test risultano ERROR (salvo `--no-gate`). Ogni comando `openstack ... --wait` ha un limite di `OS_WAIT_TIMEOUT` secondi e ogni comando Ceph di `CEPH_CMD_TIMEOUT` secondi, cosi' una risorsa bloccata non ferma il collaudo. Una VM di prova vincolata a un host con nova-compute giù non viene creata (test ERROR), e una VM che non diventa ACTIVE entro `VM_BUILD_TIMEOUT` secondi fa fallire il passo invece di bloccare il collaudo. In ambiente lab E2E-05 crea al massimo `E2E5_MAX_VMS_LAB` VM per flavor e si ferma se un compute scende sotto `E2E5_MIN_FREE_MB` MB di memoria disponibile. NET-01 controlla che ogni slave dei bond stia nell'aggregatore LACP attivo e sullo stesso port-channel dello switch; NET-07 non abbatte un link se il bond e' gia' degradato (ERROR) e dopo il ripristino attende fino a `NET07_RIENTRO` secondi che lo slave rientri nell'aggregatore. Se il client `openstack` non ha il plugin Heat, il runner lo segnala all'avvio e ORC-02..04 ed E2E-03 risultano ERROR invece di FAIL. Se l'esecuzione
viene interrotta (Ctrl-C) le risorse di prova vengono eliminate; se il processo è stato ucciso:
`./acceptance_test.sh --cleanup <run-id>` (anche su un run gia' chiuso; esito in `pulizia.txt`) oppure `--sweep` (elimina tutto ciò che inizia per `os-acc-`).
I nodi spenti da un test vengono riaccesi dallo stesso test; se il collaudo viene interrotto in mezzo a uno
scenario controllare lo stato dei nodi dal BMC.

## Esiti

`PASS` e `FAIL` derivano dai controlli del test. `LIMITE` è un limite noto documentato (TLS assente, cifratura
a riposo non attiva, nessun secondo host GPU, Masakari senza quorum): va nel verbale come limite, non come FAIL.
`REGISTRATO` è una baseline di prestazioni (nessuna soglia). `MANUALE` attende un'azione dell'operatore; si chiude con
`./acceptance_test.sh --run-id <id> --out <dir> --record MSK-09=PASS:"nota"` (il verbale viene rigenerato).
`SKIP` = non applicabile (lab, nessuna GPU, Octavia assente, parametro non configurato). `NOTRUN` = non selezionato
o non abilitato dai flag. `ERROR` = il collaudo non ha potuto valutare (fixture, comando mancante): non è un esito
del sistema.

Il verbale valuta tre criteri: **C1** test L1-L3 tutti PASS (esclusi SCR-02, SCR-07 e Octavia se non portato);
**C2** E2E-01 ed E2E-02 PASS; **C3** HA-08, CEPH-11, RES-02, RES-04 PASS. L'esito è *INCOMPLETO* finché qualcuno di
questi test non è stato eseguito.

## Prerequisiti e dati da fornire

* `ssh` senza password come root dal punto di lancio verso i nodi; `openstack`, `python3`, `curl`; `ipmitool` per gli scenari distruttivi.
* Credenziali admin OpenStack (`OPENRC`). Client Ceph locale oppure `cephadm shell` su `CEPH_HOST` (rilevato automaticamente).
* `LB_PROVIDER` (`ovn`, default, o `amphora`), `LB_FIP` e `MASAKARI_NO_FENCING` in `acceptance.conf`:
  con OVN i test LBA usano TCP/`SOURCE_IP_PORT`; con Masakari in Fase A lo stato senza fencing diventa `LIMITE`.
* **Immagine `os-testvm`** (fio, iperf3, ping completo) per OVN-07, PRF-03..06, PRF-09, RES-01: `tools/make_testvm_image.sh --upload`. Senza di essa quei test risultano SKIP.
* **BMC**: `BMC_HOSTS=(ip1 ip2 ip3)`, `IPMI_USER`, `ACC_IPMI_PASS` per HA-07..10, CEPH-11, MSK-07..13, RES-02/09/10.
* **Rete tenant/provider** (`EXT_CIDR`, gateway, pool, `EXT_CLIENT_HOST`) per OVN-10/11, NET-12, SCR-01: `EXT_CIDR` e' solo un override; OVN-10 rileva la rete esterna reale e non crea reti/VM sulla provider. `EXT_CLIENT_HOST` resta **[DA CONFERMARE]**.
* GPU (`GPU_NODE`, ...) e `BACKUP_DEST` solo se pertinenti.
* **E2E-01** esegue `../03b_functional_tests_3NODE.sh`: va lanciato come root dall'host di deploy (usa la chiave SSH di deploy) e lascia/rimuove le sue risorse `os-target`, `os-probe`, `os-vol`.

## Cosa resta manuale

NET-08 (spegnimento di uno switch), MSK-09 (fencing con bond scollegato, solo in Fase B; in Fase A diventa LIMITE tramite MSK-14), RES-05..08 e RES-11, UI-02, GPU-09, OPS-03, OPS-07..09
e le parti che richiedono interventi fisici o una custodia approvata (OPS-04 senza `BACKUP_DEST`, SCR-08 confronto con la baseline concordata).
Il runner ne stampa le istruzioni nel file `<ID>_istruzioni.txt` e le include nel verbale.

## Adattamenti alla v1.7 rispetto al piano originale

| Test | Cosa è cambiato | Perché |
|---|---|---|
| tutti | nodi, reti, VLAN, VIP letti da `lib_topology.sh` del deploy; ENV `lab` con `LAB_MODE=1` | una sola sorgente della topologia |
| CEPH-01/02 | OSD totali ≥ nodi, tutti up/in, stesso numero per host (`EXP_OSDS_PER_NODE`) | il deploy sceglie 1..N dischi per nodo |
| CEPH-04/06 | pool `backups` e utente `client.cinder-backup` controllati | `enable_cinder_backup: yes` |
| **CEPH-13** (nuovo) | spec `encrypted: true`, un mapping `crypt` per OSD, chiavi LUKS nel config-key store | OSD cifrati dal `01b` |
| SCR-07 | PASS se la spec è cifrata, `LIMITE` solo con `OSD_ENCRYPT=no` | prima la cifratura non c'era |
| MSK-01 | controlla `hacluster_*`, `masakari_hostmonitor`, `masakari_instancemonitor` | container reali del `04` |
| MSK-06 | `docker kill nova_compute` e verifica del riavvio da parte di Docker | il `04` non installa il processmonitor |
| MSK-05 | crash simulato con `kill -9` del processo qemu dell'istanza (evento `LIFECYCLE/STOPPED_FAILED`); distingue "notifica ignorata da Masakari" da "VM non ripartita" | `virsh destroy` genera `STOPPED_DESTROYED`, che masakari-engine ignora per costruzione |
| MSK-02, MSK-05, MSK-07..13 | controllano che nessun host del segmento sia `on_maintenance=True`; in MSK-05 e nello scenario del guasto di un nodo e' ERROR "ambiente non pronto" con il comando di ripristino | Masakari non protegge un host rimasto in manutenzione dopo una notifica precedente |
| MSK-04 | conta solo le VM finite in ERROR durante lo svuotamento e salva il motivo di ogni migrazione rifiutata; CMP-11 cancella le sue VM anti-affinity a fine test | in lab aa1 (anti-affinity) non poteva lasciare node01 e aa4 era in ERROR per scelta di CMP-11 |
| MSK-06 | accetta il riavvio del container da Docker o da systemd (`kolla-nova_compute-container.service`): conta il nuovo avvio, non `RestartCount` | con i container gestiti da systemd `RestartCount` non cambia |
| LBA-03 | se il VIP non risponde, il client interroga direttamente i membri e salva `lb-list` e `service_monitor` di OVN: la nota distingue "LB che non inoltra" da "backend che non rispondono" | diagnosi del data-plane |
| LBA-03 (VM) | w1, w2 e il client lbc usano un host preferito (`vm_up --host-preferito`): se la VM va in ERROR su quell'host la si ricrea dove sceglie lo scheduler. Per ogni VM in ERROR si salvano fault ed eventi con il traceback (`vm_<nome>_motivo`) e il motivo compare nel controllo | in lab il 4/12 w1 su node01 e' andata in ERROR senza fault visibile e LBA-03 non e' arrivato a provare il VIP |
| Pulizia (`cleanup_run`) | il registro si legge senza che i comandi ssh possano consumarlo; l'esito di ogni cancellazione (OK, GIA' ASSENTE, KO con l'errore) va in `pulizia.txt`, che elenca anche le risorse col prefisso del run ancora presenti; `--cleanup <run-id>` funziona anche su un run gia' chiuso | in lab il 4/12 (run 0955) la prima voce `nodefile` ha fatto saltare 19 voci: rimaste 5 VM, reti, immagini e il progetto member, senza nessun avviso |
| LBA-03 (diagnosi VIP) | se i membri rispondono direttamente ma non tramite il VIP si salvano: porta del VIP (stato, binding, MAC), `lsp-get-up`/indirizzi in NB, opzioni di NB_Global, chassis, tabella ARP di lbc dopo una richiesta al VIP e due `ovn-trace` (ARP e TCP) da lbc al VIP, letti dal DB sud vero (`OVN_SB_PORT`, default 6642) anche quando ovn-controller usa i relay (16641); la nota dice se il client non risolve il MAC del VIP (ARP) o se lo risolve ma le connessioni si perdono (NAT/conntrack) | in lab il 4/12 (run 1228) VIP in timeout con membri raggiungibili e service_monitor online; in produzione il 2/12 lo stesso scenario passava |
| LBA-03 (client su altra subnet) | oltre a lbc nella subnet del VIP, un secondo client (lbr) su una rete nuova (`LB_CIDR2`, default 10.81.0.0/24) collegata allo stesso router interroga il VIP: e' il percorso della demo (FIP -> router -> LB); `LBA_ROUTED=no` lo esclude. Rete, subnet e interfaccia del router (`routersub`) vengono rimosse dalla pulizia | in lab il 4/12 la prova a mano senza router non rispondeva; il test provava solo il client nella stessa subnet |
| CEPH-12 | prova la procedura sicura `/usr/local/sbin/riavvia-docker-ceph` installata dal `01b` (blocco 22) invece di `systemctl restart docker`: ferma `ceph-<fsid>.target` con Docker acceso, riavvia Docker e riavvia Ceph; timeout esterno `CEPH12_RESTART_TIMEOUT` (default 1500 s). Prima servono tutti i mon nel quorum, nessun processo Ceph orfano e la procedura presente sul nodo (altrimenti ERROR senza toccare nulla); controlla anche che il drop-in `10-docker.conf` non ci sia piu'. Dopo: rc=0, demoni riavviati, nessun orfano, quorum completo, HEALTH_OK. In produzione (`ENV_TYPE=baremetal`) nessun intervento automatico se i demoni non ripartono (`CEPH12_RIPRISTINO=yes` per consentirlo) | il 7/12 in lab `systemctl restart docker` ha lasciato processi Ceph orfani con e senza drop-in: un ceph-mon orfano teneva il lock del database e il quorum e' stato perso |
| NET-11 | oltre a `default via` e al ping del gateway controlla l'uscita reale verso internet con `ip route get` (verso `NET11_DEST`, default 1.1.1.1, verso quay.io e verso l'host del proxy letto da `/etc/environment`): deve uscire da `IFN_MGMT` con l'IP di management del nodo come sorgente; ogni default route deve passare dal gateway di management | richiesta di verificare che i nodi raggiungano internet dalla rete di management (produzione, 9/12) |
| OVN-09 | l'IP sorgente falsificato non e' piu' fisso (10.77.0.222): e' il piu' alto libero della subnet di prova, diverso dagli IP delle due VM | in produzione il 9/12 la DHCP aveva assegnato 10.77.0.222 alla VM eb: la VM pingava se stessa (falso FAIL) |
| SCR-01 | le porte 35672-35682 (strumenti CLI di RabbitMQ, aperte per pochi secondi dall'healthcheck) non sono contate come porte non previste; resta una riga INFO | falso FAIL in produzione il 9/12 (node02:35672) |
| MSK-14, OPS-05 | `SUITE_DIR` vuoto = cartella del pacchetto DEPLOY in cui e' stato trovato `lib_topology.sh`; MSK-14 controlla che `04_masakari.sh` esista sul nodo di deploy; `LAB_MODE` passato agli script del deploy secondo `ENV_TYPE`; OPS-05 con `pipefail` (prima il codice di uscita era quello di `tail`) | in produzione il 9/12 MSK-14 era SKIP per `SUITE_DIR` vuoto |
| OPS-05 | l'evidenza del `00 --verify-only` riporta prima tutte le righe `[FAIL]`/`[ERROR]`/`[WARN]` dell'uscita completa, poi le ultime 40 righe; l'uscita completa resta in `/var/tmp/acc_ops05_00_verify.log` sul nodo di deploy | in produzione il 9/12 il 00 segnalava "1 problema" ma la riga del FAIL era fuori dalle ultime 40 righe |
| CEPH-03 | lo stato dei demoni si legge da `ceph orch ps -f json` (`status_desc`), non cercando "unknown" in tutta la tabella | in lab il 7/12 KO con tutti i demoni running: la colonna VERSION valeva `<unknown>` per mon.node01 e crash.node03 |
| LBA-03 (router e ovn-trace) | il router della subnet del VIP si trova dalla porta del gateway (`port show -c device_id`); `ovn-trace` TCP con `--lb-dst` sul primo membro, cosi' segue il pacchetto dopo il DNAT | in lab il 7/12 il client su altra subnet risultava "nessun router" con il router presente, e il trace si fermava a `ct_lb_mark` |
| VM in ERROR (`vm_motivo`) | se il fault e' vuoto si cerca l'eccezione nei `nova-compute.log` dei compute (`NOVA_LOG_DIR`, default `/var/log/kolla/nova`) per l'UUID della VM, e finisce nel motivo del controllo | in lab il 4/12 (run 1203) w1 in ERROR con fault assente ed eventi "Success", mentre nova-compute aveva PortBindingFailed |
| SCR-01 | con Octavia nel catalogo la porta 9876 (API load-balancer) e' prevista | porta nuova da quando c'e' Octavia |
| OPS-02 | il file di backup deve essere scritto da questo backup (piu' recente dell'inizio del test) | un backup vecchio rendeva OK il controllo anche con il playbook tutto skipped |
| **LBA-01..05** | provider configurabile (`LB_PROVIDER=ovn`, default); con OVN: TCP + `SOURCE_IP_PORT` + health TCP, rotta al VIP via gateway e FIP sulla porta VIP; `LBA-04` diventa SKIP | il cloud usa Octavia con provider OVN, senza amphora e senza `ROUND_ROBIN` |
| **MSK-14** (nuovo) | esegue `04_masakari.sh --verify [--accept-no-fencing]` e controlla lo stato del fencing | la Fase A senza fencing va registrata, non trasformata in FAIL |
| MSK-09 | se il fencing non e' attivo registra `LIMITE` invece di rimanere MANUALE | in Fase A il test fisico di fencing non e' eseguibile |
| E2E-01 | esegue il `03b` del pacchetto TEST e cerca "Ping VM->VM riuscito" | lo smoke test non è più nel `03` |
| **UI-03** (nuovo) | console Skyline su `VIP:9999` e login via API | Skyline nel deploy |
| SEC-05 | cifratura dei volumi (LUKS via Barbican): `LIMITE` solo se non disponibile | Barbican attivo |
| GPU-* | modello, memoria e potenza in `GPU_MODEL_REGEX`, `GPU_MEM_REGEX`, `GPU_POWER_REGEX` | niente valori fissi di un modello |
| HA-01/02/05, MSK, CMP | contano i nodi di controllo / compute della topologia | pronto per 6 e 9 nodi |

I blocchi dei test aggiunti o modificati per Masakari, Skyline e cifratura sono racchiusi tra due righe `## DAVE`.

## Stato di validazione

Verificato **solo offline**: sintassi di tutti gli script (`selfcheck.sh`), elenco dei 178 test, coerenza
catalogo/registro, e una serie di test eseguiti con `ssh`, `openstack`, `ceph` e `curl` simulati (esiti PASS con dati
corretti, FAIL con dati sbagliati; ambiente baremetal e lab). **Non è stato provato su un cluster reale.**
Prima di usarlo per il collaudo: eseguirlo sul laboratorio KVM (`LAB_MODE=1`), correggere gli adattamenti locali e solo
poi ripeterlo sull'hardware. Punti da verificare nel primo giro:

* nomi dei container Kolla (`mariadb`, `rabbitmq`, `keepalived`, `ovn_sb_db`, `nova_libvirt`, `masakari_*`, `hacluster_*`) e percorso dei log (`kolla_logs`);
* accesso alle VM tramite il namespace `ovnmeta-<rete>` sull'hypervisor (presuppone il metadata agent OVN attivo sul nodo che ospita la VM);
* formato dell'output di `ceph -s`, `ceph pg stat`, `rbd bench` e `fio` nelle espressioni regolari dei controlli;
* UI-03: percorso dell'API di login di Skyline; CEPH-13: formato di `ceph osd ls-tree` e delle chiavi `dm-crypt` del config-key store;
* SCR-01: elenco delle porte ammesse (`ALLOWED_PORTS`), aggiornato con Skyline, Masakari e pacemaker ma da confermare;
* comportamento di Masakari (evacuate automatico, tempi) negli scenari MSK-07..12 e CMP-13;
* i test che dipendono dalla velocità dei link, dagli SSD e dalle soglie dichiarate in `EXP_*`.

Gli scenari distruttivi (`dest`) vanno provati in laboratorio prima del collaudo reale.
