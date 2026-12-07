"""Extract the connection point tables of an AEMO MLF report (PDF) to CSV.

    uvx --from pdfplumber python -I scripts/grid_validation/mlf_connection_points.py REPORT.pdf OUT.csv

Writes one row per load or generating connection point: region, kind (load, generation, bdu),
name, kv, duid, connection_point_id and tni. Wrapped names are joined when the first line leaves
a parenthesis open.
"""

import csv
import re
import sys

import pdfplumber

TABLE = re.compile(r"^Table \d+ (Queensland|New South Wales|ACT|Victoria|South Australia|Tasmania) (loads|generation|Bidirectional Unit)")
REGION = {"Queensland": "QLD1", "New South Wales": "NSW1", "ACT": "NSW1", "Victoria": "VIC1",
          "South Australia": "SA1", "Tasmania": "TAS1"}
MLF = r"(?:[01]\.\d{4}|n/a|-)"
LOAD = re.compile(rf"^(?P<name>.+?) (?P<kv>[\d./]+) (?P<tni>[NQVST][A-Z0-9]{{3}}) {MLF}")
UNIT = re.compile(rf"^(?P<name>.+?) (?P<kv>[\d./]+) (?P<duid>\S+) (?P<cpid>[NQVST][A-Z0-9]+) (?P<tni>[NQVST][A-Z0-9]{{3}})(?: {MLF})")


def main(pdf_path, out_path):
    rows, region, kind = [], None, None
    with pdfplumber.open(pdf_path) as pdf:
        for page in pdf.pages:
            for line in (page.extract_text() or "").splitlines():
                m = TABLE.match(line)
                if m:
                    region = REGION[m.group(1)]
                    kind = {"loads": "load", "generation": "generation"}.get(m.group(2), "bdu")
                    continue
                if region is None:
                    continue
                if line.startswith("Table "):
                    region = None
                    continue
                m = (LOAD if kind == "load" else UNIT).match(line)
                if m:
                    d = m.groupdict()
                    rows.append({"region": region, "kind": kind, "name": d["name"], "kv": d["kv"],
                                 "duid": d.get("duid", ""), "connection_point_id": d.get("cpid", ""), "tni": d["tni"]})
                elif rows and rows[-1]["name"].count("(") > rows[-1]["name"].count(")"):
                    rows[-1]["name"] += " " + line.strip()
    with open(out_path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0]), lineterminator="\n")
        w.writeheader()
        w.writerows(rows)
    print(f"{len(rows)} rows -> {out_path}")


if __name__ == "__main__":
    main(*sys.argv[1:3])
