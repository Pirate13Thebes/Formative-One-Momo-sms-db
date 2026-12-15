#!/usr/bin/env python3
"""
repair_pdf_dump.py - This file turn a text dump of the messy SMS copied out of a PDF containing page markers, wrapped lines back into
valid, SANITISED XML that parse_and_load.py can handle.

  python3 etl/repair_pdf_dump.py sms.txt etl/momo_sms_clean.xml [--owner-name "Account Holder"]

What it does
  1.It  removes the "Page / N / of M" markers and joins wrapped lines
  2. It also parses every <sms .../> element and checks that each has all 16 attributes and 13-digit timestamps
  3. It repairs dates split by the line wrapping ("2024-05- 11" -> "2024-05-11")
  4. It masks one-time passwords and utility tokens (same rules as the loader)
  5.It also replaces the wallet owner's real name (detected from the "have via agent" withdrawal messages) by the neutral name
  6. It writes valid XML with the original root attributes (count, backup_set, backup_date, type)
It prints a report, including how many messages the backup declares versus how many were found.
"""
import argparse, collections, html, os, re, sys
import xml.etree.ElementTree as ET

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import momo_parser as mp

ATTR_ORDER = ["protocol", "address", "date", "type", "subject", "body", "toa", "sc_toa", "service_center", "read",
              "status", "locked", "date_sent", "sub_id", "readable_date", "contact_name"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("src"); ap.add_argument("dst")
    ap.add_argument("--owner-name", default="Account Holder")
    a = ap.parse_args()

    t = open(a.src, encoding="utf-8").read()
    t, pages = re.subn(r"(?m)^Page\n\d+\nof \d+\n?", "", t)
    m = re.search(r"<smses ([^>]*)>", t, re.S)
    root_attrs = dict(re.findall(r'(\w+)="([^"]*)"', re.sub(r"\s+", " ", m.group(1))))
    body = t[t.index("<sms "):t.rindex("</smses>")]
    rows, problems = [], collections.Counter()
    for e in re.findall(r"<sms\s(.*?)\s/>", body, re.S):
        at = {k: html.unescape(v) for k, v in re.findall(r'(\w+)="([^"]*)"', re.sub(r"\s*\n\s*", " ", e))}
        if len(at) != len(ATTR_ORDER):
            problems["wrong attribute count"] += 1
        for k in ("date", "date_sent"):
            if not re.fullmatch(r"\d{13}", at.get(k, "")):
                problems[f"bad {k}"] += 1
        rows.append(at)

    # wallet owner's real name: printed in the agent-withdrawal template
    owners = collections.Counter(mm.group(1) for r in rows
                                 for mm in [re.search(r"^You (.+?) \(\*+\d+\) have via agent", mp.norm(r["body"]))] if mm)
    masked = collections.Counter()
    out = ET.Element("smses", {k: root_attrs[k] for k in ("count", "backup_set", "backup_date", "type") if k in root_attrs})
    for at in rows:
        b = mp.norm(at["body"])
        b = re.sub(r"(\d{4})- ?(\d{2})- ?(\d{2})", r"\1-\2-\3", b)          # dates split by wrapping
        b = re.sub(r"(\d{2}:\d{2}:) ?(\d{2})", r"\1\2", b)
        for name in owners:
            b = b.replace(name, a.owner_name)
        b, reasons = mp.sanitize(b)
        for r_ in reasons:
            masked[r_] += 1
        at["body"] = b
        at["readable_date"] = mp.norm(at.get("readable_date", ""))
        for name in owners:
            for k in at:
                at[k] = at[k].replace(name, a.owner_name)
        ET.SubElement(out, "sms", {k: at.get(k, "") for k in ATTR_ORDER})
    ET.indent(out)
    ET.ElementTree(out).write(a.dst, encoding="utf-8", xml_declaration=True)

    cls = collections.Counter(mp.classify(r["body"])["message_class"] for r in out.iter("sms") for r in [r.attrib])
    print(f"page markers removed : {pages}")
    print(f"messages found       : {len(rows)}   (backup declares {root_attrs.get('count')})")
    print(f"structural problems  : {dict(problems) or 'none'}")
    print(f"owner names replaced : {sum(owners.values())} message(s), {len(owners)} name(s) -> '{a.owner_name}'")
    print(f"secrets masked       : {dict(masked) or 'none'}")
    print(f"classes              : {dict(cls)}")
    print(f"written              : {a.dst}")


if __name__ == "__main__":
    main()
