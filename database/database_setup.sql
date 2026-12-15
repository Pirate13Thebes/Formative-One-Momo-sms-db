-- =============================================================================
--  MoMo SMS Data Processing System  -  Database Setup Script
--  File    : database/database_setup.sql
--  Target  : MySQL 8.0.16+ (CHECK constraints enforced); also tested on MariaDB 10.11
--  Engine  : InnoDB, utf8mb4
--  WARNING : Section 0 DROPS and re-creates the database `momo_sms_db`.
--
--  Sections
--    0. Database creation
--    1. DDL  - tables, constraints, indexes, column comments
--    2. Programmability - function, triggers, procedures, views
--    3. DML  - sample data (5+ rows in every main table)
--    4. Security - least-privilege database accounts
--  Sample data is fictional. Names and phone numbers are made up.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 0. DATABASE
-- ---------------------------------------------------------------------------
DROP DATABASE IF EXISTS momo_sms_db;
CREATE DATABASE momo_sms_db
  CHARACTER SET utf8mb4
  COLLATE utf8mb4_unicode_ci;
USE momo_sms_db;

-- ---------------------------------------------------------------------------
-- 1. DDL
-- ---------------------------------------------------------------------------

-- 1.1 import_batches : one row per XML file import run (parent of raw SMS + logs)
CREATE TABLE import_batches (
  batch_id           INT UNSIGNED  NOT NULL AUTO_INCREMENT COMMENT 'PK - surrogate key of the import run',
  source_file        VARCHAR(255)  NOT NULL                COMMENT 'Name of the XML export that was imported',
  file_sha256        CHAR(64)      NULL                    COMMENT 'SHA-256 checksum of the file (detects re-imports)',
  started_at         DATETIME      NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT 'When the import started',
  finished_at        DATETIME      NULL                    COMMENT 'When the import ended (NULL while running)',
  total_records      INT UNSIGNED  NOT NULL DEFAULT 0      COMMENT 'Number of <sms> elements found in the file',
  parsed_ok          INT UNSIGNED  NOT NULL DEFAULT 0      COMMENT 'Messages successfully turned into transactions',
  parsed_failed      INT UNSIGNED  NOT NULL DEFAULT 0      COMMENT 'Messages that could not be classified or parsed',
  skipped_non_financial INT UNSIGNED NOT NULL DEFAULT 0   COMMENT 'OTP and information-only messages: stored as evidence but not turned into transactions',
  duplicates_skipped INT UNSIGNED  NOT NULL DEFAULT 0      COMMENT 'Messages rejected because body_hash already exists',
  status             ENUM('RUNNING','COMPLETED','FAILED') NOT NULL DEFAULT 'RUNNING' COMMENT 'Lifecycle state of the import',
  backup_set         CHAR(36)      NULL                    COMMENT 'XML root attribute backup_set (UUID of the phone backup)',
  backup_date_ms     BIGINT UNSIGNED NULL                  COMMENT 'XML root attribute backup_date (epoch milliseconds)',
  declared_count     INT UNSIGNED  NULL                    COMMENT 'XML root attribute count: messages the backup claims to hold (may exceed the file received)',
  PRIMARY KEY (batch_id),
  KEY idx_batches_status_started (status, started_at),
  KEY idx_batches_checksum (file_sha256),
  KEY idx_batches_backup (backup_set),
  CONSTRAINT chk_batch_counts CHECK (parsed_ok + parsed_failed + duplicates_skipped + skipped_non_financial <= total_records),
  CONSTRAINT chk_batch_times  CHECK (finished_at IS NULL OR finished_at >= started_at)
) ENGINE=InnoDB COMMENT='Each run of the XML import pipeline';

-- 1.2 users : every party that can send or receive money
CREATE TABLE users (
  user_id        INT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT 'PK - surrogate key',
  phone_number   VARCHAR(15)  NULL     COMMENT 'MSISDN in international format, digits only (e.g. 250788000001). NULL for businesses without a number',
  full_name      VARCHAR(120) NOT NULL COMMENT 'Display name as it appears in the SMS',
  user_type      ENUM('CUSTOMER','AGENT','MERCHANT','BANK','SYSTEM') NOT NULL DEFAULT 'CUSTOMER' COMMENT 'Role of the party in the MoMo ecosystem',
  momo_code      VARCHAR(20)  NULL     COMMENT 'Merchant / till code printed in payment SMS (e.g. 12845); for the wallet owner: the MoMo account number',
  account_status ENUM('ACTIVE','SUSPENDED','CLOSED') NOT NULL DEFAULT 'ACTIVE' COMMENT 'Account state',
  created_at     DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT 'Row creation time',
  updated_at     DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT 'Last modification time',
  identity_key   VARCHAR(170) AS (CONCAT(user_type, '|', COALESCE(phone_number, ''), '|', COALESCE(momo_code, ''), '|', full_name)) STORED
                 COMMENT 'Generated natural key. UNIQUE: the same party can never be stored twice, while the same name with a different till code is a different merchant',
  PRIMARY KEY (user_id),
  UNIQUE KEY uq_users_phone (phone_number),
  UNIQUE KEY uq_users_identity (identity_key),
  KEY idx_users_momo_code (momo_code),
  KEY idx_users_name (full_name),
  KEY idx_users_type_status (user_type, account_status),
  CONSTRAINT chk_users_phone_format CHECK (phone_number IS NULL OR phone_number REGEXP '^[0-9]{9,15}$'),
  CONSTRAINT chk_users_name_not_blank CHECK (CHAR_LENGTH(TRIM(full_name)) > 0)
) ENGINE=InnoDB COMMENT='Customers, agents, merchants, banks and system billers';

-- 1.3 transaction_categories : lookup with optional parent (self-referencing hierarchy)
CREATE TABLE transaction_categories (
  category_id        SMALLINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT 'PK - surrogate key',
  parent_category_id SMALLINT UNSIGNED NULL     COMMENT 'FK -> transaction_categories.category_id (NULL for top level)',
  category_code      VARCHAR(30)  NOT NULL      COMMENT 'Stable machine-readable code used by the parser (e.g. AIRTIME)',
  category_name      VARCHAR(80)  NOT NULL      COMMENT 'Human readable name',
  description        VARCHAR(255) NULL          COMMENT 'What kind of SMS / operation this category covers',
  direction          ENUM('IN','OUT') NOT NULL  COMMENT 'Money direction relative to the wallet owner',
  fee_applicable     TINYINT(1)   NOT NULL DEFAULT 0 COMMENT '1 if this kind of operation can carry a fee',
  is_active          TINYINT(1)   NOT NULL DEFAULT 1 COMMENT '0 hides the category without deleting history',
  PRIMARY KEY (category_id),
  UNIQUE KEY uq_category_code (category_code),
  UNIQUE KEY uq_category_name (category_name),
  KEY idx_category_parent (parent_category_id),
  CONSTRAINT fk_category_parent FOREIGN KEY (parent_category_id)
    REFERENCES transaction_categories (category_id) ON UPDATE CASCADE,
  CONSTRAINT chk_category_code_format CHECK (category_code REGEXP '^[A-Z][A-Z0-9_]+$'),
  CONSTRAINT chk_category_flags CHECK (fee_applicable IN (0,1) AND is_active IN (0,1))
) ENGINE=InnoDB COMMENT='Payment / transfer types (hierarchical)';

-- 1.4 sms_messages : raw <sms> elements kept for traceability
CREATE TABLE sms_messages (
  sms_id           BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT 'PK - surrogate key',
  batch_id         INT UNSIGNED    NOT NULL COMMENT 'FK -> import_batches.batch_id (which import loaded it)',
  protocol         TINYINT         NOT NULL DEFAULT 0 COMMENT 'XML attribute protocol',
  address          VARCHAR(30)     NOT NULL COMMENT 'XML attribute address (sender id, e.g. M-Money)',
  sms_timestamp_ms BIGINT UNSIGNED NOT NULL COMMENT 'XML attribute date: epoch milliseconds',
  sms_datetime     DATETIME        NOT NULL COMMENT 'sms_timestamp_ms converted to local date-time',
  sms_type         TINYINT         NOT NULL DEFAULT 1 COMMENT 'XML attribute type (1 = received)',
  body             TEXT            NOT NULL COMMENT 'XML attribute body: the full SMS text',
  service_center   VARCHAR(30)     NULL     COMMENT 'XML attribute service_center',
  readable_date    VARCHAR(40)     NULL     COMMENT 'XML attribute readable_date (as exported)',
  contact_name     VARCHAR(80)     NULL     COMMENT 'XML attribute contact_name',
  date_sent_ms     BIGINT UNSIGNED NULL     COMMENT 'XML attribute date_sent: epoch milliseconds when the operator sent the SMS',
  sub_id           TINYINT         NULL     COMMENT 'XML attribute sub_id: SIM subscription the SMS arrived on',
  message_class    ENUM('TRANSACTION','OTP','NOTIFICATION','UNKNOWN') NOT NULL DEFAULT 'UNKNOWN' COMMENT 'Result of classification: financial transaction, one-time password, information-only notice, or unrecognised',
  is_redacted      TINYINT(1)      NOT NULL DEFAULT 0 COMMENT '1 if secrets (OTP, electricity token) were masked in body before storage',
  body_hash        CHAR(64) AS (SHA2(CONCAT(address,'|',sms_timestamp_ms,'|',body),256)) STORED
                   COMMENT 'Generated SHA-256 fingerprint; UNIQUE so the same SMS can never be loaded twice',
  is_parsed        TINYINT(1)      NOT NULL DEFAULT 0 COMMENT '1 once a transaction was extracted from this SMS',
  PRIMARY KEY (sms_id),
  UNIQUE KEY uq_sms_body_hash (body_hash),
  KEY idx_sms_batch (batch_id),
  KEY idx_sms_datetime (sms_datetime),
  KEY idx_sms_address (address),
  KEY idx_sms_class (message_class),
  FULLTEXT KEY ftx_sms_body (body),
  CONSTRAINT fk_sms_batch FOREIGN KEY (batch_id) REFERENCES import_batches (batch_id),
  CONSTRAINT chk_sms_timestamp CHECK (sms_timestamp_ms > 0),
  CONSTRAINT chk_sms_body_not_blank CHECK (CHAR_LENGTH(body) > 0)
) ENGINE=InnoDB COMMENT='Raw SMS records exactly as exported in the XML';

