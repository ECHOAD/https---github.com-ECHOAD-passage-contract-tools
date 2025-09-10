#!/usr/bin/env bash
set -euo pipefail

#=== EDITABLE CONFIG ===#
BIN="${BIN:-wasmd}"                         # wasmd | passage
KEY="${KEY:-contracts-wallet}"              # key alias in keyring
CHAIN_ID="${CHAIN_ID:-passage-2-testnet}"   # e.g. passage-2
RPC="${RPC:-https://tendermint-pasg.testnet.us.nodefleet.net:443}"
DENOM="${DENOM:-upasg}"                     # upasg on Passage
GAS_PRICES="${GAS_PRICES:-12.5$DENOM}"      # conservative default for this RPC
GAS_ADJ="${GAS_ADJ:-1.4}"
BROADCAST_MODE="${BROADCAST_MODE:-sync}"    # sync|async (block often unsupported)
ARTIFACTS_DIR="${ARTIFACTS_DIR:-contracts/artifacts}"
OUT="${OUT:-upload_results_$(date +%Y%m%d_%H%M%S).csv}"
STORE_FLAGS="${STORE_FLAGS:-}"              # e.g. --instantiate-everybody

# Polling
SLEEP_SECS="${SLEEP_SECS:-2}"
MAX_TRIES="${MAX_TRIES:-120}"               # 120*2s=240s

#=== PRE-CHECKS ===#
command -v "$BIN" >/dev/null || { echo "Cannot find $BIN in PATH"; exit 1; }
command -v jq    >/dev/null || { echo "You need 'jq' installed."; exit 1; }
command -v curl  >/dev/null || { echo "You need 'curl' installed."; exit 1; }
[ -d "$ARTIFACTS_DIR" ] || { echo "Directory $ARTIFACTS_DIR does not exist"; exit 1; }

$BIN config chain-id "$CHAIN_ID" >/dev/null 2>&1 || true
$BIN config node "$RPC"          >/dev/null 2>&1 || true

ADDR="$($BIN keys show "$KEY" -a 2>/dev/null || true)"
[ -n "$ADDR" ] || { echo "Key '$KEY' not found in keyring."; exit 1; }

echo "Using: BIN=$BIN | CHAIN_ID=$CHAIN_ID | RPC=$RPC | KEY=$KEY ($ADDR)"
echo "file,sha256,code_id,data_hash,txhash" > "$OUT"

# --- Helpers ---

