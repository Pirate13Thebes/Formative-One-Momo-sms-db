# Data Dictionary - momo_sms_db

Generated from the live database by `docs/generate_data_dictionary.py`. Key: **PK** primary key, **FK** foreign key, **UQ** unique, **GEN** generated column.

## `users`
_Customers, agents, merchants, banks and system billers_

| Column | Type | Null | Default | Key | References | Description |
|---|---|---|---|---|---|---|
| `user_id` | int(10) unsigned | NO |  | PK |  | PK - uniquely identifies the column |
| `phone_number` | varchar(15) | YES | NULL | UQ |  | Mobile Station International Subscriber Directory Number(MSISDN) in international format, digits only (e.g. 250788000001). NULL for businesses without a number |
| `full_name` | varchar(120) | NO |  |  |  | Display name as it appears in the SMS |
| `user_type` | enum('CUSTOMER','AGENT','MERCHANT','BANK','SYSTEM') | NO | 'CUSTOMER' |  |  | Role of the party in the MoMo ecosystem |
| `momo_code` | varchar(20) | YES | NULL |  |  | Merchant / till code printed in payment SMS (e.g. 12845); for the wallet owner: the MoMo account number |
| `account_status` | enum('ACTIVE','SUSPENDED','CLOSED') | NO | 'ACTIVE' |  |  | Account state |
| `created_at` | datetime | NO | current_timestamp() |  |  | Row creation time |
| `updated_at` | datetime | NO | current_timestamp() |  |  | Last modification time |
| `identity_key` | varchar(170) | YES | NULL | UQ GEN |  | Generated natural key. UNIQUE: the same party can never be stored twice, while the same name with a different till code is a different merchant |

## `transaction_categories`
_Payment / transfer types (hierarchical)_

| Column | Type | Null | Default | Key | References | Description |
|---|---|---|---|---|---|---|
| `category_id` | smallint(5) unsigned | NO |  | PK |  | PK - surrogate key |
| `parent_category_id` | smallint(5) unsigned | YES | NULL | FK | transaction_categories.category_id | FK -> transaction_categories.category_id (NULL for top level) |
| `category_code` | varchar(30) | NO |  | UQ |  | Stable machine-readable code used by the parser (e.g. AIRTIME) |
| `category_name` | varchar(80) | NO |  | UQ |  | Human readable name |
| `description` | varchar(255) | YES | NULL |  |  | What kind of SMS / operation this category covers |
| `direction` | enum('IN','OUT') | NO |  |  |  | Money direction relative to the wallet owner |
| `fee_applicable` | tinyint(1) | NO | 0 |  |  | 1 if this kind of operation can carry a fee |
| `is_active` | tinyint(1) | NO | 1 |  |  | 0 hides the category without deleting history |

## `transactions`
_Parsed mobile money transactions_

| Column | Type | Null | Default | Key | References | Description |
|---|---|---|---|---|---|---|
| `transaction_id` | bigint(20) unsigned | NO |  | PK |  | PK - surrogate key |
| `external_txn_id` | varchar(30) | YES | NULL | UQ |  | Financial Transaction Id / TxId printed by MoMo (NULL when the SMS has none, e.g. mobile transfers) |
| `external_ref` | varchar(80) | YES | NULL |  |  | External Transaction Id supplied by a third-party biller (SMS family *164*) |
| `sms_id` | bigint(20) unsigned | YES | NULL | FK UQ | sms_messages.sms_id | FK -> sms_messages.sms_id (1:1 - one SMS produces at most one transaction) |
| `category_id` | smallint(5) unsigned | NO |  | FK | transaction_categories.category_id | FK -> transaction_categories.category_id |
| `sender_id` | int(10) unsigned | NO |  | FK | users.user_id | FK -> users.user_id (who the money came from) |
| `receiver_id` | int(10) unsigned | NO |  | FK | users.user_id | FK -> users.user_id (who the money went to) |
| `amount` | decimal(14,2) | NO |  |  |  | Transaction amount, always positive |
| `fee` | decimal(12,2) | NO | 0.00 |  |  | Fee charged to the wallet owner |
| `total_debit` | decimal(15,2) | YES | NULL | GEN |  | Generated: amount + fee |
| `balance_after` | decimal(14,2) | YES | NULL |  |  | Wallet balance reported in the SMS after the transaction |
| `currency` | char(3) | NO | 'RWF' |  |  | ISO-4217 currency code |
| `status` | enum('PENDING','COMPLETED','FAILED','REVERSED') | NO | 'COMPLETED' |  |  | Processing state |
| `txn_datetime` | datetime | NO |  |  |  | Moment the transaction happened (from the SMS text) |
| `description` | varchar(255) | YES | NULL |  |  | Short free-text note |
| `is_deleted` | tinyint(1) | NO | 0 |  |  | Soft-delete flag (hard deletes are blocked by trigger) |
| `deleted_at` | datetime | YES | NULL |  |  | When the row was soft-deleted |
| `delete_reason` | varchar(255) | YES | NULL |  |  | Why the row was soft-deleted |
| `created_at` | datetime | NO | current_timestamp() |  |  | Row creation time |
| `updated_at` | datetime | NO | current_timestamp() |  |  | Last modification time |

