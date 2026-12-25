package oci

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

Push_Options :: struct {
	client:                HTTP_Client,
	insecure_http:         bool,
	docker_config_path:    string,
	disable_docker_config: bool,
	helper_exec:           Credential_Helper_Exec_Proc,
	helper_userdata:       rawptr,
	helper_search_path:    string,
	timeout_seconds:       i64,
	progress_cb:           Progress_Proc,
	progress_userdata:     rawptr,
	monolithic_upload:     bool,
}

Pushed_Image :: struct {
	ref:             Image_Ref,
	manifest_digest: string,
	config_digest:   string,
	manifest_size:   u64,
	layers_total:    int,
	blobs_uploaded:  int,
	blobs_skipped:   int,
	bytes_uploaded:  u64,
}

pushed_image_destroy :: proc(res: ^Pushed_Image, allocator := context.allocator) {
	destroy_image_ref(&res.ref, allocator)
	delete(res.manifest_digest, allocator)
	delete(res.config_digest, allocator)
	res^ = {}
}

@(private)
Blob_Upload_Progress_Bridge :: struct {
	cb:        Progress_Proc,
	userdata:  rawptr,
	blob_kind: Blob_Kind,
	digest:    string,
	index:     int,
	total:     int,
}

// Zero-allocation upload progress callback invoked on hot curl read ticks.
@(private)
blob_upload_http_progress_cb :: proc(user_data: rawptr, uploaded: u64, total: u64) {
	if user_data == nil do return
	b := (^Blob_Upload_Progress_Bridge)(user_data)
	if b.cb == nil do return
	b.cb(b.userdata, Progress_Event{
		phase       = .Blob_Upload_Progress,
		blob_kind   = b.blob_kind,
		digest      = b.digest,
		index       = b.index,
		total       = b.total,
		bytes_done  = uploaded,
		bytes_total = total,
	})
}

@(private)
append_digest_query_param :: proc(upload_url: string, digest: string, allocator: mem.Allocator) -> string {
	sep := "&" if strings.index_byte(upload_url, '?') >= 0 else "?"
	return fmt.aprintf("%s%sdigest=%s", upload_url, sep, url_query_encode(digest, allocator), allocator = allocator)
}

@(private)
same_origin_url :: proc(a_url, b_url: string, scratch: mem.Allocator) -> bool {
	oa, oka := parse_url_origin(a_url, scratch)
	if !oka do return false
	defer url_origin_destroy(&oa, scratch)
	ob, okb := parse_url_origin(b_url, scratch)
	if !okb do return false
	defer url_origin_destroy(&ob, scratch)
	return origins_equal(oa, ob)
}

@(private)
upload_url_allowed :: proc(base_scheme: string, target_url: string, scratch: mem.Allocator) -> bool {
	orig, ok := parse_url_origin(target_url, scratch)
	if !ok do return false
	defer url_origin_destroy(&orig, scratch)
	if base_scheme == "https" && orig.scheme != "https" {
		return false
	}
	return true
}

