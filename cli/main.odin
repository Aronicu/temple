package temple_cli

import "core:fmt"
import "core:io"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

CLI_Config :: struct {
	root:            string,
	output_file:     string,
	output_file_abs: string,
	target_dir_abs:  string,
	pkg_name:        string,
	runtime_import:  string,
	watch:           bool,
	poll_ms:         int,
}

main :: proc() {
	cfg, show_help := parse_cli_args(os.args[1:])
	if show_help {
		print_usage()
		return
	}

	if cfg.watch {
		run_watch(cfg)
		return
	}

	_, ok := run_once(cfg)
	if !ok {
		os.exit(1)
	}
}

print_usage :: proc() {
	fmt.println("Usage:")
	fmt.println("  temple_cli [dir] [-out:<file_or_dir>] [-pkg:<name>] [-runtime:<import>] [-watch] [-poll-ms:<ms>]")
	fmt.println("")
	fmt.println("Flags:")
	fmt.println("  -root:<dir>        Template directory to scan (default: \".\")")
	fmt.println("  -out:<path>        Output .odin file or directory (default: template dir, writes temple.odin if dir)")
	fmt.println("  -pkg:<name>        Package declaration for generated file (default: inferred or <dir>_gen)")
	fmt.println("  -runtime:<import>  Import path to temple runtime (default: \"temple\")")
	fmt.println("  -watch             Watch for changes and re-transpile automatically")
	fmt.println("  -poll-ms:<ms>      Watch polling interval in milliseconds (default: 250)")
}

parse_flag_value :: proc(arg: string, name: string) -> (val: string, matched: bool) {
	if strings.has_prefix(arg, name) {
		rest := arg[len(name):]
		if strings.has_prefix(rest, ":") || strings.has_prefix(rest, "=") {
			return rest[1:], true
		}
	}
	return "", false
}

parse_cli_args :: proc(args: []string) -> (cfg: CLI_Config, show_help: bool) {
	cfg.root = "."
	cfg.poll_ms = 250

	positional := make([dynamic]string, context.temp_allocator)
	out_arg := ""
	has_out_flag := false
	has_root_flag := false

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" || arg == "help" {
			return cfg, true
		}
		if arg == "-watch" || arg == "--watch" {
			cfg.watch = true
			continue
		}
		if v, ok := parse_flag_value(arg, "-root"); ok {
			cfg.root = v
			has_root_flag = true
			continue
		}
		if v, ok := parse_flag_value(arg, "--root"); ok {
			cfg.root = v
			has_root_flag = true
			continue
		}
		if v, ok := parse_flag_value(arg, "-out"); ok {
			out_arg = v
			has_out_flag = true
			continue
		}
		if v, ok := parse_flag_value(arg, "--out"); ok {
			out_arg = v
			has_out_flag = true
			continue
		}
		if v, ok := parse_flag_value(arg, "-pkg"); ok {
			cfg.pkg_name = v
			continue
		}
		if v, ok := parse_flag_value(arg, "--pkg"); ok {
			cfg.pkg_name = v
			continue
		}
		if v, ok := parse_flag_value(arg, "-runtime"); ok {
			cfg.runtime_import = v
			continue
		}
		if v, ok := parse_flag_value(arg, "--runtime"); ok {
			cfg.runtime_import = v
			continue
		}
		if v, ok := parse_flag_value(arg, "-poll-ms"); ok {
			if n, nok := strconv.parse_int(v); nok && n > 0 {
				cfg.poll_ms = n
			} else {
				cli_fatal("invalid -poll-ms value %q", v)
			}
			continue
		}
		if v, ok := parse_flag_value(arg, "--poll-ms"); ok {
			if n, nok := strconv.parse_int(v); nok && n > 0 {
				cfg.poll_ms = n
			} else {
				cli_fatal("invalid --poll-ms value %q", v)
			}
			continue
		}

		if strings.has_prefix(arg, "-") {
			cli_fatal("unknown flag %q", arg)
		}
		append(&positional, arg)
	}

	max_positional := 0 if has_root_flag else 1
	if len(positional) > max_positional {
		cli_fatal("unexpected positional argument %q", positional[max_positional])
	}

	if !has_root_flag && len(positional) == 1 {
		cfg.root = positional[0]
	}

	if !has_out_flag {
		out_arg = cfg.root
	}

	is_dir_target := false
	if strings.has_suffix(out_arg, "/") || strings.has_suffix(out_arg, "\\") {
		is_dir_target = true
	} else if os.is_dir(out_arg) {
		is_dir_target = true
	} else if !strings.has_suffix(out_arg, ".odin") {
		is_dir_target = true
	}

	if is_dir_target {
		joined, jerr := filepath.join({out_arg, "temple.odin"})
		if jerr != nil {
			cli_fatal("unable to construct output path from %q", out_arg)
		}
		cfg.output_file = joined
	} else {
		cfg.output_file = strings.clone(out_arg)
	}

	abs_out, aerr := os.get_absolute_path(cfg.output_file, context.allocator)
	if aerr != nil {
		cleaned, cerr := filepath.clean(cfg.output_file)
		cfg.output_file_abs = cleaned if cerr == nil else strings.clone(cfg.output_file)
	} else {
		cfg.output_file_abs = abs_out
	}

	cfg.target_dir_abs = os.dir(cfg.output_file_abs)
	if cfg.target_dir_abs == "" {
		cfg.target_dir_abs = "."
	}

	if cfg.pkg_name == "" {
		cfg.pkg_name = infer_package_name(cfg.target_dir_abs, cfg.output_file_abs)
	}
	if cfg.runtime_import == "" {
		cfg.runtime_import = "temple"
	}

	return cfg, false
}

