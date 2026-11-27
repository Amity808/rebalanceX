// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IUniswapV4Router04} from "hookmate/interfaces/router/IUniswapV4Router04.sol";

import {BaseScript} from "./base/BaseScript.sol";
import {RebalanceX} from "../src/RebalanceX.sol";

/// @notice Deploys the hook and a test pool, moves the price, then runs a swap that carries a signed
/// rebalance. See README for the commands. CURATOR_PK defaults to anvil account #1.
contract RebalanceXDemo is BaseScript {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    uint256 constant DEFAULT_CURATOR_PK = 0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d;

    // Addresses from script/testing/00_DeployV4.s.sol on a fresh anvil. Override with env vars.
    function deployPoolManager() internal override {
        if (block.chainid != 31337) return super.deployPoolManager();
        poolManager = IPoolManager(vm.envOr("POOL_MANAGER", address(0x0D9BAf34817Fccd3b3068768E5d20542B66424A5)));
    }

    function deployPositionManager() internal override {
        if (block.chainid != 31337) return super.deployPositionManager();
        positionManager =
            IPositionManager(vm.envOr("POSITION_MANAGER", address(0x90aAE8e3C8dF1d226431D0C2C7feAaa775fAF86C)));
    }

    function deployRouter() internal override {
        if (block.chainid != 31337) return super.deployRouter();
        swapRouter =
            IUniswapV4Router04(payable(vm.envOr("SWAP_ROUTER", address(0xB61598fa7E856D43384A8fcBBAbF2Aa6aa044FfC))));
    }

    function run() external {
        uint256 curatorPk = vm.envOr("CURATOR_PK", DEFAULT_CURATOR_PK);

        vm.startBroadcast();
        (RebalanceX hook, PoolKey memory key) = _deploy(vm.addr(curatorPk));
        PoolId id = key.toId();
        _logState("1. after LP deposit", hook, id);

        // move the price ~400 ticks
        _swap(key, true, 2e18, "");
        _logState("2. after price move", hook, id);
        vm.stopBroadcast();

        // curator signs a range around the external price (~tick -90)
        bytes memory hookData = _signVector(hook, id, curatorPk);

        vm.startBroadcast();
        BalanceDelta d = _swap(key, false, 0.5e18, hookData);
        vm.stopBroadcast();

        console2.log("   arb paid token1:", uint256(int256(-d.amount1())));
        console2.log("   arb got  token0:", uint256(int256(d.amount0())));
        _logState("3. after rebalance swap", hook, id);

        console2.log("hook:   ", address(hook));
        console2.log("curator:", vm.addr(curatorPk));
        console2.log("poolId:");
        console2.logBytes32(PoolId.unwrap(id));
    }

    function _deploy(address curator) internal returns (RebalanceX hook, PoolKey memory key) {
        address me = deployerAddress;
        uint160 flags = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
                | Hooks.BEFORE_SWAP_FLAG
        );
        bytes memory args = abi.encode(
            poolManager, me, curator, int24(1200), int24(240), int24(6000), int24(120), int24(600), uint24(3000)
        );
        (address hookAddr, bytes32 salt) = HookMiner.find(CREATE2_FACTORY, flags, type(RebalanceX).creationCode, args);
        hook = new RebalanceX{salt: salt}(poolManager, me, curator, 1200, 240, 6000, 120, 600, 3000);
        require(address(hook) == hookAddr, "hook address mismatch");

        MockERC20 a = new MockERC20("RebalanceX Demo A", "RXA", 18);
        MockERC20 b = new MockERC20("RebalanceX Demo B", "RXB", 18);
        (MockERC20 t0, MockERC20 t1) = address(a) < address(b) ? (a, b) : (b, a);
        t0.mint(me, 1_000e18);
        t1.mint(me, 1_000e18);
        t0.approve(address(hook), type(uint256).max);
        t1.approve(address(hook), type(uint256).max);
        t0.approve(address(swapRouter), type(uint256).max);
        t1.approve(address(swapRouter), type(uint256).max);

        key = PoolKey(
            Currency.wrap(address(t0)), Currency.wrap(address(t1)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(hook)
        );
        poolManager.initialize(key, 79228162514264337593543950336);
        hook.deposit(key, 100e18, type(uint256).max, type(uint256).max);
    }

    function _signVector(RebalanceX hook, PoolId id, uint256 curatorPk) internal view returns (bytes memory) {
        (, int24 tick,,) = poolManager.getSlot0(id);
        RebalanceX.RebalanceVector memory v = RebalanceX.RebalanceVector({
            poolId: id,
            tickLower: -720,
            tickUpper: 540,
            refTick: tick,
            fee: 5000,
            rebalancerFee: 500,
            nonce: 1,
            deadline: uint64(block.timestamp + 600)
        });
        (uint8 sv, bytes32 r, bytes32 s) = vm.sign(curatorPk, hook.hashRebalance(v));
        return abi.encode(v, abi.encodePacked(r, s, sv));
    }

    function _swap(PoolKey memory key, bool zeroForOne, uint256 amountIn, bytes memory hookData)
        internal
        returns (BalanceDelta)
    {
        return swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: zeroForOne,
            poolKey: key,
            hookData: hookData,
            receiver: deployerAddress,
            deadline: block.timestamp + 600
        });
    }

    function _logState(string memory label, RebalanceX hook, PoolId id) internal view {
        (, int24 tick,,) = poolManager.getSlot0(id);
        (int24 lower, int24 upper, uint24 fee, uint64 nonce,, uint128 liq, uint256 idle0, uint256 idle1,) =
            hook.pools(id);
        console2.log(label);
        console2.log("   pool tick:", tick);
        console2.log("   range lower:", lower);
        console2.log("   range upper:", upper);
        console2.log("   base fee (pips):", fee);
        console2.log("   nonce:", nonce);
        console2.log("   hook liquidity:", liq);
        console2.log("   idle0 / idle1:", idle0, idle1);
    }
}
