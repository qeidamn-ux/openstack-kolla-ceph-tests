#!/usr/bin/env python3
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
"""report.py - genera il verbale di collaudo da una cartella di esecuzione.

Uso: report.py RUN_DIR [catalog.tsv]
Produce: results.csv, results.json, report.md, report.html, manifest.sha256 e il pacchetto .tar.gz
"""
import csv, hashlib, html, json, os, sys, tarfile, time
from collections import OrderedDict, defaultdict

run = os.path.abspath(sys.argv[1])
cat_file = sys.argv[2] if len(sys.argv) > 2 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "share", "catalog.tsv")
evid = os.path.join(run, "evidence")
runid = os.path.basename(run)

STATI = OrderedDict([
    ("PASS", "Superato"), ("FAIL", "Non superato"), ("LIMITE", "Limite noto"), ("REGISTRATO", "Baseline registrata"),
    ("MANUALE", "Da eseguire a mano"), ("SKIP", "Non applicabile"), ("NOTRUN", "Non eseguito"), ("ERROR", "Errore del collaudo"),
])
COLORI = {"PASS": "#1a7f37", "FAIL": "#cf222e", "LIMITE": "#9a6700", "REGISTRATO": "#0969da", "MANUALE": "#8250df",
          "SKIP": "#6e7781", "NOTRUN": "#6e7781", "ERROR": "#bc4c00"}

def rd(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return ""

# ---- catalogo
catalog = OrderedDict()
for i, line in enumerate(rd(cat_file).splitlines()):
    p = line.split("\t")
    if i == 0 or len(p) < 5:
        continue
    catalog[p[0]] = dict(id=p[0], titolo=p[1], come=p[2], atteso=p[3], capitolo=p[4])

# ---- registro (livello, classe, tag)
reg = {}
for line in rd(os.path.join(run, "registry.tsv")).splitlines():
    p = line.split("\t")
    if len(p) >= 3:
        reg[p[0]] = dict(livello=p[1], classe=p[2], tag=p[3] if len(p) > 3 else "")

# ---- risultati: l'ultima riga per ogni ID prevale (le registrazioni manuali sovrascrivono)
res = {}
for line in rd(os.path.join(run, "results.tsv")).splitlines():
    p = line.split("\t")
    if len(p) < 7:
        continue
    res[p[0]] = dict(stato=p[1], nota=p[2], inizio=int(p[3] or 0), durata=int(p[4] or 0), ok=int(p[5] or 0), ko=int(p[6] or 0))

metrics = defaultdict(list)
for line in rd(os.path.join(run, "metrics.tsv")).splitlines():
    p = line.split("\t")
    if len(p) >= 3:
        metrics[p[0]].append((p[1], p[2], p[3] if len(p) > 3 else ""))

def checks_of(i):
    out = []
    for line in rd(os.path.join(evid, i, "checks")).splitlines():
        t, _, d = line.partition("|")
        out.append((t, d))
    return out

def files_of(i):
    seen, out = set(), []
    for line in rd(os.path.join(evid, i, "files.lst")).splitlines():
        line = line.strip()
        if not line or line in seen or not os.path.exists(line):
            continue
        seen.add(line)
        out.append(os.path.relpath(line, run))
    return out

ids = list(catalog.keys())
for i in res:                      # test eseguiti ma non nel catalogo
    if i not in catalog:
        catalog[i] = dict(id=i, titolo=i, come="", atteso="", capitolo="Altri")
        ids.append(i)

rows = []
for i in ids:
    c = catalog[i]
    r = res.get(i)
    stato = r["stato"] if r else "NOTRUN"
    nota = r["nota"] if r else "non selezionato in questa esecuzione"
    rows.append(dict(c, stato=stato, nota=nota, ok=r["ok"] if r else 0, ko=r["ko"] if r else 0,
                     durata=r["durata"] if r else 0,
                     data=time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(r["inizio"])) if r and r["inizio"] else "",
                     livello=reg.get(i, {}).get("livello", ""), classe=reg.get(i, {}).get("classe", ""),
                     tag=reg.get(i, {}).get("tag", ""), evidenze=files_of(i), checks=checks_of(i),
                     metriche=metrics.get(i, [])))
