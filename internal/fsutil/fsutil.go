// Package fsutil holds the file-existence predicates the bash `[[ -f ]]`,
// `[[ -d ]]` and `[[ -e ]]` tests port to. Every package used to carry its
// own copy; the four flavours live here once so a port picks by name. It
// also holds the control-character test of a path that lo stacks.
package fsutil

import (
	"os"
	"regexp"
)

// controlChar matches a control character: U+0000 to U+001F and U+007F to
// U+009F (bash: the same class in a yq test()).
var controlChar = regexp.MustCompile(`[\x00-\x1f\x7f-\x9f]`)

// HasControlChar reports a path that holds a control character: a line
// break, a tab, DEL or a C1 control character. lo refuses such a path in the
// valueFiles of a chart (addons) and of a spec.bootstrap entry
// (bootstrapspec): the bash twins read the list one line per path.
func HasControlChar(path string) bool {
	return controlChar.MatchString(path)
}

// FileExists reports a path that exists and is not a directory — the
// `[[ -f ]]` approximation most ports use (a symlink resolves through Stat;
// a device or socket counts too).
func FileExists(path string) bool {
	info, err := os.Stat(path)
	return err == nil && !info.IsDir()
}

// IsRegular reports a path that exists and is a regular file (secrets and
// lint use the stricter test: a socket or device in a store is not a
// secret).
func IsRegular(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.Mode().IsRegular()
}

// DirExists reports a path that exists and is a directory (`[[ -d ]]`).
func DirExists(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.IsDir()
}

// Exists reports a path that exists at all (`[[ -e ]]`).
func Exists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

// IsExecutable reports a path that exists, is not a directory and has an
// execute bit set (`[[ -x ]]`, as `command -v` on a path resolves it).
func IsExecutable(path string) bool {
	info, err := os.Stat(path)
	return err == nil && !info.IsDir() && info.Mode()&0o111 != 0
}
