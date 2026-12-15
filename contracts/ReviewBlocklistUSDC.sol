// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SicSupportedChain} from "../src/SicSupportedChain.sol";

/// @notice Test-only USDC stand-in that can block recipients, used by the W1-3
///         review to exercise the blocklisted-worker recovery path on Base Sepolia.
/// @dev Reverts on mainnet exactly like `MockUSDC`, and has no owner: anyone can
///      block or unblock, which is enough to reproduce the state the real USDC
///      blacklist produces without needing a privileged key.
contract ReviewBlocklistUSDC is ERC20, SicSupportedChain {
    mapping(address => bool) public blocked;

    error Blocked(address account);

    constructor() ERC20("Review Blocklist USDC", "rbUSDC") {
        _requireSupportedChain();
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setBlocked(address account, bool isBlocked) external {
        blocked[account] = isBlocked;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && blocked[from]) revert Blocked(from);
        if (to != address(0) && blocked[to]) revert Blocked(to);
        super._update(from, to, value);
    }
}
