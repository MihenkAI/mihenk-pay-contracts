// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {MihenkRecordsRelayed} from "../src/MihenkRecordsRelayed.sol";

/// Appends any address it likes to the calldata, as an ERC-2771 forwarder does. Stands in for an honest relayer and
/// for an upgraded or misused one: either way it must not be able to write a record the writer did not sign.
contract AnyForwarder {
    function relay(address to, bytes calldata data, address claimedSender) external returns (bool ok, bytes memory ret) {
        (ok, ret) = to.call(abi.encodePacked(data, claimedSender));
    }
}

contract MihenkRecordsRelayedTest is Test {
    bytes32 internal constant KIND = "0G_STORAGE_DAILY";
    bytes32 internal constant SEAL = "EVIDENCE_SEAL";
    bytes32 internal constant ROOT = keccak256("root");
    string internal constant URI = "https://app.mihenkai.com/x402/0g?day=2026-12-02";
    bytes32 internal constant REC_TYPEHASH = keccak256("Record(bytes32 kind,uint32 day,bytes32 root,string uri)");
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    uint256 internal constant NOW = 1796299200; // 2026-12-03 12:00:00 UTC

    uint256 internal writerKey = 0xA11CE;
    uint256 internal strangerKey = 0xB0B;
    address internal writer;
    address internal stranger;

    AnyForwarder internal fwd;
    MihenkRecordsRelayed internal rec;

    event Recorded(bytes32 indexed kind, uint32 indexed day, bytes32 root, string uri);

    function setUp() public {
        vm.warp(NOW);
        writer = vm.addr(writerKey);
        stranger = vm.addr(strangerKey);
        fwd = new AnyForwarder();
        rec = new MihenkRecordsRelayed(address(fwd), writer);
    }

    // ---------------------------------------------------------------- helpers

    /// The writer's record signature, computed independently of the contract.
    function _sig(uint256 key, MihenkRecordsRelayed target, bytes32 kind, uint32 day, bytes32 root, string memory uri)
        internal
        view
        returns (bytes memory)
    {
        bytes32 domain = keccak256(
            abi.encode(DOMAIN_TYPEHASH, keccak256("MihenkRecords"), keccak256("1"), block.chainid, address(target))
        );
        bytes32 h = keccak256(abi.encode(REC_TYPEHASH, kind, day, root, keccak256(bytes(uri))));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, keccak256(abi.encodePacked("\x19\x01", domain, h)));
        return abi.encodePacked(r, s, v);
    }

    function _signedCall(bytes memory sig, uint32 day) internal pure returns (bytes memory) {
        return abi.encodeCall(MihenkRecordsRelayed.recordSigned, (KIND, day, ROOT, URI, sig));
    }

    // ----------------------------------------------------- relayed (gasless) path

    function testSignedRecordThroughForwarder() public {
        vm.expectEmit(true, true, false, true);
        emit Recorded(KIND, 20261202, ROOT, URI);
        (bool ok,) = fwd.relay(address(rec), _signedCall(_sig(writerKey, rec, KIND, 20261202, ROOT, URI), 20261202), writer);
        assertTrue(ok);
        assertEq(rec.rootOf(KIND, 20261202), ROOT);
        assertEq(rec.count(), 1);
    }

    function testAnyoneCanSubmitAWriterSignedRecord() public {
        bytes memory sig = _sig(writerKey, rec, KIND, 20261202, ROOT, URI);
        vm.prank(stranger);
        rec.recordSigned(KIND, 20261202, ROOT, URI, sig);
        assertEq(rec.rootOf(KIND, 20261202), ROOT);
    }

    function testForwarderCannotForge() public {
        // claims to be the writer on the direct path
        (bool ok,) = fwd.relay(address(rec), abi.encodeCall(MihenkRecordsRelayed.record, (KIND, 20261202, ROOT, URI)), writer);
        assertFalse(ok);
        // claims to be the writer on the signed path, with a junk, an empty and a stranger's signature
        bytes[3] memory sigs = [bytes(hex"1234"), bytes(""), _sig(strangerKey, rec, KIND, 20261202, ROOT, URI)];
        for (uint256 i; i < sigs.length; i++) {
            (ok,) = fwd.relay(address(rec), _signedCall(sigs[i], 20261202), writer);
            assertFalse(ok);
        }
        assertEq(rec.count(), 0);
        assertEq(rec.rootOf(KIND, 20261202), bytes32(0));
    }

    function testUnsignedRecordThroughForwarderReverts() public {
        vm.expectRevert(bytes("MihenkRecords: not writer"));
        vm.prank(address(fwd));
        rec.record(KIND, 20261202, ROOT, URI);
    }

    function testTamperedRecordRejected() public {
        bytes memory sig = _sig(writerKey, rec, KIND, 20261202, ROOT, URI);
        vm.expectRevert(bytes("MihenkRecords: not signed by writer"));
        rec.recordSigned(KIND, 20261202, keccak256("other root"), URI, sig);
        vm.expectRevert(bytes("MihenkRecords: not signed by writer"));
        rec.recordSigned(KIND, 20261201, ROOT, URI, sig);
        vm.expectRevert(bytes("MihenkRecords: not signed by writer"));
        rec.recordSigned(SEAL, 20261202, ROOT, URI, sig);
        vm.expectRevert(bytes("MihenkRecords: not signed by writer"));
        rec.recordSigned(KIND, 20261202, ROOT, "https://example.org", sig);
    }

    function testSignatureIsBoundToItsContract() public {
        MihenkRecordsRelayed other = new MihenkRecordsRelayed(address(fwd), writer);
        bytes memory sigForOther = _sig(writerKey, other, KIND, 20261202, ROOT, URI);
        vm.expectRevert(bytes("MihenkRecords: not signed by writer"));
        rec.recordSigned(KIND, 20261202, ROOT, URI, sigForOther);
        other.recordSigned(KIND, 20261202, ROOT, URI, sigForOther);
        assertEq(other.rootOf(KIND, 20261202), ROOT);
    }

    function testReplayDoesNothing() public {
        bytes memory sig = _sig(writerKey, rec, KIND, 20261202, ROOT, URI);
        rec.recordSigned(KIND, 20261202, ROOT, URI, sig);
        vm.expectRevert(bytes("MihenkRecords: already recorded"));
        rec.recordSigned(KIND, 20261202, ROOT, URI, sig);
    }

    function testRecordDigestMatchesIndependentHash() public view {
        bytes32 domain =
            keccak256(abi.encode(DOMAIN_TYPEHASH, keccak256("MihenkRecords"), keccak256("1"), block.chainid, address(rec)));
        bytes32 h = keccak256(abi.encode(REC_TYPEHASH, KIND, uint32(20261202), ROOT, keccak256(bytes(URI))));
        assertEq(rec.recordDigest(KIND, 20261202, ROOT, URI), keccak256(abi.encodePacked("\x19\x01", domain, h)));
    }

    // ---------------------------------------------------------------- direct path

    function testDirectWriteByWriter() public {
        vm.prank(writer);
        rec.record(SEAL, 20261202, ROOT, "https://app.mihenkai.com/evidence");
        assertEq(rec.rootOf(SEAL, 20261202), ROOT);
    }

    function testDirectWriteByStrangerReverts() public {
        vm.prank(stranger);
        vm.expectRevert(bytes("MihenkRecords: not writer"));
        rec.record(SEAL, 20261202, ROOT, "");
    }

    function testEmptyRootReverts() public {
        vm.prank(writer);
        vm.expectRevert(bytes("MihenkRecords: empty root"));
        rec.record(SEAL, 20261202, bytes32(0), "");
    }

    function testNoOverwrite() public {
        vm.startPrank(writer);
        rec.record(KIND, 20261202, ROOT, "");
        vm.expectRevert(bytes("MihenkRecords: already recorded"));
        rec.record(KIND, 20261202, keccak256("other"), "");
        vm.stopPrank();
    }

    // ----------------------------------------------------------------- day window

    function testWindow() public {
        uint32[3] memory okDays = [uint32(20261202), 20261126, 20261119]; // yesterday, 7 and 14 days back
        for (uint256 i; i < okDays.length; i++) {
            vm.prank(writer);
            rec.record(KIND, okDays[i], ROOT, "");
        }
        uint32[4] memory bad = [uint32(20261203), 20261204, 20261118, 20251202]; // today, tomorrow, 15 days, a year back
        for (uint256 i; i < bad.length; i++) {
            vm.prank(writer);
            vm.expectRevert(bytes("MihenkRecords: day out of window"));
            rec.record(KIND, bad[i], ROOT, "");
        }
    }

    function testWindowAppliesToSignedRecords() public {
        bytes memory sig = _sig(writerKey, rec, KIND, 20261203, ROOT, URI);
        vm.expectRevert(bytes("MihenkRecords: day out of window"));
        rec.recordSigned(KIND, 20261203, ROOT, URI, sig);
    }

    function testInvalidDates() public {
        uint32[6] memory bad = [uint32(20261131), 20260229, 20261300, 20261200, 2026120, 99991231];
        for (uint256 i; i < bad.length; i++) {
            vm.prank(writer);
            vm.expectRevert(bytes("MihenkRecords: invalid day"));
            rec.record(KIND, bad[i], ROOT, "");
        }
    }

    function testLeapDayAndYearEnd() public {
        vm.warp(1835483400); // 2028-03-01 00:30 UTC: 29 Feb 2028 is yesterday
        vm.prank(writer);
        rec.record(KIND, 20280229, ROOT, "");
        vm.warp(1798763400); // 2027-01-01 00:30 UTC: 31 Dec 2026 is yesterday
        vm.prank(writer);
        rec.record(KIND, 20261231, ROOT, "");
    }

    function testFuzzDayNumberMatchesTimestamp(uint256 t) public {
        t = 946684800 + (t % (73000 days)); // 2000-01-01 .. ~2199
        vm.warp(t + 1 days);
        uint32 ymd = _ymd(t);
        vm.prank(writer);
        rec.record(KIND, ymd, ROOT, ""); // yesterday is always inside the window
        assertEq(rec.rootOf(KIND, ymd), ROOT);
    }

    /// civil_from_days, independent of the contract's code path
    function _ymd(uint256 ts) internal pure returns (uint32) {
        int256 z = int256(ts / 1 days) + 719468;
        int256 era = z / 146097;
        int256 doe = z - era * 146097;
        int256 yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
        int256 y = yoe + era * 400;
        int256 doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        int256 mp = (5 * doy + 2) / 153;
        int256 d = doy - (153 * mp + 2) / 5 + 1;
        int256 m = mp < 10 ? mp + 3 : mp - 9;
        if (m <= 2) y += 1;
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint32(uint256(y * 10000 + m * 100 + d));
    }

    // ---------------------------------------------------------------- constructor

    function testConstructor() public {
        assertEq(rec.writer(), writer);
        assertEq(rec.trustedForwarder(), address(fwd));
        vm.expectRevert(bytes("MihenkRecords: zero address"));
        new MihenkRecordsRelayed(address(0), writer);
        vm.expectRevert(bytes("MihenkRecords: writer is forwarder"));
        new MihenkRecordsRelayed(writer, writer);
    }
}
