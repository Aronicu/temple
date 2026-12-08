package temple_cli

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

ws :: io.write_string

PKG_STRINGS :: "__temple_strings"
PKG_RT      :: "__temple_rt"
VAR_BUILDER :: "__temple_builder"
ARG_B       :: "__temple_b"

Odin_Import :: struct {
	alias:       string,
	path:        string,
	quoted_path: string,
	binding:     string,
	file:        string,
	line:        int,
	col:         int,
}

Transpile_Status :: enum {
	Error,
	Skipped,
	Static,
	Dynamic,
}

Transpiled_Template :: struct {
	status:       Transpile_Status,
	name:         string,
	code:         string,
	uses_strings: bool,
	uses_rt:      bool,
	odin_imports: [dynamic]Odin_Import,
}

Transpile_Env :: struct {
	allocator:    mem.Allocator,
	errs:         ^Error_List,
	trace:        [dynamic]Trace_Frame,
	active_files: map[string]bool,
	loaded_files: map[string]bool,
	parsed_cache: map[string]Template,
}

Layout_Layer :: struct {
	templ: Template,
	file:  string,
}

Block_Layer :: struct {
	node: ^Node_Block,
	file: string,
}

Active_Block :: struct {
	name:  string,
	depth: int,
}

Macro_Def :: struct {
	node: ^Node_Macro,
	file: string,
}

Transpiler :: struct {
	allocator:     mem.Allocator,
	w:             io.Writer,
	indent:        string,
	indented:      int,
	approx_bytes:  int,
	uses_rt:       bool,
	env:           ^Transpile_Env,
	current_file:  string,
	block_chains:  map[string][dynamic]Block_Layer,
	active_blocks: [dynamic]Active_Block,
	macros:        map[string]Macro_Def,
	macro_order:   [dynamic]string,
	macro_approx:  map[string]int,
	odin_imports:  [dynamic]Odin_Import,
}

transpile_env_init :: proc(
	env: ^Transpile_Env,
	errs: ^Error_List,
	allocator := context.allocator,
) {
	env.allocator = allocator
	env.errs = errs
	env.trace = make([dynamic]Trace_Frame, allocator)
	env.active_files = make(map[string]bool, allocator)
	env.loaded_files = make(map[string]bool, allocator)
	env.parsed_cache = make(map[string]Template, allocator)
}

normalize_file_key :: proc(path: string, allocator := context.temp_allocator) -> string {
	cleaned, err := filepath.clean(path, allocator)
	res := cleaned if err == nil else strings.clone(path, allocator)
	when ODIN_OS == .Windows {
		return strings.to_lower(res, allocator)
	} else {
		return res
	}
}

resolve_relative_template :: proc(
	base_file: string,
	quoted_path: string,
	allocator := context.temp_allocator,
) -> (
	fullpath: string,
	ok: bool,
) {
	unquoted, _, uerr := strconv.unquote_string(quoted_path, context.temp_allocator)
	if uerr != nil {
		return "", false
	}

	dir := os.dir(base_file)
	if dir == "" {
		dir = "."
	}
	joined, jerr := filepath.join({dir, unquoted}, context.temp_allocator)
	if jerr != nil {
		return "", false
	}
	cleaned, cerr := filepath.clean(joined, allocator)
	if cerr != nil {
		return strings.clone(joined, allocator), true
	}
	return cleaned, true
}

load_template_file :: proc(
	env: ^Transpile_Env,
	path: string,
	err_file: string,
	err_line: int,
	err_col: int,
) -> (
	templ: Template,
	abs_path: string,
	ok: bool,
) {
	abs, aerr := os.get_absolute_path(path, env.allocator)
	abs_path = abs if aerr == nil else strings.clone(path, env.allocator)
	key := normalize_file_key(abs_path, env.allocator)
	env.loaded_files[key] = true

	if cached, found := env.parsed_cache[key]; found {
		return cached, abs_path, true
	}

	data, rerr := os.read_entire_file(abs_path, env.allocator)
	if rerr != nil {
		error_list_add(
			env.errs,
			err_file,
			err_line,
			err_col,
			env.trace[:],
			"unable to read template file %q: %v",
			abs_path,
			rerr,
		)
		return {}, abs_path, false
	}

	p: Parser
	parser_init(&p, data, env.allocator)
	templ = parse(&p)
	if err, has_err := templ.err.?; has_err {
		error_list_add(
			env.errs,
			abs_path,
			err.pos.line + 1,
			err.pos.col + 1,
			env.trace[:],
			"%s",
			err.msg,
		)
		return {}, abs_path, false
	}

	env.parsed_cache[key] = templ
	return templ, abs_path, true
}

init_transpiler :: proc(t: ^Transpiler, env: ^Transpile_Env, file: string, allocator: mem.Allocator) {
	t.allocator = allocator
	t.indent = "\t"
	t.env = env
	t.current_file = file
	t.block_chains = make(map[string][dynamic]Block_Layer, allocator)
	t.active_blocks = make([dynamic]Active_Block, allocator)
	t.macros = make(map[string]Macro_Def, allocator)
	t.macro_order = make([dynamic]string, allocator)
	t.macro_approx = make(map[string]int, allocator)
	t.odin_imports = make([dynamic]Odin_Import, allocator)
}

