package temple_cli

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

@(test)
test_lexer_delimiters_and_strings :: proc(t: ^testing.T) {
	src := "A{{- \"}}\" -}}{{{ \"}}}\" }}}{#- hidden -#}{% if x == \"%}\" %}ok{% endblock %}"
	l: Lexer
	lexer_init(&l, src)

	expected := []Token_Type{
		.Text,
		.Output_Open,
		.Text,
		.Output_Close,
		.Raw_Output_Open,
		.Text,
		.Raw_Output_Close,
		.Comment,
		.Process_Open,
		.If,
		.Text,
		.Process_Close,
		.Text,
		.Process_Open,
		.EndBlock,
		.Process_Close,
		.EOF,
	}

	tokens := make([dynamic]Token, context.temp_allocator)
	for {
		tok := lexer_next(&l)
		append(&tokens, tok)
		if tok.type == .EOF {
			break
		}
	}

	testing.expect_value(t, len(tokens), len(expected))
	if len(tokens) == len(expected) {
		for exp, i in expected {
			testing.expect_value(t, tokens[i].type, exp)
		}
		testing.expect(t, tokens[1].trim_left, "Output_Open should have trim_left")
		testing.expect(t, tokens[3].trim_right, "Output_Close should have trim_right")
		testing.expect(t, tokens[7].trim_left && tokens[7].trim_right, "Comment should have both trim flags")
		testing.expect_value(t, strings.trim_space(tokens[2].value), "\"}}\"")
		testing.expect_value(t, strings.trim_space(tokens[5].value), "\"}}}\"")
	}
}

@(test)
test_parser_constructs_and_errors :: proc(t: ^testing.T) {
	src := "{% extends \"base.twig\" %}\n{# ignored comment #}\n{% block body -%}\n  Hello {{ this.name }}\n{% endblock %}"
	p: Parser
	parser_init(&p, src, context.temp_allocator)
	templ := parse(&p)

	testing.expect(t, templ.err == nil, "valid template should parse without error")

	has_extends := false
	has_block := false
	for node in templ.content {
		#partial switch d in node.derived {
		case ^Node_Extends:
			has_extends = true
			testing.expect_value(t, d.path.value, "\"base.twig\"")
		case ^Node_Block:
			has_block = true
			testing.expect_value(t, d.name.value, "body")
			testing.expect(t, len(d.body) >= 2, "block body should contain text and output")
		}
	}
	testing.expect(t, has_extends, "expected Node_Extends")
	testing.expect(t, has_block, "expected Node_Block")

	bad_src := "line1\n{% block main %}\nline3"
	p2: Parser
	parser_init(&p2, bad_src, context.temp_allocator)
	bad_templ := parse(&p2)
	err, has_err := bad_templ.err.?
	testing.expect(t, has_err, "unclosed block should return parser error")
	if has_err {
		testing.expect_value(t, err.pos.line, 1)
		testing.expect_value(t, err.pos.col, 0)
	}
}

@(test)
test_ast_scanner_multiline_and_aliases :: proc(t: ^testing.T) {
	tmp_dir, jerr := filepath.join({".", "__tmp_scanner_test"}, context.temp_allocator)
	testing.expect(t, jerr == nil, "join should succeed")
	_ = os.remove_all(tmp_dir)
	mkerr := os.make_directory_all(tmp_dir)
	testing.expect(t, mkerr == nil, "mkdir should succeed")
	defer os.remove_all(tmp_dir)

	src := `package app

import t "temple"

c :: t.compiled

Page :: struct {
	title: string,
}

register :: proc(x: t.Compiled(Page)) {}

init :: proc() {
	_ = t.compiled(
		// comment inside call
		"views/home.temple.twig",
		struct {
			items: []struct {
				id: int,
			},
		},
	)
	_ = c("views/home.temple.twig", Page)
	register(
		t.compiled_inline(
			` + "`<p>{{ this.title }}</p>`" + `,
			Page,
		),
	)
}
`
	file_path, _ := filepath.join({tmp_dir, "app.odin"}, context.temp_allocator)
	werr := os.write_entire_file(file_path, transmute([]byte)src)
	testing.expect(t, werr == nil, "writing temp odin file should succeed")

	errs: Error_List
	error_list_init(&errs, context.temp_allocator)

	opts := Scan_Options{
		root       = tmp_dir,
		target_pkg = "temple",
	}
	res := scan_compile_calls(opts, &errs, context.temp_allocator)
	testing.expect_value(t, len(errs.items), 0)
	testing.expect_value(t, len(res.calls), 2)
}

