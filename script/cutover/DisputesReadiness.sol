// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {KlerosCore, ICourtEligibility} from "../../vendor/kleros-v2/contracts/src/arbitration/KlerosCore.sol";
import {SortitionModule} from "../../vendor/kleros-v2/contracts/src/arbitration/SortitionModule.sol";

/// @notice Read-only gate for the CallsScript action immediately preceding the Agreement switch.
contract DisputesReadiness {
    error DisputesNotReady(uint256 eligibleStake, uint256 eligibleKeepers);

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
        uint256 count;
        uint256 total;
        for (uint256 i; i < policy.keepers.length; ++i) {
            address account = policy.keepers[i];
            address identity = sortition.stakeWeightStrategy().identityOf(account);
            if (identity == address(0) || sortition.stakeIdentityOfWallet(account) != identity) continue;
            uint256 stake = _eligibleStake(sortition, humanEligibility, account, 1)
                + _eligibleStake(sortition, automationEligibility, account, 2);
            if (stake == 0) continue;
            // Count each identity once, even if the approved list includes more than one operational wallet.
            bool found;
            for (uint256 j; j < count; ++j) {
                if (seen[j] == identity) {
                    found = true;
                    break;
                }
            }
            if (found) continue;
            seen[count++] = identity;
            total += stake;
        }
        if (total < policy.minimumStake || count < policy.minimumKeepers) revert DisputesNotReady(total, count);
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
