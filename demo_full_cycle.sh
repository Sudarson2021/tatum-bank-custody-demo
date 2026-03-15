#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <recipient_address> [amount_eth] [customer_index]"
  exit 1
fi

RECIPIENT_ADDRESS="$1"
AMOUNT="${2:-0.0001}"
CUSTOMER_INDEX="${3:-0}"
CUSTOMER_NAME="Alice Demo"

for cmd in curl jq python3 grep cut; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Missing dependency: $cmd"
    exit 1
  fi
done

if [[ ! -f .env ]]; then
  echo ".env not found in current directory."
  exit 1
fi

if [[ ! -f bank_wallet.json ]]; then
  echo "bank_wallet.json not found in current directory."
  exit 1
fi
get_env() {
  local key="$1"
  grep "^${key}=" .env | cut -d= -f2-
}

TATUM_API_KEY="$(get_env TATUM_API_KEY)"
TATUM_BASE_URL="$(get_env TATUM_BASE_URL)"
CHAIN_NAME="$(get_env CHAIN_NAME)"
BANK_XPUB="$(get_env BANK_XPUB)"
BANK_MNEMONIC="$(get_env BANK_MNEMONIC)"

: "${TATUM_API_KEY:?TATUM_API_KEY missing in .env}"
: "${BANK_XPUB:?BANK_XPUB missing in .env}"
: "${BANK_MNEMONIC:?BANK_MNEMONIC missing in .env}"

BASE_URL="${TATUM_BASE_URL:-https://api.tatum.io}"
CHAIN_NAME="${CHAIN_NAME:-ethereum-sepolia}"

api_get() {
  local path="$1"
  curl -sS "${BASE_URL}${path}" \
    -H "x-api-key: ${TATUM_API_KEY}" \
    -H "Content-Type: application/json"
}

api_post() {
  local path="$1"
  local body="$2"
  curl -sS "${BASE_URL}${path}" \
    -H "x-api-key: ${TATUM_API_KEY}" \
    -H "Content-Type: application/json" \
    -d "$body"
}
json_fail_if_error() {
  local payload="$1"
  if echo "$payload" | jq -e '.statusCode? // empty' >/dev/null 2>&1; then
    echo "$payload" | jq
    echo
    echo "Tatum returned an error. Stopping here."
    exit 1
  fi
}

require_valid_eth_address() {
  local addr="$1"
  if ! [[ "$addr" =~ ^0x[0-9a-fA-F]{40}$ ]]; then
    echo "Invalid Ethereum address: $addr"
    exit 1
  fi
}

require_valid_eth_address "$RECIPIENT_ADDRESS"

printf '\n=== Step 1: Derive deposit address ===\n'
ADDRESS_JSON="$(api_get "/v3/ethereum/address/${BANK_XPUB}/${CUSTOMER_INDEX}")"
json_fail_if_error "$ADDRESS_JSON"
DEPOSIT_ADDRESS="$(echo "$ADDRESS_JSON" | jq -r '.address')"
require_valid_eth_address "$DEPOSIT_ADDRESS"

cat <<INFO
Customer Name : ${CUSTOMER_NAME}
Customer Index: ${CUSTOMER_INDEX}
Chain         : ${CHAIN_NAME}
Deposit Addr  : ${DEPOSIT_ADDRESS}
Recipient Addr: ${RECIPIENT_ADDRESS}
Send Amount   : ${AMOUNT} ETH
INFO
printf '\n=== Step 2: Estimate fee ===\n'
GAS_JSON="$(api_post "/v3/ethereum/gas" "{
  \"from\": \"${DEPOSIT_ADDRESS}\",
  \"to\": \"${RECIPIENT_ADDRESS}\",
  \"amount\": \"${AMOUNT}\"
}")"
json_fail_if_error "$GAS_JSON"
echo "$GAS_JSON" | jq

GAS_LIMIT="$(echo "$GAS_JSON" | jq -r '.gasLimit')"
GAS_PRICE_WEI="$(echo "$GAS_JSON" | jq -r '.gasPrice')"
GAS_PRICE_GWEI="$(python3 - "$GAS_PRICE_WEI" <<'INNER'
import sys
wei = int(sys.argv[1])
print(max(1, (wei + 10**9 - 1) // 10**9))
INNER
)"

REQUIRED_TOTAL="$(python3 - "$AMOUNT" "$GAS_LIMIT" "$GAS_PRICE_GWEI" <<'INNER'
from decimal import Decimal
import sys
amount = Decimal(sys.argv[1])
gas_limit = Decimal(sys.argv[2])
gas_price_gwei = Decimal(sys.argv[3])
fee_eth = gas_limit * gas_price_gwei / Decimal(10**9)
buffer = Decimal('0.00005')
print(amount + fee_eth + buffer)
INNER
)"

