package kubeone

// hostkeyslock.go: the lock of the pin file. Each writer of host-keys.yaml
// holds it from its last read of the file to the rename of the new one:
// lo kubeone host-keys capture and forget here, and the inventory of lo
// provision and lo recover in the bash tree (kubeone::_host_keys_add,
// flock(1)). Both take flock(2) on the same file,
// clusters/<domain>/.host-keys.lock, so a Go lo and a bash lo exclude each
// other too. Without it two runs that pin two new hosts read the same
// file, and the second rename drops the pin of the first. The pattern is
// the one of internal/secrets/lock.go: a wait that runs out refuses the
// command.

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"syscall"
	"time"

	"github.com/kernpilot/lok8s/internal/clock"
)

const (
	// HostKeysLockFile is the lock of the pin file, beside it.
	HostKeysLockFile = ".host-keys.lock"
	// hostKeysLockWaitEnv sets how many seconds a writer waits for the
	// lock (default 60, 0: no wait). The bash reads the same name.
	hostKeysLockWaitEnv     = "LO_HOST_KEYS_LOCK_WAIT"
	defaultHostKeysLockWait = 60
)

var hostKeysLockWaitRe = regexp.MustCompile(`^[0-9]{1,6}$`)

// hostKeysLockSleep is the wait between two tries of the lock (the clock
// seam).
var hostKeysLockSleep clock.SleepFunc = clock.Sleep

// hostKeysLockWait is the wait for the lock: LO_HOST_KEYS_LOCK_WAIT
// seconds when it is a whole number (at most six digits, as in the bash),
// else 60 seconds.
func hostKeysLockWait() time.Duration {
	v := os.Getenv(hostKeysLockWaitEnv)
	n, err := strconv.Atoi(v)
	if !hostKeysLockWaitRe.MatchString(v) || err != nil {
		n = defaultHostKeysLockWait
	}
	return time.Duration(n) * time.Second
}

// lockHostKeys takes the lock of the pin file file (an exclusive flock(2)
// on .host-keys.lock beside it) and returns its release (lockFile).
func lockHostKeys(ctx context.Context, file string) (func(), error) {
	return lockFile(ctx, filepath.Join(filepath.Dir(file), HostKeysLockFile), file)
}

// lockFile takes the lock path of the file guarded (an exclusive flock(2)
// on path) and returns its release: the lock of the pin file
// (lockHostKeys) and the lock of the build of kubeone.yaml
// (Driver.buildManifest). The wait is LO_HOST_KEYS_LOCK_WAIT for both. A
// lock path that is not a regular file (a link, a directory, a FIFO, a socket or a
// device) is refused before the open; the open never follows a link,
// never waits on a FIFO and never truncates, and the opened file must be a
// regular file. A lock that another run holds past the wait, an open or a
// lock that fails, and a ctx that ends during the wait are errors; the
// error of an ended ctx is ctx.Err(). The lock trusts its directory, the
// domain directory of the project.
func lockFile(ctx context.Context, path, guarded string) (func(), error) {
	notRegular := fmt.Errorf("%s is not a regular file (a link, a directory, a FIFO, a socket or a device). Remove it, then run again", path)
	if fi, err := os.Lstat(path); err == nil && !fi.Mode().IsRegular() {
		return nil, notRegular
	} else if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, fmt.Errorf("cannot read %s: %w", path, err)
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0o644) // #nosec G302 G304 -- an empty lock file beside the pin file
	if errors.Is(err, syscall.ELOOP) || errors.Is(err, syscall.ENXIO) {
		return nil, notRegular
	}
	if err != nil {
		return nil, fmt.Errorf("cannot open the lock file %s. Make sure that your account can write to its directory, then run again: %w", path, err)
	}
	if fi, err := f.Stat(); err != nil || !fi.Mode().IsRegular() {
		_ = f.Close()
		return nil, notRegular
	}
	deadline := time.Now().Add(hostKeysLockWait())
	for {
		err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			return func() {
				_ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
				_ = f.Close()
			}, nil
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) {
			_ = f.Close()
			return nil, fmt.Errorf("cannot lock %s: %w", path, err)
		}
		if !time.Now().Before(deadline) {
			_ = f.Close()
			return nil, fmt.Errorf("another lo run holds %s, the lock of %s: when it ends, run again", path, guarded)
		}
		if err := hostKeysLockSleep(ctx, 200*time.Millisecond); err != nil {
			_ = f.Close()
			return nil, err
		}
	}
}
