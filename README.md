# CosmWasm Artifact Upload (Passage testnet)

Script and guide to **build, optimize, and upload** CosmWasm contracts (`.wasm`) to a network (e.g. `passage-2-testnet`).  
It automatically handles **minimum fees**, **`code_id` extraction**, and **confirmation wait**.

---

## ✨ What it does

- Builds/optimizes contracts and leaves ready-to-upload `.wasm` in `artifacts/`.
- Uploads each `.wasm` with `wasmd tx wasm store`.
- If the node rejects due to **`insufficient fee (code 13)`**, it retries with the exact `--fees` required.
- Extracts **`code_id`** from the broadcast response (`logs` or `raw_log`) or after confirmation.
- Waits for confirmation using `q tx` or `tx_search`.
- Writes a CSV with: `file, sha256, code_id, data_hash, txhash`.

---

## 📦 Requirements

- **CLI**: `wasmd` (or the chain’s CLI), `jq`, `curl`.
- **Docker** (optional) to optimize with `cosmwasm/workspace-optimizer` or `cosmwasm/rust-optimizer`.
- A working **RPC** (e.g., `https://tendermint-pasg.testnet.us.nodefleet.net:443`).

---

## 🛠️ Build `.wasm` artifacts

### Option A — Workspace Optimizer (works if the repo is a Cargo workspace)

```bash
git clone https://github.com/Passage-Chain/nft-staking.git
cd nft-staking
rm -rf artifacts target

docker run --rm -v \"$(pwd)\":/code \
  --mount type=volume,source=nft_staking_cache,target=/code/target \
  --mount type=volume,source=registry_cache,target=/usr/local/cargo/registry \
  cosmwasm/workspace-optimizer:0.14.0
```

### Option B — Rust Optimizer per contract (independent of workspace layout)

```bash
git clone https://github.com/Passage-Chain/nft-staking.git
cd nft-staking

for C in ./contracts/*; do
  [ -d \"$C\" ] && docker run --rm -v \"$(pwd)\":/code \
    --mount type=volume,source=nft_staking_cache,target=/code/target \
    --mount type=volume,source=registry_cache,target=/usr/local/cargo/registry \
    cosmwasm/rust-optimizer:0.14.0 \"$C\"
done
```

> You’ll get optimized `.wasm` files in `./artifacts/`.
> If you will upload from another repo, copy them to `contracts/artifacts`:

```bash
mkdir -p ../contracts/artifacts
cp artifacts/*.wasm ../contracts/artifacts/
```

---

## 🚀 Upload artifacts with the script

Save the script as `upload_artifacts.sh` (included in this download) and make it executable:

```bash
chmod +x upload_artifacts.sh
```

Run:

```bash
BIN=wasmd \
CHAIN_ID=passage-2-testnet \
RPC=https://tendermint-pasg.testnet.us.nodefleet.net:443 \
DENOM=upasg \
KEY=contracts-wallet \
ARTIFACTS_DIR=contracts/artifacts \
./upload_artifacts.sh
```

### Config variables (env)

| Variable          | Default                                            | Description |
|-------------------|----------------------------------------------------|-------------|
| `BIN`             | `wasmd`                                            | CLI binary (e.g., `wasmd`, `passage`) |
| `KEY`             | `contracts-wallet`                                 | Key alias in keyring |
| `CHAIN_ID`        | `passage-2-testnet`                                | Target chain-id |
| `RPC`             | `https://tendermint-pasg.testnet.us.nodefleet.net:443` | RPC endpoint |
| `DENOM`           | `upasg`                                            | Network denom |
| `GAS_PRICES`      | `12.5upasg`                                        | Initial gas price; script retries with `--fees` if needed |
| `GAS_ADJ`         | `1.4`                                              | Gas adjustment for auto estimation |
| `BROADCAST_MODE`  | `sync`                                             | `sync` or `async` (`block` is often unsupported) |
| `ARTIFACTS_DIR`   | `contracts/artifacts`                              | Folder with `.wasm` files |
| `OUT`             | `upload_results_YYYYmmdd_HHMMSS.csv`               | Output CSV file |
| `STORE_FLAGS`     | *(empty)*                                          | Extra flags (e.g., `--instantiate-everybody`) |
| `SLEEP_SECS`      | `2`                                                | Poll interval (seconds) |
| `MAX_TRIES`       | `120`                                              | Max polling tries |

---

## 📄 Output (CSV)

A CSV is generated with:

```
file,sha256,code_id,data_hash,txhash
pg721.wasm,3d1f...c1,42,62ba5f...2d16,6E825F...F1E0
```

- `code_id` is extracted from `logs`, `raw_log`, or the `wait_tx` response.
- `data_hash` comes from `q wasm code-info <code_id>` or the `code_checksum` event.

---

## ✅ Manual verification

- Query a transaction by hash:
```bash
wasmd q tx <TXHASH> --node $RPC -o json
curl -s \"$RPC/tx?hash=0x<TXHASH>\" | jq
```

- Inspect uploaded code:
```bash
wasmd q wasm code-info <CODE_ID> -o json
```

- List recent `MsgStoreCode`:
```bash
curl -s \"$RPC/tx_search?query=\\\"message.action='/cosmwasm.wasm.v1.MsgStoreCode'\\\"&page=1&per_page=50\" | jq
```

---

## 🧩 Troubleshooting

### `code: 13 — insufficient fee`
The node requires a **higher min-gas-price**. The script already:
1) reads `required: N upasg` from `raw_log`,
2) retries once using `--gas <estimate> --fees Nupasg`.

Manual example:
```bash
wasmd tx wasm store ./contracts/artifacts/contract.wasm \
  --from $KEY --chain-id $CHAIN_ID --node $RPC \
  --gas 5012515 --fees 62656438upasg -y -o json
```

### `tx not found` / timeouts
- Ensure the tx **was not rejected** (e.g., insufficient fee).
- Check RPC sync (`/status`) and `tx_search`.
- Some RPCs disable features; try another RPC if needed.

### `tx parse error` (wire type…)
- Version mismatch between your CLI and the chain.
- Try the chain’s own binary or align `wasmd`/Cosmos SDK versions.

### `BROADCAST_MODE block` unsupported
- Use `sync`/`async` and let the script wait for inclusion.

---

## 🔁 Can `code_id` be reset to 1?

No on a running network. `code_id` is **global and monotonic**.
It resets only if:
- A **new chain** (new `genesis`) starts, or
- You completely reset your **local** chain.

Public testnets cannot be “reset” on demand.

---

## 🔒 Security

- Keep keys safe (keyring/hardware wallet recommended for production).
- Know the node’s `min-gas-prices` to avoid mass rejections.
- Verify checksums (`sha256`) and `data_hash` after uploads.

---

## 🧪 One-liner

```bash
BIN=wasmd CHAIN_ID=passage-2-testnet \
RPC=https://tendermint-pasg.testnet.us.nodefleet.net:443 \
DENOM=upasg KEY=contracts-wallet \
ARTIFACTS_DIR=contracts/artifacts \
GAS_PRICES=12.5upasg GAS_ADJ=1.4 \
./upload_artifacts.sh
```

---

## 📚 License

Provided “as is”, without warranty. Use at your own risk and follow your network’s policies.