## `tags`
_Labels attached to transactions_

| Column | Type | Null | Default | Key | References | Description |
|---|---|---|---|---|---|---|
| `tag_id` | smallint(5) unsigned | NO |  | PK |  | PK - surrogate key |
| `tag_name` | varchar(40) | NO |  | UQ |  | Label, upper-case (e.g. HIGH_VALUE) |
| `description` | varchar(255) | YES | NULL |  |  | Meaning of the tag |
| `created_at` | datetime | NO | current_timestamp() |  |  | Row creation time |

## `transaction_tags`
_Junction: many transactions <-> many tags_

| Column | Type | Null | Default | Key | References | Description |
|---|---|---|---|---|---|---|
| `transaction_id` | bigint(20) unsigned | NO |  | PK FK | transactions.transaction_id | PK part 1 / FK -> transactions.transaction_id |
| `tag_id` | smallint(5) unsigned | NO |  | PK FK | tags.tag_id | PK part 2 / FK -> tags.tag_id |
| `tagged_by` | varchar(100) | NO | 'system' |  |  | Who or what applied the tag |
| `tagged_at` | datetime | NO | current_timestamp() |  |  | When the tag was applied |

## `import_batches`
_Each run of the XML import pipeline_

| Column | Type | Null | Default | Key | References | Description |
|---|---|---|---|---|---|---|
| `batch_id` | int(10) unsigned | NO |  | PK |  | PK - surrogate key of the import run |
| `source_file` | varchar(255) | NO |  |  |  | Name of the XML export that was imported |
| `file_sha256` | char(64) | YES | NULL |  |  | SHA-256 checksum of the file (detects re-imports) |
| `started_at` | datetime | NO | current_timestamp() |  |  | When the import started |
| `finished_at` | datetime | YES | NULL |  |  | When the import ended (NULL while running) |
| `total_records` | int(10) unsigned | NO | 0 |  |  | Number of <sms> elements found in the file |
| `parsed_ok` | int(10) unsigned | NO | 0 |  |  | Messages successfully turned into transactions |
| `parsed_failed` | int(10) unsigned | NO | 0 |  |  | Messages that could not be classified or parsed |
| `skipped_non_financial` | int(10) unsigned | NO | 0 |  |  | OTP and information-only messages: stored as evidence but not turned into transactions |
| `duplicates_skipped` | int(10) unsigned | NO | 0 |  |  | Messages rejected because body_hash already exists |
| `status` | enum('RUNNING','COMPLETED','FAILED') | NO | 'RUNNING' |  |  | Lifecycle state of the import |
| `backup_set` | char(36) | YES | NULL |  |  | XML root attribute backup_set (UUID of the phone backup) |
| `backup_date_ms` | bigint(20) unsigned | YES | NULL |  |  | XML root attribute backup_date (epoch milliseconds) |
| `declared_count` | int(10) unsigned | YES | NULL |  |  | XML root attribute count: messages the backup claims to hold (may exceed the file received) |

## `sms_messages`
_Raw SMS records exactly as exported in the XML_

