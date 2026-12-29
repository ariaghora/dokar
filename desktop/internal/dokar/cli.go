package dokar

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Client invokes the real dokar CLI binary for container and image lifecycle mutations.
type Client struct {
	mu      sync.RWMutex
	Binary  string
	DataDir string
}

// SetBinary updates the resolved CLI binary path safely across concurrent callers.
func (c *Client) SetBinary(path string) {
	c.mu.Lock()
	c.Binary = path
	c.mu.Unlock()
}

// GetBinary returns the configured CLI binary path safely across concurrent callers.
func (c *Client) GetBinary() string {
	c.mu.RLock()
	bin := c.Binary
	c.mu.RUnlock()
	return bin
}

// NewClient creates a CLI client using resolved environment defaults.
func NewClient(env EnvPaths) *Client {
	return &Client{
		Binary:  ResolveBinary(env),
		DataDir: ResolveDataDir(env),
	}
}

func (c *Client) ensureBinary() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.Binary == "" {
		c.Binary = ResolveBinary(CurrentEnv())
	}
	if c.Binary == "" {
		return errors.New("dokar binary not found (install via scripts/install.sh or check Settings)")
	}
	return nil
}

func (c *Client) command(ctx context.Context, args ...string) *exec.Cmd {
	c.mu.RLock()
	bin := c.Binary
	dataDir := c.DataDir
	c.mu.RUnlock()
	cmd := exec.CommandContext(ctx, bin, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		if cmd.Process == nil {
			return nil
		}
		// Terminate the entire process group cleanly on cancellation.
		return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
	}
	cmd.WaitDelay = 2 * time.Second
	env := os.Environ()
	if NeedsDokarHomeEnv(CurrentEnv(), dataDir) {
		env = append(env, "DOKAR_HOME="+dataDir)
	}
	cmd.Env = env
	return cmd
}

func (c *Client) runSimple(ctx context.Context, args ...string) (string, error) {
	if err := c.ensureBinary(); err != nil {
		return "", err
	}
	var stdout, stderr bytes.Buffer
	cmd := c.command(ctx, args...)
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = strings.TrimSpace(stdout.String())
		}
		if msg == "" {
			msg = err.Error()
		}
		return "", errors.New(msg)
	}
	return strings.TrimSpace(stdout.String()), nil
}

// RunDetached starts a detached container and returns its container ID.
func (c *Client) RunDetached(ctx context.Context, spec RunSpec) (string, error) {
	if err := ValidateRunSpec(spec); err != nil {
		return "", err
	}
	spec.Detached = true
	args := BuildRunArgs(spec)
	out, err := c.runSimple(ctx, args...)
	if err != nil {
		return "", err
	}
	lines := strings.Split(strings.TrimSpace(out), "\n")
	if len(lines) == 0 {
		return "", nil
	}
	return strings.TrimSpace(lines[len(lines)-1]), nil
}

// RunDetachedWithProgress starts a detached container with structured NDJSON
// progress streaming on stderr while keeping stdout strictly clean for the
// returned container ID.
func (c *Client) RunDetachedWithProgress(ctx context.Context, spec RunSpec, onEvent func(PullEvent)) (string, error) {
	if err := ValidateRunSpec(spec); err != nil {
		return "", err
	}
	if err := c.ensureBinary(); err != nil {
		return "", err
	}
	spec.Detached = true
	baseArgs := BuildRunArgs(spec)
	// Insert --progress=json immediately after "run" so flags precede image/command.
	args := make([]string, 0, len(baseArgs)+1)
	if len(baseArgs) > 0 {
		args = append(args, baseArgs[0], "--progress=json")
		args = append(args, baseArgs[1:]...)
	} else {
		args = append(args, "run", "--progress=json", "-d")
	}

	cmd := c.command(ctx, args...)
	cmd.Env = append(cmd.Env, "DOKAR_PROGRESS=json")
	var stdout bytes.Buffer
	cmd.Stdout = &stdout
	stderrPipe, err := cmd.StderrPipe()
	if err != nil {
		return "", err
	}
	if err := cmd.Start(); err != nil {
		return "", err
	}

	var errLines []string
	sc := bufio.NewScanner(stderrPipe)
	sc.Buffer(make([]byte, 0, 64*1024), 512*1024)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		if ev, ok := ParsePullEventLine(line); ok {
			if onEvent != nil {
				onEvent(ev)
			}
			continue
		}
		errLines = append(errLines, line)
		if len(errLines) > 8 {
			errLines = errLines[len(errLines)-8:]
		}
	}

	waitErr := cmd.Wait()
	if waitErr != nil {
		if ctx.Err() != nil {
			return "", ctx.Err()
		}
		if len(errLines) > 0 {
			return "", errors.New(strings.Join(errLines, " "))
		}
		return "", waitErr
	}

	lines := strings.Split(strings.TrimSpace(stdout.String()), "\n")
	if len(lines) == 0 {
		return "", nil
	}
	return strings.TrimSpace(lines[len(lines)-1]), nil
}