@(private)
push_single_blob :: proc(
	client: HTTP_Client,
	scheme: string,
	ref: Image_Ref,
	digest: string,
	blob_path: string,
	blob_size: u64,
	blob_kind: Blob_Kind,
	blob_index: int,
	blob_total: int,
	auth: ^Shared_Auth_State,
	basic_auth: string,
	timeout_sec: i64,
	monolithic: bool,
	progress_cb: Progress_Proc,
	progress_userdata: rawptr,
	a: mem.Allocator,
) -> (uploaded: bool, err: OCI_Error) {
	allow_http := scheme == "http"
	// 1. Check whether the blob already exists on the remote registry (HEAD /v2/<repo>/blobs/<digest>).
	emit_progress(progress_cb, progress_userdata, Progress_Event{
		phase       = .Blob_Check,
		blob_kind   = blob_kind,
		digest      = digest,
		index       = blob_index,
		total       = blob_total,
		bytes_total = blob_size,
	})

	head_url := fmt.aprintf("%s://%s/v2/%s/blobs/%s", scheme, ref.registry, ref.repository, digest, allocator = a)
	head_resp, herr := registry_request_with_auth(client, HTTP_Request{
		method          = "HEAD",
		url             = head_url,
		timeout_seconds = timeout_sec,
		insecure_http   = allow_http,
	}, auth, basic_auth, timeout_sec, a, progress_cb, progress_userdata)
	if herr != .None {
		return false, herr
	}
	if head_resp.status_code >= 200 && head_resp.status_code < 300 {
		emit_progress(progress_cb, progress_userdata, Progress_Event{
			phase       = .Blob_Exists,
			blob_kind   = blob_kind,
			digest      = digest,
			index       = blob_index,
			total       = blob_total,
			bytes_done  = blob_size,
			bytes_total = blob_size,
			cached      = true,
			done        = true,
		})
		return false, .None
	}
	if head_resp.status_code == 401 || head_resp.status_code == 403 {
		return false, .Unauthorized
	}
	if head_resp.status_code != 404 {
		return false, .Unexpected_Status
	}

	// 2. Initiate OCI v2 resumable/monolithic upload session (POST /v2/<repo>/blobs/uploads/).
	emit_progress(progress_cb, progress_userdata, Progress_Event{
		phase       = .Blob_Upload_Start,
		blob_kind   = blob_kind,
		digest      = digest,
		index       = blob_index,
		total       = blob_total,
		bytes_total = blob_size,
	})

	init_url := fmt.aprintf("%s://%s/v2/%s/blobs/uploads/", scheme, ref.registry, ref.repository, allocator = a)
	post_resp, perr := registry_request_with_auth(client, HTTP_Request{
		method          = "POST",
		url             = init_url,
		timeout_seconds = timeout_sec,
		insecure_http   = allow_http,
	}, auth, basic_auth, timeout_sec, a, progress_cb, progress_userdata)
	if perr != .None {
		return false, perr
	}
	if post_resp.status_code == 401 || post_resp.status_code == 403 {
		return false, .Unauthorized
	}
	if post_resp.status_code == 404 {
		return false, .Not_Found
	}
	if post_resp.status_code != 202 && post_resp.status_code != 201 {
		return false, .Unexpected_Status
	}

	loc_hdr, has_loc := http_header_get(post_resp.headers[:], "Location")
	if !has_loc || len(strings.trim_space(loc_hdr)) == 0 {
		return false, .Unexpected_Status
	}
	upload_url, rok := resolve_redirect_url(init_url, loc_hdr, a)
	if !rok || !upload_url_allowed(scheme, upload_url, a) {
		return false, .HTTP_Failed
	}

	bridge := Blob_Upload_Progress_Bridge{
		cb        = progress_cb,
		userdata  = progress_userdata,
		blob_kind = blob_kind,
		digest    = digest,
		index     = blob_index,
		total     = blob_total,
	}

	// 3. Upload blob payload via PATCH + final empty PUT (standard OCI/Docker flow),
	//    or monolithic PUT when requested, for 0-byte blobs, or if registry returns 405 on PATCH.
	use_monolithic := monolithic || blob_size == 0
	if !use_monolithic {
		range_hdr := fmt.aprintf("0-%d", blob_size - 1, allocator = a)
		patch_hdrs := [2]HTTP_Header{
			{name = "Content-Type", value = "application/octet-stream"},
			{name = "Content-Range", value = range_hdr},
		}
		same_orig := same_origin_url(init_url, upload_url, a)
		patch_resp, paerr := registry_request_with_auth(client, HTTP_Request{
			method            = "PATCH",
			url               = upload_url,
			headers           = patch_hdrs[:],
			upload_file_path  = blob_path,
			upload_size       = blob_size,
			timeout_seconds   = timeout_sec,
			progress_cb       = blob_upload_http_progress_cb if progress_cb != nil else nil,
			progress_userdata = rawptr(&bridge) if progress_cb != nil else nil,
			insecure_http     = allow_http,
		}, auth, basic_auth, timeout_sec, a, progress_cb, progress_userdata, nil, same_orig)
		if paerr != .None {
			return false, paerr
		}
		if patch_resp.status_code == 405 {
			use_monolithic = true
		} else if patch_resp.status_code == 401 || patch_resp.status_code == 403 {
			return false, .Unauthorized
		} else if patch_resp.status_code < 200 || patch_resp.status_code >= 300 {
			return false, .Unexpected_Status
		} else {
			if next_loc, has_next := http_header_get(patch_resp.headers[:], "Location"); has_next && len(strings.trim_space(next_loc)) > 0 {
				resolved_next, ok2 := resolve_redirect_url(upload_url, next_loc, a)
				if !ok2 || !upload_url_allowed(scheme, resolved_next, a) {
					return false, .HTTP_Failed
				}
				upload_url = resolved_next
			}

			// Finalize upload with empty PUT <location>?digest=<digest>.
			final_url := append_digest_query_param(upload_url, digest, a)
			put_hdrs := [1]HTTP_Header{{name = "Content-Type", value = "application/octet-stream"}}
			put_same_orig := same_origin_url(init_url, final_url, a)
			put_resp, puerr := registry_request_with_auth(client, HTTP_Request{
				method          = "PUT",
				url             = final_url,
				headers         = put_hdrs[:],
				timeout_seconds = timeout_sec,
				insecure_http   = allow_http,
			}, auth, basic_auth, timeout_sec, a, progress_cb, progress_userdata, nil, put_same_orig)
			if puerr != .None {
				return false, puerr
			}
			if put_resp.status_code == 401 || put_resp.status_code == 403 {
				return false, .Unauthorized
			}
			if put_resp.status_code < 200 || put_resp.status_code >= 300 {
				return false, .Unexpected_Status
			}
		}
	}

	if use_monolithic {
		final_url := append_digest_query_param(upload_url, digest, a)
		put_hdrs := [1]HTTP_Header{{name = "Content-Type", value = "application/octet-stream"}}
		put_same_orig := same_origin_url(init_url, final_url, a)
		put_req := HTTP_Request{
			method          = "PUT",
			url             = final_url,
			headers         = put_hdrs[:],
			timeout_seconds = timeout_sec,
			insecure_http   = allow_http,
		}
		if blob_size > 0 {
			put_req.upload_file_path = blob_path
			put_req.upload_size = blob_size
			if progress_cb != nil {
				put_req.progress_cb = blob_upload_http_progress_cb
				put_req.progress_userdata = rawptr(&bridge)
			}
		}
		put_resp, puerr := registry_request_with_auth(client, put_req, auth, basic_auth, timeout_sec, a, progress_cb, progress_userdata, nil, put_same_orig)
		if puerr != .None {
			return false, puerr
		}
		if put_resp.status_code == 401 || put_resp.status_code == 403 {
			return false, .Unauthorized
		}
		if put_resp.status_code < 200 || put_resp.status_code >= 300 {
			return false, .Unexpected_Status
		}
	}

	emit_progress(progress_cb, progress_userdata, Progress_Event{
		phase       = .Blob_Uploaded,
		blob_kind   = blob_kind,
		digest      = digest,
		index       = blob_index,
		total       = blob_total,
		bytes_done  = blob_size,
		bytes_total = blob_size,
		done        = true,
	})
	return true, .None
}

