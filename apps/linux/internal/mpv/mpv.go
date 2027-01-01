package mpv

import (
	"errors"
	"fmt"
	"os"
	"runtime"
	"sync"
	"sync/atomic"
	"unsafe"

	"codeberg.org/puregotk/purego"
)

// Exact constants from /usr/include/mpv/client.h and /usr/include/mpv/render.h (MPV API 2.5).
const (
	mpvFormatNone   int32 = 0
	mpvFormatString int32 = 1
	mpvFormatFlag   int32 = 3
	mpvFormatInt64  int32 = 4
	mpvFormatDouble int32 = 5

	mpvRenderParamInvalid            int32 = 0
	mpvRenderParamAPIType            int32 = 1
	mpvRenderParamOpenGLInitParams   int32 = 2
	mpvRenderParamOpenGLFBO          int32 = 3
	mpvRenderParamFlipY              int32 = 4
	mpvRenderParamBlockForTargetTime int32 = 12
	mpvRenderParamSWSize             int32 = 17
	mpvRenderParamSWFormat           int32 = 18
	mpvRenderParamSWStride           int32 = 19
	mpvRenderParamSWPointer          int32 = 20

	mpvRenderUpdateFrame uint64 = 1 << 0

	mpvEventNone      int32 = 0
	mpvEventIDEndFile int32 = 7
	mpvEventFileLoad  int32 = 8

	mpvEndFileReasonEOF   int32 = 0
	mpvEndFileReasonError int32 = 4

	glVendor             uint32 = 0x1F00
	glRenderer           uint32 = 0x1F01
	glVersion            uint32 = 0x1F02
	glViewport           uint32 = 0x0BA2
	glRGBA               uint32 = 0x1908
	glUnsignedByte       uint32 = 0x1401
	glFramebuffer        uint32 = 0x8D40
	glFramebufferBinding uint32 = 0x8CA6
)

// mpvOpenGLInitParams matches C struct mpv_opengl_init_params.
type mpvOpenGLInitParams struct {
	GetProcAddress    uintptr
	GetProcAddressCtx uintptr
}

// mpvOpenGLFBO matches C struct mpv_opengl_fbo.
type mpvOpenGLFBO struct {
	FBO            int32
	W              int32
	H              int32
	InternalFormat int32
}

type renderUpdateSlot struct {
	active atomic.Bool
	dirty  atomic.Bool
	fn     atomic.Pointer[func()]
}

var (
	glLoadOnce      sync.Once
	glLoadErr       error
	glProcCB        uintptr
	eglGetProcAddr  func(name string) uintptr
	glxGetProcAddr  func(name string) uintptr
	glGetIntegervFn    func(pname uint32, data *int32)
	glGetStringFn      func(name uint32) uintptr
	glBindFBOFn        func(target uint32, fb uint32)
	glReadPixelsFn     func(x, y, width, height int32, format, typ uint32, data unsafe.Pointer)
	glGetIntESFn       func(pname uint32, data *int32)
	glGetStrESFn       func(name uint32) uintptr
	glBindFBOESFn      func(target uint32, fb uint32)
	glReadPixelsESFn   func(x, y, width, height int32, format, typ uint32, data unsafe.Pointer)
	glSymLibs       []uintptr
	glESLib         uintptr
	glDesktopLib    uintptr
	glPreferES      atomic.Bool

	updateCBOnce         sync.Once
	mpvUpdateTrampoline  uintptr
	renderUpdateNextID   atomic.Uint64
	renderUpdateRegistry sync.Map // map[uint64]*renderUpdateSlot
)

func initRenderUpdateTrampoline() uintptr {
	updateCBOnce.Do(func() {
		mpvUpdateTrampoline = purego.NewCallback(func(cbCtx uintptr) {
			v, ok := renderUpdateRegistry.Load(uint64(cbCtx))
			if !ok {
				return
			}
			slot := v.(*renderUpdateSlot)
			if !slot.active.Load() {
				return
			}
			slot.dirty.Store(true)
			if fnPtr := slot.fn.Load(); fnPtr != nil && *fnPtr != nil {
				(*fnPtr)()
			}
		})
	})
	return mpvUpdateTrampoline
}

// SetGLAPIPreference hints whether the active GTK GL context is OpenGL ES (true) or desktop GL (false).
func SetGLAPIPreference(isES bool) {
	glPreferES.Store(isES)
}

