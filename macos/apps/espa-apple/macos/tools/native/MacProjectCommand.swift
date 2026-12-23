// SPDX-License-Identifier: MIT
#if os(macOS)
import Darwin
import Foundation

enum MacProjectCommand: String, CaseIterable, Identifiable, Decodable, Sendable {
    case path, list, disk

    var id: Self { self }
    var executable: String {
        switch self {
        case .path: "/bin/pwd"
        case .list: "/bin/ls"
        case .disk: "/bin/df"
        }
    }
    var arguments: [String] {
        switch self {
        case .path: ["-P"]
        case .list: ["-l", "."]
        case .disk: ["-h", "."]
        }
    }
    var display: String { ([executable] + arguments).joined(separator: " ") }

    struct Result: Sendable {
        let exitCode: Int32
        let output: String
        let truncated: Bool
    }

    func run(in directory: MacAuthorizedDirectory) async throws -> Result {
        let worker = Task.detached { try await self.execute(in: directory) }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }

    private func execute(in directory: MacAuthorizedDirectory) async throws -> Result {
        let hasScope = directory.selection.startAccessingSecurityScopedResource()
        defer { if hasScope { directory.selection.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        let folder = try directory.openVerified()
        defer { close(folder) }
        let pipe = Pipe()
        let capture = CommandOutputCapture()
        pipe.fileHandleForReading.readabilityHandler = { reader in
            let bytes = reader.availableData
            if bytes.isEmpty { reader.readabilityHandler = nil }
            capture.append(bytes)
        }
        defer { pipe.fileHandleForReading.readabilityHandler = nil }
        try Task.checkCancellation()
        let pid = try spawn(folder: folder, output: pipe.fileHandleForWriting.fileDescriptor)

        // Reap the exact child before releasing access, including after Stop or a timeout.
        var status: Int32 = 0
        var reaped = false
        defer {
            if !reaped {
                kill(pid, SIGKILL)
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            }
        }
        try pipe.fileHandleForWriting.close()
        let deadline = ContinuousClock.now + .seconds(15)
        while !reaped {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid { reaped = true; break }
            if waited < 0, errno != EINTR {
                // ECHILD means there is no longer a child to signal.
                reaped = errno == ECHILD
                throw macToolPOSIXError(errno)
            }
            if ContinuousClock.now >= deadline { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }
        let outputDeadline = ContinuousClock.now + .seconds(1)
        while !capture.ended, ContinuousClock.now < outputDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
        let (output, truncated) = capture.snapshot()
        let signal = status & 0x7f
        return Result(exitCode: signal == 0 ? (status >> 8) & 0xff : 128 + signal,
                      output: output, truncated: truncated)
    }

    private func spawn(folder: Int32, output: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        try checkMacToolPOSIX(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        // Change into the opened directory, even if another process changes its pathname.
        if #available(macOS 26, *) {
            try checkMacToolPOSIX(posix_spawn_file_actions_addfchdir(&actions, folder))
        } else {
            try checkMacToolPOSIX(posix_spawn_file_actions_addfchdir_np(&actions, folder))
        }
        try checkMacToolPOSIX(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try checkMacToolPOSIX(posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO))
        try checkMacToolPOSIX(posix_spawn_file_actions_adddup2(&actions, output, STDERR_FILENO))

        var attributes: posix_spawnattr_t?
        try checkMacToolPOSIX(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try checkMacToolPOSIX(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)))

        var arguments = ([executable] + arguments).map { strdup($0) }
        let environmentValues = ["PATH=/usr/bin:/bin", "LANG=en_US.UTF-8"]
        var environment = environmentValues.map { strdup($0) }
        defer { (arguments + environment).forEach { free($0) } }
        guard !arguments.contains(nil), !environment.contains(nil) else { throw macToolPOSIXError(ENOMEM) }
        arguments.append(nil)
        environment.append(nil)
        var pid: pid_t = 0
        try checkMacToolPOSIX(posix_spawn(&pid, executable, &actions, &attributes, &arguments, &environment))
        return pid
    }
}

struct MacAuthorizedDirectory: Equatable, Sendable {
    let selection: URL
    let canonical: URL
    private let device: dev_t
    private let inode: ino_t

    init(_ selection: URL) throws {
        guard selection.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        self.selection = selection
        let hasScope = selection.startAccessingSecurityScopedResource()
        defer { if hasScope { selection.stopAccessingSecurityScopedResource() } }
        canonical = try Self.physicalDirectory(selection)
        let fd = open(canonical.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw macToolPOSIXError(errno) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw macToolPOSIXError(errno) }
        device = info.st_dev
        inode = info.st_ino
    }

    fileprivate func openVerified() throws -> Int32 {
        guard (try? Self.physicalDirectory(selection)) == canonical else {
            throw CocoaError(.fileReadNoPermission)
        }
        let fd = open(canonical.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw macToolPOSIXError(errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode else {
            close(fd)
            throw CocoaError(.fileReadNoPermission)
        }
        return fd
    }

    private static func physicalDirectory(_ url: URL) throws -> URL {
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileReadInvalidFileName) }
            guard let resolved = realpath(path, nil) else { throw macToolPOSIXError(errno) }
            defer { free(resolved) }
            return URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: true, relativeTo: nil)
        }
    }
}

private func macToolPOSIXError(_ code: Int32) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code))
}

private func checkMacToolPOSIX(_ code: Int32) throws {
    if code != 0 { throw macToolPOSIXError(code) }
}

private final class CommandOutputCapture: @unchecked Sendable {
    private let lock = NSLock()
    private let limit = 64 * 1024
    private var data = Data()
    private var reachedEnd = false
    private var truncated = false
    var ended: Bool { lock.withLock { reachedEnd } }

    func append(_ bytes: Data) {
        lock.withLock {
            if bytes.isEmpty { reachedEnd = true; return }
            let remaining = limit - data.count
            data.append(bytes.prefix(remaining))
            truncated = truncated || bytes.count > remaining
        }
    }

    func snapshot() -> (String, Bool) {
        lock.withLock { (String(decoding: data, as: UTF8.self), truncated || !reachedEnd) }
    }
}
#endif
