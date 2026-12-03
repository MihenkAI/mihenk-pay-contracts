// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC2771Context} from "@openzeppelin/contracts/metatx/ERC2771Context.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @title MihenkRecordsRelayed
/// @author Mihenk AI (https://mihenkai.com)
/// @notice Append-only public records of Mihenk AI, for chains where a relayer pays the gas.
///         Each record is the root hash of a file Mihenk publishes, such as the daily 0G Storage archive or the
///         daily Merkle root of the evidence archive. A record is written once per kind and day and can never be
///         changed. The same roots are also written to MihenkRecords on other chains, so any copy can be checked
///         against the others.
/// @dev    Two ways to write, and both need the writer:
///         - record(): a direct call from the writer, which pays its own gas (same interface as MihenkRecords).
///         - recordSigned(): anyone may submit it, for example a gasless relayer through its ERC-2771 forwarder, but
///           it carries the writer's EIP-712 signature over the exact record, and this contract checks it.
///         Nothing is taken on trust from a forwarder: an upgraded or misused forwarder can refuse to relay, but it
///         cannot write a record the writer did not sign. Signatures are bound to this contract and chain, and each
///         (kind, day) slot can be written once, so replaying a signature does nothing.
///         Only completed UTC days from the last MAX_AGE_DAYS days can be recorded, which also bounds what a leaked
///         writer key could do. Revert reasons are plain strings, because some forwarders decode the inner revert data
///         as Error(string) for their status events.
contract MihenkRecordsRelayed is ERC2771Context, EIP712 {
    /// @notice The only address whose records are accepted, fixed at deployment.
    address public immutable writer;

    /// @notice How many days back a record may be, counted from today (UTC). Today itself is not allowed.
    uint256 public constant MAX_AGE_DAYS = 14;

    /// @notice EIP-712 type of a signed record.
    bytes32 public constant RECORD_TYPEHASH = keccak256("Record(bytes32 kind,uint32 day,bytes32 root,string uri)");

    /// @notice kind => UTC day (YYYYMMDD) => root hash. Zero means nothing recorded.
    mapping(bytes32 kind => mapping(uint32 day => bytes32 root)) public rootOf;

    /// @notice Number of records written.
    uint256 public count;

    event Recorded(bytes32 indexed kind, uint32 indexed day, bytes32 root, string uri);

    /// @param trustedForwarder_ the relayer's ERC-2771 forwarder (its proxy address); informational, see recordSigned
    /// @param writer_ the Mihenk address that signs every record (a plain key, not a smart account)
    constructor(address trustedForwarder_, address writer_)
        ERC2771Context(trustedForwarder_)
        EIP712("MihenkRecords", "1")
    {
        require(trustedForwarder_ != address(0) && writer_ != address(0), "MihenkRecords: zero address");
        require(trustedForwarder_ != writer_, "MihenkRecords: writer is forwarder");
        writer = writer_;
    }

    /// @notice Direct write by the writer.
    /// @param kind what the root is about, as a short ASCII label (for example "0G_STORAGE_DAILY")
    /// @param day  completed UTC day the file covers, as YYYYMMDD, at most MAX_AGE_DAYS before today
    /// @param root root hash of the file
    /// @param uri  where to find the file or how to check it
    function record(bytes32 kind, uint32 day, bytes32 root, string calldata uri) external {
        require(msg.sender == writer, "MihenkRecords: not writer");
        _record(kind, day, root, uri);
    }

    /// @notice Write a record the writer signed. Anyone can submit it; the signature is what counts.
    /// @param signature the writer's EIP-712 signature over Record(kind, day, root, uri) for this contract
    function recordSigned(bytes32 kind, uint32 day, bytes32 root, string calldata uri, bytes calldata signature)
        external
    {
        bytes32 digest =
            _hashTypedDataV4(keccak256(abi.encode(RECORD_TYPEHASH, kind, day, root, keccak256(bytes(uri)))));
        (address signer, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
        require(err == ECDSA.RecoverError.NoError && signer == writer, "MihenkRecords: not signed by writer");
        _record(kind, day, root, uri);
    }

    /// @notice The EIP-712 digest the writer signs for a record (for off-chain tools and checks).
    function recordDigest(bytes32 kind, uint32 day, bytes32 root, string calldata uri) external view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(RECORD_TYPEHASH, kind, day, root, keccak256(bytes(uri)))));
    }

    function _record(bytes32 kind, uint32 day, bytes32 root, string calldata uri) private {
        require(root != bytes32(0), "MihenkRecords: empty root");
        uint256 d = _dayNumber(day);
        uint256 today = block.timestamp / 1 days;
        require(d < today && today - d <= MAX_AGE_DAYS, "MihenkRecords: day out of window");
        require(rootOf[kind][day] == bytes32(0), "MihenkRecords: already recorded");
        rootOf[kind][day] = root;
        unchecked {
            ++count;
        }
        emit Recorded(kind, day, root, uri);
    }

    /// @dev YYYYMMDD -> days since 1970-01-01 (days_from_civil, H. Hinnant). Reverts on a date that does not exist.
    function _dayNumber(uint32 ymd) internal pure returns (uint256) {
        uint256 y = ymd / 10000;
        uint256 m = (ymd / 100) % 100;
        uint256 d = ymd % 100;
        require(
            y >= 2000 && y < 2200 && m >= 1 && m <= 12 && d >= 1 && d <= _daysInMonth(y, m),
            "MihenkRecords: invalid day"
        );
        if (m <= 2) y -= 1;
        uint256 era = y / 400;
        uint256 yoe = y - era * 400;
        uint256 mp = m > 2 ? m - 3 : m + 9;
        uint256 doy = (153 * mp + 2) / 5 + d - 1;
        uint256 doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
        return era * 146097 + doe - 719468;
    }

    function _daysInMonth(uint256 y, uint256 m) private pure returns (uint256) {
        if (m == 2) return (y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)) ? 29 : 28;
        if (m == 4 || m == 6 || m == 9 || m == 11) return 30;
        return 31;
    }
}
