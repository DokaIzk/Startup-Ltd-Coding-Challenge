// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import "./sETH.sol";

/**
 * @title Governance
 * @dev Contract for governance functionality using sETH tokens for voting
 */
contract Governance is Ownable, ReentrancyGuard {
    // State variables
    StakedETH public sETHToken;
    
    uint256 public proposalCount;
    uint256 public votingPeriod = 3 days;
    uint256 public executionDelay = 2 days;
    uint256 public gracePeriod = 1 days; //Added grace period
    uint256 public quorum = 100 ether; // Minimum votes required for a proposal to pass

    // Bounded Proposal growth
    uint256 public constant MAX_PROPOSALS = 250;
    uint256 public oldestActiveProposal = 1;

    // Mapping to track allowed targets for proposals
    mapping(address => bool) public allowedTargets;

    mapping(address => address) public delegates;     
    mapping(address => uint256) public delegatedVotes;
    
    // Proposal struct
    struct Proposal {
        uint256 id;
        address proposer;
        string description;
        bytes callData;
        bytes32 callDataHash; // Hash of the call data for verification
        address target;
        uint256 createdAt;
        uint256 votesFor;
        uint256 votesAgainst;
        bool executed;
        bool canceled;
        uint256 executionWindow; // Time window for execution
        mapping(address => Vote) votes;
        mapping(address => uint256) votingPowerSnapshot; // Snapshot of voting power at proposal creation
    }
    
    // Proposal details struct to avoid stack too deep errors
    struct ProposalDetails {
        address proposer;
        string description;
        bytes32 callDataHash; // Hash of the call data
        address target;
        uint256 createdAt;
        uint256 votesFor;
        uint256 votesAgainst;
        bool executed;
        bool canceled;
        ProposalState state;
        uint256 executionWindow; // Time window for execution
    }
    
    enum Vote {
        None,
        For,
        Against
    }
    
    enum ProposalState {
        Active,
        Defeated,
        Succeeded,
        Executed,
        Expired,
        Canceled
    }
    
    // Mapping from proposal ID to Proposal
    mapping(uint256 => Proposal) public proposals;
    
    // Events
    event ProposalCreated(uint256 indexed proposalId, address indexed proposer, address target, bytes32 callDataHash, string description); // Improved event
    event VoteCast(address indexed voter, uint256 indexed proposalId, bool support, uint256 weight);
    event ProposalExecuted(uint256 indexed proposalId);
    event ProposalCanceled(uint256 indexed proposalId);
    // New Events
    event ProposalExpired(uint256 indexed proposalId);
    event TargetAllowed(address indexed target, bool allowed);
    event VoteDelegated(address indexed delegator, address indexed delegate);
    event ProposalsPruned(uint256 count);

    // Custom errors for gas optimization
    error ProposalNotFound();
    error ProposalNotActive();
    error AlreadyVoted();
    error InsufficientVotingPower();
    error TargetNotWhitelisted();
    error ProposalExpired();
    error ExecutionWindowClosed();
    error MaxProposalsReached();
    error InvalidProposalId();
    error ProposalNotSucceeded();
    error ProposalAlreadyExecuted();
    
    // Removed payable modifer from constructor
    constructor(address _sETHToken) Ownable(msg.sender) {
        require(_sETHToken != address(0), "Invalid sETH token address");
        sETHToken = StakedETH(_sETHToken);
        
        // Whitelist the sETH contract and this governance contract
        allowedTargets[_sETHToken] = true;
        allowedTargets[address(this)] = true;
    }
    
    /**
     * @dev Creates a new proposal
     * @param description Description of the proposal
     * @param target Address of the contract to call
     * @param callData Function call data to execute if proposal passes
     */
    function createProposal(string memory description, address target, bytes memory callData) external nonReentrant returns (uint256) {
        require(sETHToken.balanceOf(msg.sender) >= 1 ether, "Must have at least 1 sETH to create proposal");
        
        // Check allowed targets
        if (!allowedTargets[target]) {
            revert TargetNotWhitelisted();
        }
        
        // Security fix: Bounded proposal growth
        if (proposalCount >= MAX_PROPOSALS) {
            _pruneExpiredProposals();
            if (proposalCount >= MAX_PROPOSALS) {
                revert MaxProposalsReached();
            }
        }

        uint256 proposalId = ++proposalCount;
        
        Proposal storage proposal = proposals[proposalId];
        proposal.id = proposalId;
        proposal.proposer = msg.sender;
        proposal.description = description;
        proposal.target = target;
        proposal.callData = callData;
        proposal.callDataHash = keccak256(callData); // Store callData hash
        proposal.createdAt = block.timestamp;
        // Set execution window (voting period + execution delay + grace period)
        proposal.executionWindow = block.timestamp + votingPeriod + executionDelay + gracePeriod;

        // Snapshot voting power to prevent vote manipulation
        _snapshotVotingPower(proposalId);
        
        emit ProposalCreated(proposalId, msg.sender, target, proposal.callDataHash, description);
        
        return proposalId;
    }


    /**
     * @dev Security fix: Snapshot voting power at proposal creation
     */
    function _snapshotVotingPower(uint256 proposalId) internal {
        Proposal storage proposal = proposals[proposalId];
        address[] memory stakers = sETHToken.getAllStakers();
        
        for (uint256 i = 0; i < stakers.length; i++) {
            address staker = stakers[i];
            uint256 balance = sETHToken.balanceOf(staker);
            
            if (balance > 0) {
                proposal.votingPowerSnapshot[staker] = balance;
                
                // Include delegated votes
                if (delegates[staker] != address(0)) {
                    proposal.votingPowerSnapshot[delegates[staker]] += balance;
                }
            }
        }
    }
    
    /**
     * @dev Casts a vote on a proposal
     * @param proposalId ID of the proposal
     * @param support True for voting in favor, false for voting against
     */
    function castVote(uint256 proposalId, bool support) external nonReentrant {
        _castVote(proposalId, support, msg.sender);
    }
    
    /**
     * @dev Internal vote casting function
     */
    function _castVote(uint256 proposalId, bool support, address voter) internal {
        if (proposalId == 0 || proposalId > proposalCount) {
            revert InvalidProposalId();
        }
        
        Proposal storage proposal = proposals[proposalId];
        
        if (getProposalState(proposalId) != ProposalState.Active) {
            revert ProposalNotActive();
        }
        
        if (proposal.votes[voter] != Vote.None) {
            revert AlreadyVoted();
        }
        
        // se snapshotted voting power
        uint256 weight = proposal.votingPowerSnapshot[voter];
        if (weight == 0) {
            revert InsufficientVotingPower();
        }
        
        // Record the vote
        if (support) {
            proposal.votesFor += weight;
            proposal.votes[voter] = Vote.For;
        } else {
            proposal.votesAgainst += weight;
            proposal.votes[voter] = Vote.Against;
        }
        
        emit VoteCast(voter, proposalId, support, weight);
    }

    /**
     * @dev Security enhancement: Batch voting
     */
    function batchVote(uint256[] calldata proposalIds, bool[] calldata supportList) external {
        require(proposalIds.length == supportList.length, "Array length mismatch");
        require(proposalIds.length <= 10, "Too many proposals"); // Prevent gas issues

        for (uint256 i = 0; i < proposalIds.length; i++) {
            _castVote(proposalIds[i], supportList[i], msg.sender);
        }
    }
    
    /**
     * @dev Executes a successful proposal after the voting period and execution delay
     * @param proposalId ID of the proposal to execute
     */
    function executeProposal(uint256 proposalId) external nonReentrant {
        if (proposalId == 0 || proposalId > proposalCount) {
            revert InvalidProposalId();
        }
        
        Proposal storage proposal = proposals[proposalId];
        
        if (getProposalState(proposalId) != ProposalState.Succeeded) {
            revert ProposalNotSucceeded();
        }
        
        if (proposal.executed) {
            revert ProposalAlreadyExecuted();
        }
        
        // Security fix: Check execution window and delay
        uint256 executionStart = proposal.createdAt + votingPeriod + executionDelay;
        if (block.timestamp < executionStart) {
            revert ProposalNotActive();
        }
        
        // Security fix: Check grace period expiry
        if (block.timestamp > proposal.executionWindow) {
            revert ExecutionWindowClosed();
        }
        
        proposal.executed = true;
        
        // Execute the proposal with additional validation
        (bool success, ) = proposal.target.call(proposal.callData);
        require(success, "Proposal execution failed");
        
        emit ProposalExecuted(proposalId);
    }

    /**
     * @dev Security enhancement: Delegate voting
     */
    function delegateVote(address delegate) external {
        require(delegate != msg.sender, "Cannot delegate to self");
        require(sETHToken.balanceOf(msg.sender) > 0, "No voting power to delegate");
        
        address currentDelegate = delegates[msg.sender];
        uint256 voterBalance = sETHToken.balanceOf(msg.sender);
        
        // Remove from current delegate
        if (currentDelegate != address(0)) {
            delegatedVotes[currentDelegate] -= voterBalance;
        }

        // Add to new delegate
        delegates[msg.sender] = delegate;
        if (delegate != address(0)) {
            delegatedVotes[delegate] += voterBalance;
        }
        
        emit VoteDelegated(msg.sender, delegate);
    }
    
    /**
     * @dev Cancels a proposal (only by the proposer or admin)
     * @param proposalId ID of the proposal to cancel
     */
    function cancelProposal(uint256 proposalId) external nonReentrant {
        if (proposalId == 0 || proposalId > proposalCount) {
            revert InvalidProposalId();
        }
        
        Proposal storage proposal = proposals[proposalId];
        
        require(!proposal.executed, "Proposal already executed");
        require(!proposal.canceled, "Proposal already canceled");
        require(
            msg.sender == proposal.proposer || msg.sender == owner(),
            "Only proposer or admin can cancel"
        );
        
        proposal.canceled = true;
        
        emit ProposalCanceled(proposalId);
    }
    
    /**
     * @dev Gets the current state of a proposal
     * @param proposalId ID of the proposal
     */
    function getProposalState(uint256 proposalId) public view returns (ProposalState) {
        if (proposalId == 0 || proposalId > proposalCount) {
            return ProposalState.Defeated;
        }
        
        Proposal storage proposal = proposals[proposalId];
        
        if (proposal.canceled) {
            return ProposalState.Canceled;
        }
        
        if (proposal.executed) {
            return ProposalState.Executed;
        }
        
        // Security fix: Check execution window expiry
        if (block.timestamp > proposal.executionWindow) {
            return ProposalState.Expired;
        }
        
        if (block.timestamp <= proposal.createdAt.add(votingPeriod)) {
            return ProposalState.Active;
        }
        
        if (proposal.votesFor > proposal.votesAgainst && proposal.votesFor >= quorum) {
            return ProposalState.Succeeded;
        }
        
        return ProposalState.Defeated;
    }
    
    /**
     * @dev Gets details of a proposal
     * @param proposalId ID of the proposal
     */
    function getProposalDetails(uint256 proposalId) external view returns (ProposalDetails memory) {
        if (proposalId == 0 || proposalId > proposalCount) {
            revert InvalidProposalId();
        }
        
        Proposal storage proposal = proposals[proposalId];
        
        return ProposalDetails({
            proposer: proposal.proposer,
            description: proposal.description,
            callDataHash: proposal.callDataHash,
            target: proposal.target,
            createdAt: proposal.createdAt,
            votesFor: proposal.votesFor,
            votesAgainst: proposal.votesAgainst,
            executed: proposal.executed,
            canceled: proposal.canceled,
            state: getProposalState(proposalId),
            executionWindow: proposal.executionWindow
        });
    }

    /**
     * @dev Security enhancement: Admin pruning of expired proposals
     */
    function pruneExpiredProposals() external onlyOwner {
        _pruneExpiredProposals();
    }
    
    function _pruneExpiredProposals() internal {
        uint256 pruned = 0;
        uint256 currentOldest = oldestActiveProposal;
        
        for (uint256 i = currentOldest; i <= proposalCount && pruned < 50; i++) {
            if (proposals[i].id == 0) continue;
            
            if (getProposalState(i) == ProposalState.Expired) {
                delete proposals[i];
                pruned++;
                oldestActiveProposal = i + 1;
                emit ProposalExpired(i);
            } else {
                break;
            }
        }
        
        if (pruned > 0) {
            proposalCount -= pruned;
            emit ProposalsPruned(pruned);
        }
    }

    /**
     * @dev Security enhancement: Allowed target management
     */
    function addAllowedTarget(address target) external onlyOwner {
        require(target != address(0), "Invalid target address");
        allowedTargets[target] = true;
        emit TargetAllowed(target, true);
    }

    function removeAllowedTarget(address target) external onlyOwner {
        allowedTargets[target] = false;
        emit TargetAllowed(target, false);
    }
    
    /**
     * @dev Gets the proposer of a proposal
     * @param proposalId ID of the proposal
     */
    function getProposalProposer(uint256 proposalId) external view returns (address) {
        require(proposalId > 0 && proposalId <= proposalCount, "Invalid proposal ID");  // FIXED
        return proposals[proposalId].proposer;
    }
    
    /**
     * @dev Gets the description of a proposal
     * @param proposalId ID of the proposal
     */
    function getProposalDescription(uint256 proposalId) external view returns (string memory) {
        require(proposalId > 0 && proposalId <= proposalCount, "Invalid proposal ID");  // FIXED
        return proposals[proposalId].description;
    }
    
    /**
     * @dev Gets the votes of a proposal
     * @param proposalId ID of the proposal
     */
    function getProposalVotes(uint256 proposalId) external view returns (uint256 votesFor, uint256 votesAgainst) {
        require(proposalId > 0 && proposalId <= proposalCount, "Invalid proposal ID");  // FIXED
        Proposal storage proposal = proposals[proposalId];
        return (proposal.votesFor, proposal.votesAgainst);
    }
    
    /**
     * @dev Gets how a specific user voted on a proposal
     * @param proposalId ID of the proposal
     * @param voter Address of the voter
     */
   function getVoteByUser(uint256 proposalId, address voter) external view returns (
        Vote vote,
        uint256 votingPower,
        bool hasVotingPower
    ) {
        if (proposalId == 0 || proposalId > proposalCount) {
            return (Vote.None, 0, false);
        }
        
        Proposal storage proposal = proposals[proposalId];
        uint256 power = proposal.votingPowerSnapshot[voter];
        
        return (
            proposal.votes[voter],
            power,
            power > 0
        );
    }
    
    /**
     * @dev Enhanced governance parameter updates with validation
     */
    function updateGovernanceParams(
        uint256 _votingPeriod,
        uint256 _executionDelay,
        uint256 _gracePeriod,
        uint256 _quorum
    ) external onlyOwner {
        require(_votingPeriod >= 1 days && _votingPeriod <= 30 days, "Invalid voting period");
        require(_executionDelay >= 1 hours && _executionDelay <= 7 days, "Invalid execution delay");
        require(_gracePeriod >= 1 hours && _gracePeriod <= 7 days, "Invalid grace period");
        require(_quorum >= 1 ether, "Invalid quorum");
        
        votingPeriod = _votingPeriod;
        executionDelay = _executionDelay;
        gracePeriod = _gracePeriod;
        quorum = _quorum;
    }
}