indent :: proc(t: ^Transpiler) {
	t.indented += 1
}

dedent :: proc(t: ^Transpiler) {
	t.indented -= 1
}

write_newline :: proc(t: ^Transpiler) {
	ws(t.w, "\n")
	write_indent(t)
}

write_indent :: proc(t: ^Transpiler) {
	for _ in 0 ..< t.indented {
		ws(t.w, t.indent)
	}
}

is_template_import :: proc(node: ^Node_Import) -> bool {
	if node.alias != nil {
		return false
	}
	unquoted, _, uerr := strconv.unquote_string(node.path.value, context.temp_allocator)
	if uerr != nil {
		return false
	}
	return strings.contains(unquoted, ".temple") || strings.has_suffix(unquoted, ".twig") || strings.has_suffix(unquoted, ".html")
}

is_macro_only_template :: proc(templ: Template) -> bool {
	has_macro := false
	for node in templ.content {
		switch d in node.derived {
		case ^Node_Macro:
			has_macro = true
		case ^Node_Import:
		case ^Node_Text:
			if strings.trim_space(d.text.value) != "" {
				return false
			}
		case ^Node_Output, ^Node_If, ^Node_For, ^Node_Embed, ^Node_Extends, ^Node_Block, ^Node_Super, ^Node_Call, ^Node_Params:
			return false
		}
	}
	return has_macro
}

strip_outer_parens :: proc(raw: string) -> string {
	s := strings.trim_space(raw)
	if len(s) < 2 || s[0] != '(' || s[len(s) - 1] != ')' {
		return s
	}

	depth := 0
	in_quote: byte = 0
	escaped := false

	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if in_quote != 0 {
			if in_quote == '`' {
				if c == '`' {
					in_quote = 0
				}
			} else {
				if escaped {
					escaped = false
				} else if c == '\\' {
					escaped = true
				} else if c == in_quote {
					in_quote = 0
				}
			}
			continue
		}

		if c == '"' || c == '\'' || c == '`' {
			in_quote = c
			continue
		}

		if c == '(' {
			depth += 1
		} else if c == ')' {
			depth -= 1
			if depth == 0 && i < len(s) - 1 {
				return s
			}
		}
	}

	if depth == 0 {
		return strings.trim_space(s[1:len(s) - 1])
	}
	return s
}

clean_params_string :: proc(raw: string) -> string {
	s := strip_outer_parens(raw)
	s = strings.trim_right(s, " \t\r\n,")
	return strings.trim_space(s)
}

params_has_name :: proc(params: string, target: string) -> bool {
	if len(params) == 0 {
		return false
	}

	depth := 0
	in_quote: byte = 0
	escaped := false
	seg_start := 0

	for i := 0; i <= len(params); i += 1 {
		at_end := i == len(params)
		c: byte = 0 if at_end else params[i]

		if !at_end && in_quote != 0 {
			if in_quote == '`' {
				if c == '`' {
					in_quote = 0
				}
			} else {
				if escaped {
					escaped = false
				} else if c == '\\' {
					escaped = true
				} else if c == in_quote {
					in_quote = 0
				}
			}
			continue
		}

		if !at_end {
			if c == '"' || c == '\'' || c == '`' {
				in_quote = c
				continue
			}
			if c == '(' || c == '[' || c == '{' {
				depth += 1
				continue
			}
			if c == ')' || c == ']' || c == '}' {
				if depth > 0 {
					depth -= 1
				}
				continue
			}
		}

		if at_end || (c == ',' && depth == 0) {
			seg := strings.trim_space(params[seg_start:i])
			seg_start = i + 1
			if len(seg) == 0 {
				continue
			}

			colon_idx := -1
			d2 := 0
			q2: byte = 0
			esc2 := false
			for j := 0; j < len(seg); j += 1 {
				sc := seg[j]
				if q2 != 0 {
					if q2 == '`' {
						if sc == '`' {
							q2 = 0
						}
					} else {
						if esc2 {
							esc2 = false
						} else if sc == '\\' {
							esc2 = true
						} else if sc == q2 {
							q2 = 0
						}
					}
					continue
				}
				if sc == '"' || sc == '\'' || sc == '`' {
					q2 = sc
					continue
				}
				if sc == '(' || sc == '[' || sc == '{' {
					d2 += 1
					continue
				}
				if sc == ')' || sc == ']' || sc == '}' {
					if d2 > 0 {
						d2 -= 1
					}
					continue
				}
				if sc == ':' && d2 == 0 {
					colon_idx = j
					break
				}
			}

			lhs := seg if colon_idx < 0 else seg[:colon_idx]
			lhs = strings.trim_space(lhs)
			if strings.has_prefix(lhs, "using ") || strings.has_prefix(lhs, "using\t") {
				lhs = strings.trim_space(lhs[5:])
			}
			if lhs == target {
				return true
			}
		}
	}

	return false
}

