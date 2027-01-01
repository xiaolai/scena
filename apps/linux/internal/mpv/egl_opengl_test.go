package mpv

import (
	"fmt"
	"math"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
	"unsafe"

	"codeberg.org/puregotk/purego"
)

const (
	eglDefaultDisplay          uintptr = 0
	eglNoDisplay               uintptr = 0
	eglNoContext               uintptr = 0
	eglNoSurface               uintptr = 0
	eglFalse                   int32   = 0
	eglNone                    int32   = 0x3038
	eglRedSize                 int32   = 0x3024
	eglGreenSize               int32   = 0x3023
	eglBlueSize                int32   = 0x3022
	eglAlphaSize               int32   = 0x3021
	eglSurfaceType             int32   = 0x3033
	eglPbufferBit              int32   = 0x0001
	eglRenderableType          int32   = 0x3040
	eglOpenGLBit               int32   = 0x0008
	eglOpenGLES2Bit            int32   = 0x0004
	eglOpenGLAPI               uint32  = 0x30A2
	eglOpenGLESAPI             uint32  = 0x30A0
	eglContextClientVersion    int32   = 0x3098
	eglWidth                   int32   = 0x3057
	eglHeight                  int32   = 0x3056
	eglExtensions              int32   = 0x3055
	eglPlatformDeviceEXT       uint32  = 0x313F
	eglPlatformSurfacelessMESA uint32  = 0x31DD

	glTexture2D          uint32 = 0x0DE1
	glTextureMinFilter   uint32 = 0x2801
	glTextureMagFilter   uint32 = 0x2800
	glLinear             int32  = 0x2601
	glColorAttachment0   uint32 = 0x8CE0
	glFramebufferStatus  uint32 = 0x8CD5
	glRGBA8Internal      int32  = 0x8058
)

type eglFuncs struct {
	getDisplay           func(nativeDisplay uintptr) uintptr
	initialize           func(dpy uintptr, major, minor *int32) int32
	terminate            func(dpy uintptr) int32
	bindAPI              func(api uint32) int32
	chooseConfig         func(dpy uintptr, attribs *int32, configs *uintptr, configSize int32, numConfig *int32) int32
	createPbufferSurface func(dpy uintptr, cfg uintptr, attribs *int32) uintptr
	createContext        func(dpy uintptr, cfg uintptr, share uintptr, attribs *int32) uintptr
	makeCurrent          func(dpy uintptr, draw, read, ctx uintptr) int32
	destroyContext       func(dpy uintptr, ctx uintptr) int32
	destroySurface       func(dpy uintptr, surf uintptr) int32
	getError             func() int32
	queryString          func(dpy uintptr, name int32) uintptr
	getProcAddress       func(name string) uintptr
}

func openEGLFuncs() (*eglFuncs, error) {
	lib, err := purego.Dlopen("libEGL.so.1", purego.RTLD_NOW|purego.RTLD_GLOBAL)
	if err != nil {
		return nil, fmt.Errorf("dlopen libEGL.so.1: %w", err)
	}
	f := &eglFuncs{}
	purego.RegisterLibFunc(&f.getDisplay, lib, "eglGetDisplay")
	purego.RegisterLibFunc(&f.initialize, lib, "eglInitialize")
	purego.RegisterLibFunc(&f.terminate, lib, "eglTerminate")
	purego.RegisterLibFunc(&f.bindAPI, lib, "eglBindAPI")
	purego.RegisterLibFunc(&f.chooseConfig, lib, "eglChooseConfig")
	purego.RegisterLibFunc(&f.createPbufferSurface, lib, "eglCreatePbufferSurface")
	purego.RegisterLibFunc(&f.createContext, lib, "eglCreateContext")
	purego.RegisterLibFunc(&f.makeCurrent, lib, "eglMakeCurrent")
	purego.RegisterLibFunc(&f.destroyContext, lib, "eglDestroyContext")
	purego.RegisterLibFunc(&f.destroySurface, lib, "eglDestroySurface")
	purego.RegisterLibFunc(&f.getError, lib, "eglGetError")
	purego.RegisterLibFunc(&f.queryString, lib, "eglQueryString")
	purego.RegisterLibFunc(&f.getProcAddress, lib, "eglGetProcAddress")
	return f, nil
}

