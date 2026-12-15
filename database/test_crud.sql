-- =============================================================================
--  database/test_crud.sql : CRUD tests for momo_sms_db

--        mysql -t --force -u root momo_sms_db < database/test_crud.sql
-- =============================================================================
USE momo_sms_db;

SELECT '=== CREATE 1: insert a new user through the idempotent procedure ===' AS test;
CALL sp_get_or_create_user('250788000099', 'Diane Ingabire', 'CUSTOMER', NULL, @new_user);
SELECT @new_user AS new_user_id;
CALL sp_get_or_create_user('250788000099', 'Diane Ingabire', 'CUSTOMER', NULL, @same_user);
SELECT @same_user AS same_id_returned_second_time;
SELECT user_id, phone_number, full_name, user_type, account_status FROM users WHERE user_id = @new_user;

SELECT '=== CREATE 2: insert raw SMS then record its transaction atomically ===' AS test;
INSERT INTO sms_messages (batch_id, protocol, address, sms_timestamp_ms, sms_datetime, sms_type, body, service_center, readable_date, contact_name, date_sent_ms, sub_id, message_class)
VALUES (3, 0, 'M-Money', 1718400000000, '2024-06-14 22:40:00', 1,
        'You have received 30000 RWF from Diane Ingabire (*********099) on your mobile money account at 2024-06-14 22:40:00. Message from sender: . Your new balance:95000 RWF. Financial Transaction Id: 66120130001.',
        '+250788110381', '14 Jun 2024 10:40:05 PM', '(Unknown)', 1718400000000, 6, 'TRANSACTION');
SET @sms = LAST_INSERT_ID();
CALL sp_record_transaction(@sms, '66120130001', NULL, 'TRANSFER_IN', @new_user, 1, 30000.00, 0.00, 95000.00,
                           'COMPLETED', '2024-06-14 22:40:00', 'Money Received: Diane Ingabire', @new_txn);
SELECT @new_txn AS new_transaction_id;
SELECT transaction_id, external_txn_id, amount, fee, total_debit, balance_after, status FROM transactions WHERE transaction_id = @new_txn;
SELECT sms_id, is_parsed, message_class FROM sms_messages WHERE sms_id = @sms;

SELECT '=== READ 1: latest 5 transactions with names and categories (JOIN view) ===' AS test;
SELECT transaction_id, txn_datetime, category_name, sender_name, receiver_name, amount, fee, status
  FROM v_transaction_details ORDER BY txn_datetime DESC LIMIT 5;

SELECT '=== READ 2: every transaction with its tags (M:N through the junction table) ===' AS test;
SELECT t.transaction_id, t.amount, GROUP_CONCAT(g.tag_name ORDER BY g.tag_name SEPARATOR ', ') AS tags
  FROM transactions t
  JOIN transaction_tags tt ON tt.transaction_id = t.transaction_id
  JOIN tags g ON g.tag_id = tt.tag_id
 GROUP BY t.transaction_id, t.amount ORDER BY t.transaction_id LIMIT 8;

SELECT '=== READ 3: stored procedure - statement for the wallet owner, 10-12 May 2024 ===' AS test;
CALL sp_user_statement('250788000001', '2024-05-10', '2024-05-12');

SELECT '=== UPDATE 1: annotate a transaction (allowed: description is not a financial field) ===' AS test;
UPDATE transactions SET description = 'Verified against receipt' WHERE transaction_id = 2;
SELECT transaction_id, description, updated_at FROM transactions WHERE transaction_id = 2;

SELECT '=== UPDATE 2: PENDING -> COMPLETED (legal status transition) ===' AS test;
CALL sp_record_transaction(NULL, NULL, NULL, 'AIRTIME', 1, 6, 500.00, 0.00, 94500.00, 'PENDING', '2024-06-14 22:45:00', 'Airtime Purchase: pending', @pending_txn);
SELECT transaction_id, status FROM transactions WHERE transaction_id = @pending_txn;
UPDATE transactions SET status = 'COMPLETED' WHERE transaction_id = @pending_txn;
SELECT transaction_id, status FROM transactions WHERE transaction_id = @pending_txn;

SELECT '=== UPDATE 3: reverse a completed transaction with the procedure ===' AS test;
CALL sp_reverse_transaction(4, 'Customer dispute #4471');
SELECT transaction_id, status, description FROM transactions WHERE transaction_id = 4;

SELECT '=== UPDATE 4: suspend a user ===' AS test;
UPDATE users SET account_status = 'SUSPENDED' WHERE phone_number = '250788000099';
SELECT user_id, full_name, account_status FROM users WHERE phone_number = '250788000099';

SELECT '=== DELETE 1: remove an unused tag (allowed - nothing references it) ===' AS test;
INSERT INTO tags (tag_name, description) VALUES ('TEMP_TEST', 'temporary');
DELETE FROM tags WHERE tag_name = 'TEMP_TEST';
SELECT COUNT(*) AS temp_tags_left FROM tags WHERE tag_name = 'TEMP_TEST';

SELECT '=== DELETE 2: soft delete a transaction (the supported way) ===' AS test;
CALL sp_soft_delete_transaction(@new_txn, 'Entered by mistake during testing');
SELECT transaction_id, is_deleted, deleted_at, delete_reason FROM transactions WHERE transaction_id = @new_txn;
SELECT COUNT(*) AS visible_in_view FROM v_transaction_details WHERE transaction_id = @new_txn;

SELECT '=== AUDIT: what the triggers recorded for the reversed transaction (4) and the new one ===' AS test;
SELECT audit_id, record_id, action,
       JSON_UNQUOTE(JSON_EXTRACT(old_values, '$.status'))  AS old_status,
       JSON_UNQUOTE(JSON_EXTRACT(new_values, '$.status'))  AS new_status,
       JSON_EXTRACT(new_values, '$.is_deleted')            AS is_deleted,
       changed_by
  FROM audit_trail
 WHERE record_id IN (4, @new_txn) ORDER BY audit_id;
