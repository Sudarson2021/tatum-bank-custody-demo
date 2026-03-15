import os
import json
import sqlite3
from datetime import datetime

import requests
from flask import Flask, request, jsonify
from dotenv import load_dotenv

load_dotenv()

API_KEY = os.getenv("TATUM_API_KEY")
BASE_URL = os.getenv("TATUM_BASE_URL", "https://api.tatum.io")
CHAIN_NAME = os.getenv("CHAIN_NAME", "ethereum-sepolia")
BANK_XPUB = os.getenv("BANK_XPUB")
BANK_MNEMONIC = os.getenv("BANK_MNEMONIC")
DB_PATH = "ledger.db"

app = Flask(__name__)

def db():
    conn = sqlite3.connect(DB_PATH)
    conn.row_factory = sqlite3.Row
    return conn

def init_db():
    conn = db()
    cur = conn.cursor()

    cur.execute("""
        CREATE TABLE IF NOT EXISTS customers (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            wallet_index INTEGER NOT NULL UNIQUE,
            address TEXT NOT NULL UNIQUE,
            created_at TEXT NOT NULL
        )
    """)

    cur.execute("""
        CREATE TABLE IF NOT EXISTS transactions (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            customer_id INTEGER,
            kind TEXT NOT NULL,
            address TEXT,
            tx_hash TEXT,
            amount TEXT,
            status TEXT,
            raw_payload TEXT,
            created_at TEXT NOT NULL
        )
    """)

    conn.commit()
    conn.close()

def headers():
    return {
        "x-api-key": API_KEY,
        "Content-Type": "application/json"
    }

def tatum_get(path):
    r = requests.get(f"{BASE_URL}{path}", headers=headers(), timeout=30)
    r.raise_for_status()
    try:
        return r.json()
    except Exception:
        return r.text

def tatum_post(path, payload):
    r = requests.post(f"{BASE_URL}{path}", headers=headers(), json=payload, timeout=30)
    r.raise_for_status()
    try:
        return r.json()
    except Exception:
        return r.text

def get_next_index():
    conn = db()
    cur = conn.cursor()
    cur.execute("SELECT COALESCE(MAX(wallet_index), -1) + 1 AS next_index FROM customers")
    next_index = cur.fetchone()["next_index"]
    conn.close()
    return next_index

@app.route("/health", methods=["GET"])
def health():
    return jsonify({"ok": True})

@app.route("/customers", methods=["POST"])
def create_customer():
    data = request.get_json(silent=True) or {}
    name = data.get("name", "Demo Customer")

    wallet_index = get_next_index()
    address_data = tatum_get(f"/v3/ethereum/address/{BANK_XPUB}/{wallet_index}")
    address = address_data["address"]

    conn = db()
    cur = conn.cursor()
    cur.execute("""
        INSERT INTO customers(name, wallet_index, address, created_at)
        VALUES (?, ?, ?, ?)
    """, (name, wallet_index, address, datetime.utcnow().isoformat()))
    customer_id = cur.lastrowid
    conn.commit()
    conn.close()

    return jsonify({
        "customer_id": customer_id,
        "name": name,
        "wallet_index": wallet_index,
        "deposit_address": address
    })

@app.route("/customers/<int:customer_id>/balance", methods=["GET"])
def get_balance(customer_id):
    conn = db()
    cur = conn.cursor()
    cur.execute("SELECT * FROM customers WHERE id = ?", (customer_id,))
    customer = cur.fetchone()
    conn.close()

    if not customer:
        return jsonify({"error": "customer not found"}), 404

    balance_data = tatum_get(f"/v3/ethereum/account/balance/{customer['address']}")
    balance = balance_data.get("balance", "0")

    return jsonify({
        "customer_id": customer["id"],
        "address": customer["address"],
        "chain": CHAIN_NAME,
        "asset": "ETH",
        "balance": balance
    })

@app.route("/customers/<int:customer_id>/transactions", methods=["GET"])
def list_transactions(customer_id):
    conn = db()
    cur = conn.cursor()
    cur.execute("""
        SELECT id, kind, tx_hash, amount, status, created_at
        FROM transactions
        WHERE customer_id = ?
        ORDER BY id DESC
    """, (customer_id,))
    rows = [dict(r) for r in cur.fetchall()]
    conn.close()
    return jsonify(rows)

@app.route("/withdraw", methods=["POST"])
def withdraw():
    data = request.get_json(force=True)
    customer_id = int(data["customer_id"])
    to_address = data["to"]
    amount = str(data["amount"])

    conn = db()
    cur = conn.cursor()
    cur.execute("SELECT * FROM customers WHERE id = ?", (customer_id,))
    customer = cur.fetchone()
    conn.close()

    if not customer:
        return jsonify({"error": "customer not found"}), 404

    priv_data = tatum_post("/v3/ethereum/wallet/priv", {
        "mnemonic": BANK_MNEMONIC,
        "index": customer["wallet_index"]
    })
    private_key = priv_data["key"]

    gas_data = tatum_post("/v3/ethereum/gas", {
        "from": customer["address"],
        "to": to_address,
        "amount": amount
    })

    nonce = tatum_get(f"/v3/ethereum/transaction/count/{customer['address']}")

    tx_data = tatum_post("/v3/ethereum/transaction", {
        "currency": "ETH",
        "amount": amount,
        "to": to_address,
        "nonce": nonce,
        "fee": {
            "gasLimit": gas_data["gasLimit"],
            "gasPrice": gas_data["gasPrice"]
        },
        "fromPrivateKey": private_key
    })

    tx_hash = tx_data.get("txId")

    conn = db()
    cur = conn.cursor()
    cur.execute("""
        INSERT INTO transactions(customer_id, kind, address, tx_hash, amount, status, raw_payload, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
    """, (
        customer_id,
        "withdrawal",
        customer["address"],
        tx_hash,
        amount,
        "broadcasted",
        json.dumps(tx_data),
        datetime.utcnow().isoformat()
    ))
    conn.commit()
    conn.close()

    return jsonify({
        "customer_id": customer_id,
        "from_address": customer["address"],
        "to_address": to_address,
        "amount": amount,
        "tx": tx_data
    })

if __name__ == "__main__":
    init_db()
    app.run(host="0.0.0.0", port=8000, debug=True)
