-- Structure evidence
-- Run with:  mysql -t -v -u root -p momo_sms_db < database/evidence_structure.sql 
-- These are the EXACT statements behind the screenshots in the design document.
USE momo_sms_db;

-- 01 row counts (figure 01)
SELECT 'users' AS tbl, COUNT(*) AS rows_loaded FROM users UNION ALL SELECT 'transaction_categories', COUNT(*) FROM transaction_categories
UNION ALL SELECT 'sms_messages', COUNT(*) FROM sms_messages UNION ALL SELECT 'transactions', COUNT(*) FROM transactions
UNION ALL SELECT 'tags', COUNT(*) FROM tags UNION ALL SELECT 'transaction_tags', COUNT(*) FROM transaction_tags
UNION ALL SELECT 'import_batches', COUNT(*) FROM import_batches UNION ALL SELECT 'system_logs', COUNT(*) FROM system_logs
UNION ALL SELECT 'audit_trail', COUNT(*) FROM audit_trail;

-- 02a tables and views (figure 02)
SHOW FULL TABLES;

-- 02b routines (figure 02)
SELECT routine_type, routine_name FROM information_schema.routines WHERE routine_schema='momo_sms_db' ORDER BY 1,2;

-- 02c triggers (figure 02)
SELECT trigger_name, event_manipulation AS event, action_timing AS timing, event_object_table AS on_table FROM information_schema.triggers WHERE trigger_schema='momo_sms_db' ORDER BY event_object_table, trigger_name;

-- 03 column comments of transactions (figure 03)
SELECT column_name, column_type, is_nullable AS nullable, column_comment FROM information_schema.columns WHERE table_schema='momo_sms_db' AND table_name='transactions' ORDER BY ordinal_position;

-- 04 constraints (figure 04)
SELECT constraint_name, constraint_type, table_name FROM information_schema.table_constraints WHERE table_schema='momo_sms_db' AND constraint_type IN ('FOREIGN KEY','UNIQUE','CHECK') ORDER BY FIELD(constraint_type,'FOREIGN KEY','UNIQUE','CHECK'), table_name, constraint_name;

-- 05 indexes (figure 05)
SELECT table_name, index_name, GROUP_CONCAT(column_name ORDER BY seq_in_index) AS columns_, IF(non_unique=0,'UNIQUE','') AS uniq FROM information_schema.statistics WHERE table_schema='momo_sms_db' AND index_name<>'PRIMARY' GROUP BY table_name, index_name, non_unique ORDER BY table_name, index_name;

