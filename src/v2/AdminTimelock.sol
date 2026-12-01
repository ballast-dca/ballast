// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

// AdminTimelock: VaultHub's admin in production. Every admin change (listing an asset, swapping a brain,
// the fee, batch size, roles, sweeping fees) is queued in public and can only run after `delay`, so vault
// owners see it coming and can withdraw first. The guardian can cancel anything queued. Pausing and breaker
// resets do not go through here: the hub lets the guardian do those instantly.
//
// The proposer is meant to be a Safe multisig. The delay and the proposer can only be changed through the
// timelock itself, so those changes wait out the delay too. Calls that change who governs (anything on the
// timelock itself, and setRoles on the hub) cannot be cancelled by the guardian, so a compromised guardian
// can delay nothing about its own replacement.

contract AdminTimelock {
    error NotProposer(address caller_);
    error NotCanceller(address caller_);
    error NotSelf(address caller_);
    error NotQueued(bytes32 id_);
    error AlreadyQueued(bytes32 id_);
    error TooEarly(uint256 eta_);
    error Expired(uint256 eta_);
    error DelayTooShort(uint256 delay_);
    error CallFailed(bytes returnData_);
    error WrongValue(uint256 sent_, uint256 expected_);
    error GuardianCannotCancel(bytes32 id_);

    event Queued(bytes32 indexed id_, address indexed target_, uint256 value_, bytes data_, bytes32 salt_, uint256 eta_);
    event Executed(bytes32 indexed id_, address indexed target_, uint256 value_, bytes data_);
    event Cancelled(bytes32 indexed id_);
    event DelayChanged(uint256 delay_);
    event ProposerChanged(address proposer_);
    event GuardianChanged(address guardian_);

    uint256 public constant MIN_DELAY = 48 hours;
    uint256 public constant GRACE = 14 days;    // a queued call not executed within this window lapses

    address public proposer;
    address public guardian;
    uint256 public delay;
    mapping(bytes32 => uint256) public eta;     // 0 = not queued
    mapping(bytes32 => bool) public governance; // queued call changes who governs: only the proposer may cancel it

    /// @dev VaultHub.setRoles(address,address)
    bytes4 private constant SET_ROLES = bytes4(keccak256("setRoles(address,address)"));

    constructor(address proposer_, address guardian_, uint256 delay_) {
        if (delay_ < MIN_DELAY) revert DelayTooShort(delay_);
        proposer = proposer_;
        guardian = guardian_;
        delay = delay_;
    }

    function hashCall(address target_, uint256 value_, bytes calldata data_, bytes32 salt_)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(target_, value_, data_, salt_));
    }

    /// @notice Queue a call. `salt` lets the same call be queued twice.
    function queue(address target_, uint256 value_, bytes calldata data_, bytes32 salt_)
        external
        returns (bytes32 id)
    {
        if (msg.sender != proposer) revert NotProposer(msg.sender);
        id = hashCall(target_, value_, data_, salt_);
        if (eta[id] != 0) revert AlreadyQueued(id);
        uint256 when = block.timestamp + delay;
        eta[id] = when;
        if (target_ == address(this) || (data_.length >= 4 && bytes4(data_[:4]) == SET_ROLES)) governance[id] = true;
        emit Queued(id, target_, value_, data_, salt_, when);
    }

    /// @notice Run a queued call once its delay has passed. Anyone can: it was public and waited out the delay.
    function execute(address target_, uint256 value_, bytes calldata data_, bytes32 salt_)
        external
        payable
        returns (bytes memory result)
    {
        if (msg.value != value_) revert WrongValue(msg.value, value_);
        bytes32 id = hashCall(target_, value_, data_, salt_);
        uint256 when = eta[id];
        if (when == 0) revert NotQueued(id);
        if (block.timestamp < when) revert TooEarly(when);
        if (block.timestamp > when + GRACE) revert Expired(when);
        delete eta[id];
        delete governance[id];
        bool ok;
        (ok, result) = target_.call{ value: value_ }(data_);
        if (!ok) revert CallFailed(result);
        emit Executed(id, target_, value_, data_);
    }

    /// @notice The proposer withdraws a call, or the guardian blocks one.
    function cancel(bytes32 id_) external {
        if (msg.sender != proposer && msg.sender != guardian) revert NotCanceller(msg.sender);
        if (eta[id_] == 0) revert NotQueued(id_);
        if (msg.sender != proposer && governance[id_]) revert GuardianCannotCancel(id_);
        delete eta[id_];
        delete governance[id_];
        emit Cancelled(id_);
    }

    // ---------------------------------------------------------------- self-governed settings

    function setDelay(uint256 delay_) external {
        if (msg.sender != address(this)) revert NotSelf(msg.sender);
        if (delay_ < MIN_DELAY) revert DelayTooShort(delay_);
        delay = delay_;
        emit DelayChanged(delay_);
    }

    function setProposer(address proposer_) external {
        if (msg.sender != address(this)) revert NotSelf(msg.sender);
        proposer = proposer_;
        emit ProposerChanged(proposer_);
    }

    function setGuardian(address guardian_) external {
        if (msg.sender != address(this)) revert NotSelf(msg.sender);
        guardian = guardian_;
        emit GuardianChanged(guardian_);
    }
}