byid = {r["id"]: r for r in rows}
conta = OrderedDict((s, 0) for s in STATI)
for r in rows:
    conta[r["stato"]] = conta.get(r["stato"], 0) + 1

# ---- criteri di accettazione (capitolo 8.11 del piano)
DEBITO = {"SCR-02", "SCR-07"}
def lvl(r):
    try:
        return int(r["livello"].lstrip("L"))
    except ValueError:
        return 9
def valuta(insieme, richiesti_pass=True):
    pas = [r for r in insieme if r["stato"] == "PASS"]
    ko = [r for r in insieme if r["stato"] in ("FAIL", "ERROR")]
    inc = [r for r in insieme if r["stato"] in ("NOTRUN", "MANUALE", "SKIP", "REGISTRATO")]
    if ko:
        return "NON SUPERATO", "in errore: " + ", ".join(r["id"] for r in ko)
    if inc:
        return "INCOMPLETO", "non ancora verificati: " + ", ".join(f'{r["id"]} ({STATI[r["stato"]]})' for r in inc)
    return "SUPERATO", f"{len(pas)} test in PASS"
# FIX: Octavia era sempre escluso da C1, anche quando installato. Ora si esclude solo se "non portato",
# cioe' se nessun test LBA e' stato eseguito davvero (tutti SKIP o NOTRUN). Un LBA in SKIP per scelta
# del provider (LBA-04 con OVN: nessuna amphora) resta fuori anche con Octavia installato.
octavia_portato = any(r["id"].startswith("LBA") and r["stato"] not in ("SKIP", "NOTRUN") for r in rows)
l13 = [r for r in rows if lvl(r) <= 3 and r["id"] not in DEBITO
       and (not r["id"].startswith("LBA") or (octavia_portato and r["stato"] != "SKIP"))
       and "man" != r["classe"] and r["stato"] != "LIMITE"]
l13_lba = [r for r in rows if r["id"].startswith("LBA")]
criteri = []
v, d = valuta([r for r in l13 if r["stato"] != "NOTRUN" or True])
criteri.append(("C1", "Test L1-L3 tutti in PASS (esclusi SCR-02, SCR-07 e Octavia se non portato)", v, d))
v, d = valuta([byid[i] for i in ("E2E-01", "E2E-02") if i in byid])
criteri.append(("C2", "E2E-01 ed E2E-02 in PASS", v, d))
v, d = valuta([byid[i] for i in ("HA-08", "CEPH-11", "RES-02", "RES-04") if i in byid])
criteri.append(("C3", "Con un nodo fermo API e I/O Ceph continuano: HA-08, CEPH-11, RES-02, RES-04 in PASS", v, d))
lim = [r for r in rows if r["stato"] == "LIMITE"]
esito_globale = "SUPERATO" if all(c[2] == "SUPERATO" for c in criteri) else ("NON SUPERATO" if any(c[2] == "NON SUPERATO" for c in criteri) else "INCOMPLETO")

amb = rd(os.path.join(run, "ambiente.txt"))
now = time.strftime("%Y-%m-%d %H:%M:%S")

# ---- CSV / JSON
with open(os.path.join(run, "results.csv"), "w", newline="", encoding="utf-8-sig") as fh:
    w = csv.writer(fh, delimiter=";")
    w.writerow(["ID", "Capitolo", "Titolo", "Livello", "Classe", "Esito", "Note", "Controlli OK", "Controlli KO", "Data", "Durata s", "Evidenze"])
    for r in rows:
        w.writerow([r["id"], r["capitolo"], r["titolo"], r["livello"], r["classe"], r["stato"], r["nota"], r["ok"], r["ko"], r["data"], r["durata"], " ".join(r["evidenze"])])
with open(os.path.join(run, "results.json"), "w", encoding="utf-8") as fh:
    json.dump(dict(run=runid, generato=now, esito=esito_globale, conteggi=conta, criteri=[dict(id=a, criterio=b, esito=c, dettaglio=d) for a, b, c, d in criteri], test=rows), fh, ensure_ascii=False, indent=1)

