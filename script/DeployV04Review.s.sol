// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {SICEscrowV04} from "../contracts/SICEscrowV04.sol";

/// @notice Testnet-only deployment used for the W1-3 review (issue #26).
/// @dev Deploys a fresh MockUSDC as well as the escrow, because the review needs a
///      mintable test token and Circle's Base Sepolia faucet requires an account.
///      Reverts unless the chain is Base Sepolia (84532).
contract DeployV04Review is Script {
    uint256 internal constant BASE_SEPOLIA = 84532;

    function run() external {
        if (block.chainid != BASE_SEPOLIA) {
            revert("DeployV04Review: testnet-only, requires Base Sepolia (84532)");
        }

        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        address arbiter = vm.envAddress("ARBITER");
        uint256 mintAmount = vm.envOr("MINT_AMOUNT", uint256(100e6));
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");

        vm.startBroadcast(deployerKey);

        MockUSDC usdc = new MockUSDC();
        SICEscrowV04 escrow = new SICEscrowV04(
            address(usdc), feeRecipient, arbiter, 50, 3 days, false
        );

        // Seed test balances so the flows below can post tasks without a faucet.
        address[4] memory recipients = [
            vm.envAddress("POSTER"),
            vm.envAddress("WORKER"),
            vm.envAddress("ARBITER"),
            feeRecipient
        ];
        for (uint256 i = 0; i < recipients.length; i++) {
            if (recipients[i] != address(0)) usdc.mint(recipients[i], mintAmount);
        }

        vm.stopBroadcast();

        console2.log("ESCROW", address(escrow));
        console2.log("USDC", address(usdc));
        console2.log("CHAIN_ID", block.chainid);
        console2.log("FEE_BPS", uint256(50));
        console2.log("REVIEW_WINDOW", uint256(3 days));
        console2.log("FEE_RECIPIENT", feeRecipient);
        console2.log("ARBITER", arbiter);
        console2.log("MINT_AMOUNT", mintAmount);
        console2.log("VERSION", escrow.VERSION());
    }
}
