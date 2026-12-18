import Foundation

/// 起子进程、等它结束。要等结果的子进程都走这里：没有上限的 waitUntilExit 一旦卡住（钥匙串弹窗没人点、子进程挂起），
/// 调用方和排在它后面的所有人都永远等下去。
enum ProcessRunner {
    struct Output: Sendable, Equatable {
        let status: Int32
        let stdout: Data
    }

    /// 在自己的进程组里跑一次的结果（runInOwnGroup）：起不来和超时分开报。
    enum GroupRun: Sendable, Equatable {
        case finished(Output)
        /// 超时，整个进程组已杀掉
        case timedOut
        /// 文件不存在、不可执行，或 posix_spawn 失败
        case failedToStart
    }

    /// 发 SIGTERM 之后多久还不退就 SIGKILL。
    private static let terminateGrace: TimeInterval = 1
    /// 子进程退出后最多再等多久读完管道：它留下的后台进程可能还拿着写端，等不到 EOF。留宽一点：读线程排不上队时
    /// 拿到半截输出（凭据 JSON 解析失败）比多等一会儿糟。
    private static let drainGrace: TimeInterval = 2

    /// 跑到退出，返回退出码和标准输出；起不来或超时（进程已杀掉）返回 nil。stdin 是空设备，stderr 丢弃。
    /// `environment` / `currentDirectory` 为 nil 时继承本进程的。
    static func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil,
                    currentDirectory: URL? = nil, timeout: TimeInterval) -> Output? {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        if let environment { proc.environment = environment }
        if let currentDirectory { proc.currentDirectoryURL = currentDirectory }
        let out = Pipe()
        proc.standardOutput = out
        // stderr 接空设备：不读的管道一旦写满，子进程会卡在 write 上
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exited.signal() }
        do { try proc.run() } catch { return nil }

        // 边跑边读：输出超过管道缓冲时，等退出再读就互相卡死
        let reader = PipeReader(out.fileHandleForReading)
        guard exited.wait(timeout: .now() + timeout) == .success else {
            stop(proc, exited)
            return nil
        }
        return Output(status: proc.terminationStatus, stdout: reader.collected(waiting: drainGrace))
    }

    private static func stop(_ proc: Process, _ exited: DispatchSemaphore) {
        proc.terminate()
        guard exited.wait(timeout: .now() + terminateGrace) == .timedOut else { return }
        kill(proc.processIdentifier, SIGKILL)
        _ = exited.wait(timeout: .now() + terminateGrace)
    }

    /// 让子进程当新进程组的组长去跑，超时就把整个组杀掉（先 SIGTERM，不退再 SIGKILL）：子进程自己起的子进程
    /// 一个都不留。照 cc-switch 跑 agy 的做法（process_wrap 的 ProcessGroup::leader + 超时 killpg，a34b8b71f）。
    /// Foundation 的 Process 不能设进程组，所以用 posix_spawn。stdin、stderr 接空设备；环境只用给的那份。
    static func runInOwnGroup(_ executable: URL, _ arguments: [String], environment: [String: String],
                              currentDirectory: URL?, timeout: TimeInterval) -> GroupRun {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return .failedToStart }
        let (readEnd, writeEnd) = (fds[0], fds[1])
        // 两端都不让别的子进程继承：同一时刻别处起的进程拿着写端，这边就等不到 EOF（子进程里的 1 号由 dup2 另开、不受影响）
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeEnd, F_SETFD, FD_CLOEXEC)
        guard let pid = spawnGroupLeader(executable, arguments, environment, currentDirectory, stdout: writeEnd) else {
            close(readEnd)
            close(writeEnd)
            return .failedToStart
        }
        close(writeEnd)
        let handle = FileHandle(fileDescriptor: readEnd, closeOnDealloc: true)
        let reader = PipeReader(handle)
        let status = ExitStatus()
        let exited = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            var raw: Int32 = 0
            while waitpid(pid, &raw, 0) == -1 && errno == EINTR {}
            status.set(raw)
            exited.signal()
        }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            killpg(pid, SIGTERM)
            if exited.wait(timeout: .now() + terminateGrace) == .timedOut {
                killpg(pid, SIGKILL)
                _ = exited.wait(timeout: .now() + terminateGrace)
            }
            // 组长退了、组里别的进程可能还在（不理 SIGTERM 的）：再补一刀，组里没人了会报 ESRCH
            killpg(pid, SIGKILL)
            return .timedOut
        }
        return .finished(Output(status: exitCode(status.value), stdout: reader.collected(waiting: drainGrace)))
    }

    /// waitpid 拿到的原始状态，等待线程写、调用方在信号量之后读。
    private final class ExitStatus: @unchecked Sendable {
        private let lock = NSLock()
        private var raw: Int32 = 0
        func set(_ value: Int32) { lock.withLock { raw = value } }
        var value: Int32 { lock.withLock { raw } }
    }

    /// waitpid 的状态 → 退出码；被信号杀掉的记成 128 + 信号（同 shell 的习惯）。
    private static func exitCode(_ status: Int32) -> Int32 {
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    /// posix_spawn 一个新进程组的组长：stdout 接到 `stdout`，stdin / stderr 接 /dev/null，别的描述符一律不继承。
    private static func spawnGroupLeader(_ executable: URL, _ arguments: [String], _ environment: [String: String],
                                         _ currentDirectory: URL?, stdout: Int32) -> pid_t? {
        var attr: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        guard posix_spawnattr_init(&attr) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attr) }
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        if let currentDirectory {
            posix_spawn_file_actions_addchdir_np(&actions, currentDirectory.path)
        }
        let argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        guard posix_spawn(&pid, executable.path, &actions, &attr, argv, envp) == 0 else { return nil }
        return pid
    }

    /// 后台读管道。读到 EOF 就结束，文件句柄随之释放。
    private final class PipeReader: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private let finished = DispatchSemaphore(value: 0)

        init(_ handle: FileHandle) {
            // 调用方阻塞等它，优先级不能比调用方低：系统繁忙时 utility 的线程排不上队，读 300KB 能拖几秒
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                withExtendedLifetime(handle) { drain(handle.fileDescriptor) }
                finished.signal()
            }
        }

        /// 用 read(2)：FileHandle.read(upToCount:) 要凑够字节数或等到 EOF 才返回，后台进程拿着写端时一个字节也拿不到。
        private func drain(_ fd: Int32) {
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count > 0 {
                    lock.withLock { data.append(contentsOf: buffer[..<count]) }
                } else if count == 0 || errno != EINTR {
                    return
                }
            }
        }

        func collected(waiting: TimeInterval) -> Data {
            _ = finished.wait(timeout: .now() + waiting)
            return lock.withLock { data }
        }
    }
}