// Stop gracefully stops a running container (`dokar stop <id>`).
func (c *Client) Stop(ctx context.Context, target string) error {
	target, err := ValidateCLIArg("container target", target)
	if err != nil {
		return err
	}
	_, err = c.runSimple(ctx, "stop", target)
	return err
}

// Kill forcefully kills a running container (`dokar kill <id>`).
func (c *Client) Kill(ctx context.Context, target string) error {
	target, err := ValidateCLIArg("container target", target)
	if err != nil {
		return err
	}
	_, err = c.runSimple(ctx, "kill", target)
	return err
}

// Remove deletes a container (`dokar rm [-f] <id>`).
func (c *Client) Remove(ctx context.Context, target string, force bool) error {
	target, err := ValidateCLIArg("container target", target)
	if err != nil {
		return err
	}
	if force {
		_, err = c.runSimple(ctx, "rm", "-f", target)
		return err
	}
	_, err = c.runSimple(ctx, "rm", target)
	return err
}

// Start starts a stopped container in place (`dokar start <id>`), preserving its
// container ID, name, APFS CoW rootfs, mounts, and appended logs.
func (c *Client) Start(ctx context.Context, target string) error {
	target, err := ValidateCLIArg("container target", target)
	if err != nil {
		return err
	}
	_, err = c.runSimple(ctx, "start", target)
	return err
}

// Restart restarts a container in place (`dokar restart <id>`), preserving its
// container ID, name, APFS CoW rootfs, mounts, and appended logs.
func (c *Client) Restart(ctx context.Context, target string) error {
	target, err := ValidateCLIArg("container target", target)
	if err != nil {
		return err
	}
	_, err = c.runSimple(ctx, "restart", target)
	return err
}

// ComposeStart starts existing stopped containers belonging to a Compose project (`dokar compose -p <project> start`).
func (c *Client) ComposeStart(ctx context.Context, project string) error {
	project, err := ValidateCLIArg("compose project name", project)
	if err != nil {
		return err
	}
	_, err = c.runSimple(ctx, "compose", "-p", project, "start")
	return err
}

// ComposeStop stops running containers belonging to a Compose project (`dokar compose -p <project> stop`).
func (c *Client) ComposeStop(ctx context.Context, project string) error {
	project, err := ValidateCLIArg("compose project name", project)
	if err != nil {
		return err
	}
	_, err = c.runSimple(ctx, "compose", "-p", project, "stop")
	return err
}

// ComposeRestart restarts containers belonging to a Compose project (`dokar compose -p <project> restart`).
func (c *Client) ComposeRestart(ctx context.Context, project string) error {
	project, err := ValidateCLIArg("compose project name", project)
	if err != nil {
		return err
	}
	_, err = c.runSimple(ctx, "compose", "-p", project, "restart")
	return err
}

// RemoveImage deletes a cached OCI image (`dokar rmi <ref>`).
func (c *Client) RemoveImage(ctx context.Context, ref string) error {
	return c.RemoveImageWithForce(ctx, ref, false)
}

// RemoveImageWithForce deletes a cached OCI image (`dokar rmi [-f] <ref>`).
func (c *Client) RemoveImageWithForce(ctx context.Context, ref string, force bool) error {
	ref, err := ValidateCLIArg("image reference", ref)
	if err != nil {
		return err
	}
	if force {
		_, err = c.runSimple(ctx, "rmi", "-f", ref)
		return err
	}
	_, err = c.runSimple(ctx, "rmi", ref)
	return err
}

// PruneBuildCache removes build step cache metadata and persistent cache mounts (`dokar builder prune -a -f`).
func (c *Client) PruneBuildCache(ctx context.Context) (string, error) {
	return c.runSimple(ctx, "builder", "prune", "-a", "-f")
}

// PruneVolumes removes unused local named volumes (`dokar volume prune -f`).
func (c *Client) PruneVolumes(ctx context.Context) (string, error) {
	return c.runSimple(ctx, "volume", "prune", "-f")
}

// PruneImages removes dangling OCI images and orphaned image cache artifacts (`dokar image prune -f`).
func (c *Client) PruneImages(ctx context.Context) (string, error) {
	return c.runSimple(ctx, "image", "prune", "-f")
}

