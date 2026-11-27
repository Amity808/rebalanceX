#!/usr/bin/env python3
"""LP PnL simulation: fixed range vs. keeper rebalancing vs. RebalanceX.

One concentrated position holds all pool liquidity. Each step the external price moves and an arb
trades the pool toward it when the gap exceeds the fee. Rebalancing works like RebalanceX._moveRange:
remove, re-add as much as the balances allow, keep the rest idle.

- passive: fixed range and fee
- keeper: rebalances after the arb in a separate tx; pays gas and a sandwich loss (bps of position value)
- rebalancex: rebalances before the arb at the pool price; the arb pays rebalancerFee on that swap

Uninformed volume earns fees only while in range and falls linearly as the fee goes up.
All parameters are flags; see --help.

    python3 curator/backtest.py
    python3 curator/backtest.py --csv prices.csv   # one price per line
"""

import argparse
import math
import random

LOG_BASE = math.log(1.0001)


# CL math
def amounts(L, s, sa, sb):
    if s <= sa:
        return L * (1 / sa - 1 / sb), 0.0
    if s >= sb:
        return 0.0, L * (sb - sa)
    return L * (1 / s - 1 / sb), L * (s - sa)


def liquidity_for(x, y, s, sa, sb):
    if s <= sa:
        return x / (1 / sa - 1 / sb)
    if s >= sb:
        return y / (sb - sa)
    return min(x / (1 / s - 1 / sb), y / (s - sa))


class Pool:
    def __init__(self, price, width_ticks, value, fee):
        self.s = math.sqrt(price)
        self.fee = fee
        self.idle_x = self.idle_y = 0.0
        self.L = 0.0
        self.sa = self.sb = None
        self.fees_y = 0.0
        self.gas = self.sandwich = 0.0
        self.rebalances = 0
        self.in_range_steps = 0
        self.idle_x, self.idle_y = value / 2 / price, value / 2
        self.width = width_ticks
        self.rebalance(price)

    def centre_price(self):
        return self.sa * self.sb

    def rebalance(self, target_price):
        x, y = amounts(self.L, self.s, self.sa, self.sb) if self.L else (0.0, 0.0)
        x += self.idle_x
        y += self.idle_y
        half = self.width / 2 * LOG_BASE
        self.sa = math.sqrt(target_price) * math.exp(-half / 2)
        self.sb = math.sqrt(target_price) * math.exp(half / 2)
        self.L = liquidity_for(x, y, self.s, self.sa, self.sb) * (1 - 1e-12)
        ux, uy = amounts(self.L, self.s, self.sa, self.sb)
        self.idle_x, self.idle_y = x - ux, y - uy
        self.rebalances += 1

    def value(self, price):
        x, y = amounts(self.L, self.s, self.sa, self.sb)
        return (x + self.idle_x) * price + y + self.idle_y

    def arb(self, ext_price, fee):
        P = self.s ** 2
        if ext_price > P / (1 - fee):
            target = math.sqrt(ext_price * (1 - fee))
        elif ext_price < P * (1 - fee):
            target = math.sqrt(ext_price / (1 - fee))
        else:
            return
        # only the part of the move inside [sa, sb] trades against liquidity
        lo, hi = max(min(self.s, target), self.sa), min(max(self.s, target), self.sb)
        if hi > lo:
            if target > self.s:
                f = self.L * (hi - lo) * fee / (1 - fee)
                self.idle_y += f
                self.fees_y += f
            else:
                f = self.L * (1 / lo - 1 / hi) * fee / (1 - fee)
                self.idle_x += f
                self.fees_y += f * ext_price
        self.s = target

    def noise(self, price, volume, fee):
        if self.sa < self.s < self.sb:
            self.in_range_steps += 1
            earned = volume * fee
            self.idle_y += earned
            self.fees_y += earned


# simulation
def gbm(p0, sigma_daily, minutes, seed):
    rnd = random.Random(seed)
    sig = sigma_daily / math.sqrt(1440)
    p, out = p0, [p0]
    for _ in range(minutes):
        p *= math.exp(rnd.gauss(-0.5 * sig * sig, sig))
        out.append(p)
    return out


def dynamic_fee(base, sigma_daily, staleness_ticks, width):
    vol_mult = 1 + sigma_daily / 0.04
    stale_mult = 1 + 0.5 * min(staleness_ticks / max(width / 2, 1), 4)
    return min(0.10, max(0.0005, base * vol_mult * stale_mult))


