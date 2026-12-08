import Foundation
import Security

/// Only non-secret metadata belongs in UserDefaults. The API key never does.
enum OpenAIAPISettings {
    private static let organizationKey = "openaiAPI.organizationID"

    static var organizationID: String? {
        UserDefaults.standard.string(forKey: organizationKey)
    }

    static func enable(organizationID: String, adminKey: String) throws {
        guard validOrganizationID(organizationID), validCredential(adminKey) else {
            throw UsageError(message: "Revisa el ID de organización y la clave Admin.")
        }
        // Update Keychain first: a failed save must not enable the integration.
        try OpenAIAPIKeychain.save(adminKey, organizationID: organizationID)
        UserDefaults.standard.set(organizationID, forKey: organizationKey)
    }

    static func disable() throws {
        // Stop future reads even if the user declines a Keychain deletion prompt.
        UserDefaults.standard.removeObject(forKey: organizationKey)
        try OpenAIAPIKeychain.delete()
    }

    static func validOrganizationID(_ value: String) -> Bool {
        value.hasPrefix("org-") && (5...128).contains(value.utf8.count)
            && value.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0)
                    || (48...57).contains($0) || $0 == 45 || $0 == 95
            }
    }

    static func validCredential(_ value: String) -> Bool {
        // Do not infer privileges from a prefix. OpenAI validates the credential.
        (20...1024).contains(value.utf8.count)
            && value.utf8.allSatisfy { (33...126).contains($0) }
    }
}

/// User-supplied credential for a personal Mac; never a shared/bundled app secret.
/// Security.framework keeps it out of process arguments, shell history and files.
/// This ad-hoc-signed app uses the local macOS login Keychain and its default ACL.
/// Do not claim Data Protection / ThisDeviceOnly guarantees: kSecAttrAccessible
/// is not enforced by the file-based Keychain (Apple TN3137).
enum OpenAIAPIKeychain {
    private static let service = "io.github.thepatientlearner.aiusagemonitor.openai-api"
    private static let account = "organization-admin-key"

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    static func save(_ key: String, organizationID: String) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(key.utf8),
            kSecAttrGeneric as String: Data(organizationID.utf8),
            kSecAttrLabel as String: "AI Usage Monitor · OpenAI API",
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            attributes.forEach { item[$0.key] = $0.value }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw UsageError(message: "No se pudo guardar la clave en el Llavero.")
        }
    }

    static func read(organizationID: String) throws -> String {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecReturnAttributes as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        guard status == errSecSuccess,
              let item = result as? [String: Any],
              let organization = item[kSecAttrGeneric as String] as? Data,
              organization == Data(organizationID.utf8),
              let data = item[kSecValueData as String] as? Data,
              let key = String(data: data, encoding: .utf8),
              OpenAIAPISettings.validCredential(key) else {
            throw UsageError(message: "Clave API no disponible. Revisa el Llavero o configura la API de nuevo.")
        }
        return key
    }

    static func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw UsageError(message: "API desactivada. No se pudo borrar su clave del Llavero; vuelve a pulsar «Eliminar clave API».")
        }
    }
}