# ---- Markdown
md = [f"# Verbale di collaudo automatico - OpenStack", "",
      f"Esecuzione `{runid}`, generato il {now}.", "",
      f"**Esito complessivo rispetto ai criteri di accettazione: {esito_globale}**", "",
      "## Riepilogo", "", "| Esito | Test |", "|---|---|"]
for s, n in conta.items():
    md.append(f"| {STATI[s]} ({s}) | {n} |")
md += ["", "## Criteri di accettazione", "", "| # | Criterio | Esito | Dettaglio |", "|---|---|---|---|"]
for a, b, c, d in criteri:
    md.append(f"| {a} | {b} | {c} | {d} |")
if lim:
    md += ["", "## Limiti noti registrati", ""] + [f"- **{r['id']}** {r['titolo']}: {r['nota']}" for r in lim]
cap = OrderedDict()
for r in rows:
    cap.setdefault(r["capitolo"], []).append(r)
for c, rs in cap.items():
    md += ["", f"## {c}", "", "| ID | Titolo | Esito | Note | Evidenze |", "|---|---|---|---|---|"]
    for r in rs:
        ev = ", ".join(f"[{os.path.basename(e)}]({e})" for e in r["evidenze"][:6]) + (" ..." if len(r["evidenze"]) > 6 else "")
        md.append(f"| {r['id']} | {r['titolo']} | {r['stato']} | {r['nota'].replace('|', '/')} | {ev} |")
if metrics:
    md += ["", "## Metriche registrate", "", "| Test | Grandezza | Valore | Unità |", "|---|---|---|---|"]
    for i, ms in metrics.items():
        for n, v, u in ms:
            md.append(f"| {i} | {n} | {v} | {u} |")
md += ["", "## Firme", "", "Per ogni ID l'esito e l'evidenza allegata sono riportati sopra. Il verbale è completato dalle firme seguenti.", "",
       "| Ruolo | Nome | Data | Firma |", "|---|---|---|---|", "| Esecutore del collaudo | | | |", "| Responsabile del progetto | | | |", "| Rappresentante del cliente | | | |"]
md += ["", "## Ambiente", "", "```", amb.strip(), "```"]
with open(os.path.join(run, "report.md"), "w", encoding="utf-8") as fh:
    fh.write("\n".join(md) + "\n")

# ---- HTML
e = html.escape
def badge(s):
    return f'<span class="b" style="background:{COLORI.get(s, "#6e7781")}">{e(STATI.get(s, s))}</span>'
h = ["<!doctype html><html lang='it'><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'>",
     f"<title>Verbale di collaudo {e(runid)}</title><style>",
     "body{font:14px/1.45 system-ui,Segoe UI,Arial,sans-serif;margin:24px auto;max-width:1100px;padding:0 16px;color:#1f2328;background:#fff}",
     "h1{font-size:22px}h2{font-size:17px;margin-top:28px;border-bottom:1px solid #d0d7de;padding-bottom:4px}",
     "table{border-collapse:collapse;width:100%;margin:8px 0}th,td{border:1px solid #d0d7de;padding:5px 8px;text-align:left;vertical-align:top}",
     "th{background:#f6f8fa}.b{color:#fff;border-radius:10px;padding:1px 8px;font-size:12px;white-space:nowrap}",
     "details{margin:4px 0}summary{cursor:pointer}pre{background:#f6f8fa;padding:8px;overflow:auto;font-size:12px}",
     ".ok{color:#1a7f37}.ko{color:#cf222e}.sig td{height:42px}@media print{details{display:block}body{max-width:none}}",
     "@media(prefers-color-scheme:dark){body{background:#0d1117;color:#e6edf3}th{background:#161b22}th,td{border-color:#30363d}pre{background:#161b22}h2{border-color:#30363d}}",
     "</style></head><body>",
     f"<h1>Verbale di collaudo automatico - OpenStack</h1><p>Esecuzione <code>{e(runid)}</code>, generato il {e(now)}.</p>",
     f"<p><strong>Esito rispetto ai criteri di accettazione: {e(esito_globale)}</strong></p>",
     "<h2>Riepilogo</h2><table><tr><th>Esito</th><th>Test</th></tr>"]
for s, n in conta.items():
    h.append(f"<tr><td>{badge(s)}</td><td>{n}</td></tr>")