func resolveGLProc(name string) uintptr {
	if name == "" {
		return 0
	}
	if eglGetProcAddr != nil {
		if addr := eglGetProcAddr(name); addr != 0 {
			return addr
		}
	}
	if glPreferES.Load() {
		if glESLib != 0 {
			if sym, err := purego.Dlsym(glESLib, name); err == nil && sym != 0 {
				return sym
			}
		}
		if glxGetProcAddr != nil {
			if addr := glxGetProcAddr(name); addr != 0 {
				return addr
			}
		}
	} else {
		if glxGetProcAddr != nil {
			if addr := glxGetProcAddr(name); addr != 0 {
				return addr
			}
		}
		if glDesktopLib != 0 {
			if sym, err := purego.Dlsym(glDesktopLib, name); err == nil && sym != 0 {
				return sym
			}
		}
	}
	for _, lib := range glSymLibs {
		if sym, err := purego.Dlsym(lib, name); err == nil && sym != 0 {
			return sym
		}
	}
	return 0
}

func loadGLLoader() error {
	glLoadOnce.Do(func() {
		if lib, err := purego.Dlopen("libEGL.so.1", purego.RTLD_NOW|purego.RTLD_GLOBAL); err == nil {
			glSymLibs = append(glSymLibs, lib)
			if sym, err := purego.Dlsym(lib, "eglGetProcAddress"); err == nil && sym != 0 {
				purego.RegisterFunc(&eglGetProcAddr, sym)
			}
		}
		if lib, err := purego.Dlopen("libGLESv2.so.2", purego.RTLD_NOW|purego.RTLD_GLOBAL); err == nil {
			glESLib = lib
			glSymLibs = append(glSymLibs, lib)
			if sym, err := purego.Dlsym(lib, "glGetIntegerv"); err == nil && sym != 0 {
				purego.RegisterFunc(&glGetIntESFn, sym)
			}
			if sym, err := purego.Dlsym(lib, "glGetString"); err == nil && sym != 0 {
				purego.RegisterFunc(&glGetStrESFn, sym)
			}
			if sym, err := purego.Dlsym(lib, "glBindFramebuffer"); err == nil && sym != 0 {
				purego.RegisterFunc(&glBindFBOESFn, sym)
			}
			if sym, err := purego.Dlsym(lib, "glReadPixels"); err == nil && sym != 0 {
				purego.RegisterFunc(&glReadPixelsESFn, sym)
			}
		}
		if lib, err := purego.Dlopen("libGL.so.1", purego.RTLD_NOW|purego.RTLD_GLOBAL); err == nil {
			glDesktopLib = lib
			glSymLibs = append(glSymLibs, lib)
			if sym, err := purego.Dlsym(lib, "glXGetProcAddressARB"); err == nil && sym != 0 {
				purego.RegisterFunc(&glxGetProcAddr, sym)
			}
			if sym, err := purego.Dlsym(lib, "glGetIntegerv"); err == nil && sym != 0 {
				purego.RegisterFunc(&glGetIntegervFn, sym)
			}
			if sym, err := purego.Dlsym(lib, "glGetString"); err == nil && sym != 0 {
				purego.RegisterFunc(&glGetStringFn, sym)
			}
			if sym, err := purego.Dlsym(lib, "glBindFramebuffer"); err == nil && sym != 0 {
				purego.RegisterFunc(&glBindFBOFn, sym)
			}
			if sym, err := purego.Dlsym(lib, "glReadPixels"); err == nil && sym != 0 {
				purego.RegisterFunc(&glReadPixelsFn, sym)
			}
		}
		if eglGetProcAddr == nil && glxGetProcAddr == nil {
			glLoadErr = errors.New("neither eglGetProcAddress nor glXGetProcAddressARB available")
			return
		}
		glProcCB = purego.NewCallback(func(_ uintptr, namePtr uintptr) uintptr {
			return resolveGLProc(goStringFromCPtr(namePtr))
		})
	})
	return glLoadErr
}

func activeGLGetIntegerv(pname uint32, data *int32) bool {
	if err := loadGLLoader(); err != nil {
		return false
	}
	if glPreferES.Load() && glGetIntESFn != nil {
		glGetIntESFn(pname, data)
		return true
	}
	if glGetIntegervFn != nil {
		glGetIntegervFn(pname, data)
		return true
	}
	if glGetIntESFn != nil {
		glGetIntESFn(pname, data)
		return true
	}
	if sym := resolveGLProc("glGetIntegerv"); sym != 0 {
		var fn func(pname uint32, data *int32)
		purego.RegisterFunc(&fn, sym)
		fn(pname, data)
		return true
	}
	return false
}

func activeGLGetString(pname uint32) string {
	if err := loadGLLoader(); err != nil {
		return ""
	}
	var ptr uintptr
	if glPreferES.Load() && glGetStrESFn != nil {
		ptr = glGetStrESFn(pname)
	} else if glGetStringFn != nil {
		ptr = glGetStringFn(pname)
	} else if glGetStrESFn != nil {
		ptr = glGetStrESFn(pname)
	} else if sym := resolveGLProc("glGetString"); sym != 0 {
		var fn func(name uint32) uintptr
		purego.RegisterFunc(&fn, sym)
		ptr = fn(pname)
	}
	return goStringFromCPtr(ptr)
}

