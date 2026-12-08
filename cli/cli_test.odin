package temple_cli

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

@(test)
test_lexer_delimiters_and_strings :: proc(t: ^testing.T) {
	src := "A{{- \"}}\" -}}{{{ \"}}}\" }}}{#- hidden -#}{% params x, y: int %}{% import str \"core:strings\" %}{% if x == \"%}\" %}ok{% endblock %}"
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
		.Params,
		.Text,
		.Process_Close,
		.Process_Open,
		.Import,
		.Ident,
		.String_Lit,
		.Process_Close,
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
		testing.expect_value(t, strings.trim_space(tokens[10].value), "x, y: int")
		testing.expect_value(t, tokens[14].value, "str")
		testing.expect_value(t, tokens[15].value, "\"core:strings\"")
	}
}

@(test)
test_parser_constructs_and_errors :: proc(t: ^testing.T) {
	src := "{% extends \"base.twig\" %}\n{% import str \"core:strings\" %}\n{% params name: string %}\n{# ignored comment #}\n{% block body -%}\n  Hello {{ name }}\n{% endblock %}"
	p: Parser
	parser_init(&p, src, context.temp_allocator)
	templ := parse(&p)

	testing.expect(t, templ.err == nil, "valid template should parse without error")

	has_extends := false
	has_import := false
	has_params := false
	has_block := false
	for node in templ.content {
		#partial switch d in node.derived {
		case ^Node_Extends:
			has_extends = true
			testing.expect_value(t, d.path.value, "\"base.twig\"")
		case ^Node_Import:
			has_import = true
			al, has_al := d.alias.?
			testing.expect(t, has_al, "expected alias on import")
			if has_al {
				testing.expect_value(t, al.value, "str")
			}
			testing.expect_value(t, d.path.value, "\"core:strings\"")
		case ^Node_Params:
			has_params = true
			testing.expect_value(t, strings.trim_space(d.params.value), "name: string")
		case ^Node_Block:
			has_block = true
			testing.expect_value(t, d.name.value, "body")
			testing.expect(t, len(d.body) >= 2, "block body should contain text and output")
		}
	}
	testing.expect(t, has_extends, "expected Node_Extends")
	testing.expect(t, has_import, "expected Node_Import")
	testing.expect(t, has_params, "expected Node_Params")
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

	dup_params := "{% params a: int %}\n{% params b: int %}"
	p3: Parser
	parser_init(&p3, dup_params, context.temp_allocator)
	dup_templ := parse(&p3)
	testing.expect(t, dup_templ.err != nil, "duplicate params should fail")

	nested_params := "{% if true %}{% params a: int %}{% end %}"
	p4: Parser
	parser_init(&p4, nested_params, context.temp_allocator)
	nested_templ := parse(&p4)
	testing.expect(t, nested_templ.err != nil, "nested params should fail")
}

@(test)
test_template_scanner_and_naming :: proc(t: ^testing.T) {
	testing.expect_value(t, template_relpath_to_ident("index.temple.html", context.temp_allocator), "index")
	testing.expect_value(t, template_relpath_to_ident("users/show.temple.html", context.temp_allocator), "users_show")
	testing.expect_value(t, template_relpath_to_ident("admin/UserProfile.temple.twig", context.temp_allocator), "admin_user_profile")
	testing.expect_value(t, template_relpath_to_ident("blog-posts/edit.temple", context.temp_allocator), "blog_posts_edit")

	tmp_dir, jerr := filepath.join({".", "__tmp_scanner_test"}, context.temp_allocator)
	testing.expect(t, jerr == nil, "join should succeed")
	_ = os.remove_all(tmp_dir)
	mkerr := os.make_directory_all(tmp_dir)
	testing.expect(t, mkerr == nil, "mkdir should succeed")
	defer os.remove_all(tmp_dir)

	users_dir, _ := filepath.join({tmp_dir, "users"}, context.temp_allocator)
	partials_dir, _ := filepath.join({tmp_dir, "_partials"}, context.temp_allocator)
	_ = os.make_directory_all(users_dir)
	_ = os.make_directory_all(partials_dir)

	p_index, _ := filepath.join({tmp_dir, "index.temple.html"}, context.temp_allocator)
	p_show, _ := filepath.join({users_dir, "show.temple.html"}, context.temp_allocator)
	p_base, _ := filepath.join({tmp_dir, "_base.temple.html"}, context.temp_allocator)
	p_partial, _ := filepath.join({partials_dir, "card.temple.html"}, context.temp_allocator)
	p_ignored, _ := filepath.join({tmp_dir, "notes.txt"}, context.temp_allocator)

	_ = os.write_entire_file(p_index, "<h1>hi</h1>")
	_ = os.write_entire_file(p_show, "<h1>show</h1>")
	_ = os.write_entire_file(p_base, "<html></html>")
	_ = os.write_entire_file(p_partial, "<div></div>")
	_ = os.write_entire_file(p_ignored, "ignored")

	errs: Error_List
	error_list_init(&errs, context.temp_allocator)

	res := scan_templates({root = tmp_dir}, &errs, context.temp_allocator)
	testing.expect_value(t, len(errs.items), 0)
	testing.expect_value(t, len(res.entries), 2)
	testing.expect_value(t, len(res.all_files), 4)
	if len(res.entries) == 2 {
		testing.expect_value(t, res.entries[0].name, "index")
		testing.expect_value(t, res.entries[1].name, "users_show")
	}

	p_dup, _ := filepath.join({tmp_dir, "users_show.temple.html"}, context.temp_allocator)
	_ = os.write_entire_file(p_dup, "<h1>dup</h1>")
	errs_dup: Error_List
	error_list_init(&errs_dup, context.temp_allocator)
	_ = scan_templates({root = tmp_dir}, &errs_dup, context.temp_allocator)
	testing.expect(t, len(errs_dup.items) > 0, "duplicate template identifier should fail")
}