-- 1.5 transactions : the core fact table
CREATE TABLE transactions (
  transaction_id  BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT 'PK - surrogate key',
  external_txn_id VARCHAR(30)     NULL COMMENT 'Financial Transaction Id / TxId printed by MoMo (NULL when the SMS has none, e.g. mobile transfers)',
  external_ref    VARCHAR(80)     NULL COMMENT 'External Transaction Id supplied by a third-party biller (SMS family *164*)',
  sms_id          BIGINT UNSIGNED NULL COMMENT 'FK -> sms_messages.sms_id (1:1 - one SMS produces at most one transaction)',
  category_id     SMALLINT UNSIGNED NOT NULL COMMENT 'FK -> transaction_categories.category_id',
  sender_id       INT UNSIGNED    NOT NULL COMMENT 'FK -> users.user_id (who the money came from)',
  receiver_id     INT UNSIGNED    NOT NULL COMMENT 'FK -> users.user_id (who the money went to)',
  amount          DECIMAL(14,2)   NOT NULL COMMENT 'Transaction amount, always positive',
  fee             DECIMAL(12,2)   NOT NULL DEFAULT 0.00 COMMENT 'Fee charged to the wallet owner',
  total_debit     DECIMAL(15,2) AS (amount + fee) STORED COMMENT 'Generated: amount + fee',
  balance_after   DECIMAL(14,2)   NULL COMMENT 'Wallet balance reported in the SMS after the transaction',
  currency        CHAR(3)         NOT NULL DEFAULT 'RWF' COMMENT 'ISO-4217 currency code',
  status          ENUM('PENDING','COMPLETED','FAILED','REVERSED') NOT NULL DEFAULT 'COMPLETED' COMMENT 'Processing state',
  txn_datetime    DATETIME        NOT NULL COMMENT 'Moment the transaction happened (from the SMS text)',
  description     VARCHAR(255)    NULL COMMENT 'Short free-text note',
  is_deleted      TINYINT(1)      NOT NULL DEFAULT 0 COMMENT 'Soft-delete flag (hard deletes are blocked by trigger)',
  deleted_at      DATETIME        NULL COMMENT 'When the row was soft-deleted',
  delete_reason   VARCHAR(255)    NULL COMMENT 'Why the row was soft-deleted',
  created_at      DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT 'Row creation time',
  updated_at      DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT 'Last modification time',
  PRIMARY KEY (transaction_id),
  UNIQUE KEY uq_txn_external_id (external_txn_id),
  UNIQUE KEY uq_txn_sms (sms_id),
  KEY idx_txn_datetime (txn_datetime),
  KEY idx_txn_category_date (category_id, txn_datetime),
  KEY idx_txn_sender (sender_id, txn_datetime),
  KEY idx_txn_receiver (receiver_id, txn_datetime),
  KEY idx_txn_status (status),
  KEY idx_txn_amount (amount),
  CONSTRAINT fk_txn_sms      FOREIGN KEY (sms_id)      REFERENCES sms_messages (sms_id),
  CONSTRAINT fk_txn_category FOREIGN KEY (category_id) REFERENCES transaction_categories (category_id) ON UPDATE CASCADE,
  CONSTRAINT fk_txn_sender   FOREIGN KEY (sender_id)   REFERENCES users (user_id),
  CONSTRAINT fk_txn_receiver FOREIGN KEY (receiver_id) REFERENCES users (user_id),
  CONSTRAINT chk_txn_amount_positive CHECK (amount > 0),
  CONSTRAINT chk_txn_fee_nonneg      CHECK (fee >= 0),
  CONSTRAINT chk_txn_balance_nonneg  CHECK (balance_after IS NULL OR balance_after >= 0),
  CONSTRAINT chk_txn_currency        CHECK (currency IN ('RWF','USD','EUR','KES','UGX','TZS')),
  CONSTRAINT chk_txn_parties_differ  CHECK (sender_id <> receiver_id),
  CONSTRAINT chk_txn_softdelete      CHECK ((is_deleted = 0 AND deleted_at IS NULL) OR (is_deleted = 1 AND deleted_at IS NOT NULL))
) ENGINE=InnoDB COMMENT='Parsed mobile money transactions';

-- 1.6 tags : free-form labels (the "other side" of the M:N relationship)
CREATE TABLE tags (
  tag_id      SMALLINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT 'PK - surrogate key',
  tag_name    VARCHAR(40)  NOT NULL COMMENT 'Label, upper-case (e.g. HIGH_VALUE)',
  description VARCHAR(255) NULL     COMMENT 'Meaning of the tag',
  created_at  DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT 'Row creation time',
  PRIMARY KEY (tag_id),
  UNIQUE KEY uq_tag_name (tag_name),
  CONSTRAINT chk_tag_name_format CHECK (tag_name REGEXP '^[A-Z][A-Z0-9_]+$')
) ENGINE=InnoDB COMMENT='Labels attached to transactions';

-- 1.7 transaction_tags : JUNCTION table resolving transactions M:N tags
CREATE TABLE transaction_tags (
  transaction_id BIGINT UNSIGNED   NOT NULL COMMENT 'PK part 1 / FK -> transactions.transaction_id',
  tag_id         SMALLINT UNSIGNED NOT NULL COMMENT 'PK part 2 / FK -> tags.tag_id',
  tagged_by      VARCHAR(100)      NOT NULL DEFAULT 'system' COMMENT 'Who or what applied the tag',
  tagged_at      DATETIME          NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT 'When the tag was applied',
  PRIMARY KEY (transaction_id, tag_id),
  KEY idx_tt_tag (tag_id),
  CONSTRAINT fk_tt_txn FOREIGN KEY (transaction_id) REFERENCES transactions (transaction_id),
  CONSTRAINT fk_tt_tag FOREIGN KEY (tag_id) REFERENCES tags (tag_id) ON DELETE CASCADE
) ENGINE=InnoDB COMMENT='Junction: many transactions <-> many tags';

-- 1.8 system_logs : data-processing log (append-only, enforced by triggers)
CREATE TABLE system_logs (
  log_id         BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT 'PK - surrogate key',
  batch_id       INT UNSIGNED    NULL COMMENT 'FK -> import_batches.batch_id (optional context)',
  sms_id         BIGINT UNSIGNED NULL COMMENT 'FK -> sms_messages.sms_id (optional context)',
  transaction_id BIGINT UNSIGNED NULL COMMENT 'FK -> transactions.transaction_id (optional context)',
  log_level      ENUM('DEBUG','INFO','WARNING','ERROR','CRITICAL') NOT NULL DEFAULT 'INFO' COMMENT 'Severity',
  event_type     VARCHAR(50)     NOT NULL COMMENT 'Machine-readable event (e.g. IMPORT_STARTED, PARSE_FAILED)',
  message        VARCHAR(500)    NOT NULL COMMENT 'Human readable description',
  details        JSON            NULL COMMENT 'Structured extra context',
  created_at     DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT 'When the event was logged',
  PRIMARY KEY (log_id),
  KEY idx_logs_created (created_at),
  KEY idx_logs_level_event (log_level, event_type),
  KEY idx_logs_batch (batch_id),
  KEY idx_logs_txn (transaction_id),
  KEY idx_logs_sms (sms_id),
  CONSTRAINT fk_logs_batch FOREIGN KEY (batch_id)       REFERENCES import_batches (batch_id) ON DELETE SET NULL,
  CONSTRAINT fk_logs_sms   FOREIGN KEY (sms_id)         REFERENCES sms_messages (sms_id)     ON DELETE SET NULL,
  CONSTRAINT fk_logs_txn   FOREIGN KEY (transaction_id) REFERENCES transactions (transaction_id) ON DELETE SET NULL
) ENGINE=InnoDB COMMENT='Processing / pipeline event log';

-- 1.9 audit_trail : before/after images of changes to transactions (written by triggers)
CREATE TABLE audit_trail (
  audit_id    BIGINT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT 'PK - surrogate key',
  table_name  VARCHAR(64)     NOT NULL COMMENT 'Table that was changed',
  record_id   BIGINT UNSIGNED NOT NULL COMMENT 'Primary key of the changed row',
  action      ENUM('INSERT','UPDATE') NOT NULL COMMENT 'Kind of change',
  old_values  JSON            NULL COMMENT 'Row image before the change',
  new_values  JSON            NULL COMMENT 'Row image after the change',
  changed_by  VARCHAR(100)    NOT NULL COMMENT 'Database account that made the change',
  changed_at  DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT 'When the change happened',
  PRIMARY KEY (audit_id),
  KEY idx_audit_record (table_name, record_id),
  KEY idx_audit_changed_at (changed_at)
) ENGINE=InnoDB COMMENT='Tamper-evident change history (append-only)';

-- ---------------------------------------------------------------------------
-- 2. PROGRAMMABILITY  (business rules enforced inside the database)
-- ---------------------------------------------------------------------------
DELIMITER $$

-- 2.1 Function: mask a phone number for analysts (privacy by design)
CREATE FUNCTION fn_mask_phone(p_phone VARCHAR(15))
RETURNS VARCHAR(15)
DETERMINISTIC
BEGIN
  IF p_phone IS NULL THEN
    RETURN NULL;
  END IF;
  RETURN CONCAT(LEFT(p_phone, 5), '****', RIGHT(p_phone, 3));
END$$

-- 2.2 Trigger: validate every new transaction
CREATE TRIGGER trg_txn_bi BEFORE INSERT ON transactions
FOR EACH ROW
BEGIN
  IF NEW.txn_datetime > NOW() + INTERVAL 1 DAY THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'RULE-01: transaction date cannot be in the future';
  END IF;
  IF NEW.is_deleted = 1 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'RULE-02: a transaction cannot be inserted as deleted';
  END IF;
END$$

