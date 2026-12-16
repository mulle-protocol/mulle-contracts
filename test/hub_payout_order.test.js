// Assignment of redeem payout cash. Cash withdrawn for another chain's redeem arrives in the withdrawing chain's
// payout pool, mixed with that chain's own share. The hub assigns arrived cash in the order the withdrawals were
// ordered (RedeemLib._passOn). These tests check that every redeem is paid even when withdrawals arrive late and one
// chain keeps receiving redeems.
// Spokes are a JS model (test/helpers/spoke_model.js): an ordered withdrawal arrives in full after `lag` rounds, and a
// transfer arrives after `transit` rounds.
const { expect } = require("chai");
const { setup, Model, rid } = require("./helpers/spoke_model");

const S1 = 10n, S2 = 20n, S3 = 30n;
const SR = 0, JR = 1;
const paid = (m, ...ids) => ids.map((id) => m.paidAt[rid(id)]);

describe("hub Valuation: redeem cash is assigned in the order it was ordered", () => {
  // Two chains; S1 has no adapter. S1's redeem A (600) is withdrawn from the S2 adapter, and S2 gets a new 100 redeem
  // every round. Withdrawals arrive after 2 rounds.
  const steadyOnPuller = async (bridge, min) => {
    const h = await setup({ chains: [{ id: S1, w: 0 }, { id: S2, w: 10000 }], bridge, min, coverageOff: true });
    const m = new Model(h, { lag: () => 2, transit: () => 1, spokeMin: min ?? 0n });
    await m.deposit(S1, JR, h.users[1], 600n, "jA"); await m.deposit(S2, JR, h.users[2], 50000n, "jE"); await m.deposit(S2, SR, h.users[0], 1000n, "s");
    await m.round();
    await h.red(S1, JR, h.users[1], 600n, "A");
    for (let i = 0; i < 12; i++) { await h.red(S2, JR, h.users[2], 100n, "E" + i); await m.round(); }
    return { h, m };
  };
  it("a redeem every round on the pulling chain does not hold back the other chain's redeem (CCTP)", async () => {
    const { m } = await steadyOnPuller(1);
    expect(m.viol).to.deep.equal([]);
    expect(m.paidAt[rid("A")] <= 6n, `A paid at ${m.paidAt[rid("A")]}`).to.equal(true);
    expect(m.paidAt[rid("E9")] !== undefined, "S2 redeems keep being paid").to.equal(true);
  });
  it("the same on CCCP with the owed amount between one and two bridge minimums", async () => {
    const { h, m } = await steadyOnPuller(2, 500n);
    expect(m.viol).to.deep.equal([]);
    expect(m.paidAt[rid("A")] <= 6n, `A paid at ${m.paidAt[rid("A")]}`).to.equal(true);
    expect(await h.owe(S2, S1)).to.equal(0n);
  });

  // Reverse direction: every round an S1 redeem is withdrawn from the S2 adapter, and S2 has a single redeem B (100).
  it("a redeem every round funded from another chain does not hold back that chain's own redeem", async () => {
    const h = await setup({ chains: [{ id: S1, w: 0 }, { id: S2, w: 10000 }], bridge: 1, coverageOff: true });
    const m = new Model(h, { lag: () => 2, transit: () => 1 });
    await m.deposit(S1, JR, h.users[1], 5000n, "j1"); await m.deposit(S2, JR, h.users[2], 5000n, "j2"); await m.deposit(S2, SR, h.users[0], 1000n, "s");
    await m.round();
    await h.red(S2, JR, h.users[2], 100n, "B");
    for (let i = 0; i < 12; i++) { await h.red(S1, JR, h.users[1], 100n, "E" + i); await m.round(); }
    expect(m.viol).to.deep.equal([]);
    expect(m.paidAt[rid("B")] <= 5n, `B paid at ${m.paidAt[rid("B")]}`).to.equal(true);
    expect(m.paidAt[rid("E8")] !== undefined, "S1 redeems keep being paid").to.equal(true);
  });

  // Three chains; only S3 has an adapter and funds both S1 and S2. Every round S1 gets a 50 redeem; S2 has one redeem A (200).
  it("three chains: one receiver's steady redeems do not hold back the other receiver's redeem", async () => {
    for (const [aChain, eChain] of [[S2, S1], [S1, S2]]) {
      const h = await setup({ chains: [{ id: S1, w: 0 }, { id: S2, w: 0 }, { id: S3, w: 10000 }], bridge: 1, coverageOff: true });
      const m = new Model(h, { lag: () => 2, transit: () => 1 });
      await m.deposit(eChain, JR, h.users[1], 50000n, "jE"); await m.deposit(aChain, JR, h.users[2], 200n, "jA"); await m.deposit(S3, SR, h.users[0], 1000n, "s");
      await m.round();
      await h.red(aChain, JR, h.users[2], 200n, "A");
      for (let i = 0; i < 10; i++) { await h.red(eChain, JR, h.users[1], 50n, "E" + i); await m.round(); }
      expect(m.viol).to.deep.equal([]);
      expect(m.paidAt[rid("A")] <= 6n, `A on ${aChain} paid at ${m.paidAt[rid("A")]}`).to.equal(true);
      expect(await h.owe(S3, aChain)).to.equal(0n);
    }
  });

  // CCCP minimum transfer 500. The two chains owe each other (S2->S1 520, S1->S2 968); the amounts are not netted, each is sent.
  it("CCCP: two chains that owe each other both pass the cash on and both redeems are paid", async () => {
    const h = await setup({ chains: [{ id: S1, w: 5000 }, { id: S2, w: 5000 }], bridge: 2, min: 500n, coverageOff: true });
    const m = new Model(h, { lag: () => 3, transit: () => 1, spokeMin: 500n });
    await m.deposit(S1, JR, h.users[1], 2000n, "j1"); await m.deposit(S1, SR, h.users[0], 1000n, "s");
    await m.round();                                                                   // 1500 / 1500 supplied
    await h.red(S1, JR, h.users[1], 2000n, "A");
    await m.round();                                                                   // needed 2020: S1 adapter 1500 + S2 adapter 520
    await m.deposit(S2, JR, h.users[2], 2861n, "j2");
    await m.round();
    await h.red(S2, JR, h.users[2], 2861n, "D");
    await m.round();                                                                   // needed 2889: S2 adapter 1921 + S1 adapter 968
    expect([await h.owe(S1, S2), await h.owe(S2, S1)]).to.deep.equal([968n, 520n]);
    for (let i = 0; i < 6; i++) await m.round();
    expect(m.viol).to.deep.equal([]);
    expect(paid(m, "A", "D").every((x) => x !== undefined), `paid at ${paid(m, "A", "D")}`).to.equal(true);
    expect(m.landing.length + m.moving.length).to.equal(0);
    expect([await h.owe(S1, S2), await h.owe(S2, S1)]).to.deep.equal([0n, 0n]);
  });

  // Three CCCP chains owe each other in a cycle (S2->S1, S3->S2, S1->S3, 500 each).
  it("CCCP: three chains owing each other in a cycle all get paid", async () => {
    const h = await setup({ chains: [{ id: S1, w: 3334 }, { id: S2, w: 3333 }, { id: S3, w: 3333 }], bridge: 2, min: 500n, coverageOff: true });
    const m = new Model(h, { lag: () => 5, transit: () => 1, spokeMin: 500n });
    await m.deposit(S1, JR, h.users[1], 5000n, "j1"); await m.deposit(S2, JR, h.users[2], 3000n, "j2"); await m.deposit(S1, SR, h.users[0], 1000n, "s");
    await m.round();
    await h.red(S1, JR, h.users[1], 3400n, "A");
    await m.round();
    await h.red(S2, JR, h.users[2], 2600n, "B");
    await m.round();
    await m.deposit(S3, JR, h.users[3], 4000n, "j3");
    await m.round();
    await h.red(S3, JR, h.users[3], 2700n, "C");
    await m.round();
    expect([await h.owe(S2, S1), await h.owe(S3, S2), await h.owe(S1, S3)]).to.deep.equal([500n, 500n, 500n]);
    for (let i = 0; i < 8; i++) await m.round();
    expect(m.viol).to.deep.equal([]);
    expect(paid(m, "A", "B", "C").every((x) => x !== undefined), `paid at ${paid(m, "A", "B", "C")}`).to.equal(true);
    expect((await h.val.owesOf(h.PID)).length).to.equal(0);
  });

  // S1's 202 arrives in the next round; S2's own 10100, ordered later, arrives 12 rounds later.
  it("a small amount that has landed is passed on at once while a later large pull is still on its way", async () => {
    const h = await setup({ chains: [{ id: S1, w: 0 }, { id: S2, w: 10000 }], bridge: 1, coverageOff: true });
    const m = new Model(h, { lag: (c, sid, amt) => (amt > 5000n ? 12 : 1), transit: () => 1 });
    await m.deposit(S1, JR, h.users[1], 200n, "jA"); await m.deposit(S2, JR, h.users[2], 50000n, "jE"); await m.deposit(S2, SR, h.users[0], 1000n, "s");
    await m.round();
    await h.red(S1, JR, h.users[1], 200n, "A");
    await m.round();
    await h.red(S2, JR, h.users[2], 10000n, "E");
    await m.round("nav");
    const sid = await m.round();                                                       // 202 arrived; passed on in full this round
    expect(await h.moves(sid)).to.deep.equal([[S2, S1, 202n]]);
    for (let i = 0; i < 13; i++) await m.round();
    expect(m.viol).to.deep.equal([]);
    expect(m.paidAt[rid("A")]).to.equal(5n);
    expect(m.paidAt[rid("E")] !== undefined).to.equal(true);
  });

  it("the list of owed amounts is capped: a full list stops new cross-chain pulls until earlier ones are passed on", async () => {
    // S1 has no adapter and withdrawals never arrive (lag 1000); every round an S1 redeem orders a new S2 adapter withdrawal.
    // S2's own redeems are interleaved so owed amounts are not merged. The list stops at 32 and no further S1 withdrawals are ordered.
    const h = await setup({ chains: [{ id: S1, w: 0 }, { id: S2, w: 10000 }], bridge: 1, coverageOff: true });
    const m = new Model(h, { lag: () => 1000, transit: () => 1 });
    await m.deposit(S1, JR, h.users[1], 50000n, "j1"); await m.deposit(S2, JR, h.users[2], 50000n, "j2"); await m.deposit(S2, SR, h.users[0], 1000n, "s");
    await m.round();
    for (let i = 0; i < 35; i++) { await h.red(S1, JR, h.users[1], 100n, "A" + i); await h.red(S2, JR, h.users[2], 100n, "E" + i); await m.round(); }
    expect((await h.val.owesOf(h.PID)).length).to.equal(32);
    expect(await h.owe(S2, S1)).to.equal(32n * 101n);
    expect(m.viol).to.deep.equal([]);
  });
  it("a rising price inside the slack orders no top-up, so waiting redeems add nothing to the owed list", async () => {
    // S1 and S2 each have 50000 waiting to be redeemed (withdrawals arrive after 40 rounds) and the price rises 0.02% per round.
    // Topping up to the 1% margin at every close would create tiny withdrawals and owed amounts each round and fill the list;
    // nothing new is ordered while the ledger covers the amount needed without the margin.
    const h = await setup({ chains: [{ id: S1, w: 0 }, { id: S2, w: 10000 }], bridge: 1, coverageOff: true });
    const m = new Model(h, { lag: () => 40, transit: () => 1 });
    await m.deposit(S1, JR, h.users[1], 100000n, "j1"); await m.deposit(S2, JR, h.users[2], 100000n, "j2"); await m.deposit(S2, SR, h.users[0], 1000n, "s");
    await m.round();
    await h.red(S1, JR, h.users[1], 50000n, "a"); await h.red(S2, JR, h.users[2], 50000n, "d");
    const first = await m.round("nav");
    expect(await h.pulls(first)).to.deep.equal([[S2, 101000n]]);
    for (let i = 0; i < 12; i++) {
      m.total += (m.total * 2n) / 10000n;
      const sid = await m.round("nav");
      expect(await h.pulls(sid), `sid ${sid}`).to.deep.equal([]);
    }
    expect((await h.val.owesOf(h.PID)).length).to.equal(1);
    expect(m.viol).to.deep.equal([]);
  });

  it("with the owed list full, the free places rotate over the receiving chains", async () => {
    // S1, S2 and S3 have no adapter; S4 funds all of them (arrival after 17 rounds). S1 and S2 get a 100 redeem every round,
    // filling the list to 32 after 16 rounds. S3's redeem X, added then, must still get a place; filling receiving chains in a
    // fixed order would give every free place to the first two chains.
    const S4 = 40n;
    const h = await setup({ chains: [{ id: S1, w: 0 }, { id: S2, w: 0 }, { id: S3, w: 0 }, { id: S4, w: 10000 }], bridge: 1, coverageOff: true });
    const m = new Model(h, { lag: () => 17, transit: () => 1 });
    for (const [c, u] of [[S1, 1], [S2, 2], [S3, 3]]) await m.deposit(c, JR, h.users[u], 100000n, "j" + c);
    await m.deposit(S4, SR, h.users[0], 1000n, "s");
    await m.round();
    let i = 0;
    const step = async () => { i++; await h.red(S1, JR, h.users[1], 100n, "a" + i); await h.red(S2, JR, h.users[2], 100n, "b" + i); await m.round(); };
    for (let k = 0; k < 16; k++) await step();
    expect((await h.val.owesOf(h.PID)).length).to.equal(32);
    await h.red(S3, JR, h.users[3], 100n, "X");
    for (let k = 0; k < 26; k++) await step();
    expect(m.viol).to.deep.equal([]);
    expect(m.paidAt[rid("X")] !== undefined, "X is paid").to.equal(true);
    expect(m.paidAt[rid("a20")] !== undefined && m.paidAt[rid("b20")] !== undefined, "S1 and S2 keep being paid").to.equal(true);
  });

  it("an absurd payoutAvail report does not make later closes overflow", async () => {
    const h = await setup({ chains: [{ id: S1, w: 0 }, { id: S2, w: 10000 }], bridge: 1, coverageOff: true });
    await h.dep(S1, JR, h.users[1], 6000n, "j"); await h.dep(S2, SR, h.users[0], 1000n, "s");
    await h.settle(1n, { [S1]: [7000n, 0n, 0n] });
    await h.red(S1, JR, h.users[1], 200n, "A");
    await h.settle(2n, { [S1]: [7000n, 0n, 0n], [S2]: [0n, 2n ** 256n - 1n, 7000n] });   // S2 reports 2^256 - 1
    expect((await h.val.lineOf(h.PID, S2))[0] < 2n ** 129n).to.equal(true);
    await h.settle(3n, { [S1]: [7000n, 202n, 0n], [S2]: [0n, 0n, 7000n] });
    expect(await h.approved(3n)).to.deep.equal([rid("A")]);
    await h.red(S1, JR, h.users[1], 100n, "B");
    await h.settle(4n, { [S1]: [6800n, 2n, 0n], [S2]: [0n, 0n, 6800n] });              // the close records an amount owed by S2 without overflowing
    expect(await h.owe(S2, S1)).to.equal(99n);
  });
});
