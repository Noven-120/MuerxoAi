// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

// ─────────────────────────────────────────────────────────────────────────────
// OpenZeppelin v5 imports
// ─────────────────────────────────────────────────────────────────────────────
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";

// ─────────────────────────────────────────────────────────────────────────────
// Utils: 2-step ownable + bps helper
// ─────────────────────────────────────────────────────────────────────────────
contract Ownable2Steps {
    address public owner;
    address public pendingOwner;

    event OwnershipTransferStarted(address indexed currentOwner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    constructor(address _owner) { owner = _owner; emit OwnershipTransferred(address(0), _owner); }

    modifier onlyOwner(){ require(msg.sender == owner, "not owner"); _; }

    function transferOwnership(address _pending) external onlyOwner {
        pendingOwner = _pending; emit OwnershipTransferStarted(owner, _pending);
    }
    function acceptOwnership() external {
        require(msg.sender == pendingOwner, "not pending");
        address prev = owner; owner = pendingOwner; pendingOwner = address(0);
        emit OwnershipTransferred(prev, owner);
    }
}

library Bps {
    uint256 internal constant BPS_DEN = 10_000; // 100%
    function part(uint256 amount, uint256 bps) internal pure returns (uint256) {
        return amount * bps / Bps.BPS_DEN;
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// MRXToken — BEP20 (no transfer tax) + policy mint/burn + 24h tx counter
// ─────────────────────────────────────────────────────────────────────────────
// ─────────────────────────────────────────────────────────────────────────────
// MRXToken — ERC20 (OZ v5) dengan policy mint/burn & hitung tx per 24 jam
// ─────────────────────────────────────────────────────────────────────────────
contract MRXToken is ERC20, AccessControl, Pausable {
    using Bps for uint256;

    bytes32 public constant MONETARY_POLICY_ROLE = keccak256("MONETARY_POLICY_ROLE");

    // windowed transfer metrics (24h aligned)
    uint64  public currentWindow;    // floor(block.timestamp / 1 days)
    uint64  public previousWindow;   // last completed window id
    uint256 public txCountCurrent;   // transfer (excl. mint/burn) di window aktif
    uint256 public txCountPrevious;  // transfer di window sebelumnya

    event PolicyMint(address indexed to, uint256 amount);
    event PolicyBurn(address indexed from, uint256 amount);

    constructor(address admin_) ERC20("MuerxoAI", "MRX") {
        _grantRole(DEFAULT_ADMIN_ROLE, admin_);
        currentWindow = uint64(block.timestamp / 1 days);
    }

    // policy-controlled mint/burn
    function policyMint(address to, uint256 amount) external onlyRole(MONETARY_POLICY_ROLE) {
        _mint(to, amount);
        emit PolicyMint(to, amount);
    }

    function policyBurnFrom(address from, uint256 amount) external onlyRole(MONETARY_POLICY_ROLE) {
        _burn(from, amount);
        emit PolicyBurn(from, amount);
    }

    // helper: roll window & hitung transfer normal (bukan mint/burn)
    function _rollAndCount(address from, address to) internal {
        uint64 w = uint64(block.timestamp / 1 days);
        if (w != currentWindow) {
            previousWindow   = currentWindow;
            currentWindow    = w;
            txCountPrevious  = txCountCurrent;
            txCountCurrent   = 0;
        }
        if (from != address(0) && to != address(0)) {
            unchecked { txCountCurrent += 1; }
        }
    }

    // OZ v5: taruh check pause & counter di transfer/transferFrom
    function transfer(address to, uint256 amount) public override returns (bool) {
        require(!paused(), "MRX: paused");
        bool ok = super.transfer(to, amount);
        if (ok) _rollAndCount(msg.sender, to);
        return ok;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        require(!paused(), "MRX: paused");
        bool ok = super.transferFrom(from, to, amount);
        if (ok) _rollAndCount(from, to);
        return ok;
    }

    function pause()   external onlyRole(DEFAULT_ADMIN_ROLE) { _pause(); }
    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) { _unpause(); }
}


// ─────────────────────────────────────────────────────────────────────────────
// Staking — single-asset staking + epoch rewards via notifyReward
// ─────────────────────────────────────────────────────────────────────────────
contract Staking is ReentrancyGuard, Ownable2Steps {
    using SafeERC20 for IERC20;

    IERC20 public immutable MRX;
    uint256 public totalStaked;

    mapping(address => uint256) public balanceOf;

    // reward accounting (Synthetix-style; rewards pushed via notifyReward)
    uint256 public rewardPerTokenStored; // 1e18 scaled
    mapping(address => uint256) public userRewardPerTokenPaid;
    mapping(address => uint256) public rewards;

    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 amount);
    event RewardNotified(uint256 amount);

    constructor(address owner_, IERC20 mrx) Ownable2Steps(owner_) { MRX = mrx; }

    function _updateReward(address account) internal {
        if (account != address(0)) {
            rewards[account] = earned(account);
            userRewardPerTokenPaid[account] = rewardPerTokenStored;
        }
    }

    function earned(address account) public view returns (uint256) {
        uint256 paid = userRewardPerTokenPaid[account];
        uint256 due  = (balanceOf[account] * (rewardPerTokenStored - paid)) / 1e18;
        return rewards[account] + due;
    }

    function stake(uint256 amount) external nonReentrant {
        require(amount > 0, "amount=0");
        _updateReward(msg.sender);
        totalStaked += amount;
        balanceOf[msg.sender] += amount;
        MRX.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        require(amount > 0, "amount=0");
        _updateReward(msg.sender);
        require(balanceOf[msg.sender] >= amount, "insufficient");
        balanceOf[msg.sender] -= amount;
        totalStaked -= amount;
        MRX.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function claim() public nonReentrant {
        _updateReward(msg.sender);
        uint256 reward = rewards[msg.sender];
        if (reward > 0) {
            rewards[msg.sender] = 0;
            MRX.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function exit() external { withdraw(balanceOf[msg.sender]); claim(); }

    // MonetaryPolicy pushes reward here then calls notifyReward(amount)
    function notifyReward(uint256 amount) external nonReentrant {
        require(amount > 0, "amount=0");
        if (totalStaked > 0) {
            rewardPerTokenStored += (amount * 1e18) / totalStaked;
        }
        emit RewardNotified(amount);
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// MonetaryPolicy — emissions, AIx, inactivity burn, fee pool, governance
// ─────────────────────────────────────────────────────────────────────────────
contract MonetaryPolicy is ReentrancyGuard, Ownable2Steps, AccessControl {
    using SafeERC20 for IERC20; using Bps for uint256;

    bytes32 public constant GOVERNOR_ROLE = keccak256("GOVERNOR_ROLE");

    MRXToken public immutable MRX;
    address   public treasury;   // multisig/treasury

    // linked contracts
    address   public gateway;
    Staking   public staking;

    // emission + AIx params
    uint256 public epochLength = 1 hours;
    uint256 public E_base_per_day = 100_000 * 1e18; // default
    uint256 public AIx_min = 1_000;
    uint256 public w1 = 3; // payers weight
    uint256 public w2 = 1; // token transfers weight
    uint256 public w3 = 2; // api calls weight
    uint256 public emissionMinBps = 5_000;  // 0.5x
    uint256 public emissionMaxBps = 20_000; // 2.0x
    uint256 public B_max_bps      = 5;      // 0.05% per inactivity event

    // epoch state
    uint64 public lastEpochAt;
    // inactivity tracking
    uint64 public lastInactivityCheckedWindow;
    uint8  public consecutiveLowWindows;

    event EmissionMinted(uint256 epochReward, uint256 AIx, uint64 epochTime);
    event InactivityBurn(uint256 burnedFromPool, uint256 burnedFromTreasury, uint64 windowId);
    event GatewayUpdated(address indexed gateway);
    event StakingUpdated(address indexed staking);
    event TreasuryUpdated(address indexed treasury);

    constructor(address owner_, MRXToken mrx, address _treasury) Ownable2Steps(owner_) {
        MRX = mrx; treasury = _treasury;
        _grantRole(DEFAULT_ADMIN_ROLE, owner_);
        _grantRole(GOVERNOR_ROLE, owner_);
        lastEpochAt = uint64(block.timestamp);
    }

    // wiring
    function setGateway(address g) external onlyRole(GOVERNOR_ROLE) { gateway = g; emit GatewayUpdated(g); }
    function setStaking(Staking s) external onlyRole(GOVERNOR_ROLE) { staking = s; emit StakingUpdated(address(s)); }
    function setTreasury(address t) external onlyRole(GOVERNOR_ROLE) { treasury = t; emit TreasuryUpdated(t); }

    // params
    function setParams(
        uint256 _epochLength,
        uint256 _E_base_per_day,
        uint256 _AIx_min,
        uint256 _w1, uint256 _w2, uint256 _w3,
        uint256 _emin, uint256 _emax,
        uint256 _Bmax_bps
    ) external onlyRole(GOVERNOR_ROLE) {
        require(_epochLength >= 5 minutes && _epochLength <= 24 hours, "bad epoch");
        require(_emin >= 1_000 && _emax <= 50_000 && _emin <= _emax, "bad mod");
        epochLength = _epochLength; E_base_per_day = _E_base_per_day; AIx_min = _AIx_min;
        w1 = _w1; w2 = _w2; w3 = _w3;
        emissionMinBps = _emin; emissionMaxBps = _emax; B_max_bps = _Bmax_bps;
    }

    // governor helper: mint (e.g., genesis to Treasury / ecosystem per vesting rules)
    function mintTo(address to, uint256 amount) external onlyRole(GOVERNOR_ROLE) nonReentrant {
        MRX.policyMint(to, amount);
    }

    // called by Gateway to immediately burn usage share which Gateway has transferred here
    function burnUsage(uint256 amount) external nonReentrant {
        require(msg.sender == gateway, "only gateway");
        // the tokens are already at this contract; burn them from here
        MRX.policyBurnFrom(address(this), amount);
        // NOTE: protocol fee (if any) stays as MRX balance here (fee pool)
    }

    // AIx — pull current/previous windows from Gateway + Token
    function currentAIx() public view returns (uint256 aix) {
        ( , uint256 payersCur, uint256 apiCur) = gatewayWindowCurrent();
        ( , uint256 txCur) = tokenWindowCurrent();
        aix = w1 * payersCur + w2 * txCur + w3 * apiCur;
    }

    function gatewayWindowCurrent() public view returns (uint64 w, uint256 payersCur, uint256 apiCur) {
        (bool ok, bytes memory data) = gateway.staticcall(abi.encodeWithSignature(
            "currentWindow()"
        ));
        require(ok, "gw stat");
        w = abi.decode(data, (uint64));
        (ok, data) = gateway.staticcall(abi.encodeWithSignature("payersCurrent()"));
        require(ok, "gw payers");
        payersCur = abi.decode(data, (uint256));
        (ok, data) = gateway.staticcall(abi.encodeWithSignature("apiCallsCurrent()"));
        require(ok, "gw api");
        apiCur = abi.decode(data, (uint256));
    }

    function tokenWindowCurrent() public view returns (uint64 w, uint256 txCur) {
        w = MRX.currentWindow(); txCur = MRX.txCountCurrent();
    }
    function gatewayWindowPrevious() public view returns (uint64 w, uint256 payersPrev, uint256 apiPrev) {
        (bool ok, bytes memory data) = gateway.staticcall(abi.encodeWithSignature("previousWindow()"));
        require(ok, "gw prev");
        w = abi.decode(data, (uint64));
        (ok, data) = gateway.staticcall(abi.encodeWithSignature("payersPrevious()"));
        require(ok, "gw payersPrev");
        payersPrev = abi.decode(data, (uint256));
        (ok, data) = gateway.staticcall(abi.encodeWithSignature("apiCallsPrevious()"));
        require(ok, "gw apiPrev");
        apiPrev = abi.decode(data, (uint256));
    }
    function tokenWindowPrevious() public view returns (uint64 w, uint256 txPrev) {
        w = MRX.previousWindow(); txPrev = MRX.txCountPrevious();
    }

    // epoch mint (anyone can call, rate-limited by epochLength)
    function runEpoch() external nonReentrant {
        require(block.timestamp >= lastEpochAt + epochLength, "epoch not ready");
        lastEpochAt = uint64(block.timestamp);

        uint256 aix = currentAIx();
        uint256 basePerEpoch = (E_base_per_day * epochLength) / 1 days;
        uint256 factorBps = _clamp(aix * 10_000 / (AIx_min == 0 ? 1 : AIx_min), emissionMinBps, emissionMaxBps);
        uint256 reward = basePerEpoch * factorBps / 10_000;

        if (reward > 0) {
            MRX.policyMint(address(staking), reward);
            staking.notifyReward(reward);
        }
        emit EmissionMinted(reward, aix, lastEpochAt);

        _maybeInactivityBurn();
    }

    function _maybeInactivityBurn() internal {
        (uint64 gwCur, , ) = gatewayWindowCurrent();
        if (gwCur == lastInactivityCheckedWindow) return;

        (, uint256 payersPrev, uint256 apiPrev) = gatewayWindowPrevious();
        (, uint256 txPrev) = tokenWindowPrevious();
        uint256 aixPrev = w1 * payersPrev + w2 * txPrev + w3 * apiPrev;

        if (aixPrev < AIx_min) {
            if (consecutiveLowWindows < 2) consecutiveLowWindows += 1;
        } else {
            consecutiveLowWindows = 0;
        }

        if (consecutiveLowWindows >= 2) {
            consecutiveLowWindows = 0;
            uint256 maxBurn = IERC20(address(MRX)).totalSupply().part(B_max_bps);

            // burn from fee pool (MRX balance on this contract)
            uint256 poolBal = IERC20(address(MRX)).balanceOf(address(this));
            uint256 burnFromPool = poolBal > maxBurn ? maxBurn : poolBal;
            if (burnFromPool > 0) {
                MRX.policyBurnFrom(address(this), burnFromPool);
                maxBurn -= burnFromPool;
            }

            uint256 burnedFromTreasury = 0;
            if (maxBurn > 0 && treasury != address(0)) {
                uint256 allow = IERC20(address(MRX)).allowance(treasury, address(this));
                uint256 toPull = allow > maxBurn ? maxBurn : allow;
                if (toPull > 0) {
                    IERC20(address(MRX)).safeTransferFrom(treasury, address(this), toPull);
                    MRX.policyBurnFrom(address(this), toPull);
                    burnedFromTreasury = toPull;
                }
            }

            emit InactivityBurn(burnFromPool, burnedFromTreasury, gwCur - 1);
        }
        lastInactivityCheckedWindow = gwCur;
    }

    function _clamp(uint256 x, uint256 lo, uint256 hi) internal pure returns (uint256) {
        if (x < lo) return lo; if (x > hi) return hi; return x;
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// PaymentGateway — pay per call + burn/staking split + fee pool + credits/caps
// ─────────────────────────────────────────────────────────────────────────────
contract PaymentGateway is ReentrancyGuard, Pausable, Ownable2Steps {
    using SafeERC20 for IERC20; using Bps for uint256;

    IERC20  public immutable MRX;
    address public monetaryPolicy; // MonetaryPolicy contract (burn executor)
    address public staking;        // Staking contract

    // fees (bps)
    uint256 public b_usage_bps = 100; // 1% burn
    uint256 public s_share_bps = 100; // 1% to staking rewards
    uint256 public p_fee_bps   = 0;   // 0% protocol fee → to MonetaryPolicy (fee pool)

    // activity counters (24h aligned)
    uint64  public currentWindow = uint64(block.timestamp / 1 days);
    uint64  public previousWindow;
    uint256 public payersCurrent;
    uint256 public apiCallsCurrent;
    uint256 public payersPrevious;
    uint256 public apiCallsPrevious;
    mapping(address => uint64) public lastPaidWindow; // unique payer count

    // credits & spend caps
    mapping(address => uint256) public creditOf;
    mapping(address => uint256) public dailyCap;              // self-imposed cap; 0 = unlimited
    mapping(address => uint256) public spentCurrentWindow;
    mapping(address => uint64)  public capWindow;

    event Paid(address indexed payer, address indexed provider, uint256 amount, uint256 burned, uint256 stakingShare, uint256 protocolFee, string memo);
    event ParamsUpdated(uint256 b_usage_bps, uint256 s_share_bps, uint256 p_fee_bps);
    event MonetaryPolicyUpdated(address indexed policy);
    event StakingUpdated(address indexed staking);
    event CreditDeposited(address indexed user, uint256 amount);
    event CreditWithdrawn(address indexed user, uint256 amount);
    event DailyCapSet(address indexed user, uint256 cap);

    constructor(address owner_, IERC20 mrx) Ownable2Steps(owner_) {
        MRX = mrx;
    }

    // wiring
    function setMonetaryPolicy(address policy) external onlyOwner { monetaryPolicy = policy; emit MonetaryPolicyUpdated(policy); }
    function setStaking(address s) external onlyOwner { staking = s; emit StakingUpdated(s); }

    // fees
    function setParams(uint256 burnBps, uint256 stakingShareBps, uint256 protocolFeeBps) external onlyOwner {
        require(burnBps + stakingShareBps + protocolFeeBps <= Bps.BPS_DEN / 5, "fees too high"); // <= 20% total
        b_usage_bps = burnBps; s_share_bps = stakingShareBps; p_fee_bps = protocolFeeBps;
        emit ParamsUpdated(burnBps, stakingShareBps, protocolFeeBps);
    }

    // credits & caps
    function depositCredit(uint256 amount) external nonReentrant {
        require(amount > 0, "amount=0");
        MRX.safeTransferFrom(msg.sender, address(this), amount);
        creditOf[msg.sender] += amount;
        emit CreditDeposited(msg.sender, amount);
    }
    function withdrawCredit(uint256 amount) external nonReentrant {
        require(amount > 0 && creditOf[msg.sender] >= amount, "insufficient");
        creditOf[msg.sender] -= amount;
        MRX.safeTransfer(msg.sender, amount);
        emit CreditWithdrawn(msg.sender, amount);
    }
    function setMyDailyCap(uint256 cap) external {
        // cap in MRX (wei). 0 = unlimited
        dailyCap[msg.sender] = cap;
        emit DailyCapSet(msg.sender, cap);
    }

    // main entry: direct pay from wallet
    function pay(address provider, uint256 amount, uint256 apiCallCount, string calldata memo) external nonReentrant whenNotPaused {
        require(provider != address(0), "bad provider");
        require(amount > 0, "amount=0");
        _rollWindow(); _countPayer(msg.sender); _capCheckAndConsume(msg.sender, amount);
        MRX.safeTransferFrom(msg.sender, address(this), amount);
        _splitAndRoute(msg.sender, provider, amount, apiCallCount, memo);
    }

    // pay using prepaid credit
    function payFromCredit(address provider, uint256 amount, uint256 apiCallCount, string calldata memo) external nonReentrant whenNotPaused {
        require(provider != address(0), "bad provider");
        require(amount > 0 && creditOf[msg.sender] >= amount, "insufficient credit");
        _rollWindow(); _countPayer(msg.sender); _capCheckAndConsume(msg.sender, amount);
        creditOf[msg.sender] -= amount;
        _splitAndRoute(msg.sender, provider, amount, apiCallCount, memo);
    }

    function pause() external onlyOwner { _pause(); }
    function unpause() external onlyOwner { _unpause(); }

    // internals
    function _splitAndRoute(address payer, address provider, uint256 amount, uint256 apiCallCount, string calldata memo) internal {
        unchecked { apiCallsCurrent += apiCallCount; }

        uint256 burnAmt = amount.part(b_usage_bps);
        uint256 stakeShare = amount.part(s_share_bps);
        uint256 feeAmt = amount.part(p_fee_bps);
        uint256 toProvider = amount - burnAmt - stakeShare - feeAmt;

        // route
        MRX.safeTransfer(provider, toProvider);

        MRX.safeTransfer(staking, stakeShare);
        (bool ok1, ) = staking.call(abi.encodeWithSignature("notifyReward(uint256)", stakeShare)); ok1;

        if (burnAmt > 0) {
            MRX.safeTransfer(monetaryPolicy, burnAmt);
            (bool ok2, ) = monetaryPolicy.call(abi.encodeWithSignature("burnUsage(uint256)", burnAmt)); ok2;
        }
        if (feeAmt > 0) {
            // protocol fee → fee pool held on MonetaryPolicy (tidak langsung dibakar)
            MRX.safeTransfer(monetaryPolicy, feeAmt);
        }

        emit Paid(payer, provider, amount, burnAmt, stakeShare, feeAmt, memo);
    }

    function _rollWindow() internal {
        uint64 w = uint64(block.timestamp / 1 days);
        if (w != currentWindow) {
            previousWindow = currentWindow; currentWindow = w;
            payersPrevious = payersCurrent; apiCallsPrevious = apiCallsCurrent;
            payersCurrent = 0; apiCallsCurrent = 0;
        }
    }

    function _countPayer(address p) internal {
        if (lastPaidWindow[p] != currentWindow) { lastPaidWindow[p] = currentWindow; unchecked { payersCurrent += 1; } }
    }

    function _capCheckAndConsume(address user, uint256 amount) internal {
        uint64 w = currentWindow;
        if (capWindow[user] != w) { capWindow[user] = w; spentCurrentWindow[user] = 0; }
        uint256 cap = dailyCap[user];
        if (cap > 0) {
            require(spentCurrentWindow[user] + amount <= cap, "daily cap exceeded");
        }
        unchecked { spentCurrentWindow[user] += amount; }
    }
}