func createHeadlessEGLDisplay(egl *eglFuncs) (dpy uintptr, strategy string, attempts []string) {
	if sym := egl.getProcAddress("eglQueryDevicesEXT"); sym != 0 {
		if platSym := egl.getProcAddress("eglGetPlatformDisplayEXT"); platSym != 0 {
			var queryDevices func(maxDevices int32, devices *uintptr, numDevices *int32) int32
			var getPlatDpy func(platform uint32, native uintptr, attribs *int32) uintptr
			purego.RegisterFunc(&queryDevices, sym)
			purego.RegisterFunc(&getPlatDpy, platSym)
			var devs [8]uintptr
			var n int32
			if queryDevices(int32(len(devs)), &devs[0], &n) != eglFalse && n > 0 {
				for i := int32(0); i < n; i++ {
					cand := getPlatDpy(eglPlatformDeviceEXT, devs[i], nil)
					if cand == eglNoDisplay {
						attempts = append(attempts, fmt.Sprintf("device[%d]: eglGetPlatformDisplayEXT=NO_DISPLAY err=0x%x", i, egl.getError()))
						continue
					}
					var maj, min int32
					if egl.initialize(cand, &maj, &min) != eglFalse {
						return cand, fmt.Sprintf("EGL_PLATFORM_DEVICE_EXT[%d] (EGL %d.%d)", i, maj, min), attempts
					}
					attempts = append(attempts, fmt.Sprintf("device[%d]: eglInitialize failed err=0x%x", i, egl.getError()))
				}
			} else {
				attempts = append(attempts, fmt.Sprintf("eglQueryDevicesEXT returned n=%d err=0x%x", n, egl.getError()))
			}
			if surfDpy := getPlatDpy(eglPlatformSurfacelessMESA, eglDefaultDisplay, nil); surfDpy != eglNoDisplay {
				var maj, min int32
				if egl.initialize(surfDpy, &maj, &min) != eglFalse {
					return surfDpy, fmt.Sprintf("EGL_PLATFORM_SURFACELESS_MESA (EGL %d.%d)", maj, min), attempts
				}
				attempts = append(attempts, fmt.Sprintf("surfaceless: eglInitialize failed err=0x%x", egl.getError()))
			} else {
				attempts = append(attempts, fmt.Sprintf("surfaceless: eglGetPlatformDisplayEXT=NO_DISPLAY err=0x%x", egl.getError()))
			}
		}
	}
	if defDpy := egl.getDisplay(eglDefaultDisplay); defDpy != eglNoDisplay {
		var maj, min int32
		if egl.initialize(defDpy, &maj, &min) != eglFalse {
			return defDpy, fmt.Sprintf("EGL_DEFAULT_DISPLAY (EGL %d.%d)", maj, min), attempts
		}
		attempts = append(attempts, fmt.Sprintf("default_display: eglInitialize failed err=0x%x", egl.getError()))
	} else {
		attempts = append(attempts, fmt.Sprintf("default_display: eglGetDisplay=NO_DISPLAY err=0x%x", egl.getError()))
	}
	return eglNoDisplay, "", attempts
}

