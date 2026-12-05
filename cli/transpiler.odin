package temple_cli

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

ws :: io.write_string

// Identifiers used in the transpiled output.
PKG_IO  :: "__temple_io"
ARG_W   :: "__temple_w"
RET_N   :: "__temple_n"
RET_ERR :: "__temple_err"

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
	env:           ^Transpile_Env,
	current_file:  string,
	block_chains:  map[string][dynamic]Block_Layer,
	active_blocks: [dynamic]Active_Block,
	macros:        map[string]Macro_Def,
	macro_order:   [dynamic]string,
	macro_approx:  map[string]int,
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

transpile_compile_call :: proc(
	w: io.Writer,
	env: ^Transpile_Env,
	call: Compile_Call,
	allocator := context.temp_allocator,
) -> bool {
	identifier: string
	file: string
	templ: Template

	switch ct in call.type {
	case Call_Path:
		identifier = ct.relpath
		loaded, abs_path, ok := load_template_file(
			env,
			ct.fullpath,
			call.pos.file,
			call.pos.line,
			call.pos.column,
		)
		if !ok {
			return false
		}
		templ = loaded
		file = abs_path
	case Call_Inline:
		identifier = ct.template
		abs_call_file, aerr := os.get_absolute_path(call.pos.file, env.allocator)
		file = abs_call_file if aerr == nil else call.pos.file

		p: Parser
		parser_init(&p, transmute([]byte)ct.template, allocator)
		templ = parse(&p)
		if err, has_err := templ.err.?; has_err {
			error_list_add(
				env.errs,
				file,
				err.pos.line + 1,
				err.pos.col + 1,
				env.trace[:],
				"inline template error (called at %s:%i:%i): %s",
				call.pos.file,
				call.pos.line,
				call.pos.column,
				err.msg,
			)
			return false
		}
	}

	append(&env.trace, Trace_Frame{
		kind = .Call_Site,
		file = call.pos.file,
		line = call.pos.line,
		col  = call.pos.column,
	})
	defer pop(&env.trace)

	is_file_backed := false
	if _, is_path := call.type.(Call_Path); is_path {
		is_file_backed = true
	}

	key := normalize_file_key(file, context.temp_allocator)
	if is_file_backed {
		env.active_files[key] = true
	}
	defer if is_file_backed {
		delete_key(&env.active_files, key)
	}

	t: Transpiler
	t.allocator = allocator
	t.w = w
	t.indent = "\t"
	t.env = env
	t.current_file = file
	t.block_chains = make(map[string][dynamic]Block_Layer, allocator)
	t.active_blocks = make([dynamic]Active_Block, allocator)
	t.macros = make(map[string]Macro_Def, allocator)
	t.macro_order = make([dynamic]string, allocator)
	t.macro_approx = make(map[string]int, allocator)

	indent(&t)
	write_indent(&t)
	ws(t.w, "when path == ")
	io.write_quoted_string(t.w, identifier)
	ws(t.w, " {")

	indent(&t)
	write_newline(&t)
	ws(t.w, "return {")

	indent(&t)
	write_newline(&t)
	fmt.wprintf(t.w, "with = proc(%s: %s.Writer, this: T) -> (%s: int, %s: %s.Error) {{", ARG_W, PKG_IO, RET_N, RET_ERR, PKG_IO)

	indent(&t)
	write_newline(&t)

	err_before := len(env.errs.items)
	transpile_resolved_template(&t, templ, file, true)

	ws(t.w, "return")

	dedent(&t)
	write_newline(&t)
	ws(t.w, "}, ")

	write_newline(&t)
	ws(t.w, "approx_bytes = ")
	io.write_int(t.w, t.approx_bytes)
	ws(t.w, ",")

	dedent(&t)
	write_newline(&t)
	ws(t.w, "}")

	dedent(&t)
	write_newline(&t)
	ws(t.w, "}")

	return len(env.errs.items) == err_before
}

