using System.Runtime.InteropServices;

namespace Scena.Windows.Services;

public sealed partial class D3D11GpuRenderer
{
    private static bool TrySetSwapChainColorSpace(IntPtr swapChain, uint colorSpace)
    {
        Guid sc3Iid = IidIdxgiswapchain3;
        if (Marshal.QueryInterface(swapChain, in sc3Iid, out IntPtr sc3) < 0 || sc3 == IntPtr.Zero)
        {
            return false;
        }
        try
        {
            IntPtr vtbl = Marshal.ReadIntPtr(sc3);
            var setCsFn = Marshal.GetDelegateForFunctionPointer<SetColorSpace1Fn>(
                Marshal.ReadIntPtr(vtbl, SlotSetColorSpace1 * IntPtr.Size));
            return setCsFn(sc3, colorSpace) >= 0;
        }
        finally
        {
            Marshal.Release(sc3);
        }
    }

    private static bool SetPanelSwapChain(IntPtr panelNativePtr, IntPtr swapChainPtr)
    {
        Guid panelIid = IidISwapChainPanelNative;
        int hr = Marshal.QueryInterface(panelNativePtr, in panelIid, out IntPtr panelNative);
        if (hr < 0 || panelNative == IntPtr.Zero)
        {
            return false;
        }
        try
        {
            IntPtr vtbl = Marshal.ReadIntPtr(panelNative);
            var setScFn = Marshal.GetDelegateForFunctionPointer<SetSwapChainFn>(
                Marshal.ReadIntPtr(vtbl, SlotSetSwapChain * IntPtr.Size));
            return setScFn(panelNative, swapChainPtr) >= 0;
        }
        finally
        {
            Marshal.Release(panelNative);
        }
    }

    private static int CreateDeviceWithFallback(out IntPtr device, out IntPtr context, out int featureLevel, out bool isHardware)
    {
        isHardware = true;
        int hr = D3D11CreateDevice(
            IntPtr.Zero,
            D3DDriverTypeHardware,
            IntPtr.Zero,
            D3D11CreateDeviceBgraSupport,
            IntPtr.Zero,
            0,
            D3D11SdkVersion,
            out device,
            out featureLevel,
            out context);
        if (hr >= 0 && device != IntPtr.Zero && context != IntPtr.Zero)
        {
            return hr;
        }

        isHardware = false;
        return D3D11CreateDevice(
            IntPtr.Zero,
            D3DDriverTypeWarp,
            IntPtr.Zero,
            D3D11CreateDeviceBgraSupport,
            IntPtr.Zero,
            0,
            D3D11SdkVersion,
            out device,
            out featureLevel,
            out context);
    }

    private static void EnableMultithreadProtection(IntPtr deviceContext)
    {
        Guid mtIid = IidId3d10Multithread;
        if (Marshal.QueryInterface(deviceContext, in mtIid, out IntPtr mt) >= 0 && mt != IntPtr.Zero)
        {
            try
            {
                IntPtr vtbl = Marshal.ReadIntPtr(mt);
                var setMtFn = Marshal.GetDelegateForFunctionPointer<SetMultithreadProtectedFn>(
                    Marshal.ReadIntPtr(vtbl, SlotSetMultithreadProtected * IntPtr.Size));
                _ = setMtFn(mt, 1);
            }
            finally
            {
                Marshal.Release(mt);
            }
        }
    }

    private static bool ProbeDeviceHdr10Support(IntPtr device)
    {
        try
        {
            _ = ReadAdapterDescription(device, queryFactory: false, out IntPtr unusedFactory, out bool hdrSupported);
            if (unusedFactory != IntPtr.Zero) Marshal.Release(unusedFactory);
            return hdrSupported;
        }
        catch
        {
            return false;
        }
    }

    private static bool ProbeAdapterOutputHdr10(IntPtr adapter)
    {
        try
        {
            IntPtr adapterVtbl = Marshal.ReadIntPtr(adapter);
            var enumOutputsFn = Marshal.GetDelegateForFunctionPointer<EnumOutputsFn>(
                Marshal.ReadIntPtr(adapterVtbl, SlotEnumOutputs * IntPtr.Size));
            if (enumOutputsFn(adapter, 0, out IntPtr output) < 0 || output == IntPtr.Zero)
            {
                return false;
            }
            try
            {
                Guid output6Iid = IidIdxgioutput6;
                if (Marshal.QueryInterface(output, in output6Iid, out IntPtr output6) < 0 || output6 == IntPtr.Zero)
                {
                    return false;
                }
                try
                {
                    IntPtr output6Vtbl = Marshal.ReadIntPtr(output6);
                    var getDesc1Fn = Marshal.GetDelegateForFunctionPointer<GetOutputDesc1Fn>(
                        Marshal.ReadIntPtr(output6Vtbl, SlotGetOutputDesc1 * IntPtr.Size));
                    if (getDesc1Fn(output6, out DxgiOutputDesc1 desc1) < 0)
                    {
                        return false;
                    }
                    return IsHdrOutputColorSpace(desc1.ColorSpace);
                }
                finally
                {
                    Marshal.Release(output6);
                }
            }
            finally
            {
                Marshal.Release(output);
            }
        }
        catch
        {
            return false;
        }
    }

