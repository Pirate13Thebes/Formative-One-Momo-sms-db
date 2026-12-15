"""
momo_parser.py - classification and field extraction for MTN MoMo SMS bodies.

This is built from the team's real export (attributes: protocol, address, date, type, subject, body, toa, sc_toa,
service_center, read, status, locked, date_sent, sub_id, readable_date, contact_name).
Fourteen message templates were found in the full export (1,691 messages); and every one is handled here.

classify(body) ->  this returns a dictionary with at least {message_class, category}; for financial messages it also returns
amount, fee, balance, txn_dt, counterparty name/type/phone/code and the external ids.
sanitize(body) -> (clean_body, [reasons])   removes one-time passwords and electricity tokens before storage.
"""
import re

AMT = r"(?P<amt>[\d,]+)"
BAL = r"(?P<bal>[\d,]+)"
FEE = r"(?P<fee>[\d,]+)"
# PDF/line-wrapped exports can split a timestamp after '-' or ':' ; this only tolerate one stray space
DT = r"(?P<d>\d{4}-\s?\d{2}-\s?\d{2})\s+(?P<t>\d{2}:\s?\d{2}:\s?\d{2})"

# (family, regex).  Order matters: most specific first.
FAMILIES = [
    ("TRANSFER_IN", re.compile(
        rf"^You have received {AMT} RWF from (?P<name>.+?) \((?:\*+)?(?P<hint>\d+)\) on your mobile money account at {DT}\."
        rf".*?[Nn]ew balance:\s*{BAL} RWF\..*?Financial Transaction Id: (?P<ext>\d+)", re.S)),
    ("MERCHANT_PAY", re.compile(
        rf"^TxId: (?P<ext>\d+)\. Your payment of {AMT} RWF to (?P<name>.+?) (?P<code>\d+) has been completed at {DT}\. "
        rf"Your new balance: {BAL} RWF\. Fee was {FEE} RWF", re.S)),
    ("BANK_DEPOSIT", re.compile(
        rf"bank deposit of {AMT} RWF has been added to your mobile money account at {DT}\. Your NEW BALANCE :{BAL} RWF"
        rf"(?:\. Cash Deposit::CASH::::0::(?P<ref>\d+))?", re.S)),
    ("TRANSFER_OUT", re.compile(
        rf"^\*165\*S\*{AMT} RWF transferred to (?P<name>.+?) \((?P<phone>\d+)\) from (?P<acct>\d+) at {DT}\s*\. "
        rf"Fee was: {FEE} RWF\. New balance: {BAL} RWF", re.S)),
    ("BILL", re.compile(
        rf"^\*162\*TxId:(?P<ext>\d+)\*S\*Your payment of {AMT} RWF to (?P<biller>.+?)"
        rf"(?: with token(?: (?P<token>[\d*-]+))?)? has been completed at {DT}\. Fee was {FEE} RWF\. "
        rf"Your new balance: {BAL} RWF", re.S)),
    ("BILL_FAILED", re.compile(
        rf"^\*143\*TxId:(?P<ext>\d+)\*S\*Your payment of {AMT} RWF to (?P<biller>.+?)"
        rf"(?: with token(?: (?P<token>[\d*-]+))?)? has failed at {DT}\.", re.S)),
    ("PERSON_PAY", re.compile(
        rf"^Your payment of {AMT} RWF to (?P<name>.+?) \((?P<phone>\d+)\) has been completed at {DT}\. "
        rf"Message: .*?Your new balance: {BAL} RWF\. Fee was {FEE} RWF\..*?"
        rf"Financial Transaction Id: (?P<ext>\d+)\.(?: External Transaction Id: (?P<xref>\S+?)\.)?", re.S)),
    ("MERCHANT_FAILED", re.compile(
        rf"^\*\d+\*R\*Y'ello, the transaction with amount {AMT} RWF for (?P<name>.+?) with message:(?: .*?)? failed at {DT}", re.S)),
    ("REVERSAL", re.compile(
        rf"^\*143\*S\*Your transaction to (?P<name>.+?) \((?P<phone>\d+)\) with {AMT} RWF has been reversed at {DT}\. "
        rf"Your new balance is {BAL} RWF", re.S)),
    ("THIRD_PARTY_DEBIT", re.compile(
        rf"^\*164\*S\*Y'ello,A transaction of {AMT} RWF by (?P<name>.+?) on your MOMO account was successfully completed at {DT}\."
        rf".*?Your new balance:\s*{BAL} RWF\. Fee was {FEE} RWF\. Financial Transaction Id: (?P<ext>\d+)\. "
        rf"External Transaction Id: (?P<xref>\S+?)\.\*EN#", re.S)),
    ("AGENT_WITHDRAWAL", re.compile(
        rf"^You .+? \(\*+\d+\) have via agent: (?P<name>.+?) \((?P<phone>\d+)\), withdrawn {AMT} RWF from your mobile money "
        rf"account: (?P<acct>\d+) at {DT} and .*?new balance: {BAL} RWF\. Fee paid: {FEE} RWF\..*?"
        rf"Financial Transaction Id: (?P<ext>\d+)", re.S)),
]
BILLERS = {"Airtime": ("AIRTIME", "MTN Airtime"),
           "MTN Cash Power": ("CASH_POWER", "MTN Cash Power"),
           "Bundles and Packs": ("BUNDLES_PACKS", "MTN Bundles and Packs")}
