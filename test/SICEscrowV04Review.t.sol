// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {SICEscrowV04} from "../contracts/SICEscrowV04.sol";

/// @notice Reproduction tests written for bounty W1-3 (issue #26).
///         Each test pins a behaviour that the existing suite does not cover.
contract SICEscrowV04ReviewTest is Test {
    uint64 internal constant REVIEW_WINDOW = 3 days;
    uint256 internal constant TASK = 1_000_000; // 1 USDC
    uint256 internal constant WORKER_KEY = 0xA11CE;

    MockUSDC internal usdc;
    SICEscrowV04 internal escrow;
    address internal poster;
    address internal worker;
    address internal attacker;
    address internal treasury;
    address internal arbiter;

    function setUp() public {
        usdc = new MockUSDC();
        poster = makeAddr("poster");
        worker = vm.addr(WORKER_KEY);
        attacker = makeAddr("attacker");
        treasury = makeAddr("treasury");
        arbiter = makeAddr("arbiter");
        escrow = new SICEscrowV04(address(usdc), treasury, arbiter, 50, REVIEW_WINDOW, false);
        usdc.mint(poster, 1_000e6);
        vm.prank(poster);
        usdc.approve(address(escrow), type(uint256).max);
    }

    // ---------------------------------------------------------------- helpers

    function _hireAndSubmit() internal returns (uint256 id) {
        vm.prank(poster);
        id = escrow.postTask(TASK, uint64(block.timestamp + 7 days), keccak256("spec"), address(0));
        vm.prank(poster);
        escrow.assignWorker(id, worker);
        vm.prank(worker);
        escrow.submitResult(id, keccak256("result"));
    }

    // ------------------------------------------------- F1: dispute deadlock

    /// A task in `Disputed` has exactly one exit: the arbiter calling
    /// `resolveDispute`. No passage of time, and no call by either party,
    /// can move it. `finalizeTask` deliberately provides a "poster silence
    /// pays the worker" escape for `Submitted`, but `Disputed` has no
    /// equivalent liveness guarantee.
    function test_f1_disputeHasNoTimeBasedEscape() public {
        uint256 id = _hireAndSubmit();
        vm.prank(worker);
        escrow.disputeTask(id, keccak256("bad work"));

        assertEq(uint8(escrow.getTask(id).status), uint8(SICEscrowV04.Status.Disputed));

        // Ten years pass. Every state-changing entry point still refuses.
        vm.warp(block.timestamp + 10 * 365 days);

        vm.prank(poster);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.NotRefundable.selector, SICEscrowV04.Status.Disputed));
        escrow.refundTask(id);

        vm.prank(poster);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.NotCancellable.selector, SICEscrowV04.Status.Disputed));
        escrow.cancelTask(id);

        vm.prank(poster);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.InvalidStatus.selector, SICEscrowV04.Status.Disputed));
        escrow.acceptTask(id);

        // Even the liveness escape for Submitted does not reach Disputed.
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.InvalidStatus.selector, SICEscrowV04.Status.Disputed));
        escrow.finalizeTask(id);

        // Only the arbiter can move it, and only while it is Disputed.
        vm.prank(poster);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.NotArbiter.selector));
        escrow.resolveDispute(id, 0);

        // The escrow still holds the full amount and nothing is credited,
        // so the liability is frozen rather than merely delayed.
        assertEq(usdc.balanceOf(address(escrow)), TASK);
        assertEq(escrow.totalEscrowed(), TASK);
        assertEq(escrow.claimableTotal(), 0);
        assertEq(escrow.claimable(worker), 0);
        assertEq(escrow.claimable(poster), 0);
    }

    /// Either party can open the deadlock state unilaterally, so either side
    /// can freeze the funds indefinitely while the arbiter is unresponsive.
    function test_f1_eitherPartyCanFreezeTheFunds() public {
        uint256 id = _hireAndSubmit();

        vm.prank(worker);
        escrow.disputeTask(id, keccak256("worker disagrees"));
        assertEq(uint8(escrow.getTask(id).status), uint8(SICEscrowV04.Status.Disputed));

        // The poster alone can also open it, which means the poster can
        // prevent `finalizeTask` from ever paying the worker.
        uint256 id2 = _hireAndSubmit();
        vm.prank(poster);
        escrow.disputeTask(id2, keccak256("poster disagrees"));

        vm.warp(block.timestamp + REVIEW_WINDOW + 1);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.InvalidStatus.selector, SICEscrowV04.Status.Disputed));
        escrow.finalizeTask(id2);
    }

    // ------------------------------------------- F2: claim-first assignment grief

    /// `claimTask` is first-come and permissionless. Once an unrelated address
    /// claims, `assignWorker` and `cancelTask` both refuse, so a direct-hire
    /// task cannot be redirected to the intended worker and the poster's funds
    /// stay locked until the deadline.
    function test_f2_claimFirstBlocksAssignAndCancelUntilDeadline() public {
        uint64 deadline = uint64(block.timestamp + 30 days);
        vm.prank(poster);
        uint256 id = escrow.postTask(TASK, deadline, keccak256("spec"), address(0));

        // Anyone can claim, with no bond and no relationship to the poster.
        vm.prank(attacker);
        escrow.claimTask(id);
        assertEq(escrow.getTask(id).worker, attacker);
        assertEq(uint8(escrow.getTask(id).status), uint8(SICEscrowV04.Status.Assigned));

        // The poster can no longer point the task at their intended worker.
        vm.prank(poster);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.InvalidStatus.selector, SICEscrowV04.Status.Assigned));
        escrow.assignWorker(id, worker);

        // Nor can the poster back out early.
        vm.prank(poster);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.NotCancellable.selector, SICEscrowV04.Status.Assigned));
        escrow.cancelTask(id);

        // The escrow is locked for the whole remaining deadline.
        assertEq(usdc.balanceOf(address(escrow)), TASK);
        assertEq(escrow.totalEscrowed(), TASK);

        // Nothing else helps: the attacker never submits, so the Submitted
        // paths are unreachable too.
        vm.warp(deadline);
        vm.prank(poster);
        vm.expectRevert(abi.encodeWithSelector(SICEscrowV04.DeadlineNotReached.selector));
        escrow.refundTask(id);

        // Only strictly after the deadline can anyone release the funds.
        vm.warp(uint256(deadline) + 1);
        escrow.refundTask(id);
        assertEq(escrow.claimable(poster), TASK);
        assertEq(usdc.balanceOf(address(escrow)), TASK); // still held until pulled
        assertEq(escrow.totalEscrowed(), 0);

        vm.prank(poster);
        escrow.claim(poster, TASK);
        assertEq(usdc.balanceOf(poster), 1_000e6);
    }

    // ------------------------------------- F3: previewRelease during a dispute

    /// `previewRelease` always previews a full acceptance, whatever the task's
    /// actual state. On a disputed task the numbers it returns are not the
    /// numbers any resolution path can produce.
    function test_f3_previewReleaseIgnoresDisputeState() public {
        uint256 id = _hireAndSubmit();

        // Before the dispute: full accept split, which is correct.
        (uint256 wn, uint256 fee, uint256 pr) = escrow.previewRelease(id);
        assertEq(wn, 995_000);
        assertEq(fee, 5_000);
        assertEq(pr, 0);

        vm.prank(worker);
        escrow.disputeTask(id, keccak256("reason"));

        // Still reports a full acceptance even though the only reachable
        // resolutions are Refunded / Accepted / Resolved at the arbiter's
        // discretion, and `finalizeTask` is no longer callable.
        (wn, fee, pr) = escrow.previewRelease(id);
        assertEq(wn, 995_000, "previewRelease does not reflect the dispute");
        assertEq(fee, 5_000);
        assertEq(pr, 0);
        assertFalse(
            escrow.getTask(id).status == SICEscrowV04.Status.Submitted,
            "task is not Submitted, so a full-accept preview cannot be realised"
        );

        // After settlement it silently returns zeros, because `task.amount`
        // was zeroed, so the same call means two different things.
        vm.prank(arbiter);
        escrow.resolveDispute(id, 5_000);
        (wn, fee, pr) = escrow.previewRelease(id);
        assertEq(wn, 0);
        assertEq(fee, 0);
        assertEq(pr, 0);
    }

    // --------------------------------- F4: dispute share rounds down to zero

    /// `_applyBps` floors, so a positive worker share on a dust task awards
    /// the worker exactly zero and flips the terminal status to `Refunded`.
    function test_f4_positiveDisputeShareCanRoundToZero() public {
        // 1 base unit of USDC (1e-6 USDC), far below any realistic task, but
        // the contract only rejects `amount == 0`.
        uint256 dust = 1;
        usdc.mint(poster, dust);
        vm.prank(poster);
        uint256 id = escrow.postTask(dust, uint64(block.timestamp + 1 days), keccak256("spec"), address(0));
        vm.prank(poster);
        escrow.assignWorker(id, worker);
        vm.prank(worker);
        escrow.submitResult(id, keccak256("result"));
        vm.prank(worker);
        escrow.disputeTask(id, keccak256("reason"));

        // The arbiter awards the worker 99.99% of the task.
        vm.prank(arbiter);
        escrow.resolveDispute(id, 9_999);

        // The worker receives nothing and the status is `Refunded`, not
        // `Resolved`, because floor(1 * 9999 / 10000) == 0.
        assertEq(escrow.claimable(worker), 0, "worker awarded 99.99% received 0");
        assertEq(escrow.claimable(poster), dust);
        assertEq(uint8(escrow.getTask(id).status), uint8(SICEscrowV04.Status.Refunded));
        assertEq(escrow.claimableTotal(), dust);
    }
}