@(private)
quiet_parser_handler :: proc(pos: tokenizer.Pos, msg: string, args: ..any) {
}

infer_package_name :: proc(dir_path: string, exclude_file_abs: string) -> string {
	if os.is_dir(dir_path) {
		w := os.walker_create(dir_path)
		defer os.walker_destroy(&w)

		for info in os.walker_walk(&w) {
			if info.type == .Directory {
				os.walker_skip_dir(&w)
				continue
			}
			if info.type != .Regular || !strings.has_suffix(info.name, ".odin") {
				continue
			}
			if paths_equal(info.fullpath, exclude_file_abs) {
				continue
			}

			src, rerr := os.read_entire_file(info.fullpath, context.temp_allocator)
			if rerr != nil {
				continue
			}

			p := parser.default_parser()
			p.err = quiet_parser_handler
			p.warn = quiet_parser_handler

			no_pos := tokenizer.Pos{}
			file := ast.new(ast.File, no_pos, no_pos)
			file.src = string(src)
			file.fullpath = info.fullpath
			_ = parser.parse_file(&p, file)

			if file.pkg_decl != nil && file.pkg_decl.name != "" {
				return strings.clone(file.pkg_decl.name)
			}
		}
	}

	base := os.base(dir_path)
	if base != "" && base != "." && base != "/" && base != "\\" {
		return fmt.aprintf("%s_gen", base)
	}
	return "temple_gen"
}

cli_fatal :: proc(msg: string, args: ..any) -> ! {
	fmt.eprint("\x1b[0;31mTemple Error:\x1b[0m ")
	fmt.eprintf(msg, ..args)
	fmt.eprint("\n")
	os.exit(1)
}

