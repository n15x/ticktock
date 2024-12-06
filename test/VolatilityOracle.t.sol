// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SafeCallback} from "@uniswap/v4-periphery/src/base/SafeCallback.sol";
import {BaseHook} from "@uniswap/v4-periphery/src/base/hooks/BaseHook.sol";
import {VolatilityOracle} from "../src/VolatilityOracle.sol";
import {TickRing} from "../src/libraries/TickRing.sol";
import {VolatilityOracleMock} from "./mocks/VolatilityOracleMock.sol";

contract VolatilityOracleTest is Deployers {
    using StateLibrary for IPoolManager;

    VolatilityOracleMock internal hook;
    PoolId internal poolId;
    uint256 internal initialTimestamp;
    int24 internal initialTick;

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        VolatilityOracleMock implementation = new VolatilityOracleMock(manager);
        address hookAddress = address(uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_SWAP_FLAG));
        vm.etch(hookAddress, address(implementation).code);
        hook = VolatilityOracleMock(hookAddress);

        initialTimestamp = 1000;
        vm.warp(initialTimestamp);
        PoolId id;
        (key, id) = initPool(currency0, currency1, IHooks(hookAddress), 3000, TickMath.getSqrtPriceAtTick(1000));
        poolId = id;
        (, initialTick,,) = manager.getSlot0(poolId);

        modifyLiquidityRouter.modifyLiquidity(
            key,
            IPoolManager.ModifyLiquidityParams({tickLower: -60000, tickUpper: 60000, liquidityDelta: 1e18, salt: 0}),
            ZERO_BYTES
        );
    }

    function testHookPermissions() public view {
        assertEq(address(hook), address(uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_SWAP_FLAG)));
        Hooks.Permissions memory permissions = hook.getHookPermissions();
        assertFalse(permissions.beforeInitialize);
        assertTrue(permissions.afterInitialize);
        assertFalse(permissions.beforeAddLiquidity);
        assertFalse(permissions.afterAddLiquidity);
        assertFalse(permissions.beforeRemoveLiquidity);
        assertFalse(permissions.afterRemoveLiquidity);
        assertFalse(permissions.beforeSwap);
        assertTrue(permissions.afterSwap);
        assertFalse(permissions.beforeDonate);
        assertFalse(permissions.afterDonate);
        assertFalse(permissions.beforeSwapReturnDelta);
        assertFalse(permissions.afterSwapReturnDelta);
        assertFalse(permissions.afterAddLiquidityReturnDelta);
        assertFalse(permissions.afterRemoveLiquidityReturnDelta);
    }

    function testInitializationRecordsFirstObservation() public view {
        assertEq(initialTick, 1000);
        assertEq(hook.CARDINALITY(), 16);
        assertEq(hook.getObservationCount(poolId), 1);

        (uint16 index, uint32 timestamp, int24 tick, int56 tickCumulative) = hook.getLatestObservation(poolId);
        assertEq(index, 0);
        assertEq(timestamp, initialTimestamp);
        assertEq(tick, initialTick);
        assertEq(tickCumulative, 0);

        (uint32 storedTimestamp, int24 storedTick, int56 storedCumulative) = hook.getObservation(poolId, 0);
        assertEq(storedTimestamp, initialTimestamp);
        assertEq(storedTick, initialTick);
        assertEq(storedCumulative, 0);
    }

}
