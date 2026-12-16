const { expect } = require("chai");
const { ethers } = require("hardhat");
const { time } = require("@nomicfoundation/hardhat-network-helpers");

// EtherfuseAdapter sits under a real MultichainAdapter. Etherfuse fills are simulated by sending (minting) tokens to the adapter.
// Three 6-decimal tokens (product asset, settlement USDC, bond) and a 1:1 converter dedicated to the adapter.
const U = (n) => BigInt(Math.round(n * 1e6));
const PRICE = ethers.parseUnits("0.05", 18); // 1 bond = 0.05 USDC -> 1 USDC = 20 bonds
const ID = (n) => ethers.zeroPadValue(ethers.toBeHex(n), 16);
const BUY = 1, SELL = 2, TO_USDC = 0, TO_ASSET = 1;

async function setup({ single = false } = {}) {
  const [owner, trader, keeper, stranger, deposit] = await ethers.getSigners();
  const token = async () => {
    const t = await (await ethers.getContractFactory("MockERC20")).deploy();
    await t.setDecimals(6);
    return t;
  };
  const cash = await token(), bond = await token();
  const usdc = single ? cash : await token();
  async function proxied(name, args) {
    const F = await ethers.getContractFactory(name);
    const proxy = await (await ethers.getContractFactory("Proxy1967")).deploy(owner.address);
    await proxy.upgradeToAndCall(await (await F.deploy()).getAddress(), F.interface.encodeFunctionData("initialize", args));
    return F.attach(await proxy.getAddress());
  }
  const [C, S, B] = [await cash.getAddress(), await usdc.getAddress(), await bond.getAddress()];
  const conv = single ? null : await proxied("PairedUsdcConverter", [owner.address, C, S]);
  const ad = await proxied("EtherfuseAdapter", [C, S, B, single ? ethers.ZeroAddress : await conv.getAddress(), U(10_000), U(400_000), PRICE, 300, 10000]);
  // Open the limits wide: unset (0) limits block orders and trader price updates. Tests set narrow limits themselves.
  await ad.setConfig(U(10_000), U(400_000), 0, 1, 300, 10000);
  await ad.setLossCap(U(1_000_000));
  await ad.setPriceBounds(1, PRICE * 2n - 1n); // middle = PRICE, so orders placed at the initial price book no price-gap loss
  const mc = await proxied("MultichainAdapter", [C, 84532n, owner.address]); // owner acts as the spoke Manager
  const A = await ad.getAddress(), M = await mc.getAddress();
  await ad.setController(M);
  await ad.setTrader(trader.address, true);
  await ad.setKeeper(keeper.address, true);
  await mc.syncAllocation(1, [A], [10000]);
  if (conv) {
    await conv.setAdapter(A);
    await usdc.mint(await conv.getAddress(), U(1_000_000)); // plenty of settlement USDC
  }
  await cash.mint(owner.address, U(1_000_000));
  await cash.approve(M, ethers.MaxUint256);
  // Simulated Etherfuse fills: a buy brings bonds, a sell brings settlement USDC to the adapter (20bp fee)
  const fillBuy = (usd) => bond.mint(A, (usd * 20n * 998n) / 1000n);
  const fillSell = (bonds) => usdc.mint(A, ((bonds / 20n) * 998n) / 1000n);
  return { owner, trader, keeper, stranger, deposit, cash, usdc, bond, conv, ad, mc, A, M, fillBuy, fillSell };
}

