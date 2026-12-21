package oci

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

@(private = "file")
make_temp_store_dir :: proc(t: ^testing.T, label: string) -> string {
	dir := fmt.aprintf("/tmp/dokar-oci-tag-test-%s-%d-%x", label, os.get_pid(), u64(time.now()._nsec))
	err := os.make_directory_all(dir)
	testing.expectf(t, err == nil, "failed to create temp dir %s: %v", dir, err)
	return dir
}

@(test)
test_store_commit_local_image_and_tag_zero_duplication :: proc(t: ^testing.T) {
	dir := make_temp_store_dir(t, "commit-tag")
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}

	store, serr := store_open(dir)
	testing.expect_value(t, serr, OCI_Error.None)
	defer store_close(&store)

	layer_bytes := transmute([]u8)string("fake-gzip-layer-payload-v1")
	ldig, lsz, lerr := store_put_blob(&store, layer_bytes)
	testing.expect_value(t, lerr, OCI_Error.None)
	defer delete(ldig)
	testing.expect_value(t, lsz, i64(len(layer_bytes)))

	// Dedup check: writing identical blob again returns identical digest and does not create extra files.
	ldig2, _, lerr2 := store_put_blob(&store, layer_bytes)
	testing.expect_value(t, lerr2, OCI_Error.None)
	defer delete(ldig2)
	testing.expect_value(t, ldig2, ldig)

	diff_id := compute_sha256_digest(transmute([]u8)string("uncompressed-tar"), context.allocator)
	defer delete(diff_id)

	cfg := Image_Config{
		architecture  = "arm64",
		os            = "linux",
		entrypoint    = []string{"/usr/bin/app"},
		cmd           = []string{"--serve"},
		env           = []string{"PATH=/usr/bin:/bin", "APP_ENV=prod"},
		working_dir   = "/app",
		user          = "1000:1000",
		exposed_ports = []string{"8080/tcp"},
		labels        = []Config_KV{{key = "org.dokar.version", value = "1.0"}},
		volumes       = []string{"/data"},
		diff_ids      = []string{diff_id},
	}

	hist := []History_Entry{
		{created = "2026-12-22T00:00:00Z", created_by = "COPY app /usr/bin/app", empty_layer = false},
		{created = "2026-12-22T00:00:00Z", created_by = "ENV APP_ENV=prod", empty_layer = true},
	}

	man_dig, cfg_dig, cerr := store_commit_local_image(
		&store,
		[]string{"myapp:v1"},
		cfg,
		[]string{ldig},
		[]i64{lsz},
		hist,
		1797870000,
	)
	testing.expect_value(t, cerr, OCI_Error.None)
	defer delete(man_dig)
	defer delete(cfg_dig)

	// Count blobs before tagging (should be exactly 3: layer, config, manifest).
	blobs_before, berr1 := os.read_all_directory_by_path(store.blobs_dir, context.allocator)
	testing.expect(t, berr1 == nil, "read blobs dir")
	blob_count_before := len(blobs_before)
	os.file_info_slice_delete(blobs_before, context.allocator)
	testing.expect_value(t, blob_count_before, 3)

	// Tag by ref name -> new repo:tag.
	terr := tag_image(&store, "myapp:v1", "myorg/myapp:latest")
	testing.expect_value(t, terr, OCI_Error.None)

	// Tag by short manifest digest prefix.
	_, man_hex, _ := split_digest(man_dig)
	terr2 := tag_image(&store, man_hex[:12], "localhost:5000/myapp:release")
	testing.expect_value(t, terr2, OCI_Error.None)

	// Verify ZERO blob duplication.
	blobs_after, berr2 := os.read_all_directory_by_path(store.blobs_dir, context.allocator)
	testing.expect(t, berr2 == nil, "read blobs dir after tag")
	blob_count_after := len(blobs_after)
	os.file_info_slice_delete(blobs_after, context.allocator)
	testing.expect_value(t, blob_count_after, 3)

	// Re-open store from disk and verify config metadata round-tripped cleanly.
	store_close(&store)
	store2, serr2 := store_open(dir)
	testing.expect_value(t, serr2, OCI_Error.None)
	defer store_close(&store2)

	img, lkup_err := lookup_image(&store2, "myorg/myapp:latest")
	testing.expect_value(t, lkup_err, OCI_Error.None)
	defer pulled_image_destroy(&img)

	testing.expect_value(t, img.manifest_digest, man_dig)
	testing.expect_value(t, img.config_digest, cfg_dig)
	testing.expect_value(t, img.config.working_dir, "/app")
	testing.expect_value(t, img.config.user, "1000:1000")
	testing.expect_value(t, len(img.config.exposed_ports), 1)
	testing.expect_value(t, img.config.exposed_ports[0], "8080/tcp")
	testing.expect_value(t, len(img.config.labels), 1)
	testing.expect_value(t, img.config.labels[0].key, "org.dokar.version")
	testing.expect_value(t, img.config.labels[0].value, "1.0")
	testing.expect_value(t, len(img.config.volumes), 1)
	testing.expect_value(t, img.config.volumes[0], "/data")

	// Removing original tag must keep blobs alive for tagged sibling.
	rm1, rerr1 := remove_image(&store2, "myapp:v1")
	testing.expect_value(t, rerr1, OCI_Error.None)
	testing.expect_value(t, rm1.blobs_removed, 0)

	img_still, lkup_err2 := lookup_image(&store2, "localhost:5000/myapp:release")
	testing.expect_value(t, lkup_err2, OCI_Error.None)
	pulled_image_destroy(&img_still)

	// Tagging nonexistent source returns Image_Not_Cached.
	testing.expect_value(t, tag_image(&store2, "nonexistent:latest", "dst:latest"), OCI_Error.Image_Not_Cached)
}