write_odin_string_const :: proc(w: io.Writer, content: string) {
	if strings.index_byte(content, '\r') >= 0 || strings.index_byte(content, 0) >= 0 {
		io.write_quoted_string(w, content)
		return
	}

	if strings.index_byte(content, '`') < 0 {
		io.write_byte(w, '`')
		ws(w, content)
		io.write_byte(w, '`')
		return
	}

	first := true
	i := 0
	for i < len(content) {
		if !first {
			ws(w, " + ")
		}
		first = false

		if content[i] == '`' {
			io.write_byte(w, '"')
			for i < len(content) && content[i] == '`' {
				io.write_byte(w, '`')
				i += 1
			}
			io.write_byte(w, '"')
		} else {
			start := i
			for i < len(content) && content[i] != '`' {
				i += 1
			}
			io.write_byte(w, '`')
			ws(w, content[start:i])
			io.write_byte(w, '`')
		}
	}

	if first {
		ws(w, "``")
	}
}

cleanup_layout_chain :: proc(env: ^Transpile_Env, pushed_keys: [dynamic]string, pushed_traces: int) {
	for _ in 0 ..< pushed_traces {
		pop(&env.trace)
	}
	for k in pushed_keys {
		delete_key(&env.active_files, k)
	}
}

resolve_layout_chain :: proc(
	t: ^Transpiler,
	templ: Template,
	file: string,
) -> (
	layers: [dynamic]Layout_Layer,
	pushed_keys: [dynamic]string,
	pushed_traces: int,
	params_str: string,
	ok: bool,
) {
	layers = make([dynamic]Layout_Layer, t.allocator)
	append(&layers, Layout_Layer{templ = templ, file = file})
	pushed_keys = make([dynamic]string, t.allocator)

	curr_templ := templ
	curr_file := file
	for {
		ext_node: ^Node_Extends = nil
		for node in curr_templ.content {
			if d, is_ext := node.derived.(^Node_Extends); is_ext {
				ext_node = d
				break
			}
		}
		if ext_node == nil {
			break
		}

		parent_path, rok := resolve_relative_template(curr_file, ext_node.path.value, t.allocator)
		if !rok {
			error_list_add(
				t.env.errs,
				curr_file,
				ext_node.open.pos.line + 1,
				ext_node.open.pos.col + 1,
				t.env.trace[:],
				"invalid extends path %s",
				ext_node.path.value,
			)
			return
		}

		parent_key := normalize_file_key(parent_path, t.allocator)
		if parent_key in t.env.active_files {
			error_list_add(
				t.env.errs,
				curr_file,
				ext_node.open.pos.line + 1,
				ext_node.open.pos.col + 1,
				t.env.trace[:],
				"cyclic template extends detected for %q",
				parent_path,
			)
			return
		}

		append(&t.env.trace, Trace_Frame{
			kind = .Extends,
			file = curr_file,
			line = ext_node.open.pos.line + 1,
			col  = ext_node.open.pos.col + 1,
		})
		pushed_traces += 1

		t.env.active_files[parent_key] = true
		append(&pushed_keys, parent_key)

		parent_templ, parent_abs, lok := load_template_file(
			t.env,
			parent_path,
			curr_file,
			ext_node.open.pos.line + 1,
			ext_node.open.pos.col + 1,
		)
		if !lok {
			return
		}

		append(&layers, Layout_Layer{templ = parent_templ, file = parent_abs})
		curr_templ = parent_templ
		curr_file = parent_abs
	}

	root_idx := len(layers) - 1
	root_layer := layers[root_idx]

	known_blocks := make(map[string]bool, t.allocator)
	collect_blocks_recursive(t, root_layer.templ.content[:], root_layer.file, &known_blocks)

	for i := root_idx - 1; i >= 0; i -= 1 {
		layer := layers[i]
		seen_in_layer := make(map[string]bool, t.allocator)
		newly_declared := make([dynamic]string, t.allocator)
		for node in layer.templ.content {
			switch d in node.derived {
			case ^Node_Extends, ^Node_Macro, ^Node_Import, ^Node_Params:
			case ^Node_Text:
				if strings.trim_space(d.text.value) != "" {
					error_list_add(
						t.env.errs,
						layer.file,
						d.text.pos.line + 1,
						d.text.pos.col + 1,
						t.env.trace[:],
						"non-whitespace content outside of blocks is not allowed in an extending template",
					)
				}
			case ^Node_Block:
				if d.name.value in seen_in_layer {
					error_list_add(
						t.env.errs,
						layer.file,
						d.open.pos.line + 1,
						d.open.pos.col + 1,
						t.env.trace[:],
						"duplicate block %q in template",
						d.name.value,
					)
				}
				seen_in_layer[d.name.value] = true
				if !(d.name.value in known_blocks) {
					error_list_add(
						t.env.errs,
						layer.file,
						d.open.pos.line + 1,
						d.open.pos.col + 1,
						t.env.trace[:],
						"block %q does not exist in parent layout %q",
						d.name.value,
						layers[i + 1].file,
					)
				}
				collect_nested_block_names(t, d.body[:], layer.file, &newly_declared)
			case ^Node_Output:
				error_list_add(
					t.env.errs,
					layer.file,
					d.open.pos.line + 1,
					d.open.pos.col + 1,
					t.env.trace[:],
					"output tag outside of blocks is not allowed in an extending template",
				)
			case ^Node_If:
				error_list_add(
					t.env.errs,
					layer.file,
					d._if.start.open.pos.line + 1,
					d._if.start.open.pos.col + 1,
					t.env.trace[:],
					"if statement outside of blocks is not allowed in an extending template",
				)
			case ^Node_For:
				error_list_add(
					t.env.errs,
					layer.file,
					d.start.open.pos.line + 1,
					d.start.open.pos.col + 1,
					t.env.trace[:],
					"for loop outside of blocks is not allowed in an extending template",
				)
			case ^Node_Embed:
				error_list_add(
					t.env.errs,
					layer.file,
					d.open.pos.line + 1,
					d.open.pos.col + 1,
					t.env.trace[:],
					"embed tag outside of blocks is not allowed in an extending template",
				)
			case ^Node_Super:
				error_list_add(
					t.env.errs,
					layer.file,
					d.open.pos.line + 1,
					d.open.pos.col + 1,
					t.env.trace[:],
					"\"super\" can only be used inside a block",
				)
			case ^Node_Call:
				error_list_add(
					t.env.errs,
					layer.file,
					d.open.pos.line + 1,
					d.open.pos.col + 1,
					t.env.trace[:],
					"macro call outside of blocks is not allowed in an extending template",
				)
			}
		}
		for name in newly_declared {
			known_blocks[name] = true
		}
	}

	for i := 0; i < root_idx; i += 1 {
		layer := layers[i]
		register_child_blocks(t, layer.templ.content[:], layer.file)
	}

	register_root_blocks(t, root_layer.templ.content[:], root_layer.file)

	param_parts := make([dynamic]string, t.allocator)
	#reverse for layer in layers {
		collect_macros_and_imports(t, layer.templ, layer.file)
		for node in layer.templ.content {
			if pnode, is_params := node.derived.(^Node_Params); is_params {
				cleaned := clean_params_string(pnode.params.value)
				if len(cleaned) > 0 {
					append(&param_parts, cleaned)
				}
			}
		}
	}

	if len(param_parts) > 0 {
		params_str = strings.join(param_parts[:], ", ", t.allocator)
	}
	ok = true
	return
}

