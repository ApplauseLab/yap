//go:build darwin && cgo

package overlay

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Compile the production Cocoa implementation, not a copy of the rendering
// logic. The harness tracks NSImage destruction and never displays a window,
// captures audio, or installs a global input monitor.
func TestNativeWaveformImageOwnership(t *testing.T) {
	source, err := os.ReadFile("overlay_darwin.go")
	if err != nil {
		t.Fatal(err)
	}
	_, native, ok := strings.Cut(string(source), "/*")
	if !ok {
		t.Fatal("missing native implementation")
	}
	native, _, _ = strings.Cut(native, "*/")
	var lines []string
	for _, line := range strings.Split(native, "\n") {
		if !strings.HasPrefix(line, "#cgo") {
			lines = append(lines, line)
		}
	}
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "overlay_native.h"), []byte(strings.Join(lines, "\n")), 0600); err != nil {
		t.Fatal(err)
	}
	for _, build := range []struct {
		name      string
		flags     []string
		scenarios []string
	}{
		{"normal", nil, []string{"animation", "show-hide", "timed"}},
		// Initial show has a separate upstream waveform-index bug. Sanitize
		// animation with a valid history cursor without folding in that fix.
		{"sanitized", []string{"-g", "-fsanitize=address,undefined", "-fno-sanitize-recover=all"}, []string{"animation"}},
	} {
		t.Run(build.name, func(t *testing.T) {
			binary := filepath.Join(dir, "waveform-memory-"+build.name)
			args := append([]string{"-x", "objective-c", "-fblocks", "-I", dir}, build.flags...)
			args = append(args, "testdata/waveform_memory_darwin.m", "-framework", "Cocoa", "-framework", "QuartzCore", "-o", binary)
			if output, err := exec.Command("clang", args...).CombinedOutput(); err != nil {
				t.Fatalf("compile native ownership harness: %v\n%s", err, output)
			}
			for _, scenario := range build.scenarios {
				t.Run(scenario, func(t *testing.T) {
					ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
					defer cancel()
					cmd := exec.CommandContext(ctx, binary, scenario)
					cmd.Env = append(os.Environ(), "ASAN_OPTIONS=detect_leaks=0")
					output, err := cmd.CombinedOutput()
					if err != nil {
						t.Fatalf("native ownership regression: %v\n%s", err, output)
					}
					t.Logf("%s", output)
				})
			}
		})
	}
}
