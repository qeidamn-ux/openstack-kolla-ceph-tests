<!-- SPDX-License-Identifier: GPL-3.0-or-later -->

# OpenStack — suite TEST FUNZIONALI (v1.7)

Pacchetto di test per il deploy OpenStack Kolla-Ansible 2025.1 su 3 nodi
iperconvergenti (Ceph, OVN, Barbican, Skyline, Masakari). Non installa nulla
da solo: si affianca al pacchetto `OPENSTACK_deploy_v1.7_*`.

## Documentazione completa

La guida operativa è [README_TESTS.md](README_TESTS.md): gate offline,
laboratorio KVM, test funzionali `03b` e collaudo di accettazione.

## Avvio rapido

    bash test_render.sh </dev/null 2>/dev/null | tail -3      # PASS=189 FAIL=0
    bash acceptance/selfcheck.sh                              # PASS=10 FAIL=0

Per il deploy sui nodi reali segui `PROCEDURA_INSTALLAZIONE_BAREMETAL.md`
del pacchetto deploy.

## Licenza

GPL-3.0-or-later. Testo integrale in [LICENSE](LICENSE).
