using System.Reflection;
using System.Runtime.InteropServices;

namespace Scena.Windows.Services;

/// <summary>
/// Minimal, ABI-exact P/Invoke bindings for libmpv-2.dll (Client API 2.7 + D3D11 / Software Render API).
/// Resolves via <see cref="NativeLibrary.SetDllImportResolver"/> with app-dir and staged fallbacks.
/// </summary>
internal static class MpvNative
{
    public const string LibraryName = "libmpv-2";

    public const int MpvFormatNone = 0;
    public const int MpvFormatString = 1;
    public const int MpvFormatFlag = 3;
    public const int MpvFormatInt64 = 4;
    public const int MpvFormatDouble = 5;

    public const int MpvEventNone = 0;
    public const int MpvEventShutdown = 1;
    public const int MpvEventStartFile = 6;
    public const int MpvEventEndFile = 7;
    public const int MpvEventFileLoaded = 8;
    public const int MpvEventVideoReconfig = 17;
    public const int MpvEventPlaybackRestart = 21;
    public const int MpvEventPropertyChange = 22;

    public const int MpvEndFileReasonEof = 0;
    public const int MpvEndFileReasonStop = 2;
    public const int MpvEndFileReasonQuit = 3;
    public const int MpvEndFileReasonError = 4;

    public const string MpvRenderApiTypeSw = "sw";
    public const string MpvRenderApiTypeOpenGL = "opengl";
    public const string MpvRenderApiTypeD3D11 = "d3d11";

    public const string MpvRenderRendererGpu = "gpu";
    public const string MpvRenderRendererGpuNext = "gpu-next";

    public const int MpvRenderParamInvalid = 0;
    public const int MpvRenderParamApiType = 1;
    public const int MpvRenderParamOpenGLInitParams = 2;
    public const int MpvRenderParamOpenGLFbo = 3;
    public const int MpvRenderParamSkipRendering = 13;
    public const int MpvRenderParamSwSize = 17;
    public const int MpvRenderParamSwFormat = 18;
    public const int MpvRenderParamSwStride = 19;
    public const int MpvRenderParamSwPointer = 20;
    public const int MpvRenderParamD3D11InitParams = 21;
    public const int MpvRenderParamD3D11Fbo = 22;
    public const int MpvRenderParamRenderer = 23;

    public const ulong MpvRenderUpdateFrame = 1UL << 0;

    private static string? s_resolvedLibraryPath;

    public static string? ResolvedLibraryPath => s_resolvedLibraryPath;

    public static void EnsureResolverInstalled()
    {
        CoreKernelService.EnsureResolverInstalled();
    }

    public static IReadOnlyList<string> GetCandidatePaths()
    {
        string baseDir = AppContext.BaseDirectory;
        string arch = RuntimeInformation.ProcessArchitecture == Architecture.Arm64 ? "win-arm64" : "win-x64";
        List<string> candidates = [];

#if DEBUG
        string? envPath = Environment.GetEnvironmentVariable("SCENA_LIBMPV_DLL");
        if (!string.IsNullOrWhiteSpace(envPath))
        {
            candidates.Add(envPath.Trim());
        }
#endif

        candidates.Add(Path.Combine(baseDir, "libmpv-2.dll"));
        candidates.Add(Path.Combine(baseDir, "Native", arch, "libmpv-2.dll"));

        string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (!string.IsNullOrWhiteSpace(localAppData))
        {
            candidates.Add(Path.Combine(localAppData, "Scena", "deps", "libmpv", arch, "libmpv-2.dll"));
        }

        string userProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (!string.IsNullOrWhiteSpace(userProfile))
        {
            candidates.Add(Path.Combine(userProfile, "scena-deps", "libmpv", arch, "libmpv-2.dll"));
        }

        return candidates;
    }

    internal static IntPtr TryResolveLibrary(string libraryName)
    {
        if (!string.Equals(libraryName, LibraryName, StringComparison.OrdinalIgnoreCase)
            && !string.Equals(libraryName, "mpv", StringComparison.OrdinalIgnoreCase))
        {
            return IntPtr.Zero;
        }

        foreach (string candidate in GetCandidatePaths())
        {
            if (File.Exists(candidate) && NativeLibrary.TryLoad(candidate, out IntPtr handle))
            {
                s_resolvedLibraryPath = candidate;
                return handle;
            }
        }

        return IntPtr.Zero;
    }