try_fold_static :: proc(t: ^Transpiler, nodes: []Node, file: string, out: ^strings.Builder) -> bool {
	for node in nodes {
		switch d in node.derived {
		case ^Node_Text:
			strings.write_string(out, d.text.value)
		case ^Node_Extends, ^Node_Import, ^Node_Macro, ^Node_Params:
			continue
		case ^Node_Block:
			chain, ok := t.block_chains[d.name.value]
			if !ok || len(chain) == 0 {
				continue
			}
			append(&t.active_blocks, Active_Block{name = d.name.value, depth = 0})
			folded := try_fold_static(t, chain[0].node.body[:], chain[0].file, out)
			pop(&t.active_blocks)
			if !folded {
				return false
			}
		case ^Node_Super:
			if len(t.active_blocks) == 0 {
				return false
			}
			top := t.active_blocks[len(t.active_blocks) - 1]
			chain, ok := t.block_chains[top.name]
			next_depth := top.depth + 1
			if !ok || next_depth >= len(chain) {
				return false
			}
			append(&t.active_blocks, Active_Block{name = top.name, depth = next_depth})
			folded := try_fold_static(t, chain[next_depth].node.body[:], chain[next_depth].file, out)
			pop(&t.active_blocks)
			if !folded {
				return false
			}
		case ^Node_Embed:
			if d.with != nil {
				return false
			}
			child_path, rok := resolve_relative_template(file, d.path.value, t.allocator)
			if !rok {
				return false
			}
			child_key := normalize_file_key(child_path, t.allocator)
			if child_key in t.env.active_files {
				return false
			}
			append(&t.env.trace, Trace_Frame{
				kind = .Embed,
				file = file,
				line = d.open.pos.line + 1,
				col  = d.open.pos.col + 1,
			})
			t.env.active_files[child_key] = true

			child_templ, child_abs, lok := load_template_file(
				t.env,
				child_path,
				file,
				d.path.pos.line + 1,
				d.path.pos.col + 1,
			)
			folded := false
			if lok {
				sub: Transpiler
				init_transpiler(&sub, t.env, child_abs, t.allocator)
				err_before := len(t.env.errs.items)
				child_layers, pushed_keys, pushed_traces, child_params, chain_ok := resolve_layout_chain(&sub, child_templ, child_abs)
				if chain_ok && len(t.env.errs.items) == err_before && len(child_params) == 0 {
					child_root := child_layers[len(child_layers) - 1]
					folded = try_fold_static(&sub, child_root.templ.content[:], child_root.file, out)
				}
				cleanup_layout_chain(t.env, pushed_keys, pushed_traces)
			}

			delete_key(&t.env.active_files, child_key)
			pop(&t.env.trace)
			if !folded {
				return false
			}
		case ^Node_Output, ^Node_If, ^Node_For, ^Node_Call:
			return false
		}
	}
	return true
}

