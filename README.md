# MoMo SMS Data Processing System - Database Foundation (Week 2)

> **Team:** `Group Two` &nbsp;|&nbsp; 
> **Members:** `Abdul-Jalil Fuseini`, `Chrys Elise Gnagne`, `Noelle Ingabire`, `Abduljabbar AbdulKadir`,`Grace Umwiza`
> **Team Participation Sheet Link:** https://docs.google.com/spreadsheets/d/1DqY_Xh0uOTDVt5GJn0yGeCDAHAeqdcY7qzi8OwztYKU/edit?usp=sharing

A relational database (MySQL 8) that stores, validates and analyses mobile-money (MoMo) SMS data exported as XML.
It turns raw `<sms>` messages into clean transactions, keeps the original evidence, logs every processing step, and
protects data integrity **inside the database**, not only in application code.

| | |
|---|---|
| **Entities** | 9 tables, 6 views, 1 function, 5 stored procedures, 10 triggers |
| **Core entities (required)** | `transactions`, `users`, `transaction_categories`, `system_logs` |
| **Extra entities** | `sms_messages`, `import_batches`, `tags`, `transaction_tags` (M:N junction), `audit_trail` |
| **Integrity rules** | 10 CHECK/UNIQUE/FK rules + 10 trigger rules (RULE-01..10) + atomic-rollback test, proven with screenshots |
| **Documented** | 93/93 columns have `COMMENT`s, data dictionary generated from the live database |
| **Beyond the brief** | ETL pipeline, SQL-generated JSON, least-privilege accounts, audit trail, analytical queries, editable Draw.io ERD |

---

## 1. Repository layout

```
momo-sms-db/
├── README.md                      <- you are here
├── docs/
│   ├── erd_diagram.png     <- our ERD diagram png
│   ├── erd_diagram.drawio         <- the draw.io version of the diagram
│   ├── data_dictionary.md / .json <- every table and column
│   ├── Database_Design_Document.pdf   <- the pdf documenting our design rationale
│   ├── screenshots/               <- this contains  real output of every test and query
├── database/
│   ├── database_setup.sql         <- DDL + indexes + triggers + procedures + views + sample data + security
│   ├── test_crud.sql              <- Create / Read / Update / Delete tests
│   ├── test_security.sql          <- 19 rule-violation tests 
│   ├── test_privileges.sh         <- least-privilege account tests
│   ├── sample_queries.sql         <- 13 advanced analytical queries
│   ├── evidence_structure.sql     <- exact statements behind figures 01-05 (structure screenshots)
│   ├── evidence_etl.sql           <- exact statements behind figure 40 (ETL result)
│   └── results/                   <- raw text output of every run
├── examples/
│   ├── json_schemas.json          <- JSON Schemas + examples + API responses + SQL->JSON mapping
│   ├── transaction_complete.json  <- the complete nested transaction object
│   └── build_json_schemas.py      <- rebuilds the JSON from the live DB and validates it
├── etl/
│   ├── repair_pdf_dump.py         <- turns a PDF-text dump of the backup into valid, sanitised XML
│   ├── momo_sms_clean.xml        <- the team's real export, sanitised (1,691 messages; OTPs/tokens masked, owner anonymised)
│   ├── momo_parser.py             <- shared classifier: 14 message templates + OTP/notice detection + secret masking
│   ├── test_parser.py             <- 36 unit tests (run: python3 etl/test_parser.py)
│   └── parse_and_load.py          <- XML -> database pipeline
├── AI_USAGE_LOG.md
```

## 2. Quick start

```bash
# 0. First install pymsql
pip install pymsql 
# 1. build the database (drops and recreates momo_sms_db)
mysql -u root -p < database/database_setup.sql

# 2. Runninng tests and queries
mysql -t --force -u root -p momo_sms_db < database/test_crud.sql
mysql -t --force -u root -p momo_sms_db < database/test_security.sql    # every statement is expected to fail
mysql -t -u root -p momo_sms_db < database/sample_queries.sql

# 3. optional: load XML through the ETL (needs: pip install pymysql)
python3 etl/parse_and_load.py etl/momo_sms_clean.xml --host 127.0.0.1
```
Requires **MySQL 8.0.16+** (CHECK constraints are enforced from that version). The script was executed end-to-end

## 3. Entity Relationship Diagram

Crow's-foot notation. `PK` primary key, `FK` foreign key, `UK` unique. Open `docs/erd_diagram.drawio` in
draw.io to edit it.

| Relationship | Cardinality | Implemented by |
|---|---|---|
| import_batches -> sms_messages | 1 : M | `sms_messages.batch_id` |
| sms_messages -> transactions | **1 : 1** (optional) | `transactions.sms_id` UNIQUE |
| users -> transactions (as sender) | 1 : M | `transactions.sender_id` |
| users -> transactions (as receiver) | 1 : M | `transactions.receiver_id` |
| transaction_categories -> transactions | 1 : M | `transactions.category_id` |
| transaction_categories -> itself | 1 : M (hierarchy) | `parent_category_id` |
| **transactions <-> tags** | **M : N** | **junction table `transaction_tags` (composite PK)** |
| import_batches / sms_messages / transactions -> system_logs | 1 : M | three nullable FKs |
| transactions -> audit_trail | 1 : M (logical) | `record_id`, written by triggers |


