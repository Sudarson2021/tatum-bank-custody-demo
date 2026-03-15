# Tatum Bank Custody Demo

A lightweight terminal-based prototype demonstrating a bank-controlled crypto custody flow using Tatum on Ethereum Sepolia.

## Features
- Deterministic deposit address derivation from XPUB
- External wallet funding to a bank-assigned address
- On-chain balance retrieval
- Controlled withdrawal broadcast back to an external wallet
- Gas-price unit conversion fix for Tatum EVM transaction broadcast

## Files
- `app.py` - minimal backend prototype
- `demo_full_cycle.sh` - one-command full-cycle demo
- `.env.example` - example environment variables

## Setup
```bash
python3 -m venv .venv
source .venv/bin/activate
pip install flask requests python-dotenv
cp .env.example .env
# Then fill in your real Tatum testnet values


## Run the one-command demo
chmod +x demo_full_cycle.sh
./demo_full_cycle.sh YOUR_REAL_SEPOLIA_RECIPIENT_ADDRESS 0.0001 0

## Notes
This prototype is for demonstration only. In a production banking deployment, private-key operations should be moved to a hardened signing environment such as Tatum KMS.