def run(args, prices):
    p0 = prices[0]
    passive = Pool(p0, args.width, args.capital, args.fee)
    keeper = Pool(p0, args.width, args.capital, args.fee)
    rbx = Pool(p0, args.width, args.capital, args.fee)
    rbx_static = Pool(p0, args.width, args.capital, args.fee)
    pending = {id(rbx): None, id(rbx_static): None}
    noise_per_step = args.noise_daily / 1440

    def elastic(fee):
        return noise_per_step * max(0.0, 1 - fee / args.fee_cap)

    def drifted(pool, price):
        return abs(math.log(price / pool.centre_price())) / LOG_BASE > args.trigger * args.width / 2

    for S in prices[1:]:
        passive.arb(S, passive.fee)
        passive.noise(S, elastic(passive.fee), passive.fee)

        keeper.arb(S, keeper.fee)
        keeper.noise(S, elastic(keeper.fee), keeper.fee)
        if drifted(keeper, S):
            v = keeper.value(S)
            keeper.rebalance(S)
            loss = v * args.sandwich_bps / 1e4
            keeper.idle_y -= loss + args.gas_usd
            keeper.sandwich += loss
            keeper.gas += args.gas_usd

        for pool, dynamic in ((rbx, True), (rbx_static, False)):
            stale = abs(math.log(S / pool.s ** 2)) / LOG_BASE
            if pending[id(pool)] is None and drifted(pool, S):
                pending[id(pool)] = S
            P = pool.s ** 2
            if pending[id(pool)] is not None and (S > P / (1 - pool.fee) or S < P * (1 - pool.fee)):
                pool.rebalance(S)
                base = dynamic_fee(args.fee, args.sigma, stale, args.width) if dynamic else args.fee
                pool.arb(S, base * args.rebate_ratio)
                pool.fee = base
                pending[id(pool)] = None
            else:
                pool.arb(S, pool.fee)
            pool.noise(S, elastic(pool.fee), pool.fee)

    pT = prices[-1]
    hodl = args.capital / 2 / p0 * pT + args.capital / 2
    rows = []
    for name, pool in (("Passive range", passive), ("Mempool keeper", keeper), ("RebalanceX fixed fee", rbx_static),
                       ("RebalanceX", rbx)):
        v = pool.value(pT)
        rows.append((name, v, v - hodl, pool.fees_y, pool.gas + pool.sandwich, pool.rebalances - 1,
                     100 * pool.in_range_steps / (len(prices) - 1)))
    return hodl, rows


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--csv")
    ap.add_argument("--days", type=int, default=30)
    ap.add_argument("--p0", type=float, default=3000.0)
    ap.add_argument("--sigma", type=float, default=0.04, help="daily vol")
    ap.add_argument("--seed", type=int, default=7)
    ap.add_argument("--capital", type=float, default=1_000_000)
    ap.add_argument("--width", type=int, default=1200, help="range width in ticks (~12%%)")
    ap.add_argument("--fee", type=float, default=0.003)
    ap.add_argument("--fee-cap", type=float, default=0.02, help="fee at which noise volume reaches zero")
    ap.add_argument("--rebate-ratio", type=float, default=0.2)
    ap.add_argument("--trigger", type=float, default=0.5, help="rebalance when drift > trigger * half-width")
    ap.add_argument("--noise-daily", type=float, default=2_000_000, help="uninformed volume per day (token1)")
    ap.add_argument("--gas-usd", type=float, default=5.0, help="keeper gas per rebalance")
    ap.add_argument("--sandwich-bps", type=float, default=5.0, help="keeper sandwich loss per rebalance")
    args = ap.parse_args()

    if args.csv:
        prices = [float(l) for l in open(args.csv) if l.strip()]
    else:
        prices = gbm(args.p0, args.sigma, args.days * 1440, args.seed)

    hodl, rows = run(args, prices)
    print(f"steps={len(prices)-1}  start={prices[0]:.2f}  end={prices[-1]:.2f}  HODL={hodl:,.0f}")
    print(f"{'strategy':<22}{'final value':>14}{'vs HODL':>12}{'fees earned':>13}{'gas+sandwich':>14}"
          f"{'rebalances':>12}{'in range':>10}")
    for n, v, d, f, c, r, ir in rows:
        print(f"{n:<22}{v:>14,.0f}{d:>12,.0f}{f:>13,.0f}{c:>14,.0f}{r:>12}{ir:>9.1f}%")


if __name__ == "__main__":
    main()
