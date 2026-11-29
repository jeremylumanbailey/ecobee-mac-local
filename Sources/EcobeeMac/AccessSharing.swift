import Foundation

struct AccessRequest: Codable, Equatable {
    let version: Int
    let kind: String
    let controllerID: String
    let publicKey: String
    let nonce: String
    let name: String
    let signature: String
}
struct PendingAccess: Codable { let request: AccessRequest; let privateKey: String }
struct AccessApproval: Codable {
    let version: Int
    let kind: String
    let request: AccessRequest
    let accessoryID: String
    let accessoryPublicKey: String
    let address: String
    let port: Int
}
struct MacAccessGrant: Codable, Identifiable {
    var id: String { request.controllerID }
    let request: AccessRequest
    let accessoryID: String
    var approval: AccessApproval?
    var fingerprint: String?
}
struct AccessSharingState: Codable {
    var pending: PendingAccess?
    var grants: [MacAccessGrant] = []
}

/// Export only these two public schemas, never PendingAccess or saved pairing data.
enum AccessFiles {
    static let maximumBytes = 32_768
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(value)
    }
    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        guard data.count <= maximumBytes else { throw AppFailure("This access file is too large.") }
        return try JSONDecoder().decode(type, from: data)
    }
    static func object<T: Encodable>(_ value: T) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any] else {
            throw AppFailure("Invalid access record.")
        }
        return object
    }
    static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        let data = try file.read(upToCount: maximumBytes + 1) ?? Data()
        return try decode(type, data)
    }
}
