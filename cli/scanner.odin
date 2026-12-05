package temple_cli

import "core:mem"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

Compile_Call :: struct {
	pos:  tokenizer.Pos,
	type: Call_Type,
}

Call_Type :: union {
	Call_Inline,
	Call_Path,
}

Call_Inline :: struct {
	template: string,
}

Call_Path :: struct {
	fullpath: string,
	relpath:  string,
}

Scan_Options :: struct {
	root:            string,
	target_pkg:      string,
	output_file_abs: string,
	target_dir_abs:  string,
}

Scan_Result :: struct {
	calls:      [dynamic]Compile_Call,
	odin_files: [dynamic]string,
}

Scan_Visitor_Data :: struct {
	allocator:    mem.Allocator,
	dir_path:     string,
	file_path:    string,
	pkg_aliases:  map[string]bool,
	fn_aliases:   map[string]string,
	allow_bare:   bool,
	calls:        ^[dynamic]Compile_Call,
	seen_paths:   ^map[string]string,
	seen_inlines: ^map[string]bool,
	errs:         ^Error_List,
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

scan_compile_calls :: proc(
	opts: Scan_Options,
	errs: ^Error_List,
	allocator := context.allocator,
) -> (
	res: Scan_Result,
) {
	res.calls = make([dynamic]Compile_Call, allocator)
	res.odin_files = make([dynamic]string, allocator)

	abs_root, root_err := os.get_absolute_path(opts.root, context.temp_allocator)
	if root_err != nil {
		error_list_add(errs, opts.root, 0, 0, nil, "unable to resolve scan root %q", opts.root)
		return
	}

	root_info, stat_err := os.stat(abs_root, context.temp_allocator)
	if stat_err != nil {
		error_list_add(errs, abs_root, 0, 0, nil, "unable to stat scan root %q", abs_root)
		return
	}
	if root_info.type != .Directory {
		error_list_add(errs, abs_root, 0, 0, nil, "scan root %q is not a directory", abs_root)
		return
	}

	odin_paths := make([dynamic]string, context.temp_allocator)

	w := os.walker_create(abs_root)
	defer os.walker_destroy(&w)

	for info in os.walker_walk(&w) {
		if info.type == .Directory {
			if info.name == ".git" || info.name == "node_modules" {
				os.walker_skip_dir(&w)
			}
			continue
		}

		if info.type != .Regular || !strings.has_suffix(info.name, ".odin") {
			continue
		}

		if len(opts.output_file_abs) > 0 && paths_equal(info.fullpath, opts.output_file_abs) {
			continue
		}

		append(&odin_paths, strings.clone(info.fullpath, context.temp_allocator))
		append(&res.odin_files, strings.clone(info.fullpath, allocator))
	}

	if err_path, werr := os.walker_error(&w); werr != nil {
		error_list_add(errs, err_path, 0, 0, nil, "directory walk error: %v", werr)
	}

	seen_paths := make(map[string]string, context.temp_allocator)
	seen_inlines := make(map[string]bool, context.temp_allocator)

	for file_path in odin_paths {
		scan_odin_file(file_path, opts, &res.calls, &seen_paths, &seen_inlines, errs, allocator)
	}

	return
}

@(private)
quiet_parser_handler :: proc(pos: tokenizer.Pos, msg: string, args: ..any) {
}

@(private)
scan_odin_file :: proc(
	file_path: string,
	opts: Scan_Options,
	calls: ^[dynamic]Compile_Call,
	seen_paths: ^map[string]string,
	seen_inlines: ^map[string]bool,
	errs: ^Error_List,
	allocator: mem.Allocator,
) {
	context.allocator = context.temp_allocator

	src, read_err := os.read_entire_file(file_path, context.temp_allocator)
	if read_err != nil {
		error_list_add(errs, file_path, 0, 0, nil, "unable to read Odin source file: %v", read_err)
		return
	}

	if strings.trim_space(string(src)) == "" {
		return
	}

	dir_path := os.dir(file_path)

	p := parser.default_parser()
	p.err = quiet_parser_handler
	p.warn = quiet_parser_handler

	no_pos := tokenizer.Pos{}
	pkg := ast.new(ast.Package, no_pos, no_pos)
	pkg.fullpath = dir_path

	file := ast.new(ast.File, no_pos, no_pos)
	file.pkg = pkg
	file.src = string(src)
	file.fullpath = file_path

	_ = parser.parse_file(&p, file)

	vd: Scan_Visitor_Data
	vd.allocator = allocator
	vd.dir_path = dir_path
	vd.file_path = file_path
	vd.pkg_aliases = make(map[string]bool, context.temp_allocator)
	vd.fn_aliases = make(map[string]string, context.temp_allocator)
	vd.calls = calls
	vd.seen_paths = seen_paths
	vd.seen_inlines = seen_inlines
	vd.errs = errs

	if file.pkg_decl != nil && len(opts.target_dir_abs) > 0 {
		if paths_equal(dir_path, opts.target_dir_abs) && file.pkg_decl.name == opts.target_pkg {
			vd.allow_bare = true
		}
	}

	target_dir_base := ""
	if len(opts.target_dir_abs) > 0 {
		target_dir_base = os.base(opts.target_dir_abs)
	}

	for imp in file.imports {
		if imp == nil {
			continue
		}
		unquoted_imp, _, uerr := strconv.unquote_string(imp.relpath.text, context.temp_allocator)
		if uerr != nil {
			continue
		}

		matches := false
		seg := import_last_segment(unquoted_imp)

		if len(opts.target_dir_abs) > 0 && !strings.contains_rune(unquoted_imp, ':') {
			joined, jerr := filepath.join({dir_path, unquoted_imp}, context.temp_allocator)
			if jerr == nil && paths_equal(joined, opts.target_dir_abs) {
				matches = true
			}
		} else if seg == opts.target_pkg || (target_dir_base != "" && seg == target_dir_base) {
			matches = true
		}

		if !matches {
			continue
		}

		if imp.is_using {
			vd.allow_bare = true
		}

		alias_name := imp.name.text
		if alias_name == "_" {
			continue
		}
		if alias_name == "" {
			if opts.target_pkg != "" {
				alias_name = opts.target_pkg
			} else {
				alias_name = seg
			}
		}
		if alias_name != "" {
			vd.pkg_aliases[alias_name] = true
		}
	}

	if !vd.allow_bare && len(vd.pkg_aliases) == 0 {
		return
	}

	for stmt in file.decls {
		if stmt == nil {
			continue
		}
		val_decl, ok := stmt.derived_stmt.(^ast.Value_Decl)
		if !ok || val_decl.is_mutable || len(val_decl.names) != len(val_decl.values) {
			continue
		}
		for name_expr, i in val_decl.names {
			name_ident, nok := name_expr.derived_expr.(^ast.Ident)
			if !nok {
				continue
			}
			val_expr := val_decl.values[i]
			if kind, matched := match_compile_target(val_expr, &vd); matched {
				vd.fn_aliases[name_ident.name] = kind
			}
		}
	}

	v := ast.Visitor{
		data = &vd,
		visit = proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
			if node == nil {
				return nil
			}

			vd := cast(^Scan_Visitor_Data)visitor.data

			#partial switch n in node.derived {
			case ^ast.Call_Expr:
				kind, matched := match_compile_target(n.expr, vd)
				if !matched {
					return visitor
				}

				if len(n.args) != 2 {
					error_list_add(
						vd.errs,
						vd.file_path,
						n.pos.line,
						n.pos.column,
						nil,
						"calls to `%s` expect 2 arguments, got %i",
						kind,
						len(n.args),
					)
					return visitor
				}

				arg0, pok := n.args[0].derived_expr.(^ast.Basic_Lit)
				if !pok || arg0.tok.kind != .String {
					error_list_add(
						vd.errs,
						vd.file_path,
						n.pos.line,
						n.pos.column,
						nil,
						"the first argument of `%s` must be a string literal",
						kind,
					)
					return visitor
				}

				unquoted, _, uerr := strconv.unquote_string(arg0.tok.text, context.temp_allocator)
				if uerr != nil {
					error_list_add(
						vd.errs,
						vd.file_path,
						arg0.pos.line,
						arg0.pos.column,
						nil,
						"invalid string literal in `%s`: %v",
						kind,
						uerr,
					)
					return visitor
				}

				c: Compile_Call
				c.pos = arg0.pos
				c.pos.file = strings.clone(vd.file_path, vd.allocator)

				switch kind {
				case "compiled":
					joined, jerr := filepath.join({vd.dir_path, unquoted}, context.temp_allocator)
					if jerr != nil {
						error_list_add(
							vd.errs,
							vd.file_path,
							arg0.pos.line,
							arg0.pos.column,
							nil,
							"unable to resolve template path %q",
							unquoted,
						)
						return visitor
					}
					cleaned, cerr := filepath.clean(joined, context.temp_allocator)
					fullpath := cleaned if cerr == nil else joined

					if existing_full, exists := vd.seen_paths[unquoted]; exists {
						if !paths_equal(existing_full, fullpath) {
							error_list_add(
								vd.errs,
								vd.file_path,
								arg0.pos.line,
								arg0.pos.column,
								nil,
								"duplicate template identifier %q resolves to different files (%q vs %q)",
								unquoted,
								existing_full,
								fullpath,
							)
						}
						return visitor
					}
					vd.seen_paths[strings.clone(unquoted, context.temp_allocator)] = strings.clone(fullpath, context.temp_allocator)

					cp: Call_Path
					cp.relpath = strings.clone(unquoted, vd.allocator)
					cp.fullpath = strings.clone(fullpath, vd.allocator)
					c.type = cp

				case "compiled_inline":
					if unquoted in vd.seen_inlines {
						return visitor
					}
					vd.seen_inlines[strings.clone(unquoted, context.temp_allocator)] = true

					ci: Call_Inline
					ci.template = strings.clone(unquoted, vd.allocator)
					c.type = ci
				}

				append(vd.calls, c)
			}

			return visitor
		},
	}

	ast.walk(&v, file)
}

@(private)
match_compile_target :: proc(expr: ^ast.Expr, vd: ^Scan_Visitor_Data) -> (kind: string, ok: bool) {
	if expr == nil {
		return "", false
	}

	#partial switch e in expr.derived_expr {
	case ^ast.Selector_Expr:
		ident, iok := e.expr.derived_expr.(^ast.Ident)
		if !iok || e.field == nil {
			return "", false
		}
		if !(ident.name in vd.pkg_aliases) {
			return "", false
		}
		if e.field.name == "compiled" || e.field.name == "compiled_inline" {
			return e.field.name, true
		}

	case ^ast.Ident:
		if mapped, exists := vd.fn_aliases[e.name]; exists {
			return mapped, true
		}
		if vd.allow_bare && (e.name == "compiled" || e.name == "compiled_inline") {
			return e.name, true
		}
	}

	return "", false
}