@(test)
test_transpiler_errors_and_traces :: proc(t: ^testing.T) {
	tmp_dir, _ := filepath.join({".", "__tmp_trace_test"}, context.temp_allocator)
	_ = os.remove_all(tmp_dir)
	_ = os.make_directory_all(tmp_dir)
	defer os.remove_all(tmp_dir)

	child_path, _ := filepath.join({tmp_dir, "child.temple.twig"}, context.temp_allocator)
	base_path, _ := filepath.join({tmp_dir, "_base.temple.twig"}, context.temp_allocator)

	_ = os.write_entire_file(child_path, "{% extends \"_base.temple.twig\" %}\n{% block unknown %}hi{% end %}")
	_ = os.write_entire_file(base_path, "{% block body %}{% end %}")

	errs: Error_List
	error_list_init(&errs, context.temp_allocator)

	env: Transpile_Env
	transpile_env_init(&env, &errs, context.temp_allocator)

	res1 := transpile_template_entry(&env, Template_Entry{
		name     = "child",
		fullpath = child_path,
		relpath  = "child.temple.twig",
	}, context.temp_allocator)
	testing.expect_value(t, res1.status, Transpile_Status.Error)
	testing.expect(t, len(errs.items) > 0, "should record error diagnostic")

	cycle_a, _ := filepath.join({tmp_dir, "a.temple.twig"}, context.temp_allocator)
	cycle_b, _ := filepath.join({tmp_dir, "_b.temple.twig"}, context.temp_allocator)
	_ = os.write_entire_file(cycle_a, "{% embed \"_b.temple.twig\" %}")
	_ = os.write_entire_file(cycle_b, "{% embed \"a.temple.twig\" %}")

	errs2: Error_List
	error_list_init(&errs2, context.temp_allocator)
	env2: Transpile_Env
	transpile_env_init(&env2, &errs2, context.temp_allocator)

	res2 := transpile_template_entry(&env2, Template_Entry{
		name     = "a",
		fullpath = cycle_a,
		relpath  = "a.temple.twig",
	}, context.temp_allocator)
	testing.expect_value(t, res2.status, Transpile_Status.Error)
	testing.expect(t, len(errs2.items) > 0, "cyclic embed should emit diagnostic")
	if len(errs2.items) > 0 {
		testing.expect(t, len(errs2.items[0].trace) >= 1, "cyclic embed should include embed trace frame")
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

	base_path, _ := filepath.join({views_dir, "_base.temple.html"}, context.temp_allocator)
	index_path, _ := filepath.join({views_dir, "index.temple.html"}, context.temp_allocator)
	_ = os.write_entire_file(base_path, "<html>{% block content %}default{% end %}</html>")
	_ = os.write_entire_file(index_path, "{% extends \"_base.temple.html\" %}\n{% block content %}<h1>Home</h1>{% end %}")

	cfg_static, show_help := parse_cli_args([]string{views_dir})
	defer delete(cfg_static.output_file)
	defer delete(cfg_static.output_file_abs)
	defer delete(cfg_static.pkg_name)

	testing.expect(t, !show_help, "should not show help")
	testing.expect_value(t, os.base(cfg_static.output_file), "temple.odin")
	testing.expect_value(t, cfg_static.pkg_name, "views_gen")

	watched_static, ok_static := run_once(cfg_static)
	defer {
		for p in watched_static {
			delete(p)
		}
		delete(watched_static)
	}
	testing.expect(t, ok_static, "static run_once should succeed")

	static_bytes, srerr := os.read_entire_file(cfg_static.output_file_abs, context.temp_allocator)
	testing.expect(t, srerr == nil, "generated temple.odin should exist")
	static_str := string(static_bytes)
	testing.expect(t, strings.contains(static_str, "index :: `<html><h1>Home</h1></html>`"), "static index should fold to compile-time constant")
	testing.expect(t, !strings.contains(static_str, "import "), "static-only file should emit no imports")

	greet_path, _ := filepath.join({views_dir, "greet.temple.html"}, context.temp_allocator)
	comp_path, _ := filepath.join({views_dir, "components.temple.html"}, context.temp_allocator)
	_ = os.write_entire_file(greet_path, "{% params name: string -%}<h1>{{ name }}</h1>")
	_ = os.write_entire_file(comp_path, "{% macro pill(label: string) -%}<span>{{ label }}</span>{%- end %}")

	watched, ok := run_once(cfg_static)
	defer {
		for p in watched {
			delete(p)
		}
		delete(watched)
	}
	testing.expect(t, ok, "mixed run_once should succeed")

	gen_bytes, rerr := os.read_entire_file(cfg_static.output_file_abs, context.temp_allocator)
	testing.expect(t, rerr == nil, "generated temple.odin should exist")
	gen_str := string(gen_bytes)
	testing.expect(t, strings.contains(gen_str, "package views_gen\n"), "generated file should declare package views_gen")
	testing.expect(t, strings.contains(gen_str, "index :: `<html><h1>Home</h1></html>`"), "index should remain constant")
	testing.expect(t, strings.contains(gen_str, "greet :: proc(name: string, allocator := context.allocator) -> string"), "greet proc should be emitted")
	testing.expect(t, !strings.contains(gen_str, "_base ::"), "_base layout should not be emitted")
	testing.expect(t, !strings.contains(gen_str, "components ::"), "macro-only components should not be emitted")
}