# any other biller (water, international payments, ...) becomes a BILL_PAYMENT to a SYSTEM party carrying the biller's name
# families whose category differs from the family name
CATEGORY_OF = {"PERSON_PAY": "TRANSFER_OUT", "MERCHANT_FAILED": "MERCHANT_PAY"}
OTP_RX = re.compile(r"one-time password", re.I)
# information-only messages: promotions, "reversal initiated", deposit receipts, and movements of the owner's *linked bank
# account* (the wallet balance is not reported, so they are stored as evidence but not modelled as wallet transactions)
NOTICE_RXS = [re.compile(p) for p in (
    r"^Yello!Umaze kugura",
    r"^A reversal has been initiated for your transaction",
    r"^\d+\) \d{4}-\d{2}-\d{2} DEPOSIT RWF",
    r"^You have transferred [\d,]+ RWF to .+? \(\d+\) from your mobile money account \d+ \S+ at ",
)]
DIRECTION = {"TRANSFER_IN": "IN", "BANK_DEPOSIT": "IN", "REVERSAL": "IN"}  # everything else is OUT


def norm(s):
    return re.sub(r"\s+", " ", s).strip()


def num(s):
    return float(s.replace(",", "")) if s else 0.0


def _dt(g):
    return re.sub(r"\s", "", g["d"]) + " " + re.sub(r"\s", "", g["t"])


def classify(body):
    """Return a description of the SMS. Never raises; unknown text -> message_class UNKNOWN."""
    b = norm(body)
    if OTP_RX.search(b):
        return {"message_class": "OTP", "category": None}
    if any(rx.search(b) for rx in NOTICE_RXS):
        return {"message_class": "NOTIFICATION", "category": None}
    for fam, rx in FAMILIES:
        m = rx.search(b)
        if not m:
            continue
        g = m.groupdict()
        xref = g.get("xref")
        out = {"message_class": "TRANSACTION", "category": CATEGORY_OF.get(fam, fam), "amount": num(g["amt"]), "fee": num(g.get("fee")),
               "balance": num(g["bal"]) if g.get("bal") else None, "txn_dt": _dt(g), "ext": g.get("ext"),
               "xref": None if xref in (None, "-") else xref,
               "cp_name": g.get("name"), "cp_phone": g.get("phone"), "cp_code": g.get("code"), "cp_type": "CUSTOMER",
               "owner_account": g.get("acct"), "status": "COMPLETED"}
        if fam == "MERCHANT_PAY":
            out["cp_type"] = "MERCHANT"
        elif fam == "THIRD_PARTY_DEBIT":
            out["cp_type"] = "MERCHANT"
        elif fam == "AGENT_WITHDRAWAL":
            out["cp_type"] = "AGENT"
        elif fam == "BANK_DEPOSIT":
            ref = g.get("ref")
            out["cp_name"] = f"Cash Deposit Agent {ref}" if ref else "Cash Deposit Agent"
            out["cp_phone"] = ref
            out["cp_type"] = "AGENT"
        elif fam in ("BILL", "BILL_FAILED"):
            out["category"], out["cp_name"] = BILLERS.get(g["biller"], ("BILL_PAYMENT", g["biller"]))
            out["cp_type"] = "SYSTEM"
            out["had_token"] = bool(g.get("token"))
            if fam == "BILL_FAILED":
                out["status"] = "FAILED"
        elif fam == "MERCHANT_FAILED":
            out["cp_type"] = "MERCHANT"
            out["status"] = "FAILED"
        out["direction"] = DIRECTION.get(out["category"], "OUT")
        return out
    return {"message_class": "UNKNOWN", "category": None}


def sanitize(body):
    """Mask secrets that must not be stored in clear text. Returns (clean_body, reasons)."""
    reasons = []
    clean = body
    c2 = re.sub(r"(one-time password is\s*:)\s*\d+", r"\1****", clean, flags=re.I)
    if c2 != clean:
        reasons.append("one-time password masked"); clean = c2
    c2 = re.sub(r"( with token )[\d-]+", r"\1****", clean)
    if c2 != clean:
        reasons.append("utility token masked"); clean = c2
    return clean, reasons
