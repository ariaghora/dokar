package dokar

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// EnvPaths captures the environment variables used by the Odin runtime
// (matching src/main.odin:Env_Paths).
type EnvPaths struct {
	DokarHome   string
	XDGDataHome string
	Home        string
	DokarBinDir string
	PathEnv     string
}

// CurrentEnv reads the current process environment.
func CurrentEnv() EnvPaths {
	return EnvPaths{
		DokarHome:   os.Getenv("DOKAR_HOME"),
		XDGDataHome: os.Getenv("XDG_DATA_HOME"),
		Home:        os.Getenv("HOME"),
		DokarBinDir: os.Getenv("DOKAR_BIN_DIR"),
		PathEnv:     os.Getenv("PATH"),
	}
}

func trimTrailingSlashes(p string) string {
	trimmed := strings.TrimRight(p, "/")
	if len(trimmed) == 0 && len(p) > 0 {
		return "/"
	}
	return trimmed
}

// ResolveDataDir resolves $DOKAR_HOME using the exact same precedence as
// src/main.odin:resolve_data_dir_from_env.
func ResolveDataDir(env EnvPaths) string {
	if env.DokarHome != "" {
		return trimTrailingSlashes(env.DokarHome)
	}
	if env.XDGDataHome != "" {
		return filepath.Join(trimTrailingSlashes(env.XDGDataHome), "dokar")
	}
	if env.Home != "" {
		return filepath.Join(trimTrailingSlashes(env.Home), ".local", "share", "dokar")
	}
	return ".cache"
}

// NeedsDokarHomeEnv reports whether child `dokar` processes need an explicit
// DOKAR_HOME=<dataDir> environment variable. When DOKAR_HOME is unset in env
// and dataDir matches the implicit default ($XDG_DATA_HOME/dokar or
// $HOME/.local/share/dokar), omitting DOKAR_HOME lets the bundled CLI prefer
// Dokar.app/Contents/Resources/guest/ over any stale files in ~/.local/share/dokar
// while still using the exact same dataDir for containers, logs, and OCI state.
func NeedsDokarHomeEnv(env EnvPaths, dataDir string) bool {
	clean := trimTrailingSlashes(dataDir)
	if clean == "" {
		return false
	}
	if env.DokarHome != "" {
		return true
	}
	implicitDefault := ResolveDataDir(EnvPaths{
		XDGDataHome: env.XDGDataHome,
		Home:        env.Home,
	})
	return clean != implicitDefault
}

// ResolveBinDir resolves the CLI installation directory (matching scripts/install.sh).
func ResolveBinDir(env EnvPaths) string {
	if env.DokarBinDir != "" {
		return trimTrailingSlashes(env.DokarBinDir)
	}
	if env.Home != "" {
		return filepath.Join(trimTrailingSlashes(env.Home), ".local", "bin")
	}
	return "/usr/local/bin"
}

// ContainersDir returns <dataDir>/run/containers.
func ContainersDir(dataDir string) string {
	return filepath.Join(dataDir, "run", "containers")
}

// LogsDir returns <dataDir>/run/logs.
func LogsDir(dataDir string) string {
	return filepath.Join(dataDir, "run", "logs")
}

// VolumesDir returns <dataDir>/volumes.
func VolumesDir(dataDir string) string {
	return filepath.Join(dataDir, "volumes")
}

// NetworksDir returns <dataDir>/networks.
func NetworksDir(dataDir string) string {
	return filepath.Join(dataDir, "networks")
}

// SnapshotsDir returns <dataDir>/snapshots.
func SnapshotsDir(dataDir string) string {
	return filepath.Join(dataDir, "snapshots")
}

// ExecDir returns <dataDir>/run/exec.
func ExecDir(dataDir string) string {
	return filepath.Join(dataDir, "run", "exec")
}

// ComposeDir returns <dataDir>/compose.
func ComposeDir(dataDir string) string {
	return filepath.Join(dataDir, "compose")
}

// ComposeProjectStatePath returns <dataDir>/compose/<project>/project.json.
func ComposeProjectStatePath(dataDir, project string) string {
	return filepath.Join(ComposeDir(dataDir), project, "project.json")
}

// HasComposeProjectState reports whether a daemonless Compose project metadata
// file exists on disk for project.
func HasComposeProjectState(dataDir, project string) bool {
	if dataDir == "" || strings.TrimSpace(project) == "" {
		return false
	}
	info, err := os.Stat(ComposeProjectStatePath(dataDir, project))
	return err == nil && !info.IsDir()
}

