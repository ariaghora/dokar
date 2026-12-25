package oci

import "core:testing"

@(test)
test_security_f02_oci_image_config_rejects_nul_bytes :: proc(t: ^testing.T) {
	// Clean config succeeds
	good := `{"architecture":"arm64","os":"linux","config":{"Env":["PATH=/bin"],"WorkingDir":"/app","User":"1000","Entrypoint":["/bin/sh"],"Cmd":["-c","echo ok"]},"rootfs":{"type":"layers","diff_ids":[]}}`
	cfg, err := parse_image_config(transmute([]u8)good)
	defer image_config_destroy(&cfg)
	testing.expect_value(t, err, OCI_Error.None)

	bad_payloads := [?]string{
		`{"architecture":"arm64","os":"linux","config":{"Env":["FOO=bar\u0000baz"]},"rootfs":{"type":"layers","diff_ids":[]}}`,
		`{"architecture":"arm64","os":"linux","config":{"WorkingDir":"/app\u0000/etc"},"rootfs":{"type":"layers","diff_ids":[]}}`,
		`{"architecture":"arm64","os":"linux","config":{"User":"root\u00000"},"rootfs":{"type":"layers","diff_ids":[]}}`,
		`{"architecture":"arm64","os":"linux","config":{"Entrypoint":["/bin/sh\u0000"]},"rootfs":{"type":"layers","diff_ids":[]}}`,
		`{"architecture":"arm64","os":"linux","config":{"Cmd":["echo","\u0000bad"]},"rootfs":{"type":"layers","diff_ids":[]}}`,
	}
	for payload in bad_payloads {
		bcfg, berr := parse_image_config(transmute([]u8)payload)
		defer image_config_destroy(&bcfg)
		testing.expect(t, berr != .None, "OCI image config with NUL byte must be rejected")
	}
}
