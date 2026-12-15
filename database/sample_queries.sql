-- =============================================================================
--  database/sample_queries.sql : analytical queries that show the design at work
--      mysql -t -u root momo_sms_db < database/sample_queries.sql
-- =============================================================================
USE momo_sms_db;

-- Q1 ---------------------------------------------------------------------------
-- Spending by category with each category's share of total outflow (window function)
SELECT c.category_name,
       COUNT(*)                                       AS txns,
       SUM(t.amount)                                  AS total_spent,
       ROUND(100 * SUM(t.amount) / SUM(SUM(t.amount)) OVER (), 1) AS pct_of_outflow
  FROM transactions t
  JOIN transaction_categories c ON c.category_id = t.category_id
 WHERE c.direction = 'OUT' AND t.status = 'COMPLETED' AND t.is_deleted = 0
 GROUP BY c.category_id, c.category_name
 ORDER BY total_spent DESC;

-- Q2 ---------------------------------------------------------------------------
-- Running-balance audit: recompute every balance from the previous one and compare it with the balance printed in the SMS
-- (LAG + CASE). A MISMATCH would reveal a missing, reordered or tampered message.
WITH ordered AS (
  SELECT t.transaction_id, t.txn_datetime, c.direction, t.amount, t.fee, t.balance_after,
         LAG(t.balance_after) OVER (ORDER BY t.txn_datetime, t.transaction_id) AS prev_balance
    FROM transactions t JOIN transaction_categories c ON c.category_id = t.category_id
   WHERE t.status = 'COMPLETED' AND t.is_deleted = 0
), checked AS (
  SELECT *, CASE WHEN direction = 'IN' THEN prev_balance + amount ELSE prev_balance - amount - fee END AS expected_balance
    FROM ordered WHERE prev_balance IS NOT NULL
)
SELECT IF(balance_after = expected_balance, 'OK', 'MISMATCH') AS integrity,
       COUNT(*) AS transactions, MIN(txn_datetime) AS from_date, MAX(txn_datetime) AS to_date
  FROM checked GROUP BY integrity;

-- Q3 ---------------------------------------------------------------------------
-- Anomaly detection: transactions more than 3 standard deviations above their category mean
WITH stats AS (
  SELECT t.*, c.category_name,
         AVG(t.amount)         OVER (PARTITION BY t.category_id) AS cat_avg,
         STDDEV_POP(t.amount)  OVER (PARTITION BY t.category_id) AS cat_sd
    FROM transactions t JOIN transaction_categories c ON c.category_id = t.category_id
   WHERE t.is_deleted = 0 AND t.status = 'COMPLETED'
)
SELECT transaction_id, category_name, amount, ROUND(cat_avg, 2) AS cat_avg,
       ROUND((amount - cat_avg) / cat_sd, 2) AS z_score
  FROM stats
 WHERE cat_sd > 0 AND (amount - cat_avg) / cat_sd > 3
 ORDER BY z_score DESC;

-- Q4 ---------------------------------------------------------------------------
-- Monthly cash-flow with cumulative net position
SELECT DATE_FORMAT(t.txn_datetime, '%Y-%m') AS month,
       COUNT(*)                                                             AS txns,
       SUM(CASE WHEN c.direction = 'IN' THEN t.amount ELSE 0 END)           AS money_in,
       SUM(CASE WHEN c.direction = 'OUT' THEN t.amount + t.fee ELSE 0 END)  AS money_out,
       SUM(SUM(CASE WHEN c.direction = 'IN' THEN t.amount ELSE -(t.amount + t.fee) END))
           OVER (ORDER BY DATE_FORMAT(t.txn_datetime, '%Y-%m')) AS cumulative_net
  FROM transactions t JOIN transaction_categories c ON c.category_id = t.category_id
 WHERE t.status = 'COMPLETED' AND t.is_deleted = 0
 GROUP BY DATE_FORMAT(t.txn_datetime, '%Y-%m') ORDER BY month;

