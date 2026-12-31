// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {console} from "forge-std/console.sol";

import {ApeBondHarness} from "../utils/ApeBondHarness.sol";
import {LPStakingVault} from "../../../contracts/lp-staking/LPStakingVault.sol";
import {BonusEscrow} from "../../../contracts/lp-staking/BonusEscrow.sol";
import {ApeBondPositionAdapter} from "../../../contracts/lp-staking/ApeBondPositionAdapter.sol";
import {OracleHistory} from "../../../contracts/lp-staking/libraries/OracleHistory.sol";
import {PositionValue} from "../../../contracts/lp-staking/libraries/PositionValue.sol";
import {MockPositionManager} from "../../../contracts/lp-staking/mocks/MockPositionManager.sol";
import {MockSoulZapCaller} from "../../../contracts/lp-staking/mocks/MockSoulZapCaller.sol";
import {MockUniswapV3Pool} from "../../../contracts/lp-staking/mocks/MockUniswapV3Pool.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/**
 * @notice Bounded actor at the purchase side of the ApeBond route: prices that move, are held and are
 *         pushed inside the second, purchases of any size with a fee anywhere from nothing to twice what is
 *         asked, and fee tokens that arrive on their own. It checks each step around the step.
 */
contract ApeBondPurchaseHandler is Test {
    ApeBondPositionAdapter internal immutable adapter;
    BonusEscrow internal immutable escrow;
    LPStakingVault internal immutable vault;
    MockPositionManager internal immutable npm;
    MockSoulZapCaller internal immutable soulZap;
    MockUniswapV3Pool internal immutable pool;
    IERC20 internal immutable feeToken;
    address internal immutable receiver;
    bytes32 internal immutable campaignId;

    uint256 internal constant FEE_BPS = 250;
    uint256 internal constant LEAST = 4_000;

    /// @notice Everything that was ever sent to the adapter in the fee token.
    uint256 public sent;
    uint256 public accepted;
    uint256 public withBonus;
    uint256 public refusedForFee;
    uint256 public refusedForShare;

    uint256 public feeViolations;
    uint256 public shareViolations;
    uint256 public changedByARefusal;
    uint256 public wrongRefusals;

    constructor(
        ApeBondPositionAdapter adapter_,
        MockPositionManager npm_,
        MockSoulZapCaller soulZap_,
        MockUniswapV3Pool pool_,
        IERC20 feeToken_,
        address receiver_,
        bytes32 campaignId_
    ) {
        adapter = adapter_;
        escrow = BonusEscrow(address(adapter_.escrow()));
        vault = LPStakingVault(address(adapter_.vault()));
        npm = npm_;
        soulZap = soulZap_;
        pool = pool_;
        feeToken = feeToken_;
        receiver = receiver_;
        campaignId = campaignId_;
    }

    /// @notice The market: a long mean, a price held for the vault's window, a spot inside its bound, and a
    ///         price the pool may have stood at before the trades of this second.
    function moveMarket(int24 meanSeed, int24 heldSeed, int24 spotSeed, int24 openingSeed) external {
        int24 mean = int24(bound(meanSeed, -20_000, 20_000));
        int24 held = mean + int24(bound(heldSeed, -900, 900));
        int24 spot = held + int24(bound(spotSeed, -499, 499));
        pool.setTicks(spot, mean);
        pool.setRecentTick(held, 300);
        if (openingSeed % 2 == 0) pool.followSpot();
        else pool.setOpeningTick(spot + int24(bound(openingSeed, -400, 400)));
    }

    /// @notice Somebody sends fee tokens to the adapter outside any deposit.
    function stray(uint256 amount) external {
        _send(bound(amount, 0, 1e18));
    }

    function buy(uint256 liquiditySeed, uint256 feeSeed) external {
        (int24 lower, int24 upper,) = adapter.campaignRange(campaignId);
        uint128 liquidity = uint128(bound(liquiditySeed, 1e18, 1e23));
        uint256 tokenId =
            npm.mintFake(address(soulZap), adapter.token0(), adapter.token1(), 3000, lower, upper, liquidity, 0, 0);
        uint256 asked = _asked(liquidity, lower, upper);
        _send(bound(feeSeed, 0, asked * 2));

        uint256 holds = feeToken.balanceOf(address(adapter));
        uint256 received = feeToken.balanceOf(receiver);
        uint256 reserved = escrow.totalReserved();
        try soulZap.deposit(adapter, address(npm), tokenId, campaignId, address(this)) {
            ++accepted;
            // At least 2.5 % of the lowest value, all of the balance, nothing left.
            if (
                holds < asked || feeToken.balanceOf(receiver) != received + holds
                    || feeToken.balanceOf(address(adapter)) != 0
            ) ++feeViolations;
            if (escrow.isActive(tokenId)) {
                ++withBonus;
                if (!_shareHolds(liquidity, lower, upper)) ++shareViolations;
            }
        } catch (bytes memory err) {
            if (bytes4(err) == ApeBondPositionAdapter.FeeBelowRequired.selector) {
                ++refusedForFee;
                if (holds >= asked) ++wrongRefusals;
            } else if (bytes4(err) == ApeBondPositionAdapter.BonusTokenShareTooLow.selector) {
                ++refusedForShare;
                if (_shareHolds(liquidity, lower, upper)) ++wrongRefusals;
            } else {
                ++wrongRefusals;
            }
            if (
                feeToken.balanceOf(address(adapter)) != holds || feeToken.balanceOf(receiver) != received
                    || escrow.totalReserved() != reserved || npm.ownerOf(tokenId) != address(soulZap)
            ) ++changedByARefusal;
        }
    }

    function _send(uint256 amount) internal {
        deal(address(feeToken), address(soulZap), amount);
        soulZap.execute(address(feeToken), abi.encodeCall(IERC20.transfer, (address(adapter), amount)));
        sent += amount;
    }

    function _asked(uint128 liquidity, int24 lower, int24 upper) internal view returns (uint256) {
        bool inToken0 = !adapter.bonusIsToken0();
        (int24 spot, int24 vaultMean,,) = vault.previewTwap();
        int24 mean = OracleHistory.meanTick(vault.pool(), 1800);
        uint256 a = PositionValue.valueAt(liquidity, lower, upper, spot, inToken0);
        uint256 b = PositionValue.valueAt(liquidity, lower, upper, vaultMean, inToken0);
        uint256 c = PositionValue.valueAt(liquidity, lower, upper, mean, inToken0);
        return Math.min(a, Math.min(b, c)) * FEE_BPS / 10_000;
    }

    /// @dev 40 % $ASSET before this second's trades and at the 30-minute mean (some of it now is implied by
    ///      a band wider than its tolerance).
    function _shareHolds(uint128 liquidity, int24 lower, int24 upper) internal view returns (bool) {
        (int24 mean, int24 opening) = OracleHistory.meanAndOpeningTick(vault.pool(), 1800);
        return _shareAt(liquidity, lower, upper, opening) >= LEAST && _shareAt(liquidity, lower, upper, mean) >= LEAST;
    }

    function _shareAt(uint128 liquidity, int24 lower, int24 upper, int24 tick) internal view returns (uint256) {
        (uint256 value, uint256 held) = PositionValue.partsAt(liquidity, lower, upper, tick, adapter.bonusIsToken0());
        return held * 10_000 / value;
    }
}

