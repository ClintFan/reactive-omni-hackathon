#!/usr/bin/env python3
"""Deploy and trigger the controlled three-testnet arbitrage run. Resume with the same journal."""

import argparse
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

from verify_arbitrage import BASE, UNI, LASNA, NETWORKS, SYSTEM


ROOT = Path(__file__).resolve().parents[1]
BASE_PROXY = "0x476F44b11F5C942c58f4c8E3d0300E5710743585"
UNI_PROXY = "0x775c9b990ade401060b78d0e98684eef8d2466c1"
SIZE = 1_000_000
AGE = 300
CAST = os.environ.get("CAST", "cast")
FORGE = os.environ.get("FORGE", "forge")


def cli(*args):
    result = subprocess.run(list(map(str, args)), cwd=ROOT, capture_output=True, text=True, timeout=120)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or f"{Path(args[0]).name} failed")
    return result.stdout.strip()


def endpoint(chain):
    setting, default, _, _ = NETWORKS[chain]
    return os.environ.get(setting, default)


def rpc(chain, method, *params):
    data = json.dumps({"id": 1, "jsonrpc": "2.0", "method": method, "params": params}).encode()
    request = urllib.request.Request(endpoint(chain), data, {"Content-Type": "application/json", "User-Agent": "track-one/1"})
    with urllib.request.urlopen(request, timeout=30) as response:
        body = json.load(response)
    if "error" in body:
        raise RuntimeError(f"{chain} {method}: {body['error']['message']}")
    return body["result"]


def write_atomic(path, content):
    temp = path.with_suffix(path.suffix + ".tmp")
    temp.write_text(content)
    temp.replace(path)


def bytes_hex(value, size=None):
    pattern = r"0x[0-9a-fA-F]+" if size is None else rf"0x[0-9a-fA-F]{{{size * 2}}}"
    if not re.fullmatch(pattern, value) or len(value) % 2:
        raise ValueError("Expected a hexadecimal value of the specified size")
    return value.lower()


def calldata(signature, *args):
    return cli(CAST, "calldata", signature, *args)