transpile_template_entry :: proc(
	env: ^Transpile_Env,
	entry: Template_Entry,
	allocator := context.temp_allocator,
) -> (
	res: Transpiled_Template,
) {
	res.name = entry.name

	templ, abs_path, ok := load_template_file(env, entry.fullpath, entry.fullpath, 0, 0)
	if !ok {
		res.status = .Error
		return
	}

	if is_macro_only_template(templ) {
		res.status = .Skipped
		return
	}

	key := normalize_file_key(abs_path, context.temp_allocator)
	env.active_files[key] = true
	defer delete_key(&env.active_files, key)

	t: Transpiler
	init_transpiler(&t, env, abs_path, allocator)

	err_before := len(env.errs.items)
	layers, pushed_keys, pushed_traces, params_str, chain_ok := resolve_layout_chain(&t, templ, abs_path)
	defer cleanup_layout_chain(env, pushed_keys, pushed_traces)

	if !chain_ok || len(env.errs.items) > err_before {
		res.status = .Error
		return
	}

	root_layer := layers[len(layers) - 1]

	if len(params_str) == 0 {
		static_buf: strings.Builder
		strings.builder_init(&static_buf, allocator)
		if try_fold_static(&t, root_layer.templ.content[:], root_layer.file, &static_buf) {
			if len(env.errs.items) > err_before {
				res.status = .Error
				return
			}
			const_buf: strings.Builder
			strings.builder_init(&const_buf, allocator)
			cw := strings.to_writer(&const_buf)
			ws(cw, entry.name)
			ws(cw, " :: ")
			write_odin_string_const(cw, strings.to_string(static_buf))
			ws(cw, "\n")

			res.status = .Static
			res.code = strings.to_string(const_buf)
			return
		}
		if len(env.errs.items) > err_before {
			res.status = .Error
			return
		}
	}

	body_buf: strings.Builder
	strings.builder_init(&body_buf, allocator)
	t.w = strings.to_writer(&body_buf)
	t.indented = 1

	emit_all_macros(&t)

	t.current_file = root_layer.file
	for node in root_layer.templ.content {
		transpile_node(&t, node)
	}

	if len(env.errs.items) > err_before {
		res.status = .Error
		return
	}

	proc_buf: strings.Builder
	strings.builder_init(&proc_buf, allocator)
	pw := strings.to_writer(&proc_buf)

	if len(params_str) == 0 {
		fmt.wprintf(pw, "%s :: proc(allocator := context.allocator) -> string {{\n", entry.name)
	} else if params_has_name(params_str, "allocator") {
		fmt.wprintf(pw, "%s :: proc(%s) -> string {{\n", entry.name, params_str)
	} else {
		fmt.wprintf(pw, "%s :: proc(%s, allocator := context.allocator) -> string {{\n", entry.name, params_str)
	}

	body_str := strings.to_string(body_buf)
	if len(body_str) == 0 {
		ws(pw, "\treturn \"\"\n}\n")
		res.uses_strings = false
	} else {
		fmt.wprintf(pw, "\t%s := %s.builder_make_len_cap(0, %i, allocator)\n", VAR_BUILDER, PKG_STRINGS, t.approx_bytes)
		fmt.wprintf(pw, "\t%s := &%s\n", ARG_B, VAR_BUILDER)
		ws(pw, "\t")
		ws(pw, strings.trim_right(body_str, " \t"))
		if !strings.has_suffix(body_str, "\n") {
			ws(pw, "\n")
		}
		fmt.wprintf(pw, "\treturn %s.to_string(%s)\n}}\n", PKG_STRINGS, VAR_BUILDER)
		res.uses_strings = true
	}

	res.status = .Dynamic
	res.code = strings.to_string(proc_buf)
	res.uses_rt = t.uses_rt
	res.odin_imports = t.odin_imports
	return
}

@(private)
append_block_layer :: proc(t: ^Transpiler, name: string, layer: Block_Layer) {
	if existing, ok := t.block_chains[name]; ok {
		chain := existing
		append(&chain, layer)
		t.block_chains[name] = chain
		return
	}
	chain := make([dynamic]Block_Layer, t.allocator)
	append(&chain, layer)
	t.block_chains[name] = chain
}

@(private)
collect_blocks_recursive :: proc(t: ^Transpiler, nodes: []Node, file: string, seen: ^map[string]bool) {
	for node in nodes {
		#partial switch d in node.derived {
		case ^Node_Block:
			if d.name.value in seen {
				error_list_add(
					t.env.errs,
					file,
					d.open.pos.line + 1,
					d.open.pos.col + 1,
					t.env.trace[:],
					"duplicate block %q in base template",
					d.name.value,
				)
			}
			seen[d.name.value] = true
			collect_blocks_recursive(t, d.body[:], file, seen)
		case ^Node_If:
			collect_blocks_recursive(t, d._if.body[:], file, seen)
			for ef in d.elseifs {
				collect_blocks_recursive(t, ef.body[:], file, seen)
			}
			if els, ok := d._else.?; ok {
				collect_blocks_recursive(t, els.body[:], file, seen)
			}
		case ^Node_For:
			collect_blocks_recursive(t, d.body[:], file, seen)
		}
	}
}

