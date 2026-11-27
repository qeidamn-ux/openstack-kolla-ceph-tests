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
# selfcheck.sh — controllo OFFLINE del pacchetto acceptance (non serve alcun cluster).
#   bash selfcheck.sh        # exit 0 se tutto e' coerente
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 2
PASS=0; FAIL=0
ok(){ echo -e "  \033[0;32m[PASS]\033[0m $*"; PASS=$((PASS+1)); }
ko(){ echo -e "  \033[0;31m[FAIL]\033[0m $*"; FAIL=$((FAIL+1)); }

echo "=== ACCEPTANCE: controllo offline ==="
# 1. sintassi
bad=""; for f in acceptance_test.sh lib/*.sh tests/*.sh tools/*.sh selfcheck.sh acceptance.conf.example; do bash -n "$f" 2>/dev/null || bad+="$f "; done
[ -z "$bad" ] && ok "sintassi bash di tutti gli script e della configurazione" || ko "errori di sintassi in: $bad"
python3 -I -c 'import ast,sys; ast.parse(open("report.py", encoding="utf-8").read())' 2>/dev/null \
  && ok "report.py: sintassi" || ko "report.py: errore di sintassi"

# 2. registro dei test, funzioni, scenari e catalogo
reg_ids="$(bash -c 'source lib/framework.sh; for f in tests/*.sh; do source "$f"; done; printf "%s\n" "${T_ORDER[@]}"' 2>/dev/null)"
n_reg=$(grep -c . <<<"$reg_ids")
cat_ids="$(awk -F'\t' 'NR>1 && $1!=""{print $1}' share/catalog.tsv)"
n_cat=$(grep -c . <<<"$cat_ids")
[ "$n_reg" -gt 0 ] && [ "$n_reg" = "$n_cat" ] && ok "test registrati = righe del catalogo ($n_reg)" || ko "test registrati $n_reg, righe del catalogo $n_cat"
d1="$(comm -23 <(sort <<<"$reg_ids") <(sort <<<"$cat_ids") | tr '\n' ' ')"; d2="$(comm -13 <(sort <<<"$reg_ids") <(sort <<<"$cat_ids") | tr '\n' ' ')"
[ -z "$d1$d2" ] && ok "ogni test registrato ha la sua riga di catalogo e viceversa" || ko "differenze: solo nel registro [$d1] solo nel catalogo [$d2]"
dup="$(sort <<<"$reg_ids" | uniq -d | tr '\n' ' ')"
[ -z "$dup" ] && ok "nessun ID registrato due volte" || ko "ID duplicati: $dup"
miss="$(bash -c 'source lib/framework.sh; for f in tests/*.sh; do source "$f"; done
  for id in "${T_ORDER[@]}"; do [[ -n ${T_SCEN[$id]:-} ]] || declare -F "t_${id//-/_}" >/dev/null || printf "%s " "$id"; done' 2>/dev/null)"
[ -z "$miss" ] && ok "ogni test ha la sua funzione (o appartiene a uno scenario)" || ko "test senza funzione né scenario: $miss"
cols="$(awk -F'\t' '{print NF}' share/catalog.tsv | sort -u | tr '\n' ' ')"
[ "$cols" = "5 " ] && ok "catalogo: 5 colonne in ogni riga" || ko "catalogo: numero di colonne irregolare ($cols)"

# 3. il runner parte e produce l'elenco senza cluster
n_list=$(bash acceptance_test.sh --list </dev/null 2>/dev/null | grep -cE '^[A-Z0-9]+-[0-9]+ ')
[ "$n_list" = "$n_reg" ] && ok "acceptance_test.sh --list: $n_list test" || ko "acceptance_test.sh --list: $n_list test (attesi $n_reg)"

# 4. blocchi marcati: sempre in coppia
dv=""; for f in tests/*.sh; do
  n=$(grep -c '^## DAVE$' "$f"); [ $((n % 2)) = 0 ] || dv+="$f($n) "
done
[ -z "$dv" ] && ok "marcatori ## DAVE: in coppia in tutti i file" || ko "marcatori ## DAVE in numero dispari: $dv"

# 5. nessun riferimento al progetto o al produttore dell'hardware
pat="p""sn|\\bp""oc\\b|i""drac|rac""adm|(?<![a-z])d""ell(?!['’])\\b|power""edge|\\bp""erc\\b|r66""0|h75""5|polo\\s+strategico|clau""de|anthro""pic|chat""gpt|open""ai"
if grep -rIniP "$pat" . --include=* 2>/dev/null | grep -v '^./selfcheck.sh' | grep -q .; then
  ko "riferimenti vietati trovati:"; grep -rIniP "$pat" . 2>/dev/null | grep -v '^./selfcheck.sh' | head -5
else ok "nessun riferimento al progetto o al produttore dell'hardware"; fi

echo; echo "  PASS=$PASS  FAIL=$FAIL"
[ "$FAIL" = 0 ] && exit 0 || exit 1
