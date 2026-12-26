# Complex Scenario Reference

This README documents the calculations and invariants verified by
`ComplexScenariosAccounting.t.sol` and `ComplexScenariosStaking.t.sol`. The
intent is that anyone can reproduce every number the tests assert using the
public getters on `TestShMonad` plus the mock stake precompile.

## Test harness recap

* `ShMonadBaseTest` wires up a `TestShMonad` proxy and etches the mock Monad staking
  precompile at `0x000...1000` before the vault is constructed (the constructor
  reads precompile constants).
* `scenarioShMonad` is a payable handle to the deployed proxy. After setup it
  records `baselinePoolLiquidity = getCurrentLiquidity()` and
  `baselineTargetLiquidity = getTargetLiquidity()`. These reflect the deployer
  priming plus the validator registration performed in `setUp`.
* `TestShMonad` exposes allocator internals (`s_globalCapital`,
  validator reward buckets, epoch tracking, etc.) so every assertion can be
  recomputed out of band.
* `_advanceEpoch(bool inDelay)` rolls the block by `MONAD_EPOCH_LENGTH + 1`,
  calls `harnessSyscallOnEpochChange(inDelay)` on the mock precompile, then
  invokes `crank()` on the vault until the pass completes. This mirrors the chain transition that
  drains scheduled stake and materialises gated boosts.

### Windowed state

Cash-flow, pending, revenue, and allocation-revenue structs include an
`alwaysTrue` storage marker. It keeps a rotated slot nonzero to reduce the cost
of later writes, but is not part of any accounting amount. The `*_N(delta)`
getters resolve circular-buffer entries relative to the current internal epoch;
use those helpers instead of assuming a physical array index.

## Useful formulas

```text
totalAssets'  = totalAssets + deposit
queueToStake' = queueToStake + deposit
```

Deposits route through `_accountForDeposit`. The MON initially remains liquid
and enters the current staking queue; the next global crank updates atomic
liquidity and validator allocation.

```text
nativeBalance' = nativeBalance + reward
reward          = validatorPayout + pooledYield + isolatedYield + commission
```

Validator rewards can be split between deferred validator payout, pooled
revenue, isolated revenue, and zero-yield commission. Only the pooled portion
enters global revenue smoothing, and only eligible validator attribution enters
the active allocation signal.

```text
shareAssets = convertToAssets(shares)
netAssets   = previewRedeem(shares)
feeAssets   = shareAssets - netAssets
feeBps      = feeAssets * 10_000 / shareAssets
pool'       = pool - netAssets
```

Instant withdraw burns the previewed shares and deducts the **net** assets from
liquidity. Use `quoteFeeFromGrossAssetsNoLiquidityLimit(gross)` to reverse-engineer
fees from a gross target.

In a valid accounting state, pooled `totalAssets()` is:

```text
globalCapital.stakedAmount
+ address(this).balance
- globalLiabilities.rewardsPayable
- globalLiabilities.redemptionsPayable
- admin.totalZeroYieldPayable
- isolatedTotalAssets
```

`exposeTotalAssets({ treatAsWithdrawal: true })` additionally subtracts current
and unvested smoothed revenue. The conservation scenarios compare deposits,
realized reward components, and net withdrawals against these public/harness
views rather than removed aggregate ledgers.

Fee segments (current config):

| Segment | Utilisation (%) | Fee (%)    |
|---------|-----------------|------------|
| #1      | 0 → 50          | 0.5 → 3.0  |
| #2      | 50 → 100        | 3.0 → 13.0 |

Target liquidity `0` forces fees near the top of segment #2.

## Scenario walkthroughs

### Normal ops

* Goal: multi-user deposits → validator boosts → instant withdraw. Confirms pool
  and target adjustments, earned-revenue weighting, preview accuracy, and
  post-fee liquidity deltas.