cat <<INFO
Raw gasPrice from Tatum (Wei): ${GAS_PRICE_WEI}
Converted gasPrice for tx (Gwei): ${GAS_PRICE_GWEI}
Estimated gas limit: ${GAS_LIMIT}
Recommended minimum funding: ${REQUIRED_TOTAL} ETH
INFO
printf '\n=== Step 3: Fund the deposit address from MetaMask ===\n'
echo "Send Sepolia ETH now to: ${DEPOSIT_ADDRESS}"
echo "Recommended minimum funding: ${REQUIRED_TOTAL} ETH"
read -r -p "Press Enter after you send the test ETH... "

printf '\n=== Step 4: Poll until deposit arrives ===\n'
for i in $(seq 1 24); do
  BALANCE_JSON="$(api_get "/v3/ethereum/account/balance/${DEPOSIT_ADDRESS}")"
  json_fail_if_error "$BALANCE_JSON"
  CURRENT_BALANCE="$(echo "$BALANCE_JSON" | jq -r '.balance')"
  echo "Check ${i}/24 -> balance: ${CURRENT_BALANCE} ETH"

  if python3 - "$CURRENT_BALANCE" "$REQUIRED_TOTAL" <<'INNER'
from decimal import Decimal
import sys
cur = Decimal(sys.argv[1])
need = Decimal(sys.argv[2])
raise SystemExit(0 if cur >= need else 1)
INNER
  then
    break
  fi

  if [[ "$i" -eq 24 ]]; then
    echo "Funding not detected in time."
    exit 1
  fi
  sleep 5
done
printf '\n=== Step 5: Derive private key ===\n'
PRIV_JSON="$(api_post "/v3/ethereum/wallet/priv" "{
  \"mnemonic\": \"${BANK_MNEMONIC}\",
  \"index\": ${CUSTOMER_INDEX}
}")"
json_fail_if_error "$PRIV_JSON"
PRIVATE_KEY="$(echo "$PRIV_JSON" | jq -r '.key')"

printf '\n=== Step 6: Get nonce ===\n'
NONCE="$(api_get "/v3/ethereum/transaction/count/${DEPOSIT_ADDRESS}")"
echo "Nonce: ${NONCE}"

printf '\n=== Step 7: Broadcast withdrawal ===\n'
TX_JSON="$(api_post "/v3/ethereum/transaction" "{
  \"currency\": \"ETH\",
  \"amount\": \"${AMOUNT}\",
  \"fee\": {
    \"gasLimit\": \"${GAS_LIMIT}\",
    \"gasPrice\": \"${GAS_PRICE_GWEI}\"
  },
  \"to\": \"${RECIPIENT_ADDRESS}\",
  \"nonce\": ${NONCE},
  \"fromPrivateKey\": \"${PRIVATE_KEY}\"
}")"
json_fail_if_error "$TX_JSON"
echo "$TX_JSON" | jq
TX_ID="$(echo "$TX_JSON" | jq -r '.txId')"
printf '\n=== Step 8: Final balance ===\n'
FINAL_BALANCE_JSON="$(api_get "/v3/ethereum/account/balance/${DEPOSIT_ADDRESS}")"
json_fail_if_error "$FINAL_BALANCE_JSON"
echo "$FINAL_BALANCE_JSON" | jq
FINAL_BALANCE="$(echo "$FINAL_BALANCE_JSON" | jq -r '.balance')"

cat <<SUMMARY

========================================
Demo completed successfully
----------------------------------------
Customer Index    : ${CUSTOMER_INDEX}
Deposit Address   : ${DEPOSIT_ADDRESS}
Recipient Address : ${RECIPIENT_ADDRESS}
Withdraw Amount   : ${AMOUNT} ETH
Tx Hash           : ${TX_ID}
Final Balance     : ${FINAL_BALANCE} ETH
Explorer          : https://sepolia.etherscan.io/tx/${TX_ID}
========================================
SUMMARY
