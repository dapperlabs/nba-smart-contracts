import "EVM"

/// Read-only state for the old BridgedTopShotMoments handover (dapperlabs/atlas-api#4125): owner(),
/// the royalty receiver and basis points, and the FLOW (in attoflow) held by each address passed in
/// `balancesOf` (the two COAs and the treasury, say). Run it before and after
/// hand_over_bridge_coas.cdc.
///
/// @param proxy - the BridgedTopShotMoments proxy (mainnet 0x84c6a2e6765E88427c41bB38C82a78b570e24709)
/// @param balancesOf - EVM addresses whose balance to report
access(all) fun main(proxy: String, balancesOf: [String]): {String: String} {
    let proxyAddr = EVM.addressFromString(proxy)
    // Any address works as `from` for a dry call; the zero address keeps it independent of signers.
    let from = EVM.addressFromString("0x0000000000000000000000000000000000000000")
    let out: {String: String} = {}

    out["owner"] = "0x".concat(readAddress(from, proxyAddr, "owner()").toString())
    out["royaltyAddress"] = "0x".concat(readAddress(from, proxyAddr, "royaltyAddress()").toString())
    out["royaltyBasisPoints"] = readUInt(from, proxyAddr, "royaltyBasisPoints()").toString()
    for a in balancesOf {
        out["balance:".concat(a)] = EVM.addressFromString(a).balance().attoflow.toString()
    }
    return out
}

access(all) fun read(_ from: EVM.EVMAddress, _ to: EVM.EVMAddress, _ sig: String): [UInt8] {
    let res = EVM.dryCall(
        from: from,
        to: to,
        data: EVM.encodeABIWithSignature(sig, []),
        gasLimit: 100_000,
        value: EVM.Balance(attoflow: 0)
    )
    assert(res.status == EVM.Status.successful, message: sig.concat(" read failed: ").concat(res.errorMessage))
    return res.data
}

access(all) fun readAddress(_ from: EVM.EVMAddress, _ to: EVM.EVMAddress, _ sig: String): EVM.EVMAddress {
    return EVM.decodeABI(types: [Type<EVM.EVMAddress>()], data: read(from, to, sig))[0] as! EVM.EVMAddress
}

access(all) fun readUInt(_ from: EVM.EVMAddress, _ to: EVM.EVMAddress, _ sig: String): UInt256 {
    return EVM.decodeABI(types: [Type<UInt256>()], data: read(from, to, sig))[0] as! UInt256
}
