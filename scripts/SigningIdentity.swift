import Foundation
import Security

private func requireSuccess(_ status: OSStatus, _ operation: String) throws {
  guard status != errSecSuccess else { return }
  let detail = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
  throw EnrollmentError("\(operation): \(detail)")
}

private struct EnrollmentError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

private enum DER {
  static func item(_ tag: UInt8, _ body: Data) -> Data {
    var length = body.count
    if length < 128 { return Data([tag, UInt8(length)]) + body }
    var bytes: [UInt8] = []
    while length > 0 {
      bytes.append(UInt8(truncatingIfNeeded: length))
      length >>= 8
    }
    return Data([tag, 0x80 | UInt8(bytes.count)] + bytes.reversed()) + body
  }

  static func sequence(_ items: Data...) -> Data { item(0x30, items.reduce(into: Data(), +=)) }
  static func oid(_ bytes: UInt8...) -> Data { item(0x06, Data(bytes)) }
  static func bitString(_ bytes: Data, unusedBits: UInt8 = 0) -> Data {
    item(0x03, Data([unusedBits]) + bytes)
  }

  static func criticalExtension(_ id: Data, _ value: Data) -> Data {
    sequence(id, item(0x01, Data([0xff])), item(0x04, value))
  }

  static func time(_ date: Date) -> Data {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyy"
    let utcTime = formatter.string(from: date) <= "2049"
    formatter.dateFormat = utcTime ? "yyMMddHHmmss'Z'" : "yyyyMMddHHmmss'Z'"
    return item(utcTime ? 0x17 : 0x18, Data(formatter.string(from: date).utf8))
  }
}

private func issueCertificate(name: String, publicKey: SecKey, privateKey: SecKey) throws -> Data {
  var error: Unmanaged<CFError>?
  guard let publicKeyData = SecKeyCopyExternalRepresentation(publicKey, &error) else {
    if let error { throw error.takeRetainedValue() }
    throw EnrollmentError("Could not read the public key.")
  }
  var serial = [UInt8](repeating: 0, count: 16)
  try requireSuccess(SecRandomCopyBytes(kSecRandomDefault, serial.count, &serial), "Generate certificate serial")
  serial[0] = (serial[0] & 0x7f) | 1

  let rsaEncryption = DER.oid(0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01)
  let sha256WithRSA = DER.oid(0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b)
  let null = DER.item(0x05, Data())
  let signatureAlgorithm = DER.sequence(sha256WithRSA, null)
  let publicKeyInfo = DER.sequence(DER.sequence(rsaEncryption, null), DER.bitString(publicKeyData as Data))
  let subject = DER.sequence(DER.item(
    0x31, DER.sequence(DER.oid(0x55, 0x04, 0x03), DER.item(0x0c, Data(name.utf8)))))
  let now = Date()
  let validity = DER.sequence(
    DER.time(now.addingTimeInterval(-60)), DER.time(now.addingTimeInterval(3_650 * 86_400)))
  let extensions = DER.sequence(
    DER.criticalExtension(DER.oid(0x55, 0x1d, 0x13), DER.sequence()), // End entity
    DER.criticalExtension(DER.oid(0x55, 0x1d, 0x0f), DER.bitString(Data([0x80]), unusedBits: 7)),
    DER.criticalExtension(DER.oid(0x55, 0x1d, 0x25),
      DER.sequence(DER.oid(0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x03)))) // Code signing
  let tbs = DER.sequence(
    DER.item(0xa0, DER.item(0x02, Data([2]))), DER.item(0x02, Data(serial)), signatureAlgorithm,
    subject, validity, subject, publicKeyInfo, DER.item(0xa3, extensions))
  guard let signature = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, tbs as CFData, &error) else {
    if let error { throw error.takeRetainedValue() }
    throw EnrollmentError("Could not sign the certificate.")
  }
  return DER.sequence(tbs, signatureAlgorithm, DER.bitString(signature as Data))
}

