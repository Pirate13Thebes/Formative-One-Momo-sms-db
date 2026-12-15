-- ETL evidence (figure 40): run after loading etl/momo_sms_clean.xml twice
-- Run with:  mysql -t -v -u root -p momo_sms_db < database/evidence_etl.sql   (or paste one statement at a time)
-- These are the EXACT statements behind the screenshots in the design document.
USE momo_sms_db;

-- 40a batch summary
SELECT batch_id, source_file, total_records, parsed_ok AS txns, skipped_non_financial AS non_fin, parsed_failed AS failed, duplicates_skipped AS dups, status FROM import_batches WHERE batch_id > 5;

-- 40b totals
SELECT (SELECT COUNT(*) FROM sms_messages) AS sms, (SELECT COUNT(*) FROM transactions) AS txns, (SELECT COUNT(*) FROM users) AS users;

