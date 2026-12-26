import CryptoKit
import Darwin
import Foundation

extension Vault {
    /// A local default for the connection picker. Reading it never starts Tor.
    public func preferredRoute(for name: String, chain: Chain) -> Route {
        guard let id = try? syncPreferenceID(name, chain: chain),
              let directory = try? openSyncDirectory(create: false) else { return .offline }
        defer { close(directory) }
        let fd = openat(directory, id, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .offline }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              info.st_size == SHA256.byteCount,
              let expected = try? syncFingerprint(id, name: name, chain: chain) else { return .offline }
        var data = Data(count: SHA256.byteCount)
        let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        return count == expected.count && data == expected ? .automaticTor : .offline
    }

    /// No entry represents Offline. Do not create files just to clear a choice.
    public func rememberAutomaticTor(_ enabled: Bool, for name: String, chain: Chain) throws {
        let id = try syncPreferenceID(name, chain: chain)
        let marker = enabled ? try syncFingerprint(id, name: name, chain: chain) : nil
        guard let directory = try openSyncDirectory(create: enabled) else { return }
        defer { close(directory) }
        guard unlinkat(directory, id, 0) == 0 || errno == ENOENT else { throw EngineError.files }
        guard let marker else { return }
        // A failed or interrupted replacement must leave the default Offline.
        let fd = openat(directory, id, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw EngineError.files }
        let count = marker.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard close(fd) == 0, count == marker.count else {
            unlinkat(directory, id, 0)
            throw EngineError.files
        }
    }

    private func openSyncDirectory(create: Bool) throws -> Int32? {
        let path = root.appendingPathComponent(".sync").path
        if create && mkdir(path, 0o700) != 0 && errno != EEXIST { throw EngineError.files }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && !create && errno == ENOENT { return nil }
        guard fd >= 0 else { throw EngineError.files }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            throw EngineError.files
        }
        return fd
    }

    private func syncPreferenceID(_ name: String, chain: Chain) throws -> String {
        guard root.isFileURL, Vault.validName(name) else { throw EngineError.invalidName }
        let path = folder(chain).appendingPathComponent(name).standardizedFileURL.path
        let digest = SHA256.hash(data: Data(path.precomposedStringWithCanonicalMapping.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // Bind the opt-in to the enrolled file without opening wallet keys.
    // The wallet cache changes during normal scans and is deliberately ignored.
    private func syncFingerprint(_ id: String, name: String, chain: Chain) throws -> Data {
        let file = folder(chain).appendingPathComponent(name).appendingPathExtension("keys")
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_size > 0 else { throw EngineError.files }
        let birth = info.st_birthtimespec
        let modified = info.st_mtimespec
        let stamp = "v1:\(id):\(info.st_ino):\(info.st_size):\(birth.tv_sec):\(birth.tv_nsec):\(modified.tv_sec):\(modified.tv_nsec)"
        return Data(SHA256.hash(data: Data(stamp.utf8)))
    }
}
