// SPDX-License-Identifier: GPL-3.0-only
pragma solidity ^0.8.30;

import {Test} from "@forge-std/Test.sol";
import {IOracle} from "@/interfaces/IOracle.sol";
import {BondConfig} from "@/libraries/BondConfig.sol";
import {SentinelOracle} from "@/SentinelOracle.sol";
import {SentinelOracleRequest} from "@/libraries/SentinelOracleRequests.sol";
import {SentinelOracleCommitment, SentinelOracleCommitmentMap} from "@/libraries/SentinelOracleCommitments.sol";
import {MockERC20} from "@test/util/MockERC20.sol";

contract SentinelOracleTest is Test {
    // ============================================================
    // CONSTANTS
    // ============================================================

    uint96 constant REQUEST_FEE = 10_000; // 1 cent in a 6-decimal token (e.g. USDC)
    uint32 constant BOND_MULTIPLIER = 2;
    uint96 constant BOND_TARGET = REQUEST_FEE * BOND_MULTIPLIER; // 20_000
    uint32 constant SLASHING_MULTIPLIER = 2;
    uint96 constant SLASH_AMOUNT = REQUEST_FEE * SLASHING_MULTIPLIER; // 20_000, equal to BOND_TARGET by default
    uint32 constant COMMIT_WINDOW = 12;
    uint32 constant REVEAL_WINDOW = 12;
    uint32 constant GOVERNANCE_DELAY = 100;
    uint24 constant INITIAL_DAO_FEE_SHARE = 0;
    string constant CHARTER_ENS = "safenet-charter.safe.eth";
    uint32 constant ARBITRATION_TIMEOUT = 20;

    bytes32 constant REQUEST_ID = keccak256("request-1");
    bytes32 constant SALT_1 = keccak256("salt-1");
    bytes32 constant SALT_2 = keccak256("salt-2");
    bytes32 constant SALT_3 = keccak256("salt-3");

    // ============================================================
    // STATE
    // ============================================================

    SentinelOracle public oracle;
    MockERC20 public token;

    address public arbitrator;
    address public governance;
    address public protocolFundsReceiver;
    address public proposer;
    address public sponsor;
    address public sentinel1;
    address public sentinel2;
    address public sentinel3;

    // ============================================================
    // SETUP
    // ============================================================

    function setUp() public {
        arbitrator = vm.createWallet("arbitrator").addr;
        governance = vm.createWallet("governance").addr;
        protocolFundsReceiver = vm.createWallet("protocolFundsReceiver").addr;
        proposer = vm.createWallet("proposer").addr;
        sponsor = vm.createWallet("sponsor").addr;
        sentinel1 = vm.createWallet("sentinel1").addr;
        sentinel2 = vm.createWallet("sentinel2").addr;
        sentinel3 = vm.createWallet("sentinel3").addr;

        token = new MockERC20("Fee Token", "FEE");
        oracle = new SentinelOracle(
            SentinelOracle.ConstructorParams({
                arbitrator: arbitrator,
                governance: governance,
                protocolFundsReceiver: protocolFundsReceiver,
                proposer: proposer,
                feeToken: address(token),
                requestFee: REQUEST_FEE,
                initialBondMultiplier: BOND_MULTIPLIER,
                initialSlashingMultiplier: SLASHING_MULTIPLIER,
                initialDaoFeeShare: INITIAL_DAO_FEE_SHARE,
                commitWindow: COMMIT_WINDOW,
                revealWindow: REVEAL_WINDOW,
                governanceDelay: GOVERNANCE_DELAY,
                arbitrationTimeout: ARBITRATION_TIMEOUT,
                initialCharterEns: CHARTER_ENS
            })
        );

        // Fund accounts
        token.mint(sponsor, 100_000);
        token.mint(sentinel1, 100_000);
        token.mint(sentinel2, 100_000);
        token.mint(sentinel3, 100_000);

        // Approve oracle for fee/bond pulls
        vm.prank(sponsor);
        token.approve(address(oracle), type(uint256).max);
        vm.prank(sentinel1);
        token.approve(address(oracle), type(uint256).max);
        vm.prank(sentinel2);
        token.approve(address(oracle), type(uint256).max);
        vm.prank(sentinel3);
        token.approve(address(oracle), type(uint256).max);

        // Register sentinels (active immediately by rolling past GOVERNANCE_DELAY)
        vm.startPrank(governance);
        oracle.addSentinel(sentinel1);
        oracle.addSentinel(sentinel2);
        oracle.addSentinel(sentinel3);
        vm.stopPrank();

        vm.roll(block.number + GOVERNANCE_DELAY);
    }

    // ============================================================
    // HELPERS
    // ============================================================

    function _postRequest() internal {
        vm.prank(proposer);
        oracle.postRequest(REQUEST_ID, sponsor, "");
    }

    function _commit(address sentinel, bool approve, bytes32 salt) internal {
        _commit(sentinel, approve, salt, "");
    }

    function _commit(address sentinel, bool approve, bytes32 salt, string memory reason) internal {
        bytes32 hash = oracle.hashCommitment(sentinel, REQUEST_ID, approve, salt, reason);
        vm.prank(sentinel);
        oracle.commit(REQUEST_ID, hash);
    }

    function _reveal(address sentinel, bool approve, bytes32 salt) internal {
        _reveal(sentinel, approve, salt, "");
    }

    function _reveal(address sentinel, bool approve, bytes32 salt, string memory reason) internal {
        vm.prank(sentinel);
        oracle.reveal(REQUEST_ID, approve, salt, reason);
    }

    function _advancePastCommitDeadline() internal {
        vm.roll(block.number + COMMIT_WINDOW + 1);
    }

    function _advancePastRevealDeadline() internal {
        vm.roll(block.number + REVEAL_WINDOW + 1);
    }

    // Phase 9 consolidated each Delayed*/BondConfig pair of `pendingX()`/`pendingXActiveAt()`
    // views into a single tuple-returning `pendingX()` -- these thin wrappers let the tests
    // below keep asserting on just the value or just the activation block, one at a time.
    function _pendingProtocolFundsReceiver() internal view returns (address value) {
        (value,) = oracle.pendingProtocolFundsReceiver();
    }

    function _pendingProtocolFundsReceiverActiveAt() internal view returns (uint256 activeAt) {
        (, activeAt) = oracle.pendingProtocolFundsReceiver();
    }

    function _pendingBondMultiplier() internal view returns (uint256 value) {
        (value,,) = oracle.pendingBondConfig();
    }

    function _pendingSlashingMultiplier() internal view returns (uint256 value) {
        (, value,) = oracle.pendingBondConfig();
    }

    function _pendingBondMultiplierActiveAt() internal view returns (uint256 activeAt) {
        (,, activeAt) = oracle.pendingBondConfig();
    }

    function _pendingFee() internal view returns (uint256 value) {
        (value,) = oracle.pendingFee();
    }

    function _pendingFeeActiveAt() internal view returns (uint256 activeAt) {
        (, activeAt) = oracle.pendingFee();
    }

    function _pendingDaoFeeShare() internal view returns (uint256 value) {
        (value,) = oracle.pendingDaoFeeShare();
    }

    function _pendingDaoFeeShareActiveAt() internal view returns (uint256 activeAt) {
        (, activeAt) = oracle.pendingDaoFeeShare();
    }

    // ============================================================
    // GOVERNANCE ACCESS CONTROL
    // ============================================================

    function test_AddSentinel_OnlyGovernance() public {
        address randomAddress = vm.createWallet("random").addr;
        address newSentinel = vm.createWallet("newSentinel").addr;

        vm.expectRevert(SentinelOracle.NotGovernance.selector);
        vm.prank(arbitrator);
        oracle.addSentinel(newSentinel);

        vm.expectRevert(SentinelOracle.NotGovernance.selector);
        vm.prank(randomAddress);
        oracle.addSentinel(newSentinel);

        vm.prank(governance);
        oracle.addSentinel(newSentinel);
    }

    function test_RemoveSentinel_OnlyGovernance() public {
        address randomAddress = vm.createWallet("random").addr;

        vm.expectRevert(SentinelOracle.NotGovernance.selector);
        vm.prank(arbitrator);
        oracle.removeSentinel(sentinel1);

        vm.expectRevert(SentinelOracle.NotGovernance.selector);
        vm.prank(randomAddress);
        oracle.removeSentinel(sentinel1);

        vm.prank(governance);
        oracle.removeSentinel(sentinel1);
    }

    function test_ScheduleBondConfig_OnlyGovernance() public {
        address randomAddress = vm.createWallet("random").addr;

        vm.expectRevert(SentinelOracle.NotGovernance.selector);
        vm.prank(arbitrator);
        oracle.scheduleBondConfig(BOND_MULTIPLIER + 1, SLASHING_MULTIPLIER + 1);

        vm.expectRevert(SentinelOracle.NotGovernance.selector);
        vm.prank(randomAddress);
        oracle.scheduleBondConfig(BOND_MULTIPLIER + 1, SLASHING_MULTIPLIER + 1);

        vm.prank(governance);
        oracle.scheduleBondConfig(BOND_MULTIPLIER + 1, SLASHING_MULTIPLIER + 1);
    }

    function test_ScheduleFee_OnlyGovernance() public {
        address randomAddress = vm.createWallet("random").addr;

        vm.expectRevert(SentinelOracle.NotGovernance.selector);
        vm.prank(arbitrator);
        oracle.scheduleFee(REQUEST_FEE + 1);

        vm.expectRevert(SentinelOracle.NotGovernance.selector);
        vm.prank(randomAddress);
        oracle.scheduleFee(REQUEST_FEE + 1);

        vm.prank(governance);
        oracle.scheduleFee(REQUEST_FEE + 1);
    }

    function test_ScheduleDaoFeeShare_OnlyGovernance() public {
        address randomAddress = vm.createWallet("random").addr;

        vm.expectRevert(SentinelOracle.NotGovernance.selector);
        vm.prank(arbitrator);
        oracle.scheduleDaoFeeShare(10_000);

        vm.expectRevert(SentinelOracle.NotGovernance.selector);
        vm.prank(randomAddress);
        oracle.scheduleDaoFeeShare(10_000);

        vm.prank(governance);
        oracle.scheduleDaoFeeShare(10_000);
    }

    function test_ScheduleProtocolFundsReceiver_OnlyGovernance() public {
        address randomAddress = vm.createWallet("random").addr;
        address newReceiver = vm.createWallet("newReceiver").addr;

        vm.expectRevert(SentinelOracle.NotGovernance.selector);
        vm.prank(arbitrator);
        oracle.scheduleProtocolFundsReceiver(newReceiver);

        vm.expectRevert(SentinelOracle.NotGovernance.selector);
        vm.prank(randomAddress);
        oracle.scheduleProtocolFundsReceiver(newReceiver);

        vm.prank(governance);
        oracle.scheduleProtocolFundsReceiver(newReceiver);
    }

    // ============================================================
    // PROTOCOL FUNDS RECEIVER SCHEDULE/APPLY
    // ============================================================

    function test_ScheduleProtocolFundsReceiver_ZeroAddress_Reverts() public {
        vm.expectRevert(SentinelOracle.InvalidAddress.selector);
        vm.prank(governance);
        oracle.scheduleProtocolFundsReceiver(address(0));
    }

    function test_ProtocolFundsReceiver_ScheduleApplyRoundTrip() public {
        address newReceiver = vm.createWallet("newReceiver").addr;

        assertEq(oracle.protocolFundsReceiver(), protocolFundsReceiver, "starts at the constructor value");

        vm.prank(governance);
        oracle.scheduleProtocolFundsReceiver(newReceiver);

        assertEq(_pendingProtocolFundsReceiver(), newReceiver);
        assertEq(oracle.protocolFundsReceiver(), protocolFundsReceiver, "not active until the delay elapses");

        // Applying too early is a no-op, not a revert -- it's permissionless and harmless to call
        // speculatively.
        oracle.applyProtocolFundsReceiver();
        assertEq(oracle.protocolFundsReceiver(), protocolFundsReceiver, "still not active after an early apply");
        assertEq(_pendingProtocolFundsReceiver(), newReceiver, "pending value survives an early apply");

        vm.roll(block.number + GOVERNANCE_DELAY);
        oracle.applyProtocolFundsReceiver();

        assertEq(oracle.protocolFundsReceiver(), newReceiver, "takes effect once the delay has elapsed");
        assertEq(_pendingProtocolFundsReceiver(), address(0));
        assertEq(_pendingProtocolFundsReceiverActiveAt(), 0);
    }

    function test_ProtocolFundsReceiver_RescheduleBeforeMaturity_OverwritesPending() public {
        address firstReceiver = vm.createWallet("firstReceiver").addr;
        address secondReceiver = vm.createWallet("secondReceiver").addr;

        vm.startPrank(governance);
        oracle.scheduleProtocolFundsReceiver(firstReceiver);

        // Governance notices the mistake before `firstReceiver` matures and corrects it —
        // this must overwrite the still-pending schedule, not revert.
        oracle.scheduleProtocolFundsReceiver(secondReceiver);
        vm.stopPrank();

        assertEq(_pendingProtocolFundsReceiver(), secondReceiver, "second schedule overwrites the first");
        assertEq(oracle.protocolFundsReceiver(), protocolFundsReceiver, "not active until the delay elapses");

        vm.roll(block.number + GOVERNANCE_DELAY);
        oracle.applyProtocolFundsReceiver();

        assertEq(oracle.protocolFundsReceiver(), secondReceiver, "corrected value takes effect, not the mistake");
    }

    // ============================================================
    // BOND CONFIG (BOND MULTIPLIER + SLASHING MULTIPLIER) SCHEDULE/APPLY
    // ============================================================

    function test_ScheduleBondConfig_ZeroBondMultiplier_Reverts() public {
        vm.expectRevert(BondConfig.InvalidBondMultiplier.selector);
        vm.prank(governance);
        oracle.scheduleBondConfig(0, 0);
    }

    function test_ScheduleBondConfig_SlashingMultiplierBelowOne_Reverts() public {
        vm.expectRevert(BondConfig.InvalidSlashingMultiplier.selector);
        vm.prank(governance);
        oracle.scheduleBondConfig(BOND_MULTIPLIER, 0);
    }

    function test_ScheduleBondConfig_SlashingMultiplierAboveBondMultiplier_Reverts() public {
        vm.expectRevert(BondConfig.InvalidSlashingMultiplier.selector);
        vm.prank(governance);
        oracle.scheduleBondConfig(BOND_MULTIPLIER, BOND_MULTIPLIER + 1);
    }

    function test_BondConfig_ScheduleApplyRoundTrip() public {
        uint32 newMultiplier = BOND_MULTIPLIER + 2;
        uint32 newSlashingMultiplier = 1;

        assertEq(oracle.bondMultiplier(), BOND_MULTIPLIER, "starts at the constructor value");
        assertEq(oracle.slashingMultiplier(), SLASHING_MULTIPLIER, "starts at the constructor value");

        vm.prank(governance);
        oracle.scheduleBondConfig(newMultiplier, newSlashingMultiplier);

        assertEq(_pendingBondMultiplier(), newMultiplier);
        assertEq(_pendingSlashingMultiplier(), newSlashingMultiplier);
        assertEq(oracle.bondMultiplier(), BOND_MULTIPLIER, "not active until the delay elapses");
        assertEq(oracle.slashingMultiplier(), SLASHING_MULTIPLIER, "not active until the delay elapses");

        // Applying too early is a no-op, not a revert -- it's permissionless and harmless to call
        // speculatively.
        oracle.applyBondConfig();
        assertEq(oracle.bondMultiplier(), BOND_MULTIPLIER, "still not active after an early apply");
        assertEq(_pendingBondMultiplier(), newMultiplier, "pending value survives an early apply");

        vm.roll(block.number + GOVERNANCE_DELAY);
        oracle.applyBondConfig();

        assertEq(oracle.bondMultiplier(), newMultiplier, "takes effect once the delay has elapsed");
        assertEq(oracle.slashingMultiplier(), newSlashingMultiplier, "takes effect once the delay has elapsed");
        assertEq(_pendingBondMultiplier(), 0);
        assertEq(_pendingSlashingMultiplier(), 0);
        assertEq(_pendingBondMultiplierActiveAt(), 0);
    }

    function test_BondConfig_RescheduleBeforeMaturity_OverwritesPending() public {
        vm.startPrank(governance);
        oracle.scheduleBondConfig(BOND_MULTIPLIER + 1, 1);

        // Governance notices the mistake before the first schedule matures and corrects it -- this
        // must overwrite the still-pending schedule, not revert.
        oracle.scheduleBondConfig(BOND_MULTIPLIER + 3, 2);
        vm.stopPrank();

        assertEq(_pendingBondMultiplier(), BOND_MULTIPLIER + 3, "second schedule overwrites the first");
        assertEq(_pendingSlashingMultiplier(), 2, "second schedule overwrites the first");
        assertEq(oracle.bondMultiplier(), BOND_MULTIPLIER, "not active until the delay elapses");

        vm.roll(block.number + GOVERNANCE_DELAY);
        oracle.applyBondConfig();

        assertEq(oracle.bondMultiplier(), BOND_MULTIPLIER + 3, "corrected value takes effect, not the mistake");
        assertEq(oracle.slashingMultiplier(), 2, "corrected value takes effect, not the mistake");
    }

    function test_ScheduleBondConfig_RequestsInFlightKeepSnapshottedSlashAmount() public {
        uint32 newMultiplier = BOND_MULTIPLIER + 1;
        uint32 newSlashingMultiplier = 1;

        _postRequest();

        vm.prank(governance);
        oracle.scheduleBondConfig(newMultiplier, newSlashingMultiplier);
        vm.roll(block.number + GOVERNANCE_DELAY);

        // The in-flight request was created before the new config matured -- its snapshotted
        // `slashAmount`/`bondTarget` must not retroactively change even though the oracle now
        // reports the new values.
        assertEq(oracle.slashingMultiplier(), newSlashingMultiplier, "governed slashing multiplier has matured");
        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(r.terms.slashAmount, SLASH_AMOUNT, "in-flight request keeps its originally snapshotted slash amount");
        assertEq(r.terms.bondTarget, BOND_TARGET, "in-flight request keeps its originally snapshotted bond target");
    }

    // ============================================================
    // FEE SCHEDULE/APPLY
    // ============================================================

    function test_ScheduleFee_Zero_Reverts() public {
        vm.expectRevert(SentinelOracle.ZeroFee.selector);
        vm.prank(governance);
        oracle.scheduleFee(0);
    }

    function test_Fee_ScheduleApplyRoundTrip() public {
        uint96 newFee = REQUEST_FEE * 2;

        assertEq(oracle.fee(), REQUEST_FEE, "starts at the constructor value");

        vm.prank(governance);
        oracle.scheduleFee(newFee);

        assertEq(_pendingFee(), newFee);
        assertEq(oracle.fee(), REQUEST_FEE, "not active until the delay elapses");

        // Applying too early is a no-op, not a revert -- it's permissionless and harmless to call
        // speculatively.
        oracle.applyFee();
        assertEq(oracle.fee(), REQUEST_FEE, "still not active after an early apply");
        assertEq(_pendingFee(), newFee, "pending value survives an early apply");

        vm.roll(block.number + GOVERNANCE_DELAY);
        oracle.applyFee();

        assertEq(oracle.fee(), newFee, "takes effect once the delay has elapsed");
        assertEq(_pendingFee(), 0);
        assertEq(_pendingFeeActiveAt(), 0);
    }

    function test_Fee_RescheduleBeforeMaturity_OverwritesPending() public {
        uint96 firstFee = REQUEST_FEE * 2;
        uint96 secondFee = REQUEST_FEE * 3;

        vm.startPrank(governance);
        oracle.scheduleFee(firstFee);

        // Governance notices the mistake before `firstFee` matures and corrects it -- this must
        // overwrite the still-pending schedule, not revert.
        oracle.scheduleFee(secondFee);
        vm.stopPrank();

        assertEq(_pendingFee(), secondFee, "second schedule overwrites the first");
        assertEq(oracle.fee(), REQUEST_FEE, "not active until the delay elapses");

        vm.roll(block.number + GOVERNANCE_DELAY);
        oracle.applyFee();

        assertEq(oracle.fee(), secondFee, "corrected value takes effect, not the mistake");
    }

    function test_ScheduleFee_RequestsInFlightKeepSnapshottedFee() public {
        uint96 newFee = REQUEST_FEE * 2;

        _postRequest();

        vm.prank(governance);
        oracle.scheduleFee(newFee);
        vm.roll(block.number + GOVERNANCE_DELAY);

        // The in-flight request was created before the new fee matured -- its snapshotted `fee`
        // must not retroactively change even though `oracle.fee()` now reports the new value.
        assertEq(oracle.fee(), newFee, "governed fee has matured");
        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(r.progress.fee, REQUEST_FEE, "in-flight request keeps its originally snapshotted fee");
    }

    // ============================================================
    // DAO FEE SHARE SCHEDULE/APPLY
    // ============================================================

    function test_ScheduleDaoFeeShare_AboveDenominator_Reverts() public {
        // Precompute before arming expectRevert -- `FEE_SHARE_DENOMINATOR()` is itself an
        // external call, and vm.expectRevert only intercepts the very next one.
        uint24 tooHigh = uint24(oracle.FEE_SHARE_DENOMINATOR() + 1);
        vm.expectRevert(SentinelOracle.InvalidFeeShare.selector);
        vm.prank(governance);
        oracle.scheduleDaoFeeShare(tooHigh);
    }

    function test_DaoFeeShare_ScheduleApplyRoundTrip() public {
        uint24 newShare = 10_000;

        assertEq(oracle.daoFeeShare(), INITIAL_DAO_FEE_SHARE, "starts at the constructor value");

        vm.prank(governance);
        oracle.scheduleDaoFeeShare(newShare);

        assertEq(_pendingDaoFeeShare(), newShare);
        assertEq(oracle.daoFeeShare(), INITIAL_DAO_FEE_SHARE, "not active until the delay elapses");

        // Applying too early is a no-op, not a revert -- it's permissionless and harmless to call
        // speculatively.
        oracle.applyDaoFeeShare();
        assertEq(oracle.daoFeeShare(), INITIAL_DAO_FEE_SHARE, "still not active after an early apply");
        assertEq(_pendingDaoFeeShare(), newShare, "pending value survives an early apply");

        vm.roll(block.number + GOVERNANCE_DELAY);
        oracle.applyDaoFeeShare();

        assertEq(oracle.daoFeeShare(), newShare, "takes effect once the delay has elapsed");
        assertEq(_pendingDaoFeeShare(), 0);
        assertEq(_pendingDaoFeeShareActiveAt(), 0);
    }

    function test_DaoFeeShare_RescheduleBeforeMaturity_OverwritesPending() public {
        uint24 firstShare = 10_000;
        uint24 secondShare = 20_000;

        vm.startPrank(governance);
        oracle.scheduleDaoFeeShare(firstShare);

        // Governance notices the mistake before `firstShare` matures and corrects it -- this must
        // overwrite the still-pending schedule, not revert.
        oracle.scheduleDaoFeeShare(secondShare);
        vm.stopPrank();

        assertEq(_pendingDaoFeeShare(), secondShare, "second schedule overwrites the first");
        assertEq(oracle.daoFeeShare(), INITIAL_DAO_FEE_SHARE, "not active until the delay elapses");

        vm.roll(block.number + GOVERNANCE_DELAY);
        oracle.applyDaoFeeShare();

        assertEq(oracle.daoFeeShare(), secondShare, "corrected value takes effect, not the mistake");
    }

    function test_ScheduleDaoFeeShare_RequestsInFlightKeepSnapshottedShare() public {
        uint24 newShare = 10_000;

        _postRequest();

        vm.prank(governance);
        oracle.scheduleDaoFeeShare(newShare);
        vm.roll(block.number + GOVERNANCE_DELAY);

        // The in-flight request was created before the new share matured -- its snapshotted
        // `daoFeeShare` must not retroactively change even though `oracle.daoFeeShare()` now
        // reports the new value.
        assertEq(oracle.daoFeeShare(), newShare, "governed share has matured");
        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(r.terms.daoFeeShare, INITIAL_DAO_FEE_SHARE, "in-flight request keeps its originally snapshotted share");
    }

    // ============================================================
    // CHARTER ENS
    // ============================================================

    function test_CharterEns_RoundTrips() public view {
        assertEq(oracle.charterEns(), CHARTER_ENS);
    }

    // ============================================================
    // EAGER APPLY ON ACTIVITY (NO EXPLICIT apply* CALL NEEDED)
    // ============================================================

    function test_PostRequest_EagerlyAppliesPendingFee() public {
        uint96 newFee = REQUEST_FEE * 2;

        vm.prank(governance);
        oracle.scheduleFee(newFee);
        vm.roll(block.number + GOVERNANCE_DELAY);

        // Nobody ever calls `applyFee()` -- `postRequest` itself must flip the matured pending
        // value into storage as a side effect of touching `$feeConfig`.
        _postRequest();

        assertEq(oracle.fee(), newFee, "postRequest applies the pending fee");
        assertEq(_pendingFee(), 0, "pending slot cleared without a separate apply call");
        assertEq(_pendingFeeActiveAt(), 0);

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(r.progress.fee, newFee, "new request snapshots the newly-applied fee");
        assertEq(r.terms.bondTarget, newFee * BOND_MULTIPLIER, "bond target is derived from the newly-applied fee");
    }

    function test_PostRequest_EagerlyAppliesPendingBondMultiplier() public {
        uint32 newMultiplier = BOND_MULTIPLIER + 1;
        uint32 newSlashingMultiplier = SLASHING_MULTIPLIER + 1;

        vm.prank(governance);
        oracle.scheduleBondConfig(newMultiplier, newSlashingMultiplier);
        vm.roll(block.number + GOVERNANCE_DELAY);

        // Nobody ever calls `applyBondConfig()` -- `postRequest` itself must flip the
        // matured pending value into storage as a side effect of touching `$bondConfig`.
        _postRequest();

        assertEq(oracle.bondMultiplier(), newMultiplier, "postRequest applies the pending multiplier");
        assertEq(_pendingBondMultiplier(), 0, "pending slot cleared without a separate apply call");
        assertEq(_pendingBondMultiplierActiveAt(), 0);
        assertEq(
            oracle.slashingMultiplier(), newSlashingMultiplier, "postRequest applies the pending slashing multiplier"
        );
        assertEq(_pendingSlashingMultiplier(), 0, "pending slot cleared without a separate apply call");

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(r.terms.bondTarget, REQUEST_FEE * newMultiplier, "new request snapshots the newly-applied multiplier");
        assertEq(
            r.terms.slashAmount,
            REQUEST_FEE * newSlashingMultiplier,
            "new request snapshots the newly-applied slashing multiplier"
        );
    }

    function test_PostRequest_EagerlyAppliesPendingDaoFeeShare() public {
        uint24 newShare = 10_000;

        vm.prank(governance);
        oracle.scheduleDaoFeeShare(newShare);
        vm.roll(block.number + GOVERNANCE_DELAY);

        // Nobody ever calls `applyDaoFeeShare()` -- `postRequest` itself must flip the matured
        // pending value into storage as a side effect of touching `$daoFeeShareConfig`.
        _postRequest();

        assertEq(oracle.daoFeeShare(), newShare, "postRequest applies the pending share");
        assertEq(_pendingDaoFeeShare(), 0, "pending slot cleared without a separate apply call");
        assertEq(_pendingDaoFeeShareActiveAt(), 0);

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(r.terms.daoFeeShare, newShare, "new request snapshots the newly-applied share");
    }

    function test_Finalize_EagerlyAppliesPendingProtocolFundsReceiver() public {
        address newReceiver = vm.createWallet("newReceiver2").addr;

        _postRequest();
        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, true, SALT_2);
        _commit(sentinel3, true, SALT_3);
        _advancePastCommitDeadline();
        _reveal(sentinel1, true, SALT_1);
        _reveal(sentinel2, true, SALT_2);

        vm.prank(governance);
        oracle.scheduleProtocolFundsReceiver(newReceiver);
        // GOVERNANCE_DELAY (100 blocks) comfortably clears the reveal deadline too, so
        // sentinel3's non-reveal is finalizable in the same roll.
        vm.roll(block.number + GOVERNANCE_DELAY);

        uint256 newReceiverBalBefore = token.balanceOf(newReceiver);

        // Nobody ever calls `applyProtocolFundsReceiver()` -- `finalize` itself must flip the
        // matured pending receiver into storage before paying out sentinel3's unrevealed-bond
        // slash.
        oracle.finalize(REQUEST_ID);

        assertEq(oracle.protocolFundsReceiver(), newReceiver, "finalize applies the pending receiver");
        assertEq(_pendingProtocolFundsReceiver(), address(0));
        assertEq(_pendingProtocolFundsReceiverActiveAt(), 0);
        assertEq(
            token.balanceOf(newReceiver),
            newReceiverBalBefore + BOND_TARGET,
            "unrevealed bond slashed to the newly-applied receiver, not the stale one"
        );
    }

    // ============================================================
    // UNANIMOUS APPROVE FLOW
    // ============================================================

    function test_UnanimousApprove_FeeDistributedAndBondsReturned() public {
        _postRequest();

        vm.expectEmit(true, true, false, true);
        emit SentinelOracleCommitmentMap.Committed(REQUEST_ID, sentinel1, BOND_TARGET);
        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, true, SALT_2);
        _advancePastCommitDeadline();

        vm.expectEmit(true, true, false, true);
        emit SentinelOracleCommitmentMap.Revealed(REQUEST_ID, sentinel1, true, BOND_TARGET, "");
        _reveal(sentinel1, true, SALT_1);

        SentinelOracleRequest.T memory pending = oracle.getRequest(REQUEST_ID);
        assertEq(
            uint256(pending.progress.state),
            uint256(SentinelOracleRequest.State.PENDING),
            "not every commit revealed yet"
        );

        uint256 sponsorBalBefore = token.balanceOf(sponsor);

        // The last reveal finalizes the request itself, well before revealDeadline.
        vm.expectEmit(true, true, false, true);
        emit IOracle.OracleResult(REQUEST_ID, sponsor, "", true);
        _reveal(sentinel2, true, SALT_2);
        assertLt(block.number, pending.terms.revealDeadline, "should be finalized early, before the reveal deadline");

        // Nothing is left to finalize.
        vm.expectRevert(SentinelOracleRequest.RequestNotPending.selector);
        oracle.finalize(REQUEST_ID);

        // Sponsor's fee was NOT refunded (it's distributed to sentinels).
        assertEq(token.balanceOf(sponsor), sponsorBalBefore, "sponsor should not receive fee on approve");

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(uint256(r.progress.state), uint256(SentinelOracleRequest.State.RESOLVED_APPROVED));
        assertEq(r.progress.approveSentinelCount, 2);
        assertEq(r.progress.denySentinelCount, 0);
        assertEq(r.progress.revealedCount, 2);

        uint256 sentinel1BalBefore = token.balanceOf(sentinel1);
        uint256 sentinel2BalBefore = token.balanceOf(sentinel2);

        vm.prank(sentinel1);
        oracle.claim(REQUEST_ID);
        vm.prank(sentinel2);
        oracle.claim(REQUEST_ID);

        // Equal-share reward: fee / winningSideCount = 10_000 / 2 = 5_000 each.
        assertEq(
            token.balanceOf(sentinel1), sentinel1BalBefore + BOND_TARGET + REQUEST_FEE / 2, "sentinel1 claim incorrect"
        );
        assertEq(
            token.balanceOf(sentinel2), sentinel2BalBefore + BOND_TARGET + REQUEST_FEE / 2, "sentinel2 claim incorrect"
        );
    }

    function test_UnanimousApprove_FeeRewardRemainderSweptToProtocol() public {
        _postRequest();

        // Three winners: REQUEST_FEE (10_000) does not divide evenly by 3, leaving a 1-unit
        // remainder that must be swept to the protocol instead of trapped in the contract.
        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, true, SALT_2);
        _commit(sentinel3, true, SALT_3);
        _advancePastCommitDeadline();
        _reveal(sentinel1, true, SALT_1);
        _reveal(sentinel2, true, SALT_2);

        uint256 receiverBalBefore = token.balanceOf(protocolFundsReceiver);
        // The last reveal finalizes the request.
        _reveal(sentinel3, true, SALT_3);
        assertEq(token.balanceOf(protocolFundsReceiver), receiverBalBefore + 1, "1-unit remainder swept to protocol");

        uint96 perSentinelReward = REQUEST_FEE / 3;
        uint256 s1Before = token.balanceOf(sentinel1);
        vm.prank(sentinel1);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel1), s1Before + BOND_TARGET + perSentinelReward);

        uint256 s2Before = token.balanceOf(sentinel2);
        vm.prank(sentinel2);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel2), s2Before + BOND_TARGET + perSentinelReward);

        uint256 s3Before = token.balanceOf(sentinel3);
        vm.prank(sentinel3);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel3), s3Before + BOND_TARGET + perSentinelReward);

        // Nothing left behind: the whole fee is accounted for across the three claims plus the
        // swept remainder, with no dust stuck in the contract.
        assertEq(3 * perSentinelReward + 1, REQUEST_FEE);
        assertEq(token.balanceOf(address(oracle)), 0, "no dust left in the contract");
    }

    function test_UnanimousApprove_DaoFeeShareCutGoesToProtocolFundsReceiver() public {
        uint24 daoShare = 10_000; // 10% of the fee
        vm.prank(governance);
        oracle.scheduleDaoFeeShare(daoShare);
        vm.roll(block.number + GOVERNANCE_DELAY);

        _postRequest();
        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, true, SALT_2);
        _advancePastCommitDeadline();
        _reveal(sentinel1, true, SALT_1);

        uint256 receiverBalBefore = token.balanceOf(protocolFundsReceiver);
        uint256 expectedCut = REQUEST_FEE * daoShare / oracle.FEE_SHARE_DENOMINATOR();

        // The last reveal finalizes the request.
        _reveal(sentinel2, true, SALT_2);

        assertEq(
            token.balanceOf(protocolFundsReceiver),
            receiverBalBefore + expectedCut,
            "DAO's cut reaches the protocol funds receiver"
        );

        uint256 sentinel1BalBefore = token.balanceOf(sentinel1);
        uint256 sentinel2BalBefore = token.balanceOf(sentinel2);

        vm.prank(sentinel1);
        oracle.claim(REQUEST_ID);
        vm.prank(sentinel2);
        oracle.claim(REQUEST_ID);

        // Winning sentinels split only the post-cut remainder of the fee.
        uint256 remainingFee = REQUEST_FEE - expectedCut;
        assertEq(
            token.balanceOf(sentinel1),
            sentinel1BalBefore + BOND_TARGET + remainingFee / 2,
            "sentinel1's reward reflects the post-cut fee"
        );
        assertEq(
            token.balanceOf(sentinel2),
            sentinel2BalBefore + BOND_TARGET + remainingFee / 2,
            "sentinel2's reward reflects the post-cut fee"
        );
    }

    // ============================================================
    // UNANIMOUS DENY FLOW
    // ============================================================

    function test_UnanimousDeny_FeeDistributedToDenySentinels() public {
        _postRequest();

        _commit(sentinel1, false, SALT_1);

        _advancePastCommitDeadline();

        // The sole commit's reveal finalizes the request.
        vm.expectEmit(true, true, false, true);
        emit IOracle.OracleResult(REQUEST_ID, sponsor, "", false);
        _reveal(sentinel1, false, SALT_1);

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(uint256(r.progress.state), uint256(SentinelOracleRequest.State.RESOLVED_DENIED));
        assertEq(r.progress.denySentinelCount, 1);

        uint256 balBefore = token.balanceOf(sentinel1);
        vm.prank(sentinel1);
        oracle.claim(REQUEST_ID);

        // Sole revealer on the winning side gets the whole fee.
        assertEq(
            token.balanceOf(sentinel1), balBefore + BOND_TARGET + REQUEST_FEE, "deny sentinel should receive full fee"
        );
    }

    // ============================================================
    // NO COMMITMENTS FLOW
    // ============================================================

    function test_NoCommitments_FeeRefunded() public {
        uint256 sponsorBalBefore = token.balanceOf(sponsor);
        _postRequest();

        // Zero commits resolve as soon as commitDeadline passes, without waiting for revealDeadline.
        _advancePastCommitDeadline();
        SentinelOracleRequest.T memory pending = oracle.getRequest(REQUEST_ID);
        assertLt(block.number, pending.terms.revealDeadline, "should finalize before the reveal deadline");

        vm.expectEmit(true, false, false, true);
        emit SentinelOracle.RequestTimedOut(REQUEST_ID);
        oracle.finalize(REQUEST_ID);
        assertEq(token.balanceOf(sponsor), sponsorBalBefore);

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(uint256(r.progress.state), uint256(SentinelOracleRequest.State.TIMED_OUT));
    }

    // ============================================================
    // CONFLICT -> FROZEN
    // ============================================================

    function test_Conflict_SetsStateFrozen() public {
        uint256 sponsorBalBefore = token.balanceOf(sponsor);
        _postRequest();

        // sentinel1 approves, sentinel2 denies — both sides have revealed votes → conflict
        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, false, SALT_2);

        _advancePastCommitDeadline();
        _reveal(sentinel1, true, SALT_1);

        // The last reveal finalizes the request, finding both sides established.
        vm.expectEmit(true, false, false, true);
        emit SentinelOracle.DisputeTriggered(REQUEST_ID, uint64(block.number + ARBITRATION_TIMEOUT));
        _reveal(sentinel2, false, SALT_2);

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(
            uint256(r.progress.state),
            uint256(SentinelOracleRequest.State.FROZEN),
            "conflicted request should be frozen"
        );

        // ---- Phase 2: arbitration ----

        uint256 receiverBalBefore = token.balanceOf(protocolFundsReceiver);
        string memory context = "sentinel1's evidence was conclusive";

        vm.expectEmit(true, false, false, true);
        emit SentinelOracle.DisputeResolved(
            REQUEST_ID, SentinelOracleRequest.State.RESOLVED_APPROVED, BOND_TARGET, context
        );

        vm.prank(arbitrator);
        oracle.resolveDispute(REQUEST_ID, true, context);

        assertEq(token.balanceOf(sponsor), sponsorBalBefore, "sponsor balance fully restored");
        assertEq(
            token.balanceOf(protocolFundsReceiver),
            receiverBalBefore + BOND_TARGET - REQUEST_FEE,
            "deny bonds slashed to protocol funds receiver, not the arbitrator"
        );
        assertEq(token.balanceOf(arbitrator), 0, "arbitrator itself receives nothing from resolveDispute");

        // Unlike the unanimous-resolution path, the sponsor's refund and the protocol funds
        // receiver's cut are carved out of the losing side's slashed bonds — the original fee is
        // untouched by resolveDispute and still flows to the winning revealer via calcFeeReward,
        // exactly as it would without a dispute. (Sole winner here, so it gets the whole fee.)
        uint256 s1Before = token.balanceOf(sentinel1);
        vm.prank(sentinel1);
        oracle.claim(REQUEST_ID);
        assertEq(
            token.balanceOf(sentinel1), s1Before + BOND_TARGET + REQUEST_FEE, "sentinel1 bond + fee reward returned"
        );

        uint256 s2Before = token.balanceOf(sentinel2);
        vm.prank(sentinel2);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel2), s2Before, "sentinel2 bond slashed");
    }

    function test_Conflict_ArbitrationDaoFeeShare_SponsorRefundUnaffected() public {
        uint24 daoShare = 10_000; // 10% of the fee
        vm.prank(governance);
        oracle.scheduleDaoFeeShare(daoShare);
        vm.roll(block.number + GOVERNANCE_DELAY);

        uint256 sponsorBalBefore = token.balanceOf(sponsor);
        _postRequest();

        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, false, SALT_2);
        _advancePastCommitDeadline();
        // The last reveal finalizes the request, freezing it.
        _reveal(sentinel1, true, SALT_1);
        _reveal(sentinel2, false, SALT_2);

        uint256 receiverBalBefore = token.balanceOf(protocolFundsReceiver);
        uint256 expectedCut = REQUEST_FEE * daoShare / oracle.FEE_SHARE_DENOMINATOR();

        vm.prank(arbitrator);
        oracle.resolveDispute(REQUEST_ID, true, "sentinel1's evidence was conclusive");

        // The sponsor's arbitration refund stays whole -- the DAO's cut comes only out of the
        // winning sentinel's fee-equivalent reward, not this refund.
        assertEq(
            token.balanceOf(sponsor), sponsorBalBefore, "sponsor balance fully restored, unaffected by daoFeeShare"
        );
        assertEq(
            token.balanceOf(protocolFundsReceiver),
            receiverBalBefore + BOND_TARGET - REQUEST_FEE + expectedCut,
            "arbitration remainder and DAO's cut both land on the protocol funds receiver"
        );

        uint256 s1Before = token.balanceOf(sentinel1);
        vm.prank(sentinel1);
        oracle.claim(REQUEST_ID);
        assertEq(
            token.balanceOf(sentinel1),
            s1Before + BOND_TARGET + (REQUEST_FEE - expectedCut),
            "winning sentinel's fee reward reflects the DAO's cut"
        );
    }

    function test_ResolveDispute_EmptyContext_Accepted() public {
        _postRequest();
        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, false, SALT_2);
        _advancePastCommitDeadline();
        // The last reveal finalizes the request, freezing it.
        _reveal(sentinel1, true, SALT_1);
        _reveal(sentinel2, false, SALT_2);

        vm.prank(arbitrator);
        oracle.resolveDispute(REQUEST_ID, true, "");
    }

    // ============================================================
    // PARTIAL BOND SLASHING (ARBITRATION PATH)
    // ============================================================

    function test_Conflict_MinimumSlashingMultiplier_LosingSentinelReclaimsRemainder() public {
        // Minimum allowed slashing multiplier (1): the slash covers exactly the fee, and the
        // losing sentinel reclaims everything above that out of its bond via claim().
        vm.prank(governance);
        oracle.scheduleBondConfig(BOND_MULTIPLIER, 1);
        vm.roll(block.number + GOVERNANCE_DELAY);

        _postRequest();
        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, false, SALT_2);
        _advancePastCommitDeadline();
        // The last reveal finalizes the request, freezing it.
        _reveal(sentinel1, true, SALT_1);
        _reveal(sentinel2, false, SALT_2);

        vm.prank(arbitrator);
        oracle.resolveDispute(REQUEST_ID, true, "sentinel1's evidence was conclusive");

        uint256 s2Before = token.balanceOf(sentinel2);
        vm.prank(sentinel2);
        oracle.claim(REQUEST_ID);
        assertEq(
            token.balanceOf(sentinel2),
            s2Before + (BOND_TARGET - REQUEST_FEE),
            "losing sentinel reclaims its bond above the fee-covering slash"
        );
    }

    function test_Conflict_MidRangeSlashingMultiplier_LosingSentinelReclaimsPartialRemainder() public {
        uint32 newBondMultiplier = 4;
        uint32 newSlashingMultiplier = 2;
        vm.prank(governance);
        oracle.scheduleBondConfig(newBondMultiplier, newSlashingMultiplier);
        vm.roll(block.number + GOVERNANCE_DELAY);

        _postRequest();
        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(r.terms.bondTarget, REQUEST_FEE * newBondMultiplier);
        assertEq(r.terms.slashAmount, REQUEST_FEE * newSlashingMultiplier);

        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, false, SALT_2);
        _advancePastCommitDeadline();
        // The last reveal finalizes the request, freezing it.
        _reveal(sentinel1, true, SALT_1);
        _reveal(sentinel2, false, SALT_2);

        uint256 receiverBalBefore = token.balanceOf(protocolFundsReceiver);
        vm.prank(arbitrator);
        oracle.resolveDispute(REQUEST_ID, true, "sentinel1's evidence was conclusive");

        assertEq(
            token.balanceOf(protocolFundsReceiver),
            receiverBalBefore + (REQUEST_FEE * newSlashingMultiplier) - REQUEST_FEE,
            "arbitration remainder reflects the governed slash amount, not the full bond"
        );

        uint256 s2Before = token.balanceOf(sentinel2);
        vm.prank(sentinel2);
        oracle.claim(REQUEST_ID);
        assertEq(
            token.balanceOf(sentinel2),
            s2Before + (REQUEST_FEE * newBondMultiplier - REQUEST_FEE * newSlashingMultiplier),
            "losing sentinel reclaims the unslashed remainder of its bond"
        );
    }

    function test_Conflict_WithUnrevealedCommitter_NoFundsTrappedOrDoubleSlashed() public {
        // A partial slashing multiplier makes each committer's unslashed remainder nonzero, so a
        // double-slash of sentinel3's bond (once swept as `unrevealedBond`, again deducted in
        // `claim()`) would be visible instead of masked by an already-zero remainder.
        uint32 newBondMultiplier = 4;
        uint32 newSlashingMultiplier = 2;
        vm.prank(governance);
        oracle.scheduleBondConfig(newBondMultiplier, newSlashingMultiplier);
        vm.roll(block.number + GOVERNANCE_DELAY);

        _postRequest();
        SentinelOracleRequest.T memory posted = oracle.getRequest(REQUEST_ID);
        uint256 bondTarget = posted.terms.bondTarget;
        uint256 slashAmount = posted.terms.slashAmount;

        // sentinel1 approves, sentinel2 denies (conflict -> FROZEN), sentinel3 commits but never
        // reveals. `finalize()` already sweeps sentinel3's `unrevealedBond` slash to the protocol
        // funds receiver unconditionally -- including on the path to FROZEN, before the
        // `newState == FROZEN` early return -- so `resolveDispute` must not additionally count
        // sentinel3 in `slashed`, or its bond would be slashed twice and later claims would revert
        // for lack of contract balance.
        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, false, SALT_2);
        _commit(sentinel3, true, SALT_3);
        _advancePastCommitDeadline();
        _reveal(sentinel1, true, SALT_1);
        _reveal(sentinel2, false, SALT_2);
        _advancePastRevealDeadline();

        uint256 receiverBalBefore = token.balanceOf(protocolFundsReceiver);
        oracle.finalize(REQUEST_ID);

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(uint256(r.progress.state), uint256(SentinelOracleRequest.State.FROZEN));
        assertEq(
            token.balanceOf(protocolFundsReceiver),
            receiverBalBefore + slashAmount,
            "sentinel3's unrevealed bond is swept to the protocol funds receiver even while FROZEN"
        );

        vm.prank(arbitrator);
        oracle.resolveDispute(REQUEST_ID, true, "sentinel1's evidence was conclusive");

        // `slashed` in `resolveDispute` must only cover sentinel2 (the revealed loser) --
        // sentinel3's slash was already swept above and must not be counted again.
        assertEq(
            token.balanceOf(protocolFundsReceiver),
            receiverBalBefore + slashAmount + (slashAmount - REQUEST_FEE),
            "resolveDispute's remainder covers only the revealed loser, not the already-swept unrevealed bond"
        );

        uint256 s1Before = token.balanceOf(sentinel1);
        vm.prank(sentinel1);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel1), s1Before + bondTarget + REQUEST_FEE, "winner claims bond + full fee");

        uint256 s2Before = token.balanceOf(sentinel2);
        vm.prank(sentinel2);
        oracle.claim(REQUEST_ID);
        assertEq(
            token.balanceOf(sentinel2), s2Before + (bondTarget - slashAmount), "loser reclaims unslashed remainder"
        );

        // sentinel3 never revealed -- its slash was already swept via `unrevealedBond`, so
        // `claim()` must not deduct it again; it reclaims exactly `bondTarget - slashAmount`, and
        // the contract must have the balance on hand to pay it (no trapped/missing funds).
        uint256 s3Before = token.balanceOf(sentinel3);
        vm.prank(sentinel3);
        oracle.claim(REQUEST_ID);
        assertEq(
            token.balanceOf(sentinel3),
            s3Before + (bondTarget - slashAmount),
            "non-revealer reclaims its unslashed remainder without being slashed twice"
        );

        assertEq(token.balanceOf(address(oracle)), 0, "every deposited token was accounted for -- nothing trapped");
    }

    // ============================================================
    // COMMIT-REVEAL EDGE CASES
    // ============================================================

    function test_Reveal_BeforeCommitDeadline_Reverts() public {
        _postRequest();
        _commit(sentinel1, true, SALT_1);

        vm.expectRevert(SentinelOracleRequest.RevealWindowNotOpen.selector);
        _reveal(sentinel1, true, SALT_1);
    }

    function test_Reveal_AfterRevealDeadline_Reverts() public {
        _postRequest();
        _commit(sentinel1, true, SALT_1);

        _advancePastCommitDeadline();
        _advancePastRevealDeadline();

        vm.expectRevert(SentinelOracleRequest.RevealWindowClosed.selector);
        _reveal(sentinel1, true, SALT_1);
    }

    function test_Reveal_WrongSalt_Reverts() public {
        _postRequest();
        _commit(sentinel1, true, SALT_1);
        _advancePastCommitDeadline();

        vm.expectRevert(SentinelOracleCommitmentMap.InvalidReveal.selector);
        _reveal(sentinel1, true, SALT_2);
    }

    function test_Reveal_WrongVote_Reverts() public {
        _postRequest();
        _commit(sentinel1, true, SALT_1);
        _advancePastCommitDeadline();

        vm.expectRevert(SentinelOracleCommitmentMap.InvalidReveal.selector);
        _reveal(sentinel1, false, SALT_1);
    }

    function test_Reveal_ReasonEmittedVerbatim() public {
        _postRequest();
        string memory reason = "destination is blocklisted";
        _commit(sentinel1, false, SALT_1, reason);
        _advancePastCommitDeadline();

        vm.expectEmit(true, true, false, true);
        emit SentinelOracleCommitmentMap.Revealed(REQUEST_ID, sentinel1, false, BOND_TARGET, reason);
        _reveal(sentinel1, false, SALT_1, reason);
    }

    function test_Reveal_EmptyReason_Accepted() public {
        _postRequest();
        _commit(sentinel1, true, SALT_1, "");
        _advancePastCommitDeadline();

        _reveal(sentinel1, true, SALT_1, "");
    }

    function test_Reveal_WrongReason_Reverts() public {
        _postRequest();
        _commit(sentinel1, true, SALT_1, "reason A");
        _advancePastCommitDeadline();

        vm.expectRevert(SentinelOracleCommitmentMap.InvalidReveal.selector);
        _reveal(sentinel1, true, SALT_1, "reason B");
    }

    /// @notice Parity vector shared with `crates/sentinel/src/hashing.rs`'s `commit_hash_parity`
    /// test — keep both in sync if either implementation or expected hash changes.
    /// Inputs: sentinel=0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045, requestId=1, approve=true,
    /// salt=keccak256("test-salt"), reason="R-4.6\nTarget is blocklisted — see precedent #12 🚫" (newline, multi-byte UTF-8).
    function test_HashCommitment_ParityWithRustImplementation() public view {
        address sentinel = 0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045;
        bytes32 requestId = bytes32(uint256(1));
        bytes32 salt = 0x8bcfa1e0aed22543ed44d41a95e315383294a18f9fb6e67ee082afcd585a6ff1;

        bytes32 hash = oracle.hashCommitment(
            sentinel, requestId, true, salt, unicode"R-4.6\nTarget is blocklisted — see precedent #12 🚫"
        );

        assertEq(hash, bytes32(0x19b9989779bacfbfa35f60fae13aeac95cb59f1c32db5baf3e6d12445d50f581));
    }

    /// @notice A sentinel may reveal "R-4.6\n" followed by a maximum-size (1024 byte) engine context.
    /// The reason must be emitted verbatim and the reveal must stay well within the sentinel's
    /// fixed reveal gas limit (250_000, see `crates/sentinel`).
    function test_Reveal_MaxSizeReasonWithContext_EmitsVerbatimWithinGasLimit() public {
        bytes memory context = new bytes(1024);
        for (uint256 i = 0; i < context.length; i++) {
            context[i] = "x";
        }
        string memory reason = string.concat("R-4.6\n", string(context));
        assertEq(bytes(reason).length, 6 + 1024);

        _postRequest();
        _commit(sentinel1, false, SALT_1, reason);
        _advancePastCommitDeadline();

        vm.expectEmit(true, true, false, true, address(oracle));
        emit SentinelOracleCommitmentMap.Revealed(REQUEST_ID, sentinel1, false, BOND_TARGET, reason);
        uint256 gasBefore = gasleft();
        _reveal(sentinel1, false, SALT_1, reason);
        uint256 gasUsed = gasBefore - gasleft();

        emit log_named_uint("reveal gas with 1024-byte context", gasUsed);
        assertLt(gasUsed, 200_000);
    }

    function test_Reveal_WithoutCommit_Reverts() public {
        _postRequest();
        _advancePastCommitDeadline();

        vm.expectRevert(SentinelOracleCommitmentMap.NotCommitted.selector);
        _reveal(sentinel1, true, SALT_1);
    }

    function test_DoubleCommit_Reverts() public {
        _postRequest();
        _commit(sentinel1, true, SALT_1);

        // Precompute the hash before arming expectRevert — hashCommitment() is itself an external
        // call, and vm.expectRevert only intercepts the very next one.
        bytes32 hash = oracle.hashCommitment(sentinel1, REQUEST_ID, true, SALT_1, "");
        vm.expectRevert(SentinelOracleCommitmentMap.AlreadyCommitted.selector);
        vm.prank(sentinel1);
        oracle.commit(REQUEST_ID, hash);
    }

    function test_Commit_ZeroHash_Reverts() public {
        _postRequest();

        vm.expectRevert(SentinelOracleCommitmentMap.InvalidCommitHash.selector);
        vm.prank(sentinel1);
        oracle.commit(REQUEST_ID, bytes32(0));
    }

    function test_DoubleReveal_Reverts() public {
        _postRequest();
        _commit(sentinel1, true, SALT_1);
        _advancePastCommitDeadline();
        _reveal(sentinel1, true, SALT_1);

        vm.expectRevert(SentinelOracleCommitmentMap.AlreadyRevealed.selector);
        _reveal(sentinel1, true, SALT_1);
    }

    // ============================================================
    // PARTIAL REVEAL + NON-REVEAL SLASHING
    // ============================================================

    function test_PartialReveal_ResolvesAndSlashesNonRevealer() public {
        _postRequest();

        // Three commit approve, but only two ever reveal.
        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, true, SALT_2);
        _commit(sentinel3, true, SALT_3);

        _advancePastCommitDeadline();
        _reveal(sentinel1, true, SALT_1);
        _reveal(sentinel2, true, SALT_2);

        // revealedCount (2) != committedCount (3), so finalize must wait for the reveal deadline.
        vm.expectRevert(SentinelOracleRequest.FinalizeTooEarly.selector);
        oracle.finalize(REQUEST_ID);

        _advancePastRevealDeadline();

        uint256 receiverBalBefore = token.balanceOf(protocolFundsReceiver);
        oracle.finalize(REQUEST_ID);

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(uint256(r.progress.state), uint256(SentinelOracleRequest.State.RESOLVED_APPROVED));
        assertEq(r.progress.approveSentinelCount, 2);
        assertEq(r.progress.revealedCount, 2);

        // sentinel3's committed bond (never revealed) is slashed to the protocol funds receiver,
        // not the arbitrator.
        assertEq(token.balanceOf(protocolFundsReceiver), receiverBalBefore + BOND_TARGET, "unrevealed bond slashed");

        uint256 s1Before = token.balanceOf(sentinel1);
        vm.prank(sentinel1);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel1), s1Before + BOND_TARGET + REQUEST_FEE / 2, "sentinel1 claim incorrect");

        uint256 s2Before = token.balanceOf(sentinel2);
        vm.prank(sentinel2);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel2), s2Before + BOND_TARGET + REQUEST_FEE / 2, "sentinel2 claim incorrect");

        // sentinel3 never revealed and its whole bond was slashed (slashingMultiplier ==
        // bondMultiplier here) -- claim() now succeeds regardless, but returns nothing.
        uint256 s3Before = token.balanceOf(sentinel3);
        vm.prank(sentinel3);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel3), s3Before, "fully slashed bond leaves nothing to claim");
    }

    function test_PartialReveal_PartialSlashingMultiplier_NonRevealerReclaimsRemainder() public {
        uint32 newSlashingMultiplier = 1;
        vm.prank(governance);
        oracle.scheduleBondConfig(BOND_MULTIPLIER, newSlashingMultiplier);
        vm.roll(block.number + GOVERNANCE_DELAY);

        _postRequest();

        // Three commit approve, but only two ever reveal.
        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, true, SALT_2);
        _commit(sentinel3, true, SALT_3);

        _advancePastCommitDeadline();
        _reveal(sentinel1, true, SALT_1);
        _reveal(sentinel2, true, SALT_2);
        _advancePastRevealDeadline();

        uint256 receiverBalBefore = token.balanceOf(protocolFundsReceiver);
        oracle.finalize(REQUEST_ID);

        // Only the governed slash amount (fee-covering, at multiplier 1) is forfeited, not the
        // whole bond.
        assertEq(
            token.balanceOf(protocolFundsReceiver),
            receiverBalBefore + REQUEST_FEE * newSlashingMultiplier,
            "unrevealed bond partially slashed"
        );

        // sentinel3 never revealed, but can now reclaim the unslashed remainder of its bond --
        // previously this reverted with NotRevealed().
        uint256 s3Before = token.balanceOf(sentinel3);
        vm.prank(sentinel3);
        oracle.claim(REQUEST_ID);
        assertEq(
            token.balanceOf(sentinel3),
            s3Before + (BOND_TARGET - REQUEST_FEE * newSlashingMultiplier),
            "non-revealer reclaims the unslashed remainder of its bond"
        );
    }

    // ============================================================
    // PURE TIMEOUT (NOBODY REVEALS) — BONDS REFUNDED, NOT SLASHED
    // ============================================================

    function test_NoReveals_BondsAndFeeRefundedInFull() public {
        uint256 sponsorBalBefore = token.balanceOf(sponsor);
        _postRequest();

        // Both commit, but neither ever reveals.
        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, false, SALT_2);

        _advancePastCommitDeadline();

        // Nobody revealed, so there's no early-finalize signal (revealedCount never reaches
        // committedCount) — finalize must wait for the full reveal window.
        vm.expectRevert(SentinelOracleRequest.FinalizeTooEarly.selector);
        oracle.finalize(REQUEST_ID);

        _advancePastRevealDeadline();

        uint256 receiverBalBefore = token.balanceOf(protocolFundsReceiver);
        vm.expectEmit(true, false, false, true);
        emit SentinelOracle.RequestTimedOut(REQUEST_ID);
        oracle.finalize(REQUEST_ID);

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(uint256(r.progress.state), uint256(SentinelOracleRequest.State.TIMED_OUT));
        assertEq(token.balanceOf(sponsor), sponsorBalBefore, "sponsor fee refunded");

        // No established side exists, so no misbehavior can be proven against either committer —
        // nothing is slashed to the protocol funds receiver.
        assertEq(token.balanceOf(protocolFundsReceiver), receiverBalBefore, "no bonds slashed on a pure timeout");

        // Both commitments are still `Vote.PENDING`, but `claim()` succeeds anyway on `TIMED_OUT`.
        uint256 s1Before = token.balanceOf(sentinel1);
        vm.prank(sentinel1);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel1), s1Before + BOND_TARGET, "sentinel1 bond refunded in full");

        uint256 s2Before = token.balanceOf(sentinel2);
        vm.prank(sentinel2);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel2), s2Before + BOND_TARGET, "sentinel2 bond refunded in full");
    }

    function test_NoReveals_DoubleClaimReverts() public {
        _postRequest();
        _commit(sentinel1, true, SALT_1);
        _advancePastCommitDeadline();
        _advancePastRevealDeadline();
        oracle.finalize(REQUEST_ID);

        vm.prank(sentinel1);
        oracle.claim(REQUEST_ID);

        vm.expectRevert(SentinelOracleCommitment.AlreadyClaimed.selector);
        vm.prank(sentinel1);
        oracle.claim(REQUEST_ID);
    }

    // ============================================================
    // ARBITRATION TIMEOUT
    // ============================================================

    function _freezeRequest() internal {
        _postRequest();
        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, false, SALT_2);
        _advancePastCommitDeadline();
        // The last reveal finalizes the request, freezing it.
        _reveal(sentinel1, true, SALT_1);
        _reveal(sentinel2, false, SALT_2);

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(uint256(r.progress.state), uint256(SentinelOracleRequest.State.FROZEN));
    }

    function test_TimeoutArbitration_RevertsWhenNotFrozen() public {
        _postRequest();
        _advancePastCommitDeadline();
        _advancePastRevealDeadline();

        vm.expectRevert(SentinelOracleRequest.RequestNotFrozen.selector);
        oracle.timeoutArbitration(REQUEST_ID);
    }

    function test_TimeoutArbitration_RevertsBeforeDeadline() public {
        _freezeRequest();

        vm.expectRevert(SentinelOracleRequest.ArbitrationNotTimedOut.selector);
        oracle.timeoutArbitration(REQUEST_ID);

        vm.roll(block.number + ARBITRATION_TIMEOUT);
        vm.expectRevert(SentinelOracleRequest.ArbitrationNotTimedOut.selector);
        oracle.timeoutArbitration(REQUEST_ID);
    }

    function test_TimeoutArbitration_RefundsFeeAndBondsInFull() public {
        uint256 sponsorBalBefore = token.balanceOf(sponsor);
        _freezeRequest();

        vm.roll(block.number + ARBITRATION_TIMEOUT + 1);

        uint256 receiverBalBefore = token.balanceOf(protocolFundsReceiver);

        oracle.timeoutArbitration(REQUEST_ID);

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(uint256(r.progress.state), uint256(SentinelOracleRequest.State.TIMED_OUT));
        assertEq(token.balanceOf(sponsor), sponsorBalBefore, "sponsor fee refunded in full");
        assertEq(
            token.balanceOf(protocolFundsReceiver),
            receiverBalBefore,
            "no bonds slashed on an arbitration timeout, same as any other timeout"
        );

        uint256 s1Before = token.balanceOf(sentinel1);
        vm.prank(sentinel1);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel1), s1Before + BOND_TARGET, "sentinel1 bond refunded in full via claim");

        uint256 s2Before = token.balanceOf(sentinel2);
        vm.prank(sentinel2);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel2), s2Before + BOND_TARGET, "sentinel2 bond refunded in full via claim");
    }

    function test_TimeoutArbitration_Permissionless() public {
        _freezeRequest();
        vm.roll(block.number + ARBITRATION_TIMEOUT + 1);

        address randomAddress = vm.createWallet("random").addr;
        vm.prank(randomAddress);
        oracle.timeoutArbitration(REQUEST_ID);

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(uint256(r.progress.state), uint256(SentinelOracleRequest.State.TIMED_OUT));
    }

    function test_TimeoutArbitration_UnrevealedCommitter_NoDoubleRefund() public {
        _postRequest();
        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        uint256 bondTarget = r.terms.bondTarget;
        uint256 slashAmount = r.terms.slashAmount;

        // sentinel1 approves, sentinel2 denies (conflict -> FROZEN); sentinel3 commits but never
        // reveals. `finalize()` sweeps sentinel3's `unrevealedBond` slash to the protocol funds
        // receiver immediately, even on the path to FROZEN (see
        // `test_Conflict_WithUnrevealedCommitter_NoFundsTrappedOrDoubleSlashed`) -- so once the
        // dispute times out instead of being arbitrated, sentinel3 must only reclaim the unslashed
        // remainder via claim(), not their full bond, or they are refunded twice for the one bond.
        _commit(sentinel1, true, SALT_1);
        _commit(sentinel2, false, SALT_2);
        _commit(sentinel3, true, SALT_3);
        _advancePastCommitDeadline();
        _reveal(sentinel1, true, SALT_1);
        _reveal(sentinel2, false, SALT_2);
        _advancePastRevealDeadline();

        uint256 receiverBalBefore = token.balanceOf(protocolFundsReceiver);
        oracle.finalize(REQUEST_ID);
        assertEq(
            token.balanceOf(protocolFundsReceiver),
            receiverBalBefore + slashAmount,
            "sentinel3's unrevealed bond is swept even on the path to FROZEN"
        );

        vm.roll(block.number + ARBITRATION_TIMEOUT + 1);
        oracle.timeoutArbitration(REQUEST_ID);

        // sentinel1 and sentinel2 each revealed and contributed to the freeze -- an arbitration
        // timeout is nobody's fault, so they are made whole exactly like any other timeout.
        uint256 s1Before = token.balanceOf(sentinel1);
        vm.prank(sentinel1);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel1), s1Before + bondTarget, "revealed sentinel1 refunded in full");

        uint256 s2Before = token.balanceOf(sentinel2);
        vm.prank(sentinel2);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel2), s2Before + bondTarget, "revealed sentinel2 refunded in full");

        // sentinel3 never revealed, so its slash already happened at `finalize()` time -- claim()
        // must return only the unslashed remainder, not the full bond on top of that sweep.
        uint256 s3Before = token.balanceOf(sentinel3);
        vm.prank(sentinel3);
        oracle.claim(REQUEST_ID);
        assertEq(
            token.balanceOf(sentinel3),
            s3Before + (bondTarget - slashAmount),
            "non-revealer reclaims only the unslashed remainder, not a second full refund"
        );
    }

    function test_TimeoutArbitration_EmitsEvent() public {
        _freezeRequest();
        vm.roll(block.number + ARBITRATION_TIMEOUT + 1);

        vm.expectEmit(true, false, false, true);
        emit SentinelOracle.ArbitrationTimedOut(REQUEST_ID);
        oracle.timeoutArbitration(REQUEST_ID);
    }

    function test_MarkOutOfScope_OnlyArbitrator() public {
        _freezeRequest();
        address randomAddress = vm.createWallet("random").addr;

        vm.expectRevert(SentinelOracle.NotArbitrator.selector);
        vm.prank(randomAddress);
        oracle.markOutOfScope(REQUEST_ID, "out of scope");

        vm.prank(arbitrator);
        oracle.markOutOfScope(REQUEST_ID, "out of scope");
    }

    function test_MarkOutOfScope_RevertsWhenNotFrozen() public {
        _postRequest();

        vm.expectRevert(SentinelOracleRequest.RequestNotFrozen.selector);
        vm.prank(arbitrator);
        oracle.markOutOfScope(REQUEST_ID, "out of scope");
    }

    function test_MarkOutOfScope_NoDeadlineCheck() public {
        // Unlike `timeoutArbitration`, the arbitrator can decline a dispute the moment it freezes
        // -- there is no `ARBITRATION_TIMEOUT` wait, since their own refusal is the reason no
        // ruling is coming.
        _freezeRequest();

        vm.prank(arbitrator);
        oracle.markOutOfScope(REQUEST_ID, "outside our mandate");

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(uint256(r.progress.state), uint256(SentinelOracleRequest.State.TIMED_OUT));
    }

    function test_MarkOutOfScope_RefundsFeeAndBondsInFull() public {
        uint256 sponsorBalBefore = token.balanceOf(sponsor);
        _freezeRequest();

        uint256 receiverBalBefore = token.balanceOf(protocolFundsReceiver);

        vm.prank(arbitrator);
        oracle.markOutOfScope(REQUEST_ID, "outside our mandate");

        SentinelOracleRequest.T memory r = oracle.getRequest(REQUEST_ID);
        assertEq(uint256(r.progress.state), uint256(SentinelOracleRequest.State.TIMED_OUT));
        assertEq(token.balanceOf(sponsor), sponsorBalBefore, "sponsor fee refunded in full");
        assertEq(
            token.balanceOf(protocolFundsReceiver),
            receiverBalBefore,
            "no bonds slashed when the arbitrator declines a dispute, same as any other timeout"
        );

        uint256 s1Before = token.balanceOf(sentinel1);
        vm.prank(sentinel1);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel1), s1Before + BOND_TARGET, "sentinel1 bond refunded in full via claim");

        uint256 s2Before = token.balanceOf(sentinel2);
        vm.prank(sentinel2);
        oracle.claim(REQUEST_ID);
        assertEq(token.balanceOf(sentinel2), s2Before + BOND_TARGET, "sentinel2 bond refunded in full via claim");
    }

    function test_MarkOutOfScope_EmitsEvent() public {
        _freezeRequest();
        string memory context = "outside our mandate";

        vm.expectEmit(true, false, false, true);
        emit SentinelOracle.DisputeOutOfScope(REQUEST_ID, context);

        vm.prank(arbitrator);
        oracle.markOutOfScope(REQUEST_ID, context);
    }

    // ============================================================
    // LARGE-AMOUNT OVERFLOW SAFETY
    // ============================================================
    //
    // `slashAmount`/`fee`/etc. are `uint96` and sentinel counts/`daoFeeShare` are `uint16`/
    // `uint24` -- multiplying a narrow count/share against one of those amounts computes in the
    // *wider* operand's type (`uint96`), not the `uint256` the result is ultimately assigned to.
    // Left unguarded, a large-but-legitimate amount combined with more than one griefer/loser
    // would overflow-revert `finalize()`/`resolveDispute()` even though the true product fits
    // comfortably in `uint256`. These deploy a fresh oracle with `fee` at `type(uint96).max` to
    // prove the multiplications are explicitly widened before multiplying, not computed narrow.

    function _deployHugeFeeOracle(uint96 hugeFee, uint24 daoFeeShare) internal returns (SentinelOracle) {
        SentinelOracle hugeOracle = new SentinelOracle(
            SentinelOracle.ConstructorParams({
                arbitrator: arbitrator,
                governance: governance,
                protocolFundsReceiver: protocolFundsReceiver,
                proposer: proposer,
                feeToken: address(token),
                requestFee: hugeFee,
                initialBondMultiplier: 1,
                initialSlashingMultiplier: 1,
                initialDaoFeeShare: daoFeeShare,
                commitWindow: COMMIT_WINDOW,
                revealWindow: REVEAL_WINDOW,
                governanceDelay: GOVERNANCE_DELAY,
                arbitrationTimeout: ARBITRATION_TIMEOUT,
                initialCharterEns: CHARTER_ENS
            })
        );

        vm.startPrank(governance);
        hugeOracle.addSentinel(sentinel1);
        hugeOracle.addSentinel(sentinel2);
        hugeOracle.addSentinel(sentinel3);
        vm.stopPrank();
        vm.roll(block.number + GOVERNANCE_DELAY);

        token.mint(sponsor, hugeFee);
        token.mint(sentinel1, hugeFee);
        token.mint(sentinel2, hugeFee);
        token.mint(sentinel3, hugeFee);
        vm.prank(sponsor);
        token.approve(address(hugeOracle), hugeFee);
        vm.prank(sentinel1);
        token.approve(address(hugeOracle), hugeFee);
        vm.prank(sentinel2);
        token.approve(address(hugeOracle), hugeFee);
        vm.prank(sentinel3);
        token.approve(address(hugeOracle), hugeFee);

        return hugeOracle;
    }

    function test_Finalize_UnrevealedBondAndDaoCutDoNotOverflowWithMaxUint96Amounts() public {
        uint96 hugeFee = type(uint96).max;
        // bondMultiplier == slashingMultiplier == 1, so bondTarget == slashAmount == hugeFee.
        SentinelOracle hugeOracle = _deployHugeFeeOracle(hugeFee, uint24(oracle.FEE_SHARE_DENOMINATOR()));

        vm.prank(proposer);
        hugeOracle.postRequest(REQUEST_ID, sponsor, "");

        // sentinel1 reveals (establishing the approve side); sentinel2 and sentinel3 commit but
        // never reveal -- two non-revealing griefers, so `unrevealedBond = 2 * hugeFee` is
        // computed, which overflows `uint96` (~2x its max) but fits easily in `uint256`.
        for (uint256 i = 0; i < 3; i++) {
            address sentinel = i == 0 ? sentinel1 : (i == 1 ? sentinel2 : sentinel3);
            bytes32 hash = hugeOracle.hashCommitment(sentinel, REQUEST_ID, true, SALT_1, "");
            vm.prank(sentinel);
            hugeOracle.commit(REQUEST_ID, hash);
        }
        _advancePastCommitDeadline();
        vm.prank(sentinel1);
        hugeOracle.reveal(REQUEST_ID, true, SALT_1, "");
        _advancePastRevealDeadline();

        uint256 receiverBalBefore = token.balanceOf(protocolFundsReceiver);

        // Neither multiplication below would complete without reverting on the pre-fix code:
        // `unrevealedBond = nonRevealerCount(2) * slashAmount(hugeFee)`, and separately
        // `daoCut = fee(hugeFee) * daoFeeShare(100%) / FEE_SHARE_DENOMINATOR`.
        hugeOracle.finalize(REQUEST_ID);

        assertEq(
            token.balanceOf(protocolFundsReceiver),
            receiverBalBefore + 2 * uint256(hugeFee) + hugeFee,
            "unrevealed-bond slash (2x hugeFee) and the 100% DAO cut (hugeFee) both landed"
        );
    }

    function test_ResolveDispute_SlashedDoesNotOverflowWithMaxUint96Amounts() public {
        uint96 hugeFee = type(uint96).max;
        SentinelOracle hugeOracle = _deployHugeFeeOracle(hugeFee, 0);

        vm.prank(proposer);
        hugeOracle.postRequest(REQUEST_ID, sponsor, "");

        // sentinel1 approves; sentinel2 and sentinel3 deny -- a 2-member losing side, so
        // `slashed = losingSideCount(2) * slashAmount(hugeFee)` overflows `uint96` (~2x its max)
        // but fits easily in `uint256`.
        bytes32 hash1 = hugeOracle.hashCommitment(sentinel1, REQUEST_ID, true, SALT_1, "");
        vm.prank(sentinel1);
        hugeOracle.commit(REQUEST_ID, hash1);
        bytes32 hash2 = hugeOracle.hashCommitment(sentinel2, REQUEST_ID, false, SALT_2, "");
        vm.prank(sentinel2);
        hugeOracle.commit(REQUEST_ID, hash2);
        bytes32 hash3 = hugeOracle.hashCommitment(sentinel3, REQUEST_ID, false, SALT_3, "");
        vm.prank(sentinel3);
        hugeOracle.commit(REQUEST_ID, hash3);

        _advancePastCommitDeadline();
        vm.prank(sentinel1);
        hugeOracle.reveal(REQUEST_ID, true, SALT_1, "");
        vm.prank(sentinel2);
        hugeOracle.reveal(REQUEST_ID, false, SALT_2, "");
        // The last reveal finalizes the request, freezing it.
        vm.prank(sentinel3);
        hugeOracle.reveal(REQUEST_ID, false, SALT_3, "");

        uint256 receiverBalBefore = token.balanceOf(protocolFundsReceiver);

        // This is the multiplication that would overflow-revert without the fix.
        vm.prank(arbitrator);
        hugeOracle.resolveDispute(REQUEST_ID, true, "sentinel1's evidence was conclusive");

        assertEq(
            token.balanceOf(protocolFundsReceiver),
            receiverBalBefore + 2 * uint256(hugeFee) - hugeFee,
            "slashed (2x hugeFee) minus the proposer's refund (hugeFee) landed on the receiver"
        );
    }
}