@(test)
test_transpiler_errors_and_traces :: proc(t: ^testing.T) {
	tmp_dir, _ := filepath.join({".", "__tmp_trace_test"}, context.temp_allocator)
	_ = os.remove_all(tmp_dir)
	_ = os.make_directory_all(tmp_dir)
	defer os.remove_all(tmp_dir)

	child_path, _ := filepath.join({tmp_dir, "child.twig"}, context.temp_allocator)
	base_path, _ := filepath.join({tmp_dir, "base.twig"}, context.temp_allocator)

	_ = os.write_entire_file(child_path, "{% extends \"base.twig\" %}\n{% block unknown %}hi{% end %}")
	_ = os.write_entire_file(base_path, "{% block body %}{% end %}")

	errs: Error_List
	error_list_init(&errs, context.temp_allocator)

	env: Transpile_Env
	transpile_env_init(&env, &errs, context.temp_allocator)

	call := Compile_Call{
		pos = {file = "main.odin", line = 10, column = 5},
		type = Call_Path{
			fullpath = child_path,
			relpath  = "child.twig",
		},
	}

	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	ok := transpile_compile_call(strings.to_writer(&b), &env, call, context.temp_allocator)
	testing.expect(t, !ok, "unknown block override should fail")
	testing.expect(t, len(errs.items) > 0, "should record error diagnostic")
	if len(errs.items) > 0 {
		testing.expect(t, len(errs.items[0].trace) >= 1, "should include call-site trace frame")
	}

	cycle_a, _ := filepath.join({tmp_dir, "a.twig"}, context.temp_allocator)
	cycle_b, _ := filepath.join({tmp_dir, "b.twig"}, context.temp_allocator)
	_ = os.write_entire_file(cycle_a, "{% embed \"b.twig\" %}")
	_ = os.write_entire_file(cycle_b, "{% embed \"a.twig\" %}")

	errs2: Error_List
	error_list_init(&errs2, context.temp_allocator)
	env2: Transpile_Env
	transpile_env_init(&env2, &errs2, context.temp_allocator)

	call2 := Compile_Call{
		pos = {file = "main.odin", line = 12, column = 1},
		type = Call_Path{
			fullpath = cycle_a,
			relpath  = "a.twig",
		},
	}

	b2: strings.Builder
	strings.builder_init(&b2, context.temp_allocator)
	ok2 := transpile_compile_call(strings.to_writer(&b2), &env2, call2, context.temp_allocator)
	testing.expect(t, !ok2, "cyclic embed should fail")
	testing.expect(t, len(errs2.items) > 0, "cyclic embed should emit diagnostic")
	if len(errs2.items) > 0 {
		testing.expect(t, len(errs2.items[0].trace) >= 2, "cyclic embed should include embed trace frames")
	}
}

@(test)
test_cli_project_structure_and_default_pkg :: proc(t: ^testing.T) {
	tmp_dir, _ := filepath.join({".", "__tmp_cli_struct_test"}, context.temp_allocator)
	_ = os.remove_all(tmp_dir)
	src_dir, _ := filepath.join({tmp_dir, "src"}, context.temp_allocator)
	views_dir, _ := filepath.join({src_dir, "views"}, context.temp_allocator)
	_ = os.make_directory_all(views_dir)
	defer os.remove_all(tmp_dir)

	view_path, _ := filepath.join({views_dir, "home.temple.html"}, context.temp_allocator)
	_ = os.write_entire_file(view_path, "<h1>{{ this.title }}</h1>")

	main_path, _ := filepath.join({src_dir, "main.odin"}, context.temp_allocator)
	main_src := `package main

import "views"
import "shared:temple"

Data :: struct {
	title: string,
}

render_home :: proc() -> string {
	tmpl := views_gen.compiled("views/home.temple.html", Data)
	out, _ := temple.render_to_string(tmpl, Data{title = "Hello"})
	return out
}
`
	_ = os.write_entire_file(main_path, transmute([]byte)main_src)

	cfg, show_help := parse_cli_args([]string{src_dir, fmt.tprintf("-out:%s", views_dir)})
	defer delete(cfg.output_file)
	defer delete(cfg.output_file_abs)
	defer delete(cfg.pkg_name)

	testing.expect(t, !show_help, "should not show help")
	testing.expect_value(t, os.base(cfg.output_file), "temple.odin")
	testing.expect_value(t, cfg.pkg_name, "views_gen")
	testing.expect_value(t, cfg.runtime_import, "temple")

	watched, ok := run_once(cfg)
	defer {
		for p in watched {
			delete(p)
		}
		delete(watched)
	}
	testing.expect(t, ok, "run_once should succeed")

	gen_bytes, rerr := os.read_entire_file(cfg.output_file_abs, context.temp_allocator)
	testing.expect(t, rerr == nil, "generated temple.odin should exist")
	gen_str := string(gen_bytes)
	testing.expect(t, strings.contains(gen_str, "package views_gen\n"), "generated file should declare package views_gen")
	testing.expect(t, strings.contains(gen_str, `when path == "views/home.temple.html"`), "generated file should include home.temple.html")

	cfg_override, _ := parse_cli_args([]string{fmt.tprintf("-root:%s", src_dir), fmt.tprintf("-out:%s/custom.odin", views_dir), "-pkg:custom_views"})
	defer delete(cfg_override.output_file_abs)
	testing.expect_value(t, cfg_override.pkg_name, "custom_views")
}