@(private)
collect_nested_block_names :: proc(t: ^Transpiler, nodes: []Node, file: string, out: ^[dynamic]string) {
	for node in nodes {
		#partial switch d in node.derived {
		case ^Node_Block:
			append(out, d.name.value)
			collect_nested_block_names(t, d.body[:], file, out)
		case ^Node_If:
			collect_nested_block_names(t, d._if.body[:], file, out)
			for ef in d.elseifs {
				collect_nested_block_names(t, ef.body[:], file, out)
			}
			if els, ok := d._else.?; ok {
				collect_nested_block_names(t, els.body[:], file, out)
			}
		case ^Node_For:
			collect_nested_block_names(t, d.body[:], file, out)
		}
	}
}

@(private)
register_child_blocks :: proc(t: ^Transpiler, nodes: []Node, file: string) {
	for node in nodes {
		#partial switch d in node.derived {
		case ^Node_Block:
			append_block_layer(t, d.name.value, Block_Layer{node = d, file = file})
			register_child_blocks(t, d.body[:], file)
		case ^Node_If:
			register_child_blocks(t, d._if.body[:], file)
			for ef in d.elseifs {
				register_child_blocks(t, ef.body[:], file)
			}
			if els, ok := d._else.?; ok {
				register_child_blocks(t, els.body[:], file)
			}
		case ^Node_For:
			register_child_blocks(t, d.body[:], file)
		}
	}
}

@(private)
register_root_blocks :: proc(t: ^Transpiler, nodes: []Node, file: string) {
	for node in nodes {
		#partial switch d in node.derived {
		case ^Node_Block:
			append_block_layer(t, d.name.value, Block_Layer{node = d, file = file})
			register_root_blocks(t, d.body[:], file)
		case ^Node_If:
			register_root_blocks(t, d._if.body[:], file)
			for ef in d.elseifs {
				register_root_blocks(t, ef.body[:], file)
			}
			if els, ok := d._else.?; ok {
				register_root_blocks(t, els.body[:], file)
			}
		case ^Node_For:
			register_root_blocks(t, d.body[:], file)
		}
	}
}

@(private)
collect_macros_and_imports :: proc(t: ^Transpiler, templ: Template, file: string) {
	seen_in_file := make(map[string]bool, t.allocator)
	for node in templ.content {
		#partial switch d in node.derived {
		case ^Node_Import:
			if is_template_import(d) {
				imp_path, rok := resolve_relative_template(file, d.path.value, t.allocator)
				if !rok {
					error_list_add(
						t.env.errs,
						file,
						d.open.pos.line + 1,
						d.open.pos.col + 1,
						t.env.trace[:],
						"invalid import path %s",
						d.path.value,
					)
					continue
				}

				imp_key := normalize_file_key(imp_path, t.allocator)
				if imp_key in t.env.active_files {
					error_list_add(
						t.env.errs,
						file,
						d.open.pos.line + 1,
						d.open.pos.col + 1,
						t.env.trace[:],
						"cyclic template import detected for %q",
						imp_path,
					)
					continue
				}

				append(&t.env.trace, Trace_Frame{
					kind = .Import,
					file = file,
					line = d.open.pos.line + 1,
					col  = d.open.pos.col + 1,
				})
				t.env.active_files[imp_key] = true

				imp_templ, imp_abs, lok := load_template_file(
					t.env,
					imp_path,
					file,
					d.open.pos.line + 1,
					d.open.pos.col + 1,
				)
				if lok {
					collect_macros_and_imports(t, imp_templ, imp_abs)
				}

				delete_key(&t.env.active_files, imp_key)
				pop(&t.env.trace)
			} else {
				unquoted, _, uerr := strconv.unquote_string(d.path.value, t.allocator)
				if uerr != nil {
					error_list_add(
						t.env.errs,
						file,
						d.open.pos.line + 1,
						d.open.pos.col + 1,
						t.env.trace[:],
						"invalid import path %s",
						d.path.value,
					)
					continue
				}
				alias_str := ""
				binding := import_last_segment(unquoted)
				if al, has_alias := d.alias.?; has_alias {
					alias_str = al.value
					binding = al.value
				}
				append(&t.odin_imports, Odin_Import{
					alias       = alias_str,
					path        = unquoted,
					quoted_path = d.path.value,
					binding     = binding,
					file        = file,
					line        = d.open.pos.line + 1,
					col         = d.open.pos.col + 1,
				})
			}

		case ^Node_Macro:
			if d.name.value in seen_in_file {
				error_list_add(
					t.env.errs,
					file,
					d.open.pos.line + 1,
					d.open.pos.col + 1,
					t.env.trace[:],
					"duplicate macro %q in template",
					d.name.value,
				)
				continue
			}
			seen_in_file[d.name.value] = true
			if !(d.name.value in t.macros) {
				append(&t.macro_order, d.name.value)
			}
			t.macros[d.name.value] = Macro_Def{node = d, file = file}
		}
	}
}

@(private)
emit_all_macros :: proc(t: ^Transpiler) {
	saved_approx := t.approx_bytes
	for name in t.macro_order {
		def := t.macros[name]
		inner := clean_params_string(def.node.params.value)

		if len(inner) > 0 {
			fmt.wprintf(
				t.w,
				"__temple_macro_%s :: proc(%s: ^%s.Builder, %s) {{",
				name,
				ARG_B,
				PKG_STRINGS,
				inner,
			)
		} else {
			fmt.wprintf(
				t.w,
				"__temple_macro_%s :: proc(%s: ^%s.Builder) {{",
				name,
				ARG_B,
				PKG_STRINGS,
			)
		}
		indent(t)
		write_newline(t)

		prev_file := t.current_file
		t.current_file = def.file

		t.approx_bytes = 0
		for body_node in def.node.body {
			transpile_node(t, body_node)
		}
		t.macro_approx[name] = t.approx_bytes

		t.current_file = prev_file

		dedent(t)
		write_newline(t)
		ws(t.w, "}")
		write_newline(t)
	}
	t.approx_bytes = saved_approx
}

