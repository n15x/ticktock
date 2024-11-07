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

    function _cumulativeAt(Observation memory observation, uint32 timestamp) private pure returns (int56) {
        uint32 elapsed = timestamp - observation.timestamp;
        return observation.tickCumulative + int56(observation.tick) * int56(uint56(elapsed));
    }
}
