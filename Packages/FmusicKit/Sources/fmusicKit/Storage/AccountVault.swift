import Foundation
import Security

protocol CredentialVault: Sendable {
  func insert(_ data: Data, id: UUID) throws
  func read(_ id: UUID) throws -> Data
  func remove(_ id: UUID) throws
}

enum CredentialError: LocalizedError {
  case inaccessible, invalid, cleanup

  var errorDescription: String? {
    switch self {
    case .inaccessible: return "无法访问登录钥匙串。请解锁并允许 fmusic 访问后重试。"
    case .invalid: return "登录信息无法验证，已保留原有账号配置。"
    case .cleanup: return "旧凭据未能从钥匙串移除，请检查钥匙串访问权限。"
    }
  }
}

struct SystemCredentialVault: CredentialVault {
  private func query(_ id: UUID) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: "lol.levo.fmusic.login.v1",
     kSecAttrAccount as String: id.uuidString]
  }

  func insert(_ data: Data, id: UUID) throws {
    var item = query(id)
    item[kSecValueData as String] = data
    item[kSecAttrLabel as String] = "fmusic 登录凭据"
    #if os(iOS)
    item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    #endif
    guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw CredentialError.inaccessible }
  }

  func read(_ id: UUID) throws -> Data {
    var item = query(id)
    item[kSecReturnData as String] = true
    item[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess,
          let data = result as? Data else { throw CredentialError.inaccessible }
    return data
  }

  func remove(_ id: UUID) throws {
    let status = SecItemDelete(query(id) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { throw CredentialError.cleanup }
  }
}
