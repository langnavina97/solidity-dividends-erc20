// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.7.0;

import "./IERC20.sol";
import "./IMintableToken.sol";
import "./IDividends.sol";
import "./SafeMath.sol";

/// @title Token with ETH-backed mint/burn and proportional ETH dividends
/// @notice Users mint by depositing ETH and burn to redeem ETH 1:1.
/// @dev Dividend accounting uses a cumulative per-token accumulator for O(1) distribution updates.
contract Token is IERC20, IMintableToken, IDividends {
    // ------------------------------------------ //
    // ----- BEGIN: DO NOT EDIT THIS SECTION ---- //
    // ------------------------------------------ //
    using SafeMath for uint256;
    uint256 public totalSupply;
    uint256 public decimals = 18;
    string public name = "Test token";
    string public symbol = "TEST";
    mapping(address => uint256) public balanceOf;
    // ------------------------------------------ //
    // ----- END: DO NOT EDIT THIS SECTION ------ //
    // ------------------------------------------ //

    // -------------------------------------------------------------------------
    // ERC20 state
    // -------------------------------------------------------------------------
    mapping(address => mapping(address => uint256)) private _allowances;
    /// @dev Emitted when tokens are transferred, including mint (from zero) and burn (to zero).
    event Transfer(address indexed from, address indexed to, uint256 value);
    /// @dev Emitted when an allowance is set via approve.
    event Approval(address indexed owner, address indexed spender, uint256 value);

    // -------------------------------------------------------------------------
    // Dividend state
    // -------------------------------------------------------------------------
    // Accumulator pattern: O(1) distribution, O(1) settlement per account
    // dividendPerToken is scaled by PRECISION to avoid integer division loss
    uint256 private constant PRECISION = 1e18;
    /// @dev Cumulative dividend-per-token value scaled by PRECISION.
    uint256 private dividendPerToken;
    /// @dev Integer-division dust carried into the next dividend recording.
    uint256 private undistributedDividendDust;
    /// @dev Last accumulator value accounted for each user.
    mapping(address => uint256) private dividendDebt;
    /// @dev Dividends already realized for each user but not yet withdrawn.
    mapping(address => uint256) private pendingDividends;
    // Local reentrancy guard used as defense-in-depth on ETH transfer surfaces.
    bool private _entered;

    // Holder tracking — maintained O(1) via swap-and-pop
    // Note: Using SafeMath as required by Solidity 0.7.0 which lacks built-in
    // overflow protection. In 0.8.0+ this would be handled natively by the compiler.
    address[] private holders;
    mapping(address => uint256) private holderIndex; // 1-based; 0 means not present

    // -------------------------------------------------------------------------
    // ERC20
    // -------------------------------------------------------------------------
    /// @dev Reentrancy guard for external entry points that move ETH.
    modifier nonReentrant() {
        require(!_entered, "Reentrancy");
        _entered = true;
        _;
        _entered = false;
    }

    /// @notice Returns remaining allowance from `owner` to `spender`.
    /// @param owner Token owner account.
    /// @param spender Approved spender account.
    /// @return Remaining allowance in token wei.
    /// @inheritdoc IERC20
    function allowance(
        address owner,
        address spender
    ) external view override returns (uint256) {
        return _allowances[owner][spender];
    }

    /// @notice Sets allowance for `spender` over caller tokens.
    /// @param spender Address authorized to spend caller funds.
    /// @param value Allowance amount in token wei.
    /// @return True on success.
    /// @inheritdoc IERC20
    function approve(
        address spender,
        uint256 value
    ) external override returns (bool) {
        _allowances[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    /// @notice Transfers `value` tokens from caller to `to`.
    /// @param to Recipient address.
    /// @param value Transfer amount in token wei.
    /// @return True on success.
    /// @inheritdoc IERC20
    function transfer(
        address to,
        uint256 value
    ) external override returns (bool) {
        _transfer(msg.sender, to, value);
        return true;
    }

    /// @notice Transfers `value` tokens from `from` to `to` using allowance.
    /// @param from Source address.
    /// @param to Recipient address.
    /// @param value Transfer amount in token wei.
    /// @return True on success.
    /// @inheritdoc IERC20
    function transferFrom(
        address from,
        address to,
        uint256 value
    ) external override returns (bool) {
        require(_allowances[from][msg.sender] >= value, "Insufficient allowance");
        _allowances[from][msg.sender] = _allowances[from][msg.sender].sub(value);
        _transfer(from, to, value);
        return true;
    }

    // -------------------------------------------------------------------------
    // IMintableToken
    // -------------------------------------------------------------------------

    /// @notice Mints tokens 1:1 with sent ETH and credits caller.
    /// @dev Snapshots caller before balance increase to avoid back-dating dividends.
    /// @inheritdoc IMintableToken
    function mint() external payable override nonReentrant {
        require(msg.value > 0, "Must send ETH");
        // Snapshot before balance changes so past earnings remain attributable.
        _snapshot(msg.sender);
        balanceOf[msg.sender] = balanceOf[msg.sender].add(msg.value);
        totalSupply = totalSupply.add(msg.value);
        _addHolder(msg.sender);
        emit Transfer(address(0), msg.sender, msg.value);
    }

    /// @notice Burns caller's full token balance and redeems equal ETH to `dest`.
    /// @param dest ETH recipient address.
    /// @dev Snapshots caller before burn so accrued dividends remain withdrawable.
    /// @inheritdoc IMintableToken
    function burn(address payable dest) external override nonReentrant {
        require(dest != address(0), "Invalid destination");
        uint256 amount = balanceOf[msg.sender];
        require(amount > 0, "No tokens to burn");
        // Snapshot before balance changes so accrued earnings remain attributable.
        _snapshot(msg.sender);
        balanceOf[msg.sender] = 0;
        totalSupply = totalSupply.sub(amount);
        _removeHolder(msg.sender);
        emit Transfer(msg.sender, address(0), amount);
        _safeTransferETH(dest, amount);
    }

    // -------------------------------------------------------------------------
    // IDividends
    // -------------------------------------------------------------------------

    /// @notice Returns number of currently tracked token holders.
    /// @return Number of holder addresses in internal holder set.
    /// @inheritdoc IDividends
    function getNumTokenHolders() external view override returns (uint256) {
        return holders.length;
    }

    /// @notice Returns holder address for a 1-based index.
    /// @param index 1-based holder position.
    /// @return Holder address, or address(0) when out of range.
    /// @inheritdoc IDividends
    function getTokenHolder(
        uint256 index
    ) external view override returns (address) {
        if (index == 0 || index > holders.length) return address(0);
        return holders[index - 1];
    }

    /// @notice Records incoming ETH as proportional dividends for all token supply.
    /// @dev Uses O(1) global accumulator update and carries forward rounding remainder.
    /// @inheritdoc IDividends
    function recordDividend() external payable override {
        require(msg.value > 0, "Must send ETH");
        require(totalSupply > 0, "No token holders");
        // Carry forward prior rounding dust so no value remains permanently stranded.
        uint256 distributable = msg.value.add(undistributedDividendDust);
        // O(1) distribution — update global accumulator only
        uint256 deltaDividendPerToken = distributable.mul(PRECISION).div(
            totalSupply
        );
        dividendPerToken = dividendPerToken.add(deltaDividendPerToken);
        // Convert per-token delta back into ETH total. This is the ACTUAL amount
        // distributed in this round after integer-division truncation.
        uint256 actualDistributed = deltaDividendPerToken.mul(totalSupply).div(
            PRECISION
        );
        // The remaining `distributable - actualDistributed` is rounding dust.
        // Store it and add it into the next recordDividend() call.
        undistributedDividendDust = distributable.sub(actualDistributed);
    }

    /// @notice Returns total currently withdrawable dividend amount for `payee`.
    /// @param payee Account to query.
    /// @return Withdrawable dividends in wei.
    /// @inheritdoc IDividends
    function getWithdrawableDividend(
        address payee
    ) external view override returns (uint256) {
        return pendingDividends[payee].add(_unclaimedEarnings(payee));
    }

    /// @notice Withdraws all caller dividends to `dest`.
    /// @param dest ETH recipient address.
    /// @inheritdoc IDividends
    function withdrawDividend(address payable dest) external override nonReentrant {
        require(dest != address(0), "Invalid destination");
        _snapshot(msg.sender);
        uint256 amount = pendingDividends[msg.sender];
        require(amount > 0, "No dividends to withdraw");
        pendingDividends[msg.sender] = 0;
        _safeTransferETH(dest, amount);
    }

    // -------------------------------------------------------------------------
    // Internal
    // -------------------------------------------------------------------------

    /// @dev Shared transfer routine for transfer and transferFrom.
    /// @param from Source account.
    /// @param to Destination account.
    /// @param value Transfer amount in token wei.
    function _transfer(address from, address to, uint256 value) internal {
        require(to != address(0), "Invalid recipient");
        require(balanceOf[from] >= value, "Insufficient balance");
        // ERC20 requires emitting Transfer even for zero-value moves.
        if (value == 0) {
            emit Transfer(from, to, 0);
            return;
        }
        // Snapshot both sides before balance changes
        _snapshot(from);
        _snapshot(to);
        balanceOf[from] = balanceOf[from].sub(value);
        balanceOf[to] = balanceOf[to].add(value);
        // Update holder list based on post-transfer balances
        if (balanceOf[to] > 0) _addHolder(to);
        if (balanceOf[from] == 0) _removeHolder(from);
        emit Transfer(from, to, value);
    }

    /// @dev Settles earnings for an account at the current global accumulator.
    /// @param account Account whose pending earnings are updated.
    function _snapshot(address account) internal {
        uint256 earned = _unclaimedEarnings(account);
        if (earned > 0) {
            pendingDividends[account] = pendingDividends[account].add(earned);
        }
        dividendDebt[account] = dividendPerToken;
    }

    /// @dev Returns newly accrued, not-yet-snapshotted earnings for an account.
    /// @param account Account to evaluate.
    /// @return Newly accrued earnings in wei.
    function _unclaimedEarnings(
        address account
    ) internal view returns (uint256) {
        uint256 delta = dividendPerToken.sub(dividendDebt[account]);
        return balanceOf[account].mul(delta).div(PRECISION);
    }

    /// @dev Adds `account` to holder set if not already present.
    /// @param account Address to add.
    function _addHolder(address account) internal {
        if (holderIndex[account] != 0) return;
        holders.push(account);
        holderIndex[account] = holders.length; // 1-based
    }

    /// @dev Removes `account` from holder set via swap-and-pop.
    /// @param account Address to remove.
    function _removeHolder(address account) internal {
        uint256 idx = holderIndex[account];
        if (idx == 0) return;
        uint256 lastIdx = holders.length.sub(1);
        address last = holders[lastIdx];
        holders[idx - 1] = last;
        holderIndex[last] = idx;
        holders.pop();
        holderIndex[account] = 0;
    }

    /// @dev Sends ETH using call to avoid transfer stipend limitations.
    /// @param dest ETH recipient.
    /// @param amount ETH amount in wei.
    function _safeTransferETH(address payable dest, uint256 amount) internal {
        (bool success, ) = dest.call{value: amount}("");
        require(success, "ETH transfer failed");
    }
}