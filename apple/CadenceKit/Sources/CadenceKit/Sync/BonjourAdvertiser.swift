#if os(macOS)
import Foundation

/// Announces the Mac on the local network so iPhones can find it.
final class BonjourAdvertiser: NSObject, NetServiceDelegate {
    private let service: NetService

    init(name: String, port: UInt16) {
        service = NetService(domain: "", type: "_cadence._tcp.", name: name, port: Int32(port))
        super.init()
        service.delegate = self
    }

    func start() { service.publish() }
    func stop() { service.stop() }
}

extension AppModel {
    func advertise(name: String, port: UInt16) {
        stopAdvertising()
        let advertiser = BonjourAdvertiser(name: name, port: port)
        advertiser.start()
        bonjour = advertiser
    }

    func stopAdvertising() {
        (bonjour as? BonjourAdvertiser)?.stop()
        bonjour = nil
    }
}
#endif
