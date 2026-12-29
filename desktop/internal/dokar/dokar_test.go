package dokar

import (
	"bytes"
	"context"
	"encoding/binary"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestResolveDataDirPrecedence(t *testing.T) {
	if got := ResolveDataDir(EnvPaths{DokarHome: "/custom/dokar/", XDGDataHome: "/xdg", Home: "/Users/a"}); got != "/custom/dokar" {
		t.Fatalf("DOKAR_HOME precedence failed: got %q", got)
	}
	if got := ResolveDataDir(EnvPaths{XDGDataHome: "/xdg/", Home: "/Users/a"}); got != "/xdg/dokar" {
		t.Fatalf("XDG_DATA_HOME precedence failed: got %q", got)
	}
	if got := ResolveDataDir(EnvPaths{Home: "/Users/a/"}); got != "/Users/a/.local/share/dokar" {
		t.Fatalf("HOME fallback failed: got %q", got)
	}
}

func TestListContainersParsingSortingAndLiveness(t *testing.T) {
	dir := t.TempDir()

	writeJSON := func(name, content string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	writeJSON("aaa111222333.json", `{
  "id": "aaa111222333",
  "name": "web",
  "pid": 1001,
  "image": "alpine:3.21",
  "command": "httpd -f -p 80",
  "created_unix": 1700000100,
  "finished_unix": 0,
  "mem_mib": 256,
  "vcpus": 2,
  "ports": ["127.0.0.1:8080->80/tcp"],
  "mounts": [{"source": "/Users/dev/site", "destination": "/var/www", "read_only": true}],
  "network_mode": "user",
  "read_only": false,
  "ephemeral": true,
  "detached": true,
  "auto_rm": false,
  "status": "running",
  "exit_code": 0,
  "log_path": "/tmp/aaa.log",
  "exec_sock_path": "/tmp/aaa.sock"
}`)

	writeJSON("bbb111222333.json", `{
  "id": "bbb111222333",
  "name": "api",
  "pid": 1002,
  "image": "nginx:alpine",
  "command": "",
  "created_unix": 1700000200,
  "finished_unix": 0,
  "mem_mib": 128,
  "vcpus": 1,
  "ports": [],
  "mounts": [],
  "network_mode": "user",
  "read_only": true,
  "ephemeral": false,
  "detached": true,
  "auto_rm": false,
  "status": "running",
  "exit_code": 0,
  "log_path": "/tmp/bbb.log",
  "exec_sock_path": "/tmp/bbb.sock"
}`)

	writeJSON("ccc111222333.json", `{
  "id": "ccc111222333",
  "name": "crashed",
  "pid": 9999,
  "image": "alpine",
  "status": "running",
  "created_unix": 1700000300
}`)

	writeJSON("ddd111222333.json", `{
  "id": "ddd111222333",
  "name": "job",
  "pid": 0,
  "image": "busybox:1.37",
  "command": "false",
  "created_unix": 1700000500,
  "finished_unix": 1700000502,
  "mem_mib": 128,
  "vcpus": 1,
  "status": "exited",
  "exit_code": 1,
  "detached": true
}`)

	writeJSON(".tmp-eee.json", `{"id":"eee"}`)

	alive := func(pid int) bool { return pid == 1001 || pid == 1002 }
	recs, err := ListContainersWith(dir, alive)
	if err != nil {
		t.Fatalf("ListContainersWith: %v", err)
	}
	if len(recs) != 3 {
		t.Fatalf("expected 3 containers, got %d: %+v", len(recs), recs)
	}
	if recs[0].Name != "api" || recs[1].Name != "web" || recs[2].Name != "job" {
		t.Fatalf("unexpected order: %q, %q, %q", recs[0].Name, recs[1].Name, recs[2].Name)
	}
	if recs[0].RootfsModeLabel() != "Read-only" {
		t.Fatalf("expected Read-only, got %q", recs[0].RootfsModeLabel())
	}
	if recs[1].RootfsModeLabel() != "Ephemeral" {
		t.Fatalf("expected Ephemeral, got %q", recs[1].RootfsModeLabel())
	}
	ports := recs[1].ParsedPorts()
	if len(ports) != 1 || ports[0].HostPort != 8080 || ports[0].GuestPort != 80 || ports[0].ShortLabel() != ":8080" || ports[0].URL() != "http://localhost:8080" {
		t.Fatalf("unexpected parsed ports: %+v", ports)
	}
	if recs[2].IsRunning() || recs[2].ExitCode != 1 {
		t.Fatalf("unexpected exited record: %+v", recs[2])
	}
	if !strings.Contains(recs[2].StatusSummary(time.Unix(1700000562, 0)), "Exited (1)") {
		t.Fatalf("unexpected status summary: %q", recs[2].StatusSummary(time.Unix(1700000562, 0)))
	}
}

func buildTestOCIIndex(t *testing.T, layers []string, entries []rawIndexEntry) []byte {
	t.Helper()
	var buf bytes.Buffer
	buf.WriteString(ociIndexMagic)
	writeU32 := func(v uint32) {
		var b [4]byte
		binary.LittleEndian.PutUint32(b[:], v)
		buf.Write(b[:])
	}
	writeU64 := func(v uint64) {
		var b [8]byte
		binary.LittleEndian.PutUint64(b[:], v)
		buf.Write(b[:])
	}
	writeStr := func(s string) {
		writeU32(uint32(len(s)))
		buf.WriteString(s)
	}

	writeU32(ociIndexVersion)
	writeU32(uint32(len(entries)))
	writeU32(uint32(len(layers)))
	for _, l := range layers {
		writeStr(l)
	}
	for _, e := range entries {
		writeStr(e.canonicalRef)
		writeStr(e.registry)
		writeStr(e.repository)
		writeStr(e.tag)
		writeStr(e.manifestDigest)
		writeStr(e.configDigest)
		writeU64(e.totalSize)
		writeU64(uint64(e.pulledAt))
		writeU32(e.layerStart)
		writeU32(e.layerCount)
	}
	return buf.Bytes()
}

func TestLoadImageStoreDiskAccountingAndUsage(t *testing.T) {
	dataDir := t.TempDir()
	blobsDir := BlobsDir(dataDir)
	rootfsDir := RootfsDir(dataDir)
	if err := os.MkdirAll(blobsDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(rootfsDir, 0o755); err != nil {
		t.Fatal(err)
	}

	sharedLayerHex := strings.Repeat("1", 64)
	extraLayerHex := strings.Repeat("2", 64)
	man1Hex := strings.Repeat("a", 64)
	cfg1Hex := strings.Repeat("b", 64)
	man2Hex := strings.Repeat("c", 64)
	cfg2Hex := strings.Repeat("d", 64)

	writeFile := func(path string, data []byte) {
		t.Helper()
		if err := os.WriteFile(path, data, 0o644); err != nil {
			t.Fatal(err)
		}
	}

	cfg1JSON := `{"architecture":"arm64","os":"linux","config":{"Entrypoint":["/bin/sh"],"Cmd":["-l"],"WorkingDir":"/app","Env":["PATH=/usr/bin"]}}`
	cfg2JSON := `{"architecture":"arm64","os":"linux","config":{"Cmd":["nginx","-g","daemon off;"]}}`

	writeFile(filepath.Join(blobsDir, sharedLayerHex), make([]byte, 4000))
	writeFile(filepath.Join(blobsDir, extraLayerHex), make([]byte, 3000))
	writeFile(filepath.Join(blobsDir, man1Hex), make([]byte, 500))
	writeFile(filepath.Join(blobsDir, cfg1Hex), []byte(cfg1JSON))
	writeFile(filepath.Join(blobsDir, man2Hex), make([]byte, 600))
	writeFile(filepath.Join(blobsDir, cfg2Hex), []byte(cfg2JSON))

	writeFile(filepath.Join(rootfsDir, man1Hex+".img"), make([]byte, 32*1024))
	writeFile(filepath.Join(rootfsDir, man2Hex+".img"), make([]byte, 64*1024))

	layers := []string{
		"sha256:" + sharedLayerHex,
		"sha256:" + sharedLayerHex,
		"sha256:" + extraLayerHex,
	}
	entries := []rawIndexEntry{
		{
			canonicalRef:   "registry-1.docker.io/library/alpine:3.21",
			registry:       "registry-1.docker.io",
			repository:     "library/alpine",
			tag:            "3.21",
			manifestDigest: "sha256:" + man1Hex,
			configDigest:   "sha256:" + cfg1Hex,
			totalSize:      4500,
			pulledAt:       1700000100,
			layerStart:     0,
			layerCount:     1,
		},
		{
			canonicalRef:   "registry-1.docker.io/library/nginx:alpine",
			registry:       "registry-1.docker.io",
			repository:     "library/nginx",
			tag:            "alpine",
			manifestDigest: "sha256:" + man2Hex,
			configDigest:   "sha256:" + cfg2Hex,
			totalSize:      7600,
			pulledAt:       1700000200,
			layerStart:     1,
			layerCount:     2,
		},
	}

	idxBytes := buildTestOCIIndex(t, layers, entries)
	writeFile(IndexPath(dataDir), idxBytes)

	containers := []ContainerRecord{
		{ID: "c1", Name: "app", Image: "alpine:3.21", Status: "running", PID: 42},
	}

	summary, err := LoadImageStore(dataDir, containers)
	if err != nil {
		t.Fatalf("LoadImageStore: %v", err)
	}
	if len(summary.Images) != 2 {
		t.Fatalf("expected 2 images, got %d", len(summary.Images))
	}
	nginxImg := summary.Images[0]
	alpineImg := summary.Images[1]
	if nginxImg.DisplayRef != "nginx:alpine" || alpineImg.DisplayRef != "alpine:3.21" {
		t.Fatalf("unexpected display refs: %q, %q", nginxImg.DisplayRef, alpineImg.DisplayRef)
	}
	if alpineImg.RunningCount != 1 || len(alpineImg.UsedBy) != 1 {
		t.Fatalf("expected alpine used by 1 running container, got %d / %d", alpineImg.RunningCount, len(alpineImg.UsedBy))
	}
	if len(nginxImg.UsedBy) != 0 {
		t.Fatalf("expected nginx unused, got %d", len(nginxImg.UsedBy))
	}
	if alpineImg.Config.WorkingDir != "/app" || !reflect.DeepEqual(alpineImg.Config.Entrypoint, []string{"/bin/sh"}) {
		t.Fatalf("unexpected alpine config: %+v", alpineImg.Config)
	}
	if summary.UnusedCount != 1 {
		t.Fatalf("expected UnusedCount=1, got %d", summary.UnusedCount)
	}
	wantReclaimable := uint64(3000+600+len(cfg2JSON)) + 64*1024
	if summary.ReclaimableBytes != wantReclaimable {
		t.Fatalf("ReclaimableBytes = %d, want %d", summary.ReclaimableBytes, wantReclaimable)
	}
	wantTotalBlobs := uint64(4000 + 3000 + 500 + len(cfg1JSON) + 600 + len(cfg2JSON))
	if summary.BlobsDiskBytes != wantTotalBlobs {
		t.Fatalf("BlobsDiskBytes = %d, want %d", summary.BlobsDiskBytes, wantTotalBlobs)
	}
	if summary.RootfsDiskBytes != (32+64)*1024 {
		t.Fatalf("RootfsDiskBytes = %d, want %d", summary.RootfsDiskBytes, (32+64)*1024)
	}
}

func TestBuildRunArgsAndFormatPreview(t *testing.T) {
	spec := RunSpec{
		Image:      "alpine:3.21",
		Command:    `sh -c 'echo "hello world"; sleep 60'`,
		Ports:      "8080:80, 9090:90",
		Mounts:     "/Users/dev/my app:/workspace:ro",
		RootfsMode: RootfsReadOnly,
		Name:       "web-1",
		VCPUs:      2,
		MemoryMiB:  256,
		Env:        "FOO=bar\n# comment\nBAR=baz qux",
		Detached:   true,
	}

	got := BuildRunArgs(spec)
	want := []string{
		"run", "-d",
		"--name", "web-1",
		"--cpus", "2",
		"--mem", "256",
		"--read-only",
		"-p", "8080:80",
		"-p", "9090:90",
		"-v", "/Users/dev/my app:/workspace:ro",
		"-e", "FOO=bar",
		"-e", "BAR=baz qux",
		"alpine:3.21",
		"--",
		"sh", "-c", `echo "hello world"; sleep 60`,
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("BuildRunArgs mismatch:\ngot:  %#v\nwant: %#v", got, want)
	}

	preview := FormatRunCommand(spec)
	if !strings.HasPrefix(preview, "dokar run -d --name web-1 --cpus 2 --mem 256 --read-only ") {
		t.Fatalf("unexpected preview prefix: %q", preview)
	}
	if !strings.Contains(preview, `'/Users/dev/my app:/workspace:ro'`) {
		t.Fatalf("expected quoted mount path in preview: %q", preview)
	}

	// Explicit small-VM values (1 vCPU, 128 MiB) must be passed through so raised CLI defaults
	// do not silently override a user's explicit small-VM choice.
	smallArgs := BuildRunArgs(RunSpec{
		Image:     "alpine:3.21",
		VCPUs:     1,
		MemoryMiB: 128,
		Detached:  true,
	})
	wantSmall := []string{"run", "-d", "--cpus", "1", "--mem", "128", "alpine:3.21"}
	if !reflect.DeepEqual(smallArgs, wantSmall) {
		t.Fatalf("BuildRunArgs(1 vCPU, 128 MiB) mismatch:\ngot:  %#v\nwant: %#v", smallArgs, wantSmall)
	}

	// Zero values omit --cpus and --mem so dokar CLI applies its host-aware defaults.
	zeroArgs := BuildRunArgs(RunSpec{Image: "alpine:3.21", Detached: true})
	if !reflect.DeepEqual(zeroArgs, []string{"run", "-d", "alpine:3.21"}) {
		t.Fatalf("BuildRunArgs(zero resources) mismatch: %#v", zeroArgs)
	}
}

func TestRunSpecFromContainerRoundTrip(t *testing.T) {
	rec := ContainerRecord{
		ID:        "a1b2c3d4e5f6",
		Name:      "dokar-a1b2c3",
		Image:     "alpine:3.21",
		Command:   "httpd -f -p 80",
		MemMiB:    512,
		VCPUs:     4,
		Ports:     []string{"127.0.0.1:8080->80/tcp"},
		Mounts:    []BindMount{{Source: "/tmp/www", Destination: "/var/www", ReadOnly: true}},
		Ephemeral: false,
		ReadOnly:  false,
	}
	spec := RunSpecFromContainer(rec, true)
	if spec.Name != "" {
		t.Fatalf("auto-generated name should be cleared on re-run, got %q", spec.Name)
	}
	if spec.RootfsMode != RootfsPersistent {
		t.Fatalf("expected RootfsPersistent, got %v", spec.RootfsMode)
	}
	if spec.Ports != "8080:80" || spec.Mounts != "/tmp/www:/var/www:ro" {
		t.Fatalf("unexpected ports/mounts: %q / %q", spec.Ports, spec.Mounts)
	}
}

func TestDockerShimSafetyGuardrails(t *testing.T) {
	binDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(binDir, "dokar"), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	if st := CheckDockerShim(binDir); st.State != ShimNotInstalled {
		t.Fatalf("expected ShimNotInstalled, got %+v", st)
	}

	if err := InstallDockerShim(binDir, "", false); err != nil {
		t.Fatalf("InstallDockerShim: %v", err)
	}
	if st := CheckDockerShim(binDir); st.State != ShimInstalledByDokar || st.LinkTarget != "dokar" {
		t.Fatalf("expected ShimInstalledByDokar -> dokar, got %+v", st)
	}

	if err := UninstallDockerShim(binDir); err != nil {
		t.Fatalf("UninstallDockerShim: %v", err)
	}
	if st := CheckDockerShim(binDir); st.State != ShimNotInstalled {
		t.Fatalf("expected ShimNotInstalled after uninstall, got %+v", st)
	}

	dockerPath := filepath.Join(binDir, "docker")
	if err := os.WriteFile(dockerPath, []byte("real docker desktop binary"), 0o755); err != nil {
		t.Fatal(err)
	}
	if st := CheckDockerShim(binDir); st.State != ShimConflictNonDokar {
		t.Fatalf("expected ShimConflictNonDokar, got %+v", st)
	}
	if err := InstallDockerShim(binDir, "", false); err == nil {
		t.Fatalf("expected error installing shim over non-dokar docker without force")
	}
	if err := UninstallDockerShim(binDir); err == nil {
		t.Fatalf("expected error uninstalling non-dokar docker binary")
	}
	raw, err := os.ReadFile(dockerPath)
	if err != nil || string(raw) != "real docker desktop binary" {
		t.Fatalf("non-dokar docker binary was clobbered!")
	}

	if err := InstallDockerShim(binDir, "", true); err != nil {
		t.Fatalf("InstallDockerShim(force=true): %v", err)
	}
	if st := CheckDockerShim(binDir); st.State != ShimInstalledByDokar {
		t.Fatalf("expected ShimInstalledByDokar after force install, got %+v", st)
	}
}

func TestBundledGuestAssetsAndSafeCLILink(t *testing.T) {
	root := t.TempDir()
	emptyDataDir := filepath.Join(root, "clean-data")
	binDir := filepath.Join(root, "bin")
	bundleGuest := filepath.Join(root, "Dokar.app", "Contents", "Resources", "guest")
	bundleHelpers := filepath.Join(root, "Dokar.app", "Contents", "Helpers")
	bundledBin := filepath.Join(bundleHelpers, "dokar")

	if err := os.MkdirAll(bundleGuest, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(bundleHelpers, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, asset := range []string{"Image", "initramfs.cpio"} {
		if err := os.WriteFile(filepath.Join(bundleGuest, asset), []byte("stub"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(bundledBin, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	env := EnvPaths{DokarHome: emptyDataDir, DokarBinDir: binDir, PathEnv: binDir}
	st := CheckEnvironmentWith(env, bundledBin, bundleGuest)
	if !st.HasKernel || !st.HasInitrd || !st.GuestRuntimeReady() {
		t.Fatalf("expected bundled guest runtime assets (Image + initramfs.cpio) to report ready without alpine.img: %+v", st)
	}
	if st.CLILink != CLILinkNotInstalled {
		t.Fatalf("expected CLILinkNotInstalled initially, got %v", st.CLILink)
	}

	// Link CLI cleanly when absent
	if err := LinkBundledCLI(binDir, bundledBin, false); err != nil {
		t.Fatalf("LinkBundledCLI: %v", err)
	}
	st = CheckEnvironmentWith(env, bundledBin, bundleGuest)
	if st.CLILink != CLILinkedToBundle {
		t.Fatalf("expected CLILinkedToBundle after link, got %v", st.CLILink)
	}

	// Install docker shim when ${binDir}/dokar is a symlink into Dokar.app
	if err := InstallDockerShim(binDir, bundledBin, false); err != nil {
		t.Fatalf("InstallDockerShim with symlinked dokar: %v", err)
	}
	shim := CheckDockerShim(binDir)
	if shim.State != ShimInstalledByDokar || shim.LinkTarget != "dokar" {
		t.Fatalf("expected docker -> dokar shim, got %+v", shim)
	}
	if err := UninstallDockerShim(binDir); err != nil {
		t.Fatalf("UninstallDockerShim: %v", err)
	}

	// Non-clobber guardrail: replace symlink with standalone binary
	cliPath := filepath.Join(binDir, "dokar")
	if err := os.Remove(cliPath); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(cliPath, []byte("standalone dokar"), 0o755); err != nil {
		t.Fatal(err)
	}
	if got := CheckCLILink(binDir, bundledBin); got != CLILinkConflict {
		t.Fatalf("expected CLILinkConflict for standalone binary, got %v", got)
	}
	if err := LinkBundledCLI(binDir, bundledBin, false); err == nil {
		t.Fatalf("expected error linking over standalone binary without force")
	}
	raw, err := os.ReadFile(cliPath)
	if err != nil || string(raw) != "standalone dokar" {
		t.Fatalf("standalone dokar binary was clobbered!")
	}

	// Explicit force replaces it safely
	if err := LinkBundledCLI(binDir, bundledBin, true); err != nil {
		t.Fatalf("LinkBundledCLI(force=true): %v", err)
	}
	if got := CheckCLILink(binDir, bundledBin); got != CLILinkedToBundle {
		t.Fatalf("expected CLILinkedToBundle after force link, got %v", got)
	}

	// Verify direct docker -> Dokar.app/Contents/Helpers/dokar shim is also recognized
	_ = os.Remove(cliPath)
	if err := InstallDockerShim(binDir, bundledBin, false); err != nil {
		t.Fatalf("InstallDockerShim direct bundle target: %v", err)
	}
	if shim := CheckDockerShim(binDir); shim.State != ShimInstalledByDokar || shim.LinkTarget != bundledBin {
		t.Fatalf("expected direct bundle docker shim, got %+v", shim)
	}
}

func TestLogTailerIncrementalAndClear(t *testing.T) {
	dir := t.TempDir()
	logFile := filepath.Join(dir, "c1.log")
	if err := os.WriteFile(logFile, []byte("boot ok\r\nready on :80\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	tailer := NewLogTailer(logFile)
	changed, err := tailer.Poll()
	if err != nil || !changed {
		t.Fatalf("first Poll: changed=%v err=%v", changed, err)
	}
	if got := tailer.VisibleLines(""); !reflect.DeepEqual(got, []string{"boot ok", "ready on :80"}) {
		t.Fatalf("unexpected lines: %#v", got)
	}
	if got := tailer.VisibleLines("READY"); !reflect.DeepEqual(got, []string{"ready on :80"}) {
		t.Fatalf("unexpected filtered lines: %#v", got)
	}

	tailer.Clear()
	if got := tailer.VisibleLines(""); len(got) != 0 {
		t.Fatalf("expected empty after Clear, got %#v", got)
	}

	f, err := os.OpenFile(logFile, os.O_APPEND|os.O_WRONLY, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = f.WriteString("GET /health 200\n")
	_ = f.Close()

	changed, err = tailer.Poll()
	if err != nil || !changed {
		t.Fatalf("second Poll: changed=%v err=%v", changed, err)
	}
	if got := tailer.VisibleLines(""); !reflect.DeepEqual(got, []string{"GET /health 200"}) {
		t.Fatalf("expected only post-clear line, got %#v", got)
	}
}

func TestClientStartAndRestartInPlace(t *testing.T) {
	dir := t.TempDir()
	logFile := filepath.Join(dir, "invocations.log")
	fakeBin := filepath.Join(dir, "dokar")
	script := `#!/bin/sh
printf '%s|%s\n' "$DOKAR_HOME" "$*" >> ` + ShellQuote(logFile) + `
if [ "$1" = "restart" ] && [ "$2" = "autorm-id" ]; then
    echo "error: cannot restart container 'autorm-id' started with --rm" >&2
    exit 1
fi
echo "$2"
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	client := &Client{Binary: fakeBin, DataDir: dir}

	if err := client.Start(context.Background(), "c123456789ab"); err != nil {
		t.Fatalf("Start failed: %v", err)
	}
	if err := client.Restart(context.Background(), "c123456789ab"); err != nil {
		t.Fatalf("Restart failed: %v", err)
	}

	// Verify --rm restart error propagates cleanly from CLI stderr
	err := client.Restart(context.Background(), "autorm-id")
	if err == nil || !strings.Contains(err.Error(), "started with --rm") {
		t.Fatalf("expected --rm restart error, got %v", err)
	}

	raw, err := os.ReadFile(logFile)
	if err != nil {
		t.Fatal(err)
	}
	gotLines := strings.Split(strings.TrimSpace(string(raw)), "\n")
	wantLines := []string{
		dir + "|start c123456789ab",
		dir + "|restart c123456789ab",
		dir + "|restart autorm-id",
	}
	if !reflect.DeepEqual(gotLines, wantLines) {
		t.Fatalf("CLI invocations mismatch:\ngot:  %#v\nwant: %#v", gotLines, wantLines)
	}
}

func TestNeedsDokarHomeEnv(t *testing.T) {
	homeEnv := EnvPaths{Home: "/Users/alice"}
	if NeedsDokarHomeEnv(homeEnv, "/Users/alice/.local/share/dokar") {
		t.Fatalf("implicit default HOME dataDir must not inject DOKAR_HOME")
	}
	if !NeedsDokarHomeEnv(homeEnv, "/tmp/custom-dokar") {
		t.Fatalf("non-default override dataDir must inject DOKAR_HOME")
	}

	xdgEnv := EnvPaths{XDGDataHome: "/xdg/data", Home: "/Users/alice"}
	if NeedsDokarHomeEnv(xdgEnv, "/xdg/data/dokar/") {
		t.Fatalf("implicit default XDG dataDir must not inject DOKAR_HOME")
	}

	explicitEnv := EnvPaths{DokarHome: "/Users/alice/.local/share/dokar", Home: "/Users/alice"}
	if !NeedsDokarHomeEnv(explicitEnv, "/Users/alice/.local/share/dokar") {
		t.Fatalf("explicit DOKAR_HOME must continue to be forwarded")
	}
}

func TestClientRemoveImageWithForce(t *testing.T) {
	dir := t.TempDir()
	logFile := filepath.Join(dir, "invocations.log")
	fakeBin := filepath.Join(dir, "dokar")
	script := `#!/bin/sh
printf '%s\n' "$*" >> ` + ShellQuote(logFile) + `
if [ "$1" = "rmi" ] && [ "$2" = "missing:latest" ]; then
    echo "error: No such image: missing:latest" >&2
    exit 1
fi
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	client := &Client{Binary: fakeBin, DataDir: dir}
	if err := client.RemoveImage(context.Background(), "alpine:3.21"); err != nil {
		t.Fatalf("RemoveImage failed: %v", err)
	}
	if err := client.RemoveImageWithForce(context.Background(), "nginx:alpine", true); err != nil {
		t.Fatalf("RemoveImageWithForce(true) failed: %v", err)
	}
	if err := client.RemoveImageWithForce(context.Background(), "missing:latest", false); err == nil || !strings.Contains(err.Error(), "No such image") {
		t.Fatalf("expected missing image error, got %v", err)
	}

	raw, err := os.ReadFile(logFile)
	if err != nil {
		t.Fatal(err)
	}
	gotLines := strings.Split(strings.TrimSpace(string(raw)), "\n")
	wantLines := []string{
		"rmi alpine:3.21",
		"rmi -f nginx:alpine",
		"rmi missing:latest",
	}
	if !reflect.DeepEqual(gotLines, wantLines) {
		t.Fatalf("CLI invocations mismatch:\ngot:  %#v\nwant: %#v", gotLines, wantLines)
	}
}

func TestPreferencesHostAwareDefaultsAndMigration(t *testing.T) {
	// Deterministic vCPU clamping: clamp(host_cpus, 1, 8), fallback 4 on <= 0.
	cpuCases := []struct {
		host int
		want int
	}{
		{-1, 4},
		{0, 4},
		{1, 1},
		{4, 4},
		{8, 8},
		{10, 8},
		{16, 8},
		{32, 8},
	}
	for _, tc := range cpuCases {
		if got := ComputeDefaultVCPUs(tc.host); got != tc.want {
			t.Fatalf("ComputeDefaultVCPUs(%d) = %d, want %d", tc.host, got, tc.want)
		}
	}

	// Deterministic RAM clamping: clamp(host_ram_mib / 4, 2048, 4096), fallback 2048 on 0.
	const GiB = uint64(1024 * 1024 * 1024)
	memCases := []struct {
		bytes uint64
		want  int
	}{
		{0, 2048},
		{4 * GiB, 2048},
		{8 * GiB, 2048},
		{12 * GiB, 3072},
		{16 * GiB, 4096},
		{24 * GiB, 4096},
		{64 * GiB, 4096},
	}
	for _, tc := range memCases {
		if got := ComputeDefaultMemoryMiB(tc.bytes); got != tc.want {
			t.Fatalf("ComputeDefaultMemoryMiB(%d) = %d, want %d", tc.bytes, got, tc.want)
		}
	}

	// Live host defaults stay within valid host-aware bounds.
	def := DefaultPreferences()
	if def.PrefsVersion != CurrentPrefsVersion {
		t.Fatalf("expected PrefsVersion=%d, got %d", CurrentPrefsVersion, def.PrefsVersion)
	}
	if def.DefaultVCPUs < 1 || def.DefaultVCPUs > 8 {
		t.Fatalf("DefaultVCPUs out of bounds: %d", def.DefaultVCPUs)
	}
	if def.DefaultMemoryMiB < 2048 || def.DefaultMemoryMiB > 4096 {
		t.Fatalf("DefaultMemoryMiB out of bounds: %d", def.DefaultMemoryMiB)
	}
	if detectHostMemoryBytes() == 0 {
		t.Fatalf("expected non-zero host memory detection on macOS")
	}

	// EffectiveVCPUs / EffectiveMemMiB fall back to host-aware defaults when zero.
	var emptyRec ContainerRecord
	if int(emptyRec.EffectiveVCPUs()) != def.DefaultVCPUs || int(emptyRec.EffectiveMemMiB()) != def.DefaultMemoryMiB {
		t.Fatalf("empty ContainerRecord effective resources = (%d, %d), want (%d, %d)",
			emptyRec.EffectiveVCPUs(), emptyRec.EffectiveMemMiB(), def.DefaultVCPUs, def.DefaultMemoryMiB)
	}
	var emptySnap SnapshotRecord
	if int(emptySnap.EffectiveVCPUs()) != def.DefaultVCPUs || int(emptySnap.EffectiveMemMiB()) != def.DefaultMemoryMiB {
		t.Fatalf("empty SnapshotRecord effective resources = (%d, %d), want (%d, %d)",
			emptySnap.EffectiveVCPUs(), emptySnap.EffectiveMemMiB(), def.DefaultVCPUs, def.DefaultMemoryMiB)
	}

	// 1. Legacy unversioned untouched defaults (1 vCPU, 128 MiB) auto-migrate to v2 host-aware defaults.
	dir1 := t.TempDir()
	legacyUntouched := `{"default_vcpus": 1, "default_memory_mib": 128, "preferred_terminal": "Ghostty"}`
	if err := os.WriteFile(PrefsPath(dir1), []byte(legacyUntouched), 0o644); err != nil {
		t.Fatal(err)
	}
	loaded1 := LoadPreferences(dir1)
	if loaded1.DefaultVCPUs != def.DefaultVCPUs || loaded1.DefaultMemoryMiB != def.DefaultMemoryMiB || loaded1.PreferredTerminal != "Ghostty" || loaded1.PrefsVersion != CurrentPrefsVersion {
		t.Fatalf("legacy untouched prefs failed to migrate: %+v (want vcpus=%d mem=%d term=Ghostty ver=%d)",
			loaded1, def.DefaultVCPUs, def.DefaultMemoryMiB, CurrentPrefsVersion)
	}

	// 2. Legacy unversioned customized user choices are preserved (not clobbered).
	dir2 := t.TempDir()
	legacyCustom := `{"default_vcpus": 2, "default_memory_mib": 512, "preferred_terminal": "iTerm2"}`
	if err := os.WriteFile(PrefsPath(dir2), []byte(legacyCustom), 0o644); err != nil {
		t.Fatal(err)
	}
	loaded2 := LoadPreferences(dir2)
	if loaded2.DefaultVCPUs != 2 || loaded2.DefaultMemoryMiB != 512 || loaded2.PreferredTerminal != "iTerm2" || loaded2.PrefsVersion != CurrentPrefsVersion {
		t.Fatalf("legacy custom prefs were clobbered: %+v", loaded2)
	}

	// 3. v2 explicit small-VM choice (1 vCPU, 128 MiB) is preserved on reload.
	dir3 := t.TempDir()
	if err := SavePreferences(dir3, Preferences{
		PrefsVersion:      CurrentPrefsVersion,
		DefaultVCPUs:      1,
		DefaultMemoryMiB:  128,
		PreferredTerminal: "WezTerm",
	}); err != nil {
		t.Fatal(err)
	}
	loaded3 := LoadPreferences(dir3)
	if loaded3.DefaultVCPUs != 1 || loaded3.DefaultMemoryMiB != 128 || loaded3.PreferredTerminal != "WezTerm" {
		t.Fatalf("explicit v2 small-VM prefs were clobbered: %+v", loaded3)
	}
}

func TestContainerMetadataLabelsHealthAndRestartDecoding(t *testing.T) {
	dir := t.TempDir()

	writeJSON := func(name, content string) string {
		t.Helper()
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
		return p
	}

	fullPath := writeJSON("full111222333.json", `{
  "id": "full111222333",
  "name": "shop-api-1",
  "pid": 2001,
  "image": "nginx:alpine",
  "command": "nginx -g 'daemon off;'",
  "created_unix": 1700001000,
  "mem_mib": 512,
  "vcpus": 2,
  "network_mode": "shop_default",
  "network_ip": "172.20.0.4",
  "status": "running",
  "restart_policy": "on-failure",
  "restart_max_retries": 5,
  "restart_count": 2,
  "manually_stopped": false,
  "labels": {
    "z.owner": "platform",
    "com.docker.compose.project": "shop",
    "com.docker.compose.service": "api",
    "a.tier": "backend"
  },
  "healthcheck": {
    "test": ["CMD-SHELL", "curl -fsS http://127.0.0.1:8080/health || exit 1"],
    "interval_ns": 15000000000,
    "timeout_ns": 5000000000,
    "start_period_ns": 10000000000,
    "retries": 3
  },
  "health": {
    "status": "unhealthy",
    "failing_streak": 3,
    "log": [
      {"start": "2026-01-01T10:00:00Z", "end": "2026-01-01T10:00:01Z", "exit_code": 0, "output": "ok\n"},
      {"start": "2026-01-01T10:00:15Z", "end": "2026-01-01T10:00:16Z", "exit_code": 1, "output": "connection refused\n"}
    ]
  }
}`)

	rec, err := LoadContainerRecord(fullPath)
	if err != nil {
		t.Fatalf("LoadContainerRecord(full): %v", err)
	}
	if rec.ComposeProject() != "shop" || rec.ComposeService() != "api" || !rec.IsComposeContainer() {
		t.Fatalf("unexpected compose helpers: proj=%q svc=%q isCompose=%v", rec.ComposeProject(), rec.ComposeService(), rec.IsComposeContainer())
	}
	if rec.RestartPolicyLabel() != "on-failure:5" || !rec.HasRestartPolicy() || rec.RestartCount != 2 {
		t.Fatalf("unexpected restart policy: label=%q has=%v count=%d", rec.RestartPolicyLabel(), rec.HasRestartPolicy(), rec.RestartCount)
	}
	if !rec.HasHealthcheck() || rec.HealthStatus() != "unhealthy" || rec.HealthFailingStreak() != 3 {
		t.Fatalf("unexpected health state: has=%v status=%q streak=%d", rec.HasHealthcheck(), rec.HealthStatus(), rec.HealthFailingStreak())
	}
	if got := rec.Healthcheck.CommandSummary(); got != "curl -fsS http://127.0.0.1:8080/health || exit 1" {
		t.Fatalf("unexpected command summary: %q", got)
	}
	if got := rec.Healthcheck.ScheduleSummary(); !strings.Contains(got, "Every 15s") || !strings.Contains(got, "timeout 5s") || !strings.Contains(got, "start 10s") || !strings.Contains(got, "3 retries") {
		t.Fatalf("unexpected schedule summary: %q", got)
	}
	if strings.Contains(rec.Healthcheck.ScheduleSummary(), "\u00b7") {
		t.Fatalf("ScheduleSummary must not contain middot separator: %q", rec.Healthcheck.ScheduleSummary())
	}
	iv, to, sp, ret := rec.Healthcheck.ScheduleFields()
	if iv != "15s" || to != "5s" || sp != "10s" || ret != "3" {
		t.Fatalf("ScheduleFields() = (%q, %q, %q, %q), want (15s, 5s, 10s, 3)", iv, to, sp, ret)
	}
	unsetStart := &HealthcheckConfig{Test: []string{"CMD-SHELL", "true"}, IntervalNS: int64(10 * time.Second)}
	if iv2, to2, sp2, ret2 := unsetStart.ScheduleFields(); iv2 != "10s" || to2 != "30s" || sp2 != "-" || ret2 != "3" {
		t.Fatalf("ScheduleFields(unset) = (%q, %q, %q, %q), want (10s, 30s, -, 3)", iv2, to2, sp2, ret2)
	}
	latest := rec.LatestHealthLog()
	if latest == nil || latest.ExitCode != 1 || strings.TrimSpace(latest.Output) != "connection refused" {
		t.Fatalf("unexpected latest health log: %+v", latest)
	}
	if ts, ok := latest.Timestamp(); !ok || ts.UTC().Format(time.RFC3339) != "2026-01-01T10:00:16Z" {
		t.Fatalf("unexpected latest health timestamp: ok=%v ts=%v", ok, ts)
	}
	sorted := rec.SortedLabels()
	wantKeys := []string{"a.tier", "com.docker.compose.project", "com.docker.compose.service", "z.owner"}
	if len(sorted) != len(wantKeys) {
		t.Fatalf("expected %d sorted labels, got %+v", len(wantKeys), sorted)
	}
	for i, wk := range wantKeys {
		if sorted[i].Key != wk {
			t.Fatalf("sorted label[%d] = %q, want %q", i, sorted[i].Key, wk)
		}
	}

	// Backward-compatible legacy state.json (no labels, no healthcheck/health, no restart policy).
	legacyPath := writeJSON("legacy123456.json", `{
  "id": "legacy123456",
  "name": "legacy-box",
  "pid": 2002,
  "image": "alpine:3.21",
  "status": "running"
}`)
	legacy, err := LoadContainerRecord(legacyPath)
	if err != nil {
		t.Fatalf("LoadContainerRecord(legacy): %v", err)
	}
	if legacy.IsComposeContainer() || legacy.HasHealthcheck() || legacy.HealthStatus() != "" || legacy.RestartPolicyLabel() != "no" || legacy.HasRestartPolicy() || legacy.SortedLabels() != nil {
		t.Fatalf("unexpected defaults for legacy record: %+v", legacy)
	}

	// Configured healthcheck on a running container without health status yet defaults to "starting".
	startingRec := ContainerRecord{
		ID:          "start1234567",
		Status:      "running",
		Healthcheck: &HealthcheckConfig{Test: []string{"CMD", "/bin/check"}},
	}
	if !startingRec.HasHealthcheck() || startingRec.HealthStatus() != "starting" || startingRec.Healthcheck.CommandSummary() != "/bin/check" {
		t.Fatalf("expected running container with configured healthcheck to report starting: %+v", startingRec)
	}

	// Disabled healthcheck reports no active healthcheck.
	disabledRec := ContainerRecord{
		ID:          "dis123456789",
		Status:      "running",
		Healthcheck: &HealthcheckConfig{Test: []string{"NONE"}, Disabled: true},
	}
	if disabledRec.HasHealthcheck() || disabledRec.HealthStatus() != "" {
		t.Fatalf("disabled healthcheck should report inactive: has=%v status=%q", disabledRec.HasHealthcheck(), disabledRec.HealthStatus())
	}

	// Compose project state detection on disk.
	dataDir := t.TempDir()
	if HasComposeProjectState(dataDir, "shop") {
		t.Fatalf("expected HasComposeProjectState=false before writing project.json")
	}
	statePath := ComposeProjectStatePath(dataDir, "shop")
	if err := os.MkdirAll(filepath.Dir(statePath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(statePath, []byte(`{"name":"shop"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if !HasComposeProjectState(dataDir, "shop") {
		t.Fatalf("expected HasComposeProjectState=true after writing project.json")
	}
}

func TestClientComposeStackCommands(t *testing.T) {
	dir := t.TempDir()
	logFile := filepath.Join(dir, "args.log")
	fakeBin := filepath.Join(dir, "dokar")
	script := "#!/bin/sh\necho \"$*\" >> " + ShellQuote(logFile) + "\n"
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	cli := &Client{Binary: fakeBin, DataDir: dir}
	ctx := context.Background()
	if err := cli.ComposeStart(ctx, ""); err == nil {
		t.Fatalf("expected error on empty compose project")
	}
	if err := cli.ComposeStart(ctx, "shop"); err != nil {
		t.Fatalf("ComposeStart: %v", err)
	}
	if err := cli.ComposeRestart(ctx, "shop"); err != nil {
		t.Fatalf("ComposeRestart: %v", err)
	}
	if err := cli.ComposeStop(ctx, "shop"); err != nil {
		t.Fatalf("ComposeStop: %v", err)
	}

	gotBytes, err := os.ReadFile(logFile)
	if err != nil {
		t.Fatal(err)
	}
	gotLines := strings.Split(strings.TrimSpace(string(gotBytes)), "\n")
	wantLines := []string{
		"compose -p shop start",
		"compose -p shop restart",
		"compose -p shop stop",
	}
	if !reflect.DeepEqual(gotLines, wantLines) {
		t.Fatalf("unexpected compose CLI invocations:\n got: %v\nwant: %v", gotLines, wantLines)
	}
}

func TestPlatformParsingAndCLIArgs(t *testing.T) {
	// 1. Normalization and display formatting helpers
	if got := NormalizeArch(""); got != "arm64" {
		t.Fatalf("NormalizeArch('') = %q, want arm64", got)
	}
	if got := NormalizeArch("x86_64"); got != "amd64" {
		t.Fatalf("NormalizeArch('x86_64') = %q, want amd64", got)
	}
	if got := NormalizeArch("linux/amd64"); got != "amd64" {
		t.Fatalf("NormalizeArch('linux/amd64') = %q, want amd64", got)
	}
	if got := NormalizeArch("linux/arm64/v8"); got != "arm64" {
		t.Fatalf("NormalizeArch('linux/arm64/v8') = %q, want arm64", got)
	}
	if got := FormatPlatformDisplay("linux/arm64"); got != "linux/arm64" {
		t.Fatalf("FormatPlatformDisplay(arm64) = %q", got)
	}
	if got := FormatPlatformDisplay("linux/amd64"); got != "linux/amd64 (Rosetta 2)" {
		t.Fatalf("FormatPlatformDisplay(amd64) = %q", got)
	}

	// 2. LoadImageStore exposes Architecture and Platform from OCI config blobs (arm64 + amd64)
	dataDir := t.TempDir()
	blobsDir := BlobsDir(dataDir)
	if err := os.MkdirAll(blobsDir, 0o755); err != nil {
		t.Fatal(err)
	}
	manArm := strings.Repeat("a", 64)
	cfgArm := strings.Repeat("b", 64)
	manAmd := strings.Repeat("c", 64)
	cfgAmd := strings.Repeat("d", 64)

	writeFile := func(path string, data []byte) {
		t.Helper()
		if err := os.WriteFile(path, data, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	writeFile(filepath.Join(blobsDir, manArm), []byte(`{}`))
	writeFile(filepath.Join(blobsDir, cfgArm), []byte(`{"architecture":"arm64","os":"linux"}`))
	writeFile(filepath.Join(blobsDir, manAmd), []byte(`{}`))
	writeFile(filepath.Join(blobsDir, cfgAmd), []byte(`{"architecture":"amd64","os":"linux"}`))
	idx := buildTestOCIIndex(t, nil, []rawIndexEntry{
		{
			canonicalRef:   "registry-1.docker.io/library/alpine:3.21",
			registry:       "registry-1.docker.io",
			repository:     "library/alpine",
			tag:            "3.21",
			manifestDigest: "sha256:" + manArm,
			configDigest:   "sha256:" + cfgArm,
			pulledAt:       1700000100,
		},
		{
			canonicalRef:   "registry-1.docker.io/legacy/tool:1.0",
			registry:       "registry-1.docker.io",
			repository:     "legacy/tool",
			tag:            "1.0",
			manifestDigest: "sha256:" + manAmd,
			configDigest:   "sha256:" + cfgAmd,
			pulledAt:       1700000200,
		},
	})
	writeFile(IndexPath(dataDir), idx)

	summary, err := LoadImageStore(dataDir, nil)
	if err != nil {
		t.Fatalf("LoadImageStore: %v", err)
	}
	if len(summary.Images) != 2 {
		t.Fatalf("expected 2 images, got %d", len(summary.Images))
	}
	amdImg := summary.Images[0]
	armImg := summary.Images[1]
	if amdImg.Architecture != "amd64" || amdImg.Platform != "linux/amd64" || !amdImg.IsAMD64() || amdImg.PlatformDisplay() != "linux/amd64 (Rosetta 2)" {
		t.Fatalf("unexpected amd64 image platform fields: arch=%q plat=%q disp=%q", amdImg.Architecture, amdImg.Platform, amdImg.PlatformDisplay())
	}
	if armImg.Architecture != "arm64" || armImg.Platform != "linux/arm64" || armImg.IsAMD64() || armImg.PlatformDisplay() != "linux/arm64" {
		t.Fatalf("unexpected arm64 image platform fields: arch=%q plat=%q disp=%q", armImg.Architecture, armImg.Platform, armImg.PlatformDisplay())
	}
	if !IsImageCachedForPlatform("alpine:3.21", "", summary) || !IsImageCachedForPlatform("alpine:3.21", "linux/arm64", summary) {
		t.Fatalf("expected alpine:3.21 cached for Auto and linux/arm64")
	}
	if IsImageCachedForPlatform("alpine:3.21", "linux/amd64", summary) {
		t.Fatalf("expected alpine:3.21 not cached for linux/amd64")
	}
	if !IsImageCachedForPlatform("legacy/tool:1.0", "linux/amd64", summary) {
		t.Fatalf("expected legacy/tool:1.0 cached for linux/amd64")
	}

	// 3. LoadContainerRecord parses platform/architecture and defaults gracefully for older state files
	cDir := t.TempDir()
	legacyPath := filepath.Join(cDir, "legacy.json")
	amdPath := filepath.Join(cDir, "amd.json")
	archOnlyPath := filepath.Join(cDir, "arch.json")
	writeFile(legacyPath, []byte(`{"id":"leg111","name":"old-arm","pid":123,"image":"alpine:3.21","status":"exited"}`))
	writeFile(amdPath, []byte(`{"id":"amd222","name":"x86-worker","pid":124,"image":"legacy/tool:1.0","platform":"linux/amd64","status":"exited"}`))
	writeFile(archOnlyPath, []byte(`{"id":"amd333","name":"x86-short","pid":125,"image":"legacy/tool:1.0","arch":"x86_64","status":"exited"}`))

	legRec, err := LoadContainerRecord(legacyPath)
	if err != nil {
		t.Fatalf("LoadContainerRecord(legacy): %v", err)
	}
	if legRec.Platform != "linux/arm64" || legRec.Architecture != "arm64" || legRec.IsAMD64() || legRec.PlatformDisplay() != "linux/arm64" {
		t.Fatalf("legacy container defaulted wrong: plat=%q arch=%q disp=%q", legRec.Platform, legRec.Architecture, legRec.PlatformDisplay())
	}

	amdRec, err := LoadContainerRecord(amdPath)
	if err != nil {
		t.Fatalf("LoadContainerRecord(amd64): %v", err)
	}
	if amdRec.Platform != "linux/amd64" || amdRec.Architecture != "amd64" || !amdRec.IsAMD64() || amdRec.PlatformDisplay() != "linux/amd64 (Rosetta 2)" {
		t.Fatalf("amd64 container parsed wrong: plat=%q arch=%q disp=%q", amdRec.Platform, amdRec.Architecture, amdRec.PlatformDisplay())
	}

	archRec, err := LoadContainerRecord(archOnlyPath)
	if err != nil {
		t.Fatalf("LoadContainerRecord(arch): %v", err)
	}
	if !archRec.IsAMD64() || archRec.Platform != "linux/amd64" {
		t.Fatalf("arch-only container parsed wrong: plat=%q arch=%q", archRec.Platform, archRec.Architecture)
	}

	// 4. BuildRunArgs & RunSpecFromContainer handle --platform cleanly
	autoRunArgs := BuildRunArgs(RunSpec{Image: "alpine:3.21", Detached: true})
	if !reflect.DeepEqual(autoRunArgs, []string{"run", "-d", "alpine:3.21"}) {
		t.Fatalf("Auto run args must omit --platform, got %#v", autoRunArgs)
	}
	amdRunArgs := BuildRunArgs(RunSpec{Image: "legacy/tool:1.0", Platform: "linux/amd64", VCPUs: 2, Detached: true})
	wantAmdRun := []string{"run", "-d", "--platform", "linux/amd64", "--cpus", "2", "legacy/tool:1.0"}
	if !reflect.DeepEqual(amdRunArgs, wantAmdRun) {
		t.Fatalf("amd64 run args mismatch:\n got: %#v\nwant: %#v", amdRunArgs, wantAmdRun)
	}
	if roundTrip := RunSpecFromContainer(amdRec, false); roundTrip.Platform != "linux/amd64" {
		t.Fatalf("RunSpecFromContainer(amd64) Platform = %q, want linux/amd64", roundTrip.Platform)
	}
	if roundTrip := RunSpecFromContainer(legRec, false); roundTrip.Platform != "" {
		t.Fatalf("RunSpecFromContainer(arm64) Platform = %q, want empty", roundTrip.Platform)
	}

	// 5. BuildPullArgs, PullImage, and PullJSONWithPlatform emit --platform only when non-empty
	autoPull, err := BuildPullArgs("alpine:3.21", "", true)
	if err != nil || !reflect.DeepEqual(autoPull, []string{"pull", "--progress=json", "alpine:3.21"}) {
		t.Fatalf("BuildPullArgs(auto) = (%#v, %v)", autoPull, err)
	}
	amdPull, err := BuildPullArgs("legacy/tool:1.0", "linux/amd64", true)
	if err != nil || !reflect.DeepEqual(amdPull, []string{"pull", "--progress=json", "--platform", "linux/amd64", "legacy/tool:1.0"}) {
		t.Fatalf("BuildPullArgs(amd64) = (%#v, %v)", amdPull, err)
	}

	binDir := t.TempDir()
	logFile := filepath.Join(binDir, "pull.log")
	fakeBin := filepath.Join(binDir, "dokar")
	script := "#!/bin/sh\necho \"$*\" >> " + ShellQuote(logFile) + "\n"
	writeFile(fakeBin, []byte(script))
	if err := os.Chmod(fakeBin, 0o755); err != nil {
		t.Fatal(err)
	}
	cli := &Client{Binary: fakeBin, DataDir: binDir}
	ctx := context.Background()
	if err := cli.PullImage(ctx, "alpine:3.21", "", nil); err != nil {
		t.Fatalf("PullImage(auto): %v", err)
	}
	if err := cli.PullImage(ctx, "legacy/tool:1.0", "linux/amd64", nil); err != nil {
		t.Fatalf("PullImage(amd64): %v", err)
	}
	if err := cli.PullJSONWithPlatform(ctx, "alpine:3.21", "linux/arm64", nil); err != nil {
		t.Fatalf("PullJSONWithPlatform(arm64): %v", err)
	}
	rawLog, err := os.ReadFile(logFile)
	if err != nil {
		t.Fatal(err)
	}
	gotPulls := strings.Split(strings.TrimSpace(string(rawLog)), "\n")
	wantPulls := []string{
		"pull alpine:3.21",
		"pull --platform linux/amd64 legacy/tool:1.0",
		"pull --progress=json --platform linux/arm64 alpine:3.21",
	}
	if !reflect.DeepEqual(gotPulls, wantPulls) {
		t.Fatalf("pull CLI invocations mismatch:\n got: %v\nwant: %v", gotPulls, wantPulls)
	}
}
