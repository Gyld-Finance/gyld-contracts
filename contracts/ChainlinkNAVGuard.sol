// SPDX-License-Identifier: BUSL-1.1
pragma solidity =0.8.28;

import {IUpstreamOracle} from "./interfaces/AggregatorV3Interface.sol";
import {NAVFeedForwarder} from "./NAVFeedForwarder.sol";

/// @title ChainlinkNAVGuard
/// @notice Sits between a Chainlink SmartData NAV feed and a `NAVFeedForwarder`. The
///         forwarder delegates every read, so it drops the answer range and the per-step
///         cap that `KaleidoscopeNAVFeed` enforces on its own writes. This contract puts
///         them back: it only ever exposes a round that passed the same checks.
///
/// @dev    Data path: Gyld own feed -> partner API -> Chainlink nodes -> `source` ->
///         `sync()` -> this guard -> `forwarder` -> Aave / Morpho / GyldAtomicSwap.
///
///         Acceptance rules (every `sync`, and the first candidate in `activate`):
///           - source reports 8 decimals and a complete round: `roundId != 0`,
///             `answeredInRound >= roundId`, `updatedAt` nonzero and not in the future
///           - `block.timestamp - updatedAt <= maxSourceAge`
///           - answer inside the inclusive range $0.30-$2.00
///           - `sync` only: round and `updatedAt` strictly newer than the accepted round,
///             at least `MIN_ACCEPT_INTERVAL` since the last acceptance, and within +-10%
///             (inclusive) of the last ACCEPTED answer, never of the previous raw value
///
///         Reads never revert once active, including when stale or paused: they return
///         the last accepted round with its original `updatedAt`. That keeps liquidations
///         readable while any consumer age check still sees the true age. Staleness is
///         surfaced, never enforced, and the guard never restamps `updatedAt`.
///
///         Ripcord: `guardian` can `pause()`, which stops acceptance of new rounds. It
///         cannot write a price, resume, or touch token transfers. `governor` (a
///         timelock) resumes; the next `sync` then runs the full acceptance rules.
///
///         Activation: `activate(expectedIncumbent)` is `governor`-only and must run in
///         the same timelock batch as `forwarder.setUpstreamOracle(guard)`, before it.
///         It reads the forwarder's CURRENT upstream, requires it to equal
///         `expectedIncumbent`, requires a valid incumbent answer, and bounds the first
///         candidate against that incumbent with the same range and cap. `decimals()`
///         reverts until activation, so the forwarder's own probe refuses to repoint at
///         an unactivated guard.
contract ChainlinkNAVGuard is IUpstreamOracle {
    uint256 public constant MAX_PRICE_DEVIATION_BPS = 1000;
    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint256 public constant MIN_ACCEPT_INTERVAL = 1 hours;
    int256 public constant MIN_ANSWER = 3e7;
    int256 public constant MAX_ANSWER = 2e8;
    uint256 public constant MIN_SOURCE_AGE_LIMIT = 1 hours;
    uint256 public constant MAX_SOURCE_AGE_LIMIT = 72 hours;

    IUpstreamOracle public immutable source;
    NAVFeedForwarder public immutable forwarder;
    address public immutable governor;
    address public immutable guardian;
    uint256 public immutable maxSourceAge;

    string private _description;

    bool public activated;
    bool public paused;

    uint80 private _roundId;
    int256 private _answer;
    uint256 private _updatedAt;
    uint256 public acceptedAt;

    error ZeroAddress();
    error InvalidSource(address source);
    error InvalidSourceAgeLimit(uint256 limit);
    error RolesNotDistinct();
    error NotGovernor(address caller);
    error NotGuardian(address caller);
    error AlreadyActivated();
    error NotActivated();
    error IsPaused();
    error NotPaused();
    error UnexpectedIncumbent(address expected, address actual);
    error InvalidIncumbent();
    error SourceUnreadable();
    error SourceWrongDecimals(uint8 decimals);
    error SourceRoundIncomplete(uint80 roundId, uint80 answeredInRound);
    error SourceTimestampInvalid(uint256 updatedAt, uint256 blockTimestamp);
    error SourceTooOld(uint256 updatedAt, uint256 maxAge);
    error AnswerOutOfRange(int256 answer);
    error RoundNotNewer(uint80 roundId, uint80 acceptedRoundId);
    error TimestampNotNewer(uint256 updatedAt, uint256 acceptedUpdatedAt);
    error AcceptTooSoon(uint256 nextAllowedAt);
    error PriceDeviationTooLarge(int256 submitted, int256 anchor);
    error HistoricalRoundsNotStored(uint80 requested, uint80 current);

    event Activated(address indexed incumbent, uint80 roundId, int256 answer, uint256 updatedAt);
    event Synced(uint80 roundId, int256 answer, uint256 updatedAt, int256 previousAnswer);
    event Paused(address indexed by);
    event Resumed(address indexed by);

    constructor(
        address source_,
        address forwarder_,
        address governor_,
        address guardian_,
        uint256 maxSourceAge_,
        string memory description_
    ) {
        if (source_ == address(0) || forwarder_ == address(0) || governor_ == address(0) || guardian_ == address(0)) {
            revert ZeroAddress();
        }
        if (source_ == address(this) || source_ == forwarder_) revert InvalidSource(source_);
        if (governor_ == guardian_) revert RolesNotDistinct();
        if (maxSourceAge_ < MIN_SOURCE_AGE_LIMIT || maxSourceAge_ > MAX_SOURCE_AGE_LIMIT) {
            revert InvalidSourceAgeLimit(maxSourceAge_);
        }
        source = IUpstreamOracle(source_);
        forwarder = NAVFeedForwarder(forwarder_);
        governor = governor_;
        guardian = guardian_;
        maxSourceAge = maxSourceAge_;
        _description = description_;
        _requireSourceDecimals();
    }

    modifier onlyGovernor() {
        if (msg.sender != governor) revert NotGovernor(msg.sender);
        _;
    }

    function activate(address expectedIncumbent) external onlyGovernor {
        if (activated) revert AlreadyActivated();
        if (paused) revert IsPaused();

        address current = forwarder.upstreamOracle();
        if (current != expectedIncumbent || current == address(this) || current == address(source)) {
            revert UnexpectedIncumbent(expectedIncumbent, current);
        }

        (int256 incumbentAnswer, uint256 incumbentUpdatedAt) = _readIncumbent(current);
        if (
            incumbentAnswer < MIN_ANSWER || incumbentAnswer > MAX_ANSWER || incumbentUpdatedAt == 0
                || incumbentUpdatedAt > block.timestamp
        ) revert InvalidIncumbent();

        (uint80 roundId, int256 answer, uint256 updatedAt) = _readCandidate();
        _requireWithinStep(answer, incumbentAnswer);

        activated = true;
        _roundId = roundId;
        _answer = answer;
        _updatedAt = updatedAt;
        acceptedAt = block.timestamp;
        emit Activated(current, roundId, answer, updatedAt);
    }

    function sync() external {
        if (!activated) revert NotActivated();
        if (paused) revert IsPaused();

        uint256 nextAllowedAt = acceptedAt + MIN_ACCEPT_INTERVAL;
        if (block.timestamp < nextAllowedAt) revert AcceptTooSoon(nextAllowedAt);

        (uint80 roundId, int256 answer, uint256 updatedAt) = _readCandidate();
        if (roundId <= _roundId) revert RoundNotNewer(roundId, _roundId);
        if (updatedAt <= _updatedAt) revert TimestampNotNewer(updatedAt, _updatedAt);
        _requireWithinStep(answer, _answer);

        int256 previous = _answer;
        _roundId = roundId;
        _answer = answer;
        _updatedAt = updatedAt;
        acceptedAt = block.timestamp;
        emit Synced(roundId, answer, updatedAt, previous);
    }

    function pause() external {
        if (msg.sender != guardian) revert NotGuardian(msg.sender);
        if (paused) revert IsPaused();
        paused = true;
        emit Paused(msg.sender);
    }

    function resume() external onlyGovernor {
        if (!paused) revert NotPaused();
        paused = false;
        emit Resumed(msg.sender);
    }

    function decimals() external view override returns (uint8) {
        if (!activated) revert NotActivated();
        return 8;
    }

    function description() external view override returns (string memory) {
        return _description;
    }

    function version() external pure override returns (uint256) {
        return 1;
    }

    function getRoundData(uint80 requested)
        external
        view
        override
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        if (!activated) revert NotActivated();
        if (requested != _roundId) revert HistoricalRoundsNotStored(requested, _roundId);
        return (_roundId, _answer, _updatedAt, _updatedAt, _roundId);
    }

    function latestRoundData()
        external
        view
        override
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound)
    {
        if (!activated) revert NotActivated();
        return (_roundId, _answer, _updatedAt, _updatedAt, _roundId);
    }

    function latestAnswer() external view override returns (int256) {
        if (!activated) revert NotActivated();
        return _answer;
    }

    function _requireSourceDecimals() private view {
        try source.decimals() returns (uint8 d) {
            if (d != 8) revert SourceWrongDecimals(d);
        } catch {
            revert SourceUnreadable();
        }
    }

    function _readCandidate() private view returns (uint80 roundId, int256 answer, uint256 updatedAt) {
        _requireSourceDecimals();
        uint80 answeredInRound = 0;
        try source.latestRoundData() returns (uint80 r, int256 a, uint256, uint256 u, uint80 air) {
            (roundId, answer, updatedAt, answeredInRound) = (r, a, u, air);
        } catch {
            revert SourceUnreadable();
        }
        if (roundId == 0 || answeredInRound < roundId) revert SourceRoundIncomplete(roundId, answeredInRound);
        if (updatedAt == 0 || updatedAt > block.timestamp) revert SourceTimestampInvalid(updatedAt, block.timestamp);
        if (block.timestamp - updatedAt > maxSourceAge) revert SourceTooOld(updatedAt, maxSourceAge);
        if (answer < MIN_ANSWER || answer > MAX_ANSWER) revert AnswerOutOfRange(answer);
    }

    function _readIncumbent(address incumbent) private view returns (int256 answer, uint256 updatedAt) {
        IUpstreamOracle feed = IUpstreamOracle(incumbent);
        try feed.decimals() returns (uint8 d) {
            if (d != 8) revert InvalidIncumbent();
        } catch {
            revert InvalidIncumbent();
        }
        try feed.latestRoundData() returns (uint80 r, int256 a, uint256, uint256 u, uint80 air) {
            if (r == 0 || air < r) revert InvalidIncumbent();
            (answer, updatedAt) = (a, u);
        } catch {
            revert InvalidIncumbent();
        }
    }

    function _requireWithinStep(int256 answer, int256 anchor) private pure {
        int256 diff = answer > anchor ? answer - anchor : anchor - answer;
        if (diff * int256(BPS_DENOMINATOR) > anchor * int256(MAX_PRICE_DEVIATION_BPS)) {
            revert PriceDeviationTooLarge(answer, anchor);
        }
    }
}

