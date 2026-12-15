#!/usr/bin/env bash
# database/test_privileges.sh : proves the least-privilege accounts. Expected failures are the point.
# Usage: bash database/test_privileges.sh   (needs mysql client;)
DB=momo_sms_db
APP="mysql -t -n --force -umomo_app -p'group2momoapp#' $DB"
ANA="mysql -t -n --force -umomo_analyst -p'group2momoanalyst#' $DB"

echo "##### ANALYST: allowed - masked view"
eval $ANA -e "\"SELECT transaction_id, category_name, sender_masked, receiver_masked, amount FROM v_analyst_transactions LIMIT 5;\""
echo "##### ANALYST: denied - raw users table (personal data)"
eval $ANA -e "\"SELECT full_name, phone_number FROM users;\""
echo "##### ANALYST: denied - raw SMS text"
eval $ANA -e "\"SELECT body FROM sms_messages LIMIT 1;\""
echo "##### ANALYST: denied - write"
eval $ANA -e "\"UPDATE transactions SET amount = 1 WHERE transaction_id = 1;\""
echo "##### APP: allowed - read and call procedures"
eval $APP -e "\"SELECT COUNT(*) AS visible_transactions FROM v_transaction_details;\""
echo "##### APP: denied - DELETE privilege not granted"
eval $APP -e "\"DELETE FROM tags WHERE tag_name = 'RECURRING';\""
echo "##### APP: denied - DROP / ALTER not granted"
eval $APP -e "\"DROP TABLE transactions;\""
eval $APP -e "\"ALTER TABLE users ADD COLUMN hacked INT;\""
