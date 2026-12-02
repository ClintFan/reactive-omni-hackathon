#!/usr/bin/env python3
"""Read-only verifier for one TrackOneArbitrage run. Writes its verified report to stdout."""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import urllib.request


BASE, UNI, LASNA = 84532, 1301, 5318007
NETWORKS = {
    BASE: ("BASE_RPC_URL", "https://sepolia.base.org", "https://base-sepolia.blockscout.com/tx/", "ETH"),
    UNI: ("UNI_RPC_URL", "https://sepolia.unichain.org", "https://sepolia.uniscan.xyz/tx/", "ETH"),
    LASNA: ("LASNA_RPC_URL", "https://lasna-rpc.rnk.dev/", "https://lasna.reactscan.net/tx/", "lREACT"),
}
SYSTEM = "0x" + "88" * 20
ZERO_ADDRESS = "0x" + "00" * 20
SWAP = "Swap(address,bool,uint256,uint256,uint256,uint256,uint256)"
OPPORTUNITY = "ArbitrageRequested(bytes32,uint256,bytes32,uint256,uint256,uint256,uint256,uint256,uint256,uint256,uint256)"
SETTLED = "LegSettled(bytes32,bool,uint256,uint256)"
REQUEST = "CallbackRequest(uint256,address,address,uint8,bytes)"
EXECUTE = "executeLeg(address,bytes32,bool,uint256,uint256,uint256)"


def check(condition, message):
    if not condition:
        raise ValueError(message)


def cast(*args):
    executable = os.environ.get("CAST", "cast")
    return subprocess.check_output([executable, *map(str, args)], text=True).strip().lower()


def rpc(chain, method, *params):
    env, default, _, _ = NETWORKS[chain]
    data = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    request = urllib.request.Request(os.environ.get(env, default), data, {
        "Content-Type": "application/json", "User-Agent": "TrackOneArbitrage-ReceiptVerifier/1.0",
    })
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            result = json.load(response)
    except OSError as error:
        raise ValueError(f"{method} failed on chain {chain}. Check connectivity and {env}.") from error
    check(result.get("result") is not None, f"No {method} result on chain {chain}: {result.get('error')}")
    return result["result"]


def utc(seconds):
    return datetime.fromtimestamp(seconds, timezone.utc).isoformat().replace("+00:00", "Z")


def load_stage(chain, tx_hash):
    receipt = rpc(chain, "eth_getTransactionReceipt", tx_hash)
    check(receipt["transactionHash"].lower() == tx_hash and int(receipt["status"], 16) == 1,
          f"Missing successful receipt for {tx_hash}")
    block = rpc(chain, "eth_getBlockByNumber", receipt["blockNumber"], False)
    position = int(receipt["transactionIndex"], 16)
    check(block["hash"].lower() == receipt["blockHash"].lower() and block["transactions"][position].lower() == tx_hash,
          f"Receipt not in canonical block for {tx_hash}")
    time = int(block["timestamp"], 16)
    stage = {
        "chainId": chain, "hash": tx_hash, "explorer": NETWORKS[chain][2] + tx_hash,
        "blockNumber": int(block["number"], 16), "blockHash": block["hash"],
        "timestamp": time, "utc": utc(time), "status": 1,
        "gasUsed": int(receipt["gasUsed"], 16), "feeCurrency": NETWORKS[chain][3],
        "transactionTo": receipt["to"],
    }
    if receipt.get("effectiveGasPrice") is not None:
        stage["executionFeeWei"] = str(stage["gasUsed"] * int(receipt["effectiveGasPrice"], 16))
    if receipt.get("l1Fee") is not None:
        stage["reportedL1FeeWei"] = str(int(receipt["l1Fee"], 16))
    return receipt, stage


def one_log(receipt, emitter, topics, index=None):
    matches = [log for log in receipt["logs"] if log["address"].lower() == emitter
               and [topic.lower() for topic in log["topics"]][:len(topics)] == topics
               and not log.get("removed", False) and (index is None or int(log["logIndex"], 16) == index)]
    check(len(matches) == 1, f"Expected one matching event from {emitter} in {receipt['transactionHash']}")
    return matches[0]


def uints(log, count):
    raw = bytes.fromhex(log["data"][2:])
    check(len(raw) == count * 32, "Unexpected event data length")
    return [int.from_bytes(raw[i:i + 32], "big") for i in range(0, len(raw), 32)]


def topic(value):
    return f"0x{value:064x}"