-- 2.3 Trigger: after insert -> audit row, log row, automatic HIGH_VALUE tag
CREATE TRIGGER trg_txn_ai AFTER INSERT ON transactions
FOR EACH ROW
BEGIN
  INSERT INTO audit_trail (table_name, record_id, action, old_values, new_values, changed_by)
  VALUES ('transactions', NEW.transaction_id, 'INSERT', NULL,
          JSON_OBJECT('category_id', NEW.category_id, 'sender_id', NEW.sender_id,
                      'receiver_id', NEW.receiver_id, 'amount', NEW.amount,
                      'fee', NEW.fee, 'status', NEW.status),
          CURRENT_USER());

  INSERT INTO system_logs (sms_id, transaction_id, log_level, event_type, message, details)
  VALUES (NEW.sms_id, NEW.transaction_id, 'INFO', 'TXN_CREATED',
          CONCAT('Transaction ', NEW.transaction_id, ' created (', NEW.amount, ' ', NEW.currency, ')'),
          JSON_OBJECT('status', NEW.status, 'external_txn_id', NEW.external_txn_id));

  -- RULE-03: amounts >= 100,000 RWF (about the 99th percentile of the real data) are tagged for review
  IF NEW.amount >= 100000 THEN
    INSERT IGNORE INTO transaction_tags (transaction_id, tag_id, tagged_by)
    SELECT NEW.transaction_id, tag_id, 'trigger:trg_txn_ai' FROM tags WHERE tag_name = 'HIGH_VALUE';
  END IF;
  IF NEW.fee > 0 THEN
    INSERT IGNORE INTO transaction_tags (transaction_id, tag_id, tagged_by)
    SELECT NEW.transaction_id, tag_id, 'trigger:trg_txn_ai' FROM tags WHERE tag_name = 'FEE_CHARGED';
  END IF;
END$$

-- 2.4 Trigger: money fields are immutable once a transaction is settled; status can only move forward
CREATE TRIGGER trg_txn_bu BEFORE UPDATE ON transactions
FOR EACH ROW
BEGIN
  IF OLD.status IN ('COMPLETED','REVERSED','FAILED') AND
     ( NEW.amount <> OLD.amount OR NEW.fee <> OLD.fee
       OR NEW.sender_id <> OLD.sender_id OR NEW.receiver_id <> OLD.receiver_id
       OR NEW.category_id <> OLD.category_id OR NEW.txn_datetime <> OLD.txn_datetime
       OR NOT (NEW.external_txn_id <=> OLD.external_txn_id) ) THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'RULE-04: financial fields of a settled transaction are immutable';
  END IF;

  IF NEW.status <> OLD.status THEN
    IF NOT ( (OLD.status = 'PENDING'   AND NEW.status IN ('COMPLETED','FAILED'))
          OR (OLD.status = 'COMPLETED' AND NEW.status = 'REVERSED') ) THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'RULE-05: illegal status transition';
    END IF;
  END IF;

  IF OLD.is_deleted = 1 AND NEW.is_deleted = 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'RULE-06: a soft-deleted transaction cannot be restored';
  END IF;
END$$

CREATE TRIGGER trg_txn_au AFTER UPDATE ON transactions
FOR EACH ROW
BEGIN
  INSERT INTO audit_trail (table_name, record_id, action, old_values, new_values, changed_by)
  VALUES ('transactions', NEW.transaction_id, 'UPDATE',
          JSON_OBJECT('status', OLD.status, 'is_deleted', OLD.is_deleted, 'description', OLD.description),
          JSON_OBJECT('status', NEW.status, 'is_deleted', NEW.is_deleted, 'description', NEW.description),
          CURRENT_USER());
  INSERT INTO system_logs (sms_id, transaction_id, log_level, event_type, message, details)
  VALUES (NEW.sms_id, NEW.transaction_id,
          IF(NEW.is_deleted = 1 AND OLD.is_deleted = 0, 'WARNING', 'INFO'),
          IF(NEW.is_deleted = 1 AND OLD.is_deleted = 0, 'TXN_SOFT_DELETED', 'TXN_UPDATED'),
          CONCAT('Transaction ', NEW.transaction_id, ' updated: ', OLD.status, ' -> ', NEW.status),
          JSON_OBJECT('old_status', OLD.status, 'new_status', NEW.status, 'reason', NEW.delete_reason));
END$$

-- 2.5 Trigger: hard deletes are forbidden (use soft delete)
CREATE TRIGGER trg_txn_bd BEFORE DELETE ON transactions
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'RULE-07: hard delete of transactions is disabled - use sp_soft_delete_transaction';
END$$

-- 2.6 Triggers: audit_trail and system_logs are append-only (tamper protection)
CREATE TRIGGER trg_audit_bu BEFORE UPDATE ON audit_trail FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'RULE-08: audit_trail is append-only';
END$$
CREATE TRIGGER trg_audit_bd BEFORE DELETE ON audit_trail FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'RULE-08: audit_trail is append-only';
END$$
CREATE TRIGGER trg_logs_bu BEFORE UPDATE ON system_logs FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'RULE-09: system_logs is append-only';
END$$
CREATE TRIGGER trg_logs_bd BEFORE DELETE ON system_logs FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'RULE-09: system_logs is append-only';
END$$

-- 2.7 Trigger: raw SMS are evidence, their text can never change
CREATE TRIGGER trg_sms_bu BEFORE UPDATE ON sms_messages FOR EACH ROW
BEGIN
  IF NEW.body <> OLD.body OR NEW.sms_timestamp_ms <> OLD.sms_timestamp_ms OR NEW.address <> OLD.address THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'RULE-10: raw SMS content is immutable';
  END IF;
END$$

-- 2.8 Procedure: find-or-create a party (idempotent upsert used by the ETL)
--     Identity rules learned from the real data:
--       * a phone number identifies a party;
--       * the SMS often shows only a name (phone masked) -> match a party of that type that has no phone yet, and
--         learn the phone later if it appears;
--       * one name can be paid under many different till codes -> (name, code) identifies a merchant.
CREATE PROCEDURE sp_get_or_create_user(
  IN  p_phone     VARCHAR(15),
  IN  p_name      VARCHAR(120),
  IN  p_type      VARCHAR(10),
  IN  p_momo_code VARCHAR(20),
  OUT p_user_id   INT UNSIGNED)
BEGIN
  SET p_user_id = NULL;
  IF p_phone IS NOT NULL THEN
    SELECT user_id INTO p_user_id FROM users WHERE phone_number = p_phone LIMIT 1;
  END IF;
  IF p_user_id IS NULL THEN
    SELECT user_id INTO p_user_id FROM users
     WHERE full_name = p_name AND user_type = p_type
       AND (momo_code <=> p_momo_code)
       AND (phone_number IS NULL OR p_phone IS NULL)
     ORDER BY user_id LIMIT 1;
    IF p_user_id IS NOT NULL AND p_phone IS NOT NULL THEN
      UPDATE users SET phone_number = p_phone WHERE user_id = p_user_id AND phone_number IS NULL;
    END IF;
  END IF;
  IF p_user_id IS NULL THEN
    INSERT INTO users (phone_number, full_name, user_type, momo_code)
    VALUES (p_phone, p_name, p_type, p_momo_code);
    SET p_user_id = LAST_INSERT_ID();
  END IF;
END$$

-- 2.9 Procedure: record a transaction atomically (validation + rollback + error logging)
CREATE PROCEDURE sp_record_transaction(
  IN  p_sms_id          BIGINT UNSIGNED,
  IN  p_external_txn_id VARCHAR(30),
  IN  p_external_ref    VARCHAR(80),
  IN  p_category_code   VARCHAR(30),
  IN  p_sender_id       INT UNSIGNED,
  IN  p_receiver_id     INT UNSIGNED,
  IN  p_amount          DECIMAL(14,2),
  IN  p_fee             DECIMAL(12,2),
  IN  p_balance_after   DECIMAL(14,2),
  IN  p_status          VARCHAR(10),
  IN  p_txn_datetime    DATETIME,
  IN  p_description     VARCHAR(255),
  OUT p_transaction_id  BIGINT UNSIGNED)
BEGIN
  DECLARE v_category_id SMALLINT UNSIGNED;
  DECLARE v_msg TEXT;

  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_msg = MESSAGE_TEXT;
    ROLLBACK;
    INSERT INTO system_logs (sms_id, log_level, event_type, message, details)
    VALUES (p_sms_id, 'ERROR', 'TXN_INSERT_FAILED', LEFT(v_msg, 500),
            JSON_OBJECT('category', p_category_code, 'amount', p_amount));
    RESIGNAL;
  END;

  SELECT category_id INTO v_category_id
    FROM transaction_categories WHERE category_code = p_category_code AND is_active = 1;
  IF v_category_id IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Unknown or inactive category code';
  END IF;

  START TRANSACTION;
    INSERT INTO transactions (external_txn_id, external_ref, sms_id, category_id, sender_id, receiver_id,
                              amount, fee, balance_after, status, txn_datetime, description)
    VALUES (p_external_txn_id, p_external_ref, p_sms_id, v_category_id, p_sender_id, p_receiver_id,
            p_amount, p_fee, p_balance_after, p_status, p_txn_datetime, p_description);
    SET p_transaction_id = LAST_INSERT_ID();
    IF p_sms_id IS NOT NULL THEN
      UPDATE sms_messages SET is_parsed = 1 WHERE sms_id = p_sms_id;
    END IF;
  COMMIT;
END$$

-- 2.10 Procedure: reverse a completed transaction
CREATE PROCEDURE sp_reverse_transaction(IN p_transaction_id BIGINT UNSIGNED, IN p_reason VARCHAR(255))
BEGIN
  UPDATE transactions
     SET status = 'REVERSED',
         description = CONCAT(COALESCE(description, ''), ' [REVERSED: ', p_reason, ']')
   WHERE transaction_id = p_transaction_id AND is_deleted = 0;
  IF ROW_COUNT() = 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Transaction not found or already deleted';
  END IF;
END$$

