#!/usr/bin/env python3
"""Builds and signs a RebalanceX RebalanceVector.

Range: external price +/- K_WIDTH * sigma over HORIZON_MIN minutes (sigma from Binance 1m candles).
Fee: base fee scaled by volatility and by the gap between pool tick and external price.

    pip install eth-account requests
    CURATOR_PK=0x... python curator/curator.py --hook 0x... --pool-id 0x... --ref-tick -400 \
        --nonce 1 --symbol ETHUSDC --invert

Use --price and --sigma instead of --symbol to run offline.
"""

import argparse
import json
import math
import os
import time

from eth_abi import encode
from eth_account import Account
from eth_account.messages import encode_typed_data

LOG_BASE = math.log(1.0001)
K_WIDTH = 3.0
HORIZON_MIN = 60
MIN_FEE, MAX_FEE = 500, 100_000  # pips
REBATE_RATIO = 0.2
VECTOR_TYPES = "(bytes32,int24,int24,int24,uint24,uint24,uint64,uint64)"


def binance_signal(symbol: str, invert: bool, limit: int = 240):
    import requests

    url = "https://api.binance.com/api/v3/klines"
    rows = requests.get(url, params={"symbol": symbol, "interval": "1m", "limit": limit}, timeout=10).json()
    closes = [float(r[4]) for r in rows]
    if invert:
        closes = [1 / c for c in closes]
    rets = [math.log(b / a) for a, b in zip(closes, closes[1:])]
    mean = sum(rets) / len(rets)
    sigma_1m = math.sqrt(sum((r - mean) ** 2 for r in rets) / (len(rets) - 1))
    return closes[-1], sigma_1m * math.sqrt(HORIZON_MIN)


def price_to_tick(price: float, decimals0: int, decimals1: int) -> int:
    raw = price * 10 ** (decimals1 - decimals0)
    return math.floor(math.log(raw) / LOG_BASE)


def floor_to(tick: int, spacing: int) -> int:
    return (tick // spacing) * spacing


def build_vector(args, price: float, sigma: float) -> dict:
    sp = args.tick_spacing
    centre = price_to_tick(price, args.decimals0, args.decimals1)
    half = max(2 * sp, int(K_WIDTH * sigma / LOG_BASE))
    lower = floor_to(centre - half, sp)
    upper = floor_to(centre + half, sp) + sp

    # distance between pool and market, in sigmas
    staleness = abs(centre - args.ref_tick) * LOG_BASE / max(sigma, 1e-9)
    fee = int(min(MAX_FEE, max(MIN_FEE, args.base_fee * (1 + sigma / 0.01) * (1 + 0.5 * staleness))))
    return {
        "poolId": args.pool_id,
        "tickLower": lower,
        "tickUpper": upper,
        "refTick": args.ref_tick,
        "fee": fee,
        "rebalancerFee": int(fee * REBATE_RATIO),
        "nonce": args.nonce,
        "deadline": int(time.time()) + args.ttl,
    }


def typed_data(vector: dict, chain_id: int, hook: str) -> dict:
    return {
        "types": {
            "EIP712Domain": [
                {"name": "name", "type": "string"},
                {"name": "version", "type": "string"},
                {"name": "chainId", "type": "uint256"},
                {"name": "verifyingContract", "type": "address"},
            ],
            "RebalanceVector": [
                {"name": "poolId", "type": "bytes32"},
                {"name": "tickLower", "type": "int24"},
                {"name": "tickUpper", "type": "int24"},
                {"name": "refTick", "type": "int24"},
                {"name": "fee", "type": "uint24"},
                {"name": "rebalancerFee", "type": "uint24"},
                {"name": "nonce", "type": "uint64"},
                {"name": "deadline", "type": "uint64"},
            ],
        },
        "primaryType": "RebalanceVector",
        "domain": {"name": "RebalanceX", "version": "1", "chainId": chain_id, "verifyingContract": hook},
        "message": vector,
    }


def sign(vector: dict, chain_id: int, hook: str, pk: str):
    signable = encode_typed_data(full_message=typed_data(vector, chain_id, hook))
    signed = Account.sign_message(signable, pk)
    sig = signed.signature
    v = vector
    tup = (
        bytes.fromhex(v["poolId"][2:]),
        v["tickLower"],
        v["tickUpper"],
        v["refTick"],
        v["fee"],
        v["rebalancerFee"],
        v["nonce"],
        v["deadline"],
    )
    hook_data = encode([VECTOR_TYPES, "bytes"], [tup, bytes(sig)])
    digest = bytes(signed.message_hash).hex()
    return "0x" + bytes(sig).hex(), "0x" + hook_data.hex(), "0x" + digest


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--hook", required=True)
    p.add_argument("--pool-id", required=True)
    p.add_argument("--chain-id", type=int, default=31337)
    p.add_argument("--ref-tick", type=int, required=True, help="pool tick observed right now (slot0)")
    p.add_argument("--nonce", type=int, required=True, help="must exceed the hook's stored nonce")
    p.add_argument("--tick-spacing", type=int, default=60)
    p.add_argument("--decimals0", type=int, default=18)
    p.add_argument("--decimals1", type=int, default=18)
    p.add_argument("--base-fee", type=int, default=3000)
    p.add_argument("--ttl", type=int, default=60, help="seconds the vector stays valid")
    p.add_argument("--symbol", help="Binance symbol, e.g. ETHUSDC")
    p.add_argument("--invert", action="store_true", help="use 1/price (if token0 is the quote asset)")
    p.add_argument("--price", type=float, help="offline reference price (token1 per token0)")
    p.add_argument("--sigma", type=float, default=0.01, help="offline horizon volatility")
    p.add_argument("--deadline", type=int, help="override deadline (testing)")
    p.add_argument("--raw", action="store_true", help="print only hookData hex (for forge ffi)")
    args = p.parse_args()

    pk = os.environ.get("CURATOR_PK")
    if not pk:
        raise SystemExit("set CURATOR_PK")

    if args.price is not None:
        price, sigma = args.price, args.sigma
    elif args.symbol:
        price, sigma = binance_signal(args.symbol, args.invert)
    else:
        raise SystemExit("pass --symbol or --price")

    vector = build_vector(args, price, sigma)
    if args.deadline is not None:
        vector["deadline"] = args.deadline
    sig, hook_data, digest = sign(vector, args.chain_id, args.hook, pk)
    if args.raw:
        print(hook_data)
        return
    print(json.dumps({"signal": {"price": price, "sigma": sigma}, "vector": vector, "digest": digest,
                      "signature": sig, "hookData": hook_data}, indent=2))


if __name__ == "__main__":
    main()