private func createSigningKey(name: String, in keychain: SecKeychain) throws -> SecKey {
  var signingAccess: SecAccess?
  try requireSuccess(SecAccessCreate(name as CFString, [] as CFArray, &signingAccess), "Create signing access")
  guard let signingAccess else { throw EnrollmentError("Could not configure signing approval.") }
  let attributes: [String: Any] = [
    kSecUseKeychain as String: keychain,
    kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
    kSecAttrKeySizeInBits as String: 2048,
    // The macOS file-based keychain reads these from the outer dictionary.
    kSecAttrIsExtractable as String: false,
    kSecAttrAccess as String: signingAccess,
    kSecPrivateKeyAttrs as String: [
      kSecAttrIsPermanent as String: true,
      kSecAttrLabel as String: name,
    ],
  ]
  var keyError: Unmanaged<CFError>?
  guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &keyError) else {
    if let keyError { throw keyError.takeRetainedValue() }
    throw EnrollmentError("Could not generate the signing key.")
  }
  return privateKey
}

private func requireSigningApproval(_ privateItem: SecKeychainItem) throws {
  var access: SecAccess?
  try requireSuccess(SecKeychainItemCopyAccess(privateItem, &access), "Read signing access")
  guard let access,
    let entries = SecAccessCopyMatchingACLList(access, kSecACLAuthorizationSign) as? [SecACL],
    !entries.isEmpty
  else { throw EnrollmentError("Could not verify the key’s signing approval policy.") }
  for entry in entries {
    var applications: CFArray?
    var description: CFString?
    var selector = SecKeychainPromptSelector()
    try requireSuccess(SecACLCopyContents(entry, &applications, &description, &selector), "Read signing policy")
    guard let applications, CFArrayGetCount(applications) == 0 else {
      throw EnrollmentError("Signing requires approval each time. Run enrollment again and choose Allow in the Keychain prompt.")
    }
  }
}

private func enroll(name: String, keychainPath: String, trust: (Data) throws -> Void) throws {
  var keychain: SecKeychain?
  try requireSuccess(SecKeychainOpen(keychainPath, &keychain), "Open the login keychain")
  guard let keychain else { throw EnrollmentError("The login keychain is unavailable.") }

  let privateKey = try createSigningKey(name: name, in: keychain)
  let privateItem = unsafeBitCast(privateKey, to: SecKeychainItem.self)
  do {
    guard (SecKeyCopyAttributes(privateKey) as? [String: Any])?[kSecAttrIsExtractable as String] as? Bool == false else {
      throw EnrollmentError("Keychain did not create a nonexportable private key.")
    }
    try requireSigningApproval(privateItem)
    guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
      throw EnrollmentError("Could not read the generated public key.")
    }
    let certificate = try issueCertificate(name: name, publicKey: publicKey, privateKey: privateKey)
    guard SecCertificateCreateWithData(nil, certificate as CFData) != nil else {
      throw EnrollmentError("Could not parse the generated signing certificate.")
    }

    try requireSigningApproval(privateItem)
    try trust(certificate)
  } catch {
    let status = SecKeychainItemDelete(privateItem)
    if status != errSecSuccess {
      throw EnrollmentError("\(error.localizedDescription) Keychain also could not remove the incomplete key (OSStatus \(status)).")
    }
    throw error
  }
}

do {
  guard CommandLine.arguments.count == 4 else {
    throw EnrollmentError("Expected an identity name, a keychain path, and a temporary certificate path.")
  }
  let name = CommandLine.arguments[1]
  guard !name.isEmpty, name != "-", name.utf8.count <= 128,
    !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
  else { throw EnrollmentError("Choose a valid certificate name with SIGN_IDENTITY.") }
  let keychainPath = CommandLine.arguments[2]
  let certificateURL = URL(fileURLWithPath: CommandLine.arguments[3])
  try enroll(name: name, keychainPath: keychainPath) { certificate in
    try certificate.write(to: certificateURL, options: [.withoutOverwriting])
    let security = Process()
    security.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    security.arguments = ["add-trusted-cert", "-r", "trustRoot", "-p", "codeSign", "-k",
      keychainPath, certificateURL.path]
    try security.run()
    security.waitUntilExit()
    guard security.terminationStatus == 0 else {
      throw EnrollmentError("Could not trust the certificate for code signing.")
    }
  }
} catch {
  FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
  exit(EXIT_FAILURE)
}
