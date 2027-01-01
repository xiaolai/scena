//go:build !dev

package extplugin

import "testing"

// Release builds ignore SCENA_YTDLP_PLUGIN and CWD parent walks; go test uses testing.Testing().
func devOverridesAllowed() bool {
	return testing.Testing()
}