@(test)
test_image_config_healthcheck_json_roundtrip :: proc(t: ^testing.T) {
	cfg := Image_Config{
		architecture    = "arm64",
		os              = "linux",
		diff_ids        = []string{"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
		has_healthcheck = true,
		healthcheck     = Healthcheck_Config{
			test           = []string{"CMD-SHELL", "curl -f http://localhost:3000/ || exit 1"},
			interval       = 30_000_000_000,
			timeout        = 5_000_000_000,
			start_period   = 10_000_000_000,
			start_interval = 2_000_000_000,
			retries        = 3,
		},
	}

	raw := marshal_image_config_json(cfg, "2026-12-22T00:00:00Z")
	defer delete(raw)

	parsed, perr := parse_image_config(raw)
	testing.expect_value(t, perr, OCI_Error.None)
	defer image_config_destroy(&parsed)

	testing.expect(t, parsed.has_healthcheck, "has_healthcheck should round-trip")
	testing.expect_value(t, len(parsed.healthcheck.test), 2)
	testing.expect_value(t, parsed.healthcheck.test[0], "CMD-SHELL")
	testing.expect_value(t, parsed.healthcheck.test[1], "curl -f http://localhost:3000/ || exit 1")
	testing.expect_value(t, parsed.healthcheck.interval, i64(30_000_000_000))
	testing.expect_value(t, parsed.healthcheck.timeout, i64(5_000_000_000))
	testing.expect_value(t, parsed.healthcheck.start_period, i64(10_000_000_000))
	testing.expect_value(t, parsed.healthcheck.start_interval, i64(2_000_000_000))
	testing.expect_value(t, parsed.healthcheck.retries, 3)

	// HEALTHCHECK NONE round-trip.
	cfg_none := Image_Config{
		architecture    = "arm64",
		os              = "linux",
		diff_ids        = []string{"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
		has_healthcheck = true,
		healthcheck     = Healthcheck_Config{
			test = []string{"NONE"},
		},
	}
	raw_none := marshal_image_config_json(cfg_none, "2026-12-22T00:00:00Z")
	defer delete(raw_none)
	parsed_none, perr2 := parse_image_config(raw_none)
	testing.expect_value(t, perr2, OCI_Error.None)
	defer image_config_destroy(&parsed_none)
	testing.expect(t, parsed_none.has_healthcheck, "NONE healthcheck should round-trip")
	testing.expect_value(t, len(parsed_none.healthcheck.test), 1)
	testing.expect_value(t, parsed_none.healthcheck.test[0], "NONE")
	testing.expect_value(t, parsed_none.healthcheck.interval, i64(0))
	testing.expect_value(t, parsed_none.healthcheck.retries, 0)
}
