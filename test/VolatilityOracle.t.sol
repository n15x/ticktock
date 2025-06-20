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

    function testConsultRejectsZeroWindowAndUninitializedPool() public {
        vm.expectRevert(TickRing.ZeroWindow.selector);
        hook.consult(poolId, 0);

        PoolKey memory otherKey = key;
        otherKey.fee = 100;
        PoolId otherId = otherKey.toId();
        vm.expectRevert(TickRing.UninitializedPool.selector);
        hook.consult(otherId, 1);
        vm.expectRevert(TickRing.UninitializedPool.selector);
        hook.getLatestObservation(otherId);
    }

    function testConsultRevertsWithoutEnoughHistory() public {
        vm.warp(initialTimestamp + 100);
        vm.expectRevert(TickRing.InsufficientHistory.selector);
        hook.consult(poolId, 101);

        (int24 meanTick, uint24 maxDelta) = hook.consult(poolId, 100);
        assertEq(meanTick, initialTick);
        assertEq(maxDelta, 0);
    }

    function testWriteHooksRejectDirectCallers() public {
        vm.expectRevert(SafeCallback.NotPoolManager.selector);
        hook.afterInitialize(address(this), key, SQRT_PRICE_1_1, initialTick);

        IPoolManager.SwapParams memory params =
            IPoolManager.SwapParams({zeroForOne: true, amountSpecified: -1, sqrtPriceLimitX96: MIN_PRICE_LIMIT});
        vm.expectRevert(SafeCallback.NotPoolManager.selector);
        hook.afterSwap(address(this), key, params, BalanceDelta.wrap(0), ZERO_BYTES);
    }

    function testWriteHooksRejectInvalidPoolKeys() public {
        PoolKey memory invalidKey = key;
        invalidKey.hooks = IHooks(address(0x1234));
        IPoolManager.SwapParams memory params =
            IPoolManager.SwapParams({zeroForOne: true, amountSpecified: -1, sqrtPriceLimitX96: MIN_PRICE_LIMIT});

        vm.startPrank(address(manager));
        vm.expectRevert(BaseHook.InvalidPool.selector);
        hook.afterInitialize(address(this), invalidKey, SQRT_PRICE_1_1, initialTick);
        vm.expectRevert(BaseHook.InvalidPool.selector);
        hook.afterSwap(address(this), invalidKey, params, BalanceDelta.wrap(0), ZERO_BYTES);
        vm.stopPrank();
    }

    function testRealSwapWritesCumulativeObservationAndEvent() public {
        vm.warp(initialTimestamp + 60);
        vm.recordLogs();
        _swap(true, -1e15);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(hook.getObservationCount(poolId), 2);
        (uint16 index, uint32 timestamp, int24 tick, int56 tickCumulative) = hook.getLatestObservation(poolId);
        (, int24 currentTick,,) = manager.getSlot0(poolId);
        assertEq(index, 1);
        assertEq(timestamp, initialTimestamp + 60);
        assertEq(tick, currentTick);
        assertEq(tickCumulative, int56(initialTick) * 60);

        bool eventFound;
        for (uint256 i; i < logs.length; i++) {
            if (
                logs[i].emitter == address(hook)
                    && logs[i].topics[0] == keccak256("ObservationUpdated(bytes32,uint16,uint32,int24,int56,bool)")
            ) {
                eventFound = true;
                assertEq(logs[i].topics[1], PoolId.unwrap(poolId));
                assertEq(logs[i].topics[2], bytes32(uint256(1)));
                (uint32 eventTimestamp, int24 eventTick, int56 eventCumulative, bool coalesced) =
                    abi.decode(logs[i].data, (uint32, int24, int56, bool));
                assertEq(eventTimestamp, timestamp);
                assertEq(eventTick, currentTick);
                assertEq(eventCumulative, tickCumulative);
                assertFalse(coalesced);
            }
        }
        assertTrue(eventFound);
    }

    function testSameBlockSwapsCoalesceAndNextWriteUsesReplacementTick() public {
        vm.warp(initialTimestamp + 100);
        _swap(true, -1e15);
        (,, int24 firstTick, int56 firstCumulative) = hook.getLatestObservation(poolId);

        _swap(false, -2e15);
        assertEq(hook.getObservationCount(poolId), 2);
        (uint16 index, uint32 timestamp, int24 replacementTick, int56 replacementCumulative) =
            hook.getLatestObservation(poolId);
        (, int24 currentTick,,) = manager.getSlot0(poolId);
        assertEq(index, 1);
        assertEq(timestamp, initialTimestamp + 100);
        assertEq(replacementTick, currentTick);
        assertNotEq(replacementTick, firstTick);
        assertEq(replacementCumulative, firstCumulative);

        vm.warp(initialTimestamp + 200);
        _swap(true, -1e15);
        assertEq(hook.getObservationCount(poolId), 3);
        (uint16 nextIndex,,, int56 nextCumulative) = hook.getLatestObservation(poolId);
        assertEq(nextIndex, 2);
        assertEq(nextCumulative, replacementCumulative + int56(replacementTick) * 100);
    }

    function testConsultInterpolatesTargetAndCalculatesTwap() public {
        vm.warp(initialTimestamp + 100);
        _swap(true, -1e15);
        (,, int24 tickA, int56 cumulativeA) = hook.getLatestObservation(poolId);

        vm.warp(initialTimestamp + 300);
        _swap(true, -1e15);
        (,, int24 tickB, int56 cumulativeB) = hook.getLatestObservation(poolId);

        vm.warp(initialTimestamp + 500);
        int256 currentCumulative = int256(cumulativeB) + int256(tickB) * 200;
        uint24 expectedMax = _maxDelta(initialTick, tickA, tickB);

        (int24 meanTick, uint24 maxDelta) = hook.consult(poolId, 450);
        int256 targetCumulative = int256(initialTick) * 50;
        assertEq(meanTick, int24((currentCumulative - targetCumulative) / 450));
        assertEq(maxDelta, expectedMax);

        (meanTick, maxDelta) = hook.consult(poolId, 400);
        assertEq(meanTick, int24((currentCumulative - int256(cumulativeA)) / 400));
        assertEq(maxDelta, expectedMax);

        (meanTick, maxDelta) = hook.consult(poolId, 100);
        assertEq(meanTick, tickB);
        assertEq(maxDelta, 0);
    }

    function testConsultReturnsMaximumAbsoluteMovementInsideWindow() public {
        vm.warp(initialTimestamp + 100);
        _swap(true, -1e15);
        (,, int24 tickA,) = hook.getLatestObservation(poolId);

        vm.warp(initialTimestamp + 200);
        _swap(true, -2e15);
        (,, int24 tickB,) = hook.getLatestObservation(poolId);

        vm.warp(initialTimestamp + 300);
        _swap(false, -3e15);
        (,, int24 tickC,) = hook.getLatestObservation(poolId);

        vm.warp(initialTimestamp + 400);
        (, uint24 maxDelta) = hook.consult(poolId, 300);
        assertEq(maxDelta, _maxDelta(initialTick, tickA, tickB, tickC));

        (, maxDelta) = hook.consult(poolId, 200);
        assertEq(maxDelta, _maxDelta(tickA, tickB, tickC));
    }

    function testRingWrapsAndPreservesCumulativeChain() public {
        for (uint256 i = 1; i <= 17; i++) {
            vm.warp(initialTimestamp + i * 10);
            _swap(i % 2 == 1, -1e14);

            (uint16 latestIndex, uint32 latestTimestamp,,) = hook.getLatestObservation(poolId);
            assertEq(latestIndex, uint16(i % 16));
            assertEq(latestTimestamp, initialTimestamp + i * 10);
            assertEq(hook.getObservationCount(poolId), i < 15 ? uint16(i + 1) : 16);
        }

        (uint32 timestamp0,,) = hook.getObservation(poolId, 0);
        (uint32 timestamp1,,) = hook.getObservation(poolId, 1);
        (uint32 timestamp2,,) = hook.getObservation(poolId, 2);
        assertEq(timestamp0, initialTimestamp + 160);
        assertEq(timestamp1, initialTimestamp + 170);
        assertEq(timestamp2, initialTimestamp + 20);

        (uint32 previousTimestamp, int24 previousTick, int56 previousCumulative) = hook.getObservation(poolId, 2);
        for (uint16 offset = 1; offset < 16; offset++) {
            uint16 index = (2 + offset) % 16;
            (uint32 timestamp, int24 tick, int56 tickCumulative) = hook.getObservation(poolId, index);
            assertGt(timestamp, previousTimestamp);
            int56 expectedCumulative =
                previousCumulative + int56(previousTick) * int56(uint56(timestamp - previousTimestamp));
            assertEq(tickCumulative, expectedCumulative);
            previousTimestamp = timestamp;
            previousTick = tick;
            previousCumulative = tickCumulative;
        }

        vm.warp(initialTimestamp + 180);
        vm.expectRevert(TickRing.InsufficientHistory.selector);
        hook.consult(poolId, uint32(block.timestamp - timestamp2 + 1));
    }

    function testObservationIndexMustBeInsideRing() public {
        vm.expectRevert(abi.encodeWithSelector(VolatilityOracle.ObservationIndexOutOfBounds.selector, 16));
        hook.getObservation(poolId, 16);
    }

    function _swap(bool zeroForOne, int256 amountSpecified) internal {
        swap(key, zeroForOne, amountSpecified, ZERO_BYTES);
    }

    function _maxDelta(int24 a, int24 b, int24 c) internal pure returns (uint24) {
        return _max(_absDelta(a, b), _absDelta(b, c));
    }

    function _maxDelta(int24 a, int24 b, int24 c, int24 d) internal pure returns (uint24) {
        return _max(_max(_absDelta(a, b), _absDelta(b, c)), _absDelta(c, d));
    }

    function _absDelta(int24 a, int24 b) internal pure returns (uint24) {
        int32 delta = int32(b) - int32(a);
        return uint24(uint32(delta < 0 ? -delta : delta));
    }

    function _max(uint24 a, uint24 b) internal pure returns (uint24) {
        return a > b ? a : b;
    }
}