// PruneContainers removes stopped containers and their saved state/logs (`dokar container prune -f`).
func (c *Client) PruneContainers(ctx context.Context) (string, error) {
	return c.runSimple(ctx, "container", "prune", "-f")
}

// PruneSystem removes stopped containers, unused image artifacts, and build cache while preserving named volumes (`dokar system prune -f`).
func (c *Client) PruneSystem(ctx context.Context) (string, error) {
	return c.runSimple(ctx, "system", "prune", "-f")
}

// PruneUnusedImages removes all cached OCI images not referenced by any container.
func (c *Client) PruneUnusedImages(ctx context.Context, summary ImageStoreSummary) (removed int, err error) {
	for _, img := range summary.Images {
		if len(img.UsedBy) > 0 {
			continue
		}
		if rerr := c.RemoveImage(ctx, img.CanonicalRef); rerr != nil {
			return removed, rerr
		}
		removed++
	}
	return removed, nil
}

// BuildPullArgs validates and builds the argv slice (excluding argv[0] "dokar")
// for `dokar pull [--progress=json] [--platform <value>] <ref>`.
func BuildPullArgs(ref, platform string, jsonProgress bool) ([]string, error) {
	validRef, err := ValidateCLIArg("image reference", ref)
	if err != nil {
		return nil, err
	}
	validPlatform, err := validateOptionalCLIArg("platform", platform)
	if err != nil {
		return nil, err
	}
	args := []string{"pull"}
	if jsonProgress {
		args = append(args, "--progress=json")
	}
	if validPlatform != "" {
		args = append(args, "--platform", validPlatform)
	}
	args = append(args, validRef)
	return args, nil
}

// Pull streams `dokar pull <ref>` progress lines to onLine.
func (c *Client) Pull(ctx context.Context, ref string, onLine func(string)) error {
	return c.PullImage(ctx, ref, "", onLine)
}

// PullImage streams `dokar pull [--platform <platform>] <ref>` progress lines to onLine.
func (c *Client) PullImage(ctx context.Context, ref, platform string, onLine func(string)) error {
	args, err := BuildPullArgs(ref, platform, false)
	if err != nil {
		return err
	}
	if err := c.ensureBinary(); err != nil {
		return err
	}
	cmd := c.command(ctx, args...)
	pr, pw := io.Pipe()
	cmd.Stdout = pw
	cmd.Stderr = pw
	if err := cmd.Start(); err != nil {
		_ = pr.Close()
		_ = pw.Close()
		return err
	}
	var lastLines []string
	done := make(chan struct{})
	go func() {
		defer close(done)
		sc := bufio.NewScanner(pr)
		sc.Buffer(make([]byte, 0, 64*1024), 512*1024)
		for sc.Scan() {
			line := strings.TrimSpace(sc.Text())
			if line == "" {
				continue
			}
			lastLines = append(lastLines, line)
			if len(lastLines) > 8 {
				lastLines = lastLines[len(lastLines)-8:]
			}
			if onLine != nil {
				onLine(line)
			}
		}
	}()
	waitErr := cmd.Wait()
	_ = pw.Close()
	<-done
	_ = pr.Close()
	if waitErr != nil {
		if len(lastLines) > 0 {
			return errors.New(lastLines[len(lastLines)-1])
		}
		return waitErr
	}
	return nil
}

// PullJSON invokes `dokar pull --progress=json <ref>` and streams structured
// NDJSON progress events from stdout to onEvent while capturing stderr errors.
func (c *Client) PullJSON(ctx context.Context, ref string, onEvent func(PullEvent)) error {
	return c.PullJSONWithPlatform(ctx, ref, "", onEvent)
}

// PullJSONWithPlatform invokes `dokar pull --progress=json [--platform <platform>] <ref>`
// and streams structured NDJSON progress events from stdout to onEvent while capturing stderr errors.
func (c *Client) PullJSONWithPlatform(ctx context.Context, ref, platform string, onEvent func(PullEvent)) error {
	args, err := BuildPullArgs(ref, platform, true)
	if err != nil {
		return err
	}
	if err := c.ensureBinary(); err != nil {
		return err
	}
	cmd := c.command(ctx, args...)
	cmd.Env = append(cmd.Env, "DOKAR_PROGRESS=json")

	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr

	if err := cmd.Start(); err != nil {
		return err
	}

	var nonJSONLines []string
	sc := bufio.NewScanner(stdoutPipe)
	sc.Buffer(make([]byte, 0, 64*1024), 512*1024)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		if ev, ok := ParsePullEventLine(line); ok {
			if onEvent != nil {
				onEvent(ev)
			}
			continue
		}
		nonJSONLines = append(nonJSONLines, line)
		if len(nonJSONLines) > 6 {
			nonJSONLines = nonJSONLines[len(nonJSONLines)-6:]
		}
	}

	waitErr := cmd.Wait()
	if waitErr != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		msg := strings.TrimSpace(stderr.String())
		if msg == "" && len(nonJSONLines) > 0 {
			msg = nonJSONLines[len(nonJSONLines)-1]
		}
		if msg == "" {
			msg = waitErr.Error()
		}
		return errors.New(msg)
	}
	return nil
}