-- 2.11 Procedure: soft delete (the only supported way to remove a transaction)
CREATE PROCEDURE sp_soft_delete_transaction(IN p_transaction_id BIGINT UNSIGNED, IN p_reason VARCHAR(255))
BEGIN
  UPDATE transactions
     SET is_deleted = 1, deleted_at = NOW(), delete_reason = p_reason
   WHERE transaction_id = p_transaction_id AND is_deleted = 0;
  IF ROW_COUNT() = 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Transaction not found or already deleted';
  END IF;
END$$

-- 2.12 Procedure: statement for one phone number between two dates
CREATE PROCEDURE sp_user_statement(IN p_phone VARCHAR(15), IN p_from DATE, IN p_to DATE)
BEGIN
  SELECT t.transaction_id, t.txn_datetime, c.category_name, t.status,
         CASE WHEN s.phone_number = p_phone THEN 'DEBIT' ELSE 'CREDIT' END AS side,
         t.amount, t.fee, t.balance_after,
         CASE WHEN s.phone_number = p_phone THEN r.full_name ELSE s.full_name END AS counterparty
    FROM transactions t
    JOIN transaction_categories c ON c.category_id = t.category_id
    JOIN users s ON s.user_id = t.sender_id
    JOIN users r ON r.user_id = t.receiver_id
   WHERE t.is_deleted = 0
     AND (s.phone_number = p_phone OR r.phone_number = p_phone)
     AND t.txn_datetime >= p_from AND t.txn_datetime < p_to + INTERVAL 1 DAY
   ORDER BY t.txn_datetime;
END$$

DELIMITER ;

-- 2.13 Views -----------------------------------------------------------------

CREATE OR REPLACE SQL SECURITY DEFINER VIEW v_transaction_details AS
SELECT t.transaction_id, t.external_txn_id, t.external_ref, t.txn_datetime, c.category_code, c.category_name,
       c.direction, s.full_name AS sender_name, s.phone_number AS sender_phone,
       r.full_name AS receiver_name, r.phone_number AS receiver_phone,
       t.amount, t.fee, t.total_debit, t.balance_after, t.currency, t.status, t.description
  FROM transactions t
  JOIN transaction_categories c ON c.category_id = t.category_id
  JOIN users s ON s.user_id = t.sender_id
  JOIN users r ON r.user_id = t.receiver_id
 WHERE t.is_deleted = 0;

-- Privacy-safe view for analysts: masked phones, no names, no raw SMS
CREATE OR REPLACE SQL SECURITY DEFINER VIEW v_analyst_transactions AS
SELECT t.transaction_id, t.txn_datetime, c.category_name, c.direction,
       fn_mask_phone(s.phone_number) AS sender_masked, s.user_type AS sender_type,
       fn_mask_phone(r.phone_number) AS receiver_masked, r.user_type AS receiver_type,
       t.amount, t.fee, t.status
  FROM transactions t
  JOIN transaction_categories c ON c.category_id = t.category_id
  JOIN users s ON s.user_id = t.sender_id
  JOIN users r ON r.user_id = t.receiver_id
 WHERE t.is_deleted = 0;

CREATE OR REPLACE SQL SECURITY DEFINER VIEW v_category_summary AS
SELECT c.category_code, c.category_name, c.direction,
       COUNT(t.transaction_id) AS txn_count,
       COALESCE(SUM(t.amount), 0) AS total_amount,
       COALESCE(SUM(t.fee), 0) AS total_fees,
       ROUND(COALESCE(AVG(t.amount), 0), 2) AS avg_amount
  FROM transaction_categories c
  LEFT JOIN transactions t ON t.category_id = c.category_id AND t.is_deleted = 0 AND t.status = 'COMPLETED'
 GROUP BY c.category_id, c.category_code, c.category_name, c.direction;

CREATE OR REPLACE SQL SECURITY DEFINER VIEW v_monthly_cashflow AS
SELECT DATE_FORMAT(t.txn_datetime, '%Y-%m') AS month,
       SUM(CASE WHEN c.direction = 'IN'  THEN t.amount ELSE 0 END) AS money_in,
       SUM(CASE WHEN c.direction = 'OUT' THEN t.amount ELSE 0 END) AS money_out,
       SUM(t.fee) AS fees_paid,
       SUM(CASE WHEN c.direction = 'IN' THEN t.amount ELSE -(t.amount + t.fee) END) AS net_flow,
       COUNT(*) AS txn_count
  FROM transactions t
  JOIN transaction_categories c ON c.category_id = t.category_id
 WHERE t.is_deleted = 0 AND t.status = 'COMPLETED'
 GROUP BY DATE_FORMAT(t.txn_datetime, '%Y-%m');

CREATE OR REPLACE SQL SECURITY DEFINER VIEW v_user_activity AS
SELECT u.user_id, u.full_name, u.user_type,
       (SELECT COUNT(*) FROM transactions x
         WHERE x.sender_id = u.user_id AND x.is_deleted = 0) AS sent_count,
       (SELECT COALESCE(SUM(x.amount), 0) FROM transactions x
         WHERE x.sender_id = u.user_id AND x.is_deleted = 0 AND x.status = 'COMPLETED') AS total_sent,
       (SELECT COUNT(*) FROM transactions y
         WHERE y.receiver_id = u.user_id AND y.is_deleted = 0) AS received_count,
       (SELECT COALESCE(SUM(y.amount), 0) FROM transactions y
         WHERE y.receiver_id = u.user_id AND y.is_deleted = 0 AND y.status = 'COMPLETED') AS total_received
  FROM users u;

-- Whole transaction serialised as one nested JSON document (what an API would return)
CREATE OR REPLACE SQL SECURITY DEFINER VIEW v_transaction_json AS
SELECT t.transaction_id,
  JSON_OBJECT(
    'transaction_id', t.transaction_id,
    'external_txn_id', t.external_txn_id,
    'external_ref', t.external_ref,
    'txn_datetime', DATE_FORMAT(t.txn_datetime, '%Y-%m-%dT%H:%i:%s'),
    'status', t.status,
    'amount', JSON_OBJECT('value', t.amount, 'fee', t.fee, 'total_debit', t.total_debit, 'currency', t.currency),
    'balance_after', t.balance_after,
    'category', JSON_OBJECT('category_id', c.category_id, 'code', c.category_code,
                            'name', c.category_name, 'direction', c.direction),
    'sender', JSON_OBJECT('user_id', s.user_id, 'name', s.full_name, 'phone', s.phone_number, 'type', s.user_type),
    'receiver', JSON_OBJECT('user_id', r.user_id, 'name', r.full_name, 'phone', r.phone_number, 'type', r.user_type),
    'tags', COALESCE((SELECT JSON_ARRAYAGG(g.tag_name)
                        FROM transaction_tags tt JOIN tags g ON g.tag_id = tt.tag_id
                       WHERE tt.transaction_id = t.transaction_id), JSON_ARRAY()),
    'source_sms', IF(m.sms_id IS NULL, NULL,
                     JSON_OBJECT('sms_id', m.sms_id, 'address', m.address,
                                 'received_at', DATE_FORMAT(m.sms_datetime, '%Y-%m-%dT%H:%i:%s'),
                                 'body', m.body))
  ) AS transaction_json
  FROM transactions t
  JOIN transaction_categories c ON c.category_id = t.category_id
  JOIN users s ON s.user_id = t.sender_id
  JOIN users r ON r.user_id = t.receiver_id
  LEFT JOIN sms_messages m ON m.sms_id = t.sms_id
 WHERE t.is_deleted = 0;
-- ---------------------------------------------------------------------------
-- 3. DML : SAMPLE DATA
--    Source: a 40-message subset of the team's REAL MoMo export (etl/momo_sms_clean.xml) covering every
--    template family. OTP passwords and electricity tokens are masked, the account holder is a placeholder.
--    The ETL (etl/parse_and_load.py) later loads the whole export (1,691 messages); these 40 are rejected as duplicates.
-- ---------------------------------------------------------------------------

-- 3.1 transaction_categories (12 rows, parents first)
INSERT INTO transaction_categories (category_id, parent_category_id, category_code, category_name, description, direction, fee_applicable) VALUES
  (1, NULL, 'TRANSFER_IN', 'Money Received', 'You have received X RWF from <name> (*********nnn)', 'IN', 0),
  (2, NULL, 'TRANSFER_OUT', 'Transfer to Mobile Number', '*165*S* X RWF transferred to <name> (<phone>) from <account>', 'OUT', 1),
  (3, NULL, 'PAYMENT', 'Payments', 'Parent group of all payment types', 'OUT', 1),
  (4, 3, 'MERCHANT_PAY', 'Payment to Merchant Code', 'TxId: Your payment of X RWF to <name> <code> has been completed', 'OUT', 1),
  (5, 3, 'AIRTIME', 'Airtime Purchase', '*162*TxId*S* payment of X RWF to Airtime', 'OUT', 0),
  (6, 3, 'CASH_POWER', 'Cash Power (Electricity)', '*162*TxId*S* payment of X RWF to MTN Cash Power with token', 'OUT', 0),
  (7, 3, 'BUNDLES_PACKS', 'Bundles and Packs', '*162*TxId*S* payment of X RWF to Bundles and Packs', 'OUT', 0),
  (8, NULL, 'BANK_DEPOSIT', 'Cash / Bank Deposit', '*113*R* A bank deposit of X RWF has been added', 'IN', 0),
  (9, NULL, 'AGENT_WITHDRAWAL', 'Cash Withdrawal at Agent', 'You <name> have via agent: <agent>, withdrawn X RWF', 'OUT', 1),
  (10, NULL, 'THIRD_PARTY_DEBIT', 'Debit by Third-Party Service', '*164*S* A transaction of X RWF by <company> on your MOMO account', 'OUT', 1),
  (11, 3, 'BILL_PAYMENT', 'Other Bill Payment', '*162*TxId*S* payment of X RWF to any other biller (water, international payment, ...)', 'OUT', 1),
  (12, NULL, 'REVERSAL', 'Reversal (refund)', '*143*S* Your transaction to <name> with X RWF has been reversed', 'IN', 0);

