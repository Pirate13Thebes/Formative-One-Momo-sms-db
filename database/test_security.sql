-- =============================================================================
--  database/test_security.sql : proves every integrity / security rule fires.
--  Each statement below is EXPECTED TO FAIL. Run with --force so the script continues.
--    mysql -t --force -u root momo_sms_db < database/test_security.sql
-- =============================================================================
USE momo_sms_db;

SELECT 'CHECK-1  negative amount' AS rule;
INSERT INTO transactions (category_id, sender_id, receiver_id, amount, txn_datetime) VALUES (1, 2, 1, -500, '2024-06-14 10:00:00');

SELECT 'CHECK-2  sender equals receiver' AS rule;
INSERT INTO transactions (category_id, sender_id, receiver_id, amount, txn_datetime) VALUES (1, 1, 1, 500, '2024-05-20 10:00:00');

SELECT 'CHECK-3  unsupported currency' AS rule;
INSERT INTO transactions (category_id, sender_id, receiver_id, amount, currency, txn_datetime) VALUES (1, 2, 1, 500, 'XYZ', '2024-05-20 10:00:00');

SELECT 'CHECK-4  malformed phone number' AS rule;
INSERT INTO users (phone_number, full_name) VALUES ('07-ABC', 'Bad Phone');

SELECT 'UNIQUE-1  duplicate phone number' AS rule;
INSERT INTO users (phone_number, full_name) VALUES ('250788000001', 'Clone Of Alex');

SELECT 'UNIQUE-2  duplicate MoMo Financial Transaction Id' AS rule;
INSERT INTO transactions (external_txn_id, category_id, sender_id, receiver_id, amount, txn_datetime) VALUES ('76662021700', 1, 2, 1, 100, '2024-05-20 10:00:00');

SELECT 'UNIQUE-3  the same SMS loaded twice (body_hash)' AS rule;
INSERT INTO sms_messages (batch_id, address, sms_timestamp_ms, sms_datetime, body)
SELECT batch_id, address, sms_timestamp_ms, sms_datetime, body FROM sms_messages WHERE sms_id = 1;

SELECT 'UNIQUE-4  one SMS cannot create two transactions (1:1)' AS rule;
INSERT INTO transactions (sms_id, category_id, sender_id, receiver_id, amount, txn_datetime) VALUES (1, 1, 2, 1, 100, '2024-05-10 16:30:51');

SELECT 'FK-1  unknown sender' AS rule;
INSERT INTO transactions (category_id, sender_id, receiver_id, amount, txn_datetime) VALUES (1, 9999, 1, 100, '2024-05-20 10:00:00');

SELECT 'FK-2  cannot delete a user that has transactions' AS rule;
DELETE FROM users WHERE user_id = 2;

SELECT 'RULE-01  transaction dated in the future' AS rule;
INSERT INTO transactions (category_id, sender_id, receiver_id, amount, txn_datetime) VALUES (1, 2, 1, 100, '2099-01-01 00:00:00');

SELECT 'RULE-04  change the amount of a settled transaction' AS rule;
UPDATE transactions SET amount = 999999 WHERE transaction_id = 1;

SELECT 'RULE-05  illegal status transition (FAILED -> COMPLETED)' AS rule;
CALL sp_record_transaction(NULL, NULL, NULL, 'TRANSFER_OUT', 1, 2, 2000.00, 20.00, 1000.00, 'FAILED', '2024-06-14 12:00:00', 'failed transfer', @failed_txn);
UPDATE transactions SET status = 'COMPLETED' WHERE transaction_id = @failed_txn;

SELECT 'RULE-06  restore a soft-deleted transaction' AS rule;
CALL sp_record_transaction(NULL, NULL, NULL, 'AIRTIME', 1, 6, 300.00, 0.00, 700.00, 'COMPLETED', '2024-06-14 12:30:00', 'to be deleted', @del_txn);
CALL sp_soft_delete_transaction(@del_txn, 'test');
UPDATE transactions SET is_deleted = 0, deleted_at = NULL WHERE transaction_id = @del_txn;

SELECT 'RULE-07  hard delete a transaction' AS rule;
DELETE FROM transactions WHERE transaction_id = 1;

SELECT 'RULE-08  tamper with the audit trail' AS rule;
DELETE FROM audit_trail;

SELECT 'RULE-09  rewrite the system log' AS rule;
UPDATE system_logs SET message = 'nothing to see here';

SELECT 'RULE-10  edit the text of a raw SMS' AS rule;
UPDATE sms_messages SET body = 'edited' WHERE sms_id = 1;

SELECT 'ATOMIC  procedure with an unknown category rolls back and logs an ERROR' AS rule;
CALL sp_record_transaction(NULL, NULL, NULL, 'NO_SUCH_CAT', 2, 1, 100, 0, 100, 'COMPLETED', '2024-06-14 10:00:00', 'x', @never);
SELECT log_level, event_type, message FROM system_logs WHERE event_type = 'TXN_INSERT_FAILED' ORDER BY log_id DESC LIMIT 1;