// Pushes a locally cached or `dokar build`-created OCI image to its target registry
// using the OCI Distribution Specification v2 upload flow.
push_image :: proc(
	store: ^Store,
	ref_str: string,
	opts := Push_Options{},
	allocator := context.allocator,
) -> (
	res: Pushed_Image,
	err: OCI_Error,
) {
	if store == nil {
		return {}, .Store_IO_Failed
	}

	ref, ref_err := parse_image_ref(ref_str, allocator)
	if ref_err != .None {
		return {}, .Invalid_Reference
	}
	defer if err != .None {
		destroy_image_ref(&ref, allocator)
	}

	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)

	// 1. Resolve local image from OCI store.
	img, lerr := lookup_image(store, ref_str, a)
	if lerr != .None {
		return {}, lerr
	}

	// Verify config blob exists and get exact size.
	cfg_path, cfg_pok := store_blob_path(store, img.config_digest, a)
	cfg_sz_i64, cfg_ok := store_blob_size(store, img.config_digest)
	if !cfg_pok || !cfg_ok || cfg_sz_i64 < 0 {
		return {}, .Missing_Blob
	}
	cfg_size := u64(cfg_sz_i64)

	// Load manifest JSON blob from store (or reconstruct deterministically if absent).
	manifest_bytes: []u8
	manifest_media_type := MEDIA_TYPE_OCI_MANIFEST
	manifest_digest := img.manifest_digest

	man_path, man_pok := store_blob_path(store, img.manifest_digest, a)
	if man_pok && os.is_file(man_path) {
		raw_man, rerr := os.read_entire_file(man_path, a)
		if rerr != nil {
			return {}, .Store_IO_Failed
		}
		manifest_bytes = raw_man
		if pdoc, perr := parse_manifest_or_index(raw_man, "", a); perr == .None && pdoc.kind == .Image {
			if len(pdoc.image.media_type) > 0 {
				manifest_media_type = pdoc.image.media_type
			}
		}
	} else {
		descs := make([]Descriptor, len(img.layer_digests), a)
		for ld, i in img.layer_digests {
			lsz, lok := store_blob_size(store, ld)
			if !lok || lsz < 0 {
				return {}, .Missing_Blob
			}
			descs[i] = Descriptor{
				media_type = store_blob_layer_media_type(store, ld, a),
				digest     = ld,
				size       = lsz,
			}
		}
		manifest_bytes = marshal_image_manifest_json(img.config_digest, cfg_sz_i64, descs, a)
		manifest_digest = compute_sha256_digest(manifest_bytes, a)
		manifest_media_type = MEDIA_TYPE_OCI_MANIFEST
	}

	// Verify all layer blobs exist and record sizes.
	n_layers := len(img.layer_digests)
	layer_sizes := make([]u64, n_layers, a)
	for ld, i in img.layer_digests {
		lsz, lok := store_blob_size(store, ld)
		if !lok || lsz < 0 {
			return {}, .Missing_Blob
		}
		layer_sizes[i] = u64(lsz)
	}

	// 2. Set up HTTP client and resolve Docker credentials.
	client := opts.client
	if client.request == nil {
		client = default_http_client()
	}
	use_curl_sessions := is_default_curl_client(client)
	sess: Curl_Worker_Session
	active_client := client
	if use_curl_sessions {
		sess = curl_worker_session_init()
		active_client = curl_worker_http_client(&sess)
	}
	defer if use_curl_sessions {
		curl_worker_session_destroy(&sess)
	}

	timeout_sec := opts.timeout_seconds if opts.timeout_seconds > 0 else i64(300)
	scheme := "http" if opts.insecure_http else "https"

	basic_auth := ""
	creds_username := ""
	creds_id_token := ""
	creds_password := ""
	if !opts.disable_docker_config {
		creds, found := resolve_registry_credentials(ref.registry, Auth_Options{
			config_path        = opts.docker_config_path,
			disable_config     = opts.disable_docker_config,
			helper_exec        = opts.helper_exec,
			helper_userdata    = opts.helper_userdata,
			helper_search_path = opts.helper_search_path,
		}, a)
		if found {
			if ba, bok := credentials_to_basic_auth_header(creds, a); bok {
				basic_auth = ba
			}
			creds_username = creds.username
			creds_password = creds.password
			creds_id_token = creds.identity_token
		}
	}
	defer {
		if len(basic_auth) > 0 do mem.zero_explicit(raw_data(basic_auth), len(basic_auth))
		if len(creds_password) > 0 do mem.zero_explicit(raw_data(creds_password), len(creds_password))
		if len(creds_id_token) > 0 do mem.zero_explicit(raw_data(creds_id_token), len(creds_id_token))
	}

	auth := Shared_Auth_State{
		token_allocator = allocator,
		basic_auth      = basic_auth,
		username        = creds_username,
		identity_token  = creds_id_token,
	}
	defer shared_auth_destroy(&auth)

	emit_progress(opts.progress_cb, opts.progress_userdata, Progress_Event{
		phase         = .Push_Start,
		ref_input     = ref_str,
		canonical_ref = ref.canonical,
		detail        = ref.registry,
		total         = n_layers,
	})

	// 3. Push missing layer blobs (skipping deduplicated/existing remote blobs via HEAD).
	blobs_uploaded := 0
	blobs_skipped := 0
	bytes_uploaded: u64 = 0
	seen_digests := make(map[string]bool, max(n_layers + 1, 4), a)

	for i := 0; i < n_layers; i += 1 {
		ld := img.layer_digests[i]
		lpath := img.layer_paths[i]
		lsz := layer_sizes[i]
		if seen_digests[ld] {
			emit_progress(opts.progress_cb, opts.progress_userdata, Progress_Event{
				phase       = .Blob_Exists,
				blob_kind   = .Layer,
				digest      = ld,
				index       = i,
				total       = n_layers,
				bytes_done  = lsz,
				bytes_total = lsz,
				cached      = true,
				done        = true,
			})
			blobs_skipped += 1
			continue
		}
		was_uploaded, berr := push_single_blob(
			active_client,
			scheme,
			ref,
			ld,
			lpath,
			lsz,
			.Layer,
			i,
			n_layers,
			&auth,
			basic_auth,
			timeout_sec,
			opts.monolithic_upload,
			opts.progress_cb,
			opts.progress_userdata,
			a,
		)
		if berr != .None {
			return {}, berr
		}
		seen_digests[ld] = true
		if was_uploaded {
			blobs_uploaded += 1
			bytes_uploaded += lsz
		} else {
			blobs_skipped += 1
		}
	}

	// 4. Push config blob.
	if !seen_digests[img.config_digest] {
		cfg_uploaded, cerr := push_single_blob(
			active_client,
			scheme,
			ref,
			img.config_digest,
			cfg_path,
			cfg_size,
			.Config,
			0,
			1,
			&auth,
			basic_auth,
			timeout_sec,
			opts.monolithic_upload,
			opts.progress_cb,
			opts.progress_userdata,
			a,
		)
		if cerr != .None {
			return {}, cerr
		}
		if cfg_uploaded {
			blobs_uploaded += 1
			bytes_uploaded += cfg_size
		} else {
			blobs_skipped += 1
		}
	}

	// 5. Push image manifest (PUT /v2/<repo>/manifests/<tag>).
	emit_progress(opts.progress_cb, opts.progress_userdata, Progress_Event{
		phase       = .Manifest_Push_Start,
		digest      = manifest_digest,
		bytes_total = u64(len(manifest_bytes)),
	})

	man_ref := image_ref_manifest_reference(ref)
	man_url := fmt.aprintf("%s://%s/v2/%s/manifests/%s", scheme, ref.registry, ref.repository, man_ref, allocator = a)
	man_hdrs := [1]HTTP_Header{{name = "Content-Type", value = manifest_media_type}}
	man_resp, merr := registry_request_with_auth(active_client, HTTP_Request{
		method          = "PUT",
		url             = man_url,
		headers         = man_hdrs[:],
		body            = manifest_bytes,
		timeout_seconds = timeout_sec,
		insecure_http   = scheme == "http",
	}, &auth, basic_auth, timeout_sec, a, opts.progress_cb, opts.progress_userdata)
	if merr != .None {
		return {}, merr
	}
	if man_resp.status_code == 401 || man_resp.status_code == 403 {
		return {}, .Unauthorized
	}
	if man_resp.status_code == 404 {
		return {}, .Not_Found
	}
	if man_resp.status_code < 200 || man_resp.status_code >= 300 {
		return {}, .Unexpected_Status
	}

	final_digest := manifest_digest
	if remote_dig, has_rd := http_header_get(man_resp.headers[:], "Docker-Content-Digest"); has_rd && is_valid_digest(remote_dig) {
		final_digest = remote_dig
	}

	emit_progress(opts.progress_cb, opts.progress_userdata, Progress_Event{
		phase       = .Manifest_Push_Done,
		digest      = final_digest,
		bytes_done  = u64(len(manifest_bytes)),
		bytes_total = u64(len(manifest_bytes)),
		done        = true,
	})

	return Pushed_Image{
		ref             = ref,
		manifest_digest = strings.clone(final_digest, allocator),
		config_digest   = strings.clone(img.config_digest, allocator),
		manifest_size   = u64(len(manifest_bytes)),
		layers_total    = n_layers,
		blobs_uploaded  = blobs_uploaded,
		blobs_skipped   = blobs_skipped,
		bytes_uploaded  = bytes_uploaded,
	}, .None
}
