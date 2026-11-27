// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";
import {BaseTest} from "./utils/BaseTest.sol";
import {RebalanceX} from "../src/RebalanceX.sol";

contract RebalanceXTest is BaseTest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using EasyPosm for IPositionManager;

    int24 constant SPACING = 60;
    int24 constant MAX_SHIFT = 1200;
    int24 constant MIN_WIDTH = 240;
    int24 constant MAX_WIDTH = 6000;
    int24 constant MAX_REF_DEV = 120;
    int24 constant INIT_HALF_WIDTH = 600;
    uint24 constant INIT_FEE = 3000;

    Currency currency0;
    Currency currency1;
    PoolKey key;
    PoolId id;
    RebalanceX hook;

    uint256 curatorPk = 0xC0FFEE;
    address curator;
    address alice = makeAddr("alice");

    function setUp() public {
        deployArtifactsAndLabel();
        (currency0, currency1) = deployCurrencyPair();
        curator = vm.addr(curatorPk);

        address flags = address(
            uint160(
                Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
                    | Hooks.BEFORE_SWAP_FLAG
            ) ^ (0x4444 << 144)
        );
        deployCodeTo(
            "RebalanceX.sol:RebalanceX",
            abi.encode(
                poolManager,
                address(this),
                curator,
                MAX_SHIFT,
                MIN_WIDTH,
                MAX_WIDTH,
                MAX_REF_DEV,
                INIT_HALF_WIDTH,
                INIT_FEE
            ),
            flags
        );
        hook = RebalanceX(flags);

        key = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, SPACING, IHooks(hook));
        id = key.toId();
        poolManager.initialize(key, Constants.SQRT_PRICE_1_1);

        MockERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        hook.deposit(key, 100e18, type(uint256).max, type(uint256).max);
    }

    function _tick() internal view returns (int24 tick) {
        (, tick,,) = poolManager.getSlot0(id);
    }

    function _vector(int24 lower, int24 upper, uint24 fee, uint24 rebFee, uint64 nonce)
        internal
        view
        returns (RebalanceX.RebalanceVector memory)
    {
        return RebalanceX.RebalanceVector({
            poolId: id,
            tickLower: lower,
            tickUpper: upper,
            refTick: _tick(),
            fee: fee,
            rebalancerFee: rebFee,
            nonce: nonce,
            deadline: uint64(block.timestamp + 60)
        });
    }

    function _sign(RebalanceX.RebalanceVector memory v, uint256 pk) internal view returns (bytes memory) {
        (uint8 vv, bytes32 r, bytes32 s) = vm.sign(pk, hook.hashRebalance(v));
        return abi.encodePacked(r, s, vv);
    }

    function _hookData(RebalanceX.RebalanceVector memory v) internal view returns (bytes memory) {
        return abi.encode(v, _sign(v, curatorPk));
    }

    function _swap(bool zeroForOne, uint256 amountIn, bytes memory hookData) internal returns (BalanceDelta) {
        return swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: zeroForOne,
            poolKey: key,
            hookData: hookData,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
    }

    function _expectHookRevert(bytes4 err) internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeSwap.selector,
                abi.encodeWithSelector(err),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
    }

    /// moves the pool price down ~400 ticks
    function _drift() internal {
        _swap(true, 2e18, "");
    }

    function _positionLiquidity(int24 lower, int24 upper) internal view returns (uint128 liq) {
        (liq,,) = poolManager.getPositionInfo(id, address(hook), lower, upper, bytes32(0));
    }

    function test_initialState() public view {
        (int24 lower, int24 upper) = hook.getRange(id);
        assertEq(lower, -600);
        assertEq(upper, 660);
        assertEq(_positionLiquidity(lower, upper), 100e18);
        assertEq(hook.sharesOf(id, address(this)), 100e18);
    }

    function test_rejectsStaticFeePool() public {
        PoolKey memory k = PoolKey(currency0, currency1, 3000, SPACING, IHooks(hook));
        vm.expectRevert();
        poolManager.initialize(k, Constants.SQRT_PRICE_1_1);
    }

    function test_directLiquidityBlocked() public {
        vm.expectRevert();
        this.mintDirect();
    }

    function mintDirect() external {
        positionManager.mint(
            key, -600, 660, 1e18, type(uint256).max, type(uint256).max, address(this), block.timestamp, ""
        );
    }

    function test_inSwapRebalance_movesRange() public {
        _drift();
        int24 t = _tick();
        assertLt(t, -300);

        // re-center on the new price and raise the base fee
        int24 lower = -1020;
        int24 upper = 240;
        RebalanceX.RebalanceVector memory v = _vector(lower, upper, 5000, 500, 1);

        vm.expectEmit(true, true, false, true, address(hook));
        emit RebalanceX.Rebalanced(id, address(swapRouter), lower, upper, 5000, 500, 1);
        _swap(false, 0.5e18, _hookData(v));

        (int24 l, int24 u) = hook.getRange(id);
        assertEq(l, lower);
        assertEq(u, upper);
        assertEq(_positionLiquidity(-600, 660), 0);
        assertGt(_positionLiquidity(lower, upper), 0);

        (,, uint24 fee, uint64 nonce,,,,,) = hook.pools(id);
        assertEq(fee, 5000);
        assertEq(nonce, 1);

        (uint256 out0, uint256 out1) = hook.withdraw(key, hook.sharesOf(id, address(this)), 0, 0);
        assertGt(out0 + out1, 0);
        (,,,,, uint128 liq, uint256 idle0, uint256 idle1, uint256 total) = hook.pools(id);
        assertEq(liq, 0);
        assertEq(idle0, 0);
        assertEq(idle1, 0);
        assertEq(total, 0);
    }

    function test_rebalancerGetsFeeDiscount() public {
        // same range, only the fee changes
        uint256 snap = vm.snapshotState();
        BalanceDelta plain = _swap(true, 1e18, "");
        vm.revertToState(snap);

        RebalanceX.RebalanceVector memory v = _vector(-600, 660, 3000, 100, 1);
        BalanceDelta discounted = _swap(true, 1e18, _hookData(v));

        assertGt(discounted.amount1(), plain.amount1());
    }

    function test_curatorFeeAppliesToLaterSwaps() public {
        uint256 snap = vm.snapshotState();
        _swap(true, 0.1e18, "");
        BalanceDelta before = _swap(true, 1e18, "");
        vm.revertToState(snap);

        _swap(true, 0.1e18, _hookData(_vector(-600, 660, 20_000, 3000, 1)));
        BalanceDelta afterRaise = _swap(true, 1e18, "");

        assertLt(afterRaise.amount1(), before.amount1());
    }

    function test_replayReverts() public {
        bytes memory data = _hookData(_vector(-600, 660, 3000, 500, 1));
        _swap(true, 0.1e18, data);
        _expectHookRevert(RebalanceX.StaleNonce.selector);
        _swap(true, 0.1e18, data);
    }

    function test_olderVectorDiesOnceNewerUsed() public {
        bytes memory older = _hookData(_vector(-600, 660, 3000, 500, 1));
        bytes memory newer = _hookData(_vector(-660, 600, 3000, 500, 2));
        _swap(true, 0.1e18, newer);
        _expectHookRevert(RebalanceX.StaleNonce.selector);
        _swap(true, 0.1e18, older);
    }

    function test_invalidateNonces() public {
        bytes memory data = _hookData(_vector(-660, 600, 3000, 500, 5));
        vm.prank(curator);
        hook.invalidateNonces(id, 5);
        _expectHookRevert(RebalanceX.StaleNonce.selector);
        _swap(true, 0.1e18, data);
    }

    function test_onlyCuratorInvalidates() public {
        vm.prank(alice);
        vm.expectRevert(RebalanceX.NotCurator.selector);
        hook.invalidateNonces(id, 5);
    }

    function test_expiredReverts() public {
        bytes memory data = _hookData(_vector(-660, 600, 3000, 500, 1));
        vm.warp(block.timestamp + 61);
        _expectHookRevert(RebalanceX.Expired.selector);
        _swap(true, 0.1e18, data);
    }

    function test_wrongSignerReverts() public {
        RebalanceX.RebalanceVector memory v = _vector(-660, 600, 3000, 500, 1);
        bytes memory data = abi.encode(v, _sign(v, 0xBAD));
        _expectHookRevert(RebalanceX.BadSignature.selector);
        _swap(true, 0.1e18, data);
    }

    function test_tamperedVectorReverts() public {
        RebalanceX.RebalanceVector memory v = _vector(-660, 600, 3000, 500, 1);
        bytes memory sig = _sign(v, curatorPk);
        v.rebalancerFee = 0;
        _expectHookRevert(RebalanceX.BadSignature.selector);
        _swap(true, 0.1e18, abi.encode(v, sig));
    }

    function test_shiftTooLargeReverts() public {
        bytes memory data = _hookData(_vector(-3000, -1800, 3000, 500, 1));
        _expectHookRevert(RebalanceX.ShiftTooLarge.selector);
        _swap(true, 0.1e18, data);
    }

    function test_badWidthReverts() public {
        bytes memory data = _hookData(_vector(-60, 60, 3000, 500, 1));
        _expectHookRevert(RebalanceX.BadRange.selector);
        _swap(true, 0.1e18, data);
    }

    function test_misalignedTicksRevert() public {
        bytes memory data = _hookData(_vector(-601, 660, 3000, 500, 1));
        _expectHookRevert(RebalanceX.BadRange.selector);
        _swap(true, 0.1e18, data);
    }

    function test_rebalancerFeeAboveBaseReverts() public {
        bytes memory data = _hookData(_vector(-600, 660, 3000, 4000, 1));
        _expectHookRevert(RebalanceX.FeeTooHigh.selector);
        _swap(true, 0.1e18, data);
    }

    function test_priceManipulationReverts() public {
        bytes memory data = _hookData(_vector(-660, 600, 3000, 500, 1)); // refTick = 0
        _drift();
        _expectHookRevert(RebalanceX.PriceDeviation.selector);
        _swap(true, 0.1e18, data);
    }

    function test_wrongPoolReverts() public {
        RebalanceX.RebalanceVector memory v = _vector(-660, 600, 3000, 500, 1);
        v.poolId = PoolId.wrap(bytes32(uint256(1)));
        bytes memory data = abi.encode(v, _sign(v, curatorPk));
        _expectHookRevert(RebalanceX.WrongPool.selector);
        _swap(true, 0.1e18, data);
    }

    function test_secondDepositorPaysIdleProRata() public {
        _drift();
        _swap(false, 0.1e18, _hookData(_vector(-1020, 240, 3000, 500, 1)));
        (,,,,,, uint256 idle0, uint256 idle1,) = hook.pools(id);
        assertGt(idle0 + idle1, 0);

        MockERC20(Currency.unwrap(currency0)).mint(alice, 1000e18);
        MockERC20(Currency.unwrap(currency1)).mint(alice, 1000e18);
        vm.startPrank(alice);
        MockERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        uint256 b0 = MockERC20(Currency.unwrap(currency0)).balanceOf(alice);
        uint256 b1 = MockERC20(Currency.unwrap(currency1)).balanceOf(alice);

        uint256 shares = hook.deposit(key, 10e18, type(uint256).max, type(uint256).max);
        (uint256 out0, uint256 out1) = hook.withdraw(key, shares, 0, 0);
        vm.stopPrank();

        uint256 a0 = MockERC20(Currency.unwrap(currency0)).balanceOf(alice);
        uint256 a1 = MockERC20(Currency.unwrap(currency1)).balanceOf(alice);
        assertLe(a0, b0);
        assertLe(a1, b1);
        assertApproxEqAbs(a0, b0, 10);
        assertApproxEqAbs(a1, b1, 10);
        assertGt(out0 + out1, 0);
    }

    function test_feesAccrueToLPs() public {
        (uint256 base0, uint256 base1) = _quoteWithdrawAll();
        for (uint256 i; i < 5; i++) {
            _swap(true, 1e18, "");
            _swap(false, 1e18, "");
        }
        (uint256 after0, uint256 after1) = _quoteWithdrawAll();
        assertGt(after0 + after1, base0 + base1);
    }

    function test_withdrawMoreThanOwnedReverts() public {
        vm.prank(alice);
        vm.expectRevert(RebalanceX.InsufficientShares.selector);
        hook.withdraw(key, 1, 0, 0);
    }

    /// Signs with curator/curator.py via ffi. Skipped unless CURATOR_PYTHON is set
    /// (needs eth-account installed).
    function test_pythonCuratorEndToEnd() public {
        string memory py = vm.envOr("CURATOR_PYTHON", string(""));
        if (bytes(py).length == 0) {
            vm.skip(true);
            return;
        }
        _drift();
        vm.setEnv("CURATOR_PK", vm.toString(bytes32(curatorPk)));

        string[] memory cmd = new string[](18);
        cmd[0] = py;
        cmd[1] = "curator/curator.py";
        cmd[2] = "--hook";
        cmd[3] = vm.toString(address(hook));
        cmd[4] = "--pool-id";
        cmd[5] = vm.toString(PoolId.unwrap(id));
        cmd[6] = "--ref-tick";
        cmd[7] = vm.toString(_tick());
        cmd[8] = "--nonce";
        cmd[9] = "1";
        cmd[10] = "--price";
        cmd[11] = "0.96";
        cmd[12] = "--sigma";
        cmd[13] = "0.01";
        cmd[14] = "--deadline";
        cmd[15] = vm.toString(block.timestamp + 60);
        cmd[16] = "--chain-id";
        cmd[17] = vm.toString(block.chainid);
        string[] memory full = new string[](19);
        for (uint256 i; i < 18; i++) {
            full[i] = cmd[i];
        }
        full[18] = "--raw";

        bytes memory hookData = vm.ffi(full);
        (RebalanceX.RebalanceVector memory v,) = abi.decode(hookData, (RebalanceX.RebalanceVector, bytes));

        _swap(false, 0.5e18, hookData);
        (int24 l, int24 u) = hook.getRange(id);
        assertEq(l, v.tickLower);
        assertEq(u, v.tickUpper);
        assertGt(_positionLiquidity(l, u), 0);
    }

    /// run with -vv to see the numbers
    function test_gasOverhead() public {
        _drift();
        uint256 snap = vm.snapshotState();
        uint256 g = gasleft();
        _swap(false, 0.5e18, "");
        uint256 plainGas = g - gasleft();
        vm.revertToState(snap);

        bytes memory data = _hookData(_vector(-1020, 240, 3000, 500, 1));
        g = gasleft();
        _swap(false, 0.5e18, data);
        uint256 rebalanceGas = g - gasleft();

        emit log_named_uint("plain swap gas", plainGas);
        emit log_named_uint("rebalance swap gas", rebalanceGas);
        emit log_named_uint("rebalance overhead", rebalanceGas - plainGas);
    }

    function _quoteWithdrawAll() internal returns (uint256 a0, uint256 a1) {
        uint256 snap = vm.snapshotState();
        (a0, a1) = hook.withdraw(key, hook.sharesOf(id, address(this)), 0, 0);
        vm.revertToState(snap);
    }
}
