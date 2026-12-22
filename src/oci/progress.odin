package oci

Progress_Phase :: enum u8 {
	Image_Not_Found_Locally,
	Pull_Start,
	Authenticating,
	Manifest_Resolving,
	Manifest_Resolved,
	Manifest_Layer,
	Blob_Cached,
	Blob_Download_Start,
	Blob_Download_Progress,
	Blob_Verifying,
	Blob_Verified,
	Rootfs_Decompress_Layer,
	Rootfs_Extract_Layer,
	Rootfs_Build_Ext2,
	Rootfs_Write_Start,
	Rootfs_Write_Done,
	Push_Start,
	Blob_Check,
	Blob_Exists,
	Blob_Upload_Start,
	Blob_Upload_Progress,
	Blob_Uploaded,
	Manifest_Push_Start,
	Manifest_Push_Done,
}

Blob_Kind :: enum u8 {
	Config,
	Layer,
}

Progress_Event :: struct {
	phase:          Progress_Phase,
	blob_kind:      Blob_Kind,
	ref_input:      string,
	canonical_ref:  string,
	detail:         string,
	digest:         string,
	index:          int,
	total:          int,
	bytes_done:     u64,
	bytes_total:    u64,
	entries_done:   u64,
	entries_total:  u64,
	image_size_mib: u32,
	cached:         bool,
	done:           bool,
}

Progress_Proc :: #type proc(user_data: rawptr, ev: Progress_Event)

emit_progress :: proc(cb: Progress_Proc, user_data: rawptr, ev: Progress_Event) {
	if cb != nil {
		cb(user_data, ev)
	}
}