/**
 * @notice The two promises of the purchase, over any order of prices, purchases and stray transfers:
 *
 *    P1 whoever gets a position staked through the adapter has brought at least 2.5 % of its lowest value,
 *       and everything the adapter held went to the campaign's receiver; the adapter holds fee tokens
 *       only between a stray transfer (or a refused purchase's fee) and the next deposit.
 *    P2 whoever gets a bonus holds 40 % of the position in $ASSET at both prices of the rule.
 *    P3 a refused purchase changes nothing, and is refused for one of these two reasons only.
 */
contract ApeBondPurchaseInvariantsTest is ApeBondHarness {
    ApeBondPurchaseHandler internal handler;
    address internal receiver;

    function setUp() public {
        _deployApeBond();
        receiver = makeAddr("feeReceiver");
        adapter.setCampaignFee(CAMPAIGN, 250, receiver);
        handler = new ApeBondPurchaseHandler(
            adapter, npmMock, soulZap, poolMock, IERC20(address(usdcToken)), receiver, CAMPAIGN
        );
        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = ApeBondPurchaseHandler.buy.selector;
        selectors[1] = ApeBondPurchaseHandler.buy.selector; // purchases are the hot path, x2
        selectors[2] = ApeBondPurchaseHandler.moveMarket.selector;
        selectors[3] = ApeBondPurchaseHandler.stray.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    function invariant_P1_NoStakeWithoutTheFee() public view {
        assertEq(handler.feeViolations(), 0, "P1: a deposit brought too little, or the adapter kept some");
        assertEq(
            usdcToken.balanceOf(receiver) + usdcToken.balanceOf(address(adapter)),
            handler.sent(),
            "P1: every unit sent is with the receiver or waits for the next deposit"
        );
    }

    function invariant_P2_NoBonusUnderFortyPercent() public view {
        assertEq(handler.shareViolations(), 0, "P2: a bonus on a position under 40 % in $ASSET");
    }

    function invariant_P3_ARefusalChangesNothingAndHasItsReason() public view {
        assertEq(handler.changedByARefusal(), 0, "P3: a refused purchase changed something");
        assertEq(handler.wrongRefusals(), 0, "P3: refused without a reason");
    }

    function afterInvariant() public view {
        console.log("accepted, with a bonus", handler.accepted(), handler.withBonus());
        console.log("refused for the fee, for the share", handler.refusedForFee(), handler.refusedForShare());
    }
}
