import "EVM"

/// Moves the old BridgedTopShotMoments proxy off the two COAs that control it today, so that
/// nothing about it depends on Cadence (dapperlabs/atlas-api#4125). In one transaction:
///
///   1. the owner COA points the ERC-2981 royalty at `newRoyaltyReceiver` (same basis points),
///   2. the owner COA hands `owner()` to `newOwner`,
///   3. the royalty COA sends its whole EVM balance to `treasury`,
///   4. the owner COA sends its whole EVM balance to `treasury`.
///
/// The royalty is changed before ownership moves, so `newOwner` never has to send anything.
/// The balances are moved with an EVM value call, not a withdrawal to Cadence: the FLOW stays on
/// EVM, and the sub-1e-8 FLOW remainder that a withdrawal cannot represent moves too.
///
/// Authorizers (on mainnet both are signed by the same key today):
///   - ownerAccount:   the account that stores the proxy owner COA at /storage/evm
///                     (mainnet 0x0b2a3299cc857e29, COA 0x000000000000000000000002162fc1b83f629aba)
///   - royaltyAccount: the account that stores the royalty COA at /storage/evm
///                     (mainnet 0x065fb66f8d2d780a, COA 0x000000000000000000000002b4c7594cb1b9e654)
///
/// The expected COA addresses are arguments, so the transaction aborts if either signer is the wrong
/// account, and every step aborts the whole transaction on failure.
///
/// @param proxy - the BridgedTopShotMoments proxy (mainnet 0x84c6a2e6765E88427c41bB38C82a78b570e24709)
/// @param expectedOwnerCOA - the COA that is owner() today
/// @param expectedRoyaltyCOA - the COA that is the royalty receiver today
/// @param newOwner - the EVM account that becomes owner(); must not be a COA
/// @param newRoyaltyReceiver - the EVM account that receives royalties from now on; must not be a COA
/// @param royaltyBasisPoints - the royalty to keep (500 today)
/// @param treasury - the EVM account that receives both COAs' FLOW; must not be a COA
transaction(
    proxy: String,
    expectedOwnerCOA: String,
    expectedRoyaltyCOA: String,
    newOwner: String,
    newRoyaltyReceiver: String,
    royaltyBasisPoints: UInt128,
    treasury: String,
) {
    let ownerCOA: auth(EVM.Call) &EVM.CadenceOwnedAccount
    let royaltyCOA: auth(EVM.Call) &EVM.CadenceOwnedAccount
    let proxyAddr: EVM.EVMAddress
    let newOwnerAddr: EVM.EVMAddress
    let newRoyaltyReceiverAddr: EVM.EVMAddress
    let treasuryAddr: EVM.EVMAddress
    let treasuryPreBalance: UInt
    let sweptAttoflow: UInt

    prepare(
        ownerAccount: auth(BorrowValue) &Account,
        royaltyAccount: auth(BorrowValue) &Account,
    ) {
        self.ownerCOA = ownerAccount.storage.borrow<auth(EVM.Call) &EVM.CadenceOwnedAccount>(from: /storage/evm)
            ?? panic("No COA at /storage/evm in the owner account")
        self.royaltyCOA = royaltyAccount.storage.borrow<auth(EVM.Call) &EVM.CadenceOwnedAccount>(from: /storage/evm)
            ?? panic("No COA at /storage/evm in the royalty account")

        assert(
            self.ownerCOA.address().equals(EVM.addressFromString(expectedOwnerCOA)),
            message: "Owner account's COA is 0x".concat(self.ownerCOA.address().toString())
        )
        assert(
            self.royaltyCOA.address().equals(EVM.addressFromString(expectedRoyaltyCOA)),
            message: "Royalty account's COA is 0x".concat(self.royaltyCOA.address().toString())
        )

        self.proxyAddr = EVM.addressFromString(proxy)
        self.newOwnerAddr = EVM.addressFromString(newOwner)
        self.newRoyaltyReceiverAddr = EVM.addressFromString(newRoyaltyReceiver)
        self.treasuryAddr = EVM.addressFromString(treasury)

        // None of the new accounts may be a COA (the 0x000000000000000000000002 prefix), or this
        // transaction would leave the proxy just as dependent on Cadence as before.
        for target in [self.newOwnerAddr, self.newRoyaltyReceiverAddr, self.treasuryAddr] {
            assert(!isCOAAddress(target), message: "Target 0x".concat(target.toString()).concat(" is a COA"))
        }

        // The proxy must still be owned by the owner COA and pay the royalty COA, so a rerun or a
        // stale argument file fails here instead of half-applying.
        assert(
            readAddress(self.ownerCOA, self.proxyAddr, "owner()").equals(self.ownerCOA.address()),
            message: "owner() is no longer the owner COA"
        )
        assert(
            readAddress(self.ownerCOA, self.proxyAddr, "royaltyAddress()").equals(self.royaltyCOA.address()),
            message: "royaltyAddress() is no longer the royalty COA"
        )

        self.treasuryPreBalance = self.treasuryAddr.balance().attoflow
        self.sweptAttoflow = self.royaltyCOA.balance().attoflow + self.ownerCOA.balance().attoflow
    }

    execute {
        // 1. Royalty first, while the owner COA can still call onlyOwner functions.
        mustCall(self.ownerCOA, self.proxyAddr,
            data: EVM.encodeABIWithSignature(
                "setRoyaltyInfo((address,uint96))",
                [self.newRoyaltyReceiverAddr, royaltyBasisPoints]
            ),
            value: 0,
            what: "setRoyaltyInfo"
        )

        // 2. Ownership (OwnableUpgradeable, single step: takes effect at once).
        mustCall(self.ownerCOA, self.proxyAddr,
            data: EVM.encodeABIWithSignature("transferOwnership(address)", [self.newOwnerAddr]),
            value: 0,
            what: "transferOwnership"
        )

        // 3. and 4. Whole balances, read at execution time, so royalties that landed after the
        // plan was written move too.
        let royaltyBalance = self.royaltyCOA.balance().attoflow
        if royaltyBalance > 0 {
            mustCall(self.royaltyCOA, self.treasuryAddr, data: [], value: royaltyBalance, what: "sweep royalty COA")
        }
        let ownerBalance = self.ownerCOA.balance().attoflow
        if ownerBalance > 0 {
            mustCall(self.ownerCOA, self.treasuryAddr, data: [], value: ownerBalance, what: "sweep owner COA")
        }

        // Check the end state before the transaction commits. (Not a post block: the reads go
        // through dryCall, which Cadence does not allow in a view context.)
        assert(readAddress(self.royaltyCOA, self.proxyAddr, "owner()").equals(self.newOwnerAddr),
            message: "owner() is not the new owner")
        assert(readAddress(self.royaltyCOA, self.proxyAddr, "royaltyAddress()").equals(self.newRoyaltyReceiverAddr),
            message: "royaltyAddress() is not the new receiver")
        assert(readUInt(self.royaltyCOA, self.proxyAddr, "royaltyBasisPoints()") == UInt256(royaltyBasisPoints),
            message: "royaltyBasisPoints() changed")
        assert(self.royaltyCOA.balance().attoflow == 0, message: "Royalty COA still holds FLOW")
        assert(self.ownerCOA.balance().attoflow == 0, message: "Owner COA still holds FLOW")
        assert(self.treasuryAddr.balance().attoflow == self.treasuryPreBalance + self.sweptAttoflow,
            message: "Treasury did not receive exactly the swept FLOW")
    }
}

