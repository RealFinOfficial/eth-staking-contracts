const ethers = require("ethers");

// The one read of a campaign's fee setting on an `ApeBondPositionAdapter`, shared by lib/apebond.js,
// deploy-apebond.js and lp-timelock.js. An adapter deployed before the fee (the one live on C-Chain since
// the launch, for example) has no `campaignFees` getter, and that is an ANSWER: null. A read that fails
// for any other reason, an endpoint that is down for example, is thrown and never taken for "no fee".

const FEE_ABI = ["function campaignFees(bytes32 campaignId) view returns (uint16 feeBps, address feeReceiver)"];

/** What the scripts print where an adapter from before the fee has no value to show. */
const NO_FEE_GETTER = "no campaignFees() on this adapter";

/** True when `error` says that the CONTRACT did not answer: a revert, or no data. */
function isUnanswered(error) {
  // Hardhat's provider reports a revert by its message only.
  return ["CALL_EXCEPTION", "BAD_DATA"].includes(error.code) || /revert/i.test(error.message);
}

/** `read()`, or `fallback` when the contract at `address` has code and does not answer it. */
async function answerOr(provider, address, read, fallback) {
  try {
    return await read();
  } catch (error) {
    if (isUnanswered(error) && (await provider.getCode(address)) !== "0x") return fallback;
    throw error;
  }
}

/** The campaign's fee on chain, `{ feeBps, feeReceiver }`, or null when the adapter has no such getter. */
async function readCampaignFeeOnChain(provider, adapterAddress, campaignId) {
  const adapter = new ethers.Contract(adapterAddress, FEE_ABI, provider);
  const fee = await answerOr(provider, adapterAddress, () => adapter.campaignFees(campaignId), null);
  return fee === null ? null : { feeBps: Number(fee.feeBps), feeReceiver: fee.feeReceiver };
}

module.exports = { NO_FEE_GETTER, answerOr, readCampaignFeeOnChain };