@(private)
transpile_resolved_template :: proc(
	t: ^Transpiler,
	templ: Template,
	file: string,
	emit_macros: bool,
) {
	layers := make([dynamic]Layout_Layer, t.allocator)
	append(&layers, Layout_Layer{templ = templ, file = file})

	pushed_keys := make([dynamic]string, t.allocator)
	pushed_traces := 0
	defer {
		for _ in 0 ..< pushed_traces {
			pop(&t.env.trace)
		}
		for k in pushed_keys {
			delete_key(&t.env.active_files, k)
		}
	}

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
			case ^Node_Extends, ^Node_Macro, ^Node_Import:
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

	#reverse for layer in layers {
		collect_macros_and_imports(t, layer.templ, layer.file)
	}

	if emit_macros {
		emit_all_macros(t)
	}

	prev_file := t.current_file
	t.current_file = root_layer.file
	defer t.current_file = prev_file

	for node in root_layer.templ.content {
		transpile_node(t, node)
	}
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
		params_trimmed := strings.trim_space(def.node.params.value)
		inner := ""
		if len(params_trimmed) >= 2 {
			inner = strings.trim_space(params_trimmed[1:len(params_trimmed) - 1])
		}

		if len(inner) > 0 {
			fmt.wprintf(
				t.w,
				"__temple_macro_%s :: proc(%s: %s.Writer, %s) -> (%s: int, %s: %s.Error) {{",
				name,
				ARG_W,
				PKG_IO,
				inner,
				RET_N,
				RET_ERR,
				PKG_IO,
			)
		} else {
			fmt.wprintf(
				t.w,
				"__temple_macro_%s :: proc(%s: %s.Writer) -> (%s: int, %s: %s.Error) {{",
				name,
				ARG_W,
				PKG_IO,
				RET_N,
				RET_ERR,
				PKG_IO,
			)
		}
		transpile_loc(t, def.node.open.pos)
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

		ws(t.w, "return")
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
	case ^Node_Extends, ^Node_Macro, ^Node_Import:
	}
}

transpile_text :: proc(t: ^Transpiler, node: ^Node_Text) {
	t.approx_bytes += len(node.text.value)

	fmt.wprintf(t.w, "%s += %s.write_string(%s, ", RET_N, PKG_IO, ARG_W)
	io.write_quoted_string(t.w, node.text.value)
	ws(t.w, ") or_return")
	transpile_loc(t, node.text.pos)
}

transpile_output :: proc(t: ^Transpiler, node: ^Node_Output) {
	t.approx_bytes += 10

	ws(t.w, RET_N)
	ws(t.w, " += __temple_rt.")
	if node.raw {
		ws(t.w, "write_raw(")
	} else {
		ws(t.w, "write_escaped(")
	}
	ws(t.w, ARG_W)
	ws(t.w, ", ")
	ws(t.w, strings.trim_space(node.expression.value))
	ws(t.w, ") or_return")
	transpile_loc(t, node.open.pos)
}

transpile_if :: proc(t: ^Transpiler, node: ^Node_If) {
	ws(t.w, "if ")
	ws(t.w, strings.trim_space(node._if.start.expr.?.value))

	ws(t.w, " {")
	transpile_loc(t, node._if.start.open.pos)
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
		transpile_loc(t, elsef.start.open.pos)
		indent(t)
		write_newline(t)

		for n in elsef.body {
			transpile_node(t, n)
		}

		dedent(t)
		write_newline(t)
		ws(t.w, "}")

		// Check if this is the biggest branch in the if statement, and set max approx accordingly.
		approx_elseif := t.approx_bytes - approx_start
		t.approx_bytes = approx_start
		max_approx_bytes = max(max_approx_bytes, approx_elseif)
	}

	if els, ok := node._else.?; ok {
		ws(t.w, " else {")
		transpile_loc(t, els.start.open.pos)

		indent(t)
		write_newline(t)

		for n in els.body {
			transpile_node(t, n)
		}

		// Check if this is the biggest branch in the if statement, and set max approx accordingly.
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
	transpile_loc(t, node.start.open.pos)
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
	transpile_loc(t, node.open.pos, fmt.tprintf("embedding %s ", node.path.value))
	indent(t)
	write_newline(t)

	if with, ok := node.with.?; ok {
		ws(t.w, "this := ")
		ws(t.w, strings.trim_space(with.expr.value))
		write_newline(t)
	}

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
				sub.allocator = t.allocator
				sub.w = t.w
				sub.indent = t.indent
				sub.indented = t.indented
				sub.env = t.env
				sub.current_file = child_abs
				sub.block_chains = make(map[string][dynamic]Block_Layer, t.allocator)
				sub.active_blocks = make([dynamic]Active_Block, t.allocator)
				sub.macros = make(map[string]Macro_Def, t.allocator)
				sub.macro_order = make([dynamic]string, t.allocator)
				sub.macro_approx = make(map[string]int, t.allocator)

				transpile_resolved_template(&sub, child_templ, child_abs, true)
				t.approx_bytes += sub.approx_bytes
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
		fmt.wprintf(t.w, "%s += __temple_macro_%s(%s, %s) or_return", RET_N, name, ARG_W, args)
	} else {
		fmt.wprintf(t.w, "%s += __temple_macro_%s(%s) or_return", RET_N, name, ARG_W)
	}
	transpile_loc(t, node.open.pos)
}

transpile_loc :: proc(t: ^Transpiler, pos: Pos, extra := "") {
	fmt.wprintf(t.w, " /* %i:%i in template %s*/", pos.line + 1, pos.col + 1, extra)
}
