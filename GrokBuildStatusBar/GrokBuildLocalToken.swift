import Foundation
import SQLite3
import Security
import CommonCrypto

enum GrokBuildLocalToken {
    enum ImportError: LocalizedError {
        case grokBuildNotInstalled
        case dbMissing
        case openFailed
        case tokenMissing
        case keychainRefused
        case decryptFailed

        var errorDescription: String? {
            switch self {
            case .grokBuildNotInstalled: return String(localized: "Grok Build is not installed")
            case .dbMissing: return String(localized: "Grok Build local database not found")
            case .openFailed: return String(localized: "Cannot read Grok Build database")
            case .tokenMissing: return String(localized: "No accessToken in Grok Build database; sign in to Grok Build first")
            case .keychainRefused: return String(localized: "Keychain denied Cursor Safe Storage; click Always Allow and import again")
            case .decryptFailed: return String(localized: "Cannot decrypt Grok Build accessToken; sign in to Grok Build again")
            }
        }
    }

    // 本机 Grok Build 当前登录：token + 邮箱 + 会员类型（用来区分旧套餐 / 融合）
    struct LocalProfile: Equatable {
        var token: String
        var email: String?
        var membershipType: String?
        var databaseURL: URL
        var configRoot: URL
    }

    // 扫描到的安装目录（未必已登录）
    struct DiscoveredInstall: Identifiable, Equatable {
        var id: String { databaseURL.path }
        var databaseURL: URL
        var configRoot: URL
        var email: String?
        var hasToken: Bool
    }

    // 桌面端默认安装路径（二进制仍可能叫 Cursor.app）
    private static let appPath = "/Applications/Cursor.app"
    private static let tokenKey = "cursorAuth/accessToken"
    private static let emailKey = "cursorAuth/cachedEmail"
    private static let membershipKey = "cursorAuth/stripeMembershipType"
    // 开启 authTokenEncryptionAtRest 后的密封前缀（系统侧仍用 cursor-safe-storage）
    private static let sealedPrefix = "cursor-safe-storage:v1:"
    // Electron safeStorage / Chromium OSCrypt 的 Keychain 项（系统弹窗名仍可能是 Cursor）
    private static let keychainService = "Cursor Safe Storage"
    private static let keychainAccounts = ["Cursor Key", "Cursor"]

    static var isGrokBuildInstalled: Bool {
        FileManager.default.fileExists(atPath: appPath)
            || FileManager.default.fileExists(atPath: defaultDatabaseURL.path)
    }

    static var defaultDatabaseURL: URL {
        defaultConfigRoot
            .appendingPathComponent("User/globalStorage/state.vscdb")
    }

