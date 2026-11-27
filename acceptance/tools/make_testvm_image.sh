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
# make_testvm_image.sh - prepara l'immagine "os-testvm" (Ubuntu cloud + fio, iperf3, iputils-ping, netcat)
# usata dai test OVN-07, PRF-03..06, PRF-09 e RES-01 (cirros/BusyBox non ha questi strumenti).
#
# Va eseguito su una macchina CON accesso a Internet e con libguestfs-tools (virt-customize):
#   apt install libguestfs-tools qemu-utils
#   ./make_testvm_image.sh [--upload]        # --upload: carica anche in Glance (serve l'openrc)
# In alternativa copiare os-testvm.qcow2 su un nodo e caricarlo a mano:
#   openstack image create --disk-format qcow2 --container-format bare --public --file os-testvm.qcow2 os-testvm
set -euo pipefail
URL=${UBUNTU_URL:-https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img}
OUT=${OUT:-os-testvm.qcow2}
command -v virt-customize >/dev/null || { echo "virt-customize non trovato (apt install libguestfs-tools)" >&2; exit 2; }
[[ -s base.img ]] || curl -fL -o base.img "$URL"
cp base.img "$OUT"
qemu-img resize "$OUT" 4G >/dev/null
virt-customize -a "$OUT" --network \
  --install fio,iperf3,iputils-ping,netcat-openbsd,sysstat,curl \
  --run-command 'systemctl disable iperf3 2>/dev/null || true' \
  --truncate /etc/machine-id
echo "immagine pronta: $OUT (utente predefinito: ubuntu, accesso con la chiave iniettata da cloud-init)"
if [[ ${1:-} == --upload ]]; then
  openstack image create --disk-format qcow2 --container-format bare --public --file "$OUT" os-testvm
  echo "caricata in Glance come os-testvm: impostare TESTVM_IMAGE=os-testvm e TESTVM_USER=ubuntu in acceptance.conf"
fi
