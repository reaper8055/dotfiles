import AppKit
import Darwin
import Foundation
import MachO

// MARK: - Startup Hardening

/// Disables core dumps, ignores SIGPIPE, and marks ALL open descriptors >= 3 FD_CLOEXEC
/// via PROC_PIDLISTFDS without closing libSystem/libdispatch internal descriptors.
func hardenProcessStartup() {
    var rl = rlimit(rlim_cur: 0, rlim_max: 0)
    _ = setrlimit(RLIMIT_CORE, &rl)
    Darwin.signal(SIGPIPE, SIG_IGN)

    let selfPID = getpid()
    let fdInfoSize = MemoryLayout<proc_fdinfo>.stride
    let bytesNeeded = proc_pidinfo(selfPID, PROC_PIDLISTFDS, 0, nil, 0)
    if bytesNeeded > 0 {
        let capacity = Int(bytesNeeded) / fdInfoSize + 16
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let bytesFilled = fds.withUnsafeMutableBytes { rawBuf in
            proc_pidinfo(selfPID, PROC_PIDLISTFDS, 0, rawBuf.baseAddress, Int32(rawBuf.count))
        }
        if bytesFilled > 0 {
            let count = Int(bytesFilled) / fdInfoSize
            for idx in 0..<count {
                let fd = fds[idx].proc_fd
                if fd >= 3 {
                    let fl = Darwin.fcntl(fd, F_GETFD)
                    if fl != -1 {
                        _ = Darwin.fcntl(fd, F_SETFD, fl | FD_CLOEXEC)
                    }
                }
            }
            return
        }
    }

    for fd: Int32 in 3..<1024 {
        let fl = Darwin.fcntl(fd, F_GETFD)
        if fl != -1 {
            _ = Darwin.fcntl(fd, F_SETFD, fl | FD_CLOEXEC)
        }
    }
}

// MARK: - Shared libproc & Path Resolution Helpers

private func bsdInfo(for pid: pid_t) -> proc_bsdinfo? {
    guard pid > 1 else { return nil }
    var info = proc_bsdinfo()
    let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
    let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize)
    guard got == expectedSize else { return nil }
    return info
}

private func processPath(for pid: pid_t) -> String? {
    guard pid > 1 else { return nil }
    var pathBuf = [UInt8](repeating: 0, count: Int(4 * MAXPATHLEN))
    let pathLen = pathBuf.withUnsafeMutableBufferPointer { buf in
        proc_pidpath(pid, buf.baseAddress, UInt32(buf.count))
    }
    guard pathLen > 0 else { return nil }
    return String(decoding: pathBuf[..<Int(pathLen)], as: UTF8.self)
}

private func realpathString(_ cPath: UnsafePointer<CChar>) -> String? {
    guard let rp = Darwin.realpath(cPath, nil) else { return nil }
    defer { Darwin.free(rp) }
    let bytes = UnsafeBufferPointer(
        start: UnsafeRawPointer(rp).assumingMemoryBound(to: UInt8.self),
        count: strlen(rp)
    )
    return String(decoding: bytes, as: UTF8.self)
}

func isSameUIDProcess(_ pid: pid_t) -> Bool {
    guard let info = bsdInfo(for: pid) else { return false }
    return info.pbi_uid == getuid()
}

// MARK: - Caller Attestation & Race-Safe Sibling ssh-sk-helper Discovery

func isTrustedOpenSSHCaller(ppid: pid_t, cliMode: Bool) -> Bool {
    // Always reject direct outbound client/VCS parents even if YUBIKEY_ASKPASS_CLI=1 leaked into shell env
    if let parentPath = processPath(for: ppid),
       ["ssh", "sftp", "scp", "git", "git-remote-https"].contains(
           URL(fileURLWithPath: parentPath).lastPathComponent
       )
    {
        return false
    }
    if cliMode { return true }
    guard let info = bsdInfo(for: ppid) else { return false }
    let uid = getuid()
    guard info.pbi_uid == uid || info.pbi_uid == 0 else { return false }
    guard let path = processPath(for: ppid) else { return false }
    guard AskpassConstants.trustedBinaryPrefixes.contains(where: { path.hasPrefix($0) }) else {
        return false
    }
    let base = URL(fileURLWithPath: path).lastPathComponent
    return base == "ssh-agent" || base == "ssh-add" || base == "ssh-keygen"
}

struct SkHelperTarget: Sendable {
    let pid: pid_t
    let parentPID: pid_t
    let startSec: UInt64
    let startUsec: UInt64
}

