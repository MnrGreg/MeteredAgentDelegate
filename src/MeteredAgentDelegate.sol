// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title Metered agent delegate
/// @notice EIP-7702 delegate that lets registered agent keys authorize EIP-3009
///         `transferWithAuthorization` pulls from the root account, under the
///         quantized chain budget in spec §3.9.
/// @dev Verification is a staticcall and never writes. It also never reverts:
///      failure returns `0xffffffff`. This contract is unaudited custody code.
///
///      The intended registration is two lanes at the §3.9 ratios (K = 10,
///      caps 20% / 80%). For a 10 USDC account that is
///      `TwoLaneProfile`: fine Q = 0.01, W = 0.10, cap 2.00; coarse Q = 0.50,
///      W = 5.00, cap 8.00. The account ceiling is the sum of the lane caps.
///
///      Nonce for link `i` is
///      keccak256(abi.encode(DOMAIN, agent, token, day, lane, i, cumulativeAfter))
///      where cumulativeAfter = roundUp(cumulativeBefore + value, Q) and
///      day = block.timestamp / 1 days. The envelope carries `cumulativeBefore`
///      because §3.9 needs it and §4.2 was written for the index-cap scheme.
///
///      Cancelling one sibling burns that grid point and rejects every other
///      payment at the same index. The next index proceeds when its predecessor
///      is that burned nonce. `revokeAgent` is the kill switch that does not
///      depend on guessing the cumulative.
///
    ///      `executeWithAgentSig` uses the same quantum, window, and lane cap. The
    ///      two cumulatives are stored apart, because a 3009 check cannot write, but
    ///      each check rejects when its own cumulative plus the other cumulative
    ///      exceeds that lane's cap. The reference profile therefore allows 10 USDC
    ///      in total, not 10 USDC on each path. Agent calls cannot send ETH from
    ///      this account. `ethLimit` stays in the signed request and is not a
    ///      spending allowance.
