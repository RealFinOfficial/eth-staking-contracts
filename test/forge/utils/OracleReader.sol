// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IUniswapV3Pool} from "../../../contracts/lp-staking/interfaces/IUniswapV3Pool.sol";
import {OracleHistory} from "../../../contracts/lp-staking/libraries/OracleHistory.sol";

/**
 * @title OracleReader
 * @notice {OracleHistory}'s two reads behind external functions. The library's functions are internal,
 *         so a test needs a contract around them to call them on any pool and to catch their reverts.
 */
contract OracleReader {
    function meanTick(address pool, uint32 window) external view returns (int24) {
        return OracleHistory.meanTick(IUniswapV3Pool(pool), window);
    }

    function meanAndOpeningTick(address pool, uint32 window) external view returns (int24 mean, int24 opening) {
        return OracleHistory.meanAndOpeningTick(IUniswapV3Pool(pool), window);
    }
}
