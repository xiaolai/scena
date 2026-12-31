import Darwin
import Foundation
import RatingsCore

final class BoundedDataBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var storage = Data()

    init(limit: Int) {
        self.limit = limit
    }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let remaining = limit - storage.count
        if remaining > 0 {
            storage.append(chunk.prefix(remaining))
        }
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}


extension ExternalStdioPlugin {
    nonisolated static func invokeMediaInspect(
        executableURL: URL,
        workingDirectoryURL: URL,
        pluginID: String,
        requestID: Int,
        mediaPath: String,
        duration: Double,
        timeout: TimeInterval,
        cancellationFlag: CancellationFlag? = nil
    ) -> Result<MediaInspectResult, ExternalPluginError> {
        let params = MediaInspectParams(path: mediaPath, duration: duration.isFinite ? max(0, duration) : 0)
        return invokeJSONRPC(
            executableURL: executableURL,
            workingDirectoryURL: workingDirectoryURL,
            pluginID: pluginID,
            requestID: requestID,
            method: "media.inspect",
            params: params,
            timeout: timeout,
            allowEmptyResult: true,
            cancellationFlag: cancellationFlag
        )
    }

    nonisolated static func invokeURLResolve(
        executableURL: URL,
        workingDirectoryURL: URL,
        pluginID: String,
        requestID: Int,
        urlString: String,
        maxHeight: Int,
        timeout: TimeInterval,
        cancellationFlag: CancellationFlag? = nil
    ) -> Result<ResolvedMediaResult, ExternalPluginError> {
        let params = URLResolveParams(url: urlString, maxHeight: maxHeight)
        return invokeJSONRPC(
            executableURL: executableURL,
            workingDirectoryURL: workingDirectoryURL,
            pluginID: pluginID,
            requestID: requestID,
            method: "url.resolve",
            params: params,
            timeout: timeout,
            allowEmptyResult: false,
            cancellationFlag: cancellationFlag
        )
    }