## 4. How the database protects itself

| Rule | Mechanism | Proof |
|---|---|---|
| Amount must be > 0, fee >= 0, balance >= 0 | CHECK | `20_rules_check_unique.png` |
| Sender and receiver must differ | CHECK | same |
| Phone numbers are 9-15 digits only | CHECK + REGEXP | same |
| Only supported currencies | CHECK | same |
| One phone number = one user; one MoMo transaction id = one row | UNIQUE | same |
| The same SMS can never be loaded twice | generated `body_hash` SHA-256 + UNIQUE | same |
| One SMS yields at most one transaction | UNIQUE on `sms_id` (1:1) | same |
| No orphans | FOREIGN KEY | `21_rules_fk_triggers.png` |
| No future-dated transactions (RULE-01) | trigger | same |
| Settled amounts/parties cannot change (RULE-04) | trigger | same |
| Status only moves forward: PENDING -> COMPLETED/FAILED, COMPLETED -> REVERSED (RULE-05) | trigger | same |
| Soft-deleted rows stay deleted (RULE-06) | trigger | same |
| No hard deletes of transactions (RULE-07) | trigger | same |
| Audit trail and system logs are append-only (RULE-08/09) | triggers | `22_rules_tamper_atomic.png` |
| Raw SMS text is immutable evidence (RULE-10) | trigger | same |
| Failed inserts roll back **and** are logged | procedure with `EXIT HANDLER` | same |
| HIGH_VALUE (>= 100,000) and FEE_CHARGED tags applied automatically | trigger | `13_crud_delete_audit.png` |
| Analysts see masked phones only; app cannot DELETE/DROP | `GRANT`s on views, `fn_mask_phone()` | `23_`, `24_privileges_*.png` |

## 5. JSON modelling

`examples/json_schemas.json` contains, for **every** entity: a JSON Schema, a realistic example generated from the
sample data, API-style responses (paginated list, single resource, error), and a 20-row SQL->JSON mapping table.
`examples/transaction_complete.json` is the full nested transaction: amount object, category, sender, receiver, tags (M:N flattened),
source SMS (1:1), audit trail and HATEOAS links. The same document is produced **inside MySQL** by the view `v_transaction_json`.

Serialisation rules: many-to-one becomes a nested object, one-to-many and many-to-many become arrays, the junction table is invisible,
DECIMAL becomes a JSON number, TINYINT(1) becomes a boolean, SQL NULL becomes `null`, DATETIME becomes ISO-8601.
Rebuild and validate with `python3 examples/build_json_schemas.py` (all 8 examples validate against their schemas).

## 6. ETL pipeline and the real data
`etl/repair_pdf_dump.py` removes page markers from the sms file, rejoins wrapped lines, masks OTPs/tokens, anonymises the owner and writes valid XML (`etl/momo_sms_clean.xml`).
Every message was classified: **1,654 financial transactions (1,650 completed, 4 failed), 8 one-time-password messages, 29 notices, 0 unknown**.
`etl/momo_parser.py` recognises fourteen templates (money received, merchant payment, bank deposit, transfer, airtime, Cash Power, bundles, other bill payment, failed bill/merchant payment, payment to a person, third-party debit, agent withdrawal, reversal).
Verification (query Q2): the balance printed in each SMS equals the previous balance +/- amount and fee for 1,639 consecutive pairs; **9 do not**. They are real findings, consistent with the 2 messages missing from the file and with payments that produced two SMS.

`etl/parse_and_load.py` masks secrets *before* storage, stores each SMS (`message_class` = TRANSACTION/OTP/NOTIFICATION), resolves users through
`sp_get_or_create_user`, records transactions through `sp_record_transaction`, and closes the batch with statistics. It runs as the restricted `momo_app` account.
On a fresh `database_setup.sql` (which already holds a 40-message subset): run 1 -> **1,617 transactions loaded, 34 non-financial, 0 failed, 40 duplicates skipped**;
run 2 -> **1,691 duplicates skipped** (idempotent). Final database: 1,691 SMS, 1,654 transactions, 683 parties.

Data-quality notes: the dataset is anonymised, so one phone number (`250790777777`) appears under two names and the same name appears under several phone numbers / till codes;
`users.identity_key` (type + phone + code + name) keeps them apart. Transfers and bank deposits have no Financial Transaction Id (`external_txn_id` is nullable).

## 9. AI usage

See [`AI_USAGE_LOG.md`](AI_USAGE_LOG.md) for the tools used, what each produced, and how the team verified and adapted it.

## 10. Known limitations / future work

- The supplied file holds 1,691 of the 1,693 declared messages (a PDF text dump); re-export the backup as XML to recover the rest, and extend `FAMILIES` in `momo_parser.py` if new templates appear (they are logged as `PARSE_FAILED`, never lost).
- Transfers to a linked bank account print no wallet balance, so they are stored as notices (evidence) and not as transactions.
- The XML in the repo is sanitised: names are anonymised and secrets masked, so it is not the raw personal export.
- We also planned to include table partitioning of `transactions` by month where queries can be queried according to the month it happened ,and a read replica for analytics would be the next scalability steps.
