// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {KlerosCore, ICourtEligibility} from "../../vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol";
import {SortitionModule} from "../../vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol";
import {StakeRegistry} from "../../src/staking/StakeRegistry.sol";

/// @notice Read-only gate for the CallsScript actions immediately preceding the Agreement switch.
contract DisputesReadiness {
    error DisputesNotReady(uint256 eligibleStake, uint256 eligibleKeepers);
    error StakeManagerNotActive(address activeManager, uint64 pendingAvailableAt, uint256 pendingCount);

    struct Policy {
        address[] keepers;
        uint256 minimumKeepers;
        uint256 minimumStake;
    }

    function requireReady(KlerosCore core, SortitionModule sortition, address strategy, Policy calldata policy)
        external
        view
    {
        if (
            core.paused() || core.arbitrationPaused() || address(core.sortitionModule()) != address(sortition)
                || address(sortition.stakeWeightStrategy()) != strategy || !sortition.stakingStarted()
                || policy.minimumKeepers == 0 || policy.minimumStake == 0
                || sortition.totalStaked() < policy.minimumStake
        ) revert DisputesNotReady(0, 0);

        (,,,, ICourtEligibility humanEligibility) = core.courts(1);
        (,,,, ICourtEligibility automationEligibility) = core.courts(2);
        address[] memory seen = new address[](policy.keepers.length);
        address[] memory seenHuman = new address[](policy.keepers.length);
        address[] memory seenAutomation = new address[](policy.keepers.length);
        uint256 count;
        uint256 humanCount;
        uint256 automationCount;
        uint256 total;
        for (uint256 i; i < policy.keepers.length; ++i) {
            address account = policy.keepers[i];
            address identity = sortition.stakeWeightStrategy().identityOf(account);
            if (identity == address(0) || sortition.stakeIdentityOfWallet(account) != identity) continue;
            uint256 humanStake = _eligibleStake(sortition, humanEligibility, account, 1);
            uint256 automationStake = _eligibleStake(sortition, automationEligibility, account, 2);
            if (humanStake == 0 && automationStake == 0) continue;
            // Count each identity once overall and once per policy, even if the approved list
            // includes more than one operational wallet.
            uint256 addedStake;
            if (humanStake > 0 && !_contains(seenHuman, humanCount, identity)) {
                seenHuman[humanCount++] = identity;
                addedStake += humanStake;
            }
            if (automationStake > 0 && !_contains(seenAutomation, automationCount, identity)) {
                seenAutomation[automationCount++] = identity;
                addedStake += automationStake;
            }
            if (!_contains(seen, count, identity)) {
                seen[count++] = identity;
            }
            total += addedStake;
        }
        uint256 covered = humanCount < automationCount ? humanCount : automationCount;
        if (total < policy.minimumStake || count < policy.minimumKeepers || covered < policy.minimumKeepers) {
            revert DisputesNotReady(total, covered < count ? covered : count);
        }
    }

    function requireManagerActive(StakeRegistry ledger, bytes32 context, address expectedManager) external view {
        address active = ledger.contextManager(context);
        (, uint64 availableAt) = ledger.pendingManager(context);
        uint256 pendingCount = ledger.pendingManagerCount();
        if (expectedManager == address(0) || active != expectedManager || availableAt != 0 || pendingCount != 0) {
            revert StakeManagerNotActive(active, availableAt, pendingCount);
        }
    }

    function _contains(address[] memory list, uint256 length, address target) private pure returns (bool) {
        for (uint256 i; i < length; ++i) {
            if (list[i] == target) return true;
        }
        return false;
    }

    function _eligibleStake(SortitionModule sortition, ICourtEligibility eligibility, address account, uint96 policy)
        private
        view
        returns (uint256 stake)
    {
        if (address(eligibility) != address(0) && eligibility.isEligible(account, policy)) {
            (,, stake,) = sortition.getJurorBalance(account, policy);
        }
    }
}
