// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@uniswap/v4-periphery/src/base/hooks/BaseHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {VolatilityOracle} from "../../src/VolatilityOracle.sol";

/// @notice Test deployment that allows its runtime code to be etched onto a permissioned address.
contract VolatilityOracleMock is VolatilityOracle {
    constructor(IPoolManager _poolManager) VolatilityOracle(_poolManager) {}

    function validateHookAddress(BaseHook) internal pure override {}
}