-- 3.2 users (21 rows; ids follow first appearance in the messages)
INSERT INTO users (user_id, phone_number, full_name, user_type, momo_code) VALUES
  (1, '250788000001', 'Account Holder', 'CUSTOMER', '36521838'),
  (2, NULL, 'Jane Smith', 'CUSTOMER', NULL),
  (3, NULL, 'Jane Smith', 'MERCHANT', '12845'),
  (4, NULL, 'Samuel Carter', 'MERCHANT', '95464'),
  (5, '250795963036', 'Cash Deposit Agent 250795963036', 'AGENT', NULL),
  (6, NULL, 'Samuel Carter', 'MERCHANT', '14965'),
  (7, '250791666666', 'Samuel Carter', 'CUSTOMER', NULL),
  (8, '250790777777', 'Samuel Carter', 'CUSTOMER', NULL),
  (9, NULL, 'MTN Airtime', 'SYSTEM', NULL),
  (10, NULL, 'Jane Smith', 'MERCHANT', '59543'),
  (11, NULL, 'Alex Doe', 'MERCHANT', '43810'),
  (12, NULL, 'Robert Brown', 'MERCHANT', '41193'),
  (13, NULL, 'Linda Green', 'MERCHANT', '75028'),
  (14, '250788999999', 'Samuel Carter', 'CUSTOMER', NULL),
  (15, NULL, 'DIRECT PAYMENT LTD', 'MERCHANT', NULL),
  (16, NULL, 'Linda Green', 'MERCHANT', '14166'),
  (17, NULL, 'Linda Green', 'CUSTOMER', NULL),
  (18, NULL, 'MTN Cash Power', 'SYSTEM', NULL),
  (19, NULL, 'INFORMATION TECHNOLOGY ENGINEERING CONSTRUCTION ITEC Ltd', 'MERCHANT', NULL),
  (20, NULL, 'Alex Doe', 'CUSTOMER', NULL),
  (21, NULL, 'MTN Bundles and Packs', 'SYSTEM', NULL);

-- 3.3 tags (9 rows)
INSERT INTO tags (tag_name, description) VALUES
  ('HIGH_VALUE', 'Amount >= 100,000 RWF - applied automatically by trigger'),
  ('FEE_CHARGED', 'A fee was charged - applied automatically by trigger'),
  ('BILL_PAYMENT', 'Airtime, electricity, bundles'),
  ('CASH_OUT', 'Money converted to physical cash'),
  ('CASH_IN', 'Cash deposited into the wallet'),
  ('THIRD_PARTY', 'Debit initiated by an external company'),
  ('REVIEWED', 'Checked by an analyst'),
  ('SUSPICIOUS', 'Flagged for investigation'),
  ('RECURRING', 'Same counterparty and amount seen three or more times in the full export');

-- 3.4 import_batches (5 rows: 3 imports of the sample, 1 duplicate re-import, 1 failed import)
INSERT INTO import_batches (batch_id, source_file, file_sha256, started_at, finished_at, total_records, parsed_ok, parsed_failed, duplicates_skipped, skipped_non_financial, status, backup_set, backup_date_ms, declared_count) VALUES
  (1, 'momo_sms_clean_part1.xml', SHA2('part1', 256), '2024-06-11 10:00:00', '2024-06-11 10:00:03', 14, 14, 0, 0, 0, 'COMPLETED', '3af074dd-adfc-49ab-bb55-c3fd98e6146f', 1737023646162, 1693),
  (2, 'momo_sms_clean_part2.xml', SHA2('part2', 256), '2024-06-12 10:00:00', '2024-06-12 10:00:04', 13, 12, 0, 0, 1, 'COMPLETED', '3af074dd-adfc-49ab-bb55-c3fd98e6146f', 1737023646162, 1693),
  (3, 'momo_sms_clean_part3.xml', SHA2('part3', 256), '2024-06-13 10:00:00', '2024-06-13 10:00:05', 13, 11, 0, 0, 2, 'COMPLETED', '3af074dd-adfc-49ab-bb55-c3fd98e6146f', 1737023646162, 1693),
  (4, 'momo_sms_clean_part1.xml', SHA2('part1', 256), '2024-06-20 08:00:00', '2024-06-20 08:00:02', 14, 0, 0, 14, 0, 'COMPLETED', '3af074dd-adfc-49ab-bb55-c3fd98e6146f', 1737023646162, 1693),
  (5, 'corrupted_export.xml', NULL, '2024-06-21 08:00:00', '2024-06-21 08:00:01', 0, 0, 0, 0, 0, 'FAILED', NULL, NULL, NULL);

