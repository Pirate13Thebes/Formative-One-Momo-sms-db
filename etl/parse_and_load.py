#!/usr/bin/env python3
"""
MoMo SMS XML  -> This is what is processed into the momo_sms_db

  1. registers an import batch (file SHA-256 + the XML root attributes: backup_set, backup_date, count)
  2. masks secrets (one-time passwords, utility tokens) BEFORE anything is stored
  3. stores every <sms> in sms_messages with its class   -> exact duplicates are rejected by UNIQUE(body_hash)
  4. classifies the body (etl/momo_parser.py)            -> unknown templates are logged, never lost
  5. resolves the parties with sp_get_or_create_user     -> idempotent
  6. records the transaction with sp_record_transaction  -> atomic, validated by triggers
  7. closes the batch with statistics and writes system_logs

Runs as the least-privilege account `momo_app` (no DELETE / DDL rights).

  python3 etl/parse_and_load.py etl/momo_sms_clean.xml --socket /run/mysqld/mysqld.sock
  env: MOMO_USER (default momo_app)  MOMO_PASSWORD (default group2momoapp#)
"""
import argparse, hashlib, json, os, sys
import xml.etree.ElementTree as ET
from datetime import datetime, timezone, timedelta
import pymysql

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import momo_parser as mp

CAT = timezone(timedelta(hours=2))  # Kigali


def log(cur, level, event, message, batch=None, sms=None, details=None):
    cur.execute("INSERT INTO system_logs (batch_id, sms_id, log_level, event_type, message, details) VALUES (%s,%s,%s,%s,%s,%s)",
                (batch, sms, level, event, message[:500], json.dumps(details) if details is not None else None))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("xml")
    ap.add_argument("--host", default="127.0.0.1"); ap.add_argument("--socket")
    ap.add_argument("--db", default="momo_sms_db")
    ap.add_argument("--owner-name", default="Account Holder", help="name to use if the wallet owner must be created")
    ap.add_argument("--owner-account", help="MoMo account number of the wallet owner (default: detected from the messages)")
    a = ap.parse_args()

    kw = dict(user=os.environ.get("MOMO_USER", "momo_app"), password=os.environ.get("MOMO_PASSWORD", "App#Change_Me_2024"),
              database=a.db, autocommit=True, charset="utf8mb4")
    conn = pymysql.connect(unix_socket=a.socket, **kw) if a.socket else pymysql.connect(host=a.host, **kw)
    cur = conn.cursor()

    raw = open(a.xml, "rb").read()
    root = ET.fromstring(raw)
    smses = root.findall("sms")

    cur.execute("""INSERT INTO import_batches (source_file, file_sha256, total_records, backup_set, backup_date_ms, declared_count)
                   VALUES (%s,%s,%s,%s,%s,%s)""",
                (os.path.basename(a.xml), hashlib.sha256(raw).hexdigest(), len(smses), root.get("backup_set"),
                 root.get("backup_date"), root.get("count")))
    batch = cur.lastrowid
    log(cur, "INFO", "IMPORT_STARTED", f"Import of {os.path.basename(a.xml)} started ({len(smses)} messages; backup declares {root.get('count')})", batch)

    # ---- wallet owner: identified by the MoMo account number printed in the messages
    acct = a.owner_account
    if not acct:
        for el in smses:
            c = mp.classify(el.attrib["body"])
            if c.get("owner_account"):
                acct = c["owner_account"]; break
    cur.execute("SELECT user_id FROM users WHERE momo_code=%s AND user_type='CUSTOMER'", (acct,))
    row = cur.fetchone()
    if row:
        owner = row[0]
    else:
        cur.execute("CALL sp_get_or_create_user(NULL,%s,'CUSTOMER',%s,@uid)", (a.owner_name, acct))
        cur.execute("SELECT @uid"); owner = cur.fetchone()[0]
        log(cur, "INFO", "OWNER_CREATED", f"Wallet owner created for account {acct}", batch)

    ok = failed = dup = nonfin = 0
    for el in smses:
        at = el.attrib
        ts = int(at["date"])
        sms_dt = datetime.fromtimestamp(ts / 1000, CAT).strftime("%Y-%m-%d %H:%M:%S")
        body, reasons = mp.sanitize(mp.norm(at["body"]))
        c = mp.classify(body)
        try:
            cur.execute("""INSERT INTO sms_messages (batch_id, protocol, address, sms_timestamp_ms, sms_datetime, sms_type, body,
                           service_center, readable_date, contact_name, date_sent_ms, sub_id, message_class, is_redacted)
                           VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)""",
                        (batch, at.get("protocol", 0), at["address"], ts, sms_dt, at.get("type", 1), body,
                         at.get("service_center"), mp.norm(at.get("readable_date", "")), at.get("contact_name"),
                         at.get("date_sent"), at.get("sub_id"), c["message_class"], int(bool(reasons))))
        except pymysql.err.IntegrityError as e:
            if e.args[0] == 1062:               # UNIQUE(body_hash): this SMS is already stored
                dup += 1
                continue
            raise
        sms_id = cur.lastrowid
        if reasons:
            log(cur, "WARNING", "PII_REDACTED", f"Secret masked before storage: {', '.join(reasons)}", batch, sms_id)

        if c["message_class"] in ("OTP", "NOTIFICATION"):
            nonfin += 1
            continue
        if c["message_class"] == "UNKNOWN":
            failed += 1
            log(cur, "WARNING", "PARSE_FAILED", "SMS could not be classified: unknown template", batch, sms_id,
                {"reason": "no pattern matched", "sample": body[:80]})
            continue
        try:
            cur.execute("CALL sp_get_or_create_user(%s,%s,%s,%s,@uid)", (c["cp_phone"], c["cp_name"], c["cp_type"], c["cp_code"]))
            cur.execute("SELECT @uid"); cp = cur.fetchone()[0]
            sender, receiver = (cp, owner) if c["direction"] == "IN" else (owner, cp)
            cur.execute("CALL sp_record_transaction(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,@tid)",
                        (sms_id, c["ext"], c["xref"], c["category"], sender, receiver, c["amount"], c["fee"], c["balance"],
                         c["status"], c["txn_dt"], f'{c["category"].replace("_", " ").title()}: {c["cp_name"]}'[:250]))
            ok += 1
        except pymysql.MySQLError as e:
            failed += 1
            log(cur, "ERROR", "LOAD_FAILED", f"Transaction rejected: {e.args[-1]}", batch, sms_id, {"category": c["category"]})

    cur.execute("""UPDATE import_batches SET parsed_ok=%s, parsed_failed=%s, duplicates_skipped=%s, skipped_non_financial=%s,
                   finished_at=NOW(), status='COMPLETED' WHERE batch_id=%s""", (ok, failed, dup, nonfin, batch))
    log(cur, "INFO", "IMPORT_COMPLETED", f"Batch {batch} finished: {ok} transactions, {nonfin} non-financial, {failed} failed, {dup} duplicates", batch,
        details={"transactions": ok, "non_financial": nonfin, "failed": failed, "duplicates": dup})
    print(f"batch {batch}: total={len(smses)} transactions={ok} non_financial={nonfin} failed={failed} duplicates_skipped={dup}")
    conn.close()


if __name__ == "__main__":
    main()