describe("EtherfuseAdapter under MultichainAdapter", () => {
  it("supply → convert → buy → settle, then withdraw with a ticket → sell → settle → convert → paid", async () => {
    const s = await setup();
    const { ad, mc, trader, deposit, cash, usdc, bond, owner } = s;
    await mc.supplyAll(U(1000), ethers.ZeroHash);
    expect(await ad.cashBooked()).to.equal(U(1000));
    expect(await ad.totalAssets()).to.equal(U(1000));

    await ad.connect(trader).convert(TO_USDC, U(1000), U(1000));
    expect([await ad.cashBooked(), await ad.usdcBooked()]).to.deep.equal([0n, U(1000)]);
    await ad.connect(trader).fundOrder(ID(1), BUY, U(1000), deposit.address);
    expect(await usdc.balanceOf(deposit.address)).to.equal(U(1000));
    expect(await ad.totalAssets()).to.equal(U(1000)); // an in-flight order counts at face value
    await s.fillBuy(U(1000));
    await ad.connect(trader).settleOrder();
    expect(await ad.bondsBooked()).to.equal(U(19_960));
    expect(await ad.totalAssets()).to.equal(U(998)); // drops by the 20bp buy fee

    // withdraw 500: no cash, so all of it becomes a ticket
    let b = await cash.balanceOf(owner.address);
    await mc.withdrawPayout(U(500), ethers.ZeroHash);
    expect((await cash.balanceOf(owner.address)) - b).to.equal(0n);
    expect(await mc.pendingWithdrawTicketCount()).to.equal(1n);
    expect(await ad.owed()).to.equal(U(500));
    expect(await ad.isReady(1)).to.equal(false);
    expect(await ad.totalAssets()).to.equal(U(998)); // ticket amounts stay in the valuation

    // trader: sell the missing 500 × 1.01 / price
    await ad.connect(trader).fundOrder(ID(2), SELL, U(10_100), deposit.address);
    expect(await bond.balanceOf(deposit.address)).to.equal(U(10_100));
    await s.fillSell(U(10_100));
    await ad.connect(trader).settleOrder();
    expect(await ad.isReady(1)).to.equal(false); // settlement USDC cannot pay a ticket
    await ad.connect(trader).convert(TO_ASSET, await ad.usdcBooked(), await ad.usdcBooked());
    expect(await ad.isReady(1)).to.equal(true);

    b = await cash.balanceOf(owner.address);
    await mc.receiveReady(1);
    expect((await cash.balanceOf(owner.address)) - b).to.equal(U(500));
    expect([await mc.pendingWithdrawTicketCount(), await ad.owed(), await mc.payoutOwed()]).to.deep.equal([0n, 0n, 0n]);

    // sum of the per-asset breakdown = totalAssets
    const pos = await ad.assetPositions();
    expect(pos.length).to.equal(3);
    expect(pos.reduce((x, p) => x + p.usdValue, 0n)).to.equal(await ad.totalAssets());
    expect(pos[2].priceUsd).to.equal(PRICE);
  });

  it("pays free cash now and tickets only the rest; tickets become ready in the order they were made", async () => {
    const { ad, mc, trader, deposit, cash, owner, fillBuy } = await setup();
    await mc.supplyAll(U(1000), ethers.ZeroHash);
    await ad.connect(trader).convert(TO_USDC, U(600), U(600));
    await ad.connect(trader).fundOrder(ID(1), BUY, U(600), deposit.address);
    await fillBuy(U(600));
    await ad.connect(trader).settleOrder(); // cash 400 and bonds worth 598.8

    let b = await cash.balanceOf(owner.address);
    await mc.withdrawPayout(U(500), ethers.ZeroHash); // 400 now + ticket 100
    expect((await cash.balanceOf(owner.address)) - b).to.equal(U(400));
    await mc.withdrawPayout(U(200), ethers.ZeroHash); // ticket 200
    expect(await ad.pendingWithdraws()).to.deep.equal([1n, 2n]);
    expect(await ad.freeCash()).to.equal(0n);

    // new supply 250: covers only the first ticket (100). Ticket amounts cannot be used to prepare a buy
    await mc.supplyAll(U(250), ethers.ZeroHash);
    expect([await ad.isReady(1), await ad.isReady(2), await ad.isReady(9)]).to.deep.equal([true, false, false]);
    expect(await ad.freeCash()).to.equal(0n);
    await expect(ad.connect(trader).convert(TO_USDC, 1n, 1n)).to.be.revertedWithCustomError(ad, "NotEnoughBooked");
    b = await cash.balanceOf(owner.address);
    await mc.receiveReady(1);
    expect((await cash.balanceOf(owner.address)) - b).to.equal(U(100));
    expect(await ad.pendingWithdraws()).to.deep.equal([2n]);
    await expect(ad.claim(2)).to.be.revertedWithCustomError(ad, "NotController");
  });

  it("delivery-path calls never revert: full ticket list answers SYNC, a broken or dead feed falls back to the stored price", async () => {
    const { ad, mc, trader, deposit, cash, owner, fillBuy } = await setup();
    await mc.supplyAll(U(5000), ethers.ZeroHash);
    await ad.connect(trader).convert(TO_USDC, U(5000), U(5000));
    await ad.connect(trader).fundOrder(ID(1), BUY, U(5000), deposit.address);
    await fillBuy(U(5000));
    await ad.connect(trader).settleOrder();

    expect(await ad.MAX_TICKETS()).to.equal(await mc.MAX_OPEN_TICKETS());
    for (let i = 0; i < 32; i++) await mc.withdrawPayout(U(10), ethers.ZeroHash);
    expect([await ad.ticketCount(), await mc.openTicketsOf(await ad.getAddress())]).to.deep.equal([32n, 32n]);
    // 33rd: succeeds without a new ticket, and MultichainAdapter remembers the unpaid part
    await mc.supplyAll(U(7), ethers.ZeroHash); // no free cash (ticket amounts); the 7 goes to the tickets
    const b = await cash.balanceOf(owner.address);
    await mc.withdrawPayout(U(10), ethers.ZeroHash);
    expect(await ad.ticketCount()).to.equal(32n);
    expect((await cash.balanceOf(owner.address)) - b).to.equal(0n);
    expect(await mc.payoutOwed()).to.equal(U(10));

    // feed: a contract without latestRoundData (call fails) -> valued at the stored price, price age "unreadable"
    const before = await ad.totalAssets();
    await ad.setPriceFeed(await cash.getAddress(), 3600);
    expect(await ad.totalAssets()).to.equal(before);
    expect(await ad.priceAge()).to.equal(ethers.MaxUint256);
    await expect(ad.connect(trader).setPrice(PRICE)).to.be.revertedWithCustomError(ad, "FeedSet");
    await mc.withdrawPayout(U(1), ethers.ZeroHash); // the withdraw instruction goes through even with a dead feed
    await mc.supplyAll(U(1), ethers.ZeroHash);
  });

  it("values by the books: tokens sent in while no order is open change nothing, and the owner can sweep them", async () => {
    const { ad, mc, trader, stranger, deposit, cash, usdc, bond, A, fillBuy } = await setup();
    await mc.supplyAll(U(1000), ethers.ZeroHash);
    const [ta, free, mcFree] = [await ad.totalAssets(), await ad.freeCash(), await mc.freeAssets()];
    await cash.mint(A, U(50));
    await usdc.mint(A, U(60));
    await bond.mint(A, U(7000));
    expect([await ad.totalAssets(), await ad.freeCash(), await mc.freeAssets()]).to.deep.equal([ta, free, mcFree]);
    await expect(ad.connect(trader).settleOrder()).to.be.revertedWithCustomError(ad, "NoOrder");
    await expect(ad.connect(trader).sweep(await bond.getAddress(), stranger.address)).to.be.revertedWithCustomError(ad, "NotOwner");
    for (const t of [cash, usdc, bond]) await ad.sweep(await t.getAddress(), stranger.address);
    expect([await cash.balanceOf(stranger.address), await usdc.balanceOf(stranger.address), await bond.balanceOf(stranger.address)]).to.deep.equal([U(50), U(60), U(7000)]);
    expect(await ad.totalAssets()).to.equal(ta);

    // with an open order the balance may be its fill, so it cannot be taken out
    await ad.connect(trader).convert(TO_USDC, U(100), U(100));
    await ad.connect(trader).fundOrder(ID(1), BUY, U(100), deposit.address);
    await fillBuy(U(100));
    await expect(ad.sweep(await bond.getAddress(), stranger.address)).to.be.revertedWithCustomError(ad, "OrderOpen");
  });

  it("an open order is worth at least what was sent: dust sent in cannot lower the value or close the order", async () => {
    const { ad, mc, trader, keeper, stranger, deposit, bond, A, fillBuy } = await setup();
    await ad.setConfig(U(10_000), U(400_000), 0, 9700, 300, 10000); // settling needs an arrival of at least 97% of the expected amount
    await mc.supplyAll(U(1000), ethers.ZeroHash);
    await ad.connect(trader).convert(TO_USDC, U(1000), U(1000));
    await ad.connect(trader).fundOrder(ID(1), BUY, U(1000), deposit.address);
    expect(await ad.totalAssets()).to.equal(U(1000));

    await bond.mint(A, 1n); // someone sends 1 bond base unit
    expect(await ad.totalAssets()).to.equal(U(1000)); // valuation unchanged
    for (const who of [trader, keeper]) await expect(ad.connect(who).settleOrder()).to.be.revertedWithCustomError(ad, "ArrivalShort");
    await expect(ad.connect(stranger).settleOrder()).to.be.revertedWithCustomError(ad, "NotKeeper");
    await expect(ad.connect(trader).fundOrder(ID(2), BUY, 1n, deposit.address)).to.be.revertedWithCustomError(ad, "OrderOpen");

    await fillBuy(U(1000)); // the real fill (99.8% of expected)
    await ad.connect(keeper).settleOrder(); // the keeper can settle too
    expect(await ad.bondsBooked()).to.equal(U(19_960) + 1n);
    expect((await ad.order()).side).to.equal(0n);
  });

  it("a refunded order settles, a lost order only the owner can abandon (it leaves the value)", async () => {
    const { ad, mc, trader, deposit, usdc, A } = await setup();
    await ad.setConfig(U(10_000), U(400_000), 0, 9700, 300, 10000);
    await mc.supplyAll(U(1000), ethers.ZeroHash);
    await ad.connect(trader).convert(TO_USDC, U(1000), U(1000));
    await ad.connect(trader).fundOrder(ID(1), BUY, U(400), deposit.address);
    await usdc.mint(A, U(400)); // refund: the USDC sent comes back as is
    await ad.connect(trader).settleOrder();
    expect(await ad.usdcBooked()).to.equal(U(1000));

    await ad.connect(trader).fundOrder(ID(2), BUY, U(400), deposit.address);
    await expect(ad.connect(trader).abandonOrder()).to.be.revertedWithCustomError(ad, "NotOwner");
    await ad.abandonOrder(); // nothing arrived
    expect(await ad.totalAssets()).to.equal(U(600));
    await expect(ad.abandonOrder()).to.be.revertedWithCustomError(ad, "NoOrder");
  });

  it("when nothing is left to sell, the first ticket pays what cash there is and closes; the shortfall goes back to MultichainAdapter", async () => {
    const { ad, mc, trader, deposit, cash, owner, fillBuy, fillSell } = await setup();
    await mc.supplyAll(U(1000), ethers.ZeroHash);
    await ad.connect(trader).convert(TO_USDC, U(1000), U(1000));
    await ad.connect(trader).fundOrder(ID(1), BUY, U(1000), deposit.address);
    await fillBuy(U(1000));
    await ad.connect(trader).settleOrder(); // valuation 998

    await mc.withdrawPayout(U(998), ethers.ZeroHash); // withdraw everything -> ticket 998
    expect(await ad.owed()).to.equal(U(998));
    await ad.connect(trader).fundOrder(ID(2), SELL, U(19_960), deposit.address); // sell all the bonds
    await fillSell(U(19_960)); // 998 × 0.998 = 996.004 arrives
    await ad.connect(trader).settleOrder();
    expect(await ad.isReady(1)).to.equal(false); // still held as settlement USDC
    await ad.connect(trader).convert(TO_ASSET, await ad.usdcBooked(), await ad.usdcBooked());
    expect(await ad.cashBooked()).to.equal(U(996.004));
    expect(await ad.isReady(1)).to.equal(true); // nothing left to sell

    const b = await cash.balanceOf(owner.address);
    await mc.receiveReady(1);
    expect((await cash.balanceOf(owner.address)) - b).to.equal(U(996.004));
    expect([await ad.ticketCount(), await ad.owed(), await ad.totalAssets()]).to.deep.equal([0n, 0n, 0n]);
    expect(await mc.pendingWithdrawTicketCount()).to.equal(0n);
    expect(await mc.payoutOwed()).to.equal(U(1.996)); // unpaid part; withdrawn again next round
  });

  it("roles: only trader or owner trade, convert and price; keeper only settles; removed addresses are refused", async () => {
    const { ad, mc, trader, keeper, stranger, deposit } = await setup();
    await mc.supplyAll(U(1000), ethers.ZeroHash);
    for (const who of [keeper, stranger]) {
      await expect(ad.connect(who).convert(TO_USDC, 1n, 1n)).to.be.revertedWithCustomError(ad, "NotTrader");
      await expect(ad.connect(who).fundOrder(ID(1), BUY, 1n, deposit.address)).to.be.revertedWithCustomError(ad, "NotTrader");
      await expect(ad.connect(who).setPrice(PRICE)).to.be.revertedWithCustomError(ad, "NotTrader");
      await expect(ad.connect(who).setConfig(0, 0, 0, 0, 0, 0)).to.be.revertedWithCustomError(ad, "NotOwner");
    }
    for (const who of [trader, keeper, stranger])
      await expect(ad.connect(who).requestWithdraw(1n, ethers.ZeroHash, ethers.ZeroAddress, ethers.ZeroAddress)).to.be.revertedWithCustomError(ad, "NotController");
    await expect(ad.setController(stranger.address)).to.be.revertedWithCustomError(ad, "ControllerLocked");
    await ad.setTrader(trader.address, false);
    await expect(ad.connect(trader).convert(TO_USDC, 1n, 1n)).to.be.revertedWithCustomError(ad, "NotTrader");
    await ad.convert(TO_USDC, U(10), U(10)); // the owner can call trader functions too
    await ad.fundOrder(ID(1), BUY, U(10), deposit.address);
    await ad.setKeeper(keeper.address, false);
    await expect(ad.connect(keeper).settleOrder()).to.be.revertedWithCustomError(ad, "NotKeeper");
  });

  it("limits: order sizes (the sell limit does not depend on the price), price interval and move, conversion loss", async () => {
    const { ad, mc, trader, deposit, fillBuy } = await setup();
    await mc.supplyAll(U(30_000), ethers.ZeroHash);
    await ad.connect(trader).convert(TO_USDC, U(30_000), U(30_000));
    await expect(ad.connect(trader).fundOrder(ID(1), BUY, U(10_000) + 1n, deposit.address)).to.be.revertedWithCustomError(ad, "OverMaxOrder");
    for (let i = 1; i <= 3; i++) {
      await ad.connect(trader).fundOrder(ID(i), BUY, U(10_000), deposit.address);
      await fillBuy(U(10_000));
      await ad.connect(trader).settleOrder();
    }
    expect(await ad.bondsBooked()).to.equal(U(598_800));

    // price: refused within the interval, afterwards only within the limit
    await ad.setConfig(U(10_000), U(400_000), 100, 1, 300, 100); // conversion loss 1%, price 1% every 5 minutes
    await expect(ad.connect(trader).setPrice(PRICE)).to.be.revertedWithCustomError(ad, "PriceTooSoon");
    await time.increase(300);
    await expect(ad.connect(trader).setPrice((PRICE * 102n) / 100n)).to.be.revertedWithCustomError(ad, "PriceMoveTooLarge");
    await expect(ad.connect(trader).setPrice((PRICE * 98n) / 100n)).to.be.revertedWithCustomError(ad, "PriceMoveTooLarge");
    await ad.connect(trader).setPrice((PRICE * 101n) / 100n);
    await expect(ad.connect(trader).setPrice(PRICE)).to.be.revertedWithCustomError(ad, "PriceTooSoon");
    // the owner corrects without limits. However low the price goes, the sell limit (bond amount) stays
    await ad.setPrice(PRICE / 1000n);
    await expect(ad.connect(trader).fundOrder(ID(9), SELL, U(400_000) + 1n, deposit.address)).to.be.revertedWithCustomError(ad, "OverMaxOrder");
    await expect(ad.connect(trader).fundOrder(ID(9), SELL, U(598_800) + 1n, deposit.address)).to.be.revertedWithCustomError(ad, "OverMaxOrder");
    await ad.connect(trader).fundOrder(ID(9), SELL, U(400_000), deposit.address);

    // conversion: minOut below the allowed loss is refused
    await ad.abandonOrder();
    await mc.supplyAll(U(100), ethers.ZeroHash);
    await expect(ad.connect(trader).convert(TO_USDC, U(100), U(98))).to.be.revertedWithCustomError(ad, "ConvertShort");
    await ad.connect(trader).convert(TO_USDC, U(100), U(99));
    expect(await ad.usdcBooked()).to.equal(U(100)); // the converter pays 1:1
    await expect(ad.connect(trader).convert(TO_ASSET, U(100) + 1n, U(100))).to.be.revertedWithCustomError(ad, "NotEnoughBooked");
  });

  it("limits left unset stop orders and trader prices; zero is refused where it would mean no check", async () => {
    const [owner, trader, , , deposit] = await ethers.getSigners();
    const { cash, usdc, bond, conv } = await setup();
    const F = await ethers.getContractFactory("EtherfuseAdapter");
    const proxy = await (await ethers.getContractFactory("Proxy1967")).deploy(owner.address);
    await proxy.upgradeToAndCall(await (await F.deploy()).getAddress(), F.interface.encodeFunctionData("initialize",
      [await cash.getAddress(), await usdc.getAddress(), await bond.getAddress(), await conv.getAddress(), U(10_000), U(400_000), PRICE, 0, 100]));
    const ad = F.attach(await proxy.getAddress());
    await ad.setTrader(trader.address, true);
    // no limits set: minimum arrival 0 -> no orders, no price range -> no trader prices
    await expect(ad.connect(trader).fundOrder(ID(1), BUY, 1n, deposit.address)).to.be.revertedWithCustomError(ad, "BadValue");
    await expect(ad.connect(trader).setPrice(PRICE)).to.be.revertedWithCustomError(ad, "PriceOutOfBounds");
    await expect(ad.setConfig(1, 1, 0, 0, 0, 100)).to.be.revertedWithCustomError(ad, "BadValue"); // minimum arrival 0
    await expect(ad.setConfig(1, 1, 0, 9700, 0, 0)).to.be.revertedWithCustomError(ad, "BadValue"); // price limit 0
    await ad.setConfig(U(10_000), U(400_000), 0, 9700, 0, 100);
    await expect(ad.connect(trader).fundOrder(ID(1), BUY, 1n, deposit.address)).to.be.revertedWithCustomError(ad, "LossCapReached"); // loss cap 0
    await ad.setLossCap(U(100));
    await expect(ad.connect(trader).fundOrder(ID(1), BUY, 1n, deposit.address)).to.be.revertedWithCustomError(ad, "PriceOutOfBounds"); // no price range
    for (const [lo, hi] of [[0n, PRICE], [PRICE + 1n, PRICE], [1n, 10n ** 30n + 1n]])
      await expect(ad.setPriceBounds(lo, hi)).to.be.revertedWithCustomError(ad, "BadValue");
    await expect(ad.connect(trader).setPriceBounds(1, 2)).to.be.revertedWithCustomError(ad, "NotOwner");
    await expect(ad.setPriceBounds(PRICE + 1n, PRICE * 2n)).to.be.revertedWithCustomError(ad, "PriceOutOfBounds"); // stored price outside the range
    await expect(ad.connect(trader).setLossCap(1)).to.be.revertedWithCustomError(ad, "NotOwner");
    await ad.setPriceBounds((PRICE * 995n) / 1000n, (PRICE * 1005n) / 1000n);
    await expect(ad.connect(trader).setPrice((PRICE * 1006n) / 1000n)).to.be.revertedWithCustomError(ad, "PriceOutOfBounds"); // outside the range even within the 1% step
    await ad.connect(trader).setPrice((PRICE * 1005n) / 1000n);
    await expect(ad.setPrice(10n ** 30n + 1n)).to.be.revertedWithCustomError(ad, "BadValue"); // the owner too only up to MAX_PRICE
    await ad.setPrice(PRICE * 3n); // the owner can correct even outside the range
  });

  it("books the shortfall of each order and stops new orders at the loss cap; the owner reopens them", async () => {
    const { ad, mc, trader, deposit, bond, usdc, A, M, conv } = await setup();
    await ad.setConfig(U(10_000), U(400_000), 0, 9700, 300, 10000);
    await ad.setLossCap(U(50));
    await mc.supplyAll(U(5000), ethers.ZeroHash);
    await ad.connect(trader).convert(TO_USDC, U(5000), U(5000));
    for (const bad of [A, M, await conv.getAddress()])
      await expect(ad.connect(trader).fundOrder(ID(1), BUY, U(1000), bad)).to.be.revertedWithCustomError(ad, "BadDepositAddr");

    // buy 1000: only 97% of the expected 20,000 bonds arrive -> loss 30
    await ad.connect(trader).fundOrder(ID(1), BUY, U(1000), deposit.address);
    await bond.mint(A, U(19_400));
    await expect(ad.connect(trader).settleOrder()).to.emit(ad, "LossBooked").withArgs(ID(1), U(30), U(30));
    // changing the price leaves the booked loss as is; it uses the order's price
    await ad.setPrice(PRICE * 2n);
    await ad.setPrice(PRICE);
    expect(await ad.lossBooked()).to.equal(U(30));
    // sell 19,400 bonds (expected 970 USDC): only 97% of that, 940.9, arrives -> loss 29.1, total passes the cap of 50
    await ad.connect(trader).fundOrder(ID(2), SELL, U(19_400), deposit.address);
    await usdc.mint(A, U(940.9));
    await ad.connect(trader).settleOrder();
    expect(await ad.lossBooked()).to.equal(U(30) + U(29.1));
    await expect(ad.connect(trader).fundOrder(ID(3), BUY, U(1000), deposit.address)).to.be.revertedWithCustomError(ad, "LossCapReached");
    await ad.setLossCap(U(50)); // resets the total to 0
    expect(await ad.lossBooked()).to.equal(0n);

    // an order partly filled and partly refunded: the trader closes it if the two together reach 97% (bonds worth 499 + refund 500 = 99.9%)
    await ad.connect(trader).fundOrder(ID(5), BUY, U(1000), deposit.address);
    await bond.mint(A, U(9_980));
    await usdc.mint(A, U(400)); // 89.9% together: short
    await expect(ad.connect(trader).settleOrder()).to.be.revertedWithCustomError(ad, "ArrivalShort");
    await usdc.mint(A, U(100));
    await ad.connect(trader).settleOrder();
    expect(await ad.lossBooked()).to.equal(U(1));
    await ad.setLossCap(U(50));
    // an order whose expected amount rounds to 0 is refused (19 bond units × 0.05 × 97% < 1)
    await expect(ad.connect(trader).fundOrder(ID(6), SELL, 19n, deposit.address)).to.be.revertedWithCustomError(ad, "BadValue");

    // a refund is not a loss, and an abandoned order is a full loss
    await ad.connect(trader).fundOrder(ID(3), BUY, U(40), deposit.address);
    await usdc.mint(A, U(40));
    await ad.connect(trader).settleOrder();
    expect(await ad.lossBooked()).to.equal(0n);
    await ad.connect(trader).fundOrder(ID(4), BUY, U(40), deposit.address);
    await ad.abandonOrder();
    expect(await ad.lossBooked()).to.equal(U(40));
  });

  it("tokens already sitting off the books do not count as an order's arrival; the owner books a late fill", async () => {
    const { ad, mc, trader, deposit, bond, usdc, A } = await setup();
    await ad.setConfig(U(10_000), U(400_000), 0, 9700, 300, 10000);
    await mc.supplyAll(U(1000), ethers.ZeroHash);
    await ad.connect(trader).convert(TO_USDC, U(1000), U(1000));
    await bond.mint(A, U(20_000)); // someone sent bonds before the order
    await ad.connect(trader).fundOrder(ID(1), BUY, U(1000), deposit.address);
    expect([await ad.strayBonds(), await ad.totalAssets()]).to.deep.equal([U(20_000), U(1000)]);
    await expect(ad.connect(trader).settleOrder()).to.be.revertedWithCustomError(ad, "NothingArrived"); // those bonds do not close it
    await ad.abandonOrder(); // the order never arrived
    expect([await ad.bondsBooked(), await ad.totalAssets(), await ad.strayBonds()]).to.deep.equal([0n, 0n, 0n]);

    // the abandoned order's fill arrived late; the owner books it (not while an order is open)
    await expect(ad.connect(trader).bookStray()).to.be.revertedWithCustomError(ad, "NotOwner");
    await expect(ad.bookStray()).to.emit(ad, "StrayBooked").withArgs(0n, U(20_000));
    expect([await ad.bondsBooked(), await ad.totalAssets()]).to.deep.equal([U(20_000), U(1000)]);
    await ad.connect(trader).fundOrder(ID(2), SELL, U(100), deposit.address);
    await expect(ad.bookStray()).to.be.revertedWithCustomError(ad, "OrderOpen");
    await usdc.mint(A, U(5));
    await ad.connect(trader).settleOrder();
    expect(await ad.usdcBooked()).to.equal(U(5));
  });

  it("a remainder too small to sell does not keep the last ticket open; a feed outside the bounds or with wide words is not used", async () => {
    const { ad, mc, trader, deposit, bond, cash, owner, fillBuy, fillSell, A } = await setup();
    await mc.supplyAll(U(1000), ethers.ZeroHash);
    await ad.connect(trader).convert(TO_USDC, U(1000), U(1000));
    await ad.connect(trader).fundOrder(ID(1), BUY, U(1000), deposit.address);
    await fillBuy(U(1000));
    await ad.connect(trader).settleOrder();
    await mc.withdrawPayout(U(998), ethers.ZeroHash);
    await ad.connect(trader).fundOrder(ID(2), SELL, U(19_960), deposit.address);
    await bond.mint(A, 40n); // during a sell someone sends 40 bond units (worth 2 units); settlement books them
    await fillSell(U(19_960));
    await ad.connect(trader).settleOrder();
    await ad.connect(trader).convert(TO_ASSET, await ad.usdcBooked(), await ad.usdcBooked());
    expect([await ad.bondsBooked(), await ad.isReady(1)]).to.deep.equal([40n, false]);
    await ad.setDust(2n);
    expect(await ad.isReady(1)).to.equal(true);
    const b = await cash.balanceOf(owner.address);
    await mc.receiveReady(1);
    expect((await cash.balanceOf(owner.address)) - b).to.equal(U(996.004));
    // while nothing is left to sell, withdrawals make no ticket; otherwise a ticket closing at 0 would reappear every round
    await mc.withdrawPayout(U(1), ethers.ZeroHash);
    expect([await ad.ticketCount(), await ad.nextTicket()]).to.deep.equal([0n, 2n]);

    // feed: only values inside the range are used. Responses with high roundId bits are read too (decoding used to revert)
    const feed = await (await ethers.getContractFactory("MockRawFeed")).deploy();
    const now = BigInt(await time.latest());
    await ad.setPriceBounds(PRICE / 2n, PRICE * 2n);
    await ad.setPriceFeed(await feed.getAddress(), 3600);
    const wide = ethers.MaxUint256;
    await feed.set([wide, 6_000_000n, now, now, wide]); // 0.06
    expect((await ad.state()).price_).to.equal(ethers.parseUnits("0.06", 18));
    await feed.set([1n, 20_000_000n, now, now, 1n]); // 0.2, outside the range
    expect((await ad.state()).price_).to.equal(PRICE);
    // the stored price then used can be fixed by the owner even with a feed set (not by the trader)
    await expect(ad.connect(trader).setPrice(PRICE)).to.be.revertedWithCustomError(ad, "FeedSet");
    await ad.setPrice((PRICE * 11n) / 10n);
    expect((await ad.state()).price_).to.equal((PRICE * 11n) / 10n);
    await ad.setPrice(PRICE);
    expect(await ad.priceAge()).to.equal(ethers.MaxUint256);
    await feed.set([1n, wide >> 1n, now, now, 1n]); // overflowing value
    expect((await ad.state()).price_).to.equal(PRICE);
    expect(await ad.totalAssets()).to.equal(2n); // valuation falls back to the stored price without reverting: remaining 40 bond units × 0.05
  });

  it("initialize refuses tokens with different decimals; a product whose asset is the settlement USDC needs no converter", async () => {
    const [owner] = await ethers.getSigners();
    const mk = async (d) => {
      const t = await (await ethers.getContractFactory("MockERC20")).deploy();
      await t.setDecimals(d);
      return t.getAddress();
    };
    const F = await ethers.getContractFactory("EtherfuseAdapter");
    const impl = await (await F.deploy()).getAddress();
    const init = async (args) => (await (await ethers.getContractFactory("Proxy1967")).deploy(owner.address)).upgradeToAndCall(impl, F.interface.encodeFunctionData("initialize", args));
    const [a, u, b18] = [await mk(6), await mk(6), await mk(18)];
    await expect(init([a, u, b18, owner.address, 1, 1, PRICE, 0, 100])).to.be.revertedWithCustomError(F, "DecimalsMismatch");
    await expect(init([a, u, await mk(6), ethers.ZeroAddress, 1, 1, PRICE, 0, 100])).to.be.revertedWithCustomError(F, "NoConverter");
    // a price limit of 0 (= any change at once) and prices above MAX_PRICE are refused
    await expect(init([a, u, await mk(6), owner.address, 1, 1, PRICE, 0, 0])).to.be.revertedWithCustomError(F, "BadValue");
    await expect(init([a, u, await mk(6), owner.address, 1, 1, 10n ** 30n + 1n, 0, 100])).to.be.revertedWithCustomError(F, "BadValue");

    // asset = settlement USDC: buys directly from free cash without conversion
    const { ad, mc, trader, deposit, cash, owner: o, fillBuy, fillSell } = await setup({ single: true });
    await mc.supplyAll(U(1000), ethers.ZeroHash);
    await expect(ad.connect(trader).convert(TO_USDC, 1n, 1n)).to.be.revertedWithCustomError(ad, "NoConverter");
    await ad.connect(trader).fundOrder(ID(1), BUY, U(600), deposit.address);
    expect(await ad.totalAssets()).to.equal(U(1000));
    await fillBuy(U(600));
    await ad.connect(trader).settleOrder();
    expect([await ad.cashBooked(), await ad.usdcBooked(), await ad.bondsBooked()]).to.deep.equal([U(400), 0n, U(11_976)]);
    await mc.withdrawPayout(U(700), ethers.ZeroHash); // 400 now + ticket 300
    await ad.connect(trader).fundOrder(ID(2), SELL, U(6100), deposit.address);
    await fillSell(U(6100));
    await ad.connect(trader).settleOrder(); // sale proceeds go straight to the cash books
    const b = await cash.balanceOf(o.address);
    await mc.receiveReady(1);
    expect((await cash.balanceOf(o.address)) - b).to.equal(U(300));
    const pos = await ad.assetPositions();
    expect(pos.length).to.equal(2);
    expect(pos.reduce((x, p) => x + p.usdValue, 0n)).to.equal(await ad.totalAssets());
  });
  it("books the gap of an order placed at a price worse than the middle of the range, so repeats stop at the cap", async () => {
    const { ad, mc, trader, deposit, bond, usdc, A } = await setup();
    await ad.setConfig(U(10_000), U(400_000), 0, 9700, 300, 200);
    await ad.setLossCap(U(100));
    await ad.setPriceBounds((PRICE * 95n) / 100n, (PRICE * 105n) / 100n);
    await mc.supplyAll(U(5000), ethers.ZeroHash);
    await ad.connect(trader).convert(TO_USDC, U(5000), U(5000));
    await ad.connect(trader).fundOrder(ID(1), BUY, U(5000), deposit.address); // middle price: gap 0
    expect(await ad.lossBooked()).to.equal(0n);
    await bond.mint(A, U(100_000));
    await ad.connect(trader).settleOrder();
    for (const pct of [98n, 97n, 96n, 95n]) {
      await time.increase(300);
      await ad.connect(trader).setPrice((PRICE * pct) / 100n);
    }
    // sell 20,000 bonds at the lower bound: even receiving exactly the expected amount, the 50 USDC gap to the middle price is booked at the order
    for (let i = 0; i < 2; i++) {
      await ad.connect(trader).fundOrder(ID(10 + i), SELL, U(20_000), deposit.address);
      await usdc.mint(A, U(950));
      await ad.connect(trader).settleOrder();
      expect(await ad.lossBooked()).to.equal(U(50) * BigInt(i + 1));
    }
    await expect(ad.connect(trader).fundOrder(ID(12), SELL, U(20_000), deposit.address)).to.be.revertedWithCustomError(ad, "LossCapReached");
    // buy side: buy 1,050 USDC at the upper bound -> gap to the middle price 1050 × 0.05 / 1.05 = 50
    await ad.setLossCap(U(100));
    await ad.setPrice((PRICE * 105n) / 100n);
    await ad.connect(trader).fundOrder(ID(13), BUY, U(1050), deposit.address);
    expect(await ad.lossBooked()).to.equal(U(50));
  });

});