transpile_node :: proc(t: ^Transpiler, node: Node) {
	switch d in node.derived {
	case ^Node_Text:
		if len(d.text.value) > 0 {
			transpile_text(t, d)
			write_newline(t)
		}
	case ^Node_Output:
		transpile_output(t, d)
		write_newline(t)
	case ^Node_If:
		transpile_if(t, d)
		write_newline(t)
	case ^Node_For:
		transpile_for(t, d)
		write_newline(t)
	case ^Node_Embed:
		transpile_embed(t, d)
		write_newline(t)
	case ^Node_Block:
		transpile_block(t, d)
	case ^Node_Super:
		transpile_super(t, d)
	case ^Node_Call:
		transpile_call(t, d)
		write_newline(t)
	case ^Node_Extends, ^Node_Macro, ^Node_Import, ^Node_Params:
	}
}

transpile_text :: proc(t: ^Transpiler, node: ^Node_Text) {
	t.approx_bytes += len(node.text.value)

	fmt.wprintf(t.w, "%s.write_string(%s, ", PKG_STRINGS, ARG_B)
	io.write_quoted_string(t.w, node.text.value)
	ws(t.w, ")")
}

transpile_output :: proc(t: ^Transpiler, node: ^Node_Output) {
	t.approx_bytes += 10
	t.uses_rt = true

	ws(t.w, PKG_RT)
	if node.raw {
		ws(t.w, ".write_raw(")
	} else {
		ws(t.w, ".write_escaped(")
	}
	ws(t.w, ARG_B)
	ws(t.w, ", ")
	ws(t.w, strings.trim_space(node.expression.value))
	ws(t.w, ")")
}

transpile_if :: proc(t: ^Transpiler, node: ^Node_If) {
	ws(t.w, "if ")
	ws(t.w, strings.trim_space(node._if.start.expr.?.value))

	ws(t.w, " {")
	indent(t)
	write_newline(t)

	approx_start := t.approx_bytes
	max_approx_bytes: int

	for n in node._if.body {
		transpile_node(t, n)
	}

	max_approx_bytes = t.approx_bytes - approx_start
	t.approx_bytes = approx_start

	dedent(t)
	write_newline(t)
	ws(t.w, "}")

	for elsef in node.elseifs {
		ws(t.w, " else if ")
		ws(t.w, strings.trim_space(elsef.start.expr.?.value))
		ws(t.w, " {")
		indent(t)
		write_newline(t)

		for n in elsef.body {
			transpile_node(t, n)
		}

		dedent(t)
		write_newline(t)
		ws(t.w, "}")

		// TODO-UPDATE-COMMENT: Keep max approx calculation consistent across branches.
		//---
		approx_elseif := t.approx_bytes - approx_start
		t.approx_bytes = approx_start
		max_approx_bytes = max(max_approx_bytes, approx_elseif)
	}

	if els, ok := node._else.?; ok {
		ws(t.w, " else {")

		indent(t)
		write_newline(t)

		for n in els.body {
			transpile_node(t, n)
		}

		approx_else := t.approx_bytes - approx_start
		t.approx_bytes = approx_start
		max_approx_bytes = max(max_approx_bytes, approx_else)

		dedent(t)
		write_newline(t)
		ws(t.w, "}")
	}

	t.approx_bytes += max_approx_bytes
}

transpile_for :: proc(t: ^Transpiler, node: ^Node_For) {
	ws(t.w, "for ")
	ws(t.w, strings.trim_space(node.start.expression.value))

	ws(t.w, " {")
	indent(t)
	write_newline(t)

	for n in node.body {
		transpile_node(t, n)
	}

	dedent(t)
	write_newline(t)
	ws(t.w, "}")
}