    static var defaultConfigRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Cursor")
    }

    // 兼容旧调用名
    static var dbURL: URL { defaultDatabaseURL }

    // SQLite 复制绑定字符串，避免 Swift 临时 CString 在 step 前被释放
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    // MARK: - Public reads

    static func readAccessToken() -> Result<String, ImportError> {
        readAccessToken(databaseURL: defaultDatabaseURL)
    }

    static func readAccessToken(configPath: String) -> Result<String, ImportError> {
        guard let db = resolveDatabaseURL(from: configPath) else { return .failure(.dbMissing) }
        return readAccessToken(databaseURL: db)
    }

    static func readAccessToken(databaseURL: URL) -> Result<String, ImportError> {
        switch readLocalProfile(databaseURL: databaseURL) {
        case .success(let profile): return .success(profile.token)
        case .failure(let err): return .failure(err)
        }
    }

    static func readLocalProfile(configPath: String? = nil) -> Result<LocalProfile, ImportError> {
        let db: URL
        if let configPath, let resolved = resolveDatabaseURL(from: configPath) {
            db = resolved
        } else {
            db = defaultDatabaseURL
        }
        return readLocalProfile(databaseURL: db)
    }

    static func readLocalProfile(databaseURL: URL) -> Result<LocalProfile, ImportError> {
        let path = databaseURL.path
        guard FileManager.default.fileExists(atPath: path) else {
            // 默认路径不存在时，当作未安装；自定义路径则报缺库
            if databaseURL.standardizedFileURL == defaultDatabaseURL.standardizedFileURL {
                return .failure(FileManager.default.fileExists(atPath: appPath) ? .dbMissing : .grokBuildNotInstalled)
            }
            return .failure(.dbMissing)
        }

        guard let values = readItemValues(
            databaseURL: databaseURL,
            keys: [tokenKey, emailKey, membershipKey]
        ) else {
            return .failure(.openFailed)
        }

        guard var token = values[tokenKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            return .failure(.tokenMissing)
        }
        if token.hasPrefix("\""), token.hasSuffix("\""), token.count >= 2 {
            token = String(token.dropFirst().dropLast())
        }
        switch unwrapStored(token) {
        case .success(let plain):
            let email = cleanOptional(values[emailKey])
            let membership = cleanOptional(values[membershipKey])
            return .success(LocalProfile(
                token: plain,
                email: email,
                membershipType: membership,
                databaseURL: databaseURL,
                configRoot: configRoot(for: databaseURL)
            ))
        case .failure(let err):
            return .failure(err)
        }
    }

    // 把用户填的路径归一成 state.vscdb：支持配置根、User、globalStorage、db 文件本身
    static func resolveDatabaseURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        var url = URL(fileURLWithPath: expanded)
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)

        if exists, !isDir.boolValue {
            return url.pathExtension.lowercased() == "vscdb" ? url : nil
        }

        // 目录：逐级探测常见布局
        let candidates = [
            url.appendingPathComponent("User/globalStorage/state.vscdb"),
            url.appendingPathComponent("globalStorage/state.vscdb"),
            url.appendingPathComponent("state.vscdb"),
        ]
        for candidate in candidates where FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        return nil
    }

    static func configRoot(for databaseURL: URL) -> URL {
        // .../User/globalStorage/state.vscdb → 上三级
        databaseURL
            .deletingLastPathComponent() // globalStorage
            .deletingLastPathComponent() // User
            .deletingLastPathComponent() // config root
    }

    // MARK: - Discovery

    // 全机常见位置 + Spotlight：找带 User/globalStorage/state.vscdb 的 Grok Build 配置
    static func discoverInstalls() -> [DiscoveredInstall] {
        var found: [URL] = []
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        found.append(defaultDatabaseURL)

        let support = home.appendingPathComponent("Library/Application Support")
        if let kids = try? fm.contentsOfDirectory(at: support, includingPropertiesForKeys: [.isDirectoryKey]) {
            for kid in kids {
                let name = kid.lastPathComponent.lowercased()
                // 默认 Application Support/Cursor，以及自定义目录名含 grok / cursor
                guard name.contains("cursor") || name.contains("grok") else { continue }
                let db = kid.appendingPathComponent("User/globalStorage/state.vscdb")
                found.append(db)
            }
        }

        // Spotlight：覆盖自定义 --user-data-dir（家目录内）
        found.append(contentsOf: spotlightDatabases())

        var unique: [URL] = []
        var seen = Set<String>()
        for url in found {
            let key = url.standardizedFileURL.path
            guard !seen.contains(key) else { continue }
            guard fm.fileExists(atPath: url.path) else { continue }
            seen.insert(key)
            unique.append(url.standardizedFileURL)
        }

        return unique.compactMap { db in
            let values = readItemValues(databaseURL: db, keys: [tokenKey, emailKey])
            let rawToken = values?[tokenKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasToken: Bool
            if let rawToken, !rawToken.isEmpty {
                hasToken = true
            } else {
                hasToken = false
            }
            return DiscoveredInstall(
                databaseURL: db,
                configRoot: configRoot(for: db),
                email: cleanOptional(values?[emailKey]),
                hasToken: hasToken
            )
        }
        .sorted { a, b in
            // 默认目录优先，其次有邮箱 / 有 token
            let aDefault = a.databaseURL.path == defaultDatabaseURL.path
            let bDefault = b.databaseURL.path == defaultDatabaseURL.path
            if aDefault != bDefault { return aDefault && !bDefault }
            if a.hasToken != b.hasToken { return a.hasToken && !b.hasToken }
            return (a.email ?? a.configRoot.path) < (b.email ?? b.configRoot.path)
        }
    }

    private static func spotlightDatabases() -> [URL] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        proc.arguments = [
            "kMDItemFSName == 'state.vscdb'",
            "-onlyin",
            FileManager.default.homeDirectoryForCurrentUser.path
        ]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return []
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8) ?? ""
        return text
            .split(whereSeparator: \.isNewline)
            .map { URL(fileURLWithPath: String($0)) }
            .filter { url in
                url.deletingLastPathComponent().lastPathComponent == "globalStorage"
                    && url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "User"
            }
    }

    // 明文 JWT/token 原样返回；cursor-safe-storage:v1: 密文用 Keychain 解封
    static func unwrapStored(_ value: String) -> Result<String, ImportError> {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(sealedPrefix) else { return .success(trimmed) }
        guard let password = safeStoragePassword() else { return .failure(.keychainRefused) }
        guard let plain = decryptSafeStorage(trimmed, password: password), !plain.isEmpty else {
            return .failure(.decryptFailed)
        }
        return .success(plain)
    }

    // MARK: - SQLite helpers

    private static func readItemValues(databaseURL: URL, keys: [String]) -> [String: String]? {
        var db: OpaquePointer?
        let path = databaseURL.path
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        let openAttempts: [(String, Int32)] = [
            ("file://\(encoded)?mode=ro&immutable=1", SQLITE_OPEN_READONLY | SQLITE_OPEN_URI),
            ("file://\(encoded)?mode=ro", SQLITE_OPEN_READONLY | SQLITE_OPEN_URI),
            (path, SQLITE_OPEN_READONLY),
        ]
        var opened = false
        for (filename, flags) in openAttempts {
            if sqlite3_open_v2(filename, &db, flags, nil) == SQLITE_OK, db != nil {
                opened = true
                break
            }
            if let db { sqlite3_close(db) }
            db = nil
        }
        guard opened, let db else { return nil }
        defer { sqlite3_close(db) }

        let sql = "SELECT value FROM ItemTable WHERE key = ? LIMIT 1"
        var result: [String: String] = [:]
        for key in keys {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { continue }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, key, -1, sqliteTransient)
            guard sqlite3_step(stmt) == SQLITE_ROW else { continue }
            if let text = columnText(stmt, 0) {
                result[key] = text
            }
        }
        return result
    }

    private static func cleanOptional(_ value: String?) -> String? {
        guard var s = value?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasPrefix("\""), s.hasSuffix("\""), s.count >= 2 {
            s = String(s.dropFirst().dropLast())
        }
        return s.isEmpty ? nil : s
    }

    private static func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        let type = sqlite3_column_type(stmt, index)
        if type == SQLITE_TEXT {
            guard let cStr = sqlite3_column_text(stmt, index) else { return nil }
            return String(cString: cStr)
        }
        if type == SQLITE_BLOB {
            guard let bytes = sqlite3_column_blob(stmt, index) else { return nil }
            let count = Int(sqlite3_column_bytes(stmt, index))
            let data = Data(bytes: bytes, count: count)
            // UTF-16LE（无 BOM）：ASCII 范围第二字节为 0
            if count >= 2, count.isMultiple(of: 2), data[0] != 0, data[1] == 0,
               let wide = String(data: data, encoding: .utf16LittleEndian) {
                return wide
            }
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    // MARK: - Keychain + OSCrypt

    // 读 Cursor Safe Storage 主密码（触发系统授权弹窗；选「始终允许」后不再打扰）
    private static func safeStoragePassword() -> String? {
        for account in keychainAccounts {
            if let pw = readKeychainPassword(service: keychainService, account: account) {
                return pw
            }
        }
        return readKeychainPassword(service: keychainService, account: nil)
    }

    private static func readKeychainPassword(service: String, account: String?) -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let account {
            query[kSecAttrAccount as String] = account
        }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // cursor-safe-storage:v1: + base64(v10 || AES-128-CBC ciphertext)
    private static func decryptSafeStorage(_ sealed: String, password: String) -> String? {
        let encoded = String(sealed.dropFirst(sealedPrefix.count))
        guard let blob = Data(base64Encoded: encoded) else { return nil }
        guard blob.count > 3, String(data: blob.prefix(3), encoding: .utf8) == "v10" else { return nil }
        let key = deriveOSCryptKey(password: password)
        guard let plain = aes128CBCDecrypt(Data(blob.dropFirst(3)), key: key) else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    // Chromium macOS OSCrypt：PBKDF2-HMAC-SHA1(password, "saltysalt", 1003, 16)
    private static func deriveOSCryptKey(password: String) -> Data {
        let salt = Array("saltysalt".utf8)
        var out = [UInt8](repeating: 0, count: 16)
        let pwBytes = Array(password.utf8)
        CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            pwBytes, pwBytes.count,
            salt, salt.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
            1003,
            &out, out.count
        )
        return Data(out)
    }

    // AES-128-CBC，IV = 16 个空格（0x20），PKCS7
    private static func aes128CBCDecrypt(_ ciphertext: Data, key: Data) -> Data? {
        guard !ciphertext.isEmpty, key.count == kCCKeySizeAES128 else { return nil }
        var iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        var out = [UInt8](repeating: 0, count: ciphertext.count + kCCBlockSizeAES128)
        var moved: size_t = 0
        let status: CCCryptorStatus = key.withUnsafeBytes { keyBytes in
            ciphertext.withUnsafeBytes { ctBytes in
                guard let keyPtr = keyBytes.baseAddress, let ctPtr = ctBytes.baseAddress else {
                    return CCCryptorStatus(kCCParamError)
                }
                return CCCrypt(
                    CCOperation(kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionPKCS7Padding),
                    keyPtr, key.count,
                    &iv,
                    ctPtr, ciphertext.count,
                    &out, out.count,
                    &moved
                )
            }
        }
        guard status == kCCSuccess else { return nil }
        return Data(out.prefix(moved))
    }
}
