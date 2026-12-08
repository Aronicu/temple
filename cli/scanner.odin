package temple_cli

import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

Template_Entry :: struct {
	name:     string,
	fullpath: string,
	relpath:  string,
}

Scan_Options :: struct {
	root: string,
}

Scan_Result :: struct {
	entries:   [dynamic]Template_Entry,
	all_files: [dynamic]string,
}

paths_equal :: proc(a, b: string) -> bool {
	ca, err_a := filepath.clean(a, context.temp_allocator)
	cb, err_b := filepath.clean(b, context.temp_allocator)
	pa := ca if err_a == nil else a
	pb := cb if err_b == nil else b
	when ODIN_OS == .Windows {
		return strings.equal_fold(pa, pb)
	} else {
		return pa == pb
	}
}

import_last_segment :: proc(import_path: string) -> string {
	seg := import_path
	if colon := strings.last_index_byte(seg, ':'); colon >= 0 {
		seg = seg[colon + 1:]
	}
	if slash := strings.last_index_byte(seg, '/'); slash >= 0 {
		seg = seg[slash + 1:]
	}
	return seg
}

is_template_file :: proc(name: string) -> bool {
	return strings.contains(name, ".temple.") || strings.has_suffix(name, ".temple")
}

is_odin_keyword :: proc(name: string) -> bool {
	switch name {
	case "asm", "auto_cast", "bit_field", "bit_set", "break", "case", "cast",
		"context", "continue", "defer", "distinct", "do", "dynamic", "else",
		"enum", "fallthrough", "for", "foreign", "if", "import", "in", "map",
		"matrix", "not_in", "or_break", "or_continue", "or_else", "or_return",
		"package", "proc", "return", "struct", "switch", "transmute", "typeid",
		"union", "using", "when", "where":
		return true
	case:
		return false
	}
}

template_relpath_to_ident :: proc(relpath: string, allocator := context.allocator) -> string {
	norm := strings.clone(relpath, context.temp_allocator)
	for i := 0; i < len(norm); i += 1 {
		if norm[i] == '\\' {
			(transmute([]byte)norm)[i] = '/'
		}
	}

	last_slash := strings.last_index_byte(norm, '/')
	dir_part := ""
	file_part := norm
	if last_slash >= 0 {
		dir_part = norm[:last_slash + 1]
		file_part = norm[last_slash + 1:]
	}

	if idx := strings.index(file_part, ".temple"); idx >= 0 {
		file_part = file_part[:idx]
	}

	trimmed := fmt_join_dir_file(dir_part, file_part, context.temp_allocator)

	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)

	prev_underscore := true
	prev_lower_or_digit := false

	for i := 0; i < len(trimmed); i += 1 {
		c := trimmed[i]
		is_upper := c >= 'A' && c <= 'Z'
		is_lower := c >= 'a' && c <= 'z'
		is_digit := c >= '0' && c <= '9'

		if is_upper {
			if prev_lower_or_digit && !prev_underscore {
				strings.write_byte(&b, '_')
			}
			strings.write_byte(&b, c + ('a' - 'A'))
			prev_underscore = false
			prev_lower_or_digit = false
		} else if is_lower || is_digit {
			strings.write_byte(&b, c)
			prev_underscore = false
			prev_lower_or_digit = true
		} else if c == '_' {
			if !prev_underscore {
				strings.write_byte(&b, '_')
				prev_underscore = true
			}
			prev_lower_or_digit = false
		} else {
			if !prev_underscore {
				strings.write_byte(&b, '_')
				prev_underscore = true
			}
			prev_lower_or_digit = false
		}
	}

	raw := strings.to_string(b)
	raw = strings.trim(raw, "_")

	if len(raw) == 0 || (raw[0] >= '0' && raw[0] <= '9') {
		return strings.concatenate({"t_", raw}, allocator)
	}
	return strings.clone(raw, allocator)
}

@(private)
fmt_join_dir_file :: proc(dir_part, file_part: string, allocator := context.temp_allocator) -> string {
	if len(dir_part) == 0 {
		return file_part
	}
	return strings.concatenate({dir_part, file_part}, allocator)
}

@(private)
has_underscore_segment :: proc(relpath: string) -> bool {
	start := 0
	for i := 0; i <= len(relpath); i += 1 {
		if i == len(relpath) || relpath[i] == '/' || relpath[i] == '\\' {
			seg := relpath[start:i]
			if len(seg) > 0 && seg[0] == '_' {
				return true
			}
			start = i + 1
		}
	}
	return false
}

scan_templates :: proc(
	opts: Scan_Options,
	errs: ^Error_List,
	allocator := context.allocator,
) -> (
	res: Scan_Result,
) {
	res.entries = make([dynamic]Template_Entry, allocator)
	res.all_files = make([dynamic]string, allocator)

	abs_root, root_err := os.get_absolute_path(opts.root, context.temp_allocator)
	if root_err != nil {
		error_list_add(errs, opts.root, 0, 0, nil, "unable to resolve template root %q", opts.root)
		return
	}

	root_info, stat_err := os.stat(abs_root, context.temp_allocator)
	if stat_err != nil {
		error_list_add(errs, abs_root, 0, 0, nil, "unable to stat template root %q", abs_root)
		return
	}
	if root_info.type != .Directory {
		error_list_add(errs, abs_root, 0, 0, nil, "template root %q is not a directory", abs_root)
		return
	}

	seen_names := make(map[string]string, context.temp_allocator)

	w := os.walker_create(abs_root)
	defer os.walker_destroy(&w)

	for info in os.walker_walk(&w) {
		if info.type == .Directory {
			if info.name == ".git" || info.name == "node_modules" {
				os.walker_skip_dir(&w)
			}
			continue
		}

		if info.type != .Regular || !is_template_file(info.name) {
			continue
		}

		append(&res.all_files, strings.clone(info.fullpath, allocator))

		rel_raw, rel_err := filepath.rel(abs_root, info.fullpath, context.temp_allocator)
		if rel_err != nil {
			error_list_add(errs, info.fullpath, 0, 0, nil, "unable to compute relative path from %q", abs_root)
			continue
		}

		rel_bytes := transmute([]byte)strings.clone(rel_raw, context.temp_allocator)
		for i := 0; i < len(rel_bytes); i += 1 {
			if rel_bytes[i] == '\\' {
				rel_bytes[i] = '/'
			}
		}
		rel := string(rel_bytes)

		if has_underscore_segment(rel) {
			continue
		}

		ident := template_relpath_to_ident(rel, context.temp_allocator)
		if is_odin_keyword(ident) {
			error_list_add(errs, info.fullpath, 0, 0, nil, "template identifier %q (from %q) is a reserved Odin keyword", ident, rel)
			continue
		}

		if existing_rel, dup := seen_names[ident]; dup {
			error_list_add(
				errs,
				info.fullpath,
				0,
				0,
				nil,
				"duplicate template identifier %q from %q and %q",
				ident,
				existing_rel,
				rel,
			)
			continue
		}

		seen_names[strings.clone(ident, context.temp_allocator)] = strings.clone(rel, context.temp_allocator)
		append(&res.entries, Template_Entry{
			name     = strings.clone(ident, allocator),
			fullpath = strings.clone(info.fullpath, allocator),
			relpath  = strings.clone(rel, allocator),
		})
	}

	if err_path, werr := os.walker_error(&w); werr != nil {
		error_list_add(errs, err_path, 0, 0, nil, "directory walk error: %v", werr)
	}

	slice.sort_by(res.entries[:], proc(a, b: Template_Entry) -> bool {
		return a.name < b.name
	})

	return
}