transpile_embed :: proc(t: ^Transpiler, node: ^Node_Embed) {
	ws(t.w, "{")
	indent(t)
	write_newline(t)

	child_path, rok := resolve_relative_template(t.current_file, node.path.value, t.allocator)
	if !rok {
		error_list_add(
			t.env.errs,
			t.current_file,
			node.path.pos.line + 1,
			node.path.pos.col + 1,
			t.env.trace[:],
			"invalid embed path %s",
			node.path.value,
		)
	} else {
		child_key := normalize_file_key(child_path, t.allocator)
		if child_key in t.env.active_files {
			error_list_add(
				t.env.errs,
				t.current_file,
				node.open.pos.line + 1,
				node.open.pos.col + 1,
				t.env.trace[:],
				"cyclic template embed detected for %q",
				child_path,
			)
		} else {
			append(&t.env.trace, Trace_Frame{
				kind = .Embed,
				file = t.current_file,
				line = node.open.pos.line + 1,
				col  = node.open.pos.col + 1,
			})
			t.env.active_files[child_key] = true

			child_templ, child_abs, lok := load_template_file(
				t.env,
				child_path,
				t.current_file,
				node.path.pos.line + 1,
				node.path.pos.col + 1,
			)
			if lok {
				sub: Transpiler
				init_transpiler(&sub, t.env, child_abs, t.allocator)
				sub.w = t.w
				sub.indented = t.indented

				child_layers, pushed_keys, pushed_traces, child_params, chain_ok := resolve_layout_chain(&sub, child_templ, child_abs)
				if chain_ok {
					child_root := child_layers[len(child_layers) - 1]
					if len(child_params) > 0 {
						fmt.wprintf(sub.w, "__temple_embed :: proc(%s: ^%s.Builder, %s) {{", ARG_B, PKG_STRINGS, child_params)
						indent(&sub)
						write_newline(&sub)

						emit_all_macros(&sub)
						sub.current_file = child_root.file
						for body_node in child_root.templ.content {
							transpile_node(&sub, body_node)
						}

						dedent(&sub)
						write_newline(&sub)
						ws(sub.w, "}")
						write_newline(&sub)

						if with, ok := node.with.?; ok {
							args := strip_outer_parens(with.expr.value)
							if len(args) > 0 {
								fmt.wprintf(sub.w, "__temple_embed(%s, %s)", ARG_B, args)
							} else {
								fmt.wprintf(sub.w, "__temple_embed(%s)", ARG_B)
							}
						} else {
							fmt.wprintf(sub.w, "__temple_embed(%s)", ARG_B)
						}
					} else {
						if with, ok := node.with.?; ok {
							ws(sub.w, "this := ")
							ws(sub.w, strings.trim_space(with.expr.value))
							write_newline(&sub)
						}

						emit_all_macros(&sub)
						sub.current_file = child_root.file
						for body_node in child_root.templ.content {
							transpile_node(&sub, body_node)
						}
					}

					t.approx_bytes += sub.approx_bytes
					if sub.uses_rt {
						t.uses_rt = true
					}
					for imp in sub.odin_imports {
						append(&t.odin_imports, imp)
					}
				}
				cleanup_layout_chain(t.env, pushed_keys, pushed_traces)
			}

			delete_key(&t.env.active_files, child_key)
			pop(&t.env.trace)
		}
	}

	dedent(t)
	write_newline(t)
	ws(t.w, "}")
}

transpile_block :: proc(t: ^Transpiler, node: ^Node_Block) {
	chain, ok := t.block_chains[node.name.value]
	if !ok || len(chain) == 0 {
		return
	}

	append(&t.active_blocks, Active_Block{name = node.name.value, depth = 0})
	prev_file := t.current_file
	t.current_file = chain[0].file

	for body_node in chain[0].node.body {
		transpile_node(t, body_node)
	}

	t.current_file = prev_file
	pop(&t.active_blocks)
}

transpile_super :: proc(t: ^Transpiler, node: ^Node_Super) {
	if len(t.active_blocks) == 0 {
		error_list_add(
			t.env.errs,
			t.current_file,
			node.open.pos.line + 1,
			node.open.pos.col + 1,
			t.env.trace[:],
			"\"super\" can only be used inside a block",
		)
		return
	}

	top := t.active_blocks[len(t.active_blocks) - 1]
	chain, ok := t.block_chains[top.name]
	next_depth := top.depth + 1
	if !ok || next_depth >= len(chain) {
		error_list_add(
			t.env.errs,
			t.current_file,
			node.open.pos.line + 1,
			node.open.pos.col + 1,
			t.env.trace[:],
			"\"super\" called in block %q which has no parent block",
			top.name,
		)
		return
	}

	append(&t.active_blocks, Active_Block{name = top.name, depth = next_depth})
	prev_file := t.current_file
	t.current_file = chain[next_depth].file

	for body_node in chain[next_depth].node.body {
		transpile_node(t, body_node)
	}

	t.current_file = prev_file
	pop(&t.active_blocks)
}

transpile_call :: proc(t: ^Transpiler, node: ^Node_Call) {
	trimmed := strings.trim_space(node.expr.value)
	paren := strings.index_byte(trimmed, '(')
	if paren <= 0 || !strings.has_suffix(trimmed, ")") {
		error_list_add(
			t.env.errs,
			t.current_file,
			node.open.pos.line + 1,
			node.open.pos.col + 1,
			t.env.trace[:],
			"invalid macro call %q",
			trimmed,
		)
		return
	}

	name := strings.trim_space(trimmed[:paren])
	args := strings.trim_space(trimmed[paren + 1:len(trimmed) - 1])

	if !(name in t.macros) {
		error_list_add(
			t.env.errs,
			t.current_file,
			node.open.pos.line + 1,
			node.open.pos.col + 1,
			t.env.trace[:],
			"undefined macro %q",
			name,
		)
		return
	}

	if approx, ok := t.macro_approx[name]; ok {
		t.approx_bytes += approx
	}

	if len(args) > 0 {
		fmt.wprintf(t.w, "__temple_macro_%s(%s, %s)", name, ARG_B, args)
	} else {
		fmt.wprintf(t.w, "__temple_macro_%s(%s)", name, ARG_B)
	}
}
