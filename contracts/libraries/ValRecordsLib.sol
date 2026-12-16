// SPDX-License-Identifier: MIT
pragma solidity ^0.8.21;

import { IInvestmentsV2 } from "../interfaces/IInvestmentsV2.sol";

/// @title  ValRecordsLib - merges adapter valuations from spoke responses and records them in investments v2 (once per settlementId)
/// @notice Public library (separately deployed and linked) to reduce facet size.
///         Responses already use the investments v2 struct (bytes32 addresses), so chunks are concatenated without conversion.
library ValRecordsLib {
    function mergeAndRecord(address investments, uint64 productId, uint256 settlementId, bytes[] memory bufs) public {
        uint256 total;
        IInvestmentsV2.AdapterValuation[][] memory chunks = new IInvestmentsV2.AdapterValuation[][](bufs.length);
        for (uint256 i = 0; i < bufs.length; i++) {
            chunks[i] = abi.decode(bufs[i], (IInvestmentsV2.AdapterValuation[]));
            total += chunks[i].length;
        }
        if (total == 0) return;
        IInvestmentsV2.AdapterValuation[] memory merged = new IInvestmentsV2.AdapterValuation[](total);
        uint256 k;
        for (uint256 i = 0; i < chunks.length; i++)
            for (uint256 j = 0; j < chunks[i].length; j++) merged[k++] = chunks[i][j];
        // Revert if the investments module rejects the record, so contract state never diverges from it (its writes roll back with the EVM revert).
        IInvestmentsV2(investments).record_adapter_valuations(productId, settlementId, merged);
    }
}
