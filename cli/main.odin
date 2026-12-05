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
	fmt.println("  temple_cli [root] -out:<file_or_dir> [-pkg:<name>] [-runtime:<import>] [-watch] [-poll-ms:<ms>]")
	fmt.println("")
	fmt.println("Flags:")
	fmt.println("  -root:<dir>        Project root to scan for Odin files (default: \".\")")
	fmt.println("  -out:<path>        Output .odin file or directory (writes temple.odin if dir)")
	fmt.println("  -pkg:<name>        Package declaration for generated file (default: <dir>_gen)")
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
		cli_fatal("missing output path: pass -out:<file_or_dir>")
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
		cfg.output_file = out_arg
	}

	abs_out, aerr := os.get_absolute_path(cfg.output_file, context.allocator)
	if aerr != nil {
		cleaned, cerr := filepath.clean(cfg.output_file)
		cfg.output_file_abs = cleaned if cerr == nil else cfg.output_file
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

	scan_opts := Scan_Options{
		root            = cfg.root,
		target_pkg      = cfg.pkg_name,
		output_file_abs = cfg.output_file_abs,
		target_dir_abs  = cfg.target_dir_abs,
	}

	fmt.printf("looking for compile calls in %q\n", cfg.root)
	scan := scan_compile_calls(scan_opts, &errs)
	defer {
		for p in scan.odin_files {
			delete(p)
		}
		delete(scan.odin_files)
		for c in scan.calls {
			delete(c.pos.file)
			switch ct in c.type {
			case Call_Path:
				delete(ct.fullpath)
				delete(ct.relpath)
			case Call_Inline:
				delete(ct.template)
			}
		}
		delete(scan.calls)
	}

	for p in scan.odin_files {
		append(&watched_files, strings.clone(p))
	}

	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	w := strings.to_writer(&b)

	env: Transpile_Env
	transpile_env_init(&env, &errs, context.temp_allocator)

	write_generated_file_header(w, cfg)

	good_calls := 0
	for c in scan.calls {
		call_buf: strings.Builder
		strings.builder_init(&call_buf, context.temp_allocator)
		call_w := strings.to_writer(&call_buf)

		if transpile_compile_call(call_w, &env, c, context.temp_allocator) {
			if good_calls > 0 {
				io.write_string(w, " else ")
			}
			io.write_string(w, strings.to_string(call_buf))
			good_calls += 1
		}
	}

	write_generated_file_footer(w, good_calls > 0)

	for path in env.loaded_files {
		append(&watched_files, strings.clone(path))
	}

	if len(errs.items) > 0 {
		error_list_print(&errs)
		fmt.eprintf("found %i compile calls with %i error(s); output file was not updated\n", len(scan.calls), len(errs.items))
		return watched_files, false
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

	fmt.printf("found %i compile calls of which %i were successfully compiled\n", len(scan.calls), good_calls)
	return watched_files, true
}

write_generated_file_header :: proc(w: io.Writer, cfg: CLI_Config) {
	io.write_string(w, "/* This file is generated by temple - DO NOT EDIT! */\n\n")
	fmt.wprintf(w, "package %s\n\n", cfg.pkg_name)
	io.write_string(w, "import __temple_io \"core:io\"\n")
	fmt.wprintf(w, "import __temple_rt %q\n", cfg.runtime_import)

	io.write_string(w, "\ncompiled_inline :: compiled\n\n")
	io.write_string(w, "compiled :: proc($path: string, $T: typeid) -> __temple_rt.Compiled(T) {\n")
	io.write_string(w, "\tRaw :: __temple_rt.Raw\n")
	io.write_string(w, "\traw :: __temple_rt.raw\n")
	io.write_string(w, "\tsafe_url :: __temple_rt.safe_url\n\n")
}

write_generated_file_footer :: proc(w: io.Writer, has_calls: bool) {
	if has_calls {
		io.write_string(w, " else {\n\t\t#panic(\"undefined template \\\"\" + path + \"\\\" did you run the temple transpiler?\")\n\t}\n}\n")
	} else {
		io.write_string(w, "\t#panic(\"undefined template \\\"\" + path + \"\\\" did you run the temple transpiler?\")\n}\n")
	}
}