* Steps: deposits of `10k`, `5k`, `20k` → advance one epoch → boosts (`3`, `1`,
  `2` ether) spread across validators → advance 10 epochs so boosts are realised
  → redeem capped shares → deposit and immediately withdraw `1k` net after fees.
* Expectations: target liquidity increases by `(depositTotal * TARGET_FLOAT) /
  SCALE`, pool liquidity tracks the target when unused, boosted funds stay gated
  until the next epoch, and instant withdraw burns `previewWithdraw` shares while
  reducing pool liquidity by the realised net.

### Black swan deposit

* Goal: a single large deposit is absorbed exactly once by the allocator.
* Steps: seed modest deposits and boosts to establish a baseline → record
  `targetBefore`, `poolBefore`, and `totalAssetsBefore` → deposit `200_000 ether`
  in one call → advance a few epochs → compare `targetAfter`, `poolAfter`, and
  `totalAssetsAfter`.
* Expectations: `targetAfter = (totalAssetsAfter * TARGET_FLOAT) / SCALE`,
  `poolAfter = targetAfter` while utilisation is zero, and
  `totalAssetsAfter - totalAssetsBefore = massiveDeposit`.

### Fee curve probes

* `test_ShMonad_FeeBoundsAcrossUtilization`: samples a small withdraw at low
  utilisation, then a large withdraw near max utilisation. Confirms the fee in
  basis points does not shrink as the pool empties.
* `test_ShMonad_FeeMonotonicWithUtilization`: halves a position, then recomputes
  fees on the reduced liquidity to verify monotonicity.
* `test_ShMonad_FeeContinuityAroundFiftyPercent`: snapshots just below and just
  above the 50% utilisation boundary and asserts the fee delta stays within
  15 basis points.
* `test_ShMonad_FlatMaxFeeWhenTargetZero`: measures a baseline withdraw, toggles
  `setPoolTargetLiquidityPercentage(0)`, and confirms the fee climbs toward the
  configured maximum.

### Accounting conservation

* `test_ShMonad_AccountingConservation`: tracks deposits, boosts, and partial
  redeems against `totalAssets()` using `exposeTotalAssets({treatAsWithdrawal:
  true})`. Boosts remain gated until the next epoch transition, ensuring the
  ledger holds over multiple epochs.

### Delay window behaviour

* `test_ShMonad_DelayWindowDelegationSchedulesTwoEpochsOut`: after a delay-window
  epoch rollover, fresh delegations merge in `nextDeltaStake` with
  `nextDeltaEpoch = epoch + 2`.
* `test_ShMonad_DelayWindowUndelegateRequiresExtraEpochs`: requests an
  undelegation inside the delay window, verifies the withdrawal ticket is
  deferred by two additional epochs, and proves early withdrawals revert.

### Reward gating and validator state

* `test_ShMonad_ScheduledStakeDoesNotEarnPriorRewards`: schedules extra stake
  after rewards are posted and shows the scheduled amount does not dilute prior
  rewards when `claimRewards` runs.
* `test_ShMonad_ExternalRewardRequiresConsensus`: enforces that only validators
  already in the consensus set may call `externalReward`.
* `test_ShMonad_AuthWithdrawnClearsNextEpoch`: validates that a validator flagged
  as withdrawn clears the flag one epoch after meeting the minimum stake.
* `test_ShMonad_CompoundSettlesRewardsBeforeRedelegation`: when a delegator calls
  `compound`, the principal stays constant while the rewards are scheduled for
  the next epoch (`deltaEpoch = epoch + 1`).

## Boost size note

The mock precompile requires 50M MON stake to accept `externalReward`. Boosts in
these tests stay well below that so we focus on allocator behaviour; the real
path is exercised on chain.

## Running

```bash
forge test --match-path test/shmonad/scenarios/ComplexScenariosAccounting.t.sol
forge test --match-path test/shmonad/scenarios/ComplexScenariosStaking.t.sol
```

Inspect `TestShMonad` getters (or add temporary logs) to recompute any values
referenced above.