def verify(manifest):
    for name, size in (("basePool", 40), ("uniPool", 40), ("baseReceiver", 40), ("uniReceiver", 40),
                       ("strategy", 40), ("sourceTx", 64), ("reactiveTx", 64), ("baseTx", 64), ("uniTx", 64)):
        check(re.fullmatch(r"0x[0-9a-fA-F]{%d}" % size, manifest[name]), f"Invalid {name}")
        manifest[name] = manifest[name].lower()
    source_chain = int(manifest["sourceChain"])
    check(source_chain in (BASE, UNI), "sourceChain must be 84532 or 1301")
    for chain in NETWORKS:
        check(int(rpc(chain, "eth_chainId"), 16) == chain, f"Wrong RPC for chain {chain}")

    pools = {BASE: manifest["basePool"], UNI: manifest["uniPool"]}
    receivers = {BASE: manifest["baseReceiver"], UNI: manifest["uniReceiver"]}
    strategy = manifest["strategy"]
    topics = {event: cast("sig-event", event) for event in (SWAP, OPPORTUNITY, SETTLED, REQUEST)}
    source, first = load_stage(source_chain, manifest["sourceTx"])
    reactive, decision = load_stage(LASNA, manifest["reactiveTx"])
    check(reactive["to"].lower() == SYSTEM, "Unexpected Lasna system destination")

    opportunity = one_log(reactive, strategy, [topics[OPPORTUNITY]])
    index, buy, sell, size, max_in, min_out, estimated_net, deadline = uints(opportunity, 8)
    check({buy, sell} == {BASE, UNI} and size > 0, "Unexpected trade pair or amount")
    check(0 < estimated_net <= min_out - max_in, "Inconsistent estimated net spread")
    encoded = cast("abi-encode", "f(uint256,address,uint256,bytes32,uint256)",
                   LASNA, strategy, source_chain, first["hash"], index)
    event_id = cast("keccak", encoded)
    check(opportunity["topics"][1:] == [event_id, topic(source_chain), first["hash"]],
          "Opportunity ID or indexed source transaction does not match the original log")
    if reactive.get("refTx") is not None:
        check(reactive["refTx"].lower() == first["hash"] and int(reactive["refChainId"], 16) == source_chain
              and int(reactive["refEventIndex"], 16) == index, "Lasna receipt refers to a different source log")
    decision["arbitrageRequestedLogIndex"] = int(opportunity["logIndex"], 16)
    source_log = one_log(source, pools[source_chain], [topics[SWAP]], index)
    asset, quote, asset_reserve, quote_reserve, observed_at = uints(source_log, 5)
    check(len(source_log["topics"]) == 3 and int(source_log["topics"][2], 16) in (0, 1), "Invalid source Swap topics")
    check(observed_at == first["timestamp"] and min(asset, quote, asset_reserve, quote_reserve) > 0,
          "Source swap values or timestamp do not match")
    first.update(logIndex=index, assetAmount=asset, quoteAmount=quote, postAssetReserve=asset_reserve,
                 postQuoteReserve=quote_reserve, observedAt=observed_at)

    legs = {}
    for chain, key in ((BASE, "baseTx"), (UNI, "uniTx")):
        buying = chain == buy
        limit = max_in if buying else min_out
        request = one_log(reactive, SYSTEM, [topics[REQUEST], topic(chain), topic(int(strategy, 16)),
                                              topic(int(receivers[chain], 16))])
        payload = cast("calldata", EXECUTE, ZERO_ADDRESS, event_id, str(buying).lower(), size, limit, deadline)
        config = cast("abi-encode", "f((uint256,address,uint64,bytes))", f"({chain},{receivers[chain]},1000000,{payload})")
        check(request["data"].lower() == cast("abi-encode", "f(uint8,bytes)", 0, config),
              f"Callback configuration or executeLeg payload mismatch on chain {chain}")

        receipt, stage = load_stage(chain, manifest[key])
        settled = one_log(receipt, receivers[chain], [topics[SETTLED], event_id, topic(int(buying))])
        quantity, payment = uints(settled, 2)
        check(quantity == size and payment > 0 and (payment <= limit if buying else payment >= limit),
              f"Amount or price bound mismatch on chain {chain}")
        swap = one_log(receipt, pools[chain], [topics[SWAP], topic(int(receivers[chain], 16)), topic(int(buying))])
        settled_asset, settled_quote, _, _, swap_time = uints(swap, 5)
        check((settled_asset, settled_quote) == (size, payment) and swap_time == stage["timestamp"] <= deadline,
              f"Pool swap or expiry mismatch on chain {chain}")
        stage.update(side="buy" if buying else "sell", assetAmount=size, quoteAmount=payment, quoteLimit=limit,
                     callbackRequestLogIndex=int(request["logIndex"], 16), poolSwapLogIndex=int(swap["logIndex"], 16),
                     legSettledLogIndex=int(settled["logIndex"], 16))
        legs[chain] = stage

    gross = legs[sell]["quoteAmount"] - legs[buy]["quoteAmount"]
    completed = max(leg["timestamp"] for leg in legs.values())
    return {
        "opportunityId": event_id, "source": first, "reactive": decision, "base": legs[BASE], "unichain": legs[UNI],
        "buyChain": buy, "sellChain": sell, "deadlineUtc": utc(deadline),
        "quoteUnitsPerToken": 1_000_000, "estimatedNetQuoteUnits": estimated_net,
        "estimatedExecutionCostQuoteUnits": min_out - max_in - estimated_net,
        "settledSellMinusBuyQuoteUnits": gross,
        "timingMethod": "Signed differences between second-resolution block timestamps on independent chains.",
        "latencySeconds": {"sourceToReactive": decision["timestamp"] - first["timestamp"],
                           "reactiveToBase": legs[BASE]["timestamp"] - decision["timestamp"],
                           "reactiveToUnichain": legs[UNI]["timestamp"] - decision["timestamp"],
                           "sourceToBothSettled": completed - first["timestamp"]},
        "feeMethod": "executionFeeWei = gasUsed × effectiveGasPrice. reportedL1FeeWei is separate when available. "
                     "Transaction gas is denominated in the network's native currency. The realized spread is in "
                     "internal quote units and includes pool fees only.",
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, epilog=(
        "JSON fields: basePool, uniPool, baseReceiver, uniReceiver, strategy, sourceChain, sourceTx, "
        "reactiveTx, baseTx, uniTx. Requires Foundry cast in PATH or CAST=/path/to/cast. "
        "RPC overrides: BASE_RPC_URL, UNI_RPC_URL, LASNA_RPC_URL."
    ))
    parser.add_argument("manifest", type=Path)
    args = parser.parse_args()
    try:
        print(json.dumps(verify(json.loads(args.manifest.read_text())), ensure_ascii=False, indent=2))
    except (OSError, ValueError, IndexError, KeyError, subprocess.SubprocessError) as error:
        sys.exit(f"Verification failed: {error}")
