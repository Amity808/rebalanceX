// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/src/utils/CurrencySettler.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {SignatureChecker} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager, SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

/// @title RebalanceX
/// @notice LP funds sit in one hook-owned position. The curator signs RebalanceVectors off-chain. A swap
/// that passes a valid vector in hookData moves the position to the signed range in beforeSwap and is
/// charged rebalancerFee instead of the base fee.
/// @dev ERC-20 pairs only.
contract RebalanceX is BaseHook, IUnlockCallback, EIP712 {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using CurrencySettler for Currency;

    struct RebalanceVector {
        PoolId poolId;
        int24 tickLower; // target range
        int24 tickUpper;
        int24 refTick; // pool tick seen by the curator when signing
        uint24 fee; // base LP fee for swaps without a vector
        uint24 rebalancerFee; // fee for the swap that executes this vector
        uint64 nonce; // must be > last used nonce
        uint64 deadline; // unix timestamp
    }

    struct PoolState {
        int24 tickLower;
        int24 tickUpper;
        uint24 fee;
        uint64 nonce;
        bool initialized;
        uint128 liquidity; // hook-owned position liquidity
        uint256 idle0; // held as ERC-6909 claims
        uint256 idle1;
        uint256 totalShares;
    }

    enum Action {
        DEPOSIT,
        WITHDRAW
    }

    struct CallbackData {
        Action action;
        address user;
        PoolKey key;
        uint256 amount; // liquidity for DEPOSIT, shares for WITHDRAW
        uint256 limit0; // max in for DEPOSIT, min out for WITHDRAW
        uint256 limit1;
    }

    bytes32 public constant REBALANCE_TYPEHASH = keccak256(
        "RebalanceVector(bytes32 poolId,int24 tickLower,int24 tickUpper,int24 refTick,uint24 fee,uint24 rebalancerFee,uint64 nonce,uint64 deadline)"
    );

    bytes32 internal constant POSITION_SALT = bytes32(0);
    uint24 public constant MAX_FEE = 100_000; // 10%

    int24 public immutable maxCenterShift;
    int24 public immutable minWidth;
    int24 public immutable maxWidth;
    int24 public immutable maxRefDeviation;
    int24 public immutable initialHalfWidth;
    uint24 public immutable initialFee;

    address public owner;
    address public curator;

    mapping(PoolId => PoolState) public pools;
    mapping(PoolId => mapping(address => uint256)) public sharesOf;

    event Rebalanced(
        PoolId indexed poolId,
        address indexed executor,
        int24 tickLower,
        int24 tickUpper,
        uint24 fee,
        uint24 rebalancerFee,
        uint64 nonce
    );
    event Deposit(PoolId indexed poolId, address indexed user, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdraw(PoolId indexed poolId, address indexed user, uint256 shares, uint256 amount0, uint256 amount1);
    event CuratorUpdated(address curator);
    event NoncesInvalidated(PoolId indexed poolId, uint64 upTo);

    error NotOwner();
    error NotCurator();
    error MustUseDynamicFee();
    error NativeNotSupported();
    error OnlyHookLiquidity();
    error PoolNotInitialized();
    error WrongPool();
    error Expired();
    error StaleNonce();
    error BadSignature();
    error BadRange();
    error ShiftTooLarge();
    error FeeTooHigh();
    error PriceDeviation();
    error Slippage();
    error ZeroAmount();
    error InsufficientShares();

    constructor(
        IPoolManager _poolManager,
        address _owner,
        address _curator,
        int24 _maxCenterShift,
        int24 _minWidth,
        int24 _maxWidth,
        int24 _maxRefDeviation,
        int24 _initialHalfWidth,
        uint24 _initialFee
    ) BaseHook(_poolManager) EIP712("RebalanceX", "1") {
        if (_minWidth <= 0 || _maxWidth < _minWidth || _initialFee > MAX_FEE) revert BadRange();
        owner = _owner;
        curator = _curator;
        maxCenterShift = _maxCenterShift;
        minWidth = _minWidth;
        maxWidth = _maxWidth;
        maxRefDeviation = _maxRefDeviation;
        initialHalfWidth = _initialHalfWidth;
        initialFee = _initialFee;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: true,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function setCurator(address _curator) external {
        if (msg.sender != owner) revert NotOwner();
        curator = _curator;
        emit CuratorUpdated(_curator);
    }

    /// @notice Invalidates all vectors with nonce <= upTo.
    function invalidateNonces(PoolId poolId, uint64 upTo) external {
        if (msg.sender != curator) revert NotCurator();
        PoolState storage s = pools[poolId];
        if (upTo <= s.nonce) revert StaleNonce();
        s.nonce = upTo;
        emit NoncesInvalidated(poolId, upTo);
    }

    function hashRebalance(RebalanceVector memory v) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(
                abi.encode(
                    REBALANCE_TYPEHASH,
                    PoolId.unwrap(v.poolId),
                    v.tickLower,
                    v.tickUpper,
                    v.refTick,
                    v.fee,
                    v.rebalancerFee,
                    v.nonce,
                    v.deadline
                )
            )
        );
    }

    function domainSeparator() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    function getRange(PoolId poolId) external view returns (int24 tickLower, int24 tickUpper) {
        PoolState storage s = pools[poolId];
        return (s.tickLower, s.tickUpper);
    }

    function _beforeInitialize(address, PoolKey calldata key, uint160) internal pure override returns (bytes4) {
        if (!LPFeeLibrary.isDynamicFee(key.fee)) revert MustUseDynamicFee();
        if (key.currency0.isAddressZero()) revert NativeNotSupported();
        return BaseHook.beforeInitialize.selector;
    }

    function _afterInitialize(address, PoolKey calldata key, uint160, int24 tick) internal override returns (bytes4) {
        int24 sp = key.tickSpacing;
        int24 lower = _floor(tick - initialHalfWidth, sp);
        int24 upper = _floor(tick + initialHalfWidth, sp) + sp;
        int24 minT = TickMath.minUsableTick(sp);
        int24 maxT = TickMath.maxUsableTick(sp);
        if (lower < minT) lower = minT;
        if (upper > maxT) upper = maxT;

        PoolState storage s = pools[key.toId()];
        s.tickLower = lower;
        s.tickUpper = upper;
        s.fee = initialFee;
        s.initialized = true;
        return BaseHook.afterInitialize.selector;
    }

    /// @dev Only the hook can add liquidity (its own calls don't trigger hooks).
    function _beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert OnlyHookLiquidity();
    }

    function _beforeSwap(address sender, PoolKey calldata key, SwapParams calldata, bytes calldata hookData)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        PoolState storage s = pools[id];
        uint24 fee = s.fee;

        if (hookData.length > 0) {
            (RebalanceVector memory v, bytes memory sig) = abi.decode(hookData, (RebalanceVector, bytes));
            _validate(key, id, s, v, sig);

            s.nonce = v.nonce;
            s.fee = v.fee;
            if (v.tickLower != s.tickLower || v.tickUpper != s.tickUpper) {
                _moveRange(key, s, v.tickLower, v.tickUpper);
            }
            fee = v.rebalancerFee;
            emit Rebalanced(id, sender, v.tickLower, v.tickUpper, v.fee, v.rebalancerFee, v.nonce);
        }

        return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, fee | LPFeeLibrary.OVERRIDE_FEE_FLAG);
    }

    function _validate(PoolKey calldata key, PoolId id, PoolState storage s, RebalanceVector memory v, bytes memory sig)
        internal
        view
    {
        if (PoolId.unwrap(v.poolId) != PoolId.unwrap(id)) revert WrongPool();
        if (block.timestamp > v.deadline) revert Expired();
        if (v.nonce <= s.nonce) revert StaleNonce();
        if (v.fee > MAX_FEE || v.rebalancerFee > v.fee) revert FeeTooHigh();

        int24 sp = key.tickSpacing;
        int24 width = v.tickUpper - v.tickLower;
        if (
            v.tickLower % sp != 0 || v.tickUpper % sp != 0 || width < minWidth || width > maxWidth
                || v.tickLower < TickMath.minUsableTick(sp) || v.tickUpper > TickMath.maxUsableTick(sp)
        ) revert BadRange();

        int24 oldCenter = (s.tickLower + s.tickUpper) / 2;
        int24 newCenter = (v.tickLower + v.tickUpper) / 2;
        if (_abs(newCenter - oldCenter) > maxCenterShift) revert ShiftTooLarge();

        (, int24 tick,,) = poolManager.getSlot0(id);
        if (_abs(tick - v.refTick) > maxRefDeviation) revert PriceDeviation();

        if (!SignatureChecker.isValidSignatureNow(curator, hashRebalance(v), sig)) revert BadSignature();
    }

    /// @dev Runs inside beforeSwap, so the PoolManager is already unlocked. Removes the position, re-adds
    /// as much as the balances allow at the new range and keeps the rest as ERC-6909 claims.
    function _moveRange(PoolKey calldata key, PoolState storage s, int24 newLower, int24 newUpper) internal {
        int256 net0;
        int256 net1;

        if (s.liquidity > 0) {
            (BalanceDelta removed,) = poolManager.modifyLiquidity(
                key,
                ModifyLiquidityParams({
                    tickLower: s.tickLower,
                    tickUpper: s.tickUpper,
                    liquidityDelta: -int256(uint256(s.liquidity)),
                    salt: POSITION_SALT
                }),
                ""
            );
            net0 = removed.amount0();
            net1 = removed.amount1();
        }

        uint256 avail0 = s.idle0 + uint256(net0);
        uint256 avail1 = s.idle1 + uint256(net1);

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(key.toId());
        // 1 wei margin per side for rounding up in modifyLiquidity
        uint128 newLiquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(newLower),
            TickMath.getSqrtPriceAtTick(newUpper),
            avail0 > 0 ? avail0 - 1 : 0,
            avail1 > 0 ? avail1 - 1 : 0
        );

        s.tickLower = newLower;
        s.tickUpper = newUpper;
        s.liquidity = newLiquidity;

        if (newLiquidity > 0) {
            (BalanceDelta added,) = poolManager.modifyLiquidity(
                key,
                ModifyLiquidityParams({
                    tickLower: newLower,
                    tickUpper: newUpper,
                    liquidityDelta: int256(uint256(newLiquidity)),
                    salt: POSITION_SALT
                }),
                ""
            );
            net0 += added.amount0();
            net1 += added.amount1();
        }

        s.idle0 = _settleNet(key.currency0, s.idle0, net0);
        s.idle1 = _settleNet(key.currency1, s.idle1, net1);
    }

    function _settleNet(Currency currency, uint256 idle, int256 net) internal returns (uint256) {
        if (net > 0) {
            poolManager.mint(address(this), currency.toId(), uint256(net));
            return idle + uint256(net);
        } else if (net < 0) {
            uint256 owed = uint256(-net);
            poolManager.burn(address(this), currency.toId(), owed);
            return idle - owed;
        }
        return idle;
    }

    /// @notice Adds liquidity to the position. The caller also pays in its share of the idle balances.
    /// Requires token approvals to this contract.
    function deposit(PoolKey calldata key, uint128 liquidity, uint256 max0, uint256 max1)
        external
        returns (uint256 shares)
    {
        if (liquidity == 0) revert ZeroAmount();
        shares = abi.decode(
            poolManager.unlock(abi.encode(CallbackData(Action.DEPOSIT, msg.sender, key, liquidity, max0, max1))),
            (uint256)
        );
    }

    function withdraw(PoolKey calldata key, uint256 shares, uint256 min0, uint256 min1)
        external
        returns (uint256 amount0, uint256 amount1)
    {
        if (shares == 0) revert ZeroAmount();
        (amount0, amount1) = abi.decode(
            poolManager.unlock(abi.encode(CallbackData(Action.WITHDRAW, msg.sender, key, shares, min0, min1))),
            (uint256, uint256)
        );
    }

    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        CallbackData memory d = abi.decode(data, (CallbackData));
        PoolState storage s = pools[d.key.toId()];
        if (!s.initialized) revert PoolNotInitialized();

        _collectFees(d.key, s);

        if (d.action == Action.DEPOSIT) return abi.encode(_deposit(d, s));
        (uint256 a0, uint256 a1) = _withdraw(d, s);
        return abi.encode(a0, a1);
    }

    function _deposit(CallbackData memory d, PoolState storage s) internal returns (uint256 shares) {
        uint256 total = s.totalShares;
        uint256 idleIn0;
        uint256 idleIn1;
        if (total == 0) {
            shares = d.amount;
        } else {
            if (s.liquidity == 0) revert PoolNotInitialized();
            shares = FullMath.mulDiv(d.amount, total, s.liquidity);
            idleIn0 = FullMath.mulDivRoundingUp(s.idle0, shares, total);
            idleIn1 = FullMath.mulDivRoundingUp(s.idle1, shares, total);
        }
        if (shares == 0) revert ZeroAmount();

        (BalanceDelta added,) = poolManager.modifyLiquidity(
            d.key,
            ModifyLiquidityParams({
                tickLower: s.tickLower,
                tickUpper: s.tickUpper,
                liquidityDelta: int256(d.amount),
                salt: POSITION_SALT
            }),
            ""
        );

        uint256 pay0 = uint256(-int256(added.amount0())) + idleIn0;
        uint256 pay1 = uint256(-int256(added.amount1())) + idleIn1;
        if (pay0 > d.limit0 || pay1 > d.limit1) revert Slippage();

        d.key.currency0.settle(poolManager, d.user, pay0, false);
        d.key.currency1.settle(poolManager, d.user, pay1, false);
        if (idleIn0 > 0) poolManager.mint(address(this), d.key.currency0.toId(), idleIn0);
        if (idleIn1 > 0) poolManager.mint(address(this), d.key.currency1.toId(), idleIn1);

        s.liquidity += uint128(d.amount);
        s.idle0 += idleIn0;
        s.idle1 += idleIn1;
        s.totalShares = total + shares;
        sharesOf[d.key.toId()][d.user] += shares;

        emit Deposit(d.key.toId(), d.user, shares, pay0, pay1);
    }

    function _withdraw(CallbackData memory d, PoolState storage s) internal returns (uint256 out0, uint256 out1) {
        PoolId id = d.key.toId();
        if (sharesOf[id][d.user] < d.amount) revert InsufficientShares();
        uint256 total = s.totalShares;

        uint128 liq = uint128(FullMath.mulDiv(s.liquidity, d.amount, total));
        uint256 idleOut0 = FullMath.mulDiv(s.idle0, d.amount, total);
        uint256 idleOut1 = FullMath.mulDiv(s.idle1, d.amount, total);

        if (liq > 0) {
            (BalanceDelta removed,) = poolManager.modifyLiquidity(
                d.key,
                ModifyLiquidityParams({
                    tickLower: s.tickLower,
                    tickUpper: s.tickUpper,
                    liquidityDelta: -int256(uint256(liq)),
                    salt: POSITION_SALT
                }),
                ""
            );
            out0 = uint256(int256(removed.amount0()));
            out1 = uint256(int256(removed.amount1()));
        }

        if (idleOut0 > 0) poolManager.burn(address(this), d.key.currency0.toId(), idleOut0);
        if (idleOut1 > 0) poolManager.burn(address(this), d.key.currency1.toId(), idleOut1);
        out0 += idleOut0;
        out1 += idleOut1;
        if (out0 < d.limit0 || out1 < d.limit1) revert Slippage();

        s.liquidity -= liq;
        s.idle0 -= idleOut0;
        s.idle1 -= idleOut1;
        s.totalShares = total - d.amount;
        sharesOf[id][d.user] -= d.amount;

        d.key.currency0.take(poolManager, d.user, out0, false);
        d.key.currency1.take(poolManager, d.user, out1, false);

        emit Withdraw(id, d.user, d.amount, out0, out1);
    }

    /// @dev Collect accrued fees into idle balances before share math.
    function _collectFees(PoolKey memory key, PoolState storage s) internal {
        if (s.liquidity == 0) return;
        (BalanceDelta fees,) = poolManager.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: s.tickLower,
                tickUpper: s.tickUpper,
                liquidityDelta: 0,
                salt: POSITION_SALT
            }),
            ""
        );
        s.idle0 = _settleNet(key.currency0, s.idle0, fees.amount0());
        s.idle1 = _settleNet(key.currency1, s.idle1, fees.amount1());
    }

    function _floor(int24 tick, int24 sp) internal pure returns (int24) {
        int24 c = tick / sp;
        if (tick < 0 && tick % sp != 0) c--;
        return c * sp;
    }

    function _abs(int24 x) internal pure returns (int24) {
        return x < 0 ? -x : x;
    }
}
