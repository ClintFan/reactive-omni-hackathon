#!/usr/bin/env python3
"""Find all four public transactions for a completed run. Output is a verifier manifest."""

import argparse
import json
from pathlib import Path
import sys
import time

from verify_arbitrage import BASE, UNI, LASNA, SETTLED, OPPORTUNITY, NETWORKS, cast, check, rpc, topic


def first_match(chain, emitter, topics, cursor, head):
    # The default Base Sepolia RPC rejects eth_getLogs requests spanning more than 200 blocks.
    blocks_per_request = 200 if chain == BASE else 500
    while cursor <= head:
        end = min(cursor + blocks_per_request - 1, head)
        events = rpc(chain, "eth_getLogs", {
            "address": emitter, "topics": topics, "fromBlock": hex(cursor), "toBlock": hex(end)
        })
        matches = [event for event in events if not event.get("removed", False)]
        if matches:
            return matches[0], end + 1
        cursor = end + 1
    return None, cursor


def collect(run, wait):
    for chain in NETWORKS:
        check(int(rpc(chain, "eth_chainId"), 16) == chain, f"Wrong RPC for chain {chain}")
    manifest = {key: run[key] for key in (
        "basePool", "uniPool", "strategy", "baseReceiver", "uniReceiver", "sourceChain", "sourceTx"
    )}
    cursor = {chain: int(run["startBlocks"][str(chain)]) for chain in NETWORKS}
    # A callback or decision can only be emitted after its contract was deployed.
    for chain, contract in ((BASE, "baseReceiver"), (UNI, "uniReceiver"), (LASNA, "strategy")):
        deployed = run.get("steps", {}).get(contract, {}).get("blockNumber")
        if deployed is not None:
            cursor[chain] = max(cursor[chain], int(deployed))
    deadline = time.monotonic() + wait
    request_topic = cast("sig-event", OPPORTUNITY)
    settled_topic = cast("sig-event", SETTLED)
    opportunity = None
    while True:
        if opportunity is None:
            request, cursor[LASNA] = first_match(LASNA, run["strategy"], [
                request_topic, None, topic(int(run["sourceChain"])), run["sourceTx"]
            ], cursor[LASNA], int(rpc(LASNA, "eth_blockNumber"), 16))
            if request:
                opportunity = request["topics"][1]
                manifest["reactiveTx"] = request["transactionHash"]
        if opportunity:
            for chain, receiver, key in ((BASE, "baseReceiver", "baseTx"), (UNI, "uniReceiver", "uniTx")):
                if key not in manifest:
                    leg, cursor[chain] = first_match(chain, run[receiver], [settled_topic, opportunity],
                                                     cursor[chain], int(rpc(chain, "eth_blockNumber"), 16))
                    if leg:
                        manifest[key] = leg["transactionHash"]
            if "baseTx" in manifest and "uniTx" in manifest:
                return manifest
        if time.monotonic() >= deadline:
            found = {key: value for key, value in manifest.items() if key.endswith("Tx")}
            raise ValueError(f"Run is incomplete. Found {json.dumps(found)}. Check the receiver's fees, "
                             "price bounds and deadline. Re-run collection to check for later deliveries.")
        time.sleep(2)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("journal", type=Path, help="Public deployment journal produced by run_arbitrage.py")
    parser.add_argument("--wait", type=int, default=120, help="Seconds to wait for new matches after scanning")
    args = parser.parse_args()
    try:
        print(json.dumps(collect(json.loads(args.journal.read_text()), args.wait), indent=2))
    except (ValueError, KeyError, OSError) as error:
        sys.exit(str(error))
