package dokar

import "core:fmt"
import "core:strings"

DEFAULT_CLI_PROG_NAME :: "dokar"

@(private = "file")
g_cli_prog_name: string = DEFAULT_CLI_PROG_NAME

@(private = "file", thread_local)
tl_cli_prog_name_override: string

// Extracts the executable basename from argv[0], stripping directory prefixes
// and trailing slashes, and falling back to "dokar" when empty or slash-only.
// Returns a slice of argv0 or the default literal (zero heap allocations).
resolve_cli_prog_name :: proc(argv0: string) -> string {
	trimmed := strings.trim_right(argv0, "/")
	if len(trimmed) == 0 {
		return DEFAULT_CLI_PROG_NAME
	}
	base := trimmed
	if slash := strings.last_index_byte(trimmed, '/'); slash >= 0 {
		base = trimmed[slash + 1:]
	}
	if len(base) == 0 {
		return DEFAULT_CLI_PROG_NAME
	}
	return base
}

// Returns true when prog is a shim alias (e.g. "docker") rather than "dokar".
is_cli_shim_name :: proc(prog: string) -> bool {
	return len(prog) > 0 && prog != DEFAULT_CLI_PROG_NAME
}

// Returns the active CLI program name resolved from argv[0] at startup.
cli_prog_name :: proc() -> string {
	if len(tl_cli_prog_name_override) > 0 {
		return tl_cli_prog_name_override
	}
	if len(g_cli_prog_name) == 0 {
		return DEFAULT_CLI_PROG_NAME
	}
	return g_cli_prog_name
}

// Sets the process-wide CLI program name from argv[0] at startup in main().
set_cli_prog_name :: proc(prog: string) {
	g_cli_prog_name = resolve_cli_prog_name(prog)
}

// Sets a thread-local CLI program name override (pass "" to clear) so parallel
// unit tests can exercise shim behavior without racing on process-global state.
set_cli_prog_name_thread_override :: proc(prog: string) {
	if len(prog) == 0 {
		tl_cli_prog_name_override = ""
		return
	}
	tl_cli_prog_name_override = resolve_cli_prog_name(prog)
}

// Writes tmpl into b, substituting every "{PROG}" placeholder with prog without
// intermediate heap allocations.
@(private)
write_with_prog :: proc(b: ^strings.Builder, tmpl: string, prog: string) {
	placeholder :: "{PROG}"
	rest := tmpl
	for {
		idx := strings.index(rest, placeholder)
		if idx < 0 {
			strings.write_string(b, rest)
			return
		}
		strings.write_string(b, rest[:idx])
		strings.write_string(b, prog)
		rest = rest[idx + len(placeholder):]
	}
}

// Writes the conditional convenience-shim notice into b when prog is a shim alias.
// Emits nothing when invoked as "dokar".
write_cli_shim_notice :: proc(b: ^strings.Builder, prog := "", leading_blank := true) {
	eff := prog if len(prog) > 0 else cli_prog_name()
	if !is_cli_shim_name(eff) {
		return
	}
	if leading_blank {
		strings.write_byte(b, '\n')
	}
	fmt.sbprintf(b, "Note: '%s' is a convenience CLI shim for dokar (daemonless).\n", eff)
}

// Formats a templated usage block with "{PROG}" substituted by prog (trailing newline
// included), optionally appending the conditional shim notice for shim invocations.
format_templated_usage :: proc(
	tmpl: string,
	prog := "",
	include_shim_notice := true,
	allocator := context.allocator,
) -> string {
	eff := prog if len(prog) > 0 else cli_prog_name()
	b: strings.Builder
	strings.builder_init(&b, allocator)
	write_with_prog(&b, tmpl, eff)
	if len(tmpl) == 0 || tmpl[len(tmpl) - 1] != '\n' {
		strings.write_byte(&b, '\n')
	}
	if include_shim_notice {
		write_cli_shim_notice(&b, eff, true)
	}
	return strings.to_string(b)
}

// Formats a single-line Usage header for a subcommand (no trailing newline).
format_subcommand_usage_line :: proc(
	subcmd_usage: string,
	prog := "",
	allocator := context.allocator,
) -> string {
	eff := prog if len(prog) > 0 else cli_prog_name()
	return fmt.aprintf("Usage: %s %s", eff, subcmd_usage, allocator = allocator)
}

// Formats a standard subcommand --help block (trailing newline included),
// appending the conditional shim notice only when invoked via a shim alias.
format_subcommand_help :: proc(
	subcmd_usage: string,
	description: string,
	prog := "",
	allocator := context.allocator,
) -> string {
	eff := prog if len(prog) > 0 else cli_prog_name()
	b: strings.Builder
	strings.builder_init(&b, allocator)
	fmt.sbprintf(&b, "Usage: %s %s\n", eff, subcmd_usage)
	if len(description) > 0 {
		strings.write_string(&b, description)
		if description[len(description) - 1] != '\n' {
			strings.write_byte(&b, '\n')
		}
	}
	write_cli_shim_notice(&b, eff, true)
	return strings.to_string(b)
}

// Prints a single-line Usage hint to stderr on invalid-argument error paths
// (never emits the shim notice).
print_subcommand_usage_err :: proc(subcmd_usage: string, prog := "") {
	eff := prog if len(prog) > 0 else cli_prog_name()
	fmt.eprintf("Usage: %s %s\n", eff, subcmd_usage)
}

// Prints a standard subcommand --help block to stdout, including the
// conditional shim notice only when invoked via a shim alias.
print_subcommand_help :: proc(subcmd_usage: string, description: string, prog := "") {
	out := format_subcommand_help(subcmd_usage, description, prog, context.allocator)
	defer delete(out)
	fmt.print(out)
}
