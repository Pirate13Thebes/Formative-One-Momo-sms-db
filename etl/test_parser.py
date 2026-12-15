#!/usr/bin/env python3
"""Unit tests for momo_parser.py.   Run:  python3 etl/test_parser.py
This uses synthetic strings in the real message formats (all digits are fake) plus a full pass over the real file (1,691 messages)."""
import os, sys, collections
import xml.etree.ElementTree as ET
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import momo_parser as mp

fails = 0
def check(name, cond, extra=""):
    global fails
    print(("  PASS  " if cond else "  FAIL  ") + name + (f"   {extra}" if extra and not cond else ""))
    fails += 0 if cond else 1

# 1. one example per template family -------------------------------------------------------------
cases = {
 "TRANSFER_IN": "You have received 2000 RWF from Jane Smith (*********013) on your mobile money account at 2024-05-10 16:30:51. Message from sender: . Your new balance:2000 RWF. Financial Transaction Id: 76662021700.",
 "MERCHANT_PAY": "TxId: 73214484437. Your payment of 1,000 RWF to Jane Smith 12845 has been completed at 2024-05-10 16:31:39. Your new balance: 1,000 RWF. Fee was 0 RWF.Kanda*182*16# wiyandikishe.",
 "BANK_DEPOSIT": "*113*R*A bank deposit of 40000 RWF has been added to your mobile money account at 2024-05-11 18:43:49. Your NEW BALANCE :40400 RWF. Cash Deposit::CASH::::0::250795963036.Thank you for using MTN MobileMoney.*EN#",
 "TRANSFER_OUT": "*165*S*10000 RWF transferred to Samuel Carter (250791666666) from 36521838 at 2024-05-11 20:34:47 . Fee was: 100 RWF. New balance: 28300 RWF. Kugura ama inite cg interineti kuri MoMo, Kanda *182*2*1# .*EN#",
 "AIRTIME": "*162*TxId:13913173274*S*Your payment of 2000 RWF to Airtime with token has been completed at 2024-05-12 11:41:28. Fee was 0 RWF. Your new balance: 25280 RWF . Message: - -. *EN#",
 "CASH_POWER": "*162*TxId:14103506143*S*Your payment of 4000 RWF to MTN Cash Power with token 11111-22222-33333-44444 has been completed at 2024-05-26 13:31:00. Fee was 0 RWF. Your new balance: 800 RWF . Message: - -. *EN#",
 "BUNDLES_PACKS": "*162*TxId:14324965479*S*Your payment of 2000 RWF to Bundles and Packs with token has been completed at 2024-06-11 06:26:11. Fee was 0 RWF. Your new balance: 350 RWF . Message: - -. *EN#",
 "THIRD_PARTY_DEBIT": "*164*S*Y'ello,A transaction of 25000 RWF by DIRECT PAYMENT LTD on your MOMO account was successfully completed at 2024-05-14 21:01:00. Message from debit receiver: . Your new balance:4060 RWF. Fee was 0 RWF. Financial Transaction Id: 13947831685. External Transaction Id: 47842929.*EN#",
 "AGENT_WITHDRAWAL": "You Some Holder (*********036) have via agent: Agent Sophia (250790777777), withdrawn 20000 RWF from your mobile money account: 36521838 at 2024-05-26 02:10:27 and you can now collect your money in cash. Your new balance: 6400 RWF. Fee paid: 350 RWF. Message from agent: 1. Financial Transaction Id: 14098463509.",
}
print("Template families")
for fam, body in cases.items():
    c = mp.classify(body)
    check(f"{fam:18s} classified", c["category"] == fam and c["message_class"] == "TRANSACTION", str(c))
check("amount with thousands separator", mp.classify(cases["MERCHANT_PAY"])["amount"] == 1000.0)
check("fee parsed", mp.classify(cases["TRANSFER_OUT"])["fee"] == 100.0)
check("balance parsed", mp.classify(cases["BANK_DEPOSIT"])["balance"] == 40400.0)
check("direction IN for deposits", mp.classify(cases["BANK_DEPOSIT"])["direction"] == "IN")
check("direction OUT for transfers", mp.classify(cases["TRANSFER_OUT"])["direction"] == "OUT")
check("external ref captured", mp.classify(cases["THIRD_PARTY_DEBIT"])["xref"] == "47842929")
check("transfer has no transaction id", mp.classify(cases["TRANSFER_OUT"])["ext"] is None)
check("owner account detected", mp.classify(cases["TRANSFER_OUT"])["owner_account"] == "36521838")

