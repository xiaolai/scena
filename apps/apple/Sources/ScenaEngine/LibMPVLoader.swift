import Darwin
import Foundation

// MARK: - libmpv Client & Render API 2.x ABI Structs (64-bit Darwin)

public enum MPVFormat {
    public static let none: Int32 = 0
    public static let string: Int32 = 1
    public static let osdString: Int32 = 2
    public static let flag: Int32 = 3
    public static let int64: Int32 = 4
    public static let double: Int32 = 5
    public static let node: Int32 = 6
    public static let nodeArray: Int32 = 7
    public static let nodeMap: Int32 = 8
    public static let byteArray: Int32 = 9
}

public enum MPVEventID {
    public static let none: Int32 = 0
    public static let shutdown: Int32 = 1
    public static let logMessage: Int32 = 2
    public static let startFile: Int32 = 6
    public static let endFile: Int32 = 7
    public static let fileLoaded: Int32 = 8
    public static let idle: Int32 = 11
    public static let seek: Int32 = 20
    public static let playbackRestart: Int32 = 21
    public static let propertyChange: Int32 = 22
    public static let queueOverflow: Int32 = 24
    public static let hook: Int32 = 25
}

public enum MPVEndFileReason {
    public static let eof: Int32 = 0
    public static let stop: Int32 = 2
    public static let quit: Int32 = 3
    public static let error: Int32 = 4
    public static let redirect: Int32 = 5
}

public enum MPVRenderParamType {
    public static let invalid: Int32 = 0
    public static let apiType: Int32 = 1
    public static let openGLInitParams: Int32 = 2
    public static let openGLFBO: Int32 = 3
    public static let flipY: Int32 = 4
    public static let depth: Int32 = 5
    public static let blockForTargetTime: Int32 = 12
    public static let swSize: Int32 = 17
    public static let swFormat: Int32 = 18
    public static let swStride: Int32 = 19
    public static let swPointer: Int32 = 20
}

public enum MPVRenderUpdateFlag {
    public static let frame: UInt64 = 1
}

public enum MPVRenderAPIType {
    public static let openGL = "opengl"
    public static let sw = "sw"
}

public struct MPVEvent {
    public var eventID: Int32
    public var error: Int32
    public var replyUserdata: UInt64
    public var data: UnsafeMutableRawPointer?

    public init(eventID: Int32 = 0, error: Int32 = 0, replyUserdata: UInt64 = 0, data: UnsafeMutableRawPointer? = nil) {
        self.eventID = eventID
        self.error = error
        self.replyUserdata = replyUserdata
        self.data = data
    }
}

public struct MPVEventProperty {
    public var name: UnsafePointer<CChar>?
    public var format: Int32
    public var data: UnsafeMutableRawPointer?

    public init(name: UnsafePointer<CChar>? = nil, format: Int32 = 0, data: UnsafeMutableRawPointer? = nil) {
        self.name = name
        self.format = format
        self.data = data
    }
}

public struct MPVEventEndFile {
    public var reason: Int32
    public var error: Int32
    public var playlistEntryID: Int64
    public var playlistInsertID: Int64
    public var playlistInsertNumEntries: Int32

    public init(
        reason: Int32 = 0,
        error: Int32 = 0,
        playlistEntryID: Int64 = 0,
        playlistInsertID: Int64 = 0,
        playlistInsertNumEntries: Int32 = 0
    ) {
        self.reason = reason
        self.error = error
        self.playlistEntryID = playlistEntryID
        self.playlistInsertID = playlistInsertID
        self.playlistInsertNumEntries = playlistInsertNumEntries
    }
}

public struct MPVRenderParam {
    public var type: Int32
    public var data: UnsafeMutableRawPointer?

    public init(type: Int32 = 0, data: UnsafeMutableRawPointer? = nil) {
        self.type = type
        self.data = data
    }
}

public typealias MPVGetProcAddressFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>) -> UnsafeMutableRawPointer?

public struct MPVOpenGLInitParams {
    public var getProcAddress: MPVGetProcAddressFn?
    public var getProcAddressCtx: UnsafeMutableRawPointer?

