// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IInvestmentsV2 } from "../interfaces/IInvestmentsV2.sol";

/// @dev Test stand-in for the Investments v2 precompile (0x301). Emits records as events. Adapter valuations are
///      accepted once per settlement id, as in the real precompile.
contract MockInvestmentsV2 {
    event RequestRecorded(uint64 productId, bytes32 requestId, uint256 settlementId, bytes32 vault, bytes32 investor, uint8 orderType);
    event ApprovalsRecorded(uint64 productId, uint256 settlementId, bytes32[] requestIds, uint256[] receivables);
    event AllocationRecorded(bytes32 indexed requestId, uint64[] chains, bytes32[] adapters, uint256[] amounts);
    event AdapterValuationsRecorded(uint64 productId, uint256 settlementId, uint256 count);
    event SettlementRecorded(uint64 productId, uint256 settlementId, uint256 productNav);
    event RefundRecorded(uint64 productId, bytes32 requestId);
    uint256 public approvalCalls;
    mapping(uint64 => mapping(uint256 => bool)) public valsRecorded;
    mapping(bytes32 => uint256) public requestedOf;
    mapping(bytes32 => bool) public refundedOf;
    bytes32 public rejected; // approval batches containing this request are rejected (simulates a chunk that keeps failing)
    function setRejected(bytes32 requestId) external { rejected = requestId; }

    function record_investment_request(uint64 pid, bytes32 requestId, uint256 sid, uint64, bytes32 vault, bytes32 investor, uint256 amount, uint8 orderType) external {
        requestedOf[requestId] = amount;
        emit RequestRecorded(pid, requestId, sid, vault, investor, orderType);
    }
    /// @dev Like the real pallet, closes only recorded requests: an unknown or already refunded id reverts with
    ///      RequestNotFound. Approval is not checked (storing every approval would raise the gas of large approval
    ///      batches past other tests' gas limits).
    function record_investment_refund(uint64 pid, bytes32 requestId) external {
        require(requestedOf[requestId] != 0 && !refundedOf[requestId], "RequestNotFound");
        refundedOf[requestId] = true;
        emit RefundRecorded(pid, requestId);
    }
    function record_investment_approvals(uint64 pid, uint256 sid, IInvestmentsV2.InvestmentApprovalInput[] calldata a) external {
        approvalCalls++;
        bytes32[] memory ids = new bytes32[](a.length);
        uint256[] memory amts = new uint256[](a.length);
        for (uint256 i = 0; i < a.length; i++) {
            (ids[i], amts[i]) = (a[i].request_id, a[i].receivable_amount);
            require(rejected == bytes32(0) || ids[i] != rejected, "ApprovalRejected");
            IInvestmentsV2.Allocation[] calldata al = a[i].allocations;
            uint64[] memory cs = new uint64[](al.length);
            bytes32[] memory ads = new bytes32[](al.length);
            uint256[] memory xs = new uint256[](al.length);
            uint256 sum;
            for (uint256 j = 0; j < al.length; j++) { (cs[j], ads[j], xs[j]) = (al[j].adapter_chain_id, al[j].adapter_address, al[j].amount); sum += xs[j]; }
            require(sum == requestedOf[a[i].request_id], "AllocationSumMismatch"); // sum of allocations must equal the request amount (deposit assets or redeem shares)
            emit AllocationRecorded(a[i].request_id, cs, ads, xs);
        }
        emit ApprovalsRecorded(pid, sid, ids, amts);
    }
    function record_adapter_valuations(uint64 pid, uint256 sid, IInvestmentsV2.AdapterValuation[] calldata v) external {
        require(!valsRecorded[pid][sid], "AdapterValuationsAlreadyRecorded");
        valsRecorded[pid][sid] = true;
        emit AdapterValuationsRecorded(pid, sid, v.length);
    }
    function record_settlement(uint64 pid, uint256 sid, IInvestmentsV2.TrancheSettle[] calldata, uint256, uint256 productNav) external {
        emit SettlementRecorded(pid, sid, productNav);
    }
}
