import Darwin
import Foundation

/// Catches a fresh Battle.net launcher token for a headset login (as apps/client/grab-token.sh
/// does). Battle.net writes the token into the net.battle prefs and starts the Mac client, which is
/// killed at once, before it can spend it. Token values are never read, logged or shown: only sizes.
enum TokenRelay {
    static let timestampKey = "Launch Options/WoW/ACCOUNT_TS"

    /// What Battle.net launched.
    struct Launch {
        var flavor: Flavor
        var arguments: [String]
        /// Without -launcherlogin, Battle.net made no new token (its log: "SSO Token generation error:
        /// err=ERROR_API_NOT_READY"; restarting Battle.net fixes it).
        var hasToken: Bool { arguments.contains("-launcherlogin") }
    }

    /// The token's timestamp, which changes when Battle.net writes a new one.
    static func tokenTimestamp() async -> String? {
        guard let r = try? await Shell.run("/usr/bin/defaults", ["read", "net.battle", timestampKey], check: false),
              r.status == 0 else { return nil }
        return r.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A flavor's Mac client that's running now, if any.
    static func runningClient() -> (pid: pid_t, flavor: Flavor)? {
        let clients = Dictionary(uniqueKeysWithValues: Flavor.allCases.map { ($0.clientExecutable.path, $0) })
        for pid in allPIDs() {
            if let path = executablePath(pid), let flavor = clients[path] { return (pid, flavor) }
        }
        return nil
    }

    /// Waits for Battle.net to start a flavor's Mac client and kills it straight away.
    static func catchClientLaunch() async throws -> Launch {
        while true {
            if let (pid, flavor) = runningClient() {
                let args = arguments(pid) ?? []
                Darwin.kill(pid, SIGKILL)
                return Launch(flavor: flavor, arguments: args)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Waits up to 15 s for the token timestamp to move past `old`. The client can start before
    /// Battle.net writes the new token, and exporting then would relay the old, spent one.
    static func waitForNewToken(after old: String?) async throws -> Bool {
        for _ in 0..<150 {
            if let ts = await tokenTimestamp(), ts != old { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Where export writes (and Diagnostics never reads from).
    static var exportDirectory: URL { FileManager.default.temporaryDirectory.appending(path: "sptoken") }

    private static let tokenFileName = "spnetbattle.plist"

    private static func openOwnedDirectory(_ url: URL) -> Int32 {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return -1 }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
            close(fd)
            errno = EPERM
            return -1
        }
        return fd
    }

    private static func stagingDirectoryPID(_ name: String) -> pid_t? {
        guard let dash = name.firstIndex(of: "-"),
              let pid = pid_t(name[..<dash]), pid > 0,
              UUID(uuidString: String(name[name.index(after: dash)...])) != nil else { return nil }
        return pid
    }

    /// Streams `/usr/bin/defaults export <domain> -` through `/usr/bin/plutil -convert binary1 -o - -- -`
    /// directly into `fd` via a kernel pipe (so Swift never reads preference values into memory, no pathname
    /// is handed to either tool, and the output stays a compact binary1 plist matching `defaults export <file>`).
    static func exportDefaults(domain: String = "net.battle", to fd: Int32) async throws {
        let pipe = Pipe(), defaultsErr = Pipe(), plutilErr = Pipe()
        let defaults = Process()
        defaults.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        defaults.arguments = ["export", domain, "-"]
        defaults.standardInput = FileHandle.nullDevice
        defaults.standardOutput = pipe
        defaults.standardError = defaultsErr

        let plutil = Process()
        plutil.executableURL = URL(fileURLWithPath: "/usr/bin/plutil")
        plutil.arguments = ["-convert", "binary1", "-o", "-", "--", "-"]
        plutil.standardInput = pipe
        plutil.standardOutput = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        plutil.standardError = plutilErr

        let exited = DispatchGroup()
        exited.enter()
        plutil.terminationHandler = { _ in exited.leave() }
        do {
            try plutil.run()
        } catch {
            exited.leave()
            throw error
        }

        exited.enter()
        defaults.terminationHandler = { _ in exited.leave() }
        do {
            try defaults.run()
        } catch {
            exited.leave()
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
            plutil.terminate()
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    _ = plutilErr.fileHandleForReading.readDataToEndOfFile()
                    exited.wait()
                    cont.resume()
                }
            }
            throw error
        }

        // Close parent's copies of both pipe ends so plutil sees EOF as soon as defaults exits.
        try? pipe.fileHandleForWriting.close()
        try? pipe.fileHandleForReading.close()

        let (dStatus, dErr, pStatus, pErr) = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<(Int32, Data, Int32, Data), Never>) in
                DispatchQueue.global().async {
                    var plutilErrData = Data()
                    let errGroup = DispatchGroup()
                    errGroup.enter()
                    DispatchQueue.global().async {
                        plutilErrData = plutilErr.fileHandleForReading.readDataToEndOfFile()
                        errGroup.leave()
                    }
                    let defaultsErrData = defaultsErr.fileHandleForReading.readDataToEndOfFile()
                    errGroup.wait()
                    exited.wait()
                    cont.resume(returning: (defaults.terminationStatus, defaultsErrData,
                                            plutil.terminationStatus, plutilErrData))
                }
            }
        } onCancel: {
            defaults.terminate()
            plutil.terminate()
        }
        try Task.checkCancellation()
        guard dStatus == 0 else {
            let msg = String(data: dErr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw Failure(msg.isEmpty ? "defaults export exited with status \(dStatus)." : msg)
        }
        guard pStatus == 0 else {
            let msg = String(data: pErr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw Failure(msg.isEmpty ? "plutil exited with status \(pStatus)." : msg)
        }
    }

    /// Exports the net.battle prefs, token included, to a 0600 binary1 plist created atomically via
    /// O_CREAT|O_EXCL in a unique 0700 staging directory under exportDirectory (only this user can read),
    /// reclaiming any abandoned staging folders from interrupted runs first. On the device, the AppKit shim
    /// imports it from Library/spnetbattle.plist just before the client loads and wipes it.
    static func export() async throws -> URL {
        let base = exportDirectory
        var baseSt = stat()
        if lstat(base.path, &baseSt) != 0 {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let baseFd = openOwnedDirectory(base)
        guard baseFd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(baseFd) }
        _ = fchmod(baseFd, 0o700)
        scrubAbandoned(atDirFd: baseFd)
        let runName = "\(getpid())-\(UUID().uuidString)"
        guard mkdirat(baseFd, runName, 0o700) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let subFd = openat(baseFd, runName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard subFd >= 0 else {
            let e = errno
            _ = unlinkat(baseFd, runName, AT_REMOVEDIR)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(e))
        }
        defer { close(subFd) }
        let url = base.appending(path: runName).appending(path: tokenFileName)
        let fd = openat(subFd, tokenFileName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            let e = errno
            _ = unlinkat(baseFd, runName, AT_REMOVEDIR)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(e))
        }
        do {
            guard fchmod(fd, 0o600) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            try await exportDefaults(domain: "net.battle", to: fd)
            var st = stat()
            guard fstat(fd, &st) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid(), st.st_nlink == 1 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EFTYPE))
            }
            guard st.st_size > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
            guard st.st_size <= (1 << 20) else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EFBIG)) }
            guard fsync(fd) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            close(fd)
        } catch {
            close(fd)
            _ = scrubFile(atDirFd: subFd, name: tokenFileName)
            _ = unlinkat(baseFd, runName, AT_REMOVEDIR)
            throw error
        }
        return url
    }

    /// Reclaims any abandoned token files or per-export directories left under `dir` (default: exportDirectory)
    /// by an earlier force-quit or crash, anchoring all operations to verified directory descriptors, refusing
    /// symlinks and hard-linked files, touching only expected staging names (`<pid>-<uuid>/spnetbattle.plist`
    /// or legacy `spnetbattle.plist`), and leaving directories owned by live PIDs alone.
    static func scrubAbandoned(in dir: URL = exportDirectory) {
        let dirFd = openOwnedDirectory(dir)
        guard dirFd >= 0 else { return }
        defer { close(dirFd) }
        scrubAbandoned(atDirFd: dirFd)
    }

    private static func scrubAbandoned(atDirFd dirFd: Int32) {
        let dupFd = dup(dirFd)
        guard dupFd >= 0, let dp = fdopendir(dupFd) else {
            if dupFd >= 0 { close(dupFd) }
            return
        }
        defer { closedir(dp) }
        var names: [String] = []
        while let ent = readdir(dp) {
            let name = withUnsafePointer(to: ent.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(ent.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        for name in names {
            var st = stat()
            guard fstatat(dirFd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            if (st.st_mode & S_IFMT) == S_IFDIR {
                guard st.st_uid == getuid(), let pid = stagingDirectoryPID(name) else { continue }
                if kill(pid, 0) == 0 || errno == EPERM {
                    continue  // owned by another live companion process
                }
                let subFd = openat(dirFd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if subFd >= 0 {
                    var subSt = stat()
                    if fstat(subFd, &subSt) == 0, (subSt.st_mode & S_IFMT) == S_IFDIR, subSt.st_uid == getuid() {
                        _ = scrubFile(atDirFd: subFd, name: tokenFileName)
                    }
                    close(subFd)
                }
                _ = unlinkat(dirFd, name, AT_REMOVEDIR)
            } else if name == tokenFileName {
                _ = scrubFile(atDirFd: dirFd, name: name)
            }
        }
    }

    /// Overwrites a single-link, user-owned regular file anchored to a verified directory descriptor before
    /// unlinking it via `unlinkat`. Refuses symlinks and skips overwriting hard-linked or foreign-owned files.
    @discardableResult
    private static func scrubFile(atDirFd dirFd: Int32, name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return false }
        var ok = true
        let fd = openat(dirFd, name, O_WRONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd >= 0 {
            var st = stat()
            if fstat(fd, &st) != 0 {
                ok = false
            } else if (st.st_mode & S_IFMT) == S_IFREG && st.st_uid == getuid() && st.st_nlink == 1 {
                if st.st_size < 0 || st.st_size > (1 << 20) {
                    ok = false
                } else if st.st_size > 0 {
                    let zeros = [UInt8](repeating: 0, count: 4096)
                    var off: off_t = 0
                    while off < st.st_size {
                        let n = Int(min(off_t(zeros.count), st.st_size - off))
                        let w = zeros.withUnsafeBytes { pwrite(fd, $0.baseAddress, n, off) }
                        if w < 0, errno == EINTR { continue }
                        if w <= 0 { ok = false; break }
                        off += off_t(w)
                    }
                    if fsync(fd) != 0 { ok = false }
                }
            }
            close(fd)
        } else if errno != ENOENT && errno != ELOOP {
            ok = false
        }
        if unlinkat(dirFd, name, 0) != 0 && errno != ENOENT { ok = false }
        return ok
    }

    /// Overwrites a staged credential file with zeros before unlinking it (best effort, matching Pairing.swift),
    /// anchored to a verified user-owned parent directory descriptor, refusing symlinks and hard-linked targets,
    /// and removes its per-export staging directory if inside exportDirectory.
    /// Returns true only if overwrite (when regular, user-owned, and single-link), fsync, and unlink all
    /// succeeded (or the file was absent).
    @discardableResult
    static func scrub(_ file: URL) -> Bool {
        let parent = file.deletingLastPathComponent().standardizedFileURL
        let name = file.lastPathComponent
        let parentFd = openOwnedDirectory(parent)
        guard parentFd >= 0 else { return errno == ENOENT }
        let ok = scrubFile(atDirFd: parentFd, name: name)
        close(parentFd)
        let base = exportDirectory.standardizedFileURL
        if parent.deletingLastPathComponent().path == base.path,
           stagingDirectoryPID(parent.lastPathComponent) != nil {
            let baseFd = openOwnedDirectory(base)
            if baseFd >= 0 {
                _ = unlinkat(baseFd, parent.lastPathComponent, AT_REMOVEDIR)
                close(baseFd)
            }
        }
        return ok
    }

    // MARK: Processes

    private static func allPIDs() -> [pid_t] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(n) + 64)
        let got = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        return Array(pids.prefix(Int(max(got, 0))))
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }

    /// A process's arguments, without argv[0] (KERN_PROCARGS2: argc, the exec path, padding, argv).
    private static func arguments(_ pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = 4
        while i < size && buf[i] != 0 { i += 1 }
        while i < size && buf[i] == 0 { i += 1 }
        var args: [String] = []
        while args.count < argc && i < size {
            let start = i
            while i < size && buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return Array(args.dropFirst())
    }
}
