// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Initializable } from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import { IAdapter, SettleMode } from "../interfaces/IAdapter.sol";
import { IUsdcConverter } from "../interfaces/IUsdcConverter.sol";
import { MsgCodec } from "../MsgCodec.sol";

/// @title  EtherfuseAdapter - adapter for Etherfuse bonds (CETES and others). One per product
/// @notice This contract is the wallet registered with Etherfuse. It holds the product's funds and, for orders an off-chain
///         trader places through the Etherfuse API, sends settlement USDC (buy) or bonds (sell) to the order's deposit
///         address. Etherfuse sends fills back to this contract.
///         Supply: requestSupply only takes the funds and books them (SYNC). The trader buys later.
///         Withdraw: pays from free cash right away and leaves the shortfall as a ticket (ASYNC). As the trader sells bonds
///               to raise cash, tickets become ready in the order they were made.
///         Books: only what is on the books (cashBooked, usdcBooked, bondsBooked) is used. An order's fill is recognized as
///               the balance above the books and is booked by settleOrder (or abandonOrder). Tokens sent in directly while
///               no order is open are not booked, so they count toward neither the valuation, free cash nor the withdraw
///               limit. Off-book balance already present when an order is placed does not count as that order's arrival.
///               The owner takes it out with sweep or books it with bookStray (a late fill of a closed order).
///         Limits: each order adds what came back short of the expected amount to lossBooked; once that reaches maxLoss
///               no new order is accepted (the owner reopens with setLossCap). Prices are used only inside the owner's
///               range (minPrice to maxPrice). An unset limit (0) acts as the narrowest setting: orders and trader price
///               updates are blocked.
///         Valuation: totalAssets = books + the open order's value. Bonds are converted at the price (settlement USDC per
///               bond base unit, 1e18). The two USDC tokens are treated as 1:1.
///         requestSupply, requestWithdraw and totalAssets, which MultichainAdapter calls without try inside the ROUTE
///         delivery tx, do not revert on any condition this contract creates (except when a token transfer itself
///         fails): a revert would stop that delivery and the round.
///         Roles: owner (everything), trader (orders, conversion, price, settlement), keeper (settlement only, for when
///         the trader is down), controller (MultichainAdapter).
/// @dev    Use only behind Proxy1967 (initialize's msg.sender = owner). The three tokens must have the same decimals; the
///         price unit relies on it. Append storage only at the end.
contract EtherfuseAdapter is Initializable, IAdapter {
    using SafeERC20 for IERC20;

    uint16 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;
    uint8 public constant SIDE_BUY = 1;
    uint8 public constant SIDE_SELL = 2;
    uint8 public constant TO_USDC = 0;  // convert: product asset -> settlement USDC (to prepare a buy)
    uint8 public constant TO_ASSET = 1; // convert: settlement USDC -> product asset (to prepare tickets)
    /// @notice Cap on unclaimed tickets; must equal MultichainAdapter.MAX_OPEN_TICKETS. At that count MultichainAdapter only
    ///         tries SYNC withdrawals and reverts the whole withdrawal on an ASYNC answer. A larger cap here would answer
    ///         ASYNC at that point and could not even pay the free cash.
    uint256 public constant MAX_TICKETS = 32;
    uint256 internal constant FEED_GAS = 100_000; // gas passed to the price feed call, so a feed cannot use up the delivery tx's gas
    /// @notice Price cap; at or below it, bondsBooked × price does not overflow (up to 1e47 bonds).
    uint256 public constant MAX_PRICE = 1e30;
    uint256 internal constant MAX_FEED_ANSWER = 1e40; // limit at which feed answer × 1e18 does not overflow

    struct Order { bytes16 id; uint8 side; uint256 amount; address depositAddr; uint64 fundedAt; uint256 minIn; }
    struct Ticket { uint256 id; uint256 amount; }

    // ── config ──
    address public owner;
    address public pendingOwner;
    address public controller; // the product's MultichainAdapter; set once
    mapping(address => bool) public isTrader;
    mapping(address => bool) public isKeeper;
    IERC20 public assetToken; // product asset
    IERC20 public usdc;       // Etherfuse settlement USDC (may equal the product asset; then there is no conversion)
    IERC20 public bond;
    IUsdcConverter public converter;
    uint256 public maxOrder;        // limit per buy (settlement USDC)
    uint256 public maxOrderBonds;   // limit per sell (bond amount), independent of the price
    uint16 public maxConvertFeeBps; // share that may be lost in a conversion
    uint16 public minArrivalBps;    // minimum arrival share needed to settle (against the expected amount at the order's price); 0 blocks orders
    uint16 public maxPriceMoveBps;  // limit of one trader price update (against the previous price); 0 means the trader cannot change the price
    uint32 public minPriceInterval; // minimum time between trader price updates (seconds)
    uint32 public maxFeedAge;       // alert threshold; does not block valuation
    address public priceFeed;       // Chainlink-style feed; 0 = price posted by the trader
    uint256 internal _feedUnit;     // size of a feed value of 1.0 (10 ** decimals)
    uint256 public price;           // settlement USDC per bond base unit, 1e18
    uint64 public priceAt;

    // ── books ──
    uint256 public cashBooked;  // product asset; used for ticket payouts and withdrawals
    uint256 public usdcBooked;  // settlement USDC: waiting for a buy, or sale proceeds not yet converted (unused when the asset is the same)
    uint256 public bondsBooked;
    uint256 public owed;        // sum of tickets
    Order public order;         // open order (side 0 = none)
    Ticket[] internal _tickets; // in the order they were made
    uint256 public nextTicket;  // next ticket id (from 1)

    // ── limits (appended) ──
    uint256 public lossBooked;     // running total of what orders returned short of the expected amount (settlement USDC value)
    uint256 public maxLoss;        // once lossBooked reaches this, no new order is accepted; 0 = orders stopped
    uint256 public orderExpected;  // expected arrival of the open order (buy = bonds, sell = settlement USDC); basis of the loss
    uint256 public minPrice;       // range of prices used, for both trader prices and feed values. maxPrice 0 = unset (trader updates and feed values refused)
    uint256 public maxPrice;
    uint256 public strayUsdc;      // off-book balance already present when the open order was placed; subtracted from its arrival
    uint256 public strayBonds;
    uint256 public dust;           // when the remaining bonds and settlement USDC are worth this or less, there is nothing left to sell

    event Supplied(uint256 amount, bytes32 indexed ref);
    event WithdrawRequested(uint256 indexed ticket, uint256 amount, uint256 paidNow, bytes32 indexed ref);
    event Claimed(uint256 indexed ticket, uint256 amount, uint256 paid);
    event Converted(uint8 dir, uint256 amount, uint256 out);
    event OrderFunded(bytes16 indexed id, uint8 side, uint256 amount, address depositAddr);
    event OrderSettled(bytes16 indexed id, uint8 side, uint256 usdcIn, uint256 bondsIn);
    event OrderAbandoned(bytes16 indexed id, uint8 side, uint256 amount, uint256 usdcIn, uint256 bondsIn);
    event PriceSet(uint256 price, uint64 at);
    event TraderSet(address indexed trader, bool enabled);
    event KeeperSet(address indexed keeper, bool enabled);
    event ConfigSet(uint256 maxOrder, uint256 maxOrderBonds, uint16 maxConvertFeeBps, uint16 minArrivalBps, uint32 minPriceInterval, uint16 maxPriceMoveBps);
    event PriceFeedSet(address feed, uint32 maxFeedAge);
    event ConverterSet(address converter);
    event ControllerSet(address controller);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event Swept(address indexed token, address indexed to, uint256 amount);
    event LossBooked(bytes16 indexed id, uint256 loss, uint256 total);
    event LossCapSet(uint256 maxLoss);
    event PriceBoundsSet(uint256 minPrice, uint256 maxPrice);
    event DustSet(uint256 dust);
    event StrayBooked(uint256 usdcIn, uint256 bondsIn);

    error NotOwner();
    error NotPendingOwner();
    error NotController();
    error NotTrader();
    error NotKeeper();
    error ControllerLocked();
    error OrderOpen();
    error NoOrder();
    error NothingArrived();
    /// @dev got and min are settlement USDC values at the order's price, not bond amounts even for a buy (only an older
    ///      order without orderExpected uses amounts).
    error ArrivalShort(uint256 got, uint256 min);
    error OverMaxOrder();
    error NotEnoughBooked();
    error TicketNotReady(uint256 id);
    error PriceTooSoon();
    error PriceMoveTooLarge();
    error FeedSet();
    error ConvertShort();
    error NoConverter();
    error DecimalsMismatch();
    error ZeroAddress();
    error BadValue();
    error LossCapReached();
    error PriceOutOfBounds();
    error BadDepositAddr();

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }
    modifier onlyController() { if (msg.sender != controller) revert NotController(); _; }
    modifier onlyTrader() { if (!isTrader[msg.sender] && msg.sender != owner) revert NotTrader(); _; }

    constructor() { _disableInitializers(); } // the implementation is not used directly; only behind Proxy1967

    /// @param converter_ Converter used when the product asset and settlement USDC differ. 0 when they are the same.
    /// @param price_     Initial price; the reference for the trader's price limits.
    function initialize(
        address asset_, address usdc_, address bond_, address converter_,
        uint256 maxOrder_, uint256 maxOrderBonds_, uint256 price_, uint32 minPriceInterval_, uint16 maxPriceMoveBps_
    ) external initializer {
        if (asset_ == address(0) || usdc_ == address(0) || bond_ == address(0)) revert ZeroAddress();
        uint8 d = IERC20Metadata(asset_).decimals();
        if (IERC20Metadata(usdc_).decimals() != d || IERC20Metadata(bond_).decimals() != d) revert DecimalsMismatch();
        if (price_ == 0 || price_ > MAX_PRICE || maxPriceMoveBps_ == 0 || bond_ == asset_ || bond_ == usdc_) revert BadValue();
        if (asset_ != usdc_ && converter_ == address(0)) revert NoConverter();
        owner = msg.sender;
        (assetToken, usdc, bond) = (IERC20(asset_), IERC20(usdc_), IERC20(bond_));
        converter = IUsdcConverter(asset_ == usdc_ ? address(0) : converter_);
        (maxOrder, maxOrderBonds, minPriceInterval, maxPriceMoveBps) = (maxOrder_, maxOrderBonds_, minPriceInterval_, maxPriceMoveBps_);
        (price, priceAt, nextTicket) = (price_, uint64(block.timestamp), 1);
        emit PriceSet(price_, uint64(block.timestamp));
    }

    // ──────────────────────────────────────────────────────────────
    // owner
    // ──────────────────────────────────────────────────────────────

    /// @notice The controller (the product's MultichainAdapter) is set once; if it could change, the owner could point it
    ///         at itself and take the funds.
    function setController(address c) external onlyOwner {
        if (controller != address(0)) revert ControllerLocked();
        if (c == address(0)) revert ZeroAddress();
        controller = c;
        emit ControllerSet(c);
    }
    function setTrader(address t, bool enabled) external onlyOwner { isTrader[t] = enabled; emit TraderSet(t, enabled); }
    function setKeeper(address k, bool enabled) external onlyOwner { isKeeper[k] = enabled; emit KeeperSet(k, enabled); }

    /// @notice Sets the limits. With maxOrder = maxOrderBonds = 0 no new order can be placed (stop in an incident).
    ///         minArrivalBps and maxPriceMoveBps refuse 0: 0 would mean "no check", letting a small arrival close an order
    ///         or the price change in one step.
    function setConfig(uint256 maxOrder_, uint256 maxOrderBonds_, uint16 maxConvertFeeBps_, uint16 minArrivalBps_, uint32 minPriceInterval_, uint16 maxPriceMoveBps_) external onlyOwner {
        if (maxConvertFeeBps_ > BPS || minArrivalBps_ > BPS || minArrivalBps_ == 0 || maxPriceMoveBps_ == 0) revert BadValue();
        (maxOrder, maxOrderBonds, maxConvertFeeBps, minArrivalBps, minPriceInterval, maxPriceMoveBps) =
            (maxOrder_, maxOrderBonds_, maxConvertFeeBps_, minArrivalBps_, minPriceInterval_, maxPriceMoveBps_);
        emit ConfigSet(maxOrder_, maxOrderBonds_, maxConvertFeeBps_, minArrivalBps_, minPriceInterval_, maxPriceMoveBps_);
    }

    /// @notice Sets the cumulative loss cap and resets the running total to 0. This is also how orders stopped at the cap
    ///         are reopened. The cap is checked before an order is placed and the loss is recorded when the order closes,
    ///         so the real ceiling is maxLoss + one order (maxOrder, or maxOrderBonds × price). Fees of normal orders
    ///         accumulate too; conversion losses are not included.
    ///         The gap of an order placed at a price worse than the middle of the price range is also added when the
    ///         order is placed (fundOrder).
    function setLossCap(uint256 maxLoss_) external onlyOwner {
        (maxLoss, lossBooked) = (maxLoss_, 0);
        emit LossCapSet(maxLoss_);
    }

    /// @notice Price range. Trader prices must be inside it, and a feed value outside it falls back to the stored price.
    ///         fundOrder adds the gap of an order placed at a price worse than the middle of the range to the loss total
    ///         (lossBooked), so the middle is kept at the market price. If the market moves away from the middle, normal
    ///         orders accumulate by that much too, and the owner moves the range.
    function setPriceBounds(uint256 minPrice_, uint256 maxPrice_) external onlyOwner {
        if (minPrice_ == 0 || minPrice_ > maxPrice_ || maxPrice_ > MAX_PRICE) revert BadValue();
        // If the stored price is outside the range, the trader may not reach the range within one step; the owner aligns it first with setPrice.
        if (price < minPrice_ || price > maxPrice_) revert PriceOutOfBounds();
        (minPrice, maxPrice) = (minPrice_, maxPrice_);
        emit PriceBoundsSet(minPrice_, maxPrice_);
    }

    /// @notice Remaining value at which there is nothing left to sell, so the last ticket closes even when bonds too small
    ///         to sell remain on the books.
    function setDust(uint256 dust_) external onlyOwner { dust = dust_; emit DustSet(dust_); }

    /// @notice Books off-book settlement USDC and bonds, only while no order is open. Used when the fill of an order closed
    ///         with abandonOrder arrives late. The valuation rises by that much. lossBooked does not decrease; to undo that
    ///         order's loss, call setLossCap again.
    function bookStray() external onlyOwner {
        if (order.side != 0) revert OrderOpen();
        (uint256 usdcIn, uint256 bondsIn) = _book();
        emit StrayBooked(usdcIn, bondsIn);
    }

    /// @notice Sets the price feed (0 = back to trader prices). While a feed is set, the trader cannot post prices.
    function setPriceFeed(address feed, uint32 maxFeedAge_) external onlyOwner {
        _feedUnit = feed == address(0) ? 0 : 10 ** uint256(IFeed(feed).decimals());
        (priceFeed, maxFeedAge) = (feed, maxFeedAge_);
        emit PriceFeedSet(feed, maxFeedAge_);
    }

    /// @notice Replaces the converter; only for adapters whose product asset and settlement USDC differ.
    function setConverter(address c) external onlyOwner {
        if (address(usdc) == address(assetToken) || c == address(0)) revert NoConverter();
        converter = IUsdcConverter(c);
        emit ConverterSet(c);
    }

    function transferOwnership(address newOwner) external onlyOwner { pendingOwner = newOwner; emit OwnershipTransferStarted(owner, newOwner); }
    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        (owner, pendingOwner) = (msg.sender, address(0));
    }

    /// @notice Closes an order that will not come back: books only what arrived, and the rest leaves the valuation (a loss).
    function abandonOrder() external onlyOwner {
        Order memory o = order;
        if (o.side == 0) revert NoOrder();
        (uint256 usdcIn, uint256 bondsIn) = _book();
        emit OrderAbandoned(o.id, o.side, o.amount, usdcIn, bondsIn);
    }

    /// @notice Takes out off-book balance (tokens sent in directly), only while no order is open. With an open order that
    ///         balance may be its fill.
    function sweep(address token, address to) external onlyOwner returns (uint256 amount) {
        if (order.side != 0) revert OrderOpen();
        if (to == address(0)) revert ZeroAddress();
        uint256 bal = IERC20(token).balanceOf(address(this));
        uint256 booked = _bookedOf(token);
        amount = bal > booked ? bal - booked : 0;
        if (amount > 0) IERC20(token).safeTransfer(to, amount);
        emit Swept(token, to, amount);
    }

    // ──────────────────────────────────────────────────────────────
    // IAdapter (controller)
    // ──────────────────────────────────────────────────────────────

    function name() external view returns (string memory) { return string.concat("Etherfuse ", IERC20Metadata(address(bond)).symbol()); }
    function asset() external view returns (address) { return address(assetToken); }

    /// @notice Takes the funds and books them (SYNC). No other check or external call.
    function requestSupply(uint256 assets, bytes32 requestId, address, address) external onlyController returns (uint256, SettleMode) {
        assetToken.safeTransferFrom(msg.sender, address(this), assets);
        cashBooked += assets;
        emit Supplied(assets, requestId);
        return (0, SettleMode.SYNC);
    }

    /// @notice Pays from free cash right away and leaves the shortfall as a ticket. With no ticket slot left or nothing left
    ///         to sell, pays what it can and answers SYNC; MultichainAdapter remembers the unpaid part (payoutOwed) and
    ///         withdraws it again.
    function requestWithdraw(uint256 assets, bytes32 requestId, address, address) external onlyController returns (uint256 reqId, SettleMode mode, uint256 realized) {
        uint256 free = freeCash();
        uint256 pay = assets < free ? assets : free;
        if (pay > 0) {
            cashBooked -= pay;
            assetToken.safeTransfer(msg.sender, pay);
        }
        uint256 rest = assets - pay;
        // With nothing left to sell no ticket is made: it would close paying 0 and the same amount would become a ticket again every round.
        if (rest == 0 || _tickets.length >= MAX_TICKETS || _exhausted()) {
            emit WithdrawRequested(0, 0, pay, requestId);
            return (0, SettleMode.SYNC, pay);
        }
        reqId = nextTicket++;
        _tickets.push(Ticket(reqId, rest));
        owed += rest;
        emit WithdrawRequested(reqId, rest, pay, requestId);
        return (reqId, SettleMode.ASYNC, rest);
    }

    /// @notice Ready when booked cash covers this ticket and all tickets before it. When there is nothing left to sell
    ///         (_exhausted), the first ticket counts as ready even if cash is short, and claim pays the remaining cash and
    ///         closes it. If selling all bonds still cannot cover the ticket (sell fees or a price drop), the ticket would
    ///         otherwise never close.
    function isReady(uint256 reqId) public view returns (bool) {
        uint256 due;
        for (uint256 i = 0; i < _tickets.length; i++) {
            due += _tickets[i].amount;
            if (_tickets[i].id == reqId) return cashBooked >= due || (i == 0 && _exhausted());
        }
        return false;
    }

    /// @notice Pays and removes the ticket with that id (it need not be the first; MultichainAdapter calls isReady then
    ///         claim per id). Returns the amount paid. Only the first ticket with nothing left to sell pays less than its
    ///         amount.
    function claim(uint256 reqId) public onlyController returns (uint256 paid) {
        if (!isReady(reqId)) revert TicketNotReady(reqId);
        uint256 n = _tickets.length;
        uint256 i;
        while (_tickets[i].id != reqId) i++;
        uint256 amount = _tickets[i].amount;
        for (; i + 1 < n; i++) _tickets[i] = _tickets[i + 1]; // keeps the order
        _tickets.pop();
        owed -= amount;
        paid = amount < cashBooked ? amount : cashBooked;
        cashBooked -= paid;
        if (paid > 0) assetToken.safeTransfer(msg.sender, paid);
        emit Claimed(reqId, amount, paid);
    }

    function claimBatch(uint256[] calldata reqIds) external returns (uint256 total) {
        for (uint256 i = 0; i < reqIds.length; i++) total += claim(reqIds[i]);
    }

    function pendingRequests() external view returns (uint256[] memory) { return _open(); }
    function pendingWithdraws() external view returns (uint256[] memory) { return _open(); }
    function pendingSupplies() external pure returns (uint256[] memory) { return new uint256[](0); } // supply is SYNC

    function _open() internal view returns (uint256[] memory ids) {
        ids = new uint256[](_tickets.length);
        for (uint256 i = 0; i < ids.length; i++) ids[i] = _tickets[i].id;
    }

    // ──────────────────────────────────────────────────────────────
    // trader
    // ──────────────────────────────────────────────────────────────

    /// @notice Posts the price (the trader only while no feed is set). For the trader, minPriceInterval must have passed
    ///         since the last update, and the price must be within maxPriceMoveBps of the previous price and within
    ///         minPrice to maxPrice. The owner has no limit other than MAX_PRICE, to correct an incident.
    function setPrice(uint256 p) external onlyTrader {
        // The owner can fix the stored price even with a feed set: valuation falls back to it when the feed value is out of range.
        if (priceFeed != address(0) && msg.sender != owner) revert FeedSet();
        if (p == 0 || p > MAX_PRICE) revert BadValue();
        if (msg.sender != owner) {
            if (block.timestamp < uint256(priceAt) + minPriceInterval) revert PriceTooSoon();
            if (p < minPrice || p > maxPrice) revert PriceOutOfBounds();
            uint256 old = price;
            if ((p > old ? p - old : old - p) * BPS > old * maxPriceMoveBps) revert PriceMoveTooLarge();
        }
        (price, priceAt) = (p, uint64(block.timestamp));
        emit PriceSet(p, uint64(block.timestamp));
    }

    /// @notice Converts between the product asset and settlement USDC. TO_USDC only within free cash (ticket amounts are
    ///         not converted). The amount received is measured by the balance change.
    function convert(uint8 dir, uint256 amount, uint256 minOut) external onlyTrader returns (uint256 out) {
        IUsdcConverter c = converter;
        if (address(c) == address(0)) revert NoConverter();
        if (dir > TO_ASSET || amount == 0) revert BadValue();
        if (minOut * BPS < amount * (BPS - maxConvertFeeBps)) revert ConvertShort();
        (IERC20 from, IERC20 to) = dir == TO_USDC ? (assetToken, usdc) : (usdc, assetToken);
        if (dir == TO_USDC) {
            if (amount > freeCash()) revert NotEnoughBooked();
            cashBooked -= amount;
        } else {
            if (amount > usdcBooked) revert NotEnoughBooked();
            usdcBooked -= amount;
        }
        uint256 b0 = to.balanceOf(address(this));
        from.forceApprove(address(c), amount);
        c.convert(address(from), address(to), amount, minOut);
        from.forceApprove(address(c), 0);
        out = to.balanceOf(address(this)) - b0;
        if (out < minOut) revert ConvertShort();
        if (dir == TO_USDC) usdcBooked += out; else cashBooked += out;
        emit Converted(dir, amount, out);
    }

    /// @notice Funds an order: sends settlement USDC (buy) or bonds (sell) to the deposit address Etherfuse gave. Only one
    ///         order is open at a time. A buy is at most maxOrder (USDC), a sell at most maxOrderBonds (bond amount); the
    ///         sell limit is not tied to the price.
    function fundOrder(bytes16 id, uint8 side, uint256 amount, address depositAddr) external onlyTrader {
        if (order.side != 0) revert OrderOpen();
        if (depositAddr == address(0)) revert ZeroAddress();
        // Sending to this contract, the controller or the converter would move funds off the books or into another party's balance.
        if (depositAddr == address(this) || depositAddr == controller || depositAddr == address(converter)) revert BadDepositAddr();
        if (amount == 0 || minArrivalBps == 0 || (side != SIDE_BUY && side != SIDE_SELL)) revert BadValue();
        if (lossBooked >= maxLoss) revert LossCapReached();
        if (maxPrice == 0) revert PriceOutOfBounds(); // without a range the middle is 0 and the whole buy would be booked as loss; an unset range = stopped
        (strayUsdc, strayBonds) = _arrived(); // off-book balance present before the order; not counted as this order's arrival
        uint256 p = _price();
        // An order placed at a price worse than the middle of the price range books the gap as loss when placed, so moving
        // the price to the edge of the range and repeating orders accumulates and stops at the cap. If the market is away
        // from the middle, normal orders accumulate too.
        uint256 mid = (minPrice + maxPrice) / 2;
        uint256 skew = side == SIDE_BUY ? (p > mid ? amount * (p - mid) / p : 0) : (p < mid ? amount * (mid - p) / WAD : 0);
        if (skew > 0) {
            lossBooked += skew;
            emit LossBooked(id, skew, lossBooked);
        }
        uint256 expected;
        if (side == SIDE_BUY) {
            if (amount > maxOrder) revert OverMaxOrder();
            if (_single()) {
                if (amount > freeCash()) revert NotEnoughBooked();
                cashBooked -= amount;
            } else {
                if (amount > usdcBooked) revert NotEnoughBooked();
                usdcBooked -= amount;
            }
            expected = amount * WAD / p; // bonds to receive
            usdc.safeTransfer(depositAddr, amount);
        } else {
            if (amount > maxOrderBonds) revert OverMaxOrder();
            if (amount > bondsBooked) revert NotEnoughBooked();
            bondsBooked -= amount;
            expected = amount * p / WAD; // USDC to receive
            bond.safeTransfer(depositAddr, amount);
        }
        uint256 minIn = expected * minArrivalBps / BPS;
        if (minIn == 0) revert BadValue(); // an order whose expected amount rounds to 0 can be neither arrival-checked nor loss-booked
        order = Order(id, side, amount, depositAddr, uint64(block.timestamp), minIn);
        orderExpected = expected;
        emit OrderFunded(id, side, amount, depositAddr);
    }

    /// @notice Books the fill and closes the order (trader, keeper or owner). Arrival = balance − books − off-book balance
    ///         present before the order. The arrival's value (fill + refund) must be at least the minimum share set at the
    ///         order, so an order cannot be closed after sending only a small amount. An order partly filled and partly
    ///         refunded closes if the two together reach that share. An order with less arrived closes only through the
    ///         owner's abandonOrder.
    function settleOrder() external {
        if (!isTrader[msg.sender] && !isKeeper[msg.sender] && msg.sender != owner) revert NotKeeper();
        Order memory o = order;
        if (o.side == 0) revert NoOrder();
        (uint256 usdcIn, uint256 bondsIn) = _arrived();
        if (usdcIn == 0 && bondsIn == 0) revert NothingArrived();
        uint256 expected = orderExpected;
        if (expected > 0) {
            // The value of fill and refund together is at least (minIn / expected) of the value sent; both are fixed at the order.
            (uint256 sent, uint256 got) = _result(o, usdcIn, bondsIn, expected);
            if (got * expected < sent * o.minIn) revert ArrivalShort(got, sent * o.minIn / expected);
        } else {
            // An order placed before this field existed: the earlier rule as is
            (uint256 got, uint256 back) = o.side == SIDE_BUY ? (bondsIn, usdcIn) : (usdcIn, bondsIn);
            if (got < o.minIn && back * BPS < o.amount * minArrivalBps) revert ArrivalShort(got, o.minIn);
        }
        _book();
        emit OrderSettled(o.id, o.side, usdcIn, bondsIn);
    }

    // ──────────────────────────────────────────────────────────────
    // valuation and views
    // ──────────────────────────────────────────────────────────────

    /// @notice Books + the open order's value. Off-book balance while no order is open is not counted.
    function totalAssets() public view returns (uint256) {
        uint256 p = _price();
        return cashBooked + usdcBooked + bondsBooked * p / WAD + _orderValue(p);
    }

    /// @notice Breakdown per asset for the settlement record; the sum = totalAssets. The open order's value goes to the asset
    ///         to be received (buy -> bonds, sell -> settlement USDC).
    function assetPositions() external view returns (MsgCodec.AssetPosition[] memory pos) {
        uint256 p = _price();
        uint256 flight = _orderValue(p);
        uint8 side = order.side;
        uint256 bondValue = bondsBooked * p / WAD + (side == SIDE_BUY ? flight : 0);
        uint256 usdcValue = usdcBooked + (side == SIDE_SELL ? flight : 0);
        bool single = _single();
        pos = new MsgCodec.AssetPosition[](single ? 2 : 3);
        pos[0] = MsgCodec.AssetPosition(address(assetToken), cashBooked + (single ? usdcValue : 0), WAD, cashBooked + (single ? usdcValue : 0), true);
        if (!single) pos[1] = MsgCodec.AssetPosition(address(usdc), usdcValue, WAD, usdcValue, true);
        pos[single ? 1 : 2] = MsgCodec.AssetPosition(address(bond), bondValue * WAD / p, p, bondValue, true);
    }

    /// @notice Booked cash not tied to tickets: the amount that can be paid right away or used to prepare a buy.
    function freeCash() public view returns (uint256) { return cashBooked > owed ? cashBooked - owed : 0; }

    /// @notice Age of the price in use (seconds). With a feed, measured from the feed's update time; uint256 max if it
    ///         cannot be read.
    function priceAge() external view returns (uint256) {
        if (priceFeed == address(0)) return block.timestamp - priceAt;
        (bool ok, , uint256 at) = _readFeed();
        return ok && at <= block.timestamp ? block.timestamp - at : type(uint256).max;
    }

    function ticketCount() external view returns (uint256) { return _tickets.length; }
    function tickets() external view returns (Ticket[] memory) { return _tickets; }

    /// @notice State the trader reads in one call: books, ticket total, free cash, price and the open order.
    function state() external view returns (uint256 cash, uint256 usdc_, uint256 bonds, uint256 owed_, uint256 free, uint256 price_, Order memory order_) {
        return (cashBooked, usdcBooked, bondsBooked, owed, freeCash(), _price(), order);
    }

    // ──────────────────────────────────────────────────────────────
    // internal
    // ──────────────────────────────────────────────────────────────

    /// @dev Whether the product asset and settlement USDC are the same token; then usdcBooked is unused and only cashBooked counts.
    function _single() internal view returns (bool) { return address(usdc) == address(assetToken); }

    /// @dev Nothing left to sell: no open order, and the remaining bonds and settlement USDC are worth dust or less.
    function _exhausted() internal view returns (bool) { return order.side == 0 && bondsBooked * _price() / WAD + usdcBooked <= dust; }

    function _bookedOf(address token) internal view returns (uint256) {
        if (token == address(assetToken)) return cashBooked;
        if (token == address(usdc)) return usdcBooked;
        if (token == address(bond)) return bondsBooked;
        return 0;
    }

    /// @dev Balance above the books: the open order's fill (or tokens sent in directly meanwhile). With an open order, the
    ///      off-book balance present before the order (strayUsdc, strayBonds) is subtracted. With no order both are 0.
    function _arrived() internal view returns (uint256 usdcIn, uint256 bondsIn) {
        uint256 ub = (_single() ? cashBooked : usdcBooked) + strayUsdc;
        uint256 bb = bondsBooked + strayBonds;
        uint256 u = usdc.balanceOf(address(this));
        uint256 b = bond.balanceOf(address(this));
        usdcIn = u > ub ? u - ub : 0;
        bondsIn = b > bb ? b - bb : 0;
    }

    /// @dev Books the arrival and closes the order. If there was an order, adds what came back short of the expected amount
    ///      to lossBooked: the value sent minus the arrival (the asset to be received counted as a share of the expected
    ///      amount, sent assets returned counted as is). Based on the order's price, so later price changes do not alter it.
    function _book() internal returns (uint256 usdcIn, uint256 bondsIn) {
        Order memory o = order;
        (usdcIn, bondsIn) = _arrived();
        uint256 expected = orderExpected;
        if (o.side != 0 && expected > 0) {
            (uint256 sent, uint256 got) = _result(o, usdcIn, bondsIn, expected);
            if (sent > got) {
                lossBooked += sent - got;
                emit LossBooked(o.id, sent - got, lossBooked);
            }
        }
        if (_single()) cashBooked += usdcIn; else usdcBooked += usdcIn;
        bondsBooked += bondsIn;
        delete order;
        (orderExpected, strayUsdc, strayBonds) = (0, 0, 0);
    }

    /// @dev The order's value sent and value returned (in settlement USDC, at the order's price).
    ///      Buy: USDC sent = o.amount, bonds to receive = expected. Sell: bonds sent = o.amount, USDC to receive = expected.
    function _result(Order memory o, uint256 usdcIn, uint256 bondsIn, uint256 expected) internal pure returns (uint256 sent, uint256 got) {
        return o.side == SIDE_BUY
            ? (o.amount, usdcIn + _min(bondsIn, expected) * o.amount / expected)
            : (expected, usdcIn + _min(bondsIn, o.amount) * expected / o.amount);
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) { return a < b ? a : b; }

    /// @dev The open order's value = the larger of the in-flight value (buy: USDC sent at face, sell: bonds sent × price)
    ///      and the arrival's value. Counting only the arrival would let anyone lower the valuation by the order amount
    ///      just by sending a few tokens while the order is open.
    function _orderValue(uint256 p) internal view returns (uint256) {
        Order memory o = order;
        if (o.side == 0) return 0;
        uint256 flight = o.side == SIDE_BUY ? o.amount : o.amount * p / WAD;
        (uint256 usdcIn, uint256 bondsIn) = _arrived();
        uint256 arrived = usdcIn + bondsIn * p / WAD;
        return arrived > flight ? arrived : flight;
    }

    /// @dev Price used for valuation: the feed value when a feed is set and readable, otherwise the last stored price.
    ///      Never reverts. Uses stale values too (priceAge is for alerts).
    function _price() internal view returns (uint256) {
        if (priceFeed == address(0)) return price;
        (bool ok, uint256 p, ) = _readFeed();
        return ok ? p : price;
    }

    /// @dev Reads the feed's latestRoundData with a gas cap. ok = false on failure, a short response, a value of 0 or less,
    ///      or a price outside the range. All five values are decoded as wide types; decoding as uint80 would revert on a
    ///      response with high bits set.
    function _readFeed() internal view returns (bool ok, uint256 p, uint256 at) {
        (bool success, bytes memory r) = priceFeed.staticcall{ gas: FEED_GAS }(abi.encodeWithSelector(IFeed.latestRoundData.selector));
        if (!success || r.length < 160) return (false, 0, 0);
        (, int256 answer, , uint256 updatedAt, ) = abi.decode(r, (uint256, int256, uint256, uint256, uint256));
        if (answer <= 0 || uint256(answer) > MAX_FEED_ANSWER) return (false, 0, 0);
        p = uint256(answer) * WAD / _feedUnit;
        return (p >= minPrice && p <= maxPrice && p > 0, p, updatedAt);
    }
}

/// @notice Chainlink-style price feed.
interface IFeed {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}