-- 3.5 sms_messages (40 rows; body_hash is generated by the database)
INSERT INTO sms_messages (sms_id, batch_id, protocol, address, sms_timestamp_ms, sms_datetime, sms_type, body, service_center, readable_date, contact_name, date_sent_ms, sub_id, message_class, is_redacted, is_parsed) VALUES
  (1, 1, 0, 'M-Money', 1715351458724, '2024-05-10 16:30:58', 1, 'You have received 2000 RWF from Jane Smith (*********013) on your mobile money account at 2024-05-10 16:30:51. Message from sender: . Your new balance:2000 RWF. Financial Transaction Id: 76662021700.', '+250788110381', '10 May 2024 4:30:58 PM', '(Unknown)', 1715351451000, 6, 'TRANSACTION', 0, 0),
  (2, 1, 0, 'M-Money', 1715351506754, '2024-05-10 16:31:46', 1, 'TxId: 73214484437. Your payment of 1,000 RWF to Jane Smith 12845 has been completed at 2024-05-10 16:31:39. Your new balance: 1,000 RWF. Fee was 0 RWF.Kanda*182*16# wiyandikishe muri poromosiyo ya BivaMoMotima, ugire amahirwe yo gutsindira ibihembo bishimishije.', '+250788110381', '10 May 2024 4:31:46 PM', '(Unknown)', 1715351498000, 6, 'TRANSACTION', 0, 0),
  (3, 1, 0, 'M-Money', 1715369560245, '2024-05-10 21:32:40', 1, 'TxId: 51732411227. Your payment of 600 RWF to Samuel Carter 95464 has been completed at 2024-05-10 21:32:32. Your new balance: 400 RWF. Fee was 0 RWF.Kanda*182*16# wiyandikishe muri poromosiyo ya BivaMoMotima, ugire amahirwe yo gutsindira ibihembo bishimishije.', '+250788110381', '10 May 2024 9:32:40 PM', '(Unknown)', 1715369552000, 6, 'TRANSACTION', 0, 0),
  (4, 1, 0, 'M-Money', 1715445936412, '2024-05-11 18:45:36', 1, '*113*R*A bank deposit of 40000 RWF has been added to your mobile money account at 2024-05-11 18:43:49. Your NEW BALANCE :40400 RWF. Cash Deposit::CASH::::0::250795963036.Thank you for using MTN MobileMoney.*EN#', '+250788110381', '11 May 2024 6:45:36 PM', '(Unknown)', 1715445829000, 6, 'TRANSACTION', 0, 0),
  (5, 1, 0, 'M-Money', 1715446129409, '2024-05-11 18:48:49', 1, 'TxId: 17818959211. Your payment of 2,000 RWF to Samuel Carter 14965 has been completed at 2024-05-11 18:48:42. Your new balance: 38,400 RWF. Fee was 0 RWF.Kanda*182*16# wiyandikishe muri poromosiyo ya BivaMoMotima, ugire amahirwe yo gutsindira ibihembo bishimishije.', '+250788110381', '11 May 2024 6:48:49 PM', '(Unknown)', 1715446122000, 6, 'TRANSACTION', 0, 0),
  (6, 1, 0, 'M-Money', 1715452495316, '2024-05-11 20:34:55', 1, '*165*S*10000 RWF transferred to Samuel Carter (250791666666) from 36521838 at 2024-05-11 20:34:47 . Fee was: 100 RWF. New balance: 28300 RWF. Kugura ama inite cg interineti kuri MoMo, Kanda *182*2*1# .*EN#', '+250788110381', '11 May 2024 8:34:55 PM', '(Unknown)', 1715452487000, 6, 'TRANSACTION', 0, 0),
  (7, 1, 0, 'M-Money', 1715478460264, '2024-05-12 03:47:40', 1, '*165*S*1000 RWF transferred to Samuel Carter (250790777777) from 36521838 at 2024-05-12 03:47:33 . Fee was: 20 RWF. New balance: 27280 RWF. Kugura ama inite cg interineti kuri MoMo, Kanda *182*2*1# .*EN#', '+250788110381', '12 May 2024 3:47:40 AM', '(Unknown)', 1715478453000, 6, 'TRANSACTION', 0, 0),
  (8, 1, 0, 'M-Money', 1715506895734, '2024-05-12 11:41:35', 1, '*162*TxId:13913173274*S*Your payment of 2000 RWF to Airtime with token has been completed at 2024-05-12 11:41:28. Fee was 0 RWF. Your new balance: 25280 RWF . Message: - -. *EN#', '+250788110381', '12 May 2024 11:41:35 AM', '(Unknown)', 1715506888000, 6, 'TRANSACTION', 0, 0),
  (9, 1, 0, 'M-Money', 1715513180213, '2024-05-12 13:26:20', 1, 'TxId: 45434420466. Your payment of 10,900 RWF to Jane Smith 59543 has been completed at 2024-05-12 13:26:13. Your new balance: 14,380 RWF. Fee was 0 RWF.Kanda*182*16# wiyandikishe muri poromosiyo ya BivaMoMotima, ugire amahirwe yo gutsindira ibihembo bishimishije.', '+250788110381', '12 May 2024 1:26:20 PM', '(Unknown)', 1715513173000, 6, 'TRANSACTION', 0, 0),
  (10, 1, 0, 'M-Money', 1715513672603, '2024-05-12 13:34:32', 1, 'TxId: 82113964658. Your payment of 3,500 RWF to Alex Doe 43810 has been completed at 2024-05-12 13:34:25. Your new balance: 10,880 RWF. Fee was 0 RWF.Kanda*182*16# wiyandikishe muri poromosiyo ya BivaMoMotima, ugire amahirwe yo gutsindira ibihembo bishimishije.', '+250788110381', '12 May 2024 1:34:32 PM', '(Unknown)', 1715513665000, 6, 'TRANSACTION', 0, 0),
  (11, 1, 0, 'M-Money', 1715529514868, '2024-05-12 17:58:34', 1, 'TxId: 26614842768. Your payment of 1,000 RWF to Robert Brown 41193 has been completed at 2024-05-12 17:58:15. Your new balance: 9,880 RWF. Fee was 0 RWF.Kanda*182*16# wiyandikishe muri poromosiyo ya BivaMoMotima, ugire amahirwe yo gutsindira ibihembo bishimishije.', '+250788110381', '12 May 2024 5:58:34 PM', '(Unknown)', 1715529495000, 6, 'TRANSACTION', 0, 0),
  (12, 1, 0, 'M-Money', 1715530145794, '2024-05-12 18:09:05', 1, 'TxId: 70497610538. Your payment of 5,000 RWF to Linda Green 75028 has been completed at 2024-05-12 18:08:58. Your new balance: 4,880 RWF. Fee was 0 RWF.Kanda*182*16# wiyandikishe muri poromosiyo ya BivaMoMotima, ugire amahirwe yo gutsindira ibihembo bishimishije.', '+250788110381', '12 May 2024 6:09:05 PM', '(Unknown)', 1715530138000, 6, 'TRANSACTION', 0, 0),
  (13, 1, 0, 'M-Money', 1715534637884, '2024-05-12 19:23:57', 1, '*165*S*1700 RWF transferred to Samuel Carter (250788999999) from 36521838 at 2024-05-12 19:23:50 . Fee was: 100 RWF. New balance: 3080 RWF. Kugura ama inite cg interineti kuri MoMo, Kanda *182*2*1# .*EN#', '+250788110381', '12 May 2024 7:23:57 PM', '(Unknown)', 1715534630000, 6, 'TRANSACTION', 0, 0),
  (14, 1, 0, 'M-Money', 1715539777414, '2024-05-12 20:49:37', 1, '*165*S*2000 RWF transferred to Alex Doe (250791666666) from 36521838 at 2024-05-12 20:49:30 . Fee was: 100 RWF. New balance: 980 RWF. Kugura ama inite cg interineti kuri MoMo, Kanda *182*2*1# .*EN#', '+250788110381', '12 May 2024 8:49:37 PM', '(Unknown)', 1715539770000, 6, 'TRANSACTION', 0, 0),
  (15, 2, 0, 'M-Money', 1715670636886, '2024-05-14 09:10:36', 1, '*113*R*A bank deposit of 5000 RWF has been added to your mobile money account at 2024-05-14 09:10:29. Your NEW BALANCE :5980 RWF. Cash Deposit::CASH::::0::250795963036.Thank you for using MTN MobileMoney.*EN#', '+250788110381', '14 May 2024 9:10:36 AM', '(Unknown)', 1715670629000, 6, 'TRANSACTION', 0, 0),
  (16, 2, 0, 'M-Money', 1715670728878, '2024-05-14 09:12:08', 1, '*165*S*1800 RWF transferred to Robert Brown (250788999999) from 36521838 at 2024-05-14 09:11:32 . Fee was: 100 RWF. New balance: 4080 RWF. Kugura ama inite cg interineti kuri MoMo, Kanda *182*2*1# .*EN#', '+250788110381', '14 May 2024 9:12:08 AM', '(Unknown)', 1715670692000, 6, 'TRANSACTION', 0, 0),
  (17, 2, 0, 'M-Money', 1715671666981, '2024-05-14 09:27:46', 1, '*165*S*2500 RWF transferred to Jane Smith (250791666666) from 36521838 at 2024-05-14 09:27:40 . Fee was: 100 RWF. New balance: 1480 RWF. Kugura ama inite cg interineti kuri MoMo, Kanda *182*2*1# .*EN#', '+250788110381', '14 May 2024 9:27:46 AM', '(Unknown)', 1715671660000, 6, 'TRANSACTION', 0, 0),
  (18, 2, 0, 'M-Money', 1715688126444, '2024-05-14 14:02:06', 1, '*165*S*500 RWF transferred to Samuel Carter (250790777777) from 36521838 at 2024-05-14 14:01:57 . Fee was: 20 RWF. New balance: 960 RWF. Kugura ama inite cg interineti kuri MoMo, Kanda *182*2*1# .*EN#', '+250788110381', '14 May 2024 2:02:06 PM', '(Unknown)', 1715688117000, 6, 'TRANSACTION', 0, 0),
  (19, 2, 0, 'M-Money', 1715706395813, '2024-05-14 19:06:35', 1, '*113*R*A bank deposit of 5000 RWF has been added to your mobile money account at 2024-05-14 19:06:03. Your NEW BALANCE :5960 RWF. Cash Deposit::CASH::::0::250795963036.Thank you for using MTN MobileMoney.*EN#', '+250788110381', '14 May 2024 7:06:35 PM', '(Unknown)', 1715706363000, 6, 'TRANSACTION', 0, 0),
  (20, 2, 0, 'M-Money', 1715707284404, '2024-05-14 19:21:24', 1, '*165*S*1800 RWF transferred to Alex Doe (250791666666) from 36521838 at 2024-05-14 19:21:16 . Fee was: 100 RWF. New balance: 4060 RWF. Kugura ama inite cg interineti kuri MoMo, Kanda *182*2*1# .*EN#', '+250788110381', '14 May 2024 7:21:24 PM', '(Unknown)', 1715707276000, 6, 'TRANSACTION', 0, 0),
  (21, 2, 0, 'M-Money', 1715713115618, '2024-05-14 20:58:35', 1, 'You have received 25000 RWF from Samuel Carter (*********013) on your mobile money account at 2024-05-14 20:57:36. Message from sender: . Your new balance:29060 RWF. Financial Transaction Id: 43668074924.', '+250788110381', '14 May 2024 8:58:35 PM', '(Unknown)', 1715713057000, 6, 'TRANSACTION', 0, 0),
  (22, 2, 0, 'M-Money', 1715713269609, '2024-05-14 21:01:09', 1, '*164*S*Y''ello,A transaction of 25000 RWF by DIRECT PAYMENT LTD on your MOMO account was successfully completed at 2024-05-14 21:01:00. Message from debit receiver: . Your new balance:4060 RWF. Fee was 0 RWF. Financial Transaction Id: 13947831685. External Transaction Id: 47842929.*EN#', '+250788110381', '14 May 2024 9:01:09 PM', '(Unknown)', 1715713260000, 6, 'TRANSACTION', 0, 0),
  (23, 2, 0, 'M-Money', 1715714949344, '2024-05-14 21:29:09', 1, 'TxId: 24227321992. Your payment of 1,600 RWF to Linda Green 14166 has been completed at 2024-05-14 21:29:01. Your new balance: 2,460 RWF. Fee was 0 RWF.Kanda*182*16# wiyandikishe muri poromosiyo ya BivaMoMotima, ugire amahirwe yo gutsindira ibihembo bishimishije.', '+250788110381', '14 May 2024 9:29:09 PM', '(Unknown)', 1715714941000, 6, 'TRANSACTION', 0, 0),
  (24, 2, 0, 'M-Money', 1715757221112, '2024-05-15 09:13:41', 1, '*113*R*A bank deposit of 5000 RWF has been added to your mobile money account at 2024-05-15 09:13:09. Your NEW BALANCE :5460 RWF. Cash Deposit::CASH::::0::250795963036.Thank you for using MTN MobileMoney.*EN#', '+250788110381', '15 May 2024 9:13:41 AM', '(Unknown)', 1715757189000, 6, 'TRANSACTION', 0, 0),
  (25, 2, 0, 'M-Money', 1716076156818, '2024-05-19 01:49:16', 1, 'You have received 1400 RWF from Linda Green (*********704) on your mobile money account at 2024-05-19 01:49:09. Message from sender: . Your new balance:4590 RWF. Financial Transaction Id: 45738348638.', '+250788110381', '19 May 2024 1:49:16 AM', '(Unknown)', 1716076149000, 6, 'TRANSACTION', 0, 0),
  (26, 2, 0, 'M-Money', 1716682234219, '2024-05-26 02:10:34', 1, 'You Account Holder (*********036) have via agent: Agent Sophia (250790777777), withdrawn 20000 RWF from your mobile money account: 36521838 at 2024-05-26 02:10:27 and you can now collect your money in cash. Your new balance: 6400 RWF. Fee paid: 350 RWF. Message from agent: 1. Financial Transaction Id: 14098463509.', '+250788110381', '26 May 2024 2:10:34 AM', '(Unknown)', 1716682227000, 6, 'TRANSACTION', 0, 0),
  (27, 2, 0, 'M-Money', 1716722251279, '2024-05-26 13:17:31', 1, '<#> Dear Customer, your MTN MoMo application one-time password is :****.MTN MoMo does not recommend that you share or expose your one-time password with anyone. Be Vigilant. RdbS6eMOXvx N/RywfrtIZL>.', '+250788110381', '26 May 2024 1:17:31 PM', '(Unknown)', 1716722243000, 6, 'OTP', 0, 0),
  (28, 3, 0, 'M-Money', 1716722536056, '2024-05-26 13:22:16', 1, '<#> Dear Customer, your MTN MoMo application one-time password is :****.MTN MoMo does not recommend that you share or expose your one-time password with anyone. Be Vigilant. RdbS6eMOXvx N/RywfrtIZL>.', '+250788110381', '26 May 2024 1:22:16 PM', '(Unknown)', 1716722528000, 6, 'OTP', 0, 0),
  (29, 3, 0, 'M-Money', 1716723067339, '2024-05-26 13:31:07', 1, '*162*TxId:14103506143*S*Your payment of 4000 RWF to MTN Cash Power with token **** has been completed at 2024-05-26 13:31:00. Fee was 0 RWF. Your new balance: 800 RWF . Message: - -. *EN#', '+250788110381', '26 May 2024 1:31:07 PM', '(Unknown)', 1716723060000, 6, 'TRANSACTION', 0, 0),
  (30, 3, 0, 'M-Money', 1716828053775, '2024-05-27 18:40:53', 1, '*162*TxId:14121530824*S*Your payment of 2000 RWF to Airtime with token has been completed at 2024-05-27 18:40:46. Fee was 0 RWF. Your new balance: 150 RWF . Message: - -. *EN#', '+250788110381', '27 May 2024 6:40:53 PM', '(Unknown)', 1716828046000, 6, 'TRANSACTION', 0, 0),
  (31, 3, 0, 'M-Money', 1716984058997, '2024-05-29 14:00:58', 1, 'You have received 200 RWF from Linda Green (*********691) on your mobile money account at 2024-05-29 14:00:51. Message from sender: . Your new balance:1600 RWF. Financial Transaction Id: 90281203550.', '+250788110381', '29 May 2024 2:00:58 PM', '(Unknown)', 1716984051000, 6, 'TRANSACTION', 0, 0),
  (32, 3, 0, 'M-Money', 1717603429602, '2024-06-05 18:03:49', 1, '*113*R*A bank deposit of 200000 RWF has been added to your mobile money account at 2024-06-05 18:03:43. Your NEW BALANCE :200830 RWF. Cash Deposit::CASH::::0::250795963036.Thank you for using MTN MobileMoney.*EN#', '+250788110381', '5 Jun 2024 6:03:49 PM', '(Unknown)', 1717603423000, 6, 'TRANSACTION', 0, 0),
  (33, 3, 0, 'M-Money', 1717683548224, '2024-06-06 16:19:08', 1, '*164*S*Y''ello,A transaction of 600 RWF by INFORMATION TECHNOLOGY ENGINEERING CONSTRUCTION ITEC Ltd on your MOMO account was successfully completed at 2024-06-06 16:19:01. Message from debit receiver: ITEC Pay. Your new balance:230 RWF. Fee was 0 RWF. Financial Transaction Id: 14262449979. External Transaction Id: c5e8bfeb-33d8-4eb2-8d22-154e5ff5e310.*EN#', '+250788110381', '6 Jun 2024 4:19:08 PM', '(Unknown)', 1717683541000, 6, 'TRANSACTION', 0, 0),
  (34, 3, 0, 'M-Money', 1717691660356, '2024-06-06 18:34:20', 1, '*162*TxId:14264876273*S*Your payment of 2000 RWF to MTN Cash Power with token **** has been completed at 2024-06-06 18:34:13. Fee was 0 RWF. Your new balance: 830 RWF . Message: - -. *EN#', '+250788110381', '6 Jun 2024 6:34:20 PM', '(Unknown)', 1717691653000, 6, 'TRANSACTION', 0, 0),
  (35, 3, 0, 'M-Money', 1717769436722, '2024-06-07 16:10:36', 1, 'You have received 12000 RWF from Alex Doe (*********612) on your mobile money account at 2024-06-07 16:08:33. Message from sender: . Your new balance:17310 RWF. Financial Transaction Id: 41002852845.', '+250788110381', '7 Jun 2024 4:10:36 PM', '(Unknown)', 1717769313000, 6, 'TRANSACTION', 0, 0),
  (36, 3, 0, 'M-Money', 1717937937200, '2024-06-09 14:58:57', 1, '*162*TxId:14303889432*S*Your payment of 2000 RWF to Airtime with token has been completed at 2024-06-09 14:58:25. Fee was 0 RWF. Your new balance: 3350 RWF . Message: - -. *EN#', '+250788110381', '9 Jun 2024 2:58:57 PM', '(Unknown)', 1717937904000, 6, 'TRANSACTION', 0, 0),
  (37, 3, 0, 'M-Money', 1717941541415, '2024-06-09 15:59:01', 1, '*162*TxId:14304661948*S*Your payment of 1000 RWF to Airtime with token has been completed at 2024-06-09 15:58:28. Fee was 0 RWF. Your new balance: 2350 RWF . Message: - -. *EN#', '+250788110381', '9 Jun 2024 3:59:01 PM', '(Unknown)', 1717941508000, 6, 'TRANSACTION', 0, 0),
  (38, 3, 0, 'M-Money', 1718079978824, '2024-06-11 06:26:18', 1, 'Yello!Umaze kugura 2000Rwf(1GB)/30days igura 2,000 RWF', '+250788110381', '11 Jun 2024 6:26:18 AM', '(Unknown)', 1718079971000, 6, 'NOTIFICATION', 0, 0),
  (39, 3, 0, 'M-Money', 1718079981570, '2024-06-11 06:26:21', 1, '*162*TxId:14324965479*S*Your payment of 2000 RWF to Bundles and Packs with token has been completed at 2024-06-11 06:26:11. Fee was 0 RWF. Your new balance: 350 RWF . Message: - -. *EN#', '+250788110381', '11 Jun 2024 6:26:21 AM', '(Unknown)', 1718079971000, 6, 'TRANSACTION', 0, 0),
  (40, 3, 0, 'M-Money', 1718344336236, '2024-06-14 07:52:16', 1, '*164*S*Y''ello,A transaction of 25000 RWF by DIRECT PAYMENT LTD on your MOMO account was successfully completed at 2024-06-14 07:52:10. Message from debit receiver: . Your new balance:4750 RWF. Fee was 0 RWF. Financial Transaction Id: 14366722236. External Transaction Id: 48214394.*EN#', '+250788110381', '14 Jun 2024 7:52:16 AM', '(Unknown)', 1718344330000, 6, 'TRANSACTION', 0, 0);