// ExecShellCommand returns the human-readable shell command to attach to a container.
func ExecShellCommand(containerRef string) string {
	return "dokar exec -it -- " + ShellQuote(containerRef) + " /bin/sh"
}

const (
	itermOpenScript = `on run argv
	tell application "iTerm"
		activate
		create window with default profile command (item 1 of argv)
	end tell
end run`

	terminalOpenScript = `on run argv
	tell application "Terminal"
		activate
		do script (item 1 of argv)
	end tell
end run`
)

// verifiedTerminalBundleBinary checks standard macOS application bundle locations
// (/Applications and ~/Applications) for an executable without relying on PATH.
func verifiedTerminalBundleBinary(appBundle, relExec string, env EnvPaths, isExec func(string) bool) string {
	candidates := []string{
		filepath.Join("/Applications", appBundle, "Contents", "MacOS", relExec),
	}
	if home := trimTrailingSlashes(env.Home); home != "" && filepath.IsAbs(home) {
		candidates = append(candidates, filepath.Join(home, "Applications", appBundle, "Contents", "MacOS", relExec))
	}
	for _, cand := range candidates {
		if isExec(cand) {
			return cand
		}
	}
	return ""
}

func buildExternalTerminalCommandWith(terminalApp, binPath, containerRef, dataDir string, env EnvPaths, isExec func(string) bool) (string, []string, error) {
	if binPath == "" {
		return "", nil, errors.New("dokar binary not found")
	}
	if strings.ContainsAny(binPath, "\x00\r\n") {
		return "", nil, errors.New("invalid dokar binary path: must not contain NUL, CR, or LF characters")
	}
	if strings.ContainsAny(dataDir, "\x00\r\n") {
		return "", nil, errors.New("invalid data directory: must not contain NUL, CR, or LF characters")
	}
	validRef, err := ValidateCLIArg("container reference", containerRef)
	if err != nil {
		return "", nil, err
	}

	shellLine := ""
	if dataDir != "" {
		shellLine = "DOKAR_HOME=" + ShellQuote(dataDir) + " "
	}
	shellLine += ShellQuote(binPath) + " exec -it -- " + ShellQuote(validRef) + " /bin/sh"

	switch terminalApp {
	case "Ghostty":
		if gpath := verifiedTerminalBundleBinary("Ghostty.app", "ghostty", env, isExec); gpath != "" {
			return gpath, []string{"-e", "/bin/sh", "-c", shellLine}, nil
		}
		return "/usr/bin/open", []string{"-na", "Ghostty", "--args", "-e", "/bin/sh", "-c", shellLine}, nil

	case "WezTerm":
		if wpath := verifiedTerminalBundleBinary("WezTerm.app", "wezterm", env, isExec); wpath != "" {
			return wpath, []string{"start", "--", "/bin/sh", "-c", shellLine}, nil
		}
		return "/usr/bin/open", []string{"-na", "WezTerm", "--args", "start", "--", "/bin/sh", "-c", shellLine}, nil

	case "iTerm2":
		return "/usr/bin/osascript", []string{"-e", itermOpenScript, "--", "/bin/sh -c " + ShellQuote(shellLine)}, nil

	default:
		return "/usr/bin/osascript", []string{"-e", terminalOpenScript, "--", shellLine}, nil
	}
}

// OpenExternalTerminal launches the user's preferred macOS terminal app
// running `dokar exec -it -- <containerRef> /bin/sh`.
func OpenExternalTerminal(terminalApp, binPath, containerRef, dataDir string) error {
	prog, args, err := buildExternalTerminalCommandWith(terminalApp, binPath, containerRef, dataDir, CurrentEnv(), isExecutableFile)
	if err != nil {
		return err
	}
	return exec.Command(prog, args...).Start()
}

// EnsureCLIInBinDir safely links ${binDir}/dokar -> bundled dokar binary without
// clobbering an existing standalone dokar binary.
func EnsureCLIInBinDir(binDir string) error {
	return LinkBundledCLI(binDir, BundledBinaryPath(), false)
}