// CurrentGLFramebuffer returns the active OpenGL framebuffer binding ID.
func CurrentGLFramebuffer() int32 {
	var fbo int32
	if !activeGLGetIntegerv(glFramebufferBinding, &fbo) {
		return 0
	}
	return fbo
}

// CurrentGLViewport returns the active GL viewport (x, y, w, h).
func CurrentGLViewport() (int32, int32, int32, int32) {
	var vp [4]int32
	if !activeGLGetIntegerv(glViewport, &vp[0]) {
		return 0, 0, 0, 0
	}
	return vp[0], vp[1], vp[2], vp[3]
}

// CurrentGLInfo returns the active OpenGL/EGL context vendor, renderer, and version strings.
// Caller must ensure an OpenGL/GLES context is current on the calling thread.
func CurrentGLInfo() (vendor, renderer, version string) {
	return activeGLGetString(glVendor), activeGLGetString(glRenderer), activeGLGetString(glVersion)
}

func activeGLBindFramebuffer(fbo int32) {
	if fbo < 0 || loadGLLoader() != nil {
		return
	}
	if glPreferES.Load() && glBindFBOESFn != nil {
		glBindFBOESFn(glFramebuffer, uint32(fbo))
	} else if glBindFBOFn != nil {
		glBindFBOFn(glFramebuffer, uint32(fbo))
	} else if glBindFBOESFn != nil {
		glBindFBOESFn(glFramebuffer, uint32(fbo))
	}
}

// ReadGLFrameRGBA reads pixels from the currently bound GL/GLES framebuffer and flips rows vertically
// into top-down RGBA bytes suitable for GdkMemoryTexture. Caller must hold the matching GL context current.
func ReadGLFrameRGBA(width, height int) ([]byte, int, bool) {
	if width <= 0 || height <= 0 || loadGLLoader() != nil {
		return nil, 0, false
	}
	stride := width * 4
	raw := make([]byte, stride*height)
	readPtr := unsafe.Pointer(&raw[0])
	switch {
	case glPreferES.Load() && glReadPixelsESFn != nil:
		glReadPixelsESFn(0, 0, int32(width), int32(height), glRGBA, glUnsignedByte, readPtr)
	case glReadPixelsFn != nil:
		glReadPixelsFn(0, 0, int32(width), int32(height), glRGBA, glUnsignedByte, readPtr)
	case glReadPixelsESFn != nil:
		glReadPixelsESFn(0, 0, int32(width), int32(height), glRGBA, glUnsignedByte, readPtr)
	default:
		return nil, 0, false
	}
	runtime.KeepAlive(raw)
	flipped := make([]byte, len(raw))
	for y := 0; y < height; y++ {
		src := (height - 1 - y) * stride
		dst := y * stride
		copy(flipped[dst:dst+stride], raw[src:src+stride])
	}
	return flipped, stride, true
}

// mpvEvent matches C struct mpv_event { mpv_event_id event_id; int error; uint64_t reply_userdata; void *data; }.
type mpvEvent struct {
	EventID       int32
	Error         int32
	ReplyUserdata uint64
	Data          uintptr
}

// mpvEventEndFile matches C struct mpv_event_end_file { mpv_end_file_reason reason; int error; int64_t playlist_entry_id; ... }.
type mpvEventEndFile struct {
	Reason          int32
	Error           int32
	PlaylistEntryID int64
}

// renderParam matches C struct mpv_render_param { enum mpv_render_param_type type; void *data; }.
type renderParam struct {
	Type int32
	_    int32
	Data uintptr
}

type apiFuncs struct {
	create           func() uintptr
	initialize       func(ctx uintptr) int32
	terminateDestroy func(ctx uintptr)
	setOptionString  func(ctx uintptr, name string, data string) int32
	command          func(ctx uintptr, args **byte) int32
	setProperty      func(ctx uintptr, name string, format int32, data unsafe.Pointer) int32
	getProperty      func(ctx uintptr, name string, format int32, data unsafe.Pointer) int32
	getPropertyStr   func(ctx uintptr, name string) uintptr
	free             func(data uintptr)
	errorString      func(err int32) string
	clientAPIVersion func() uint64
	waitEvent        func(ctx uintptr, timeout float64) uintptr

	renderCreate      func(res *uintptr, mpv uintptr, params *renderParam) int32
	renderSetUpdateCB func(ctx uintptr, cb uintptr, cbCtx uintptr)
	renderUpdate      func(ctx uintptr) uint64
	renderRender      func(ctx uintptr, params *renderParam) int32
	renderReportSwap  func(ctx uintptr)
	renderDestroy     func(ctx uintptr)
}

