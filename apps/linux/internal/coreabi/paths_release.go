//go:build !dev

package coreabi

import "testing"

// Release builds ignore SCENA_CORE_SO and CWD parent walks; go test uses testing.Testing().
func devOverridesAllowed() bool {
	return testing.Testing()
}
