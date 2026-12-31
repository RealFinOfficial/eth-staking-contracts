// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {ApeBondHarness} from "../utils/ApeBondHarness.sol";
import {ApeBondPositionAdapter} from "../../../contracts/lp-staking/ApeBondPositionAdapter.sol";
import {BonusEscrow} from "../../../contracts/lp-staking/BonusEscrow.sol";
import {PositionValue} from "../../../contracts/lp-staking/libraries/PositionValue.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @notice The campaign fee passes THROUGH the adapter (gap 1 of 28 Dec 2026: a position could reach
 *         `depositFor` through ApeBond's open forwarder and get the bonus without ApeBond's fee).
 *         The router sends the fee to the adapter just before the deposit; the adapter asks for at
 *         least the campaign's share of the position's value and forwards everything it holds.
 *
 *  ApeBond's fee is 2.5 % of the purchase's input, so the campaign's share is 250 basis points
 *  wherever a test speaks of the fee. The other shares here (zero, the ceiling) are the setter's
 *  bounds and no fee of anybody.
 */
contract ApeBondCampaignFeeTest is ApeBondHarness {
    uint16 internal constant FEE_BPS = 250;

    address internal feeReceiver;

    function setUp() public {
        _deployApeBond();
        vm.warp(1_000_000);
        feeReceiver = makeAddr("feeReceiver");
    }

    // ──────────────────────── setCampaignFee ───────────────────

    function test_SetCampaignFee_IsUnsetByDefault() public view {
        (uint16 bps, address receiver) = adapter.campaignFees(CAMPAIGN);
        assertEq(bps, 0, "no share");
        assertEq(receiver, address(0), "no receiver");
    }

    function test_SetCampaignFee_StoresAndAnnouncesTheFullState() public {
        vm.expectEmit(true, false, false, true, address(adapter));
        emit ApeBondPositionAdapter.CampaignFeeSet(CAMPAIGN, FEE_BPS, feeReceiver);
        adapter.setCampaignFee(CAMPAIGN, FEE_BPS, feeReceiver);
        (uint16 bps, address receiver) = adapter.campaignFees(CAMPAIGN);
        assertEq(bps, FEE_BPS, "the share");
        assertEq(receiver, feeReceiver, "the receiver");
        (bps, receiver) = adapter.campaignFees(OTHER_CAMPAIGN);
        assertEq(bps, 0, "another campaign is untouched");
        assertEq(receiver, address(0), "another campaign is untouched");
    }

    function test_SetCampaignFee_IsOwnerOnly() public {
        vault.setOperator(operatorSafe);
        address[4] memory refused = [apeGuardian, operatorSafe, address(soulZap), stranger];
        for (uint256 i = 0; i < refused.length; ++i) {
            vm.prank(refused[i]);
            vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, refused[i]));
            adapter.setCampaignFee(CAMPAIGN, FEE_BPS, feeReceiver);
        }
    }

    function test_SetCampaignFee_TheCeilingIsTheWholeValue() public {
        vm.expectRevert(abi.encodeWithSelector(ApeBondPositionAdapter.FeeBpsTooHigh.selector, uint16(10_001)));
        adapter.setCampaignFee(CAMPAIGN, 10_001, feeReceiver);
        adapter.setCampaignFee(CAMPAIGN, 10_000, feeReceiver);
        (uint16 bps,) = adapter.campaignFees(CAMPAIGN);
        assertEq(bps, 10_000, "the ceiling itself is legal");
    }

    /// @dev A share with nobody to receive it would burn the fee or block every deposit.
    function test_SetCampaignFee_AShareNeedsAReceiver_AZeroShareDoesNot() public {
        vm.expectRevert(ApeBondPositionAdapter.ZeroAddress.selector);
        adapter.setCampaignFee(CAMPAIGN, 1, address(0));

        adapter.setCampaignFee(CAMPAIGN, FEE_BPS, feeReceiver);
        adapter.setCampaignFee(CAMPAIGN, 0, address(0));
        (uint16 bps, address receiver) = adapter.campaignFees(CAMPAIGN);
        assertEq(bps, 0, "switched off");
        assertEq(receiver, address(0), "and cleared");
    }

    /// @dev The adapter as its own receiver would "forward" the fee to itself: the balance would stay and pay
    ///      the fee of every later deposit. Refused at any share, zero included.
    function test_SetCampaignFee_RefusesTheAdapterItself() public {
        uint16[3] memory shares = [uint16(0), FEE_BPS, 10_000];
        for (uint256 i = 0; i < shares.length; ++i) {
            vm.expectRevert(
                abi.encodeWithSelector(ApeBondPositionAdapter.InvalidFeeReceiver.selector, address(adapter))
            );
            adapter.setCampaignFee(CAMPAIGN, shares[i], address(adapter));
        }
        (uint16 bps, address receiver) = adapter.campaignFees(CAMPAIGN);
        assertEq(bps, 0, "nothing was stored");
        assertEq(receiver, address(0), "nothing was stored");
    }

    /// @dev The two settings are apart: either order works, and neither writes the other.
    function test_SetCampaignFee_AndSetCampaignLeaveEachOtherAlone() public {
        adapter.setCampaignFee(OTHER_CAMPAIGN, FEE_BPS, feeReceiver); // before the campaign exists
        adapter.setCampaign(OTHER_CAMPAIGN, _campaignConfig(CAMPAIGN_DOWN_TICKS, CAMPAIGN_UP_TICKS));
        (uint16 bps, address receiver) = adapter.campaignFees(OTHER_CAMPAIGN);
        assertEq(bps, FEE_BPS, "setCampaign keeps the share");
        assertEq(receiver, feeReceiver, "and the receiver");
        adapter.setCampaignFee(OTHER_CAMPAIGN, 0, address(0));
        (bool enabled, int24 down,,,,,) = adapter.campaigns(OTHER_CAMPAIGN);
        assertTrue(enabled, "setCampaignFee keeps the campaign");
        assertEq(down, CAMPAIGN_DOWN_TICKS, "every field of it");
    }

    // ──────────────────────── The floor ────────────────────────

    /// @dev Calm market: exact to the unit. One unit less is refused, the figure itself passes.
    function test_Floor_IsExactToTheUnit() public {
        _requireFee();
        uint256 required = _required(BUY_LIQUIDITY, 0, 0);
        assertGt(required, 0, "the case asks for a fee");
        uint256 tokenId = _mintForSoulZap(BUY_LIQUIDITY);

        _sendFee(required - 1);
        vm.expectRevert(
            abi.encodeWithSelector(ApeBondPositionAdapter.FeeBelowRequired.selector, required - 1, required)
        );
        _deposit(tokenId);

        _sendFee(1);
        _deposit(tokenId);
        assertEq(usdcToken.balanceOf(feeReceiver), required, "all of it reached the receiver");
        assertEq(usdcToken.balanceOf(address(adapter)), 0, "nothing stays");
        assertEq(vault.stakerOf(tokenId), alice, "staked");
    }

    /// @dev The two prices, each once the lower one. In USDC a position is worth less where $ASSET is
    ///      cheaper: `_tk(-x)` is a lower $ASSET price in either token order.
    function test_Floor_IsTakenAtTheMeanWhenTheMeanValueIsLower() public {
        _requireFee();
        // Spot 300 ticks up in this block (the route's own swap), the mean where it was.
        poolMock.setTicks(_tk(300), _tk(0));
        _assertFloor(_required(BUY_LIQUIDITY, _tk(300), 0), _valueInUsdc(BUY_LIQUIDITY, 0));
    }

    function test_Floor_IsTakenAtTheCurrentPriceWhenThatValueIsLower() public {
        _requireFee();
        // After a fall: spot 200 ticks down, the mean still above it (41 % $ASSET there, so the share
        // rule lets the purchase through).
        poolMock.setTicks(_tk(-200), _tk(0));
        _assertFloor(_required(BUY_LIQUIDITY, _tk(-200), 0), _valueInUsdc(BUY_LIQUIDITY, _tk(-200)));
    }

    /// @dev The third value: some minutes after a fall the 30-minute mean still stands over the price and a
    ///      large purchase's own swap lifts the current one, so both values are high at once. The
    ///      vault's own mean (five minutes on mainnet) follows the fall first, and the lowest counts.
    function test_Floor_IsTakenAtTheVaultsMeanWhenThatValueIsTheLowest() public {
        _requireFee();
        poolMock.setTicks(_tk(290), _tk(0));
        poolMock.setRecentTick(_tk(-200), 300);
        (, int24 vaultMean,,) = vault.previewTwap();
        assertEq(vaultMean, _tk(-200), "the vault's 300 s see the fall only");
        _assertVaultMeanIsLowest(vaultMean);
        uint256 lowest = _valueInUsdc(BUY_LIQUIDITY, vaultMean);
        _assertFloor(lowest * FEE_BPS / 10_000, lowest);
    }

    /// @dev The two other prices of the case both give more.
    function _assertVaultMeanIsLowest(int24 vaultMean) internal view {
        (,, int24 longMean) = adapter.previewBonus(CAMPAIGN, BUY_LIQUIDITY);
        uint256 lowest = _valueInUsdc(BUY_LIQUIDITY, vaultMean);
        assertLt(lowest, _valueInUsdc(BUY_LIQUIDITY, longMean), "under the value at the 30-minute mean");
        assertLt(lowest, _valueInUsdc(BUY_LIQUIDITY, _tk(290)), "and under the value at the current price");
    }

    function _assertFloor(uint256 required, uint256 lowerValue) internal {
        assertEq(required, lowerValue * FEE_BPS / 10_000, "2.5 % of the LOWER value");
        uint256 tokenId = _mintForSoulZap(BUY_LIQUIDITY);
        _sendFee(required - 1);
        vm.expectRevert(
            abi.encodeWithSelector(ApeBondPositionAdapter.FeeBelowRequired.selector, required - 1, required)
        );
        _deposit(tokenId);
        _sendFee(1);
        _deposit(tokenId);
        assertEq(usdcToken.balanceOf(feeReceiver), required, "accepted at the floor");
    }

    // ──────────────────────── Without a fee ────────────────────

    /// @dev The deposit of 25 Dec 2026 (position #93177): no fee, so no stake, no bonus, no change.
    function test_NoFee_TheWholePurchaseUnwinds() public {
        _requireFee();
        uint256 required = _required(BUY_LIQUIDITY, 0, 0);
        uint256 tokenId = _mintForSoulZap(BUY_LIQUIDITY);
        vm.expectRevert(abi.encodeWithSelector(ApeBondPositionAdapter.FeeBelowRequired.selector, 0, required));
        _deposit(tokenId);
        assertEq(npmMock.ownerOf(tokenId), address(soulZap), "the NFT is still the caller's");
        assertEq(vault.stakerOf(tokenId), address(0), "not staked");
        assertEq(escrow.totalReserved(), 0, "no bonus");
    }

    /// @dev Another token is no fee: only the pool's token that is not the bonus token counts.
    function test_NoFee_TheBonusTokenIsNotTheFeeAndIsNotMoved() public {
        _requireFee();
        uint256 required = _required(BUY_LIQUIDITY, 0, 0);
        uint256 tokenId = _mintForSoulZap(BUY_LIQUIDITY);
        deal(address(asset), address(adapter), required * 2);
        vm.expectRevert(abi.encodeWithSelector(ApeBondPositionAdapter.FeeBelowRequired.selector, 0, required));
        _deposit(tokenId);

        _sendFee(required);
        _deposit(tokenId);
        assertEq(asset.balanceOf(address(adapter)), required * 2, "$ASSET at the adapter is left alone");
        assertEq(asset.balanceOf(feeReceiver), 0, "and never forwarded");
    }

    /// @dev A zero share: no fee is asked, nothing is forwarded, the deposit is the live adapter's.
    function test_ZeroShare_NothingIsAskedAndNothingIsForwarded() public {
        uint256 unset = _mintForSoulZap(BUY_LIQUIDITY);
        _sendFee(5e6);
        _assertNoForward(unset);
        assertEq(usdcToken.balanceOf(address(adapter)), 5e6, "unset: what was sent stays for a campaign with a fee");

        adapter.setCampaignFee(CAMPAIGN, 0, feeReceiver);
        _assertNoForward(_mintForSoulZap(BUY_LIQUIDITY));
        assertEq(usdcToken.balanceOf(feeReceiver), 0, "a zero share forwards nothing");
    }

    function _assertNoForward(uint256 tokenId) internal {
        vm.recordLogs();
        _deposit(tokenId);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != ApeBondPositionAdapter.CampaignFeeForwarded.selector, "no forward event");
        }
        assertTrue(escrow.isActive(tokenId), "with its bonus");
    }

    // ──────────────────────── The forward ──────────────────────

    /// @dev Everything the adapter holds goes out, and the event says how much that was.
    function test_Forward_TheWholeBalanceGoesToTheReceiver() public {
        _requireFee();
        uint256 sent = _required(BUY_LIQUIDITY, 0, 0) + 1_234_567;
        uint256 tokenId = _mintForSoulZap(BUY_LIQUIDITY);
        _sendFee(sent);
        vm.expectEmit(true, true, true, true, address(usdcToken));
        emit IERC20.Transfer(address(adapter), feeReceiver, sent);
        vm.expectEmit(true, true, true, true, address(adapter));
        emit ApeBondPositionAdapter.CampaignFeeForwarded(tokenId, CAMPAIGN, feeReceiver, sent);
        _deposit(tokenId);
        assertEq(usdcToken.balanceOf(feeReceiver), sent, "all of it");
        assertEq(usdcToken.balanceOf(address(adapter)), 0, "nothing stays");
    }

    /// @dev USDC that arrives outside a deposit leaves with the next one, and counts as its fee.
    function test_Forward_AFeeTokenFromOutsideADepositLeavesWithTheNextOne() public {
        _requireFee();
        uint256 required = _required(BUY_LIQUIDITY, 0, 0);
        deal(address(usdcToken), stranger, required + 7);
        vm.prank(stranger);
        usdcToken.transfer(address(adapter), required + 7);
        vm.warp(block.timestamp + 1 days);

        _deposit(_mintForSoulZap(BUY_LIQUIDITY));
        assertEq(usdcToken.balanceOf(feeReceiver), required + 7, "forwarded whole");
        assertEq(usdcToken.balanceOf(address(adapter)), 0, "nothing stays");
    }

    /// @dev Several deposits in one transaction (a Forge test is one): each fee just before its own.
    function test_Forward_SeveralDepositsInOneTransactionEachWithItsOwnFee() public {
        _requireFee();
        uint256 total;
        for (uint128 i = 1; i <= 3; ++i) {
            uint256 fee = _required(BUY_LIQUIDITY * i, 0, 0);
            uint256 tokenId = _mintForSoulZap(BUY_LIQUIDITY * i);
            _sendFee(fee);
            _deposit(tokenId);
            total += fee;
            assertEq(usdcToken.balanceOf(feeReceiver), total, "each fee is passed on with its deposit");
        }
    }

    /// @dev Both fees sent up front: the first deposit passes on all of it, the second has none.
    function test_Forward_TwoFeesSentUpFrontLeaveTheSecondDepositWithout() public {
        _requireFee();
        uint256 required = _required(BUY_LIQUIDITY, 0, 0);
        (uint256 first, uint256 second) = (_mintForSoulZap(BUY_LIQUIDITY), _mintForSoulZap(BUY_LIQUIDITY));
        _sendFee(required * 2);
        _deposit(first);
        assertEq(usdcToken.balanceOf(feeReceiver), required * 2, "the first takes both");
        vm.expectRevert(abi.encodeWithSelector(ApeBondPositionAdapter.FeeBelowRequired.selector, 0, required));
        _deposit(second);
    }

    /// @dev Two campaigns, two receivers: a deposit pays its own campaign's.
    function test_Forward_GoesToTheDepositsOwnCampaign() public {
        _requireFee();
        address otherReceiver = makeAddr("otherReceiver");
        _openCampaign(adapter, soulZap, OTHER_CAMPAIGN, CAMPAIGN_DOWN_TICKS, CAMPAIGN_UP_TICKS);
        adapter.setCampaignFee(OTHER_CAMPAIGN, FEE_BPS, otherReceiver);
        uint256 required = _required(BUY_LIQUIDITY, 0, 0);
        uint256 tokenId = _mintForSoulZap(BUY_LIQUIDITY);
        _sendFee(required);
        soulZap.deposit(adapter, address(npmMock), tokenId, OTHER_CAMPAIGN, alice);
        assertEq(usdcToken.balanceOf(otherReceiver), required, "the campaign of the deposit");
        assertEq(usdcToken.balanceOf(feeReceiver), 0, "and no other");
    }

    /// @dev A purchase too small for a bonus still owes the fee: the fee is ApeBond's, not the bonus's.
    function test_NoBonus_TheFeeIsStillAsked() public {
        _requireFee();
        uint128 small = 1e18;
        (, uint256 bonus) = _expectedBonus(small);
        assertEq(bonus, 0, "below the minimum");
        uint256 required = _required(small, 0, 0);
        uint256 tokenId = _mintForSoulZap(small);
        vm.expectRevert(abi.encodeWithSelector(ApeBondPositionAdapter.FeeBelowRequired.selector, 0, required));
        _deposit(tokenId);
        _sendFee(required);
        _deposit(tokenId);
        assertEq(usdcToken.balanceOf(feeReceiver), required, "paid");
        assertEq(escrow.totalReserved(), 0, "and no bonus");
    }

    /// @dev The fee token is the pool's OTHER token, whichever side the bonus is on.
    function test_FeeToken_IsThePoolsTokenThatIsNotTheBonusToken() public {
        for (uint256 i = 0; i < 2; ++i) {
            uint256 snap = vm.snapshotState();
            address bonus = i == 0 ? token0 : token1;
            address feeToken = i == 0 ? token1 : token0;
            BonusEscrow e = _deployBonusEscrowProxy(bonus, address(vault), address(this), address(0));
            ApeBondPositionAdapter a = new ApeBondPositionAdapter(
                address(npmMock), address(vault), address(e), address(this), apeGuardian, MIN_CLIFF, 1800
            );
            _link(vault, e, a);
            _openCampaign(a, soulZap, CAMPAIGN, CAMPAIGN_DOWN_TICKS, CAMPAIGN_UP_TICKS);
            a.setCampaignFee(CAMPAIGN, FEE_BPS, feeReceiver);

            uint256 value = PositionValue.valueAt(BUY_LIQUIDITY, CAMPAIGN_TICK_LOWER, CAMPAIGN_TICK_UPPER, 0, i == 1);
            uint256 required = value * FEE_BPS / 10_000;
            uint256 tokenId = _mintForSoulZap(BUY_LIQUIDITY);
            deal(feeToken, address(a), required);
            soulZap.deposit(a, address(npmMock), tokenId, CAMPAIGN, alice);
            assertEq(IERC20(feeToken).balanceOf(feeReceiver), required, "the other token, forwarded");
            vm.revertToState(snap);
        }
    }

    // ──────────────────────── Fuzz ─────────────────────────────

    /// @dev Three different prices: the floor is 2.5 % of the lowest of the three values.
    function testFuzz_Floor_IsTheLowestOfTheThreeValues(int24 spotSeed, int24 recentSeed) public {
        _requireFee();
        int24 recent = int24(bound(recentSeed, -200, 200));
        int24 spot = recent + int24(bound(spotSeed, -200, 200));
        poolMock.setTicks(spot, 0);
        poolMock.setRecentTick(recent, 300);
        (,, int24 longMean) = adapter.previewBonus(CAMPAIGN, BUY_LIQUIDITY);
        uint256 lowest = Math.min(
            Math.min(_valueInUsdc(BUY_LIQUIDITY, spot), _valueInUsdc(BUY_LIQUIDITY, longMean)),
            _valueInUsdc(BUY_LIQUIDITY, recent)
        );
        uint256 required = lowest * FEE_BPS / 10_000;
        // Without a bonus the share rule is not asked: this test is about the floor alone.
        ApeBondPositionAdapter.CampaignConfig memory config = _campaignConfig(CAMPAIGN_DOWN_TICKS, CAMPAIGN_UP_TICKS);
        config.bonusBps = 0;
        adapter.setCampaign(CAMPAIGN, config);
        uint256 tokenId = _mintForSoulZap(BUY_LIQUIDITY);
        vm.expectRevert(abi.encodeWithSelector(ApeBondPositionAdapter.FeeBelowRequired.selector, 0, required));
        _deposit(tokenId);
    }

    /// @dev At any two prices inside the vault's bound, for any size and any amount sent: accepted
    ///      exactly when it reaches 2.5 % of the lower value, and then forwarded whole.
    function testFuzz_Fee_AcceptedExactlyFromTheFloorOnAndForwardedWhole(
        uint128 liquiditySeed,
        int24 spotSeed,
        int24 meanSeed,
        uint256 paidSeed
    ) public {
        _requireFee();
        uint128 liquidity = uint128(bound(liquiditySeed, 1e15, 1e27));
        int24 mean = int24(bound(meanSeed, -50_000, 50_000));
        // 120 ticks, not the vault's 500: further apart the campaign band of this rung (1,200 ticks each
        // side) meets the share rule, which {ApeBondPurchaseShare} is about.
        int24 spot = mean + int24(bound(spotSeed, -120, 120));
        poolMock.setTicks(spot, mean);
        uint256 required = _required(liquidity, spot, mean);
        uint256 paid = bound(paidSeed, 0, required * 2 + 1);
        uint256 tokenId = _mintForSoulZap(liquidity);
        _sendFee(paid);

        if (paid < required) {
            vm.expectRevert(abi.encodeWithSelector(ApeBondPositionAdapter.FeeBelowRequired.selector, paid, required));
            _deposit(tokenId);
            assertEq(usdcToken.balanceOf(address(adapter)), paid, "a refusal moves nothing");
        } else {
            _deposit(tokenId);
            assertEq(usdcToken.balanceOf(feeReceiver), paid, "forwarded whole");
            assertEq(usdcToken.balanceOf(address(adapter)), 0, "nothing stays");
        }
    }

    // ──────────────────────── Helpers ──────────────────────────

    function _requireFee() internal {
        adapter.setCampaignFee(CAMPAIGN, FEE_BPS, feeReceiver);
    }

    /// @dev The router's fee step: the caller sends the fee token to the adapter.
    function _sendFee(uint256 amount) internal {
        deal(address(usdcToken), address(soulZap), amount);
        soulZap.execute(address(usdcToken), abi.encodeCall(IERC20.transfer, (address(adapter), amount)));
    }

    function _deposit(uint256 tokenId) internal {
        soulZap.deposit(adapter, address(npmMock), tokenId, CAMPAIGN, alice);
    }

    /// @dev Recomputed here: 2.5 % of the lower of the values at the two ticks, in USDC.
    function _required(uint128 liquidity, int24 spot, int24 mean) internal view returns (uint256) {
        return Math.mulDiv(Math.min(_valueInUsdc(liquidity, spot), _valueInUsdc(liquidity, mean)), FEE_BPS, 10_000);
    }

    /// @dev The value in USDC of a position on the campaign's band of the moment.
    function _valueInUsdc(uint128 liquidity, int24 tick) internal view returns (uint256) {
        (int24 lower, int24 upper,) = adapter.campaignRange(CAMPAIGN);
        return PositionValue.valueAt(liquidity, lower, upper, tick, !_assetIsToken0());
    }
}
