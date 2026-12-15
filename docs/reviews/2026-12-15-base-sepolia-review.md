# SICEscrowV04 review — Base Sepolia

Review target: `contracts/SICEscrowV04.sol` (`SICEscrow-0.4.0-draft`)
Design reference: `docs/design/v0.4.md`
Scope: bounty W1-3 (issue #26). Local Foundry tests plus a live deployment on Base Sepolia (chain 84532).

Nothing in this report was signed for, paid for, or executed against a user's funds. Every transaction below went to contracts deployed by this review, on a testnet, using test USDC.

## Testnet record

| Item | Value |
|---|---|
| Chain | Base Sepolia, chain id `84532` |
| `SICEscrowV04` | [`0x77E8b353745ea2D511Da40abfAB95dD61792e9e8`](https://sepolia.basescan.org/address/0x77E8b353745ea2D511Da40abfAB95dD61792e9e8) |
| `MockUSDC` | [`0xB7Af430C241158B4A93925D2458D380c14660f94`](https://sepolia.basescan.org/address/0xB7Af430C241158B4A93925D2458D380c14660f94) |
| `ReviewBlocklistUSDC` | [`0xb2f78C9Ac2baCA02C71D093BEBb7c370Fa65431d`](https://sepolia.basescan.org/address/0xb2f78C9Ac2baCA02C71D093BEBb7c370Fa65431d) |
| `SICEscrowV04` #2 (blocklist) | [`0xdFea930ea22C3558ED33DDdFD9ACb46DD1dECd9E`](https://sepolia.basescan.org/address/0xdFea930ea22C3558ED33DDdFD9ACb46DD1dECd9E) |
| Deploy tx | [`0x42907a4307441a6f1c5ac392c6ead6c36ceecc8092f8bd51016e28e384ddeb29`](https://sepolia.basescan.org/tx/0x42907a4307441a6f1c5ac392c6ead6c36ceecc8092f8bd51016e28e384ddeb29) |
| Deployer / poster | `0x878aFE2dA17a1463A6D81B62fAF4dafBF1744b86` |
| Worker | `0x87f21a879FDEEDBca00be2d0DB5681cc440E9A3C` |
| Per-task arbiter | `0x29D4e6E2F1751688a0BC46498A03B5989f1AA096` |
| Fee recipient | `0x9D9C797FE34B344673A0586Eb0581084340D52Fd` |
| Fee / review window | `50 bps` / `3 days` |
| Test token | `MockUSDC` (6 decimals, open mint). Circle's Base Sepolia USDC was not used because its faucet requires an account; issue #26 explicitly permits a test USDC. |

Local baseline: `forge test` → **59 passed** before this review, **64 passed** after adding `test/SICEscrowV04Review.t.sol` (5 new, no regressions).

---

## High

### H-1 — A disputed task has no time-based exit; either party can freeze the funds indefinitely

`disputeTask` is callable by the poster *or* the worker. Once `status == Disputed`, `resolveDispute` by the arbiter is the **only** state-changing entry point that can move the task. There is no timeout, no escalation, and no owner override.

This is asymmetric with the rest of the design. For `Submitted`, `docs/design/v0.4.md` deliberately provides a liveness escape so a silent poster cannot trap the worker:

> "If we do nothing, anyone can call `finalizeTask` after `reviewWindow`, and the worker gets paid."

`Disputed` has no equivalent. The design doc does not mention a dispute timeout anywhere.

Consequences:

- Either party can unilaterally open the frozen state for the cost of one transaction.
- The freeze duration is bounded only by arbiter availability, which is unbounded — the design explicitly makes the arbiter a single address, and discloses that the deploying team's address is that arbiter.
- If that key is lost or the address stops responding, the escrowed amount is unrecoverable by anyone, including the owner (who has no sweep by design).

**Reproduction:** `test_f1_disputeHasNoTimeBasedEscape` and `test_f1_eitherPartyCanFreezeTheFunds` in `test/SICEscrowV04Review.t.sol`. Both pass. The first warps ten years past the dispute and asserts that `refundTask`, `cancelTask`, `acceptTask` and `finalizeTask` all still revert, with `totalEscrowed` unchanged and `claimableTotal == 0`.

**On-chain:** task 2, disputed at [`0xcd41cd344556689f2371c8957065992cc71af4f5a32bc3707df2ff89a35165ff`](https://sepolia.basescan.org/tx/0xcd41cd344556689f2371c8957065992cc71af4f5a32bc3707df2ff89a35165ff), gas 58,816. Resolution only became possible when the arbiter acted at [`0x830092d3115d1ea02638fa25ae2e8af5b6fc8b7f709782b26ed97a6163f648e7`](https://sepolia.basescan.org/tx/0x830092d3115d1ea02638fa25ae2e8af5b6fc8b7f709782b26ed97a6163f648e7), gas 137,598. In between, no other call can succeed.

**Exact fix:** add a dispute deadline and a liveness path that does not depend on the arbiter. Minimal version:

```solidity
uint64 public constant DISPUTE_MAX = 7 days;   // per-task override optional

function resolveDispute(uint256 taskId, uint16 workerShareBps) external nonReentrant { ... }

/// If the arbiter stays silent past the window, either party may settle on the
/// default split (full acceptance), mirroring `finalizeTask` for `Submitted`.
function expireDispute(uint256 taskId) external nonReentrant {
    Task storage task = _requireTask(taskId);
    if (task.status != Status.Disputed) revert InvalidStatus(task.status);
    if (block.timestamp < uint256(task.submittedAt) + uint256(reviewWindow) + DISPUTE_MAX)
        revert DisputeNotExpired();
    _settle(taskId, task, task.amount, Status.Accepted, true);
}
```

If full acceptance is too generous to the worker, the fallback could instead be `workerShareBps = 5000`. Either choice is better than an unbounded freeze; the important property is that *some* party can act without the arbiter. Whatever is chosen must be added to `docs/design/v0.4.md`, which currently says nothing about it.

---

## Medium

### M-1 — `claimTask` lets any address lock a direct-hire task until the deadline

`claimTask` is permissionless and first-come. `_take` requires `task.status == Open`, and `assignWorker` and `cancelTask` both require `Open` as well. So once an unrelated address claims, the poster cannot redirect the task to their intended worker and cannot cancel.

The funds stay in `totalEscrowed` until `block.timestamp > deadline`, at which point anyone may `refundTask`. With the maximum deadline of 30 days that is a 30-day lock, at zero cost to the attacker beyond gas.

Bounties are unaffected (`BountyMode` rejects `claimTask`), so this only affects the open `claimTask` path that `docs/design/v0.4.md` says is retained:

> "The open `claimTask` path remains for tasks that were not posted as bounties."

**Reproduction:** `test_f2_claimFirstBlocksAssignAndCancelUntilDeadline` passes. It claims from an unrelated address, then asserts `assignWorker` reverts `InvalidStatus(Assigned)` and `cancelTask` reverts `NotCancellable(Assigned)`, and that `refundTask` still reverts `DeadlineNotReached` at the deadline itself.

**On-chain:** not reproduced on Base Sepolia because the fix is independent of deployment; the local test is sufficient and avoids locking real testnet funds for 30 days.

**Note:** inherited from v0.3 — `src/SICEscrow.sol` has the same `_take` and `refundTask` shape. It is listed here because a fresh v0.4 deployment inherits it.

**Exact fix:** let the poster recover an `Assigned` task that the assigned worker has not acted on:

```solidity
function cancelTask(uint256 taskId) external nonReentrant {
    Task storage task = _requireTask(taskId);
    if (msg.sender != task.poster) revert NotPoster();
    // was: if (task.status != Status.Open) revert NotCancellable(task.status);
    if (task.status == Status.Assigned && task.submittedAt == 0) {
        _close(taskId, task, 0, Status.Cancelled);
        return;
    }
    if (task.status != Status.Open) revert NotCancellable(task.status);
    ...
}
```

`task.submittedAt == 0` keeps this safe: a worker who has already submitted is protected, while a claimer who never acted is not. This also removes the need for the poster to wait out the deadline.

---

## Low

### L-1 — `previewRelease` ignores the dispute and returns a full-acceptance split

```solidity
function previewRelease(uint256 taskId) external view returns (uint256 workerNet, uint256 fee, uint256 posterRefund) {
    Task storage task = _requireTask(taskId);
    return _preview(task.amount, task.amount, task.feeBpsSnapshot);
}
```

The second argument is hard-coded to `task.amount`, so the function always previews a full acceptance regardless of state. On a task in `Disputed`, the numbers it returns cannot be produced by any reachable path, because `finalizeTask` and `acceptTask` both require `Submitted`.

After settlement `task.amount` is zeroed, so the same call silently returns `(0, 0, 0)`. One selector therefore means two different things depending on lifecycle stage.

`previewRelease` is not listed in the interface section of `docs/design/v0.4.md` and is not discussed anywhere in the design, so an integrator has no way to learn its semantics from the documentation.

**Reproduction:** `test_f3_previewReleaseIgnoresDisputeState` passes.

**On-chain:** task 2 previewed as `(995000, 5000, 0)` while in `Disputed`, then `(0, 0, 0)` after resolution.

**Exact fix:** make the state explicit, or drop the function:

```solidity
function previewRelease(uint256 taskId, uint16 workerShareBps)
    external view returns (uint256 workerNet, uint256 fee, uint256 posterRefund)
{
    Task storage task = _requireTask(taskId);
    return _preview(task.amount, _applyBps(task.amount, workerShareBps), task.feeBpsSnapshot);
}
```

Passing `10000` reproduces today's behaviour exactly, while a disputed caller can pass the share they actually expect. Document both the parameter and the post-settlement zero result in the design's interface section.

---

### L-2 — A positive dispute share can round down to zero, and the task is then marked `Refunded`

`_applyBps` uses `Math.mulDiv(..., Math.Rounding.Floor)`. For a dust task, a nonzero `workerShareBps` can floor to zero:

```
amount = 1 (1e-6 USDC), workerShareBps = 9999
workerGross = floor(1 * 9999 / 10000) = 0  →  terminal = Refunded
```

The worker is awarded 99.99% and receives nothing, and the terminal status reports `Refunded` rather than `Resolved`, which misstates what happened for anyone reading the chain afterwards. The contract only rejects `amount == 0`, so dust tasks are accepted.

This is the same floor rounding the design documents for fees ("The fee is 50 bps at deployment, charged only on the worker's gross, rounded down"), but there the rounding direction favours the worker. For dispute shares the direction favours the poster, and at the extreme it inverts the arbiter's decision.

**Reproduction:** `test_f4_positiveDisputeShareCanRoundToZero` passes. It asserts `claimable(worker) == 0` despite `workerShareBps = 9999`, and that the status is `Refunded`.

**Note:** also inherited — `src/SICEscrow.sol` uses the same `_applyBps`.

**Exact fix:** refuse shares that cannot be represented, so the arbiter learns immediately instead of settling a silent zero:

```solidity
uint256 workerGross = _applyBps(amount, workerShareBps);
if (workerShareBps > 0 && workerGross == 0) revert ShareNotRepresentable(workerShareBps, amount);
```

Alternatively enforce a `MIN_TASK_AMOUNT` floor of at least `10000` base units (0.01 USDC) in `_open`, which removes the condition entirely and is likely desirable anyway.

---

## Informational

### I-1 — Design doc gaps

- The interface section of `docs/design/v0.4.md` omits `previewRelease`, `effectiveArbiter`, `getTask`, `quoteFee`, and every setter (`setFeeBps`, `setFeeRecipient`, `setNewTasksPaused`, `setMaxTaskAmount`, `setMaxTotalEscrowed`). `previewRelease` is the only one of these with non-obvious semantics (see L-1).
- The design documents the "poster sets themselves as arbiter" tradeoff explicitly and correctly (section on arbiter choice). That is **not** a finding — it is disclosed, and `effectiveArbiter(taskId)` plus `paymentChallenge(taskId)` expose the address before work is delivered, which is the right mitigation.
- The design says nothing about dispute timeouts at all (H-1).
- `Task.disputeReasonHash` is written by `disputeTask` and never read by any logic path; it is only exposed through the struct getter.

### I-2 — `proposalCount` is never decremented

`proposalCount[taskId]` only ever increases, so after a refund or cancellation it stays non-zero forever. This is currently harmless because the counter is only read by `cancelTask`, but it means the counter is "proposals ever received", not "proposals outstanding", which is worth a comment if it is ever used for another purpose.

### I-3 — Minimum review window is 60 seconds

`MIN_REVIEW_WINDOW = 60` lets a deployment configure a 60-second review. Because the worker chooses when to call `submitResult`, a short window means the poster may have under a minute to dispute before anyone can `finalizeTask`. The design suggests a 3-day window and this is a constructor parameter, so it is a deployment-configuration note rather than a code defect — but it is worth stating as a recommended lower bound in the docs.

---

## Gas measurements

20 successful transactions on Base Sepolia, 2,007,293 gas in total.

| Metric | Gas |
|---|---|
| Maximum | 221,437 (`postTask` with a per-task arbiter) |
| Median | 76,406 |
| Mean | 100,365 |
| Minimum | 44,012 (`setBlocked` on the test token) |

By operation:

| Operation | Gas | Tx |
|---|---:|---|
| `postTask` (per-task arbiter) | 221,437 | [`0x8f45d4d8…`](https://sepolia.basescan.org/tx/0x8f45d4d8f9bf1308cf32c6c9cc7d85618175630fd3df9f46c6ba49a1419bf58f) |
| `postTask` (blocklist run) | 205,718 | [`0x7f236316…`](https://sepolia.basescan.org/tx/0x7f2363164037d15d056f2820b4f6bacf7504929a5286e414f6a4384face97a7b) |
| `postBounty` | 201,203 | [`0x5216cab1…`](https://sepolia.basescan.org/tx/0x5216cab148f76e92563808873ec36bfe4dbcebd168fcd25c57599a705796840f) |
| `postTask` (short deadline) | 184,197 | [`0xe5ad6bfe…`](https://sepolia.basescan.org/tx/0xe5ad6bfe7ee707a52cbd3b519eeda68f876207cc5cba6a43ed267388ff0d642a) |
| `resolveDispute` (6000 bps) | 137,598 | [`0x830092d3…`](https://sepolia.basescan.org/tx/0x830092d3115d1ea02638fa25ae2e8af5b6fc8b7f709782b26ed97a6163f648e7) |
| `acceptTask` | 110,174 | [`0x24a09e8e…`](https://sepolia.basescan.org/tx/0x24a09e8ecc6b46fd47ac533f318e915ace413985f211df23c78bbeb8f6302f90) |
| `claimFor` (blocklisted worker) | 97,891 | [`0x2e32bf5b…`](https://sepolia.basescan.org/tx/0x2e32bf5b20844809c1b8e2acf956710ce8cc12cfe552be6d2741c165541e83d0) |
| `selectSubmission` | 80,522 | [`0x7be55a48…`](https://sepolia.basescan.org/tx/0x7be55a4878553cc7fd16b321368eeae6a744d323aa394b7a99ba0f09f469fe01) |
| `claimFor` (normal) | 76,406 | [`0x07237efe…`](https://sepolia.basescan.org/tx/07237efe03f3efbbb7960689e56bcbbfe5999b1ed3bfe38d884938d39ee16bc5) |
| `submitProposal` (first) | 75,899 | [`0x0e7bac19…`](https://sepolia.basescan.org/tx/0x0e7bac1904610bd5572fa51484bd653928c4e2d5accb983db6928fa5dfc3aba3) |
| `claim` (fee) | 70,200 | [`0xbd764e14…`](https://sepolia.basescan.org/tx/0xbd764e141876a7a311421563124c9b20b1d9b5b31f0b5b873b41ab40b6b594e4) |
| `disputeTask` | 58,816 | [`0xcd41cd34…`](https://sepolia.basescan.org/tx/0xcd41cd344556689f2371c8957065992cc71af4f5a32bc3707df2ff89a35165ff) |
| `submitProposal` (second) | 58,799 | [`0x7e759888…`](https://sepolia.basescan.org/tx/0x7e7598884a906f133bbd3bd57cadd75a662aff5ae90b273f49238792b66a605e) |
| `assignWorker` | 56,917 | [`0xfae77ba7…`](https://sepolia.basescan.org/tx/0xfae77ba7d091d073cad80c2fb72951d04a1b59ba6706ca7e6ad659581439834b) |
| `submitResult` | 56,892 | [`0xf123040b…`](https://sepolia.basescan.org/tx/0xf123040bc024d53e1f600b94a2fc582f55ff19ab6f19eb891b7414ab14cba08b) |
| `refundTask` | 46,629 | [`0x8a7c2267…`](https://sepolia.basescan.org/tx/0x8a7c22671341d898a0b11d6940f9eefa2f611d6abee0254315fd7b0dc2d8a50f) |
| `setBlocked` (test token) | 44,012 | [`0x8acf2d36…`](https://sepolia.basescan.org/tx/0x8acf2d36fdde6e88ca0729e1eb6462233158cf246e0287ba2f0fad53925ddf18) |

The cheapest write path is `submitResult`/`assignWorker` at ~57k; task creation dominates at ~184–221k because of the storage writes for the task struct plus the ERC-20 transfer in. Nothing here is unexpectedly expensive for a struct of this size.

---

## Flow coverage

Every flow in the design was executed against the Base Sepolia deployment.

| Flow | Result | Evidence |
|---|---|---|
| Post a bounty with proposals | Pass | [`0x5216cab1…`](https://sepolia.basescan.org/tx/0x5216cab148f76e92563808873ec36bfe4dbcebd168fcd25c57599a705796840f) then two `submitProposal`; `proposalCount == 2` |
| Poster selects the second proposal | Pass | [`0x7be55a48…`](https://sepolia.basescan.org/tx/0x7be55a4878553cc7fd16b321368eeae6a744d323aa394b7a99ba0f09f469fe01), status → `Submitted` |
| Submit | Pass | [`0xf123040b…`](https://sepolia.basescan.org/tx/0xf123040bc024d53e1f600b94a2fc582f55ff19ab6f19eb891b7414ab14cba08b) |
| Accept | Pass | [`0x24a09e8e…`](https://sepolia.basescan.org/tx/0x24a09e8ecc6b46fd47ac533f318e915ace413985f211df23c78bbeb8f6302f90); split 995000 / 5000 exactly 50 bps |
| Pull-based claim to another address | Pass | [`0x314bc1d3…`](https://sepolia.basescan.org/tx/0x314bc1d38d5ea22b1864b2fd506fec1c41e4c835588e35d12483b49324c0f66d), worker → `0x…dEaD` received 995000 |
| `claimFor` relayed signature | Pass | [`0x07237efe…`](https://sepolia.basescan.org/tx/07237efe03f3efbbb7960689e56bcbbfe5999b1ed3bfe38d884938d39ee16bc5), nonce 1 → 2, relayer was a third party |
| Expired signature rejected | Pass | `ClaimExpired` |
| Replay of a used signature rejected | Pass | `BadClaimSignature` (nonce consumed) |
| Deadline refund | Pass | Before deadline `DeadlineNotReached` at [`0xe5ad6bfe…`](https://sepolia.basescan.org/tx/0xe5ad6bfe7ee707a52cbd3b519eeda68f876207cc5cba6a43ed267388ff0d642a); after, anyone refunds at [`0x8a7c2267…`](https://sepolia.basescan.org/tx/0x8a7c22671341d898a0b11d6940f9eefa2f611d6abee0254315fd7b0dc2d8a50f) |
| Per-task arbiter | Pass | `effectiveArbiter(task2) == 0x29D4e6E2…`, not the deployment arbiter |
| Non-arbiter cannot resolve | Pass | Poster call reverts `NotArbiter` |
| Dispute and resolve | Pass | [`0xcd41cd34…`](https://sepolia.basescan.org/tx/0xcd41cd344556689f2371c8957065992cc71af4f5a32bc3707df2ff89a35165ff) then [`0x830092d3…`](https://sepolia.basescan.org/tx/0x830092d3115d1ea02638fa25ae2e8af5b6fc8b7f709782b26ed97a6163f648e7); 6000 bps → 597000 / 400000 / 3000, summing to 1000000 |
| Blocklisted-worker recovery | Pass | Claim to self reverts `Blocked(0x87f21a87…)`; `claimFor` to `0x…fACE` succeeds at [`0x2e32bf5b…`](https://sepolia.basescan.org/tx/0x2e32bf5b20844809c1b8e2acf956710ce8cc12cfe552be6d2741c165541e83d0) |

### Accounting invariant

At the end of the run on the primary deployment:

```
totalEscrowed   = 0
claimableTotal  = 1,403,000
USDC.balanceOf  = 1,403,000
```

The two agree exactly, which is the invariant the fuzz test in the existing suite asserts. No USDC was created or destroyed by any settlement path; every split summed back to the deposited amount.

---

## Design doc vs. code

Checked against `docs/design/v0.4.md`:

| Design statement | Code |
|---|---|
| Fee 50 bps, rounded down, only on worker gross | Matches (`_applyBps` floor) |
| Refund, cancel, and a zero-award dispute charge no fee | Matches |
| Per-task cap 100 USDC, TVL cap 1000 USDC | Matches (`ABSOLUTE_MAX_*`, enforced in both directions) |
| Liability is `totalEscrowed + claimableTotal` | Matches in `_open` and `setMaxTotalEscrowed` |
| "No USDC moves in `accept`, `finalize`, `resolve`, `refund`, or `cancel`" | Matches — all five only write `claimable` |
| Owner cannot seize escrow, change the token, or raise caps | Matches (`usdc` is `immutable`, no sweep, caps bounded) |
| Expired signature reverts without consuming the nonce | Matches — `ClaimExpired` precedes the nonce write |
| Only the per-task arbiter may resolve; the default cannot override | Matches — poster call reverts `NotArbiter` |
| Poster cannot `cancel` a bounty once a proposal exists | Matches (`ProposalsPending`) |
| After the deadline anyone may `refundTask` for the full amount | Matches |
| Poster-as-arbiter is a disclosed tradeoff, exposed via `effectiveArbiter` | Matches — disclosed, not a defect |
| *(silent on dispute timeouts)* | **No code, no doc — see H-1** |
| *(silent on `previewRelease` semantics)* | **Code exists, doc absent — see L-1** |

---

## Not covered

- **No mainnet deployment.** Everything here is Base Sepolia, per the issue. The `SicSupportedChain` guard was exercised only in its testnet branch; the mainnet branch of `SICEscrowV04` (`mainnetEnabled == true`) was not deployed.
- **No economic attack modelling.** This review did not attempt MEV, griefing cost accounting beyond M-1, or fee-recipient manipulation scenarios beyond what the code makes structurally obvious.
- **No formal verification.** The existing fuzz invariant for `totalEscrowed + claimableTotal` is a good start; it was not extended.
- **Circle's Base Sepolia USDC was not used**, so behaviour against the real testnet USDC (including its blacklist) is inferred from `MockUSDC` plus the local `BlocklistToken`-style stand-in, not observed on chain.

## Reproduction

```bash
forge test                                  # 64 passing (59 baseline + 5 new)
forge test --match-path test/SICEscrowV04Review.t.sol -vv
```

Deployment and flow scripts used for this review: `script/DeployV04Review.s.sol`, `contracts/ReviewBlocklistUSDC.sol`.