func resolveLibMPV() string {
	if env := os.Getenv("SCENA_LIBMPV_SO"); env != "" {
		if st, err := os.Stat(env); err == nil && !st.IsDir() {
			return env
		}
	}
	candidates := []string{
		"/usr/lib/libmpv.so.2",
		"/usr/lib/x86_64-linux-gnu/libmpv.so.2",
		"/usr/lib/aarch64-linux-gnu/libmpv.so.2",
		"/usr/lib64/libmpv.so.2",
	}
	for _, c := range candidates {
		if st, err := os.Stat(c); err == nil && !st.IsDir() {
			return c
		}
	}
	return "libmpv.so.2"
}

func openLibMPV() (*apiFuncs, uintptr, error) {
	path := resolveLibMPV()
	lib, err := purego.Dlopen(path, purego.RTLD_NOW|purego.RTLD_LOCAL)
	if err != nil {
		// Fallback explicit paths including aarch64-linux-gnu if dynamic linker cache omitted soname.
		for _, alt := range []string{
			"/usr/lib/libmpv.so.2",
			"/usr/lib/x86_64-linux-gnu/libmpv.so.2",
			"/usr/lib/aarch64-linux-gnu/libmpv.so.2",
			"/usr/lib64/libmpv.so.2",
		} {
			if lib, err = purego.Dlopen(alt, purego.RTLD_NOW|purego.RTLD_LOCAL); err == nil {
				break
			}
		}
	}
	if err != nil {
		return nil, 0, fmt.Errorf("dlopen libmpv.so.2: %w", err)
	}

	fn := &apiFuncs{}
	purego.RegisterLibFunc(&fn.create, lib, "mpv_create")
	purego.RegisterLibFunc(&fn.initialize, lib, "mpv_initialize")
	purego.RegisterLibFunc(&fn.terminateDestroy, lib, "mpv_terminate_destroy")
	purego.RegisterLibFunc(&fn.setOptionString, lib, "mpv_set_option_string")
	purego.RegisterLibFunc(&fn.command, lib, "mpv_command")
	purego.RegisterLibFunc(&fn.setProperty, lib, "mpv_set_property")
	purego.RegisterLibFunc(&fn.getProperty, lib, "mpv_get_property")
	purego.RegisterLibFunc(&fn.getPropertyStr, lib, "mpv_get_property_string")
	purego.RegisterLibFunc(&fn.free, lib, "mpv_free")
	purego.RegisterLibFunc(&fn.errorString, lib, "mpv_error_string")
	purego.RegisterLibFunc(&fn.clientAPIVersion, lib, "mpv_client_api_version")
	purego.RegisterLibFunc(&fn.waitEvent, lib, "mpv_wait_event")

	purego.RegisterLibFunc(&fn.renderCreate, lib, "mpv_render_context_create")
	purego.RegisterLibFunc(&fn.renderSetUpdateCB, lib, "mpv_render_context_set_update_callback")
	purego.RegisterLibFunc(&fn.renderUpdate, lib, "mpv_render_context_update")
	purego.RegisterLibFunc(&fn.renderRender, lib, "mpv_render_context_render")
	purego.RegisterLibFunc(&fn.renderReportSwap, lib, "mpv_render_context_report_swap")
	purego.RegisterLibFunc(&fn.renderDestroy, lib, "mpv_render_context_free")
	return fn, lib, nil
}

func cStringBytes(s string) []byte {
	b := make([]byte, len(s)+1)
	copy(b, s)
	return b
}

func goStringFromCPtr(ptr uintptr) string {
	if ptr == 0 {
		return ""
	}
	// nolint:unsafeptr // C string owned by libmpv until mpv_free.
	base := unsafe.Pointer(ptr)
	n := 0
	for {
		b := *(*byte)(unsafe.Add(base, n))
		if b == 0 || n > 1<<20 {
			break
		}
		n++
	}
	out := make([]byte, n)
	copy(out, unsafe.Slice((*byte)(base), n))
	return string(out)
}

func (fn *apiFuncs) execCommand(ctx uintptr, args ...string) error {
	if ctx == 0 {
		return errors.New("mpv handle closed")
	}
	bufs := make([][]byte, len(args))
	ptrs := make([]*byte, len(args)+1)
	for i, a := range args {
		bufs[i] = cStringBytes(a)
		ptrs[i] = &bufs[i][0]
	}
	rc := fn.command(ctx, &ptrs[0])
	runtime.KeepAlive(bufs)
	runtime.KeepAlive(ptrs)
	if rc < 0 {
		return fmt.Errorf("mpv command %v: %s (%d)", args, fn.errorString(rc), rc)
	}
	return nil
}