describe("PairedUsdcConverter", () => {
  it("only its adapter converts, 1:1 both ways; it refuses when short; the owner withdraws", async () => {
    const { conv, ad, mc, trader, stranger, owner, cash, usdc } = await setup();
    const [C, S, V] = [await cash.getAddress(), await usdc.getAddress(), await conv.getAddress()];
    await cash.mint(stranger.address, U(10));
    await cash.connect(stranger).approve(V, U(10));
    await expect(conv.connect(stranger).convert(C, S, U(10), U(10))).to.be.revertedWithCustomError(conv, "NotAdapter");
    await expect(conv.convert(C, S, U(10), U(10))).to.be.revertedWithCustomError(conv, "NotAdapter"); // not even the owner can call it
    await expect(conv.setAdapter(stranger.address)).to.be.revertedWithCustomError(conv, "AdapterLocked");

    await mc.supplyAll(U(1000), ethers.ZeroHash);
    await ad.connect(trader).convert(TO_USDC, U(400), U(400));
    expect([await cash.balanceOf(V), await usdc.balanceOf(V)]).to.deep.equal([U(400), U(1_000_000) - U(400)]);
    await ad.connect(trader).convert(TO_ASSET, U(150), U(150));
    expect([await ad.cashBooked(), await ad.usdcBooked()]).to.deep.equal([U(750), U(250)]);

    // reverts when the converter is short of the token to give; the adapter's books are unchanged
    await conv.withdraw(S, owner.address, await usdc.balanceOf(V));
    await expect(ad.connect(trader).convert(TO_USDC, U(100), U(100))).to.be.revertedWithCustomError(conv, "ConvertShort");
    expect([await ad.cashBooked(), await ad.usdcBooked()]).to.deep.equal([U(750), U(250)]);
    await expect(conv.connect(stranger).withdraw(C, stranger.address, 1n)).to.be.revertedWithCustomError(conv, "NotOwner");
  });
});