func makeHeadlessEGLContext(egl *eglFuncs, dpy uintptr, width, height int32) (ctx, surf uintptr, isES bool, errMsg string) {
	exts := goStringFromCPtr(egl.queryString(dpy, eglExtensions))
	hasSurfaceless := strings.Contains(exts, "EGL_KHR_surfaceless_context")

	type apiTry struct {
		name       string
		api        uint32
		renderable int32
		ctxAttribs []int32
		es         bool
	}
	tries := []apiTry{
		{name: "desktop_gl", api: eglOpenGLAPI, renderable: eglOpenGLBit, ctxAttribs: []int32{eglNone}, es: false},
		{name: "gles2", api: eglOpenGLESAPI, renderable: eglOpenGLES2Bit, ctxAttribs: []int32{eglContextClientVersion, 2, eglNone}, es: true},
	}

	var errs []string
	for _, tr := range tries {
		if egl.bindAPI(tr.api) == eglFalse {
			errs = append(errs, fmt.Sprintf("%s: eglBindAPI err=0x%x", tr.name, egl.getError()))
			continue
		}
		// Try pbuffer first, then surfaceless config.
		for _, usePbuffer := range []bool{true, false} {
			if !usePbuffer && !hasSurfaceless {
				continue
			}
			cfgAttribs := []int32{
				eglRedSize, 8,
				eglGreenSize, 8,
				eglBlueSize, 8,
				eglAlphaSize, 8,
				eglRenderableType, tr.renderable,
			}
			if usePbuffer {
				cfgAttribs = append(cfgAttribs, eglSurfaceType, eglPbufferBit)
			}
			cfgAttribs = append(cfgAttribs, eglNone)
			var cfg uintptr
			var numCfg int32
			if egl.chooseConfig(dpy, &cfgAttribs[0], &cfg, 1, &numCfg) == eglFalse || numCfg < 1 {
				errs = append(errs, fmt.Sprintf("%s(pbuf=%v): eglChooseConfig num=%d err=0x%x", tr.name, usePbuffer, numCfg, egl.getError()))
				continue
			}
			c := egl.createContext(dpy, cfg, eglNoContext, &tr.ctxAttribs[0])
			if c == eglNoContext {
				errs = append(errs, fmt.Sprintf("%s(pbuf=%v): eglCreateContext err=0x%x", tr.name, usePbuffer, egl.getError()))
				continue
			}
			s := eglNoSurface
			if usePbuffer {
				pbufAttribs := []int32{eglWidth, width, eglHeight, height, eglNone}
				s = egl.createPbufferSurface(dpy, cfg, &pbufAttribs[0])
				if s == eglNoSurface {
					errs = append(errs, fmt.Sprintf("%s(pbuf=true): eglCreatePbufferSurface err=0x%x", tr.name, egl.getError()))
					egl.destroyContext(dpy, c)
					continue
				}
			}
			if egl.makeCurrent(dpy, s, s, c) == eglFalse {
				errs = append(errs, fmt.Sprintf("%s(pbuf=%v): eglMakeCurrent err=0x%x", tr.name, usePbuffer, egl.getError()))
				if s != eglNoSurface {
					egl.destroySurface(dpy, s)
				}
				egl.destroyContext(dpy, c)
				continue
			}
			return c, s, tr.es, ""
		}
	}
	return eglNoContext, eglNoSurface, false, strings.Join(errs, "; ")
}