private func inspectSkHelper(pid: pid_t, expectedPPID: pid_t, uid: uid_t) -> SkHelperTarget? {
    guard let info = bsdInfo(for: pid) else { return nil }
    guard info.pbi_ppid == UInt32(expectedPPID) else { return nil }
    guard info.pbi_uid == uid else { return nil }
    guard info.pbi_status != UInt32(SZOMB) else { return nil }
    guard (info.pbi_flags & UInt32(PROC_FLAG_INEXIT)) == 0 else { return nil }

    guard let path = processPath(for: pid) else { return nil }
    guard path.hasSuffix("/ssh-sk-helper") else { return nil }
    guard AskpassConstants.trustedSkHelperPrefixes.contains(where: { path.hasPrefix($0) }) else {
        return nil
    }

    return SkHelperTarget(
        pid: pid,
        parentPID: expectedPPID,
        startSec: info.pbi_start_tvsec,
        startUsec: info.pbi_start_tvusec
    )
}

func isSameLiveProcess(_ target: SkHelperTarget) -> Bool {
    guard let current = inspectSkHelper(pid: target.pid, expectedPPID: target.parentPID, uid: getuid()) else {
        return false
    }
    return current.startSec == target.startSec && current.startUsec == target.startUsec
}

func findLiveSkHelper(parentPID: pid_t) -> SkHelperTarget? {
    guard parentPID > 1 else { return nil }
    let uid = getuid()
    let selfPID = getpid()

    let bytesNeeded = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(parentPID), nil, 0)
    guard bytesNeeded > 0 else { return nil }

    let count = max(Int(bytesNeeded) / MemoryLayout<pid_t>.size + 8, 16)
    var pids = [pid_t](repeating: 0, count: count)
    let bytesFilled = pids.withUnsafeMutableBufferPointer { buf in
        proc_listpids(
            UInt32(PROC_PPID_ONLY),
            UInt32(parentPID),
            buf.baseAddress,
            Int32(buf.count * MemoryLayout<pid_t>.size)
        )
    }
    guard bytesFilled > 0 else { return nil }

    let foundCount = Int(bytesFilled) / MemoryLayout<pid_t>.size
    for idx in 0..<foundCount {
        let candidate = pids[idx]
        if candidate <= 1 || candidate == selfPID { continue }
        if let target = inspectSkHelper(pid: candidate, expectedPPID: parentPID, uid: uid) {
            return target
        }
    }
    return nil
}

// MARK: - Self Executable Resolution & Detached Post-PIN Watcher Spawn

func resolveSelfExecutablePath() -> String? {
    if let p = Bundle.main.executablePath, !p.isEmpty {
        return p.withCString { realpathString($0) } ?? p
    }
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    guard size > 0 && size <= 8192 else { return nil }
    var buf = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buf, &size) == 0 else { return nil }
    return buf.withUnsafeBufferPointer { ptr -> String? in
        guard let base = ptr.baseAddress else { return nil }
        if let resolved = realpathString(base) {
            return resolved
        }
        let len = strnlen(base, Int(size))
        return String(decoding: UnsafeRawBufferPointer(start: base, count: len), as: UTF8.self)
    }
}

/// Reads prompt bytes passed over an inherited anonymous pipe fd (verified S_IFIFO, non-blocking, <=4KB).
func readWatchPromptPipe(fd: Int32) -> String? {
    guard fd >= 3 else { return nil }
    defer { _ = Darwin.close(fd) }

    var st = stat()
    guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFIFO else {
        return nil
    }
    let fl = Darwin.fcntl(fd, F_GETFL)
    if fl != -1 {
        _ = Darwin.fcntl(fd, F_SETFL, fl | O_NONBLOCK)
    }

    var data = Data()
    var chunk = [UInt8](repeating: 0, count: 1024)
    while data.count < AskpassConstants.maxPromptBytes {
        let remaining = AskpassConstants.maxPromptBytes - data.count
        let n = chunk.withUnsafeMutableBytes { rawBuf in
            Darwin.read(fd, rawBuf.baseAddress, min(rawBuf.count, remaining))
        }
        if n > 0 {
            data.append(contentsOf: chunk[..<n])
        } else if n == 0 {
            break
        } else if errno == EINTR {
            continue
        } else {
            break
        }
    }
    guard !data.isEmpty else { return nil }
    return String(decoding: data, as: UTF8.self)
}