// OCIStoreDir returns <dataDir>/oci.
func OCIStoreDir(dataDir string) string {
	return filepath.Join(dataDir, "oci")
}

// BlobsDir returns <dataDir>/oci/blobs/sha256.
func BlobsDir(dataDir string) string {
	return filepath.Join(dataDir, "oci", "blobs", "sha256")
}

// RootfsDir returns <dataDir>/oci/rootfs.
func RootfsDir(dataDir string) string {
	return filepath.Join(dataDir, "oci", "rootfs")
}

// IndexPath returns <dataDir>/oci/index.dat.
func IndexPath(dataDir string) string {
	return filepath.Join(dataDir, "oci", "index.dat")
}

// BundledGuestDir returns the path to guest assets bundled inside Dokar.app/Contents/Resources/guest
// if running from a packaged .app bundle and that directory exists.
func BundledGuestDir() string {
	exe, err := os.Executable()
	if err != nil {
		return ""
	}
	resolved, err := filepath.EvalSymlinks(exe)
	if err == nil {
		exe = resolved
	}
	cand := filepath.Join(filepath.Dir(exe), "..", "Resources", "guest")
	if st, err := os.Stat(cand); err == nil && st.IsDir() {
		return filepath.Clean(cand)
	}
	return ""
}

// BundledBinaryPath returns the bundled CLI path inside Dokar.app/Contents/Helpers/dokar if present.
func BundledBinaryPath() string {
	exe, err := os.Executable()
	if err != nil {
		return ""
	}
	resolved, err := filepath.EvalSymlinks(exe)
	if err == nil {
		exe = resolved
	}
	cand := filepath.Clean(filepath.Join(filepath.Dir(exe), "..", "Helpers", "dokar"))
	if isExecutableFile(cand) {
		return cand
	}
	return ""
}

// ResolveBinary locates the dokar CLI binary, preferring:
//  1. Bundled CLI inside Dokar.app/Contents/Helpers/dokar
//  2. $DOKAR_BIN_DIR/dokar or ~/.local/bin/dokar
//  3. PATH lookup ("dokar")
func ResolveBinary(env EnvPaths) string {
	if bundled := BundledBinaryPath(); bundled != "" {
		return bundled
	}
	binCand := filepath.Join(ResolveBinDir(env), "dokar")
	if isExecutableFile(binCand) {
		return binCand
	}
	if p, err := exec.LookPath("dokar"); err == nil && isExecutableFile(p) {
		return p
	}
	return ""
}

func isExecutableFile(path string) bool {
	st, err := os.Stat(path)
	if err != nil || st.IsDir() {
		return false
	}
	return st.Mode().Perm()&0o111 != 0
}

// DirInPath reports whether target appears in PATH.
func DirInPath(target, pathEnv string) bool {
	if target == "" || pathEnv == "" {
		return false
	}
	cleanTarget := trimTrailingSlashes(target)
	realTarget, _ := filepath.EvalSymlinks(cleanTarget)
	for _, entry := range filepath.SplitList(pathEnv) {
		if entry == "" {
			continue
		}
		c := trimTrailingSlashes(entry)
		if c == cleanTarget {
			return true
		}
		if realTarget != "" {
			if rc, err := filepath.EvalSymlinks(c); err == nil && rc == realTarget {
				return true
			}
		}
	}
	return false
}

// CLILinkState describes whether ${BIN_DIR}/dokar is linked to the bundled CLI.
type CLILinkState int

const (
	CLILinkNotInstalled CLILinkState = iota
	CLILinkedToBundle
	CLILinkConflict
)

// ErrCLIConflict is returned when ${BIN_DIR}/dokar exists as a standalone binary
// or unrelated symlink and LinkBundledCLI was called without force.
var ErrCLIConflict = errors.New("existing dokar binary is not linked to Dokar.app")

func isBundledCLISymlinkTarget(target string) bool {
	parent := filepath.Base(filepath.Dir(target))
	return filepath.Base(target) == "dokar" && (parent == "Helpers" || parent == "MacOS")
}

