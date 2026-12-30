import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The key of one login, stored beside its tokens. The control plane accepts
/// the tokens only together with a signature of this key.
///
/// On Macs the key is made in the Secure Enclave and never leaves it. What is
/// stored is a handle that no other computer can use. Any program that the user
/// runs can use the handle, though, and so can the next version of the CLI.
/// Elsewhere the key itself is stored, which protects tokens that leak alone,
/// for example through a log, but not a copy of the whole file.
public struct DeviceKey: Codable, Sendable, Equatable {
    enum Storage: String, Codable {
        case secureEnclave = "secure-enclave"
        case file
    }

    let storage: Storage
    let data: Data

    /// A new key, in the Secure Enclave if there is one that can be used.
    public static func create() -> DeviceKey {
        #if canImport(CryptoKit)
        // Virtual machines have none. A failure is no reason to refuse a login.
        if SecureEnclave.isAvailable, let key = try? SecureEnclave.P256.Signing.PrivateKey() {
            return DeviceKey(storage: .secureEnclave, data: key.dataRepresentation)
        }
        #endif
        return DeviceKey(storage: .file, data: P256.Signing.PrivateKey().rawRepresentation)
    }

    /// The public key as X and Y, and what signs with the private one.
    func load() throws -> (publicKey: Data, sign: @Sendable (Data) throws -> Data) {
        do {
            switch storage {
            case .file:
                let key = try P256.Signing.PrivateKey(rawRepresentation: data)
                return (key.publicKey.rawRepresentation, { try key.signature(for: $0).rawRepresentation })
            case .secureEnclave:
                #if canImport(CryptoKit)
                let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data)
                return (key.publicKey.rawRepresentation, { try key.signature(for: $0).rawRepresentation })
                #else
                throw CLIError.notLoggedIn("This login belongs to a Mac.")
                #endif
            }
        } catch let error as CLIError {
            throw error
        } catch {
            throw Self.unusable(error)
        }
    }

    static func unusable(_ error: any Error) -> CLIError {
        .notLoggedIn("The key of this login can't be used here (\(error.localizedDescription)).")
    }
}