func spawnDetachedWatcher(
    executablePath: String,
    agentPID: pid_t,
    prompt: String,
    previousAppPID: pid_t?
) {
    // Pass prompt text over an inherited anonymous pipe fd (neither argv nor env carries prompt text)
    var pipeFDs: [Int32] = [-1, -1]
    guard Darwin.pipe(&pipeFDs) == 0 else {
        logDiagnostic("pipe() failed while spawning post-PIN watcher")
        return
    }
    var readFD = pipeFDs[0]
    let writeFD = pipeFDs[1]
    if readFD < 3 {
        let dupFD = Darwin.fcntl(readFD, F_DUPFD_CLOEXEC, 3)
        _ = Darwin.close(readFD)
        guard dupFD >= 3 else {
            _ = Darwin.close(writeFD)
            logDiagnostic("fcntl(F_DUPFD_CLOEXEC) failed while spawning post-PIN watcher")
            return
        }
        readFD = dupFD
    } else {
        // Mark parent's readFD CLOEXEC and explicitly inherit it only in the spawned watcher
        let rFlags = Darwin.fcntl(readFD, F_GETFD)
        if rFlags != -1 {
            _ = Darwin.fcntl(readFD, F_SETFD, rFlags | FD_CLOEXEC)
        }
    }
    defer { _ = Darwin.close(readFD) }

    let wFlags = Darwin.fcntl(writeFD, F_GETFL)
    if wFlags != -1 {
        _ = Darwin.fcntl(writeFD, F_SETFL, wFlags | O_NONBLOCK)
    }

    let promptBytes = Array(prompt.utf8.prefix(AskpassConstants.maxPromptBytes))
    promptBytes.withUnsafeBufferPointer { buf in
        guard let base = buf.baseAddress else { return }
        var off = 0
        while off < buf.count {
            let n = Darwin.write(writeFD, base.advanced(by: off), buf.count - off)
            if n > 0 {
                off += n
            } else if n == -1 && errno == EINTR {
                continue
            } else {
                break
            }
        }
    }
    _ = Darwin.close(writeFD)

    var args = [executablePath, "--watch-sk-helper", "\(agentPID)"]
    if let prev = previousAppPID, prev > 1 {
        args.append("\(prev)")
    }

    var cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
    cArgs.append(nil)
    defer {
        for ptr in cArgs { if let p = ptr { free(p) } }
    }

    // Strict allowlisted environment (strips DYLD_*, YUBIKEY_*, SSH_ASKPASS_PROMPT, etc.)
    let allowlist: Set<String> = [
        "HOME", "USER", "LOGNAME", "TMPDIR", "XDG_CONFIG_HOME", "__CF_USER_TEXT_ENCODING",
    ]
    var envPairs: [String] = [
        "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
        "\(AskpassConstants.watchPipeEnvKey)=\(readFD)",
    ]
    for (k, v) in ProcessInfo.processInfo.environment where allowlist.contains(k) {
        envPairs.append("\(k)=\(v)")
    }

    var cEnv: [UnsafeMutablePointer<CChar>?] = envPairs.map { strdup($0) }
    cEnv.append(nil)
    defer {
        for ptr in cEnv { if let p = ptr { free(p) } }
    }

    var fileActions: posix_spawn_file_actions_t?
    guard posix_spawn_file_actions_init(&fileActions) == 0 else {
        logDiagnostic("posix_spawn_file_actions_init failed while spawning watcher")
        return
    }
    defer { posix_spawn_file_actions_destroy(&fileActions) }

    posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_addinherit_np(&fileActions, readFD)

    var attr: posix_spawnattr_t?
    guard posix_spawnattr_init(&attr) == 0 else {
        logDiagnostic("posix_spawnattr_init failed while spawning watcher")
        return
    }
    defer { posix_spawnattr_destroy(&attr) }

    let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSID)
    posix_spawnattr_setflags(&attr, flags)

    var childPID: pid_t = 0
    let spawnRC = executablePath.withCString { pathPtr in
        cArgs.withUnsafeMutableBufferPointer { argBuf in
            cEnv.withUnsafeMutableBufferPointer { envBuf in
                posix_spawn(&childPID, pathPtr, &fileActions, &attr, argBuf.baseAddress, envBuf.baseAddress)
            }
        }
    }
    if spawnRC != 0 {
        logDiagnostic("posix_spawn watcher failed with errno \(spawnRC)")
    }
}

// MARK: - Page-Aligned, mlock-Pinned Zero-Swift-String PIN Pipeline

/// Dedicated page-aligned anonymous memory buffer pinned with `mlock` and wiped with `memset_s`.
/// Callers MUST invoke `zeroAndUnmap()` explicitly before any `Darwin._exit` call (which skips `deinit`).
struct LockedPinBuffer: ~Copyable {
    private var rawPtr: UnsafeMutableRawPointer?
    private let allocLen: Int
    private let didLock: Bool

    init?(capacity: Int) {
        let pageSize = max(4096, Int(Darwin.getpagesize()))
        let len = ((max(capacity, 16) + pageSize - 1) / pageSize) * pageSize
        guard let ptr = Darwin.mmap(
            nil,
            len,
            PROT_READ | PROT_WRITE,
            MAP_PRIVATE | MAP_ANON,
            -1,
            0
        ), ptr != MAP_FAILED else {
            return nil
        }
        self.rawPtr = ptr
        self.allocLen = len
        self.didLock = (Darwin.mlock(ptr, len) == 0)
    }

