package bootstrap

import (
	"bytes"
	"testing"

	"github.com/kernpilot/lok8s/internal/ui"
)

// The shared writer of the jobs (lockedWriter) has the style of the writer
// that it wraps: on a terminal a [warn] line keeps its colour, and a pipe
// or a buffer gets the same bytes as without the shared writer.
func TestLockedWriterKeepsTheStyle(t *testing.T) {
	t.Setenv("NO_COLOR", "")
	t.Run("a terminal", func(t *testing.T) {
		var buf bytes.Buffer
		w := &lockedWriter{w: ui.Styled(&buf, ui.Style{TTY: true, Color: true})}
		if got := ui.For(w); got != (ui.Style{TTY: true, Color: true}) {
			t.Fatalf("ui.For(lockedWriter) = %+v, want a terminal with colour", got)
		}
		ui.WarnTo(w, "bootstrap: %s: a line", "entry")
		if want := "\x1b[33m[warn]\x1b[0m bootstrap: entry: a line\n"; buf.String() != want {
			t.Errorf("a terminal got %q, want %q", buf.String(), want)
		}
	})
	t.Run("a pipe", func(t *testing.T) {
		var got, plain bytes.Buffer
		ui.WarnTo(&lockedWriter{w: &got}, "bootstrap: %s: a line", "entry")
		ui.WarnTo(&plain, "bootstrap: %s: a line", "entry")
		if want := "[warn] bootstrap: entry: a line\n"; got.String() != want || plain.String() != want {
			t.Errorf("a pipe got %q (and %q without the shared writer), want %q", got.String(), plain.String(), want)
		}
	})
}