-- Q5 ---------------------------------------------------------------------------
-- Category hierarchy (recursive CTE over the self-referencing FK)
WITH RECURSIVE tree AS (
  SELECT category_id, parent_category_id, category_name, 0 AS depth,
         CAST(category_name AS CHAR(200)) AS path
    FROM transaction_categories WHERE parent_category_id IS NULL
  UNION ALL
  SELECT c.category_id, c.parent_category_id, c.category_name, tree.depth + 1,
         CONCAT(tree.path, ' > ', c.category_name)
    FROM transaction_categories c JOIN tree ON c.parent_category_id = tree.category_id
)
SELECT CONCAT(REPEAT('    ', depth), category_name) AS category_tree, path FROM tree ORDER BY path;

-- Q6 ---------------------------------------------------------------------------
-- Top counterparties by money moved with the wallet owner (user 1) + rank
SELECT RANK() OVER (ORDER BY SUM(t.amount) DESC) AS rnk,
       u.full_name AS counterparty, u.user_type,
       COUNT(*) AS txns, SUM(t.amount) AS total_moved, SUM(t.fee) AS fees
  FROM transactions t
  JOIN users u ON u.user_id = IF(t.sender_id = 1, t.receiver_id, t.sender_id)
 WHERE (t.sender_id = 1 OR t.receiver_id = 1) AND t.status = 'COMPLETED' AND t.is_deleted = 0
 GROUP BY u.user_id, u.full_name, u.user_type
 ORDER BY rnk LIMIT 6;

-- Q7 ---------------------------------------------------------------------------
-- Fee revenue analysis: effective fee % per category (HAVING + derived metric)
SELECT c.category_name, COUNT(*) AS paid_txns, SUM(t.fee) AS total_fees,
       ROUND(100 * SUM(t.fee) / SUM(t.amount), 2) AS effective_fee_pct
  FROM transactions t JOIN transaction_categories c ON c.category_id = t.category_id
 WHERE t.fee > 0 AND t.is_deleted = 0 AND t.status = 'COMPLETED'
 GROUP BY c.category_id, c.category_name HAVING SUM(t.fee) > 0 ORDER BY effective_fee_pct DESC;

-- Q8 ---------------------------------------------------------------------------
-- Pipeline health from system_logs (JSON_EXTRACT on the structured details column)
SELECT log_level, event_type, COUNT(*) AS events,
       COALESCE(SUM(JSON_EXTRACT(details, '$.transactions')), 0) AS transactions_reported,
       COALESCE(SUM(JSON_EXTRACT(details, '$.duplicates')), 0)   AS duplicates_reported
  FROM system_logs GROUP BY log_level, event_type ORDER BY FIELD(log_level,'CRITICAL','ERROR','WARNING','INFO'), events DESC;

-- Q9 ---------------------------------------------------------------------------
-- Full-text search over raw SMS bodies (FULLTEXT index)
SELECT sms_id, sms_datetime, LEFT(body, 70) AS snippet
  FROM sms_messages WHERE MATCH(body) AGAINST('withdrawn agent' IN NATURAL LANGUAGE MODE);

-- Q10 --------------------------------------------------------------------------
-- Index proof: EXPLAIN shows idx_txn_category_date used for a category + date-range query
EXPLAIN SELECT transaction_id, amount FROM transactions
 WHERE category_id = 4 AND txn_datetime BETWEEN '2024-05-10' AND '2024-05-31';

-- Q11 --------------------------------------------------------------------------
-- API-ready JSON straight from SQL: one nested document per transaction
SELECT JSON_PRETTY(transaction_json) AS transaction_json FROM v_transaction_json
 WHERE transaction_id = (SELECT MIN(transaction_id) FROM transactions WHERE external_ref IS NOT NULL)\G

-- Q12 --------------------------------------------------------------------------
-- What does the phone actually receive? Message classes and the share that is financial
SELECT m.message_class, COUNT(*) AS messages,
       ROUND(100 * COUNT(*) / SUM(COUNT(*)) OVER (), 1) AS pct_of_messages,
       MIN(m.sms_datetime) AS first_seen, MAX(m.sms_datetime) AS last_seen
  FROM sms_messages m GROUP BY m.message_class ORDER BY messages DESC;

-- Q13 --------------------------------------------------------------------------
-- Why identity_key exists: the same name is paid under several different till codes (different merchants)
SELECT full_name, COUNT(*) AS distinct_till_codes, MIN(momo_code) AS first_code, MAX(momo_code) AS last_code
  FROM users WHERE user_type = 'MERCHANT' GROUP BY full_name HAVING COUNT(*) > 1 ORDER BY distinct_till_codes DESC;