    var bytePointer: UnsafeMutablePointer<UInt8>? {
        rawPtr?.assumingMemoryBound(to: UInt8.self)
    }

    func writeToStdout(byteCount: Int) -> Bool {
        guard let buf = bytePointer, byteCount >= 0, byteCount <= allocLen else { return false }
        var offset = 0
        while offset < byteCount {
            let n = Darwin.write(STDOUT_FILENO, buf.advanced(by: offset), byteCount - offset)
            if n > 0 {
                offset += n
            } else if n == -1 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return offset == byteCount
    }

    mutating func zeroAndUnmap() {
        guard let ptr = rawPtr else { return }
        _ = memset_s(ptr, allocLen, 0, allocLen)
        if didLock {
            _ = Darwin.munlock(ptr, allocLen)
        }
        _ = Darwin.munmap(ptr, allocLen)
        rawPtr = nil
    }

    deinit {
        if let ptr = rawPtr {
            _ = memset_s(ptr, allocLen, 0, allocLen)
            if didLock {
                _ = Darwin.munlock(ptr, allocLen)
            }
            _ = Darwin.munmap(ptr, allocLen)
        }
    }
}

/// Overwrites `NSTextStorage.mutableString` characters in-place without allocating a Swift copy,
/// and clears any field-editor undo state.
@MainActor
func wipeSecureField(_ field: NSSecureTextField, in window: NSWindow?) {
    if let editor = window?.fieldEditor(false, for: field) as? NSTextView {
        if let ms = editor.textStorage?.mutableString {
            let len = ms.length
            if len > 0 {
                for idx in 0..<len {
                    ms.replaceCharacters(in: NSRange(location: idx, length: 1), with: "0")
                }
                ms.setString("")
            }
        }
        editor.undoManager?.removeAllActions()
    }
    field.stringValue = ""
}

/// Extracts UTF-8 bytes directly from `NSTextStorage.mutableString` via `CFStringGetBytes` into
/// a `LockedPinBuffer`, wipes the field, writes PIN + `\n` to `STDOUT_FILENO`, zeroes/unmaps
/// synchronously before returning, and redirects `STDOUT_FILENO` to `/dev/null` for instant EOF.
@MainActor
func extractAndEmitPIN(from field: NSSecureTextField, in window: NSWindow?) -> Bool {
    let mutableStr = (window?.fieldEditor(false, for: field) as? NSTextView)?
        .textStorage?.mutableString
    let sourceCF: CFString? = mutableStr.map { $0 as CFString }
        ?? (field.cell?.objectValue as? NSString).map { $0 as CFString }

    var utf8Len: CFIndex = 0
    var utf16Len: CFIndex = 0
    if let cf = sourceCF {
        utf16Len = CFStringGetLength(cf)
        if utf16Len > 0 {
            _ = CFStringGetBytes(
                cf,
                CFRange(location: 0, length: utf16Len),
                CFStringBuiltInEncodings.UTF8.rawValue,
                0,
                false,
                nil,
                0,
                &utf8Len
            )
        }
    }

    guard var pinBuf = LockedPinBuffer(capacity: Int(utf8Len) + 1),
          let buf = pinBuf.bytePointer else {
        wipeSecureField(field, in: window)
        logDiagnostic("Failed to allocate mlock-pinned PIN buffer")
        return false
    }

    var usedBytes: CFIndex = 0
    if let cf = sourceCF, utf16Len > 0, utf8Len > 0 {
        _ = CFStringGetBytes(
            cf,
            CFRange(location: 0, length: utf16Len),
            CFStringBuiltInEncodings.UTF8.rawValue,
            0,
            false,
            buf,
            utf8Len,
            &usedBytes
        )
    }
    wipeSecureField(field, in: window)

    let writeLen = Int(usedBytes) + 1
    buf[Int(usedBytes)] = 0x0A // '\n'

    let writeSucceeded = pinBuf.writeToStdout(byteCount: writeLen)
    // Explicit synchronous wipe/unmap BEFORE closing stdout or invoking Darwin._exit
    pinBuf.zeroAndUnmap()

    // Close STDOUT_FILENO immediately (via dup2 to /dev/null) so ssh_askpass sees instant EOF
    let devNull = Darwin.open("/dev/null", O_WRONLY)
    if devNull >= 0 {
        _ = Darwin.dup2(devNull, STDOUT_FILENO)
        if devNull != STDOUT_FILENO {
            _ = Darwin.close(devNull)
        }
    } else {
        _ = Darwin.close(STDOUT_FILENO)
    }

    if !writeSucceeded {
        logDiagnostic("Broken pipe or short write while emitting PIN to STDOUT_FILENO")
    }
    return writeSucceeded
}
