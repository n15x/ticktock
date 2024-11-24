// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@uniswap/v4-periphery/src/base/hooks/BaseHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {TickRing} from "./libraries/TickRing.sol";

/// @title VolatilityOracle
/// @notice A Uniswap v4 hook for tick TWAPs and observed tick movement.
/// @dev Each pool has a fixed 16-observation ring written only by its PoolManager callbacks.
contract VolatilityOracle is BaseHook {
    using StateLibrary for IPoolManager;

    uint16 public constant CARDINALITY = TickRing.CARDINALITY;

    mapping(PoolId => TickRing.Ring) internal _rings;

    /// @notice Thrown when the chain timestamp exceeds the observation timestamp representation.
    error TimestampOverflow();

    /// @notice Thrown when an observation index is outside the fixed ring.
    /// @param index The invalid ring index.
    error ObservationIndexOutOfBounds(uint16 index);

    /// @notice Emitted when a pool's first observation is recorded.
    /// @param poolId The initialized pool.
    /// @param timestamp The initialization timestamp.
    /// @param tick The initialization tick.
    event PoolInitialized(PoolId indexed poolId, uint32 timestamp, int24 tick);

    /// @notice Emitted after every swap observation, including same-block replacements.
    /// @param poolId The observed pool.
    /// @param index The ring index written or replaced.
    /// @param timestamp The observation timestamp.
    /// @param tick The tick after the swap.
    /// @param tickCumulative The cumulative tick through the observation timestamp.
    /// @param coalesced Whether this observation replaced an earlier swap in the same block.
    event ObservationUpdated(
        PoolId indexed poolId, uint16 indexed index, uint32 timestamp, int24 tick, int56 tickCumulative, bool coalesced
    );

    constructor(IPoolManager _poolManager) BaseHook(_poolManager) {}

    /// @notice Returns the two callback permissions used by this hook.
    /// @dev No callback takes a hook delta or changes pool fees.
    function getHookPermissions() public pure override returns (Hooks.Permissions memory permissions) {
        permissions = Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: false,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @notice Records a pool's initialization tick as its first observation.
    /// @param key The pool being initialized.
    /// @param tick The tick supplied by the PoolManager after initialization.
    /// @return selector The callback selector required by Uniswap v4.
    /// @dev The zero cumulative baseline is valid because all later queries use cumulative differences.
    function afterInitialize(address, PoolKey calldata key, uint160, int24 tick)
        external
        override
        onlyPoolManager
        onlyValidPools(key.hooks)
        returns (bytes4 selector)
    {
        PoolId poolId = key.toId();
        uint32 timestamp = _blockTimestamp();
        TickRing.initialize(_rings[poolId], timestamp, tick);
        emit PoolInitialized(poolId, timestamp, tick);
        selector = this.afterInitialize.selector;
    }

    /// @notice Records the post-swap tick and accumulates the tick that preceded it over the elapsed time.
    /// @param key The pool whose swap completed.
    /// @return selector The callback selector required by Uniswap v4.
    /// @return hookDelta Always zero; the oracle never takes value from a swap.
    /// @dev Same-block swaps replace the latest tick without changing its cumulative value or ring length.
    function afterSwap(address, PoolKey calldata key, IPoolManager.SwapParams calldata, BalanceDelta, bytes calldata)
        external
        override
        onlyPoolManager
        onlyValidPools(key.hooks)
        returns (bytes4 selector, int128 hookDelta)
    {
        PoolId poolId = key.toId();
        (, int24 tick,,) = poolManager.getSlot0(poolId);
        uint32 timestamp = _blockTimestamp();
        (uint16 index, int56 tickCumulative, bool coalesced) = TickRing.write(_rings[poolId], timestamp, tick);

        emit ObservationUpdated(poolId, index, timestamp, tick, tickCumulative, coalesced);
        selector = this.afterSwap.selector;
        hookDelta = 0;
    }

    /// @notice Returns the arithmetic mean tick and largest observed movement over a trailing time window.
    /// @param poolId The pool to query.
    /// @param secondsAgo The nonzero window length in seconds, ending at the current timestamp.
    /// @return arithmeticMeanTick The time-weighted arithmetic mean tick for the requested window.
    /// @return maxAbsoluteTickDelta The largest absolute change between consecutive observations in the window.
    /// @dev A boundary between observations is interpolated with the tick active during that interval.
    function consult(PoolId poolId, uint32 secondsAgo)
        external
        view
        returns (int24 arithmeticMeanTick, uint24 maxAbsoluteTickDelta)
    {
        if (secondsAgo == 0) revert TickRing.ZeroWindow();
        if (_rings[poolId].count == 0) revert TickRing.UninitializedPool();

        uint32 currentTimestamp = _blockTimestamp();
        if (secondsAgo > currentTimestamp) revert TickRing.InsufficientHistory();
        uint32 targetTimestamp = currentTimestamp - secondsAgo;
        return TickRing.consult(_rings[poolId], targetTimestamp, currentTimestamp, secondsAgo);
    }

    /// @notice Returns one observation from a pool's fixed ring.
    /// @param poolId The pool to query.
    /// @param index The physical ring index, from zero through 15.
    /// @return timestamp The observation timestamp, or zero for an unwritten slot.
    /// @return tick The tick recorded at that timestamp.
    /// @return tickCumulative The cumulative tick through that timestamp.
    /// @dev Physical indices are exposed so consumers can inspect overwrite behavior directly.
    function getObservation(PoolId poolId, uint16 index)
        external
        view
        returns (uint32 timestamp, int24 tick, int56 tickCumulative)
    {
        if (index >= CARDINALITY) revert ObservationIndexOutOfBounds(index);
        TickRing.Observation storage observation = _rings[poolId].observations[index];
        return (observation.timestamp, observation.tick, observation.tickCumulative);
    }

    /// @notice Returns the most recently written observation and its physical ring index.
    /// @param poolId The pool to query.
    /// @return index The physical ring index of the latest observation.
    /// @return timestamp The latest observation timestamp.
    /// @return tick The latest recorded tick.
    /// @return tickCumulative The cumulative tick through the latest observation timestamp.
    /// @dev Uninitialized pools revert instead of returning an observation that looks like a zero timestamp write.
    function getLatestObservation(PoolId poolId)
        external
        view
        returns (uint16 index, uint32 timestamp, int24 tick, int56 tickCumulative)
    {
        TickRing.Ring storage ring = _rings[poolId];
        if (ring.count == 0) revert TickRing.UninitializedPool();
        TickRing.Observation storage observation = ring.observations[ring.latestIndex];
        return (ring.latestIndex, observation.timestamp, observation.tick, observation.tickCumulative);
    }

    /// @notice Returns the number of populated observations, capped at 16.
    /// @param poolId The pool to query.
    /// @return count The populated observation count.
    /// @dev The count saturates when the ring begins overwriting its oldest entries.
    function getObservationCount(PoolId poolId) external view returns (uint16 count) {
        count = _rings[poolId].count;
    }

    function _blockTimestamp() private view returns (uint32) {
        if (block.timestamp > type(uint32).max) revert TimestampOverflow();
        return uint32(block.timestamp);
    }
}
