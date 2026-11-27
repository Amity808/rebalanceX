# RebalanceX

Uniswap v4 hook for curated liquidity where the rebalance happens inside a swap.

Track: Active Management & Curated Liquidity. Team: Amityclev.

## Problem

Active LP strategies rebalance with standalone transactions. Those sit in the public mempool, get
sandwiched, and the LPs pay the gas. Between rebalances the range goes stale and arbitrageurs trade
against it at old prices.

## How it works

1. LPs deposit into the hook. The hook owns a single position per pool. Adding liquidity to the pool
   directly is blocked.
2. A curator runs an off-chain model and signs an EIP-712 `RebalanceVector`:
   `poolId, tickLower, tickUpper, refTick, fee, rebalancerFee, nonce, deadline`.
3. Anyone can pass a signed vector as `hookData` on a swap. In `beforeSwap` the hook checks it, removes
   the position, re-adds it at the new range, and keeps any leftover tokens as ERC-6909 claims.
4. That swap is charged `rebalancerFee`, which is lower than the base fee. This pays the swapper for
   the extra gas. Later swaps without a vector are charged the new base `fee`.

The rebalance only exists inside someone's swap, so there is no separate transaction to sandwich, and
LPs don't pay for it. The signature can be copied by anyone; whichever arbitrageur lands first does
the rebalance.

The pool must be created with `LPFeeLibrary.DYNAMIC_FEE_FLAG`. The hook returns the fee with
`OVERRIDE_FEE_FLAG` set.

## Checks on a vector

- `nonce` must be greater than the last one used, so a used vector invalidates every older one
- `deadline` must not have passed
- the signature must be from `curator` and cover every field
- ticks are aligned to the tick spacing, and the width is between `minWidth` and `maxWidth`
- the range center can't move more than `maxCenterShift` in one rebalance
- the current pool tick must be within `maxRefDeviation` of `refTick`, which stops someone moving the
  price earlier in the same transaction
- `fee <= 10%` and `rebalancerFee <= fee`

The curator can also call `invalidateNonces` to cancel vectors it has already signed.

The curator is trusted to choose ranges, but it can't take funds, and LPs can always withdraw.

## Layout

```
src/RebalanceX.sol             hook + LP vault
test/RebalanceX.t.sol          tests
script/RebalanceXDemo.s.sol    deploy + run a rebalance swap
curator/curator.py             signs vectors from Binance data
curator/backtest.py            LP PnL simulation
```

## Tests

```bash
forge test --match-contract RebalanceXTest -vv
```

`test_pythonCuratorEndToEnd` signs with `curator/curator.py` through ffi. It is skipped unless
`CURATOR_PYTHON` points to a Python with `eth-account` installed:

```bash
CURATOR_PYTHON=$(which python3) forge test --match-test test_pythonCuratorEndToEnd
```

Gas: a swap that carries a rebalance costs about 382k vs 67k for a normal swap. Most of the extra goes to
initialising the new ticks.

## Demo

```bash
anvil
PK=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80   # anvil account 0
forge script script/testing/00_DeployV4.s.sol --rpc-url http://localhost:8545 --private-key $PK --broadcast
forge script script/RebalanceXDemo.s.sol     --rpc-url http://localhost:8545 --private-key $PK --broadcast
```

The script deploys two tokens and the hook, creates the pool, deposits, moves the price, then sends a
swap with a signed vector. The logs show the range moving from [-600, 660] to [-720, 540] and the base
fee from 3000 to 5000 pips.

On a testnet the script uses the canonical v4 deployments. Set `CURATOR_PK` to the curator key.

## Curator

```bash
pip install eth-account requests
CURATOR_PK=0x... python3 curator/curator.py --hook <hook> --pool-id <id> --ref-tick <current tick> \
    --nonce 1 --chain-id <chain id> --symbol ETHUSDC
```

The range is the external price +/- 3 sigma (from 1m candles). The fee goes up with volatility and with
the gap between pool and market. Output includes the `hookData` to pass to the swap. Use `--price` and
`--sigma` to run offline.

## Simulation

`curator/backtest.py` compares a fixed range, a keeper that rebalances with separate transactions, and
RebalanceX. Defaults: 30 days of GBM at 4% daily vol, $1M liquidity, 0.3% fee, $5 gas and a 5 bps
sandwich loss per keeper rebalance.

Value vs. holding the tokens, by random seed:

| Strategy                 | seed 7 | seed 1 | seed 2 | seed 3 |
|--------------------------|--------|--------|--------|--------|
| Fixed range              | +57k   | +110k  | +214k  | +74k   |
| Keeper                   | +220k  | +91k   | +163k  | +210k  |
| RebalanceX (fixed fee)   | +248k  | +126k  | +235k  | +227k  |

With the same fee, RebalanceX comes out ahead of the keeper by roughly the keeper's gas and sandwich
costs. With L2 gas and no sandwiching (`--gas-usd 0.05 --sandwich-bps 0`), the difference is close to
zero.

The volatility-based fee rule did not beat a well-chosen fixed fee: at a 0.6% fixed fee, the dynamic
version did worse. It needs calibrating before it's worth claiming anything for it.

## Limitations

- ERC-20 pairs only, one curator per hook.
- After a rebalance, tokens that don't fit the new range's ratio stay idle until the next one. Swapping
  to the right ratio during the rebalance would fix this.
- The simulation uses synthetic prices. It still needs a run on historical data.

Based on [uniswapfoundation/v4-template](https://github.com/uniswapfoundation/v4-template).
