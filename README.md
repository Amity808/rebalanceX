# RebalanceX

A Uniswap v4 hook for curated liquidity where the rebalance happens inside a swap.

A curator signs a target range off-chain. Any swapper can attach that signature to their swap, and the
hook moves the LP position to the new range in `beforeSwap`, before the trade fills. The swapper pays a
lower fee for carrying it. There is no separate rebalance transaction for bots to sandwich, and LPs
don't pay the gas.

Built for the Active Management & Curated Liquidity track by team Amityclev.

- [Why](#why)
- [How it works](#how-it-works)
- [Quick start](#quick-start)
- [Contract interface](#contract-interface)
- [Curator](#curator)
- [Simulation](#simulation)
- [Limitations](#limitations)

## Why

Active LP strategies usually depend on a keeper that sends rebalance transactions. That costs LPs in
three ways:

- **Sandwiching.** The rebalance is a public transaction, and bots trade around it.
- **Gas.** LPs pay for every move, so keepers rebalance less often than they should.
- **Stale ranges.** Between rebalances the range lags the market, and arbitrageurs trade against old
  prices (LVR).

An arbitrageur already sends a transaction whenever the pool is off-price. RebalanceX lets that
transaction carry the rebalance as well.

## How it works

```mermaid
sequenceDiagram
    participant C as Curator (off-chain)
    participant A as Arbitrageur
    participant PM as PoolManager
    participant H as RebalanceX hook

    C->>C: model picks range + fees
    C-->>A: signed RebalanceVector (EIP-712)
    A->>PM: swap(key, params, hookData = vector + sig)
    PM->>H: beforeSwap
    H->>H: verify signature, nonce, deadline, bounds
    H->>PM: remove position
    H->>PM: add position at new range
    H->>PM: mint/burn ERC-6909 for leftovers
    H-->>PM: rebalancerFee | OVERRIDE_FEE_FLAG
    PM->>PM: swap fills against the new range
```

1. **LP vault.** LPs deposit into the hook and receive shares. The hook owns one position per pool.
   Adding liquidity to the pool directly reverts.
2. **Signed vector.** The curator signs a `RebalanceVector`:

   ```solidity
   struct RebalanceVector {
       PoolId poolId;
       int24  tickLower;      // new range
       int24  tickUpper;
       int24  refTick;        // pool tick seen when signing
       uint24 fee;            // base fee for later swaps
       uint24 rebalancerFee;  // fee for the swap that executes this vector
       uint64 nonce;
       uint64 deadline;
   }
   ```

3. **In-swap rebalance.** A swap with the vector in `hookData` triggers the rebalance in `beforeSwap`.
   The hook removes its position, re-adds as much as the balances allow at the new range, and keeps the
   rest as ERC-6909 claims on the PoolManager.
4. **Fees.** That swap is charged `rebalancerFee`. Swaps without a vector are charged the curator's
   latest base `fee`. Pools must be created with `LPFeeLibrary.DYNAMIC_FEE_FLAG`.

Anyone can copy a signature from the mempool and submit it. That's fine: whoever lands it first does the
rebalance, and the LPs get the same result.

### Safety checks

| Attack | Check |
|---|---|
| Replay a used vector | `nonce` must be greater than the last one used |
| Pick an older vector that pays more | using any newer vector cancels all older ones; the curator can also call `invalidateNonces` |
| Submit an old vector | `deadline` |
| Edit the range or the discount | the EIP-712 signature covers every field |
| Move the price, then rebalance in the same tx | current tick must be within `maxRefDeviation` of `refTick` |
| Curator moves liquidity far away | `maxCenterShift`, `minWidth` / `maxWidth`, tick alignment, `fee <= 10%`, `rebalancerFee <= fee` |
| Add liquidity around the vault | `beforeAddLiquidity` reverts for everyone but the hook |

The curator is trusted to choose ranges within these bounds. It can't move funds out, and LPs can
always withdraw.

## Quick start

Requires [Foundry](https://book.getfoundry.sh/getting-started/installation) (stable).

```bash
git clone --recurse-submodules <this repo>
cd <repo>
forge test --match-contract RebalanceXTest -vv
```

If you cloned without submodules, run `git submodule update --init --recursive` first.

### Test the Python curator end to end

`test_pythonCuratorEndToEnd` runs `curator/curator.py` through ffi to sign a vector, then executes it
on-chain. It is skipped unless `CURATOR_PYTHON` points to a Python 3.9+ with `eth-account` installed:

```bash
pip install eth-account
CURATOR_PYTHON=$(which python3) forge test --match-test test_pythonCuratorEndToEnd
```

### Run the demo on a local chain

```bash
anvil
```

In another terminal:

```bash
PK=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80   # anvil account 0
forge script script/testing/00_DeployV4.s.sol --rpc-url http://localhost:8545 --private-key $PK --broadcast
forge script script/RebalanceXDemo.s.sol     --rpc-url http://localhost:8545 --private-key $PK --broadcast
```

The demo deploys two tokens and the hook, creates a pool, deposits liquidity, moves the price, then
sends a swap carrying a signed vector. Expected output:

```
1. after LP deposit        range [-600, 660]   base fee 3000
2. after price move        pool tick -395, range unchanged
3. after rebalance swap    range [-720, 540]   base fee 5000   nonce 1
```

On a testnet the script uses the canonical v4 deployments. Set `CURATOR_PK` to your curator key.

## Contract interface

### Deployment

The hook address must carry the `BEFORE_INITIALIZE`, `AFTER_INITIALIZE`, `BEFORE_ADD_LIQUIDITY` and
`BEFORE_SWAP` flags. `script/RebalanceXDemo.s.sol` shows how to mine it with `HookMiner`.

| Constructor argument | Meaning | Demo value |
|---|---|---|
| `_poolManager` | v4 PoolManager | |
| `_owner` | can change the curator | deployer |
| `_curator` | key that signs vectors | |
| `_maxCenterShift` | max ticks the range center can move per rebalance | 1200 |
| `_minWidth` / `_maxWidth` | allowed range width in ticks | 240 / 6000 |
| `_maxRefDeviation` | max distance between pool tick and `refTick` | 120 |
| `_initialHalfWidth` | half-width of the first range around the initial price | 600 |
| `_initialFee` | starting base fee in pips | 3000 |

### LPs

```solidity
function deposit(PoolKey calldata key, uint128 liquidity, uint256 max0, uint256 max1)
    external returns (uint256 shares);

function withdraw(PoolKey calldata key, uint256 shares, uint256 min0, uint256 min1)
    external returns (uint256 amount0, uint256 amount1);
```

`deposit` pulls tokens with `transferFrom`, so approve the hook first. A depositor also pays in their
share of any idle balance, so existing LPs aren't diluted.

### Curator and owner

```solidity
function invalidateNonces(PoolId poolId, uint64 upTo) external;  // curator only
function setCurator(address curator) external;                   // owner only
```

### Swappers

Sign the vector's EIP-712 digest (domain name `RebalanceX`, version `1`) and pass it as `hookData`:

```solidity
bytes32 digest = hook.hashRebalance(vector);
(uint8 v, bytes32 r, bytes32 s) = vm.sign(curatorKey, digest);   // or curator/curator.py
bytes memory hookData = abi.encode(vector, abi.encodePacked(r, s, v));

swapRouter.swapExactTokensForTokens({
    amountIn: amountIn,
    amountOutMin: minOut,
    zeroForOne: zeroForOne,
    poolKey: key,
    hookData: hookData,
    receiver: msg.sender,
    deadline: block.timestamp
});
```

Empty `hookData` is a normal swap at the base fee.

### Gas

A swap that carries a rebalance costs about 382k gas, compared with 67k for a normal swap. Most of the
difference goes to initialising the new tick boundaries. The `rebalancerFee` discount needs to cover it.

## Curator

`curator/curator.py` builds and signs vectors from Binance 1-minute candles:

- range: external price +/- 3 sigma
- base fee: rises with volatility and with the gap between pool price and market price
- rebalancer fee: 20% of the base fee

```bash
pip install eth-account requests
CURATOR_PK=0x... python3 curator/curator.py --hook <hook> --pool-id <id> --ref-tick <current tick> \
    --nonce 1 --chain-id <chain id> --symbol ETHUSDC
```

It prints the vector, the signature and the `hookData` to pass to the swap. Use `--price` and `--sigma`
to run without network access.

## Simulation

`curator/backtest.py` (standard library only) compares three strategies:

- **Fixed range:** never moves.
- **Keeper:** rebalances with separate transactions, paying gas and a sandwich loss.
- **RebalanceX:** rebalances inside the arbitrage swap, which pays the discounted fee.

It follows the hook's mechanics: the rebalance happens at the pool's current price, re-added liquidity
is limited by whichever token runs short, and the leftovers stay idle.

```bash
python3 curator/backtest.py                                  # defaults below
python3 curator/backtest.py --gas-usd 0.05 --sandwich-bps 0  # cheap L2, no sandwiching
python3 curator/backtest.py --csv prices.csv                 # your own price series
```

Defaults: 30 days of synthetic prices at 4% daily volatility, $1M liquidity, 0.3% fee, and $5 gas plus
a 5 bps sandwich loss per keeper rebalance. Value compared with just holding the tokens:

| Strategy                 | seed 7 | seed 1 | seed 2 | seed 3 |
|--------------------------|--------|--------|--------|--------|
| Fixed range              | +57k   | +110k  | +214k  | +74k   |
| Keeper                   | +220k  | +91k   | +163k  | +210k  |
| RebalanceX (same fee)    | +248k  | +126k  | +235k  | +227k  |

What this shows:

- At the same fee, RebalanceX beats the keeper in every run, by roughly the keeper's gas and sandwich
  costs (about 2 to 3.5% of capital per month here).
- With cheap gas and no sandwiching, the difference is close to zero.
- The volatility-based fee rule did not beat a well-chosen fixed fee (it lost at a 0.6% fixed fee). It
  needs calibrating before we claim anything for it.

These are synthetic prices, not historical data.

## Project layout

```
src/RebalanceX.sol             hook and LP vault
test/RebalanceX.t.sol          tests
script/RebalanceXDemo.s.sol    deploy and run a rebalancing swap
curator/curator.py             signs vectors from market data
curator/backtest.py            LP PnL simulation
```

## Limitations

- After a rebalance, tokens that don't fit the new range's ratio stay idle until the next one.
- ERC-20 pairs only (no native ETH), and one curator per hook.
- The simulation uses synthetic prices.
- Not audited.

## Roadmap

- Swap to the right token ratio during the rebalance, so idle balances go back to work
- Run the simulation on historical ETH/USDC data
- Calibrate the dynamic fee rule against lost volume
- Reduce the gas cost of an in-swap rebalance
- Public testnet deployment with a live curator

## License

MIT. Built on [uniswapfoundation/v4-template](https://github.com/uniswapfoundation/v4-template).