    private static string ReadAdapterDescription(IntPtr device, bool queryFactory, out IntPtr factory2, out bool hdrOutputSupported)
    {
        factory2 = IntPtr.Zero;
        hdrOutputSupported = false;
        Guid dxgiDevIid = IidIdxgidevice;
        if (Marshal.QueryInterface(device, in dxgiDevIid, out IntPtr dxgiDev) < 0 || dxgiDev == IntPtr.Zero)
        {
            return "Direct3D 11 Adapter";
        }
        try
        {
            IntPtr dxgiDevVtbl = Marshal.ReadIntPtr(dxgiDev);
            var getAdapterFn = Marshal.GetDelegateForFunctionPointer<GetAdapterFn>(
                Marshal.ReadIntPtr(dxgiDevVtbl, SlotGetAdapter * IntPtr.Size));
            if (getAdapterFn(dxgiDev, out IntPtr adapter) < 0 || adapter == IntPtr.Zero)
            {
                return "Direct3D 11 Adapter";
            }
            try
            {
                IntPtr adapterVtbl = Marshal.ReadIntPtr(adapter);
                var getDescFn = Marshal.GetDelegateForFunctionPointer<GetAdapterDescFn>(
                    Marshal.ReadIntPtr(adapterVtbl, SlotGetAdapterDesc * IntPtr.Size));
                string descName = "Direct3D 11 Adapter";
                if (getDescFn(adapter, out DxgiAdapterDesc desc) >= 0 && !string.IsNullOrWhiteSpace(desc.Description))
                {
                    descName = desc.Description.Trim();
                }

                hdrOutputSupported = ProbeAdapterOutputHdr10(adapter);

                if (queryFactory)
                {
                    Guid factoryIid = IidIdxgifactory2;
                    var getParentFn = Marshal.GetDelegateForFunctionPointer<GetParentFn>(
                        Marshal.ReadIntPtr(adapterVtbl, SlotGetParent * IntPtr.Size));
                    _ = getParentFn(adapter, ref factoryIid, out factory2);
                }
                return descName;
            }
            finally
            {
                Marshal.Release(adapter);
            }
        }
        finally
        {
            Marshal.Release(dxgiDev);
        }
    }

    internal static int DxgiOutputDesc1Size => Marshal.SizeOf<DxgiOutputDesc1>();

    [DllImport("d3d11.dll")]
    private static extern int D3D11CreateDevice(
        IntPtr pAdapter,
        int driverType,
        IntPtr software,
        uint flags,
        IntPtr pFeatureLevels,
        uint featureLevels,
        uint sdkVersion,
        out IntPtr ppDevice,
        out int pFeatureLevel,
        out IntPtr ppImmediateContext);

    [StructLayout(LayoutKind.Sequential)]
    private struct DxgiSwapChainDesc1
    {
        public uint Width;
        public uint Height;
        public uint Format;
        public int Stereo;
        public uint SampleDescCount;
        public uint SampleDescQuality;
        public uint BufferUsage;
        public uint BufferCount;
        public uint Scaling;
        public uint SwapEffect;
        public uint AlphaMode;
        public uint Flags;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DxgiMatrix3x2F
    {
        public float M11;
        public float M12;
        public float M21;
        public float M22;
        public float M31;
        public float M32;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DxgiAdapterDesc
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string Description;
        public uint VendorId;
        public uint DeviceId;
        public uint SubSysId;
        public uint Revision;
        public nuint DedicatedVideoMemory;
        public nuint DedicatedSystemMemory;
        public nuint SharedSystemMemory;
        public uint AdapterLuidLowPart;
        public int AdapterLuidHighPart;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DxgiOutputDesc1
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string DeviceName;
        public int RectLeft;
        public int RectTop;
        public int RectRight;
        public int RectBottom;
        public int AttachedToDesktop;
        public int Rotation;
        public IntPtr Monitor;
        public uint BitsPerColor;
        public uint ColorSpace;
        public float RedPrimary0;
        public float RedPrimary1;
        public float GreenPrimary0;
        public float GreenPrimary1;
        public float BluePrimary0;
        public float BluePrimary1;
        public float WhitePoint0;
        public float WhitePoint1;
        public float MinLuminance;
        public float MaxLuminance;
        public float MaxFullFrameLuminance;
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int SetMultithreadProtectedFn(IntPtr self, int bMtProtect);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int GetAdapterFn(IntPtr self, out IntPtr adapter);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int EnumOutputsFn(IntPtr self, uint output, out IntPtr ppOutput);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int GetOutputDesc1Fn(IntPtr self, out DxgiOutputDesc1 pDesc);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int SetColorSpace1Fn(IntPtr self, uint colorSpace);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int GetAdapterDescFn(IntPtr self, out DxgiAdapterDesc desc);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int GetParentFn(IntPtr self, ref Guid riid, out IntPtr parent);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int CreateSwapChainForCompositionFn(
        IntPtr self,
        IntPtr pDevice,
        ref DxgiSwapChainDesc1 pDesc,
        IntPtr pRestrictToOutput,
        out IntPtr ppSwapChain);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int GetBufferFn(IntPtr self, uint buffer, ref Guid riid, out IntPtr ppSurface);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int PresentFn(IntPtr self, uint syncInterval, uint flags);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int ResizeBuffersFn(IntPtr self, uint bufferCount, uint width, uint height, uint newFormat, uint swapChainFlags);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int SetMatrixTransformFn(IntPtr self, ref DxgiMatrix3x2F matrix);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int SetSwapChainFn(IntPtr self, IntPtr swapChain);
}