h.append("</table><h2>Criteri di accettazione</h2><table><tr><th>#</th><th>Criterio</th><th>Esito</th><th>Dettaglio</th></tr>")
for a, b, c, d in criteri:
    h.append(f"<tr><td>{a}</td><td>{e(b)}</td><td><strong>{e(c)}</strong></td><td>{e(d)}</td></tr>")
h.append("</table>")
if lim:
    h.append("<h2>Limiti noti registrati</h2><ul>" + "".join(f"<li><strong>{e(r['id'])}</strong> {e(r['titolo'])}: {e(r['nota'])}</li>" for r in lim) + "</ul>")
for c, rs in cap.items():
    h.append(f"<h2>{e(c)}</h2><table><tr><th>ID</th><th>Titolo</th><th>Esito</th><th>Data</th><th>Note</th></tr>")
    for r in rs:
        h.append(f"<tr id='{e(r['id'])}'><td>{e(r['id'])}</td><td>{e(r['titolo'])}</td><td>{badge(r['stato'])}</td><td>{e(r['data'])}</td><td>{e(r['nota'])}</td></tr>")
        det = []
        if r["come"]:
            det.append(f"<p><b>Come:</b> {e(r['come'])}<br><b>Atteso:</b> {e(r['atteso'])}</p>")
        if r["checks"]:
            det.append("<ul>" + "".join(f"<li class='{'ok' if t == 'OK' else 'ko' if t == 'KO' else ''}'>{'✔' if t == 'OK' else '✘' if t == 'KO' else 'ℹ'} {e(d)}</li>" for t, d in r["checks"]) + "</ul>")
        if r["metriche"]:
            det.append("<p><b>Metriche:</b> " + "; ".join(f"{e(n)} = {e(v)} {e(u)}" for n, v, u in r["metriche"]) + "</p>")
        if r["evidenze"]:
            det.append("<p><b>Evidenze:</b> " + ", ".join(f"<a href='{e(x)}'>{e(os.path.basename(x))}</a>" for x in r["evidenze"]) + "</p>")
        if det:
            h.append(f"<tr><td colspan='5'><details><summary>Dettaglio {e(r['id'])}</summary>{''.join(det)}</details></td></tr>")
    h.append("</table>")
if metrics:
    h.append("<h2>Metriche registrate</h2><table><tr><th>Test</th><th>Grandezza</th><th>Valore</th><th>Unità</th></tr>")
    for i, ms in metrics.items():
        for n, v, u in ms:
            h.append(f"<tr><td>{e(i)}</td><td>{e(n)}</td><td>{e(v)}</td><td>{e(u)}</td></tr>")
    h.append("</table>")
h.append("<h2>Firme</h2><table class='sig'><tr><th>Ruolo</th><th>Nome</th><th>Data</th><th>Firma</th></tr>"
         "<tr><td>Esecutore del collaudo</td><td></td><td></td><td></td></tr><tr><td>Responsabile del progetto</td><td></td><td></td><td></td></tr>"
         "<tr><td>Rappresentante del cliente</td><td></td><td></td><td></td></tr></table>")
h.append(f"<h2>Ambiente</h2><pre>{e(amb)}</pre></body></html>")
with open(os.path.join(run, "report.html"), "w", encoding="utf-8") as fh:
    fh.write("\n".join(h))

# ---- manifest e pacchetto
man = []
for root, _, files in os.walk(run):
    for fn in sorted(files):
        if fn == "manifest.sha256":
            continue
        p = os.path.join(root, fn)
        with open(p, "rb") as fh:
            man.append(f"{hashlib.sha256(fh.read()).hexdigest()}  {os.path.relpath(p, run)}")
with open(os.path.join(run, "manifest.sha256"), "w") as fh:
    fh.write("\n".join(sorted(man, key=lambda x: x.split('  ', 1)[1])) + "\n")
tgz = os.path.join(os.path.dirname(run), f"acceptance_collaudo_{runid}.tar.gz")
with tarfile.open(tgz, "w:gz") as tf:
    tf.add(run, arcname=f"acceptance_collaudo_{runid}")
print(f"verbale: {run}/report.html  pacchetto: {tgz}  esito: {esito_globale}")
print("  " + ", ".join(f"{s}={n}" for s, n in conta.items() if n))
