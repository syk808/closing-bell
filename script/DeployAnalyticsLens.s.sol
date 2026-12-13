// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {BlackScholesQuantPricer} from "../src/BlackScholesQuantPricer.sol";
import {ClosingBellAnalyticsLens} from "../src/ClosingBellAnalyticsLens.sol";

/// @title DeployAnalyticsLens
/// @notice Deploys `BlackScholesQuantPricer` (if `STYLUS_PRICER` is not supplied) and the
///         cross-VM-ready `ClosingBellAnalyticsLens` on Robinhood Chain Testnet (46630).
contract DeployAnalyticsLens is Script {
    function run() external {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        address pricerAddr = vm.envOr("STYLUS_PRICER", address(0));

        vm.startBroadcast(deployerKey);

        if (pricerAddr == address(0)) {
            BlackScholesQuantPricer evmPricer = new BlackScholesQuantPricer();
            pricerAddr = address(evmPricer);
        }

        ClosingBellAnalyticsLens lens = new ClosingBellAnalyticsLens(pricerAddr);

        vm.stopBroadcast();

        console2.log("LENS_JSON_START");
        console2.log(
            string.concat(
                '{"chainId":',
                vm.toString(block.chainid),
                ',"quantPricer":"',
                vm.toString(pricerAddr),
                '","analyticsLens":"',
                vm.toString(address(lens)),
                '"}'
            )
        );
        console2.log("LENS_JSON_END");
    }
}
