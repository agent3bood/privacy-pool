"""Broadcast the local PrivacyPool demo and print its narration with mined receipts."""

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys


PROJECT = Path(__file__).resolve().parents[1]
DEFAULT_RPC = "http://127.0.0.1:8545"
SETUP_CONTRACTS = {"PoolManager", "TestUSDC", "HookFactory", "LocalSwapRouter", "DemoLP"}
SETUP_CALLS = {"HookFactory.deployWithSalt", "PoolManager.initialize", "TestUSDC.mint"}
MARKER = re.compile(r"TX \| ([^|]+?) \| (0x[0-9a-fA-F]{40}) \| (\w+\.\w+)")


def narration(output):
    lines = output.splitlines()
    start = lines.index("== Logs ==") + 1
    script = []
    for line in lines[start:]:
        if line and not line[0].isspace():
            break
        script.append(line.strip())
    while script and not script[-1]:
        script.pop()
    return script


def user_receipts(record, liquidity_provider):
    transactions = record["transactions"]
    receipts = {r["transactionHash"]: r for r in record["receipts"]}
    if record["pending"] or len(transactions) != len(record["receipts"]):
        raise ValueError("The broadcast has pending transactions or missing receipts.")
    previous = (-1, -1)
    actions = []
    for tx in transactions:
        tx_hash = tx["hash"]
        receipt = receipts.pop(tx_hash, None)
        if receipt is None or not re.fullmatch(r"0x[0-9a-fA-F]{64}", tx_hash):
            raise ValueError(f"Missing mined receipt for transaction {tx_hash}.")
        sender = tx["transaction"]["from"].lower()
        position = (int(receipt["blockNumber"], 16), int(receipt["transactionIndex"], 16))
        if int(receipt["status"], 16) != 1 or position <= previous:
            raise ValueError(f"Transaction {tx_hash} failed or was mined out of script order.")
        if receipt["from"].lower() != sender or receipt["to"] != tx["transaction"].get("to"):
            raise ValueError(f"Receipt addresses do not match transaction {tx_hash}.")
        previous = position
        contract = tx["contractName"]
        method = f"{contract}.{(tx['function'] or '').partition('(')[0]}"
        if sender == liquidity_provider:
            if tx["transactionType"] == "CREATE" and contract in SETUP_CONTRACTS:
                continue
            if tx["transactionType"] == "CALL" and method in SETUP_CALLS:
                continue
        if tx["transactionType"] != "CALL":
            raise ValueError(f"Unexpected demo transaction {tx_hash} ({contract}).")
        actions.append((sender, method, position[0], tx_hash))
    return actions


def transcript(script, record):
    markers = {}
    actors = {}
    for index, line in enumerate(script):
        if line.startswith("TX"):
            match = MARKER.fullmatch(line)
            if not match:
                raise ValueError(f"Invalid transaction label: {line}")
            actor, address, method = match.groups()
            sender = address.lower()
            if actors.setdefault(actor, sender) != sender:
                raise ValueError(f"{actor} has inconsistent addresses in the narration.")
            markers[index] = (sender, method)
    if "LP" not in actors:
        raise ValueError("Missing the liquidity provider's transaction label.")
    actions = user_receipts(record, actors["LP"])
    if len(markers) != len(actions):
        raise ValueError(f"Found {len(markers)} transaction labels for {len(actions)} user transactions.")
    confirmed = {}
    for (index, marker), (sender, method, block, tx_hash) in zip(markers.items(), actions):
        if marker != (sender, method):
            raise ValueError(f"{script[index]} does not match {sender} calling {method} in {tx_hash}.")
        confirmed[index] = f"  Confirmed in block {block} | tx {tx_hash}"
    lines = []
    for index, line in enumerate(script):
        lines.append(line)
        if index in confirmed:
            lines.append(confirmed[index])
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rpc-url", default=DEFAULT_RPC, help="Local Anvil RPC URL")
    args = parser.parse_args()
    print("Broadcasting the demo to Anvil. The walkthrough will appear once the transactions are confirmed.", flush=True)
    result = subprocess.run(
        [
            "forge", "script", "script/Demo.s.sol:Demo", "--rpc-url", args.rpc_url,
            "--broadcast", "--unlocked", "--slow", "--non-interactive", "--color", "never", "-vv",
        ],
        cwd=PROJECT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )
    if result.returncode:
        print(result.stdout.rstrip(), file=sys.stderr)
        return result.returncode
    saved = re.search(r"^Transactions saved to:\s*(.+\.json)\s*$", result.stdout, re.MULTILINE)
    if not saved or "ONCHAIN EXECUTION COMPLETE & SUCCESSFUL" not in result.stdout:
        raise ValueError("Forge did not confirm a completed broadcast and receipt file for this run.")
    path = PROJECT / saved.group(1).strip()
    with path.open() as stream:
        record = json.load(stream)
    text = transcript(narration(result.stdout), record)
    print(f"All {len(record['receipts'])} transactions confirmed.\n\n{text}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (KeyError, TypeError, ValueError, OSError) as error:
        sys.exit(f"Demo presenter: {error}")