-- 3.6 transactions (37 rows). Triggers add audit rows, log rows and automatic tags.
INSERT INTO transactions (transaction_id, external_txn_id, external_ref, sms_id, category_id, sender_id, receiver_id, amount, fee, balance_after, status, txn_datetime, description) VALUES
  (1, '76662021700', NULL, 1, 1, 2, 1, 2000.00, 0.00, 2000.00, 'COMPLETED', '2024-05-10 16:30:51', 'Money Received: Jane Smith'),
  (2, '73214484437', NULL, 2, 4, 1, 3, 1000.00, 0.00, 1000.00, 'COMPLETED', '2024-05-10 16:31:39', 'Payment to Merchant Code: Jane Smith'),
  (3, '51732411227', NULL, 3, 4, 1, 4, 600.00, 0.00, 400.00, 'COMPLETED', '2024-05-10 21:32:32', 'Payment to Merchant Code: Samuel Carter'),
  (4, NULL, NULL, 4, 8, 5, 1, 40000.00, 0.00, 40400.00, 'COMPLETED', '2024-05-11 18:43:49', 'Cash / Bank Deposit: Cash Deposit Agent 250795963036'),
  (5, '17818959211', NULL, 5, 4, 1, 6, 2000.00, 0.00, 38400.00, 'COMPLETED', '2024-05-11 18:48:42', 'Payment to Merchant Code: Samuel Carter'),
  (6, NULL, NULL, 6, 2, 1, 7, 10000.00, 100.00, 28300.00, 'COMPLETED', '2024-05-11 20:34:47', 'Transfer to Mobile Number: Samuel Carter'),
  (7, NULL, NULL, 7, 2, 1, 8, 1000.00, 20.00, 27280.00, 'COMPLETED', '2024-05-12 03:47:33', 'Transfer to Mobile Number: Samuel Carter'),
  (8, '13913173274', NULL, 8, 5, 1, 9, 2000.00, 0.00, 25280.00, 'COMPLETED', '2024-05-12 11:41:28', 'Airtime Purchase: MTN Airtime'),
  (9, '45434420466', NULL, 9, 4, 1, 10, 10900.00, 0.00, 14380.00, 'COMPLETED', '2024-05-12 13:26:13', 'Payment to Merchant Code: Jane Smith'),
  (10, '82113964658', NULL, 10, 4, 1, 11, 3500.00, 0.00, 10880.00, 'COMPLETED', '2024-05-12 13:34:25', 'Payment to Merchant Code: Alex Doe'),
  (11, '26614842768', NULL, 11, 4, 1, 12, 1000.00, 0.00, 9880.00, 'COMPLETED', '2024-05-12 17:58:15', 'Payment to Merchant Code: Robert Brown'),
  (12, '70497610538', NULL, 12, 4, 1, 13, 5000.00, 0.00, 4880.00, 'COMPLETED', '2024-05-12 18:08:58', 'Payment to Merchant Code: Linda Green'),
  (13, NULL, NULL, 13, 2, 1, 14, 1700.00, 100.00, 3080.00, 'COMPLETED', '2024-05-12 19:23:50', 'Transfer to Mobile Number: Samuel Carter'),
  (14, NULL, NULL, 14, 2, 1, 7, 2000.00, 100.00, 980.00, 'COMPLETED', '2024-05-12 20:49:30', 'Transfer to Mobile Number: Alex Doe'),
  (15, NULL, NULL, 15, 8, 5, 1, 5000.00, 0.00, 5980.00, 'COMPLETED', '2024-05-14 09:10:29', 'Cash / Bank Deposit: Cash Deposit Agent 250795963036'),
  (16, NULL, NULL, 16, 2, 1, 14, 1800.00, 100.00, 4080.00, 'COMPLETED', '2024-05-14 09:11:32', 'Transfer to Mobile Number: Robert Brown'),
  (17, NULL, NULL, 17, 2, 1, 7, 2500.00, 100.00, 1480.00, 'COMPLETED', '2024-05-14 09:27:40', 'Transfer to Mobile Number: Jane Smith'),
  (18, NULL, NULL, 18, 2, 1, 8, 500.00, 20.00, 960.00, 'COMPLETED', '2024-05-14 14:01:57', 'Transfer to Mobile Number: Samuel Carter'),
  (19, NULL, NULL, 19, 8, 5, 1, 5000.00, 0.00, 5960.00, 'COMPLETED', '2024-05-14 19:06:03', 'Cash / Bank Deposit: Cash Deposit Agent 250795963036'),
  (20, NULL, NULL, 20, 2, 1, 7, 1800.00, 100.00, 4060.00, 'COMPLETED', '2024-05-14 19:21:16', 'Transfer to Mobile Number: Alex Doe'),
  (21, '43668074924', NULL, 21, 1, 7, 1, 25000.00, 0.00, 29060.00, 'COMPLETED', '2024-05-14 20:57:36', 'Money Received: Samuel Carter'),
  (22, '13947831685', '47842929', 22, 10, 1, 15, 25000.00, 0.00, 4060.00, 'COMPLETED', '2024-05-14 21:01:00', 'Debit by Third-Party Service: DIRECT PAYMENT LTD'),
  (23, '24227321992', NULL, 23, 4, 1, 16, 1600.00, 0.00, 2460.00, 'COMPLETED', '2024-05-14 21:29:01', 'Payment to Merchant Code: Linda Green'),
  (24, NULL, NULL, 24, 8, 5, 1, 5000.00, 0.00, 5460.00, 'COMPLETED', '2024-05-15 09:13:09', 'Cash / Bank Deposit: Cash Deposit Agent 250795963036'),
  (25, '45738348638', NULL, 25, 1, 17, 1, 1400.00, 0.00, 4590.00, 'COMPLETED', '2024-05-19 01:49:09', 'Money Received: Linda Green'),
  (26, '14098463509', NULL, 26, 9, 1, 8, 20000.00, 350.00, 6400.00, 'COMPLETED', '2024-05-26 02:10:27', 'Cash Withdrawal at Agent: Agent Sophia'),
  (27, '14103506143', NULL, 29, 6, 1, 18, 4000.00, 0.00, 800.00, 'COMPLETED', '2024-05-26 13:31:00', 'Cash Power (Electricity): MTN Cash Power'),
  (28, '14121530824', NULL, 30, 5, 1, 9, 2000.00, 0.00, 150.00, 'COMPLETED', '2024-05-27 18:40:46', 'Airtime Purchase: MTN Airtime'),
  (29, '90281203550', NULL, 31, 1, 17, 1, 200.00, 0.00, 1600.00, 'COMPLETED', '2024-05-29 14:00:51', 'Money Received: Linda Green'),
  (30, NULL, NULL, 32, 8, 5, 1, 200000.00, 0.00, 200830.00, 'COMPLETED', '2024-06-05 18:03:43', 'Cash / Bank Deposit: Cash Deposit Agent 250795963036'),
  (31, '14262449979', 'c5e8bfeb-33d8-4eb2-8d22-154e5ff5e310', 33, 10, 1, 19, 600.00, 0.00, 230.00, 'COMPLETED', '2024-06-06 16:19:01', 'Debit by Third-Party Service: INFORMATION TECHNOLOGY ENGINEERING CONSTRUCTION ITEC Ltd'),
  (32, '14264876273', NULL, 34, 6, 1, 18, 2000.00, 0.00, 830.00, 'COMPLETED', '2024-06-06 18:34:13', 'Cash Power (Electricity): MTN Cash Power'),
  (33, '41002852845', NULL, 35, 1, 20, 1, 12000.00, 0.00, 17310.00, 'COMPLETED', '2024-06-07 16:08:33', 'Money Received: Alex Doe'),
  (34, '14303889432', NULL, 36, 5, 1, 9, 2000.00, 0.00, 3350.00, 'COMPLETED', '2024-06-09 14:58:25', 'Airtime Purchase: MTN Airtime'),
  (35, '14304661948', NULL, 37, 5, 1, 9, 1000.00, 0.00, 2350.00, 'COMPLETED', '2024-06-09 15:58:28', 'Airtime Purchase: MTN Airtime'),
  (36, '14324965479', NULL, 39, 7, 1, 21, 2000.00, 0.00, 350.00, 'COMPLETED', '2024-06-11 06:26:11', 'Bundles and Packs: MTN Bundles and Packs'),
  (37, '14366722236', '48214394', 40, 10, 1, 15, 25000.00, 0.00, 4750.00, 'COMPLETED', '2024-06-14 07:52:10', 'Debit by Third-Party Service: DIRECT PAYMENT LTD');
