// SPDX-License-Identifier: MIT
#if os(macOS)
import Darwin
import Foundation

@MainActor
final class LocalTerminalPTY {
    private let pid: pid_t
    private var master: Int32
    private let directory: URL
    private let securedDirectory: Bool
    private var readSource: DispatchSourceRead?
    private var exitSource: DispatchSourceProcess?
    private var outputPaused = false
    private var pendingInput = Data()
    private var writer: Task<Void, Never>?
    private var exitCode: Int32?
    private var onOutput: ((Data) -> Void)?
    private var onExit: ((Int32) -> Void)?

    init(directory: URL, rows: Int, columns: Int) throws {
        self.directory = directory
        securedDirectory = directory.startAccessingSecurityScopedResource()
        do {
            (master, pid) = try Self.spawn(directory: directory, rows: rows, columns: columns)
        } catch {
            if securedDirectory { directory.stopAccessingSecurityScopedResource() }
            throw error
        }

        let watcher = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        watcher.setEventHandler { [self] in MainActor.assumeIsolated { childExited() } }
        exitSource = watcher
        watcher.resume()
    }

    func start(onOutput: @escaping (Data) -> Void, onExit: @escaping (Int32) -> Void) {
        self.onOutput = onOutput
        self.onExit = onExit
        let fd = master
        guard fd >= 0, readSource == nil else { return }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.readOutput() } }
        source.setCancelHandler { Darwin.close(fd) }
        readSource = source
        source.resume()
    }

    func resumeOutput() {
        guard outputPaused, let readSource else { return }
        outputPaused = false
        readSource.resume()
    }

    func resize(rows: Int, columns: Int) {
        guard master >= 0 else { return }
        var size = Self.windowSize(rows: rows, columns: columns)
        _ = ioctl(master, TIOCSWINSZ, &size)
    }

    func send(_ data: Data) -> Bool {
        guard master >= 0, exitCode == nil, data.count <= 65_536 - pendingInput.count else { return false }
        if data.count == 1, let byte = data.first { interruptIfUnassigned(byte) }
        pendingInput.append(data)
        if writer == nil {
            writer = Task { @MainActor [weak self] in
                while let self, master >= 0, !pendingInput.isEmpty, !Task.isCancelled {
                    let count = pendingInput.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) }
                    if count > 0 { pendingInput.removeFirst(count) }
                    else if count < 0, errno == EINTR { continue }
                    else if count < 0, errno == EAGAIN {
                        try? await Task.sleep(for: .milliseconds(12))
                    } else {
                        pendingInput.removeAll()
                    }
                }
                self?.writer = nil
            }
        }
        return true
    }

    private func interruptIfUnassigned(_ byte: UInt8) {
        // The app sandbox can prevent assigning the PTY foreground process group.
        // Keep normal terminal and raw-mode handling when the PTY can deliver signals itself.
        var settings = termios()
        guard tcgetattr(master, &settings) == 0, settings.c_lflag & tcflag_t(ISIG) != 0,
              withUnsafeBytes(of: settings.c_cc, { $0[Int(VINTR)] }) == byte,
              tcgetpgrp(master) <= 0 else { return }
        signalSession(SIGINT)
    }

    func stop() {
        onOutput = nil
        onExit = nil
        closeIO()
        guard exitCode == nil else { return }
        signalSession(SIGHUP)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, exitCode == nil else { return }
            signalSession(SIGKILL)
        }
    }

    private func signalSession(_ signal: Int32) {
        if kill(-pid, signal) < 0 { kill(pid, signal) }
    }

    private func readOutput() {
        guard master >= 0, let readSource else { return }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let count = Darwin.read(master, &buffer, buffer.count)
        if count > 0 {
            outputPaused = true
            readSource.suspend()
            onOutput?(Data(buffer.prefix(count)))
        } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
            closeIO()
            notifyExit()
        }
    }

    private func childExited() {
        var status: Int32 = 0
        var waited: pid_t
        repeat { waited = waitpid(pid, &status, 0) } while waited < 0 && errno == EINTR
        let signal = status & 0x7f
        exitCode = waited != pid ? 1 : signal == 0 ? (status >> 8) & 0xff : 128 + signal
        exitSource?.cancel()
        exitSource = nil
        if securedDirectory { directory.stopAccessingSecurityScopedResource() }
        notifyExit()
        if master >= 0 {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.closeIO()
                self?.notifyExit()
            }
        }
    }

    private func notifyExit() {
        guard master < 0, let exitCode else { return }
        let notify = onExit
        onExit = nil
        onOutput = nil
        notify?(exitCode)
    }

    private func closeIO() {
        guard master >= 0 else { return }
        writer?.cancel()
        writer = nil
        pendingInput.removeAll()
        if let readSource {
            resumeOutput()
            readSource.cancel()
            self.readSource = nil
        } else {
            Darwin.close(master)
        }
        master = -1
    }

    private static func windowSize(rows: Int, columns: Int) -> winsize {
        winsize(ws_row: UInt16(rows), ws_col: UInt16(columns), ws_xpixel: 0, ws_ypixel: 0)
    }

    private static func spawn(directory: URL, rows: Int, columns: Int) throws -> (Int32, pid_t) {
        let folder = open(directory.resolvingSymlinksInPath().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw failure(errno) }
        defer { close(folder) }
        var master: Int32 = -1, slave: Int32 = -1
        var size = windowSize(rows: rows, columns: columns)
        guard openpty(&master, &slave, nil, nil, &size) == 0 else { throw failure(errno) }
        defer { close(slave) }
        do {
            var terminalModes = termios()
            guard tcgetattr(master, &terminalModes) == 0 else { throw failure(errno) }
            // Zsh's line editor renders input. Kernel echo can expose paste delimiters under App Sandbox.
            terminalModes.c_lflag &= ~tcflag_t(ECHO | ECHONL)
            guard tcsetattr(master, TCSANOW, &terminalModes) == 0 else { throw failure(errno) }
            guard fcntl(master, F_SETFL, O_NONBLOCK) >= 0, fcntl(master, F_SETFD, FD_CLOEXEC) >= 0 else {
                throw failure(errno)
            }
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            try check(ttyname_r(slave, &path, path.count))
            var actions: posix_spawn_file_actions_t?
            try check(posix_spawn_file_actions_init(&actions))
            defer { posix_spawn_file_actions_destroy(&actions) }
            if #available(macOS 26, *) {
                try check(posix_spawn_file_actions_addfchdir(&actions, folder))
            } else {
                try check(posix_spawn_file_actions_addfchdir_np(&actions, folder))
            }
            try path.withUnsafeBufferPointer { tty in
                try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, tty.baseAddress!, O_RDWR, 0))
            }
            try check(posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDOUT_FILENO))
            try check(posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDERR_FILENO))
            var attributes: posix_spawnattr_t?
            try check(posix_spawnattr_init(&attributes))
            defer { posix_spawnattr_destroy(&attributes) }
            try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)))
            let shell = "/bin/zsh"
            let argv = [shell, "-f", "-o", "nomonitor", "-i"]
            let env = [
                "HOME=" + NSHomeDirectory(), "USER=" + NSUserName(), "LOGNAME=" + NSUserName(),
                "SHELL=" + shell, "TERM=xterm-256color", "COLORTERM=truecolor", "LANG=en_US.UTF-8",
                "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR=" + NSTemporaryDirectory(),
            ]
            var arguments = argv.map { strdup($0) }
            var environment = env.map { strdup($0) }
            defer { (arguments + environment).forEach { free($0) } }
            guard !arguments.contains(nil), !environment.contains(nil) else { throw failure(ENOMEM) }
            arguments.append(nil)
            environment.append(nil)
            var pid: pid_t = 0
            try check(posix_spawn(&pid, shell, &actions, &attributes, &arguments, &environment))
            return (master, pid)
        } catch {
            close(master)
            throw error
        }
    }

    private static func check(_ code: Int32) throws {
        if code != 0 { throw failure(code) }
    }

    private static func failure(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
#endif