run_once :: proc(cfg: CLI_Config) -> (watched_files: [dynamic]string, ok: bool) {
	watched_files = make([dynamic]string)

	errs: Error_List
	error_list_init(&errs)
	defer error_list_destroy(&errs)

	fmt.printf("scanning templates in %q\n", cfg.root)
	scan := scan_templates({root = cfg.root}, &errs)
	defer {
		for e in scan.entries {
			delete(e.name)
			delete(e.fullpath)
			delete(e.relpath)
		}
		delete(scan.entries)
		for p in scan.all_files {
			delete(p)
		}
		delete(scan.all_files)
	}

	for p in scan.all_files {
		append(&watched_files, strings.clone(p))
	}

	env: Transpile_Env
	transpile_env_init(&env, &errs, context.temp_allocator)

	results := make([dynamic]Transpiled_Template, context.temp_allocator)
	emitted_names := make(map[string]bool, context.temp_allocator)
	has_dynamic := false
	uses_strings := false
	uses_rt := false
	odin_imports := make([dynamic]Odin_Import, context.temp_allocator)
	seen_bindings := make(map[string]Odin_Import, context.temp_allocator)

	for entry in scan.entries {
		res := transpile_template_entry(&env, entry, context.temp_allocator)
		if res.status == .Skipped || res.status == .Error {
			continue
		}

		append(&results, res)
		emitted_names[res.name] = true

		if res.status == .Dynamic {
			has_dynamic = true
			if res.uses_strings {
				uses_strings = true
			}
			if res.uses_rt {
				uses_rt = true
			}
			for imp in res.odin_imports {
				if existing, exists := seen_bindings[imp.binding]; exists {
					if existing.path != imp.path {
						error_list_add(
							&errs,
							imp.file,
							imp.line,
							imp.col,
							nil,
							"conflicting import alias %q: %q vs %q",
							imp.binding,
							existing.path,
							imp.path,
						)
					}
					continue
				}
				seen_bindings[imp.binding] = imp
				append(&odin_imports, imp)
			}
		}
	}

	seen_watched := make(map[string]bool, context.temp_allocator)
	for p in watched_files {
		seen_watched[normalize_file_key(p, context.temp_allocator)] = true
	}
	for path in env.loaded_files {
		k := normalize_file_key(path, context.temp_allocator)
		if !(k in seen_watched) {
			seen_watched[k] = true
			append(&watched_files, strings.clone(path))
		}
	}

	if len(errs.items) > 0 {
		error_list_print(&errs)
		fmt.eprintf("found %i template(s) with %i error(s); output file was not updated\n", len(scan.entries), len(errs.items))
		return watched_files, false
	}

	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	w := strings.to_writer(&b)

	io.write_string(w, "/* This file is generated by temple - DO NOT EDIT! */\n\n")
	fmt.wprintf(w, "package %s\n", cfg.pkg_name)

	emit_Raw := has_dynamic && !("Raw" in emitted_names)
	emit_raw := has_dynamic && !("raw" in emitted_names)
	emit_safe_url := has_dynamic && !("safe_url" in emitted_names)
	need_rt := uses_rt || emit_Raw || emit_raw || emit_safe_url

	if uses_strings || need_rt || len(odin_imports) > 0 {
		io.write_string(w, "\n")
		if uses_strings {
			fmt.wprintf(w, "import %s \"core:strings\"\n", PKG_STRINGS)
		}
		if need_rt {
			fmt.wprintf(w, "import %s %q\n", PKG_RT, cfg.runtime_import)
		}
		for imp in odin_imports {
			if len(imp.alias) > 0 {
				fmt.wprintf(w, "import %s %s\n", imp.alias, imp.quoted_path)
			} else {
				fmt.wprintf(w, "import %s\n", imp.quoted_path)
			}
		}
	}

	if emit_Raw || emit_raw || emit_safe_url {
		io.write_string(w, "\n")
		if emit_Raw {
			io.write_string(w, "Raw :: __temple_rt.Raw\n")
		}
		if emit_raw {
			io.write_string(w, "raw :: __temple_rt.raw\n")
		}
		if emit_safe_url {
			io.write_string(w, "safe_url :: __temple_rt.safe_url\n")
		}
	}

	for res in results {
		io.write_string(w, "\n")
		io.write_string(w, res.code)
	}

	out_dir := os.dir(cfg.output_file_abs)
	if out_dir != "" && !os.is_dir(out_dir) {
		mkerr := os.make_directory_all(out_dir)
		if mkerr != nil {
			error_list_add(&errs, cfg.output_file_abs, 0, 0, nil, "unable to create output directory %q: %v", out_dir, mkerr)
			error_list_print(&errs)
			return watched_files, false
		}
	}

	generated := strings.to_string(b)
	unchanged := false
	if existing, rerr := os.read_entire_file(cfg.output_file_abs, context.temp_allocator); rerr == nil {
		if string(existing) == generated {
			unchanged = true
		}
	}

	if !unchanged {
		if werr := os.write_entire_file(cfg.output_file_abs, transmute([]byte)generated); werr != nil {
			error_list_add(&errs, cfg.output_file_abs, 0, 0, nil, "unable to write generated file: %v", werr)
			error_list_print(&errs)
			return watched_files, false
		}
	}

	fmt.printf("transpiled %i template(s)\n", len(results))
	return watched_files, true
}