UPDATE sms_messages SET is_parsed = 1 WHERE sms_id IN (SELECT sms_id FROM transactions);

-- 3.7 transaction_tags (29 manual links; INSERT IGNORE skips pairs the triggers already created)
INSERT IGNORE INTO transaction_tags (transaction_id, tag_id, tagged_by)
SELECT x.txn, g.tag_id, 'analyst.seed' FROM (
SELECT 4 AS txn, 'CASH_IN' AS tname
  UNION ALL SELECT 5 AS txn, 'RECURRING' AS tname
  UNION ALL SELECT 8 AS txn, 'BILL_PAYMENT' AS tname
  UNION ALL SELECT 8 AS txn, 'RECURRING' AS tname
  UNION ALL SELECT 15 AS txn, 'CASH_IN' AS tname
  UNION ALL SELECT 15 AS txn, 'RECURRING' AS tname
  UNION ALL SELECT 18 AS txn, 'RECURRING' AS tname
  UNION ALL SELECT 19 AS txn, 'CASH_IN' AS tname
  UNION ALL SELECT 19 AS txn, 'RECURRING' AS tname
  UNION ALL SELECT 22 AS txn, 'THIRD_PARTY' AS tname
  UNION ALL SELECT 22 AS txn, 'SUSPICIOUS' AS tname
  UNION ALL SELECT 24 AS txn, 'CASH_IN' AS tname
  UNION ALL SELECT 24 AS txn, 'RECURRING' AS tname
  UNION ALL SELECT 26 AS txn, 'CASH_OUT' AS tname
  UNION ALL SELECT 27 AS txn, 'BILL_PAYMENT' AS tname
  UNION ALL SELECT 28 AS txn, 'BILL_PAYMENT' AS tname
  UNION ALL SELECT 28 AS txn, 'RECURRING' AS tname
  UNION ALL SELECT 30 AS txn, 'CASH_IN' AS tname
  UNION ALL SELECT 31 AS txn, 'THIRD_PARTY' AS tname
  UNION ALL SELECT 32 AS txn, 'BILL_PAYMENT' AS tname
  UNION ALL SELECT 34 AS txn, 'BILL_PAYMENT' AS tname
  UNION ALL SELECT 34 AS txn, 'RECURRING' AS tname
  UNION ALL SELECT 35 AS txn, 'BILL_PAYMENT' AS tname
  UNION ALL SELECT 36 AS txn, 'BILL_PAYMENT' AS tname
  UNION ALL SELECT 37 AS txn, 'THIRD_PARTY' AS tname
  UNION ALL SELECT 37 AS txn, 'SUSPICIOUS' AS tname
  UNION ALL SELECT 1 AS txn, 'REVIEWED' AS tname
  UNION ALL SELECT 2 AS txn, 'REVIEWED' AS tname
  UNION ALL SELECT 3 AS txn, 'REVIEWED' AS tname
) x JOIN tags g ON g.tag_name = x.tname;

-- 3.8 system_logs (9 pipeline events; the triggers have already added TXN_CREATED rows)
INSERT INTO system_logs (batch_id, sms_id, log_level, event_type, message, details, created_at) VALUES
  (1, NULL, 'INFO', 'IMPORT_STARTED', 'Import of momo_sms_clean_part1.xml started (14 messages)', JSON_OBJECT('messages', 14), '2024-06-11 10:00:00'),
  (1, NULL, 'INFO', 'IMPORT_COMPLETED', 'Batch 1 finished: 14 transactions, 0 non-financial, 0 failed', JSON_OBJECT('transactions', 14, 'non_financial', 0, 'failed', 0), '2024-06-11 10:00:03'),
  (2, NULL, 'INFO', 'IMPORT_STARTED', 'Import of momo_sms_clean_part2.xml started (13 messages)', JSON_OBJECT('messages', 13), '2024-06-12 10:00:00'),
  (2, NULL, 'INFO', 'IMPORT_COMPLETED', 'Batch 2 finished: 12 transactions, 1 non-financial, 0 failed', JSON_OBJECT('transactions', 12, 'non_financial', 1, 'failed', 0), '2024-06-12 10:00:04'),
  (3, NULL, 'INFO', 'IMPORT_STARTED', 'Import of momo_sms_clean_part3.xml started (13 messages)', JSON_OBJECT('messages', 13), '2024-06-13 10:00:00'),
  (3, NULL, 'INFO', 'IMPORT_COMPLETED', 'Batch 3 finished: 11 transactions, 2 non-financial, 0 failed', JSON_OBJECT('transactions', 11, 'non_financial', 2, 'failed', 0), '2024-06-13 10:00:05'),
  (4, NULL, 'WARNING', 'DUPLICATE_FILE', 'File checksum already imported in batch 1; 14 duplicate SMS skipped', JSON_OBJECT('duplicates', 14, 'first_seen_batch', 1), '2024-06-20 08:00:02'),
  (5, NULL, 'ERROR', 'XML_MALFORMED', 'Import aborted: XML parse error at line 1, column 1', JSON_OBJECT('exception', 'ParseError'), '2024-06-21 08:00:01'),
  (NULL, NULL, 'CRITICAL', 'DB_CONNECTION_LOST', 'Connection to database lost during nightly job (auto-recovered)', JSON_OBJECT('retry', 3), '2024-06-21 02:00:00');

COMMIT;

-- ---------------------------------------------------------------------------
-- 4. SECURITY : least-privilege accounts 
-- ---------------------------------------------------------------------------
-- momo_app     : the application / ETL. Can read, insert, update and run procedures.
--                Cannot DELETE, DROP, ALTER or touch other databases.
-- momo_analyst : reporting. Can only read privacy-masked views (no raw phones, names or SMS text).
DROP USER IF EXISTS 'momo_app'@'localhost';
DROP USER IF EXISTS 'momo_analyst'@'localhost';
CREATE USER 'momo_app'@'localhost'     IDENTIFIED BY 'group2momoapp#';
CREATE USER 'momo_analyst'@'localhost' IDENTIFIED BY 'group2momoanalyst#';

GRANT SELECT, INSERT, UPDATE, EXECUTE ON momo_sms_db.* TO 'momo_app'@'localhost';

GRANT SELECT ON momo_sms_db.v_analyst_transactions TO 'momo_analyst'@'localhost';
GRANT SELECT ON momo_sms_db.v_category_summary     TO 'momo_analyst'@'localhost';
GRANT SELECT ON momo_sms_db.v_monthly_cashflow     TO 'momo_analyst'@'localhost';
FLUSH PRIVILEGES;
