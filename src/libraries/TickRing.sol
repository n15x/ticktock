// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title TickRing
/// @notice Fixed-capacity tick observations and cumulative-tick queries.
/// @dev Observations always price the elapsed interval before their own timestamp.
library TickRing {
    uint16 internal constant CARDINALITY = 16;

    struct Observation {
        uint32 timestamp;
        int24 tick;
        int56 tickCumulative;
    }

    struct Ring {
        Observation[CARDINALITY] observations;
        uint16 latestIndex;
        uint16 count;
    }

    error PoolAlreadyInitialized();
    error UninitializedPool();
    error InsufficientHistory();
    error ZeroWindow();

    /// @dev Starts history at initialization with a zero cumulative baseline.
    function initialize(Ring storage ring, uint32 timestamp, int24 tick) internal {
        if (ring.count != 0) revert PoolAlreadyInitialized();
        ring.observations[0] = Observation({timestamp: timestamp, tick: tick, tickCumulative: 0});
        ring.count = 1;
    }

    /// @dev Replaces a same-timestamp observation so a block has one canonical final tick.
    function write(Ring storage ring, uint32 timestamp, int24 tick)
        internal
        returns (uint16 index, int56 tickCumulative, bool coalesced)
    {
        Observation storage latest = ring.observations[ring.latestIndex];
        if (latest.timestamp == timestamp) {
            latest.tick = tick;
            return (ring.latestIndex, latest.tickCumulative, true);
        }

        tickCumulative = _cumulativeAt(latest, timestamp);
        index = ring.latestIndex + 1;
        if (index == CARDINALITY) index = 0;

        ring.observations[index] = Observation({timestamp: timestamp, tick: tick, tickCumulative: tickCumulative});
        ring.latestIndex = index;
        if (ring.count < CARDINALITY) ring.count++;
    }

    /// @dev Interpolates the start boundary and carries the latest tick through the current timestamp.
    function consult(Ring storage ring, uint32 targetTimestamp, uint32 currentTimestamp, uint32 secondsAgo)
        internal
        view
        returns (int24 arithmeticMeanTick, uint24 maxAbsoluteTickDelta)
    {
        if (secondsAgo == 0) revert ZeroWindow();
        if (ring.count == 0) revert UninitializedPool();

        uint16 oldestIndex = _oldestIndex(ring);
        Observation memory before = ring.observations[oldestIndex];
        if (targetTimestamp < before.timestamp) revert InsufficientHistory();

        for (uint16 i = 1; i < ring.count; i++) {
            Observation memory candidate = ring.observations[(oldestIndex + i) % CARDINALITY];
            if (candidate.timestamp > targetTimestamp) break;
            before = candidate;
        }

        int56 targetCumulative = _cumulativeAt(before, targetTimestamp);
        int56 currentCumulative = _cumulativeAt(ring.observations[ring.latestIndex], currentTimestamp);
        arithmeticMeanTick = int24((int256(currentCumulative) - int256(targetCumulative)) / int256(uint256(secondsAgo)));

        int24 previousTick = ring.observations[oldestIndex].tick;
        for (uint16 i = 1; i < ring.count; i++) {
            Observation memory current = ring.observations[(oldestIndex + i) % CARDINALITY];
            if (current.timestamp >= targetTimestamp) {
                int32 delta = int32(current.tick) - int32(previousTick);
                uint24 absoluteDelta = uint24(uint32(delta < 0 ? -delta : delta));
                if (absoluteDelta > maxAbsoluteTickDelta) maxAbsoluteTickDelta = absoluteDelta;
            }
            previousTick = current.tick;
        }
    }

    function _oldestIndex(Ring storage ring) private view returns (uint16) {
        return ring.count < CARDINALITY ? 0 : (ring.latestIndex + 1) % CARDINALITY;
    }

    function _cumulativeAt(Observation memory observation, uint32 timestamp) private pure returns (int56) {
        uint32 elapsed = timestamp - observation.timestamp;
        return observation.tickCumulative + int56(observation.tick) * int56(uint56(elapsed));
    }
}
