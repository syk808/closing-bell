// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title TestnetUSDG
/// @notice 6-decimal testnet stand-in for Paxos Global Dollar (USDG) on Robinhood Chain Testnet (46630).
/// @dev Matches Paxos USDG decimals (6). Mainnet deployments use official USDG (0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168).
contract TestnetUSDG is ERC20 {
    uint256 public constant FAUCET_AMOUNT = 1_000 * 1e6; // 1,000 USDG per drip

    constructor() ERC20("Global Dollar (Testnet)", "USDG") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function faucet() external {
        _mint(msg.sender, FAUCET_AMOUNT);
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}
