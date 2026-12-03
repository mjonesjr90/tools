import RDSecurity

extension PairedHost {
    /// Where to connect, in the order to try: one endpoint per address, all on `port`.
    public var endpoints: [Endpoint] {
        addresses.map { Endpoint(host: $0, port: port) }
    }
}