# Extract code_id from any known response shape (broadcast, raw_log string JSON, or tx_search)
extract_code_id() {
  local json="$1"
  local code_id=""

  # 1) Standard logs (broadcast 'block' or some 'sync' responses)
  code_id="$(echo "$json" | jq -r '
    (.tx_response.logs // .logs // [])
    | .[]?
    | .events[]?
    | select(.type=="store_code")
    | .attributes[]?
    | select(.key=="code_id")
    | .value
  ' | tail -n1)"

  # 2) raw_log is a JSON string; parse and extract
  if [[ -z "$code_id" || "$code_id" == "null" ]]; then
    code_id="$(echo "$json" | jq -r '
      ( .tx_response.raw_log // .raw_log // "" )
      | select(length>0)
      | try (fromjson) catch []
      | .[]?
      | .events[]?
      | select(.type=="store_code")
      | .attributes[]?
      | select(.key=="code_id")
      | .value
    ' | tail -n1)"
  fi

  # 3) tx_search shape
  if [[ -z "$code_id" || "$code_id" == "null" ]]; then
    code_id="$(echo "$json" | jq -r '
      .result.txs[0]?.logs[]?
      | .events[]?
      | select(.type=="store_code")
      | .attributes[]?
      | select(.key=="code_id")
      | .value
    ' | tail -n1)"
  fi

  [[ "$code_id" == "null" ]] && code_id=""
  echo "$code_id"
}

wait_tx() {
  local hash="$1" tries=0
  while :; do
    # 1) CLI query
    if Q="$($BIN q tx "$hash" -o json 2>/dev/null)"; then
      local code
      code="$(echo "$Q" | jq -r '.tx_response.code')"
      if [[ "$code" != "null" ]]; then
        if [[ "$code" -eq 0 ]]; then
          echo "$Q"; return 0
        else
          echo "TX failed (code=$code): $(echo "$Q" | jq -r '.tx_response.raw_log')" >&2
          return 1
        fi
      fi
    fi
    # 2) tx_search fallback
    if Q2="$(curl -sfL "$RPC/tx_search?query=\"tx.hash='$hash'\"&page=1&per_page=1" 2>/dev/null)"; then
      local total
      total="$(echo "$Q2" | jq -r '.result.total_count // .result.total // 0')"
      if [[ "$total" =~ ^[1-9] ]]; then
        local code
        code="$(echo "$Q2" | jq -r '.result.txs[0].tx_result.code // 0')"
        if [[ "$code" -eq 0 ]]; then
          echo "$Q2"; return 0
        else
          echo "TX failed (code=$code) via tx_search: $(echo "$Q2" | jq -r '.result.txs[0].tx_result.log')" >&2
          return 1
        fi
      fi
    fi

    ((tries++))
    if (( tries > MAX_TRIES )); then
      echo "Timeout waiting for tx $hash" >&2
      return 1
    fi
    sleep "$SLEEP_SECS"
  done
}

store_wasm_with_retry() {
  local wasm_path="$1"

  # First attempt: gas auto + gas-prices
  RESP=$($BIN tx wasm store "$wasm_path" \
    --from "$KEY" \
    --chain-id "$CHAIN_ID" \
    --node "$RPC" \
    --gas auto --gas-adjustment "$GAS_ADJ" \
    --gas-prices "$GAS_PRICES" \
    --broadcast-mode "$BROADCAST_MODE" \
    $STORE_FLAGS -y -o json) || true

  # Extract txhash or error
  TXHASH="$(echo "$RESP" | jq -r '.tx_response.txhash // .txhash // empty')"
  CODE="$(echo "$RESP" | jq -r '.tx_response.code // .code // empty')"
  RAW="$(echo "$RESP" | jq -r '.tx_response.raw_log // .raw_log // ""')"

  # If insufficient fee, parse required fee & gas estimate and retry once with --fees
  if [[ "$CODE" == "13" && "$RAW" == *"insufficient fee"* ]]; then
    REQUIRED="$(sed -n 's/.*required: \([0-9]\+\)'"$DENOM"'.*/\1/p' <<< "$RAW" | tail -n1)"
    GAS_GUESS="$(echo "$RESP" | jq -r '.gas_estimate // .tx_response.gas_wanted // empty')"
    if [[ -z "$GAS_GUESS" || "$GAS_GUESS" == "null" ]]; then
      SIM=$($BIN tx wasm store "$wasm_path" \
        --from "$KEY" --chain-id "$CHAIN_ID" --node "$RPC" \
        --gas auto --gas-adjustment "$GAS_ADJ" --gas-prices "$GAS_PRICES" \
        -y -o json) || true
      GAS_GUESS="$(echo "$SIM" | jq -r '.tx_response.gas_wanted // .gas_estimate // empty')"
    fi

    if [[ -n "$REQUIRED" && -n "$GAS_GUESS" ]]; then
      echo "   Re-trying with --gas $GAS_GUESS --fees ${REQUIRED}${DENOM} ..."
      RESP=$($BIN tx wasm store "$wasm_path" \
        --from "$KEY" \
        --chain-id "$CHAIN_ID" \
        --node "$RPC" \
        --gas "$GAS_GUESS" \
        --fees "${REQUIRED}${DENOM}" \
        --broadcast-mode "$BROADCAST_MODE" \
        $STORE_FLAGS -y -o json) || true

      TXHASH="$(echo "$RESP" | jq -r '.tx_response.txhash // .txhash // empty')"
      CODE="$(echo "$RESP" | jq -r '.tx_response.code // .code // empty')"
      RAW="$(echo "$RESP" | jq -r '.tx_response.raw_log // .raw_log // ""')"
    fi
  fi

  if [[ -z "$TXHASH" ]]; then
    echo "   ❌ Could not extract txhash. Full response:"
    echo "$RESP"
    return 1
  fi

  echo "   txhash: $TXHASH"

  # If immediate error, stop for this file
  if [[ -n "$CODE" && "$CODE" != "0" && "$CODE" != "null" ]]; then
    echo "   ❌ Broadcast error (code=$CODE): $RAW"
    return 1
  fi

  # --- NEW: try to extract code_id right from broadcast response ---
  CODE_ID="$(extract_code_id "$RESP")"
  if [[ -n "$CODE_ID" ]]; then
    echo "   ✅ CODE_ID=$CODE_ID (from broadcast response)"
  else
    # If not present yet, wait for inclusion / confirmation and extract from there
    Q="$(wait_tx "$TXHASH")" || { echo "   ❌ Not confirmed: $wasm_path"; return 1; }
    CODE_ID="$(extract_code_id "$Q")"
    if [[ -z "$CODE_ID" ]]; then
      echo "   ❌ Could not extract code_id for $wasm_path"
      return 1
    fi
    echo "   ✅ CODE_ID=$CODE_ID"
  fi

  # Query code-info to get data_hash (checksum)
  INFO="$($BIN q wasm code-info "$CODE_ID" -o json 2>/dev/null || true)"
  DATA_HASH="$(echo "$INFO" | jq -r '.data_hash // empty')"

  # If code-info failed, try to salvage checksum from broadcast/raw_log
  if [[ -z "$DATA_HASH" ]]; then
    DATA_HASH="$(
      echo "$RESP" | jq -r '
        ( .tx_response.raw_log // .raw_log // "" )
        | select(length>0)
        | try (fromjson) catch []
        | .[]?
        | .events[]?
        | select(.type=="store_code")
        | .attributes[]?
        | select(.key=="code_checksum")
        | .value
      ' | tail -n1
    )"
  fi

  echo "$(basename "$wasm_path"),$(sha256sum "$wasm_path" | awk '{print $1}'),$CODE_ID,$DATA_HASH,$TXHASH" >> "$OUT"
  return 0
}

# --- Main loop ---
shopt -s nullglob
for WASM in "$ARTIFACTS_DIR"/*.wasm; do
  echo "==> Uploading $WASM"
  store_wasm_with_retry "$WASM" || true
done

echo
echo "Summary saved to: $OUT"
column -t -s, "$OUT" || cat "$OUT"
