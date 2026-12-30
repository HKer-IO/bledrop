import BledropShare

/// `device_id`s, as INFO carries them: the same as the package's and Android's `FakePcs`, so
/// fingerprints match across platforms.
enum FakePcs {
    static let studio = key("68f53e51da51e02cac2fcf149f90d086")
    static let studio2 = key("23385f21a89e2ca951a05914ccfa417e")
    static let macbook = key("0c66d39a0c87577a23c70a75c8fce40e")
    static let studioReinstalled = key("f7be4be7b7dd3634dceebcb955e288df")
    static let den = key("d2040c551f58e52b0444b12fa3ea8254")

    private static func key(_ hex: String) -> PcKey {
        guard let key = PcKey.parseHex(hex) else { fatalError("not a device_id: \(hex)") }
        return key
    }
}

let allRadioProblems: [RadioProblem] = [.bluetoothOff, .permissionMissing, .permissionRefused, .locationOff]
let allTextProblems: [ShareTextProblem] = [.empty, .tooLong, .forbiddenCharacter]
let allFileProblems: [FileProblem] = [.empty, .noSpace, .tooMany, .unreadable, .noWifi, .cancelled]