class Run:
    def __init__(self, args):
        self.args = args
        self.path = args.journal
        self.wallet = ["--keystore", args.keystore.resolve(), "--password-file", args.password_file.resolve()]
        self.owner = bytes_hex(cli(CAST, "wallet", "address", *self.wallet), 20)
        # Keep resumptions compatible with journals created before the public fee estimate changed.
        saved = json.loads(self.path.read_text()) if self.path.exists() else {}
        default_funding = saved.get("config", {}).get("strategyFundingWei", 130_000_000_000_000_000)
        self.prefund = int(os.environ.get("LASNA_PREFUND_WEI", default_funding))
        self.receiver_fund = int(os.environ.get("RECEIVER_PREFUND_WEI", "100000000000000"))
        if min(self.prefund, self.receiver_fund) <= 0:
            raise ValueError("Native fee prefunding must be positive")
        for chain in NETWORKS:
            if int(rpc(chain, "eth_chainId"), 16) != chain:
                raise ValueError(f"RPC chain ID mismatch for {chain}")
        self.proxies = {BASE: bytes_hex(BASE_PROXY, 20), UNI: bytes_hex(args.uni_proxy, 20)}
        for chain, address in {**self.proxies, LASNA: SYSTEM}.items():
            if rpc(chain, "eth_getCode", address, "latest") in ("0x", "0x0"):
                raise ValueError(f"No deployed code at service {address} on chain {chain}")
        config = {"owner": self.owner, "baseProxy": self.proxies[BASE], "uniProxy": self.proxies[UNI],
                  "strategyFundingWei": self.prefund, "receiverFundingWei": self.receiver_fund}
        if saved:
            self.state = saved
            if self.state["config"] != config:
                raise ValueError("Wallet, proxy or fee funding differs from the existing run journal")
        else:
            for chain in NETWORKS:
                balance = int(rpc(chain, "eth_getBalance", self.owner, "pending"), 16)
                if balance <= (self.prefund if chain == LASNA else self.receiver_fund):
                    raise ValueError(f"Fund deployer {self.owner} on chain {chain} for deployment gas and native fees")
            self.state = {"config": config, "steps": {}, "startBlocks": {
                str(chain): int(rpc(chain, "eth_blockNumber"), 16) for chain in NETWORKS}}
            self.save()

    def save(self):
        write_atomic(self.path, json.dumps(self.state, indent=2) + "\n")

    def transact(self, name, chain, to, data, value=0):
        steps = self.state["steps"]
        # Binding the exact destination/calldata/value prevents a changed build or command from replacing an old step.
        intent = hashlib.sha256(json.dumps([chain, to, data.lower(), value]).encode()).hexdigest()
        signed_path = self.path.with_name(f".{self.path.name}.{name}.signed")
        if name not in steps:
            call = {"from": self.owner, "data": data, "value": hex(value)}
            if to:
                call["to"] = to
            gas = int(rpc(chain, "eth_estimateGas", call), 16)
            nonce = int(rpc(chain, "eth_getTransactionCount", self.owner, "pending"), 16)
            raw = bytes_hex(cli(CAST, "mktx", "--rpc-url", endpoint(chain), "--chain", chain, "--nonce", nonce,
                                "--gas-limit", (gas * 125 + 99) // 100, "--value", value, *self.wallet,
                                *([to, data] if to else ["--create", data])))
            tx_hash = bytes_hex(cli(CAST, "keccak", raw), 32)
            # The signed bytes are stored locally before the first RPC write. A retry sends the very same tx.
            write_atomic(signed_path, raw)
            steps[name] = {"chainId": chain, "txHash": tx_hash, "nonce": nonce, "intent": intent}
            self.save()
        step = steps[name]
        if intent != step["intent"]:
            raise ValueError(f"{name} differs from the saved transaction")
        tx_hash = step["txHash"]
        receipt = rpc(chain, "eth_getTransactionReceipt", tx_hash)
        if receipt is None:
            if not signed_path.exists():
                raise RuntimeError(f"Missing receipt and recovery bytes for {name} {tx_hash}. Check canonical chain.")
            if rpc(chain, "eth_getTransactionByHash", tx_hash) is None:
                raw = signed_path.read_text().strip()
                if cli(CAST, "keccak", raw).lower() != tx_hash:
                    raise ValueError(f"Invalid recovery bytes for {name}")
                print(f"Broadcasting {name} on {chain}: {tx_hash}", flush=True)
                try:
                    if rpc(chain, "eth_sendRawTransaction", raw).lower() != tx_hash:
                        raise ValueError("RPC returned a different transaction hash")
                except RuntimeError as error:
                    if "already known" not in str(error).lower():
                        raise
            end = time.monotonic() + self.args.timeout
            while receipt is None and time.monotonic() < end:
                receipt = rpc(chain, "eth_getTransactionReceipt", tx_hash)
                if receipt is None:
                    time.sleep(2)
        if receipt is None:
            raise RuntimeError(f"Pending {name} {tx_hash}. Resume with the same journal.")
        if int(receipt["status"], 16) != 1:
            raise RuntimeError(f"Reverted {name} {tx_hash}. Inspect the receipt before starting a new run.")
        step["blockNumber"] = int(receipt["blockNumber"], 16)
        if to is None:
            self.state[name] = bytes_hex(receipt["contractAddress"], 20)
        self.save()
        # Retain checkpointed hash and receipts metadata; mined transactions no longer need signing data.
        signed_path.unlink(missing_ok=True)
        return step

    def deploy(self, name, chain, artifact, signature, args, value=0):
        bytecode = json.loads((ROOT / "out" / artifact).read_text())["bytecode"]["object"]
        params = cli(CAST, "abi-encode", "f" + signature, *args)
        self.transact(name, chain, None, bytecode + params[2:], value)
        return self.state[name]

    def call_words(self, signature, *args):
        data = calldata(signature, *args)
        raw = bytes.fromhex(rpc(LASNA, "eth_call", {"to": self.state["strategy"], "data": data}, "latest")[2:])
        if not raw or len(raw) % 32:
            raise RuntimeError(f"Invalid strategy result for {signature}")
        return [int.from_bytes(raw[i:i+32], "big") for i in range(0, len(raw), 32)]

    def trigger(self):
        steps = self.state["steps"]
        # Resume an already signed source transaction without ever creating a second price-moving swap.
        if "triggerUni" not in steps:
            if self.call_words("opportunityId()")[0]:
                raise RuntimeError("An existing opportunity was already requested. Inspect ArbitrageRequested before another run.")
            seeds = [key for key in steps if key.startswith("seedBase")]
            name = seeds[-1] if seeds else "seedBase1"
            if seeds and "blockNumber" in steps[name]:
                seed_block = rpc(BASE, "eth_getBlockByNumber", hex(steps[name]["blockNumber"]), False)
                now = int(rpc(LASNA, "eth_getBlockByNumber", "latest", False)["timestamp"], 16)
                if now > int(seed_block["timestamp"], 16) + AGE - 30:
                    # Refresh a long-interrupted observation with one micro-unit, preserving the earlier price movement.
                    name = f"seedBase{len(seeds)+1}"
            qty = SIZE if name == "seedBase1" else 1
            seed = self.transact(name, BASE, self.state["basePool"], calldata("buy(uint256,uint256)", qty, 110*SIZE))
            expiry = time.monotonic() + self.args.timeout
            print(f"Waiting for Base quote from block {seed['blockNumber']} on Lasna", flush=True)
            while True:
                _, _, observed, origin_block, _ = self.call_words("quotes(uint256)", BASE)
                if observed and origin_block >= seed["blockNumber"]:
                    now = int(rpc(LASNA, "eth_getBlockByNumber", "latest", False)["timestamp"], 16)
                    if now + 30 > observed + AGE:
                        raise RuntimeError("The Base quote is close to expiry. Resume to refresh it.")
                    break
                if time.monotonic() >= expiry:
                    raise TimeoutError("Base quote has not arrived. Check Lasna funding and resume with the same journal.")
                time.sleep(2)
        source = self.transact("triggerUni", UNI, self.state["uniPool"], calldata("buy(uint256,uint256)", 100*SIZE, 12_000*SIZE))
        self.state.update(sourceChain=UNI, sourceTx=source["txHash"])
        self.save()
        print(f"Unichain trigger {source['txHash']}\nRun journal: {self.path}", flush=True)

    def execute(self):
        cli(FORGE, "build", "src/DemoArbitragePool.sol", "src/TrackOneArbitrage.sol")
        pool_art = "DemoArbitragePool.sol/DemoArbitragePool.json"
        base = self.deploy("basePool", BASE, pool_art, "(uint256,uint256)", [1000*SIZE, 100000*SIZE])
        uni = self.deploy("uniPool", UNI, pool_art, "(uint256,uint256)", [1000*SIZE, 100000*SIZE])
        strategy = self.deploy("strategy", LASNA, "TrackOneArbitrage.sol/TrackOneArbitrage.json",
                               "(address,address,uint256,uint256,uint256,uint256)", [base, uni, SIZE, SIZE, 2*SIZE, AGE], self.prefund)
        for chain, label, pool in [(BASE, "base", base), (UNI, "uni", uni)]:
            receiver = self.deploy(label+"Receiver", chain, "TrackOneArbitrage.sol/ArbitrageLegReceiver.json",
                                   "(address,address,address)", [self.proxies[chain], strategy, pool], self.receiver_fund)
            for party, account, asset, quote in [("Trader", self.owner, 200*SIZE, 20000*SIZE),
                                                ("Receiver", receiver, 10*SIZE, 1000*SIZE)]:
                self.transact(label+"Fund"+party, chain, pool, calldata("fund(address,uint256,uint256)", account, asset, quote))
        self.transact("activate", LASNA, strategy, calldata("activate(address,address)", self.state["baseReceiver"], self.state["uniReceiver"]))
        self.trigger()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--broadcast", action="store_true", required=True, help="sign and send testnet transactions")
    parser.add_argument("--keystore", required=True, type=Path, help="encrypted Foundry keystore file")
    parser.add_argument("--password-file", required=True, type=Path)
    parser.add_argument("--uni-proxy", default=UNI_PROXY, help="Omni callback proxy on Unichain Sepolia")
    parser.add_argument("--journal", type=Path, default=ROOT/"broadcast/track-one/run.json")
    parser.add_argument("--timeout", type=int, default=180, help="seconds to wait per receipt or observation")
    args = parser.parse_args()
    if not args.keystore.is_file() or not args.password_file.is_file() or args.timeout < 1:
        parser.error("Supply readable wallet files and a positive timeout")
    os.umask(0o077)
    args.journal = args.journal.resolve()
    args.journal.parent.mkdir(parents=True, exist_ok=True)
    with args.journal.with_suffix(args.journal.suffix+".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        Run(args).execute()


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, ValueError, subprocess.TimeoutExpired) as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(1)
