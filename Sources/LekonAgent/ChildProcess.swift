import Darwin
import Foundation

public enum AgentEnvironment {
    static let searchPath = ["/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin"]
    private static let passedThrough: Set<String> = ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG"]
    private static let deniedPrefixes = ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_", "OPENAI_", "AWS_"]

    public static func child(from parent: [String: String]) -> [String: String] {
        var environment = parent.filter { passedThrough.contains($0.key) || $0.key.hasPrefix("LC_") }
        let home = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        if let account = getpwuid(getuid()).map({ String(cString: $0.pointee.pw_name) }) {
            if environment["USER"] == nil { environment["USER"] = account }
            if environment["LOGNAME"] == nil { environment["LOGNAME"] = account }
        }
        environment["PATH"] = ([home + "/.local/bin"] + searchPath).joined(separator: ":")
        return environment
    }

    public static func withoutSecrets(_ environment: [String: String]) -> [String: String] {
        environment.filter { key, _ in !deniedPrefixes.contains { key.hasPrefix($0) } }
    }
}

struct ChildProcessError: Error { var code: Int32 }

final class ChildProcess: @unchecked Sendable {
    let pid: pid_t
    let input: FileHandle
    let output: FileHandle
    let errors: FileHandle
    private let lock = NSLock()
    private var status: Int32?
    private var exitWaiters: [CheckedContinuation<Int32, Never>] = []
    private var source: DispatchSourceProcess?

    private init(pid: pid_t, input: FileHandle, output: FileHandle, errors: FileHandle) {
        self.pid = pid; self.input = input; self.output = output; self.errors = errors
    }

    static func spawn(_ executable: URL, _ arguments: [String], environment: [String: String], directory: URL?) throws -> ChildProcess {
        var stdin: [Int32] = [0, 0], stdout: [Int32] = [0, 0], stderr: [Int32] = [0, 0]
        guard pipe(&stdin) == 0, pipe(&stdout) == 0, pipe(&stderr) == 0 else { throw ChildProcessError(code: errno) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdin[0], 0)
        posix_spawn_file_actions_adddup2(&actions, stdout[1], 1)
        posix_spawn_file_actions_adddup2(&actions, stderr[1], 2)
        if let directory { posix_spawn_file_actions_addchdir_np(&actions, directory.path) }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaults = sigset_t(), empty = sigset_t()
        sigemptyset(&empty)
        sigemptyset(&defaults)
        for signal in [SIGINT, SIGTERM, SIGPIPE, SIGHUP, SIGQUIT] { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setsigmask(&attributes, &empty)
        let argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable.path, &actions, &attributes, argv, envp)
        [stdin[0], stdout[1], stderr[1]].forEach { close($0) }
        guard result == 0 else {
            [stdin[1], stdout[0], stderr[0]].forEach { close($0) }
            throw ChildProcessError(code: result)
        }
        _ = fcntl(stdin[1], F_SETNOSIGPIPE, 1)
        let child = ChildProcess(pid: pid, input: FileHandle(fileDescriptor: stdin[1], closeOnDealloc: true), output: FileHandle(fileDescriptor: stdout[0], closeOnDealloc: true), errors: FileHandle(fileDescriptor: stderr[0], closeOnDealloc: true))
        child.watchExit()
        return child
    }

    private func watchExit() {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler { [weak self] in self?.reap(blocking: true) }
        lock.withLock { self.source = source }
        source.resume()
        reap(blocking: false)
    }

    // WNOWAIT keeps the exited leader as a zombie, so its process group id cannot be reused before the group kill.
    private func reap(blocking: Bool) {
        var info = siginfo_t()
        guard waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | (blocking ? 0 : WNOHANG)) == 0, info.si_pid == pid else { return }
        kill(-pid, SIGKILL)
        var raw: Int32 = 0
        guard waitpid(pid, &raw, 0) == pid else { return }
        let waiters: [CheckedContinuation<Int32, Never>] = lock.withLock {
            status = raw
            source?.cancel()
            source = nil
            defer { exitWaiters.removeAll() }
            return exitWaiters
        }
        waiters.forEach { $0.resume(returning: raw) }
    }

    var hasExited: Bool { lock.withLock { status != nil } }

    func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            let done: Int32? = lock.withLock {
                if let status { return status }
                exitWaiters.append(continuation)
                return nil
            }
            if let done { continuation.resume(returning: done) }
        }
    }

    func signalGroup(_ signal: Int32) {
        guard !hasExited else { return }
        kill(-pid, signal)
    }

    static func chunks(_ handle: FileHandle) -> AsyncStream<Data> {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        handle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            } else {
                continuation.yield(chunk)
            }
        }
        continuation.onTermination = { _ in handle.readabilityHandler = nil }
        return stream
    }
}
