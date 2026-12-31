// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {ApeBondHarness} from "../utils/ApeBondHarness.sol";
import {ApeBondPositionAdapter} from "../../../contracts/lp-staking/ApeBondPositionAdapter.sol";
import {BonusEscrow} from "../../../contracts/lp-staking/BonusEscrow.sol";
import {OracleHistory} from "../../../contracts/lp-staking/libraries/OracleHistory.sol";
import {PositionValue} from "../../../contracts/lp-staking/libraries/PositionValue.sol";

/**
 * @notice The 40 % rule at the purchase (krumbgf's request of 29 Dec 2026): a deposit that gets a bonus
 *         holds at least 40 % of its value in $ASSET at the price before the trades of the current
 *         second and at the pool's 30-minute mean, and some $ASSET at the price now. The rule of
 *         `BonusEscrow` at a rebalance, with its constants and its error.
 *
 *  The campaign band of the local rung is 1,200 ticks each side of spot, so a price a few hundred ticks
 *  HIGHER than the band's centre leaves a position under 40 %. `_tk(x)` is an $ASSET price `x` ticks up
 *  in either token order. {MockUniswapV3Pool-setRecentTick} holds a price for 300 s, which fills the
 *  vault's own window and leaves 1,500 s of the thirty minutes at the price before it.
 */