func TestLibMPVHeadlessEGLOpenGLRenderColorBars(t *testing.T) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	if _, err := exec.LookPath("ffmpeg"); err != nil {
		t.Skip("ffmpeg unavailable")
	}
	egl, err := openEGLFuncs()
	if err != nil {
		t.Skipf("headless EGL unavailable: %v", err)
	}

	const w, h = 320, 180
	dpy, strategy, dpyAttempts := createHeadlessEGLDisplay(egl)
	if dpy == eglNoDisplay {
		t.Skipf("headless EGL display unavailable: %s", strings.Join(dpyAttempts, "; "))
	}
	defer egl.terminate(dpy)

	ctx, surf, isES, ctxErr := makeHeadlessEGLContext(egl, dpy, w, h)
	if ctx == eglNoContext {
		t.Skipf("headless EGL context unavailable on %s (attempts=%s): %s", strategy, strings.Join(dpyAttempts, "; "), ctxErr)
	}
	defer func() {
		egl.makeCurrent(dpy, eglNoSurface, eglNoSurface, eglNoContext)
		if surf != eglNoSurface {
			egl.destroySurface(dpy, surf)
		}
		egl.destroyContext(dpy, ctx)
	}()

	SetGLAPIPreference(isES)
	if err := loadGLLoader(); err != nil {
		t.Fatalf("loadGLLoader failed after EGL context succeeded: %v", err)
	}

	// Resolve FBO & texture entrypoints from the active EGL/GL stack.
	var (
		genFBO    func(n int32, ids *uint32)
		bindFBO   func(target, fb uint32)
		delFBO    func(n int32, ids *uint32)
		genTex    func(n int32, ids *uint32)
		bindTex   func(target, tex uint32)
		delTex    func(n int32, ids *uint32)
		texParamI func(target, pname uint32, param int32)
		texImg2D  func(target uint32, level, internalFormat, width, height, border int32, format, typ uint32, pixels unsafe.Pointer)
		fbTex2D   func(target, attachment, textarget, tex uint32, level int32)
		checkFBO  func(target uint32) uint32
	)
	bindSym := func(name string, dst any) {
		sym := resolveGLProc(name)
		if sym == 0 {
			t.Fatalf("missing required GL symbol %q under %s (isES=%v)", name, strategy, isES)
		}
		purego.RegisterFunc(dst, sym)
	}
	bindSym("glGenFramebuffers", &genFBO)
	bindSym("glBindFramebuffer", &bindFBO)
	bindSym("glDeleteFramebuffers", &delFBO)
	bindSym("glGenTextures", &genTex)
	bindSym("glBindTexture", &bindTex)
	bindSym("glDeleteTextures", &delTex)
	bindSym("glTexParameteri", &texParamI)
	bindSym("glTexImage2D", &texImg2D)
	bindSym("glFramebufferTexture2D", &fbTex2D)
	bindSym("glCheckFramebufferStatus", &checkFBO)

	var tex, fbo uint32
	genTex(1, &tex)
	defer delTex(1, &tex)
	bindTex(glTexture2D, tex)
	texParamI(glTexture2D, glTextureMinFilter, glLinear)
	texParamI(glTexture2D, glTextureMagFilter, glLinear)
	internalFmt := glRGBA8Internal
	if isES {
		internalFmt = int32(glRGBA)
	}
	texImg2D(glTexture2D, 0, internalFmt, w, h, 0, glRGBA, glUnsignedByte, nil)

	genFBO(1, &fbo)
	defer delFBO(1, &fbo)
	bindFBO(glFramebuffer, fbo)
	fbTex2D(glFramebuffer, glColorAttachment0, glTexture2D, tex, 0)
	if status := checkFBO(glFramebuffer); status != glFramebufferStatus {
		t.Fatalf("FBO incomplete under %s: status=0x%x", strategy, status)
	}

	sample := filepath.Join(t.TempDir(), "bars.mp4")
	cmd := exec.Command("ffmpeg", "-y",
		"-f", "lavfi", "-i", fmt.Sprintf("smptebars=duration=2:size=%dx%d:rate=15", w, h),
		"-pix_fmt", "yuv420p", "-c:v", "libx264", "-preset", "ultrafast",
		sample,
	)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("ffmpeg smptebars failed: %v\n%s", err, string(out))
	}

	p, err := NewCore(w, h)
	if err != nil {
		t.Fatalf("NewCore: %v", err)
	}
	defer func() {
		p.DestroyRenderContext()
		p.Close()
	}()
	if err := p.InitGL(); err != nil {
		t.Fatalf("InitGL failed under %s (isES=%v): %v", strategy, isES, err)
	}
	vendor, renderer, version := p.GLInfo()
	if err := p.Load(sample); err != nil {
		t.Fatalf("Load: %v", err)
	}
	p.SetMute(true)
	p.SetLoop(true)

	var nonBlack int
	var variance float64
	var okRead bool
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		bindFBO(glFramebuffer, fbo)
		p.RenderGL(int32(fbo), w, h)
		if p.FramesRendered() > 0 {
			rgba, stride, ok := ReadGLFrameRGBA(w, h)
			if ok && stride == w*4 && len(rgba) == w*h*4 {
				okRead = true
				nonBlack, variance = measureRGBVariance(rgba)
				if nonBlack > 1000 && variance > 100.0 {
					break
				}
			}
		}
		time.Sleep(40 * time.Millisecond)
	}
	t.Logf("EGL strategy=%s isES=%v vendor=%q renderer=%q version=%q frames=%d nonBlack=%d variance=%.2f",
		strategy, isES, vendor, renderer, version, p.FramesRendered(), nonBlack, variance)
	if !okRead || nonBlack <= 1000 || variance <= 100.0 {
		t.Fatalf("expected non-black OpenGL color-bar pixels with variance > 100, got okRead=%v nonBlack=%d variance=%.2f",
			okRead, nonBlack, variance)
	}
}

func measureRGBVariance(rgba []byte) (nonBlack int, variance float64) {
	n := len(rgba) / 4
	if n == 0 {
		return 0, 0
	}
	var sum, sumSq float64
	for i := 0; i < len(rgba); i += 4 {
		r, g, b := float64(rgba[i]), float64(rgba[i+1]), float64(rgba[i+2])
		if rgba[i] != 0 || rgba[i+1] != 0 || rgba[i+2] != 0 {
			nonBlack++
		}
		lum := 0.2126*r + 0.7152*g + 0.0722*b
		sum += lum
		sumSq += lum * lum
	}
	mean := sum / float64(n)
	v := sumSq/float64(n) - mean*mean
	if v < 0 || math.IsNaN(v) {
		return nonBlack, 0
	}
	return nonBlack, v
}

func TestClassifyHDRColorParams(t *testing.T) {
	if !ClassifyHDRColorParams("bt.709", "pq") {
		t.Fatal("expected PQ classified as HDR")
	}
	if !ClassifyHDRColorParams("bt.709", "hlg") {
		t.Fatal("expected HLG classified as HDR")
	}
	if !ClassifyHDRColorParams("bt.2020", "bt.1886") {
		t.Fatal("expected bt.2020 classified as HDR")
	}
	if ClassifyHDRColorParams("bt.709", "bt.1886") {
		t.Fatal("expected bt.709/bt.1886 SDR")
	}
}