    nonisolated private static func waitForExit(
        pid: pid_t,
        timeout: TimeInterval,
        exitStatus: inout Int32
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            var rawStatus: Int32 = 0
            let waited = waitpid(pid, &rawStatus, WNOHANG)
            if waited == pid {
                exitStatus = decodeWaitStatus(rawStatus)
                return true
            }
            if waited < 0 && errno != EINTR {
                return true
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                return false
            }
            Thread.sleep(forTimeInterval: min(0.01, remaining))
        }
    }

    nonisolated private static func decodeWaitStatus(_ rawStatus: Int32) -> Int32 {
        let signalPart = rawStatus & 0x7F
        if signalPart == 0 {
            return (rawStatus >> 8) & 0xFF
        }
        return 128 + signalPart
    }

    nonisolated private static func terminateSpawnedProcessGroup(
        pid: pid_t,
        ownsProcessGroup: Bool,
        reapedStatus: inout Int32
    ) {
        let hostPGID = getpgrp()
        let hostPID = getpid()
        let canSignalGroup = ownsProcessGroup && pid > 0 && pid != hostPID && pid != hostPGID && getpgid(pid) == pid
        if canSignalGroup {
            _ = kill(-pid, SIGTERM)
        } else if pid > 0 && pid != hostPID {
            _ = kill(pid, SIGTERM)
        }
        if !waitForExit(pid: pid, timeout: 0.25, exitStatus: &reapedStatus) {
            if canSignalGroup {
                _ = kill(-pid, SIGKILL)
            } else if pid > 0 && pid != hostPID {
                _ = kill(pid, SIGKILL)
            }
            _ = waitForExit(pid: pid, timeout: 0.5, exitStatus: &reapedStatus)
        } else if canSignalGroup {
            // Unconditionally SIGKILL the process group (ignoring ESRCH) so descendants
            // outliving a leader that exited on SIGTERM cannot survive or keep pipes open.
            _ = kill(-pid, SIGKILL)
        }
    }

    nonisolated private static func makePipe(cloexec: Bool = true) -> (readFD: Int32, writeFD: Int32)? {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return nil }
        if cloexec {
            _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
            _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
        }
        return (fds[0], fds[1])
    }

    nonisolated private static func invokeJSONRPC<Params: Encodable & Sendable, ResponseResult: Decodable & Sendable>(
        executableURL: URL,
        workingDirectoryURL: URL,
        pluginID: String,
        requestID: Int,
        method: String,
        params: Params,
        timeout: TimeInterval,
        allowEmptyResult: Bool,
        cancellationFlag: CancellationFlag? = nil
    ) -> Result<ResponseResult, ExternalPluginError> {
        let encodedRequest: Data
        do {
            let paramsData = try JSONEncoder().encode(params)
            let paramsObj = (try? JSONSerialization.jsonObject(with: paramsData)) ?? [:]
            let bridge = try ScenaCoreBridge.requireShared()
            let framed = try bridge.dispatch(
                op: "plugins.jsonrpc_frame",
                payload: ["id": requestID, "method": method, "params": paramsObj]
            )
            guard let line = framed["line"] as? String else {
                return .failure(.launchFailed("Rust core failed to frame JSON-RPC request."))
            }
            encodedRequest = Data(line.utf8)
        } catch {
            return .failure(.launchFailed(error.localizedDescription))
        }

        guard let stdinPipe = makePipe(),
              let stdoutPipe = makePipe(),
              let stderrPipe = makePipe() else {
            return .failure(.launchFailed("Failed to create stdio pipes."))
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_adddup2(&fileActions, stdinPipe.readFD, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stdoutPipe.writeFD, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stderrPipe.writeFD, STDERR_FILENO)
        _ = workingDirectoryURL.path.withCString { dirPtr in
            posix_spawn_file_actions_addchdir(&fileActions, dirPtr)
        }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Atomic process group creation before exec avoids macOS post-spawn setpgid EACCES.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)

        let envDict = sanitizedEnvironment(pluginID: pluginID)
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(executableURL.path), nil]
        defer {
            for ptr in argv { free(ptr) }
        }
        var envp: [UnsafeMutablePointer<CChar>?] = envDict.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer {
            for ptr in envp { free(ptr) }
        }

        var childPID: pid_t = 0
        let spawnRC = executableURL.path.withCString { exePtr in
            argv.withUnsafeMutableBufferPointer { argvBuf in
                envp.withUnsafeMutableBufferPointer { envpBuf in
                    posix_spawn(&childPID, exePtr, &fileActions, &attr, argvBuf.baseAddress, envpBuf.baseAddress)
                }
            }
        }

        // Parent closes child-side fds immediately so EOF propagates properly.
        close(stdinPipe.readFD)
        close(stdoutPipe.writeFD)
        close(stderrPipe.writeFD)

        guard spawnRC == 0, childPID > 0 else {
            close(stdinPipe.writeFD)
            close(stdoutPipe.readFD)
            close(stderrPipe.readFD)
            let msg = String(cString: strerror(spawnRC))
            return .failure(.launchFailed(msg))
        }

        let ownsProcessGroup = true
        ChildProcessRegistry.register(pgid: childPID)
        defer {
            ChildProcessRegistry.unregister(pgid: childPID)
        }

        let stdinHandle = FileHandle(fileDescriptor: stdinPipe.writeFD, closeOnDealloc: true)
        let stdoutHandle = FileHandle(fileDescriptor: stdoutPipe.readFD, closeOnDealloc: true)
        let stderrHandle = FileHandle(fileDescriptor: stderrPipe.readFD, closeOnDealloc: true)

        let stdoutBuffer = BoundedDataBuffer(limit: maxStdoutBytes)
        let stderrBuffer = BoundedDataBuffer(limit: maxStderrBytes)
        let ioGroup = DispatchGroup()

        ioGroup.enter()
        subprocessQueue.async {
            defer {
                try? stdoutHandle.close()
                ioGroup.leave()
            }
            while true {
                do {
                    guard let chunk = try stdoutHandle.read(upToCount: pipeReadChunkBytes), !chunk.isEmpty else {
                        break
                    }
                    stdoutBuffer.append(chunk)
                } catch {
                    break
                }
            }
        }

        ioGroup.enter()
        subprocessQueue.async {
            defer {
                try? stderrHandle.close()
                ioGroup.leave()
            }
            while true {
                do {
                    guard let chunk = try stderrHandle.read(upToCount: pipeReadChunkBytes), !chunk.isEmpty else {
                        break
                    }
                    stderrBuffer.append(chunk)
                } catch {
                    break
                }
            }
        }

        let stdinFD = stdinHandle.fileDescriptor
        _ = fcntl(stdinFD, F_SETNOSIGPIPE, 1)
        subprocessQueue.async {
            defer { try? stdinHandle.close() }
            try? stdinHandle.write(contentsOf: encodedRequest)
        }

        let deadline = Date().addingTimeInterval(timeout)
        var didExit = false
        var wasCancelled = false
        var exitStatus: Int32 = -1
        while true {
            if cancellationFlag?.isCancelled == true || Task.isCancelled {
                wasCancelled = true
                break
            }
            var rawStatus: Int32 = 0
            let waited = waitpid(childPID, &rawStatus, WNOHANG)
            if waited == childPID {
                exitStatus = decodeWaitStatus(rawStatus)
                didExit = true
                break
            }
            if waited < 0 && errno != EINTR {
                didExit = true
                break
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                break
            }
            Thread.sleep(forTimeInterval: min(0.02, remaining))
        }

        if wasCancelled {
            terminateSpawnedProcessGroup(pid: childPID, ownsProcessGroup: ownsProcessGroup, reapedStatus: &exitStatus)
            _ = ioGroup.wait(timeout: .now() + 1.0)
            return .failure(.cancelled)
        }

        if !didExit {
            terminateSpawnedProcessGroup(pid: childPID, ownsProcessGroup: ownsProcessGroup, reapedStatus: &exitStatus)
            _ = ioGroup.wait(timeout: .now() + 1.0)
            return .failure(.timeout(timeout))
        }

        _ = ioGroup.wait(timeout: .now() + 1.0)

        let stderrText = String(data: stderrBuffer.snapshot(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if exitStatus != 0 {
            return .failure(.nonZeroExit(exitStatus, stderrText))
        }

        let rawStdout = stdoutBuffer.snapshot()
        guard let stdoutText = String(data: rawStdout, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !stdoutText.isEmpty else {
            return .failure(.invalidResponse("empty stdout"))
        }

        let bridge: ScenaCoreBridge
        do {
            bridge = try ScenaCoreBridge.requireShared()
        } catch {
            return .failure(.launchFailed(error.localizedDescription))
        }
        let parsedEnvelope: [String: Any]
        do {
            parsedEnvelope = try bridge.dispatch(
                op: "plugins.jsonrpc_parse",
                payload: ["raw": stdoutText, "expectedId": requestID]
            )
        } catch let fullErr as ScenaCoreError {
            guard let lastLine = stdoutText.split(whereSeparator: \.isNewline).last else {
                return .failure(.invalidResponse(fullErr.message))
            }
            do {
                parsedEnvelope = try bridge.dispatch(
                    op: "plugins.jsonrpc_parse",
                    payload: ["raw": String(lastLine), "expectedId": requestID]
                )
            } catch let lineErr as ScenaCoreError {
                return .failure(.invalidResponse(lineErr.message))
            } catch {
                return .failure(.invalidResponse(error.localizedDescription))
            }
        } catch {
            return .failure(.invalidResponse(error.localizedDescription))
        }

        if (parsedEnvelope["ok"] as? Bool) == false {
            let errObj = parsedEnvelope["error"] as? [String: Any]
            let msg = (errObj?["message"] as? String) ?? "Unknown JSON-RPC error"
            return .failure(.rpcError(msg))
        }
        let rawResult = parsedEnvelope["result"]
        if let rawResult, !(rawResult is NSNull) {
            do {
                let resultData = try JSONSerialization.data(withJSONObject: rawResult, options: [])
                let decoded = try JSONDecoder().decode(ResponseResult.self, from: resultData)
                return .success(decoded)
            } catch {
                return .failure(.invalidResponse(error.localizedDescription))
            }
        }
        if allowEmptyResult, let empty = MediaInspectResult() as? ResponseResult {
            return .success(empty)
        }
        return .failure(.invalidResponse("missing result payload"))
    }

    nonisolated static func sanitizedEnvironment(
        pluginID: String,
        sourceEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        let allowedKeys = [
            "PATH", "HOME", "USER", "TMPDIR", "LANG", "LC_ALL",
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
            "http_proxy", "https_proxy", "all_proxy", "no_proxy"
        ]
        var env: [String: String] = [:]
        for key in allowedKeys {
            if let value = sourceEnvironment[key], !value.isEmpty {
                env[key] = value
            }
        }
        var pathEntries = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            .split(separator: ":")
            .map(String.init)
        for brewDir in ["/opt/homebrew/bin", "/usr/local/bin"] where !pathEntries.contains(brewDir) {
            pathEntries.append(brewDir)
        }
        env["PATH"] = pathEntries.joined(separator: ":")
        env["SCENA_PLUGIN_ID"] = pluginID
        return env
    }
}