contract ApeBondPurchaseShareTest is ApeBondHarness {
    uint256 internal constant LEAST = 4_000;

    function setUp() public {
        _deployApeBond();
        vm.warp(1_000_000);
    }

    // ──────────────────────── The rule ─────────────────────────

    function test_Constants_AreTheEscrows() public view {
        assertEq(uint256(adapter.SHARE_WINDOW()), uint256(escrow.VALUATION_WINDOW()), "the same 30 minutes");
        assertEq(adapter.MIN_SHARE_BPS(), escrow.MIN_SHARE_BPS(), "the same 40 %");
        assertEq(
            ApeBondPositionAdapter.BonusTokenShareTooLow.selector,
            BonusEscrow.BonusTokenShareTooLow.selector,
            "the same error"
        );
    }

    function test_CalmMarket_Passes() public {
        uint256 tokenId = _buy(alice, BUY_LIQUIDITY);
        assertTrue(escrow.isActive(tokenId), "with its bonus");
    }

    /// @dev krumbgf's purchase-side case in miniature: the price is held down for the five minutes the
    ///      vault's own check looks at, and the band is placed around it. At the 30-minute mean the
    ///      position is mostly USDC.
    function test_AtTheMean_APriceHeldDownForFiveMinutesIsRefused() public {
        _hold(-1_200);
        int24 mean = _mean();
        uint256 share = _share(mean);
        assertLt(share, LEAST, "the case is under the line");
        _refused(share, true);
    }

    /// @dev The same position is accepted once the price has stood long enough for the mean to follow.
    function test_AtTheMean_ThePurchasePassesOnceTheMeanHasCaughtUp() public {
        _hold(-1_200);
        _refused(_share(_mean()), true);
        poolMock.setRecentTick(_tk(-1_200), 1_500);
        assertGe(_share(_mean()), LEAST, "the mean has followed");
        assertTrue(escrow.isActive(_buy(alice, BUY_LIQUIDITY)), "accepted");
    }

    /// @dev After a rise the mean stands under the price: more $ASSET there, so nothing waits.
    function test_AtTheMean_ARiseNeverWaits() public {
        _hold(1_200);
        assertGt(_share(_mean()), LEAST, "more $ASSET at a lower price");
        assertTrue(escrow.isActive(_buy(alice, BUY_LIQUIDITY)), "accepted");
    }

    /// @dev The price before this second's trades: a push down inside the transaction places the band
    ///      around the pushed price, and where the pool stood the position is mostly USDC.
    function test_AtThePriceBeforeThisSecond_APushInTheSameSecondIsRefused() public {
        poolMock.setTicks(_tk(-450), 0);
        poolMock.setOpeningTick(_tk(0));
        uint256 share = _share(_tk(0));
        assertLt(share, LEAST, "the case is under the line");
        _refused(share, false);
    }

    /// @dev That price is asked first, so "another range" comes before "wait", as in the escrow.
    function test_BothPricesTooHigh_TheOneBeforeThisSecondAnswers() public {
        _hold(-1_200);
        poolMock.setOpeningTick(_tk(0));
        _refused(_share(_tk(0)), false);
    }

    /// @dev The route's own swap lifts the price, and the band with it. Where the pool stood before the
    ///      swap the position holds MORE $ASSET: a purchase never meets the rule through its own swap.
    function test_AtThePriceBeforeThisSecond_ThePurchasesOwnSwapDoesNotCount() public {
        poolMock.setTicks(_tk(450), 0);
        poolMock.setOpeningTick(_tk(0));
        assertGt(_share(_tk(0)), 6_000, "more $ASSET at the price before the swap");
        assertTrue(escrow.isActive(_buy(alice, BUY_LIQUIDITY)), "accepted");
    }

    /// @dev The price now: a band narrower than its own tolerance lets an NFT lie wholly under the price.
    ///      Judged a second ago and at the mean it is all $ASSET; now it holds none.
    function test_AtThePriceNow_APositionWithNoAssetAtAllIsRefused() public {
        adapter.setCampaign(CAMPAIGN, _campaignConfig(1, 1)); // band [-60, 60] around spot, tolerance 120
        poolMock.setTicks(_tk(0), _tk(-200));
        poolMock.setOpeningTick(_tk(-200));
        (int24 lower, int24 upper) = _band(-180, -60); // wholly under the $ASSET price of the moment
        uint256 tokenId = _mintOn(lower, upper);
        vm.expectRevert(abi.encodeWithSelector(ApeBondPositionAdapter.BonusTokenShareTooLow.selector, 0, LEAST, false));
        soulZap.deposit(adapter, address(npmMock), tokenId, CAMPAIGN, alice);

        // The same range with the pool where it stood a second ago: all $ASSET, accepted.
        poolMock.setTicks(_tk(-200), _tk(-200));
        soulZap.deposit(adapter, address(npmMock), tokenId, CAMPAIGN, alice);
        assertTrue(escrow.isActive(tokenId), "accepted");
    }

    // ──────────────────────── Around the rule ──────────────────

    /// @dev No bonus, no rule: below the campaign's minimum, and at a zero rate.
    function test_WithoutABonusTheRuleIsNotAsked() public {
        _hold(-1_200);
        assertLt(_share(_mean()), LEAST, "under the line");
        uint256 small = _buy(alice, 1e18);
        assertEq(vault.stakerOf(small), alice, "below the minimum: staked");

        ApeBondPositionAdapter.CampaignConfig memory config = _campaignConfig(CAMPAIGN_DOWN_TICKS, CAMPAIGN_UP_TICKS);
        config.bonusBps = 0;
        adapter.setCampaign(CAMPAIGN, config);
        assertEq(vault.stakerOf(_buy(alice, BUY_LIQUIDITY)), alice, "a zero rate: staked");
        assertEq(escrow.totalReserved(), 0, "and no bonus for either");
    }

    /// @dev A refused purchase reverts as a whole: the NFT, the fee, the escrow and the vault.
    function test_ARefusalUnwindsTheFeeToo() public {
        address receiver = makeAddr("feeReceiver");
        adapter.setCampaignFee(CAMPAIGN, 250, receiver);
        _hold(-1_200);
        uint256 tokenId = _mintForSoulZap(BUY_LIQUIDITY);
        uint256 sent = 1e30; // far above the floor
        deal(address(usdcToken), address(adapter), sent);
        uint256 share = _share(_mean());
        vm.expectRevert(
            abi.encodeWithSelector(ApeBondPositionAdapter.BonusTokenShareTooLow.selector, share, LEAST, true)
        );
        soulZap.deposit(adapter, address(npmMock), tokenId, CAMPAIGN, alice);
        assertEq(usdcToken.balanceOf(receiver), 0, "no fee was taken");
        assertEq(npmMock.ownerOf(tokenId), address(soulZap), "the NFT is the caller's");
        assertEq(escrow.totalReserved(), 0, "no bonus");
    }

    /// @dev The mean is the pool's 30 minutes whatever the owner makes of the valuation window.
    function test_AShorterValuationWindowDoesNotWeakenTheRule() public {
        adapter.setValuationWindow(300);
        _hold(-1_200);
        (,, int24 valuedAt) = adapter.previewBonus(CAMPAIGN, BUY_LIQUIDITY);
        assertEq(valuedAt, _tk(-1_200), "the bonus is valued at the held price");
        _refused(_share(_mean()), true);
    }

    /// @dev The two previews are quotes: neither the share nor the fee is in them.
    function test_ThePreviewsStayQuotes() public {
        _hold(-1_200);
        (, uint256 bonus,) = adapter.previewBonus(CAMPAIGN, BUY_LIQUIDITY);
        assertGt(bonus, MIN_BONUS, "a quote, although the deposit would be refused");
        _refused(_share(_mean()), true);
    }

    /// @dev The pool must hold the 30 minutes even when the valuation window needs less.
    function test_Constructor_ThePoolMustServeTheShareWindow() public {
        poolMock.setObservationCardinality(1800);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.CardinalityTooLow.selector, uint16(1800), uint256(1801)));
        _adapterWithWindow300();
        poolMock.setObservationCardinality(1801);
        poolMock.setHistorySeconds(1799);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.HistoryTooShort.selector, uint32(1800)));
        _adapterWithWindow300();
        poolMock.setHistorySeconds(1800);
        _adapterWithWindow300();
    }

    // ──────────────────────── Fuzz ─────────────────────────────

    /// @dev Any three prices the vault's own check lets through: refused, or at least 40 % at both.
    function testFuzz_RefusedOrAtLeastFortyPercentAtBothPrices(int24 heldSeed, int24 spotSeed, int24 openingSeed)
        public
    {
        int24 held = int24(bound(heldSeed, -3_000, 3_000));
        poolMock.setRecentTick(held, 300);
        poolMock.setCurrentTick(held + int24(bound(spotSeed, -500, 500)));
        int24 opening = held + int24(bound(openingSeed, -1_500, 1_500));
        poolMock.setOpeningTick(opening);

        uint256 atOpening = _share(opening);
        uint256 atMean = _share(_mean());
        uint256 tokenId = _mintForSoulZap(BUY_LIQUIDITY);
        if (atOpening < LEAST || atMean < LEAST) {
            bool mean = atOpening >= LEAST;
            vm.expectRevert(
                abi.encodeWithSelector(
                    ApeBondPositionAdapter.BonusTokenShareTooLow.selector, mean ? atMean : atOpening, LEAST, mean
                )
            );
        }
        soulZap.deposit(adapter, address(npmMock), tokenId, CAMPAIGN, alice);
        assertEq(escrow.isActive(tokenId), atOpening >= LEAST && atMean >= LEAST, "a bonus exactly when both hold");
    }

    // ──────────────────────── Helpers ──────────────────────────

    /// @dev The $ASSET price stood `ticks` away from zero for the last 300 s, spot included.
    function _hold(int24 ticks) internal {
        poolMock.setTicks(_tk(ticks), 0);
        poolMock.setRecentTick(_tk(ticks), 300);
    }

    function _mean() internal view returns (int24) {
        return OracleHistory.meanTick(vault.pool(), 1800);
    }

    /// @dev The $ASSET share, in basis points, of a position on the campaign's band of the moment.
    function _share(int24 tick) internal view returns (uint256) {
        (int24 lower, int24 upper,) = adapter.campaignRange(CAMPAIGN);
        (uint256 value, uint256 held) = PositionValue.partsAt(BUY_LIQUIDITY, lower, upper, tick, _assetIsToken0());
        return held * 10_000 / value;
    }

    function _refused(uint256 share, bool atMean) internal {
        uint256 tokenId = _mintForSoulZap(BUY_LIQUIDITY);
        vm.expectRevert(
            abi.encodeWithSelector(ApeBondPositionAdapter.BonusTokenShareTooLow.selector, share, LEAST, atMean)
        );
        soulZap.deposit(adapter, address(npmMock), tokenId, CAMPAIGN, alice);
        assertEq(npmMock.ownerOf(tokenId), address(soulZap), "unwound");
    }

    function _mintOn(int24 lower, int24 upper) internal returns (uint256) {
        (uint256 p0, uint256 p1) = _pair(P_ASSET, P_USDC);
        return _createPositionOn(address(soulZap), token0, token1, FEE, lower, upper, BUY_LIQUIDITY, p0, p1);
    }

    function _adapterWithWindow300() internal returns (ApeBondPositionAdapter) {
        return new ApeBondPositionAdapter(
            address(npmMock), address(vault), address(escrow), address(this), apeGuardian, MIN_CLIFF, 300
        );
    }
}