    public static bool TryProbeAvailability(out ulong apiVersion, out string? error)
    {
        EnsureResolverInstalled();
        apiVersion = 0;
        error = null;
        try
        {
            apiVersion = (ulong)mpv_client_api_version();
            return true;
        }
        catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException)
        {
            error = "libmpv-2.dll was not found. Stage libmpv-2.dll next to Scena.Windows.exe, pass -LibmpvDir to build-windows.ps1, or set SCENA_LIBMPV_DLL.";
            return false;
        }
    }

    /// <summary>
    /// Probes whether native Direct3D 11 rendering (<c>MPV_RENDER_API_TYPE_D3D11</c> + <c>SwapChainPanel</c>)
    /// is available on this host.
    /// </summary>
    public static D3D11CapabilityProbeResult ProbeD3D11RenderAvailability() =>
        D3D11GpuRenderer.ProbeCapability();

    [StructLayout(LayoutKind.Sequential)]
    public struct MpvD3D11InitParams
    {
        public IntPtr Device;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct MpvD3D11Fbo
    {
        public IntPtr Tex;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct MpvEvent
    {
        public int EventId;
        public int Error;
        public ulong ReplyUserdata;
        public IntPtr Data;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct MpvEventProperty
    {
        public IntPtr Name;
        public int Format;
        public IntPtr Data;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct MpvEventEndFileData
    {
        public int Reason;
        public int Error;
        public long PlaylistEntryId;
        public long PlaylistInsertId;
        public int PlaylistInsertNumEntries;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct MpvRenderParam
    {
        public int Type;
        public IntPtr Data;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    public delegate void MpvRenderUpdateFn(IntPtr cbCtx);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern nuint mpv_client_api_version();

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr mpv_error_string(int error);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern void mpv_free(IntPtr data);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr mpv_create();

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_initialize(IntPtr ctx);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern void mpv_terminate_destroy(IntPtr ctx);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_set_option_string(IntPtr ctx, IntPtr name, IntPtr data);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_set_property_string(IntPtr ctx, IntPtr name, IntPtr data);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_set_property(IntPtr ctx, IntPtr name, int format, IntPtr data);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_get_property(IntPtr ctx, IntPtr name, int format, IntPtr data);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr mpv_get_property_string(IntPtr ctx, IntPtr name);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_command(IntPtr ctx, IntPtr args);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_observe_property(IntPtr ctx, ulong replyUserdata, IntPtr name, int format);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern IntPtr mpv_wait_event(IntPtr ctx, double timeout);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern void mpv_wakeup(IntPtr ctx);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_render_context_create(out IntPtr res, IntPtr mpv, IntPtr paramsPtr);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern void mpv_render_context_set_update_callback(
        IntPtr ctx,
        MpvRenderUpdateFn callback,
        IntPtr callbackCtx);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern ulong mpv_render_context_update(IntPtr ctx);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern int mpv_render_context_render(IntPtr ctx, IntPtr paramsPtr);

    [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
    public static extern void mpv_render_context_free(IntPtr ctx);

    public static string GetErrorString(int rc)
    {
        IntPtr ptr = mpv_error_string(rc);
        return ptr == IntPtr.Zero ? $"mpv error {rc}" : (Marshal.PtrToStringUTF8(ptr) ?? $"mpv error {rc}");
    }

    public static int SetOptionString(IntPtr ctx, string name, string value)
    {
        IntPtr namePtr = Marshal.StringToCoTaskMemUTF8(name);
        IntPtr valPtr = Marshal.StringToCoTaskMemUTF8(value);
        try
        {
            return mpv_set_option_string(ctx, namePtr, valPtr);
        }
        finally
        {
            Marshal.FreeCoTaskMem(namePtr);
            Marshal.FreeCoTaskMem(valPtr);
        }
    }

    public static int SetPropertyString(IntPtr ctx, string name, string value)
    {
        IntPtr namePtr = Marshal.StringToCoTaskMemUTF8(name);
        IntPtr valPtr = Marshal.StringToCoTaskMemUTF8(value);
        try
        {
            return mpv_set_property_string(ctx, namePtr, valPtr);
        }
        finally
        {
            Marshal.FreeCoTaskMem(namePtr);
            Marshal.FreeCoTaskMem(valPtr);
        }
    }

    public static unsafe int SetPropertyFlag(IntPtr ctx, string name, bool value)
    {
        int flag = value ? 1 : 0;
        IntPtr namePtr = Marshal.StringToCoTaskMemUTF8(name);
        try
        {
            return mpv_set_property(ctx, namePtr, MpvFormatFlag, (IntPtr)(&flag));
        }
        finally
        {
            Marshal.FreeCoTaskMem(namePtr);
        }
    }

    public static unsafe int SetPropertyDouble(IntPtr ctx, string name, double value)
    {
        double v = value;
        IntPtr namePtr = Marshal.StringToCoTaskMemUTF8(name);
        try
        {
            return mpv_set_property(ctx, namePtr, MpvFormatDouble, (IntPtr)(&v));
        }
        finally
        {
            Marshal.FreeCoTaskMem(namePtr);
        }
    }

    public static unsafe bool TryGetPropertyDouble(IntPtr ctx, string name, out double value)
    {
        value = 0;
        double result = 0;
        IntPtr namePtr = Marshal.StringToCoTaskMemUTF8(name);
        try
        {
            int rc = mpv_get_property(ctx, namePtr, MpvFormatDouble, (IntPtr)(&result));
            if (rc >= 0 && double.IsFinite(result))
            {
                value = result;
                return true;
            }
            return false;
        }
        finally
        {
            Marshal.FreeCoTaskMem(namePtr);
        }
    }

    public static unsafe bool TryGetPropertyInt64(IntPtr ctx, string name, out long value)
    {
        value = 0;
        long result = 0;
        IntPtr namePtr = Marshal.StringToCoTaskMemUTF8(name);
        try
        {
            int rc = mpv_get_property(ctx, namePtr, MpvFormatInt64, (IntPtr)(&result));
            if (rc >= 0)
            {
                value = result;
                return true;
            }
            return false;
        }
        finally
        {
            Marshal.FreeCoTaskMem(namePtr);
        }
    }

    public static unsafe bool TryGetPropertyFlag(IntPtr ctx, string name, out bool value)
    {
        value = false;
        int result = 0;
        IntPtr namePtr = Marshal.StringToCoTaskMemUTF8(name);
        try
        {
            int rc = mpv_get_property(ctx, namePtr, MpvFormatFlag, (IntPtr)(&result));
            if (rc >= 0)
            {
                value = result != 0;
                return true;
            }
            return false;
        }
        finally
        {
            Marshal.FreeCoTaskMem(namePtr);
        }
    }

    public static string? GetPropertyString(IntPtr ctx, string name)
    {
        IntPtr namePtr = Marshal.StringToCoTaskMemUTF8(name);
        try
        {
            IntPtr valPtr = mpv_get_property_string(ctx, namePtr);
            if (valPtr == IntPtr.Zero)
            {
                return null;
            }
            try
            {
                return Marshal.PtrToStringUTF8(valPtr);
            }
            finally
            {
                mpv_free(valPtr);
            }
        }
        finally
        {
            Marshal.FreeCoTaskMem(namePtr);
        }
    }

    public static int ObserveProperty(IntPtr ctx, ulong userdata, string name, int format)
    {
        IntPtr namePtr = Marshal.StringToCoTaskMemUTF8(name);
        try
        {
            return mpv_observe_property(ctx, userdata, namePtr, format);
        }
        finally
        {
            Marshal.FreeCoTaskMem(namePtr);
        }
    }

    public static int Command(IntPtr ctx, params string[] args)
    {
        IntPtr[] ptrs = new IntPtr[args.Length + 1];
        try
        {
            for (int i = 0; i < args.Length; i++)
            {
                ptrs[i] = Marshal.StringToCoTaskMemUTF8(args[i]);
            }
            ptrs[args.Length] = IntPtr.Zero;

            var handle = GCHandle.Alloc(ptrs, GCHandleType.Pinned);
            try
            {
                return mpv_command(ctx, handle.AddrOfPinnedObject());
            }
            finally
            {
                handle.Free();
            }
        }
        finally
        {
            for (int i = 0; i < args.Length; i++)
            {
                if (ptrs[i] != IntPtr.Zero)
                {
                    Marshal.FreeCoTaskMem(ptrs[i]);
                }
            }
        }
    }
}