contract MeteredAgentDelegate {
    bytes4 public constant MAGIC = 0x1626ba7e;
    bytes4 public constant FAIL = 0xffffffff;

    /// @dev erc7201 namespace `metered.agent.delegate.v1`.
    bytes32 public constant STORAGE_SLOT =
        0xcdcfa77abcb4855e38ff0c0d36966e821bccc7918ab93c9bf8e630b7b394b000;

    bytes32 public constant AGENT_NONCE_DOMAIN = keccak256("Metered agent delegate.quantized.v1");

    bytes32 public constant TRANSFER_WITH_AUTHORIZATION_TYPEHASH = keccak256(
        "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );
    bytes32 public constant RECEIVE_WITH_AUTHORIZATION_TYPEHASH = keccak256(
        "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );
    bytes32 public constant EXEC_TYPEHASH = keccak256(
        "ExecuteWithAgentSig(address agentKey,address token,uint8 lane,bytes32 nonce,uint256 cumulativeBefore,uint256 value,uint256 ethLimit,uint256 validAfter,uint256 validBefore,uint16 settledIndex,uint256 settledBefore,uint256 settledAfter,bytes32 callsHash)"
    );

    /// @dev Envelope `kind`. Transfer is the default. Receive uses the same
    ///      budget rules and is submitted by the payee.
    uint8 public constant KIND_TRANSFER = 0;
    uint8 public constant KIND_RECEIVE = 1;

    /// @dev Largest W/Q accepted at registration. The two-lane profile uses 10.
    uint256 public constant MAX_SWEEP = 16;

    uint256 private constant _SECP256K1N_HALF =
        0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    struct LaneConfig {
        uint16 maxIndex;
        uint256 dailyCap;
        uint256 quantum;
        uint256 window;
    }

    struct AgentConfig {
        uint64 expiry;
        uint64 maxWindow;
        uint256 reserveWei;
        address[] tokens;
        LaneConfig[] lanes;
        address[] payees;
        address[] targets;
    }

    /// @dev `cumulativeBefore` is the §3.9 addition to the §4.2 envelope.
    struct AgentEnvelope {
        address token;
        address to;
        uint256 value;
        uint256 validAfter;
        uint256 validBefore;
        uint8 lane;
        uint16 index;
        uint256 cumulativeBefore;
        uint8 kind;
        address agentKey;
        bytes agentSig;
    }

    struct Call {
        address target;
        uint256 value;
        bytes data;
    }

    /// @dev Signed authorization for `executeWithAgentSig`. `value` is the maximum
    ///      decrease of `token` this batch may cause. `cumulativeBefore` must equal
    ///      the lane's stored execution cumulative for today.
    ///      `settledIndex`, `settledBefore`, and `settledAfter` are the EIP-3009
    ///      chain head on this lane today. `(0, 0, 0)` means that head is zero.
    ///      The contract checks the head against burned USDC nonces.
    ///      `ethLimit` is part of the signed request. Every call `value` must be 0.
    struct ExecRequest {
        address agentKey;
        address token;
        uint8 lane;
        bytes32 nonce;
        uint256 cumulativeBefore;
        uint256 value;
        uint256 ethLimit;
        uint256 validAfter;
        uint256 validBefore;
        uint16 settledIndex;
        uint256 settledBefore;
        uint256 settledAfter;
        Call[] calls;
    }

    struct AgentRecord {
        bool exists;
        bool revoked;
        uint64 expiry;
        uint64 maxWindow;
        uint256 reserveWei;
        uint8 maxLane;
        mapping(uint8 => LaneConfig) lanes;
        mapping(address => bool) allowedTokens;
        address[] tokenList;
        mapping(address => bool) payees;
        address[] payeeList;
        mapping(address => bool) allowedTargets;
        address[] targetList;
    }

    struct Layout {
        mapping(address => AgentRecord) agents;
        mapping(address => mapping(address => mapping(uint8 => mapping(uint256 => uint256)))) execSpent;
        mapping(address => mapping(bytes32 => bool)) execNonceUsed;
    }

    event AgentRegistered(address indexed agent);
    event AgentRevoked(address indexed agent);
    event LaneUpdated(address indexed agent, uint8 lane);
    event PayeesUpdated(address indexed agent, uint256 count);
    event TargetsUpdated(address indexed agent, uint256 count);
    event Executed(address indexed agent, address indexed token, uint8 lane, uint256 cumulativeAfter);

    error NotRoot();
    error ZeroAddress();
    error AgentExists();
    error UnknownAgent();
    error AgentRevokedErr();
    error BadExpiry();
    error BadWindow();
    error BadLane();
    error BadToken();
    error BadPayee();
    error BadTarget();
    error BadAmount();
    error BadCall();
    error BadNonce();
    error BadSig();
    error ExecWindow();
    error EthLimit();
    error Overspend();

    modifier onlyRoot() {
        if (msg.sender != address(this)) revert NotRoot();
        _;
    }

    /// @dev Lets a delegated EOA accept ETH. A 7702 call with empty calldata
    ///      executes this code.
    receive() external payable {}

    function ping() external pure returns (bytes4) {
        return MeteredAgentDelegate.ping.selector;
    }

    function registerAgent(address key, AgentConfig calldata cfg) external onlyRoot {
        if (key == address(0)) revert ZeroAddress();
        AgentRecord storage agent = _layout().agents[key];
        if (agent.exists) revert AgentExists();
        if (cfg.expiry <= block.timestamp) revert BadExpiry();
        if (cfg.maxWindow == 0) revert BadWindow();
        uint256 laneCount = cfg.lanes.length;
        if (laneCount == 0 || laneCount > 8) revert BadLane();
        uint256 tokensToAllow = cfg.tokens.length;
        if (tokensToAllow == 0 || tokensToAllow > 8) revert BadToken();

        agent.exists = true;
        agent.expiry = cfg.expiry;
        agent.maxWindow = cfg.maxWindow;
        agent.reserveWei = cfg.reserveWei;
        agent.maxLane = uint8(laneCount - 1);

        for (uint256 i; i < laneCount; ++i) {
            _validateLane(cfg.lanes[i]);
            agent.lanes[uint8(i)] = cfg.lanes[i];
        }
        for (uint256 i; i < tokensToAllow; ++i) {
            address token = cfg.tokens[i];
            if (token == address(0) || agent.allowedTokens[token]) revert BadToken();
            agent.allowedTokens[token] = true;
            agent.tokenList.push(token);
        }
        uint256 payeesToSet = cfg.payees.length;
        for (uint256 i; i < payeesToSet; ++i) {
            address payee = cfg.payees[i];
            if (payee == address(0) || agent.payees[payee]) revert BadPayee();
            agent.payees[payee] = true;
            agent.payeeList.push(payee);
        }
        _writeTargets(agent, cfg.targets);
        emit AgentRegistered(key);
    }

    function revokeAgent(address key) external onlyRoot {
        AgentRecord storage agent = _layout().agents[key];
        if (!agent.exists) revert UnknownAgent();
        agent.revoked = true;
        emit AgentRevoked(key);
    }

    function setLane(address key, uint8 lane, LaneConfig calldata cfg) external onlyRoot {
        AgentRecord storage agent = _layout().agents[key];
        if (!agent.exists) revert UnknownAgent();
        if (agent.revoked) revert AgentRevokedErr();
        if (lane > agent.maxLane) revert BadLane();
        _validateLane(cfg);
        agent.lanes[lane] = cfg;
        emit LaneUpdated(key, lane);
    }

    function setPayees(address key, address[] calldata payees) external onlyRoot {
        AgentRecord storage agent = _layout().agents[key];
        if (!agent.exists) revert UnknownAgent();
        if (agent.revoked) revert AgentRevokedErr();
        uint256 old = agent.payeeList.length;
        for (uint256 i; i < old; ++i) {
            agent.payees[agent.payeeList[i]] = false;
        }
        delete agent.payeeList;
        uint256 n = payees.length;
        for (uint256 i; i < n; ++i) {
            address payee = payees[i];
            if (payee == address(0) || agent.payees[payee]) revert BadPayee();
            agent.payees[payee] = true;
            agent.payeeList.push(payee);
        }
        emit PayeesUpdated(key, n);
    }

    function setTargets(address key, address[] calldata targets) external onlyRoot {
        AgentRecord storage agent = _layout().agents[key];
        if (!agent.exists) revert UnknownAgent();
        if (agent.revoked) revert AgentRevokedErr();
        uint256 old = agent.targetList.length;
        for (uint256 i; i < old; ++i) {
            agent.allowedTargets[agent.targetList[i]] = false;
        }
        delete agent.targetList;
        _writeTargets(agent, targets);
        emit TargetsUpdated(key, targets.length);
    }

    function computeNonce(
        address agentKey,
        address token,
        uint256 day,
        uint8 lane,
        uint16 index,
        uint256 cumulativeAfter
    ) external pure returns (bytes32) {
        return _nonce(agentKey, token, day, lane, index, cumulativeAfter);
    }

    function roundUpToGrid(uint256 amount, uint256 quantum) external pure returns (uint256) {
        (bool ok, uint256 rounded) = _roundUp(amount, quantum);
        if (!ok) revert BadAmount();
        return rounded;
    }

    function getAgent(address key)
        external
        view
        returns (bool exists, bool revoked, uint64 expiry, uint64 maxWindow, uint256 reserveWei, uint8 maxLane)
    {
        AgentRecord storage agent = _layout().agents[key];
        return (agent.exists, agent.revoked, agent.expiry, agent.maxWindow, agent.reserveWei, agent.maxLane);
    }

    function getLane(address key, uint8 lane) external view returns (LaneConfig memory) {
        return _layout().agents[key].lanes[lane];
    }

    function tokenAllowed(address key, address token) external view returns (bool) {
        return _layout().agents[key].allowedTokens[token];
    }

    function tokenCount(address key) external view returns (uint256) {
        return _layout().agents[key].tokenList.length;
    }

    function tokenAt(address key, uint256 index) external view returns (address) {
        return _layout().agents[key].tokenList[index];
    }

    function payeeCount(address key) external view returns (uint256) {
        return _layout().agents[key].payeeList.length;
    }

    function payeeAt(address key, uint256 index) external view returns (address) {
        return _layout().agents[key].payeeList[index];
    }

    function targetAllowed(address key, address target) external view returns (bool) {
        AgentRecord storage agent = _layout().agents[key];
        return agent.allowedTokens[target] || agent.allowedTargets[target];
    }

    function targetCount(address key) external view returns (uint256) {
        return _layout().agents[key].targetList.length;
    }

    function targetAt(address key, uint256 index) external view returns (address) {
        return _layout().agents[key].targetList[index];
    }

    /// @notice ERC-1271. Root signatures (65 bytes, or `0x00` plus 65 bytes) recover
    ///         to this account. An agent signature is `0x01` plus an `AgentEnvelope`.
    function executionSpent(address agentKey, address token, uint8 lane, uint256 day) external view returns (uint256) {
        return _layout().execSpent[agentKey][token][lane][day];
    }

    function executionDigest(ExecRequest calldata request) external view returns (bytes32) {
        return _executionDigest(request);
    }

    /// @notice Shared remainder for one lane today.
    /// @dev Proves `settledAfter` the same way `executeWithAgentSig` does.
    ///      A tip behind the burned chain head reverts.
    function laneBudget(
        address agentKey,
        address token,
        uint8 lane,
        uint16 settledIndex,
        uint256 settledBefore,
        uint256 settledAfter
    ) external view returns (uint256 spent, uint256 settled, uint256 remaining) {
        AgentRecord storage agent = _layout().agents[agentKey];
        if (!agent.exists) revert UnknownAgent();
        if (lane > agent.maxLane) revert BadLane();
        LaneConfig memory laneCfg = agent.lanes[lane];
        uint256 day = block.timestamp / 1 days;
        settled = _settledHead(agentKey, token, day, lane, laneCfg, settledIndex, settledBefore, settledAfter);
        spent = _layout().execSpent[agentKey][token][lane][day];
        uint256 used = spent + settled;
        remaining = used > laneCfg.dailyCap ? 0 : laneCfg.dailyCap - used;
    }

    /// @notice Relayed EIP-3009 transfer. The token checks the signature.
    ///         `from` must be this account. Accepts a 65-byte root signature or
    ///         an agent envelope.
    function transferWithAuthorization(
        address token,
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external {
        if (from != address(this)) revert BadAmount();
        IAuthorization(token)
            .transferWithAuthorization(from, to, value, validAfter, validBefore, nonce, signature);
    }

    function transferWithAuthorization(
        address token,
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        if (from != address(this)) revert BadAmount();
        IAuthorization(token)
            .transferWithAuthorization(from, to, value, validAfter, validBefore, nonce, abi.encodePacked(r, s, v));
    }

    /// @notice Relayed EIP-3009 receive. Only the payee may submit, so `to`
    ///         must be this account and this call is what the token observes.
    function receiveWithAuthorization(
        address token,
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external {
        if (to != address(this)) revert BadAmount();
        IAuthorization(token)
            .receiveWithAuthorization(from, to, value, validAfter, validBefore, nonce, signature);
    }

    function receiveWithAuthorization(
        address token,
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external {
        if (to != address(this)) revert BadAmount();
        IAuthorization(token)
            .receiveWithAuthorization(from, to, value, validAfter, validBefore, nonce, abi.encodePacked(r, s, v));
    }

    function cancelAuthorization(address token, address authorizer, bytes32 nonce, bytes calldata signature)
        external
    {
        if (authorizer != address(this)) revert BadAmount();
        IAuthorization(token).cancelAuthorization(authorizer, nonce, signature);
    }

    function cancelAuthorization(address token, address authorizer, bytes32 nonce, uint8 v, bytes32 r, bytes32 s)
        external
    {
        if (authorizer != address(this)) revert BadAmount();
        IAuthorization(token).cancelAuthorization(authorizer, nonce, abi.encodePacked(r, s, v));
    }

    function authorizationState(address token, address authorizer, bytes32 nonce) external view returns (bool) {
        return IAuthorization(token).authorizationState(authorizer, nonce);
    }

    /// @notice Run `request.calls` from this account. The agent signature covers
    ///         the calls and a quantized debit of `request.token`.
    ///         Allowance selectors are rejected. A call cannot target this account.
    ///         A call target must be a listed token or a root-approved contract.
    function executeWithAgentSig(ExecRequest calldata request, bytes calldata agentSig) external {
        AgentRecord storage agent = _layout().agents[request.agentKey];
        if (!agent.exists) revert UnknownAgent();
        if (agent.revoked) revert AgentRevokedErr();
        if (block.timestamp >= agent.expiry) revert BadExpiry();
        if (request.calls.length == 0) revert BadCall();
        if (request.lane > agent.maxLane) revert BadLane();
        _checkExecWindow(request.validAfter, request.validBefore, agent.maxWindow);
        if (_recoverCalldata(_executionDigest(request), agentSig) != request.agentKey) revert BadSig();
        if (_layout().execNonceUsed[request.agentKey][request.nonce]) revert BadNonce();
        _layout().execNonceUsed[request.agentKey][request.nonce] = true;

        if (_ethSum(request.calls) != 0) revert EthLimit();
        uint256 settled = _settledHead(
            request.agentKey,
            request.token,
            block.timestamp / 1 days,
            request.lane,
            agent.lanes[request.lane],
            request.settledIndex,
            request.settledBefore,
            request.settledAfter
        );
        if (request.value > 0) {
            if (!agent.allowedTokens[request.token]) revert BadToken();
            _debit(request, settled);
            _reserveOk(request.token, request.value, agent.reserveWei);
        } else if (_spent(request) != request.cumulativeBefore) revert BadAmount();

        uint256[] memory before = _snapshot(request.agentKey);
        _runCalls(request.agentKey, request.calls);
        _assertOutflow(request.agentKey, request.token, request.value, before);
        emit Executed(request.agentKey, request.token, request.lane, _spent(request));
    }

    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        if (_accepts(hash, signature)) return MAGIC;
        return FAIL;
    }

    function _accepts(bytes32 hash, bytes calldata signature) internal view returns (bool) {
        uint256 n = signature.length;
        if (n == 65) return _recoverCalldata(hash, signature) == address(this);
        if (n == 66 && signature[0] == 0x00) return _recoverCalldata(hash, signature[1:]) == address(this);
        if (n < 2 || signature[0] != 0x01) return false;

        try this.decodeEnvelope(signature[1:]) returns (AgentEnvelope memory env) {
            return _agent(hash, env);
        } catch {
            return false;
        }
    }

    /// @dev Reverts on a malformed blob. `isValidSignature` catches that and returns failure.
    function decodeEnvelope(bytes calldata blob) external pure returns (AgentEnvelope memory) {
        return abi.decode(blob, (AgentEnvelope));
    }

    function _agent(bytes32 hash, AgentEnvelope memory env) internal view returns (bool) {
        AgentRecord storage agent = _layout().agents[env.agentKey];
        if (!agent.exists || agent.revoked || block.timestamp >= agent.expiry) return false;
        if (env.lane > agent.maxLane) return false;

        LaneConfig memory lane = agent.lanes[env.lane];
        (bool projected, uint256 cumulativeAfter) = _projected(env.cumulativeBefore, env.value, lane);
        if (!projected) return false;

        uint256 day = block.timestamp / 1 days;
        if (!_roomFor(env.agentKey, env.token, env.lane, day, cumulativeAfter, lane.dailyCap)) return false;
        bytes32 nonce = _nonce(env.agentKey, env.token, day, env.lane, env.index, cumulativeAfter);
        (bool haveDomain, bytes32 domain) = _domainSeparator(env.token);
        if (!haveDomain) return false;

        if (!_digestMatches(hash, domain, env, nonce)) return false;

        if (!agent.allowedTokens[env.token]) return false;
        if (env.index > lane.maxIndex) return false;
        if (!_predecessor(env, day, cumulativeAfter)) return false;
        if (!_siblingsClear(env, day, cumulativeAfter, lane)) return false;
        if (agent.payeeList.length != 0 && !agent.payees[env.to]) return false;
        if (env.validBefore <= env.validAfter || env.validBefore - env.validAfter > agent.maxWindow) return false;

        (bool haveBalance, uint256 balance) = _balanceOf(env.token);
        if (!haveBalance || balance < env.value || balance - env.value < agent.reserveWei) return false;
        if (_recoverMemory(hash, env.agentSig) != env.agentKey) return false;
        return true;
    }

    function _predecessor(AgentEnvelope memory env, uint256 day, uint256 /*cumulativeAfter*/ )
        internal
        view
        returns (bool)
    {
        if (env.index == 0) return env.cumulativeBefore == 0;
        bytes32 previous =
            _nonce(env.agentKey, env.token, day, env.lane, env.index - 1, env.cumulativeBefore);
        (bool ok, bool used) = _authorizationUsed(env.token, previous);
        return ok && used;
    }

    /// @dev Probes every grid point in (cumulativeBefore, min(cumulativeBefore + W, cap)].
    ///      Any burned point rejects the whole index, including a replay of this payment.
    function _siblingsClear(AgentEnvelope memory env, uint256 day, uint256 cumulativeAfter, LaneConfig memory lane)
        internal
        view
        returns (bool)
    {
        uint256[] memory points = _points(env.cumulativeBefore, lane.quantum, lane.window, lane.dailyCap);
        uint256 n = points.length;
        if (n == 0) return false;
        bool saw;
        for (uint256 i; i < n; ++i) {
            uint256 grid = points[i];
            if (grid == cumulativeAfter) saw = true;
            bytes32 candidate = _nonce(env.agentKey, env.token, day, env.lane, env.index, grid);
            (bool ok, bool used) = _authorizationUsed(env.token, candidate);
            if (!ok || used) return false;
        }
        return saw;
    }

    function _projected(uint256 before, uint256 value, LaneConfig memory lane)
        internal
        pure
        returns (bool, uint256)
    {
        if (value == 0 || lane.quantum == 0) return (false, 0);
        if (before % lane.quantum != 0) return (false, 0);
        if (before > type(uint256).max - value) return (false, 0);
        (bool ok, uint256 rounded) = _roundUp(before + value, lane.quantum);
        if (!ok || rounded <= before) return (false, 0);
        if (rounded - before > lane.window) return (false, 0);
        if (rounded > lane.dailyCap) return (false, 0);
        return (true, rounded);
    }

    function _points(uint256 before, uint256 quantum, uint256 window, uint256 cap)
        internal
        pure
        returns (uint256[] memory points)
    {
        if (quantum == 0 || before % quantum != 0 || before >= cap) return points;
        uint256 end = _windowEnd(before, window, cap);
        if (end <= before || (end - before) % quantum != 0) return points;
        uint256 n = (end - before) / quantum;
        if (n == 0 || n > MAX_SWEEP) return points;
        points = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            points[i] = before + ((i + 1) * quantum);
        }
    }

    function _windowEnd(uint256 before, uint256 window, uint256 cap) internal pure returns (uint256) {
        if (before >= cap) return before;
        uint256 room = cap - before;
        uint256 span = window < room ? window : room;
        return before + span;
    }

    function _roundUp(uint256 amount, uint256 quantum) internal pure returns (bool, uint256) {
        if (quantum == 0) return (false, 0);
        uint256 remainder = amount % quantum;
        if (remainder == 0) return (true, amount);
        uint256 bump = quantum - remainder;
        if (amount > type(uint256).max - bump) return (false, 0);
        return (true, amount + bump);
    }

    function _nonce(
        address agentKey,
        address token,
        uint256 day,
        uint8 lane,
        uint16 index,
        uint256 cumulativeAfter
    ) internal pure returns (bytes32) {
        return keccak256(abi.encode(AGENT_NONCE_DOMAIN, agentKey, token, day, lane, index, cumulativeAfter));
    }

    function _digestMatches(
        bytes32 hash,
        bytes32 domain,
        AgentEnvelope memory env,
        bytes32 nonce
    ) internal view returns (bool) {
        bytes32 typehash = _authTypehash(env.kind);
        if (typehash == bytes32(0)) return false;
        return _digest(typehash, domain, env.to, env.value, env.validAfter, env.validBefore, nonce) == hash;
    }

    function _authTypehash(uint8 kind) internal pure returns (bytes32) {
        if (kind == KIND_TRANSFER) return TRANSFER_WITH_AUTHORIZATION_TYPEHASH;
        if (kind == KIND_RECEIVE) return RECEIVE_WITH_AUTHORIZATION_TYPEHASH;
        return bytes32(0);
    }

    function _digest(
        bytes32 typehash,
        bytes32 domain,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce
    ) internal view returns (bytes32) {
        bytes32 structHash =
            keccak256(abi.encode(typehash, address(this), to, value, validAfter, validBefore, nonce));
        return keccak256(abi.encodePacked(hex"1901", domain, structHash));
    }

    function _executionDigest(ExecRequest calldata request) internal view returns (bytes32) {
        bytes32 callsHash = keccak256(abi.encode(request.calls));
        bytes32 structHash = keccak256(
            abi.encode(
                EXEC_TYPEHASH,
                request.agentKey,
                request.token,
                request.lane,
                request.nonce,
                request.cumulativeBefore,
                request.value,
                request.ethLimit,
                request.validAfter,
                request.validBefore,
                request.settledIndex,
                request.settledBefore,
                request.settledAfter,
                callsHash
            )
        );
        return keccak256(abi.encodePacked(hex"1901", _executionDomain(), structHash));
    }

    function _executionDomain() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("Metered agent delegate"),
                keccak256("1"),
                block.chainid,
                address(this)
            )
        );
    }

    function _checkExecWindow(uint256 validAfter, uint256 validBefore, uint64 maxWindow) internal view {
        if (validBefore <= validAfter || validBefore - validAfter > maxWindow) revert ExecWindow();
        if (block.timestamp <= validAfter || block.timestamp >= validBefore) revert ExecWindow();
    }

    function _spent(ExecRequest calldata request) internal view returns (uint256) {
        return _layout().execSpent[request.agentKey][request.token][request.lane][block.timestamp / 1 days];
    }

    function _debit(ExecRequest calldata request, uint256 settled) internal {
        uint256 day = block.timestamp / 1 days;
        uint256 spent = _layout().execSpent[request.agentKey][request.token][request.lane][day];
        if (spent != request.cumulativeBefore) revert BadAmount();
        LaneConfig memory lane = _layout().agents[request.agentKey].lanes[request.lane];
        (bool ok, uint256 cumulativeAfter) = _projected(request.cumulativeBefore, request.value, lane);
        if (!ok) revert BadAmount();
        if (settled > lane.dailyCap || cumulativeAfter > lane.dailyCap - settled) revert BadAmount();
        _layout().execSpent[request.agentKey][request.token][request.lane][day] = cumulativeAfter;
    }

    /// @dev True when `cumulativeAfter` plus today's execution spend fits in the lane cap.
    function _roomFor(
        address agentKey,
        address token,
        uint8 lane,
        uint256 day,
        uint256 cumulativeAfter,
        uint256 dailyCap
    ) internal view returns (bool) {
        uint256 executed = _layout().execSpent[agentKey][token][lane][day];
        if (executed > dailyCap) return false;
        return cumulativeAfter <= dailyCap - executed;
    }

    struct HeadProbe {
        address agentKey;
        address token;
        uint256 day;
        uint8 lane;
        uint16 index;
    }

    /// @dev The EIP-3009 chain head on this lane today.
    ///      `(0, 0, 0)` is accepted only when index 0's window is unburned.
    ///      Any other tip must be the highest burned grid point at that index,
    ///      with the next index's window still clear.
    function _settledHead(
        address agentKey,
        address token,
        uint256 day,
        uint8 lane,
        LaneConfig memory laneCfg,
        uint16 settledIndex,
        uint256 settledBefore,
        uint256 settledAfter
    ) internal view returns (uint256) {
        HeadProbe memory probe =
            HeadProbe({agentKey: agentKey, token: token, day: day, lane: lane, index: settledIndex});
        if (settledAfter == 0) {
            if (settledIndex != 0 || settledBefore != 0) revert BadAmount();
            if (!_windowClear(probe, 0, laneCfg)) revert BadAmount();
            return 0;
        }
        if (settledIndex > laneCfg.maxIndex) revert BadAmount();
        if (!_tipMatches(probe, laneCfg, settledBefore, settledAfter)) revert BadAmount();
        if (settledAfter < laneCfg.dailyCap) {
            uint256 nextIndex = uint256(settledIndex) + 1;
            if (nextIndex > type(uint16).max) revert BadAmount();
            probe.index = uint16(nextIndex);
            if (!_windowClear(probe, settledAfter, laneCfg)) revert BadAmount();
        }
        return settledAfter;
    }

    function _tipMatches(HeadProbe memory probe, LaneConfig memory laneCfg, uint256 settledBefore, uint256 settledAfter)
        internal
        view
        returns (bool)
    {
        uint256[] memory points = _points(settledBefore, laneCfg.quantum, laneCfg.window, laneCfg.dailyCap);
        uint256 n = points.length;
        if (n == 0) return false;
        bool saw;
        for (uint256 i; i < n; ++i) {
            uint256 grid = points[i];
            (bool ok, bool used) = _pointUsed(probe, grid);
            if (!ok) return false;
            if (grid == settledAfter) {
                if (!used) return false;
                saw = true;
            } else if (used) {
                return false;
            }
        }
        return saw;
    }

    function _windowClear(HeadProbe memory probe, uint256 cumulativeBefore, LaneConfig memory laneCfg)
        internal
        view
        returns (bool)
    {
        if (cumulativeBefore >= laneCfg.dailyCap) return true;
        uint256[] memory points = _points(cumulativeBefore, laneCfg.quantum, laneCfg.window, laneCfg.dailyCap);
        uint256 n = points.length;
        if (n == 0) return false;
        for (uint256 i; i < n; ++i) {
            (bool ok, bool used) = _pointUsed(probe, points[i]);
            if (!ok || used) return false;
        }
        return true;
    }

    /// @dev External so the nonce arguments get their own stack frame.
    function pointUsed(HeadProbe calldata probe, uint256 cumulative) external view returns (bool ok, bool used) {
        if (msg.sender != address(this)) revert NotRoot();
        return _authorizationUsed(probe.token, _nonce(probe.agentKey, probe.token, probe.day, probe.lane, probe.index, cumulative));
    }

    function _pointUsed(HeadProbe memory probe, uint256 cumulative) internal view returns (bool ok, bool used) {
        return this.pointUsed(probe, cumulative);
    }

    function _reserveOk(address token, uint256 value, uint256 reserveWei) internal view {
        (bool have, uint256 amount) = _balanceOf(token);
        if (!have || amount < value || amount - value < reserveWei) revert Overspend();
    }

    function _snapshot(address agentKey) internal view returns (uint256[] memory amounts) {
        address[] storage list = _layout().agents[agentKey].tokenList;
        uint256 n = list.length;
        amounts = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            (bool have, uint256 amount) = _balanceOf(list[i]);
            if (!have) revert BadToken();
            amounts[i] = amount;
        }
    }

    function _assertOutflow(address agentKey, address token, uint256 value, uint256[] memory before) internal view {
        address[] storage list = _layout().agents[agentKey].tokenList;
        uint256 n = list.length;
        for (uint256 i; i < n; ++i) {
            (bool have, uint256 amount) = _balanceOf(list[i]);
            if (!have) revert BadToken();
            if (amount >= before[i]) continue;
            uint256 drop = before[i] - amount;
            if (drop == 0) continue;
            if (list[i] != token || drop > value) revert Overspend();
        }
    }

    function _ethSum(Call[] calldata calls) internal pure returns (uint256 sum) {
        uint256 n = calls.length;
        for (uint256 i; i < n; ++i) {
            uint256 value = calls[i].value;
            if (sum > type(uint256).max - value) revert BadAmount();
            sum += value;
        }
    }

    function _runCalls(address agentKey, Call[] calldata calls) internal {
        AgentRecord storage agent = _layout().agents[agentKey];
        uint256 n = calls.length;
        for (uint256 i; i < n; ++i) {
            Call calldata call_ = calls[i];
            if (call_.target == address(this) || call_.target == address(0)) revert BadCall();
            if (!agent.allowedTokens[call_.target] && !agent.allowedTargets[call_.target]) revert BadCall();
            if (call_.value != 0) revert EthLimit();
            if (call_.data.length >= 4 && _forbidden(bytes4(call_.data[:4]))) revert BadCall();
            (bool ok, bytes memory ret) = call_.target.call{value: 0}(call_.data);
            if (!ok) _bubble(ret);
        }
    }

    function _writeTargets(AgentRecord storage agent, address[] calldata targets) internal {
        uint256 n = targets.length;
        if (n > 8) revert BadTarget();
        for (uint256 i; i < n; ++i) {
            address target = targets[i];
            if (target == address(0) || target == address(this) || agent.allowedTargets[target]) revert BadTarget();
            agent.allowedTargets[target] = true;
            agent.targetList.push(target);
        }
    }

    function _forbidden(bytes4 selector) internal pure returns (bool) {
        return selector == 0x095ea7b3 // approve(address,uint256)
            || selector == 0x39509351 // increaseAllowance(address,uint256)
            || selector == 0xa457c2d7 // decreaseAllowance(address,uint256)
            || selector == 0xd505accf // permit(address,address,uint256,uint256,uint8,bytes32,bytes32)
            || selector == 0x8fcbaf0c // permit(address,address,uint256,uint256,bool,uint8,bytes32,bytes32)
            || selector == 0xa22cb465; // setApprovalForAll(address,bool)
    }

    function _bubble(bytes memory ret) internal pure {
        assembly ("memory-safe") {
            revert(add(ret, 32), mload(ret))
        }
    }

    function _domainSeparator(address token) internal view returns (bool, bytes32 separator) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSelector(bytes4(0x3644e515)));
        if (!ok || ret.length < 32) return (false, 0);
        assembly ("memory-safe") {
            separator := mload(add(ret, 32))
        }
        return (true, separator);
    }

    function _balanceOf(address token) internal view returns (bool, uint256 amount) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSelector(bytes4(0x70a08231), address(this)));
        if (!ok || ret.length < 32) return (false, 0);
        assembly ("memory-safe") {
            amount := mload(add(ret, 32))
        }
        return (true, amount);
    }

    function _authorizationUsed(address token, bytes32 nonce) internal view returns (bool ok, bool used) {
        (bool success, bytes memory ret) =
            token.staticcall(abi.encodeWithSelector(bytes4(0xe94a0102), address(this), nonce));
        if (!success || ret.length < 32) return (false, false);
        uint256 word;
        assembly ("memory-safe") {
            word := mload(add(ret, 32))
        }
        // A bool is 0 or 1. Anything else is a token we will not trust.
        if (word > 1) return (false, false);
        return (true, word == 1);
    }

    function _recoverCalldata(bytes32 hash, bytes calldata sig) internal pure returns (address) {
        if (sig.length != 65) return address(0);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := calldataload(sig.offset)
            s := calldataload(add(sig.offset, 32))
            v := byte(0, calldataload(add(sig.offset, 64)))
        }
        return _ecrecover(hash, v, r, s);
    }

    function _recoverMemory(bytes32 hash, bytes memory sig) internal pure returns (address) {
        if (sig.length != 65) return address(0);
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := mload(add(sig, 32))
            s := mload(add(sig, 64))
            v := byte(0, mload(add(sig, 96)))
        }
        return _ecrecover(hash, v, r, s);
    }

    function _ecrecover(bytes32 hash, uint8 v, bytes32 r, bytes32 s) internal pure returns (address) {
        if (v != 27 && v != 28) return address(0);
        if (uint256(s) > _SECP256K1N_HALF) return address(0);
        return ecrecover(hash, v, r, s);
    }

    function _validateLane(LaneConfig memory cfg) private pure {
        if (cfg.quantum == 0 || cfg.window == 0 || cfg.dailyCap == 0) revert BadLane();
        if (cfg.window % cfg.quantum != 0 || cfg.dailyCap % cfg.quantum != 0) revert BadLane();
        if (cfg.window > cfg.dailyCap) revert BadLane();
        uint256 k = cfg.window / cfg.quantum;
        if (k == 0 || k > MAX_SWEEP) revert BadLane();
    }

    function _layout() private pure returns (Layout storage layout) {
        bytes32 slot = STORAGE_SLOT;
        assembly ("memory-safe") {
            layout.slot := slot
        }
    }
}

interface IAuthorization {
    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external;

    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external;

    function cancelAuthorization(address authorizer, bytes32 nonce, bytes calldata signature) external;

    function authorizationState(address authorizer, bytes32 nonce) external view returns (bool);
}