// HasGuestAsset reports whether a guest asset exists in dataDir or bundledGuestDir.
func HasGuestAsset(dataDir, bundledGuestDir, name string) bool {
	return fileExists(filepath.Join(dataDir, name)) ||
		(bundledGuestDir != "" && fileExists(filepath.Join(bundledGuestDir, name)))
}

// EnvironmentStatus summarizes local CLI, guest assets, PATH, and shim setup.
type EnvironmentStatus struct {
	DataDir       string
	BinDir        string
	BinaryPath    string
	BundledBinary string
	BinaryBundled bool
	BinDirInPath  bool
	HasKernel     bool
	HasInitrd     bool
	BundledAssets bool
	CLILink       CLILinkState
	Shim          ShimCheck
}

// GuestRuntimeReady reports whether the required bundled/local guest runtime
// assets (Linux ARM64 kernel Image and initramfs.cpio) are present.
func (s EnvironmentStatus) GuestRuntimeReady() bool {
	return s.HasKernel && s.HasInitrd
}

// CheckCLILink inspects whether ${binDir}/dokar is linked to bundledBin.
func CheckCLILink(binDir, bundledBin string) CLILinkState {
	if bundledBin == "" {
		return CLILinkNotInstalled
	}
	dst := filepath.Join(trimTrailingSlashes(binDir), "dokar")
	fi, err := os.Lstat(dst)
	if err != nil {
		return CLILinkNotInstalled
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		target, err := os.Readlink(dst)
		if err == nil {
			if target == bundledBin {
				return CLILinkedToBundle
			}
			realDst, errDst := filepath.EvalSymlinks(dst)
			realBun, errBun := filepath.EvalSymlinks(bundledBin)
			if errDst == nil && errBun == nil && realDst == realBun {
				return CLILinkedToBundle
			}
			if isBundledCLISymlinkTarget(target) {
				// Stale symlink from a moved Dokar.app bundle: safe to re-link in 1 click.
				return CLILinkNotInstalled
			}
		}
	}
	return CLILinkConflict
}

// LinkBundledCLI symlinks ${binDir}/dokar -> bundledBin without clobbering an
// existing standalone dokar binary unless force is true.
func LinkBundledCLI(binDir, bundledBin string, force bool) error {
	if bundledBin == "" {
		return errors.New("no bundled dokar binary available")
	}
	cleanBinDir := trimTrailingSlashes(binDir)
	state := CheckCLILink(cleanBinDir, bundledBin)
	if state == CLILinkedToBundle {
		return nil
	}
	dst := filepath.Join(cleanBinDir, "dokar")
	if state == CLILinkConflict && !force {
		return errors.New(ErrCLIConflict.Error() + ": " + dst)
	}
	if err := os.MkdirAll(cleanBinDir, 0o755); err != nil {
		return err
	}
	tmp := filepath.Join(cleanBinDir, ".dokar.link.tmp")
	_ = os.Remove(tmp)
	if err := os.Symlink(bundledBin, tmp); err != nil {
		return err
	}
	return os.Rename(tmp, dst)
}

// CheckEnvironment inspects the host dokar installation without modifying anything.
func CheckEnvironment(env EnvPaths) EnvironmentStatus {
	return CheckEnvironmentWith(env, BundledBinaryPath(), BundledGuestDir())
}

// CheckEnvironmentWith is the testable core of CheckEnvironment.
func CheckEnvironmentWith(env EnvPaths, bundledBin, bundledGuestDir string) EnvironmentStatus {
	dataDir := ResolveDataDir(env)
	binDir := ResolveBinDir(env)
	binPath := bundledBin
	if binPath == "" {
		binPath = ResolveBinary(env)
	}

	return EnvironmentStatus{
		DataDir:       dataDir,
		BinDir:        binDir,
		BinaryPath:    binPath,
		BundledBinary: bundledBin,
		BinaryBundled: bundledBin != "" && binPath == bundledBin,
		BinDirInPath:  DirInPath(binDir, env.PathEnv),
		HasKernel:     HasGuestAsset(dataDir, bundledGuestDir, "Image"),
		HasInitrd:     HasGuestAsset(dataDir, bundledGuestDir, "initramfs.cpio"),
		BundledAssets: bundledGuestDir != "",
		CLILink:       CheckCLILink(binDir, bundledBin),
		Shim:          CheckDockerShim(binDir),
	}
}

func fileExists(p string) bool {
	st, err := os.Stat(p)
	return err == nil && !st.IsDir()
}