    public init(getProcAddress: MPVGetProcAddressFn? = nil, getProcAddressCtx: UnsafeMutableRawPointer? = nil) {
        self.getProcAddress = getProcAddress
        self.getProcAddressCtx = getProcAddressCtx
    }
}

public struct MPVOpenGLFBO {
    public var fbo: Int32
    public var w: Int32
    public var h: Int32
    public var internalFormat: Int32

    public init(fbo: Int32 = 0, w: Int32 = 0, h: Int32 = 0, internalFormat: Int32 = 0) {
        self.fbo = fbo
        self.w = w
        self.h = h
        self.internalFormat = internalFormat
    }
}

public struct LibMPVAvailability: Sendable, Codable, Equatable {
    public let available: Bool
    public let loadedPath: String?
    public let clientAPIVersion: String?
    public let probedPaths: [String]
    public let reason: String

    public init(
        available: Bool,
        loadedPath: String?,
        clientAPIVersion: String?,
        probedPaths: [String],
        reason: String
    ) {
        self.available = available
        self.loadedPath = loadedPath
        self.clientAPIVersion = clientAPIVersion
        self.probedPaths = probedPaths
        self.reason = reason
    }
}

/// Zero-compile-time-dependency dynamic loader for `libmpv.2.dylib` (client + render API 2.x).
public final class LibMPVLoader: @unchecked Sendable {
    public typealias ClientAPIVersionFn = @convention(c) () -> UInt
    public typealias CreateFn = @convention(c) () -> OpaquePointer?
    public typealias InitializeFn = @convention(c) (OpaquePointer) -> Int32
    public typealias TerminateDestroyFn = @convention(c) (OpaquePointer) -> Void
    public typealias SetOptionStringFn = @convention(c) (OpaquePointer, UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32
    public typealias SetPropertyStringFn = @convention(c) (OpaquePointer, UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32
    public typealias SetPropertyFn = @convention(c) (OpaquePointer, UnsafePointer<CChar>, Int32, UnsafeMutableRawPointer?) -> Int32
    public typealias GetPropertyFn = @convention(c) (OpaquePointer, UnsafePointer<CChar>, Int32, UnsafeMutableRawPointer?) -> Int32
    public typealias GetPropertyStringFn = @convention(c) (OpaquePointer, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    public typealias FreeFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    public typealias CommandFn = @convention(c) (OpaquePointer, UnsafeMutablePointer<UnsafePointer<CChar>?>?) -> Int32
    public typealias CommandAsyncFn = @convention(c) (OpaquePointer, UInt64, UnsafeMutablePointer<UnsafePointer<CChar>?>?) -> Int32
    public typealias ObservePropertyFn = @convention(c) (OpaquePointer, UInt64, UnsafePointer<CChar>, Int32) -> Int32
    public typealias WaitEventFn = @convention(c) (OpaquePointer, Double) -> UnsafeMutableRawPointer?
    public typealias WakeupFn = @convention(c) (OpaquePointer) -> Void
    public typealias WakeupCallbackFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    public typealias SetWakeupCallbackFn = @convention(c) (OpaquePointer, WakeupCallbackFn?, UnsafeMutableRawPointer?) -> Void
    public typealias ErrorStringFn = @convention(c) (Int32) -> UnsafePointer<CChar>?

    public typealias RenderContextCreateFn = @convention(c) (UnsafeMutablePointer<OpaquePointer?>, OpaquePointer, UnsafeMutableRawPointer?) -> Int32
    public typealias RenderUpdateCallbackFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    public typealias RenderContextSetUpdateCallbackFn = @convention(c) (OpaquePointer, RenderUpdateCallbackFn?, UnsafeMutableRawPointer?) -> Void
    public typealias RenderContextUpdateFn = @convention(c) (OpaquePointer) -> UInt64
    public typealias RenderContextRenderFn = @convention(c) (OpaquePointer, UnsafeMutableRawPointer?) -> Int32
    public typealias RenderContextReportSwapFn = @convention(c) (OpaquePointer) -> Void
    public typealias RenderContextFreeFn = @convention(c) (OpaquePointer) -> Void

    /// `mpv 0.38.0` (API 2.3) introduced the `index` argument on `loadfile`.
    public static let loadfileIndexAPIVersion: UInt = (2 << 16) | 3

    public static func defaultSearchPaths(
        executableURL: URL? = Bundle.main.executableURL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var paths: [String] = []
        #if DEBUG
        if let override = environment["SCENA_LIBMPV_DYLIB"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            paths.append(override)
        }
        #endif
        if let execDir = executableURL?.deletingLastPathComponent() {
            let bundled = execDir
                .deletingLastPathComponent()
                .appendingPathComponent("Frameworks/libmpv.2.dylib")
                .path
            paths.append(bundled)
        }
        #if DEBUG
        paths.append("/opt/homebrew/lib/libmpv.2.dylib")
        paths.append("/usr/local/lib/libmpv.2.dylib")
        #endif
        return paths
    }

    public static func probe(searchPaths: [String] = defaultSearchPaths()) -> LibMPVAvailability {
        let fm = FileManager.default
        var failures: [String] = []

        for path in searchPaths {
            guard fm.fileExists(atPath: path) else {
                failures.append("\(path) (missing)")
                continue
            }
            guard let handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else {
                let err = dlerror().map { String(cString: $0) } ?? "dlopen failed"
                failures.append("\(path) (\(err))")
                continue
            }
            defer { dlclose(handle) }

            if let sym = dlsym(handle, "mpv_client_api_version") {
                let fn = unsafeBitCast(sym, to: ClientAPIVersionFn.self)
                let version = fn()
                let major = version >> 16
                let minor = version & 0xFFFF
                return LibMPVAvailability(
                    available: true,
                    loadedPath: path,
                    clientAPIVersion: "\(major).\(minor)",
                    probedPaths: searchPaths,
                    reason: "Loaded dynamically via dlopen"
                )
            }
            failures.append("\(path) (missing mpv_client_api_version symbol)")
        }

        return LibMPVAvailability(
            available: false,
            loadedPath: nil,
            clientAPIVersion: nil,
            probedPaths: searchPaths,
            reason: failures.isEmpty ? "No libmpv paths configured" : failures.joined(separator: "; ")
        )
    }

    private let handle: UnsafeMutableRawPointer
    public let loadedPath: String
    public let clientAPIVersionRaw: UInt
    public let clientAPIVersion: String

    // Client API
    public let clientAPIVersionFn: ClientAPIVersionFn
    public let createFn: CreateFn
    public let initializeFn: InitializeFn
    public let terminateDestroyFn: TerminateDestroyFn
    public let setOptionStringFn: SetOptionStringFn
    public let setPropertyStringFn: SetPropertyStringFn
    public let setPropertyFn: SetPropertyFn
    public let getPropertyFn: GetPropertyFn
    public let getPropertyStringFn: GetPropertyStringFn
    public let freeFn: FreeFn
    public let commandFn: CommandFn
    public let commandAsyncFn: CommandAsyncFn
    public let observePropertyFn: ObservePropertyFn
    public let waitEventFn: WaitEventFn
    public let wakeupFn: WakeupFn
    public let setWakeupCallbackFn: SetWakeupCallbackFn
    public let errorStringFn: ErrorStringFn

    // Render API
    public let renderContextCreateFn: RenderContextCreateFn
    public let renderContextSetUpdateCallbackFn: RenderContextSetUpdateCallbackFn
    public let renderContextUpdateFn: RenderContextUpdateFn
    public let renderContextRenderFn: RenderContextRenderFn
    public let renderContextReportSwapFn: RenderContextReportSwapFn
    public let renderContextFreeFn: RenderContextFreeFn

    public static func loadWithAvailability(
        searchPaths: [String] = defaultSearchPaths()
    ) -> (loader: LibMPVLoader?, availability: LibMPVAvailability) {
        let fm = FileManager.default
        var failures: [String] = []

        func sym<T>(_ handle: UnsafeMutableRawPointer, _ name: String, as type: T.Type, missing: inout [String]) -> T? {
            guard let ptr = dlsym(handle, name) else {
                missing.append(name)
                return nil
            }
            return unsafeBitCast(ptr, to: type)
        }

        for path in searchPaths {
            guard fm.fileExists(atPath: path) else {
                failures.append("\(path) (missing)")
                continue
            }
            guard let handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else {
                let err = dlerror().map { String(cString: $0) } ?? "dlopen failed"
                failures.append("\(path) (\(err))")
                continue
            }

            var missing: [String] = []
            let verFn = sym(handle, "mpv_client_api_version", as: ClientAPIVersionFn.self, missing: &missing)
            let createFn = sym(handle, "mpv_create", as: CreateFn.self, missing: &missing)
            let initFn = sym(handle, "mpv_initialize", as: InitializeFn.self, missing: &missing)
            let destroyFn = sym(handle, "mpv_terminate_destroy", as: TerminateDestroyFn.self, missing: &missing)
            let setOptStrFn = sym(handle, "mpv_set_option_string", as: SetOptionStringFn.self, missing: &missing)
            let setPropStrFn = sym(handle, "mpv_set_property_string", as: SetPropertyStringFn.self, missing: &missing)
            let setPropFn = sym(handle, "mpv_set_property", as: SetPropertyFn.self, missing: &missing)
            let getPropFn = sym(handle, "mpv_get_property", as: GetPropertyFn.self, missing: &missing)
            let getPropStrFn = sym(handle, "mpv_get_property_string", as: GetPropertyStringFn.self, missing: &missing)
            let freeFn = sym(handle, "mpv_free", as: FreeFn.self, missing: &missing)
            let cmdFn = sym(handle, "mpv_command", as: CommandFn.self, missing: &missing)
            let cmdAsyncFn = sym(handle, "mpv_command_async", as: CommandAsyncFn.self, missing: &missing)
            let observeFn = sym(handle, "mpv_observe_property", as: ObservePropertyFn.self, missing: &missing)
            let waitFn = sym(handle, "mpv_wait_event", as: WaitEventFn.self, missing: &missing)
            let wakeupFn = sym(handle, "mpv_wakeup", as: WakeupFn.self, missing: &missing)
            let setWakeupFn = sym(handle, "mpv_set_wakeup_callback", as: SetWakeupCallbackFn.self, missing: &missing)
            let errStrFn = sym(handle, "mpv_error_string", as: ErrorStringFn.self, missing: &missing)

            let rCreateFn = sym(handle, "mpv_render_context_create", as: RenderContextCreateFn.self, missing: &missing)
            let rSetUpdateFn = sym(handle, "mpv_render_context_set_update_callback", as: RenderContextSetUpdateCallbackFn.self, missing: &missing)
            let rUpdateFn = sym(handle, "mpv_render_context_update", as: RenderContextUpdateFn.self, missing: &missing)
            let rRenderFn = sym(handle, "mpv_render_context_render", as: RenderContextRenderFn.self, missing: &missing)
            let rSwapFn = sym(handle, "mpv_render_context_report_swap", as: RenderContextReportSwapFn.self, missing: &missing)
            let rFreeFn = sym(handle, "mpv_render_context_free", as: RenderContextFreeFn.self, missing: &missing)

            guard
                missing.isEmpty,
                let verFn, let createFn, let initFn, let destroyFn,
                let setOptStrFn, let setPropStrFn, let setPropFn, let getPropFn, let getPropStrFn,
                let freeFn, let cmdFn, let cmdAsyncFn, let observeFn, let waitFn,
                let wakeupFn, let setWakeupFn, let errStrFn,
                let rCreateFn, let rSetUpdateFn, let rUpdateFn, let rRenderFn, let rSwapFn, let rFreeFn
            else {
                dlclose(handle)
                failures.append("\(path) (missing symbols: \(missing.joined(separator: ", ")))")
                continue
            }

            let rawVersion = verFn()
            let version = "\(rawVersion >> 16).\(rawVersion & 0xFFFF)"
            let loader = LibMPVLoader(
                handle: handle,
                loadedPath: path,
                clientAPIVersionRaw: rawVersion,
                clientAPIVersion: version,
                clientAPIVersionFn: verFn,
                createFn: createFn,
                initializeFn: initFn,
                terminateDestroyFn: destroyFn,
                setOptionStringFn: setOptStrFn,
                setPropertyStringFn: setPropStrFn,
                setPropertyFn: setPropFn,
                getPropertyFn: getPropFn,
                getPropertyStringFn: getPropStrFn,
                freeFn: freeFn,
                commandFn: cmdFn,
                commandAsyncFn: cmdAsyncFn,
                observePropertyFn: observeFn,
                waitEventFn: waitFn,
                wakeupFn: wakeupFn,
                setWakeupCallbackFn: setWakeupFn,
                errorStringFn: errStrFn,
                renderContextCreateFn: rCreateFn,
                renderContextSetUpdateCallbackFn: rSetUpdateFn,
                renderContextUpdateFn: rUpdateFn,
                renderContextRenderFn: rRenderFn,
                renderContextReportSwapFn: rSwapFn,
                renderContextFreeFn: rFreeFn
            )
            let availability = LibMPVAvailability(
                available: true,
                loadedPath: path,
                clientAPIVersion: version,
                probedPaths: searchPaths,
                reason: "Loaded dynamically via dlopen"
            )
            return (loader, availability)
        }

        let availability = LibMPVAvailability(
            available: false,
            loadedPath: nil,
            clientAPIVersion: nil,
            probedPaths: searchPaths,
            reason: failures.isEmpty ? "No libmpv paths configured" : failures.joined(separator: "; ")
        )
        return (nil, availability)
    }

    public func errorDescription(_ code: Int32) -> String {
        guard let cstr = errorStringFn(code) else {
            return "mpv error \(code)"
        }
        return String(cString: cstr)
    }

    @discardableResult
    public func setOption(_ mpv: OpaquePointer, name: String, value: String) -> Int32 {
        name.withCString { n in
            value.withCString { v in
                setOptionStringFn(mpv, n, v)
            }
        }
    }

    @discardableResult
    public func setPropertyString(_ mpv: OpaquePointer, name: String, value: String) -> Int32 {
        name.withCString { n in
            value.withCString { v in
                setPropertyStringFn(mpv, n, v)
            }
        }
    }

    @discardableResult
    public func setPropertyDouble(_ mpv: OpaquePointer, name: String, value: Double) -> Int32 {
        var val = value
        return name.withCString { n in
            withUnsafeMutablePointer(to: &val) { ptr in
                setPropertyFn(mpv, n, MPVFormat.double, UnsafeMutableRawPointer(ptr))
            }
        }
    }

    @discardableResult
    public func setPropertyFlag(_ mpv: OpaquePointer, name: String, value: Bool) -> Int32 {
        var val: Int32 = value ? 1 : 0
        return name.withCString { n in
            withUnsafeMutablePointer(to: &val) { ptr in
                setPropertyFn(mpv, n, MPVFormat.flag, UnsafeMutableRawPointer(ptr))
            }
        }
    }

    public func getPropertyString(_ mpv: OpaquePointer, name: String) -> String? {
        guard let raw = name.withCString({ getPropertyStringFn(mpv, $0) }) else {
            return nil
        }
        defer { freeFn(UnsafeMutableRawPointer(raw)) }
        return String(cString: raw)
    }

    public func getPropertyDouble(_ mpv: OpaquePointer, name: String) -> Double? {
        var val: Double = 0
        let rc = name.withCString { n in
            withUnsafeMutablePointer(to: &val) { ptr in
                getPropertyFn(mpv, n, MPVFormat.double, UnsafeMutableRawPointer(ptr))
            }
        }
        return rc >= 0 ? val : nil
    }

    public func getPropertyInt64(_ mpv: OpaquePointer, name: String) -> Int64? {
        var val: Int64 = 0
        let rc = name.withCString { n in
            withUnsafeMutablePointer(to: &val) { ptr in
                getPropertyFn(mpv, n, MPVFormat.int64, UnsafeMutableRawPointer(ptr))
            }
        }
        return rc >= 0 ? val : nil
    }

    public func getPropertyFlag(_ mpv: OpaquePointer, name: String) -> Bool? {
        var val: Int32 = 0
        let rc = name.withCString { n in
            withUnsafeMutablePointer(to: &val) { ptr in
                getPropertyFn(mpv, n, MPVFormat.flag, UnsafeMutableRawPointer(ptr))
            }
        }
        return rc >= 0 ? (val != 0) : nil
    }

    @discardableResult
    public func observeProperty(_ mpv: OpaquePointer, userdata: UInt64 = 0, name: String, format: Int32) -> Int32 {
        name.withCString { n in
            observePropertyFn(mpv, userdata, n, format)
        }
    }

    @discardableResult
    public func command(_ mpv: OpaquePointer, _ args: [String]) -> Int32 {
        withCStringArray(args) { ptr in
            commandFn(mpv, ptr)
        }
    }

    @discardableResult
    public func commandAsync(_ mpv: OpaquePointer, userdata: UInt64 = 0, _ args: [String]) -> Int32 {
        withCStringArray(args) { ptr in
            commandAsyncFn(mpv, userdata, ptr)
        }
    }

    private func withCStringArray<R>(_ strings: [String], _ body: (UnsafeMutablePointer<UnsafePointer<CChar>?>) -> R) -> R {
        let duped: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        defer {
            for ptr in duped where ptr != nil {
                free(ptr)
            }
        }
        var cargs: [UnsafePointer<CChar>?] = duped.map { $0.map { UnsafePointer($0) } }
        cargs.append(nil)
        return cargs.withUnsafeMutableBufferPointer { buf in
            body(buf.baseAddress!)
        }
    }

    private init(
        handle: UnsafeMutableRawPointer,
        loadedPath: String,
        clientAPIVersionRaw: UInt,
        clientAPIVersion: String,
        clientAPIVersionFn: @escaping ClientAPIVersionFn,
        createFn: @escaping CreateFn,
        initializeFn: @escaping InitializeFn,
        terminateDestroyFn: @escaping TerminateDestroyFn,
        setOptionStringFn: @escaping SetOptionStringFn,
        setPropertyStringFn: @escaping SetPropertyStringFn,
        setPropertyFn: @escaping SetPropertyFn,
        getPropertyFn: @escaping GetPropertyFn,
        getPropertyStringFn: @escaping GetPropertyStringFn,
        freeFn: @escaping FreeFn,
        commandFn: @escaping CommandFn,
        commandAsyncFn: @escaping CommandAsyncFn,
        observePropertyFn: @escaping ObservePropertyFn,
        waitEventFn: @escaping WaitEventFn,
        wakeupFn: @escaping WakeupFn,
        setWakeupCallbackFn: @escaping SetWakeupCallbackFn,
        errorStringFn: @escaping ErrorStringFn,
        renderContextCreateFn: @escaping RenderContextCreateFn,
        renderContextSetUpdateCallbackFn: @escaping RenderContextSetUpdateCallbackFn,
        renderContextUpdateFn: @escaping RenderContextUpdateFn,
        renderContextRenderFn: @escaping RenderContextRenderFn,
        renderContextReportSwapFn: @escaping RenderContextReportSwapFn,
        renderContextFreeFn: @escaping RenderContextFreeFn
    ) {
        self.handle = handle
        self.loadedPath = loadedPath
        self.clientAPIVersionRaw = clientAPIVersionRaw
        self.clientAPIVersion = clientAPIVersion
        self.clientAPIVersionFn = clientAPIVersionFn
        self.createFn = createFn
        self.initializeFn = initializeFn
        self.terminateDestroyFn = terminateDestroyFn
        self.setOptionStringFn = setOptionStringFn
        self.setPropertyStringFn = setPropertyStringFn
        self.setPropertyFn = setPropertyFn
        self.getPropertyFn = getPropertyFn
        self.getPropertyStringFn = getPropertyStringFn
        self.freeFn = freeFn
        self.commandFn = commandFn
        self.commandAsyncFn = commandAsyncFn
        self.observePropertyFn = observePropertyFn
        self.waitEventFn = waitEventFn
        self.wakeupFn = wakeupFn
        self.setWakeupCallbackFn = setWakeupCallbackFn
        self.errorStringFn = errorStringFn
        self.renderContextCreateFn = renderContextCreateFn
        self.renderContextSetUpdateCallbackFn = renderContextSetUpdateCallbackFn
        self.renderContextUpdateFn = renderContextUpdateFn
        self.renderContextRenderFn = renderContextRenderFn
        self.renderContextReportSwapFn = renderContextReportSwapFn
        self.renderContextFreeFn = renderContextFreeFn
    }

    deinit {
        dlclose(handle)
    }
}