access(all) fun isCOAAddress(_ addr: EVM.EVMAddress): Bool {
    let b = addr.bytes
    var i = 0
    while i < 11 {
        if b[i] != 0 {
            return false
        }
        i = i + 1
    }
    return b[11] == 2
}

access(all) fun mustCall(
    _ coa: auth(EVM.Call) &EVM.CadenceOwnedAccount,
    _ to: EVM.EVMAddress,
    data: [UInt8],
    value: UInt,
    what: String
) {
    let res = coa.call(to: to, data: data, gasLimit: 200_000, value: EVM.Balance(attoflow: value))
    assert(res.status == EVM.Status.successful,
        message: what.concat(" failed: error code ").concat(res.errorCode.toString())
            .concat(", ").concat(res.errorMessage)
            .concat(", from 0x").concat(coa.address().toString())
            .concat(" to 0x").concat(to.toString())
    )
}

access(all) fun staticRead(_ coa: &EVM.CadenceOwnedAccount, _ to: EVM.EVMAddress, _ sig: String): [UInt8] {
    let res = coa.dryCall(
        to: to,
        data: EVM.encodeABIWithSignature(sig, []),
        gasLimit: 100_000,
        value: EVM.Balance(attoflow: 0)
    )
    assert(res.status == EVM.Status.successful, message: sig.concat(" read failed: ").concat(res.errorMessage))
    return res.data
}

access(all) fun readAddress(_ coa: &EVM.CadenceOwnedAccount, _ to: EVM.EVMAddress, _ sig: String): EVM.EVMAddress {
    return EVM.decodeABI(types: [Type<EVM.EVMAddress>()], data: staticRead(coa, to, sig))[0] as! EVM.EVMAddress
}

access(all) fun readUInt(_ coa: &EVM.CadenceOwnedAccount, _ to: EVM.EVMAddress, _ sig: String): UInt256 {
    return EVM.decodeABI(types: [Type<UInt256>()], data: staticRead(coa, to, sig))[0] as! UInt256
}