| Column | Type | Null | Default | Key | References | Description |
|---|---|---|---|---|---|---|
| `sms_id` | bigint(20) unsigned | NO |  | PK |  | PK - surrogate key |
| `batch_id` | int(10) unsigned | NO |  | FK | import_batches.batch_id | FK -> import_batches.batch_id (which import loaded it) |
| `protocol` | tinyint(4) | NO | 0 |  |  | XML attribute protocol |
| `address` | varchar(30) | NO |  |  |  | XML attribute address (sender id, e.g. M-Money) |
| `sms_timestamp_ms` | bigint(20) unsigned | NO |  |  |  | XML attribute date: epoch milliseconds |
| `sms_datetime` | datetime | NO |  |  |  | sms_timestamp_ms converted to local date-time |
| `sms_type` | tinyint(4) | NO | 1 |  |  | XML attribute type (1 = received) |
| `body` | text | NO |  |  |  | XML attribute body: the full SMS text |
| `service_center` | varchar(30) | YES | NULL |  |  | XML attribute service_center |
| `readable_date` | varchar(40) | YES | NULL |  |  | XML attribute readable_date (as exported) |
| `contact_name` | varchar(80) | YES | NULL |  |  | XML attribute contact_name |
| `date_sent_ms` | bigint(20) unsigned | YES | NULL |  |  | XML attribute date_sent: epoch milliseconds when the operator sent the SMS |
| `sub_id` | tinyint(4) | YES | NULL |  |  | XML attribute sub_id: SIM subscription the SMS arrived on |
| `message_class` | enum('TRANSACTION','OTP','NOTIFICATION','UNKNOWN') | NO | 'UNKNOWN' |  |  | Result of classification: financial transaction, one-time password, information-only notice, or unrecognised |
| `is_redacted` | tinyint(1) | NO | 0 |  |  | 1 if secrets (OTP, electricity token) were masked in body before storage |
| `body_hash` | char(64) | YES | NULL | UQ GEN |  | Generated SHA-256 fingerprint; UNIQUE so the same SMS can never be loaded twice |
| `is_parsed` | tinyint(1) | NO | 0 |  |  | 1 once a transaction was extracted from this SMS |

## `system_logs`
_Processing / pipeline event log_

| Column | Type | Null | Default | Key | References | Description |
|---|---|---|---|---|---|---|
| `log_id` | bigint(20) unsigned | NO |  | PK |  | PK - surrogate key |
| `batch_id` | int(10) unsigned | YES | NULL | FK | import_batches.batch_id | FK -> import_batches.batch_id (optional context) |
| `sms_id` | bigint(20) unsigned | YES | NULL | FK | sms_messages.sms_id | FK -> sms_messages.sms_id (optional context) |
| `transaction_id` | bigint(20) unsigned | YES | NULL | FK | transactions.transaction_id | FK -> transactions.transaction_id (optional context) |
| `log_level` | enum('DEBUG','INFO','WARNING','ERROR','CRITICAL') | NO | 'INFO' |  |  | Severity |
| `event_type` | varchar(50) | NO |  |  |  | Machine-readable event (e.g. IMPORT_STARTED, PARSE_FAILED) |
| `message` | varchar(500) | NO |  |  |  | Human readable description |
| `details` | longtext | YES | NULL |  |  | Structured extra context |
| `created_at` | datetime | NO | current_timestamp() |  |  | When the event was logged |

## `audit_trail`
_Tamper-evident change history (append-only)_

| Column | Type | Null | Default | Key | References | Description |
|---|---|---|---|---|---|---|
| `audit_id` | bigint(20) unsigned | NO |  | PK |  | PK - surrogate key |
| `table_name` | varchar(64) | NO |  |  |  | Table that was changed |
| `record_id` | bigint(20) unsigned | NO |  |  |  | Primary key of the changed row |
| `action` | enum('INSERT','UPDATE') | NO |  |  |  | Kind of change |
| `old_values` | longtext | YES | NULL |  |  | Row image before the change |
| `new_values` | longtext | YES | NULL |  |  | Row image after the change |
| `changed_by` | varchar(100) | NO |  |  |  | Database account that made the change |
| `changed_at` | datetime | NO | current_timestamp() |  |  | When the change happened |