print("Templates added for the full export (synthetic names, fake digits)")
extra = {
 "BILL_PAYMENT": ("*162*TxId:14977177408*S*Your payment of 673000 RWF to ONAFRIQ MAURITIUS with token has been completed at 2024-07-26 15:16:04. Fee was 8000 RWF. Your new balance: 4950 RWF . Message: - Transaction has been processed successfully. *EN#", "BILL_PAYMENT", "COMPLETED", "OUT"),
 "BILL_FAILED": ("*143*TxId:16803066185*S*Your payment of 5000 RWF to Bundles and Packs with token has failed at 2024-11-12 23:47:47. Message: - -. *EN#", "BUNDLES_PACKS", "FAILED", "OUT"),
 "PERSON_PAY": ("Your payment of 8000 RWF to Test Person (250790000000) has been completed at 2024-10-29 13:18:05. Message: . Your new balance: 36282 RWF. Fee was 0 RWF. The amount was subject to a discount of 0 RWF and coupons worth . Financial Transaction Id: 16519345888. External Transaction Id: -.", "TRANSFER_OUT", "COMPLETED", "OUT"),
 "MERCHANT_FAILED": ("*143*R*Y'ello, the transaction with amount 14200 RWF for TEST SHOP LTD with message: 1734874172692585358074144 failed at 2024-09-21 15:49:01 .Please Contact MobileMoney HelpLine for Assistance.Thank you for using MTN MobileMoney.*EN#", "MERCHANT_PAY", "FAILED", "OUT"),
 "REVERSAL": ("*143*S*Your transaction to Test Person (250790000000) with 3000 RWF has been reversed at 2024-10-07 14:37:00. Your new balance is 10312 RWF. .Thank you for using MTN MobileMoney.*EN#", "REVERSAL", "COMPLETED", "IN"),
}
for fam, (body, cat, status, direction) in extra.items():
    c = mp.classify(body)
    check(f"{fam:18s} -> {cat}/{status}/{direction}", c["message_class"] == "TRANSACTION" and c["category"] == cat and c["status"] == status and c["direction"] == direction, str(c))
check("failed message has no balance", mp.classify(extra["MERCHANT_FAILED"][0])["balance"] is None)
check("person payment external id '-' becomes None", mp.classify(extra["PERSON_PAY"][0])["xref"] is None)
bank = "You have transferred 50000 RWF to Test Person (250790000000) from your mobile money account 20077201001 imbank.bank at 2024-10-23 09:59:01. Your new balance: . Message from sender: . Message to receiver: . Financial Transaction Id: 16400028923."
check("linked-bank movement is a NOTIFICATION", mp.classify(bank)["message_class"] == "NOTIFICATION")
unmasked = cases["TRANSFER_IN"].replace("(*********013)", "(250790000013)")
check("received-from with unmasked phone", mp.classify(unmasked)["category"] == "TRANSFER_IN")
clean, why = mp.sanitize(extra["BILL_PAYMENT"][0].replace("with token has", "with token 1234-5678-9012 has"))
check("utility token masked for any biller", "1234-5678" not in clean and "token ****" in clean, clean)

print("Non-financial messages")
otp = "<#> Dear Customer, your MTN MoMo application one-time password is :2476.MTN MoMo does not recommend that you share it."
check("OTP recognised", mp.classify(otp)["message_class"] == "OTP")
check("notice recognised", mp.classify("Yello!Umaze kugura 2000Rwf(1GB)/30days igura 2,000 RWF")["message_class"] == "NOTIFICATION")
check("unknown text is UNKNOWN, not an exception", mp.classify("Win a prize now")["message_class"] == "UNKNOWN")

print("Secret masking")
clean, why = mp.sanitize(otp)
check("OTP digits removed", "2476" not in clean and "password is :****" in clean, clean)
clean, why = mp.sanitize(cases["CASH_POWER"])
check("utility token removed", "11111-22222" not in clean and "token ****" in clean, clean)
check("masked token still classifies", mp.classify(clean)["category"] == "CASH_POWER")
check("ordinary message untouched", mp.sanitize(cases["TRANSFER_IN"]) == (cases["TRANSFER_IN"], []))

print("Wrapped timestamps (line-wrapped exports split dates after '-')")
wrapped = cases["TRANSFER_OUT"].replace("2024-05-11 20:34:47", "2024-05- 11 20:34:47")
check("date with stray space parsed", mp.classify(wrapped)["txn_dt"] == "2024-05-11 20:34:47")

print("Real sample file")
root = ET.parse(os.path.join(os.path.dirname(os.path.abspath(__file__)), "momo_sms_clean.xml")).getroot()
rows = root.findall("sms")
cls = collections.Counter(mp.classify(r.get("body"))["message_class"] for r in rows)
check(f"{len(rows)} messages, none UNKNOWN", cls["UNKNOWN"] == 0, str(cls))
print(f"        classes: {dict(cls)}")

print("\nALL TESTS PASSED" if not fails else f"\n{fails} TEST(S) FAILED")
sys.exit(1 if fails else 0)
