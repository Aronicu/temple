package temple_cli

import "core:fmt"
import "core:mem"
import "core:strings"

Parser :: struct {
	lexer:          Lexer,
	allocator:      mem.Allocator,
	template:       Template,
	last_txt_node:  Maybe(^Node_Text),
	trim_next_text: bool,
	seen_extends:   bool,
	seen_params:    bool,
}

Parser_Error :: struct {
	pos: Pos,
	msg: string,
}

Template :: struct {
	content: [dynamic]Node,
	err:     Maybe(Parser_Error),
}

Node :: struct {
	derived: Any_Node,
}

Any_Node :: union {
	^Node_Text,
	^Node_Output,
	^Node_If,
	^Node_For,
	^Node_Embed,
	^Node_Extends,
	^Node_Block,
	^Node_Super,
	^Node_Macro,
	^Node_Call,
	^Node_Import,
	^Node_Params,
}

Node_Text :: struct {
	using node: Node,
	text:       Token,
}

Node_Output :: struct {
	using node: Node,
	open:       Token,
	expression: Token,
	close:      Token,
	raw:        bool,
}

Node_If :: struct {
	using node: Node,
	_if:        Node_If_Part,
	elseifs:    [dynamic]^Node_If_Part,
	_else:      Maybe(^Node_If_Part),
	end:        Node_End,
}

Node_Embed :: struct {
	using node: Node,
	open:       Token,
	embed:      Token,
	path:       Token,
	with:       Maybe(^Node_Embed_With),
	close:      Token,
}

Node_Embed_With :: struct {
	with: Token,
	expr: Token,
}

Node_Extends :: struct {
	using node:  Node,
	open:        Token,
	extends_tok: Token,
	path:        Token,
	close:       Token,
}

Node_Block :: struct {
	using node: Node,
	open:       Token,
	block_tok:  Token,
	name:       Token,
	close:      Token,
	body:       [dynamic]Node,
	end:        Node_End,
}

Node_Super :: struct {
	using node: Node,
	open:       Token,
	super_tok:  Token,
	close:      Token,
}

Node_Macro :: struct {
	using node: Node,
	open:       Token,
	macro_tok:  Token,
	name:       Token,
	params:     Token,
	close:      Token,
	body:       [dynamic]Node,
	end:        Node_End,
}

Node_Call :: struct {
	using node: Node,
	open:       Token,
	call_tok:   Token,
	expr:       Token,
	close:      Token,
}

Node_Import :: struct {
	using node: Node,
	open:       Token,
	import_tok: Token,
	alias:      Maybe(Token),
	path:       Token,
	close:      Token,
}

Node_Params :: struct {
	using node: Node,
	open:       Token,
	params_tok: Token,
	params:     Token,
	close:      Token,
}

Node_If_Part :: struct {
	start: struct {
		open:  Token,
		type:  Token,
		expr:  Maybe(Token), // Set if type is .If or .ElseIf, not with .Else.
		close: Token,
	},
	body:  [dynamic]Node,
}

Node_For :: struct {
	using node: Node,
	start:      struct {
		open:       Token,
		_for:       Token,
		expression: Token,
		close:      Token,
	},
	body:       [dynamic]Node,
	end:        Node_End,
}

Node_End :: struct {
	open:  Token,
	end:   Token,
	close: Token,
}

parser_init_bytes :: proc(p: ^Parser, source: []byte, allocator := context.allocator) {
	lexer_init(&p.lexer, source)

	p.allocator = allocator
	p.template = {}
	p.template.content = make([dynamic]Node, allocator)
	p.last_txt_node = nil
	p.trim_next_text = false
	p.seen_extends = false
	p.seen_params = false
}

parser_init_str :: proc(p: ^Parser, source: string, allocator := context.allocator) {
	parser_init_bytes(p, transmute([]byte)source, allocator)
}

parser_init :: proc {
	parser_init_bytes,
	parser_init_str,
}

@(private = "file")
@(require_results)
error :: proc(p: ^Parser, pos: Pos, msg: string, args: ..any) -> bool {
	err: Parser_Error
	err.pos = pos

	{
		context.allocator = p.allocator
		err.msg = fmt.aprintf(msg, ..args)
	}

	p.template.err = err
	return false
}

parse :: proc(p: ^Parser) -> Template {
	parse_loop: for {
		t := lexer_next(&p.lexer)

		switch t.type {
		case .Output_Open:
			p.trim_next_text = false
			if out, ok := parse_output(p, t, false); ok {
				append(&p.template.content, out)
			} else {
				break parse_loop
			}

		case .Raw_Output_Open:
			p.trim_next_text = false
			if out, ok := parse_output(p, t, true); ok {
				append(&p.template.content, out)
			} else {
				break parse_loop
			}

		case .Text:
			append(&p.template.content, parse_text(p, t))

		case .Comment:
			if t.trim_left {
				parser_trim_prev_text(p, t)
			}
			if t.trim_right {
				p.trim_next_text = true
			}

		case .Process_Open:
			p.trim_next_text = false
			if out, ok := parse_process(p, t, nil, false); ok {
				append(&p.template.content, out)
			} else {
				break parse_loop
			}

		case .EOF:
			break parse_loop

		case .Illegal:
			_ = error(p, t.pos, "%s", t.value)
			break parse_loop

		case .Output_Close, .Raw_Output_Close, .Process_Close, .If, .End, .EndBlock, .For, .Else, .ElseIf, .Embed_With, .Embed_Path, .Embed, .Extends, .Block, .Super, .Macro, .Call, .Import, .Params, .String_Lit, .Ident:
			fallthrough

		case:
			_ = error(p, t.pos, "invalid top level token: %q with content %q", t.type, t.value)
			break parse_loop
		}
	}

	return p.template
}

parse_output :: proc(p: ^Parser, open_token: Token, raw: bool) -> (t: ^Node_Output, ok: bool) {
	if open_token.trim_left {
		parser_trim_prev_text(p, open_token)
	}

	t = new(Node_Output, p.allocator)
	t.derived = t
	t.open = open_token
	t.raw = raw

	t.expression = lexer_next(&p.lexer)
	if t.expression.type != .Text || strings.trim_space(t.expression.value) == "" {
		open_delim := "{{{" if raw else "{{"
		error(
			p,
			t.expression.pos,
			"invalid token following %q, expected an expression, got: %q",
			open_delim,
			t.expression.value,
		) or_return
	}

	expected_close: Token_Type = .Raw_Output_Close if raw else .Output_Close
	expected_str := "}}}" if raw else "}}"

	t.close = lexer_next(&p.lexer)
	if t.close.type != expected_close {
		error(
			p,
			t.close.pos,
			"invalid token following output expression, expected %q, got: %q",
			expected_str,
			t.close.value,
		) or_return
	}

	if t.close.trim_right {
		p.trim_next_text = true
	}

	ok = true
	return
}

parse_text :: proc(p: ^Parser, text_token: Token) -> ^Node_Text {
	tok := text_token
	if p.trim_next_text {
		orig_len := len(tok.value)
		tok.value = strings.trim_left(tok.value, " \t\r\n")
		tok.pos.offset += orig_len - len(tok.value)
		p.trim_next_text = false
	}

	t := new(Node_Text, p.allocator)
	t.derived = t
	t.text = tok

	p.last_txt_node = t
	return t
}

parse_process :: proc(
	p: ^Parser,
	process: Token,
	process_type_: Maybe(Token) = nil,
	in_body := true,
) -> (
	n: Node,
	ok: bool,
) {
	parser_maybe_remove_whitespace(p, process)

	process_type, tok := process_type_.?
	if !tok {
		process_type = lexer_next(&p.lexer)
	}

	switch process_type.type {
	case .If:
		r, rok := parse_if(p, process, process_type)
		if !rok { return {}, false }
		return r, true
	case .For:
		r, rok := parse_for(p, process, process_type)
		if !rok { return {}, false }
		return r, true
	case .Embed:
		r, rok := parse_embed(p, process, process_type)
		if !rok { return {}, false }
		return r, true
	case .Extends:
		r, rok := parse_extends(p, process, process_type, in_body)
		if !rok { return {}, false }
		return r, true
	case .Block:
		r, rok := parse_block(p, process, process_type)
		if !rok { return {}, false }
		return r, true
	case .Super:
		r, rok := parse_super(p, process, process_type)
		if !rok { return {}, false }
		return r, true
	case .Macro:
		r, rok := parse_macro(p, process, process_type, in_body)
		if !rok { return {}, false }
		return r, true
	case .Call:
		r, rok := parse_call(p, process, process_type)
		if !rok { return {}, false }
		return r, true
	case .Import:
		r, rok := parse_import(p, process, process_type, in_body)
		if !rok { return {}, false }
		return r, true
	case .Params:
		r, rok := parse_params(p, process, process_type, in_body)
		if !rok { return {}, false }
		return r, true
	case .End, .EndBlock, .Process_Close, .Process_Open, .EOF, .Text, .Comment, .Illegal, .Output_Open, .Output_Close, .Raw_Output_Open, .Raw_Output_Close, .Else, .ElseIf, .Embed_Path, .Embed_With, .String_Lit, .Ident:
		fallthrough
	case:
		error(
			p,
			process_type.pos,
			"invalid process type token, expected \"if\", \"for\", \"embed\", \"extends\", \"block\", \"super\", \"macro\", \"call\", \"import\" or \"params\", got: %q",
			process_type.value,
		) or_return
	}

	ok = true
	return
}

parse_if :: proc(p: ^Parser, process: Token, process_type: Token) -> (t: ^Node_If, ok: bool) {
	assert(process_type.type == .If)
	process, process_type := process, process_type

	t = new(Node_If, p.allocator)
	t.derived = t
	t._if.body.allocator = p.allocator
	t.elseifs.allocator = p.allocator

	parse_if_part :: proc(p: ^Parser, if_part: ^Node_If_Part, process: Token, process_type: Token) -> (end_open: Token, end_type: Token, ok: bool) {
		parser_maybe_remove_whitespace(p, process)

		if_part.start.open = process
		if_part.start.type = process_type

		if process_type.type == .If || process_type.type == .ElseIf {
			expr := lexer_next(&p.lexer)
			if expr.type != .Text || strings.trim_space(expr.value) == "" {
				error(
					p,
					expr.pos,
					"invalid token following %q, expected an expression to evaluate, got: %q",
					if_part.start.type.value,
					expr.value,
				) or_return
			}

			if_part.start.expr = expr
		}

		if_part.start.close = lexer_next(&p.lexer)
		if if_part.start.close.type != .Process_Close {
			error(
				p,
				if_part.start.close.pos,
				"invalid token, expected \"%%}\", got: %q",
				if_part.start.close.value,
			) or_return
		}

		if if_part.start.close.trim_right {
			p.trim_next_text = true
		}

		is_if_elseif_end :: proc(t: Token) -> bool {
			return t.type == .Else || t.type == .ElseIf || t.type == .End
		}

		is_else_end :: proc(t: Token) -> bool {
			return t.type == .End
		}

		end_open, end_type = parse_body(
			p,
			&if_part.body,
			is_else_end if if_part.start.type.type == .Else else is_if_elseif_end,
			process.pos,
			process_type.value,
		) or_return
		ok = true
		return
	}

	process, process_type = parse_if_part(p, &t._if, process, process_type) or_return
	for process_type.type == .ElseIf {
		part := new(Node_If_Part, p.allocator)
		part.body.allocator = p.allocator
		process, process_type = parse_if_part(p, part, process, process_type) or_return
		append(&t.elseifs, part)
	}

	#partial switch process_type.type {
	case .Else:
		part := new(Node_If_Part, p.allocator)
		part.body.allocator = p.allocator
		process, process_type = parse_if_part(p, part, process, process_type) or_return
		t._else = part

	case .End:
	case:
		error(p, process_type.pos, "invalid token, expected \"else\" or \"end\", got %q", process_type.value) or_return
	}

	if process_type.type != .End {
		error(p, process_type.pos, "invalid token, expected \"end\", got %q", process_type.value) or_return
	}

	t.end.open = process
	t.end.end = process_type
	t.end.close = lexer_next(&p.lexer)
	if t.end.close.type != .Process_Close {
		error(p, t.end.close.pos, "invalid token after \"end\", expected \"%%}\", got: %q", t.end.close.value) or_return
	}

	if t.end.close.trim_right {
		p.trim_next_text = true
	}

	ok = true
	return
}

parse_for :: proc(p: ^Parser, process: Token, process_type: Token) -> (t: ^Node_For, ok: bool) {
	assert(process_type.type == .For)

	t = new(Node_For, p.allocator)
	t.derived = t
	t.body.allocator = p.allocator

	t.start.open = process
	t.start._for = process_type

	t.start.expression = lexer_next(&p.lexer)
	if t.start.expression.type != .Text || strings.trim_space(t.start.expression.value) == "" {
		error(
			p,
			t.start.expression.pos,
			"invalid token following \"for\", expected a for expression to evaluate, got: %q",
			t.start.expression.value,
		) or_return
	}

	t.start.close = lexer_next(&p.lexer)
	if t.start.close.type != .Process_Close {
		error(
			p,
			t.start.close.pos,
			"invalid token following the for expression %q, expected \"%%}\", got: %q",
			t.start.expression.value,
			t.start.close.value,
		) or_return
	}

	if t.start.close.trim_right {
		p.trim_next_text = true
	}

	t.end.open, t.end.end = parse_body(
		p,
		&t.body,
		proc(t: Token) -> bool { return t.type == .End },
		process.pos,
		"for",
	) or_return

	t.end.close = lexer_next(&p.lexer)
	if t.end.close.type != .Process_Close {
		error(
			p,
			t.end.end.pos,
			"invalid token following \"%% end\", expected \"%%}\", got: %q",
			t.end.close.value,
		) or_return
	}

	if t.end.close.trim_right {
		p.trim_next_text = true
	}

	ok = true
	return
}

parse_body :: proc(
	p: ^Parser,
	container: ^[dynamic]Node,
	is_end: proc(t: Token) -> bool,
	opened_pos: Pos,
	opened_kind: string,
) -> (
	end_open: Token,
	end_process: Token,
	ok: bool,
) {
	for {
		tok := lexer_next(&p.lexer)

		switch tok.type {
		case .Output_Open:
			p.trim_next_text = false
			append(container, parse_output(p, tok, false) or_return)

		case .Raw_Output_Open:
			p.trim_next_text = false
			append(container, parse_output(p, tok, true) or_return)

		case .Text:
			append(container, parse_text(p, tok))

		case .Comment:
			if tok.trim_left {
				parser_trim_prev_text(p, tok)
			}
			if tok.trim_right {
				p.trim_next_text = true
			}

		case .Process_Open:
			p.trim_next_text = false
			parser_maybe_remove_whitespace(p, tok)

			process_type := lexer_next(&p.lexer)
			if is_end(process_type) {
				end_open = tok
				end_process = process_type
				ok = true
				return
			}

			append(container, parse_process(p, tok, process_type, true) or_return)

		case .EOF:
			error(
				p,
				opened_pos,
				"unexpected EOF: unclosed %q block opened at %i:%i",
				opened_kind,
				opened_pos.line + 1,
				opened_pos.col + 1,
			) or_return

		case .Illegal:
			error(p, tok.pos, "%s", tok.value) or_return

		case .Output_Close, .Raw_Output_Close, .Process_Close, .If, .End, .EndBlock, .For, .Else, .ElseIf, .Embed_With, .Embed_Path, .Embed, .Extends, .Block, .Super, .Macro, .Call, .Import, .Params, .String_Lit, .Ident:
			fallthrough

		case:
			error(p, tok.pos, "invalid token inside a body: got %q", tok.value) or_return
		}
	}
}

parse_embed :: proc(p: ^Parser, process: Token, process_type: Token) -> (t: ^Node_Embed, ok: bool) {
	assert(process_type.type == .Embed)

	t = new(Node_Embed, p.allocator)
	t.derived = t

	t.open = process
	t.embed = process_type

	t.path = lexer_next(&p.lexer)
	if t.path.type != .String_Lit && t.path.type != .Embed_Path {
		error(p, t.path.pos, "invalid token after \"embed\", expected a double quoted string pointing at a template file, got: %q", t.path.value) or_return
	}

	if len(t.path.value) <= 2 {
		error(p, t.path.pos, "invalid embed path, expected at least 3 characters, got: %q", t.path.value) or_return
	}

	next := lexer_next(&p.lexer)
	#partial switch next.type {
	case .Embed_With:
		with := new(Node_Embed_With, p.allocator)

		with.with = next
		with.expr = lexer_next(&p.lexer)
		if with.expr.type != .Text || strings.trim_space(with.expr.value) == "" {
			error(p, with.expr.pos, "invalid token after \"with\", expected an expression, got: %q", with.expr.value) or_return
		}

		t.with = with

		t.close = lexer_next(&p.lexer)
		if t.close.type != .Process_Close {
			error(p, t.close.pos, "invalid token after with expression, expected \"%%}\", got: %q", t.close.value) or_return
		}

	case .Process_Close:
		t.close = next

	case:
		error(p, next.pos, "invalid token after embed path, expected \"with\" or \"%%}\", got: %q", next.value) or_return
	}

	if t.close.trim_right {
		p.trim_next_text = true
	}

	ok = true
	return
}

parse_extends :: proc(p: ^Parser, process: Token, process_type: Token, in_body: bool) -> (t: ^Node_Extends, ok: bool) {
	assert(process_type.type == .Extends)

	if in_body {
		error(p, process.pos, "\"extends\" must be at the top level of a template") or_return
	}
	if p.seen_extends {
		error(p, process.pos, "template can only extend one parent layout") or_return
	}
	p.seen_extends = true

	t = new(Node_Extends, p.allocator)
	t.derived = t
	t.open = process
	t.extends_tok = process_type

	t.path = lexer_next(&p.lexer)
	if t.path.type != .String_Lit || len(t.path.value) <= 2 {
		error(p, t.path.pos, "invalid token after \"extends\", expected a quoted template path, got: %q", t.path.value) or_return
	}

	t.close = lexer_next(&p.lexer)
	if t.close.type != .Process_Close {
		error(p, t.close.pos, "invalid token after extends path, expected \"%%}\", got: %q", t.close.value) or_return
	}

	if t.close.trim_right {
		p.trim_next_text = true
	}

	ok = true
	return
}

parse_block :: proc(p: ^Parser, process: Token, process_type: Token) -> (t: ^Node_Block, ok: bool) {
	assert(process_type.type == .Block)

	t = new(Node_Block, p.allocator)
	t.derived = t
	t.open = process
	t.block_tok = process_type
	t.body.allocator = p.allocator

	t.name = lexer_next(&p.lexer)
	if t.name.type != .Ident {
		error(p, t.name.pos, "invalid token after \"block\", expected a block identifier, got: %q", t.name.value) or_return
	}

	t.close = lexer_next(&p.lexer)
	if t.close.type != .Process_Close {
		error(p, t.close.pos, "invalid token after block name %q, expected \"%%}\", got: %q", t.name.value, t.close.value) or_return
	}

	if t.close.trim_right {
		p.trim_next_text = true
	}

	is_block_end :: proc(tok: Token) -> bool {
		return tok.type == .End || tok.type == .EndBlock
	}

	t.end.open, t.end.end = parse_body(p, &t.body, is_block_end, process.pos, "block") or_return

	t.end.close = lexer_next(&p.lexer)
	if t.end.close.type != .Process_Close {
		error(p, t.end.close.pos, "invalid token after %q, expected \"%%}\", got: %q", t.end.end.value, t.end.close.value) or_return
	}

	if t.end.close.trim_right {
		p.trim_next_text = true
	}

	ok = true
	return
}

parse_super :: proc(p: ^Parser, process: Token, process_type: Token) -> (t: ^Node_Super, ok: bool) {
	assert(process_type.type == .Super)

	t = new(Node_Super, p.allocator)
	t.derived = t
	t.open = process
	t.super_tok = process_type

	t.close = lexer_next(&p.lexer)
	if t.close.type != .Process_Close {
		error(p, t.close.pos, "invalid token after \"super\", expected \"%%}\", got: %q", t.close.value) or_return
	}

	if t.close.trim_right {
		p.trim_next_text = true
	}

	ok = true
	return
}

parse_macro :: proc(p: ^Parser, process: Token, process_type: Token, in_body: bool) -> (t: ^Node_Macro, ok: bool) {
	assert(process_type.type == .Macro)

	if in_body {
		error(p, process.pos, "\"macro\" must be defined at the top level of a template") or_return
	}

	t = new(Node_Macro, p.allocator)
	t.derived = t
	t.open = process
	t.macro_tok = process_type
	t.body.allocator = p.allocator

	t.name = lexer_next(&p.lexer)
	if t.name.type != .Ident {
		error(p, t.name.pos, "invalid token after \"macro\", expected a macro name, got: %q", t.name.value) or_return
	}

	t.params = lexer_next(&p.lexer)
	trimmed := strings.trim_space(t.params.value)
	if t.params.type != .Text || !strings.has_prefix(trimmed, "(") || !strings.has_suffix(trimmed, ")") {
		error(p, t.params.pos, "invalid parameter list for macro %q, expected '(...)', got: %q", t.name.value, t.params.value) or_return
	}

	t.close = lexer_next(&p.lexer)
	if t.close.type != .Process_Close {
		error(p, t.close.pos, "invalid token after macro signature, expected \"%%}\", got: %q", t.close.value) or_return
	}

	if t.close.trim_right {
		p.trim_next_text = true
	}

	t.end.open, t.end.end = parse_body(
		p,
		&t.body,
		proc(tok: Token) -> bool { return tok.type == .End },
		process.pos,
		"macro",
	) or_return

	t.end.close = lexer_next(&p.lexer)
	if t.end.close.type != .Process_Close {
		error(p, t.end.close.pos, "invalid token after \"end\", expected \"%%}\", got: %q", t.end.close.value) or_return
	}

	if t.end.close.trim_right {
		p.trim_next_text = true
	}

	ok = true
	return
}

parse_call :: proc(p: ^Parser, process: Token, process_type: Token) -> (t: ^Node_Call, ok: bool) {
	assert(process_type.type == .Call)

	t = new(Node_Call, p.allocator)
	t.derived = t
	t.open = process
	t.call_tok = process_type

	t.expr = lexer_next(&p.lexer)
	trimmed := strings.trim_space(t.expr.value)
	if t.expr.type != .Text || !strings.contains(trimmed, "(") || !strings.has_suffix(trimmed, ")") {
		error(p, t.expr.pos, "invalid macro call after \"call\", expected 'name(...)', got: %q", t.expr.value) or_return
	}

	t.close = lexer_next(&p.lexer)
	if t.close.type != .Process_Close {
		error(p, t.close.pos, "invalid token after macro call, expected \"%%}\", got: %q", t.close.value) or_return
	}

	if t.close.trim_right {
		p.trim_next_text = true
	}

	ok = true
	return
}

parse_import :: proc(p: ^Parser, process: Token, process_type: Token, in_body: bool) -> (t: ^Node_Import, ok: bool) {
	assert(process_type.type == .Import)

	if in_body {
		error(p, process.pos, "\"import\" must be at the top level of a template") or_return
	}

	t = new(Node_Import, p.allocator)
	t.derived = t
	t.open = process
	t.import_tok = process_type

	tok := lexer_next(&p.lexer)
	if tok.type == .Ident {
		t.alias = tok
		t.path = lexer_next(&p.lexer)
	} else {
		t.path = tok
	}

	if t.path.type != .String_Lit || len(t.path.value) <= 2 {
		error(p, t.path.pos, "invalid token after \"import\", expected a quoted template path, got: %q", t.path.value) or_return
	}

	t.close = lexer_next(&p.lexer)
	if t.close.type != .Process_Close {
		error(p, t.close.pos, "invalid token after import path, expected \"%%}\", got: %q", t.close.value) or_return
	}

	if t.close.trim_right {
		p.trim_next_text = true
	}

	ok = true
	return
}

parse_params :: proc(p: ^Parser, process: Token, process_type: Token, in_body: bool) -> (t: ^Node_Params, ok: bool) {
	assert(process_type.type == .Params)

	if in_body {
		error(p, process.pos, "\"params\" must be at the top level of a template") or_return
	}
	if p.seen_params {
		error(p, process.pos, "template can only have one \"params\" declaration") or_return
	}
	p.seen_params = true

	t = new(Node_Params, p.allocator)
	t.derived = t
	t.open = process
	t.params_tok = process_type

	t.params = lexer_next(&p.lexer)
	if t.params.type != .Text || strings.trim_space(t.params.value) == "" {
		error(p, t.params.pos, "invalid token following \"params\", expected parameter declarations, got: %q", t.params.value) or_return
	}

	t.close = lexer_next(&p.lexer)
	if t.close.type != .Process_Close {
		error(p, t.close.pos, "invalid token after params, expected \"%%}\", got: %q", t.close.value) or_return
	}

	if t.close.trim_right {
		p.trim_next_text = true
	}

	ok = true
	return
}

parser_trim_prev_text :: proc(p: ^Parser, token: Token) {
	last_txt, ok := p.last_txt_node.?
	if !ok {
		return
	}

	last_offset := last_txt.text.pos.offset + len(last_txt.text.value)
	if last_offset != token.pos.offset {
		return
	}

	last_txt.text.value = strings.trim_right(last_txt.text.value, " \t\r\n")
}

// TODO-UPDATE-COMMENT: Now handles trim_left whitespace stripping and fixes non-whitespace truncation by slicing after the last newline when only spaces/tabs precede the tag.
//---
/*
Removes whitespace occupied by the space before the given process token,
from the previous text node if it directly borders it, and it is on a previous line.

This makes lines that only contain process nodes not end up in the output as blank lines,
but just removes them for more concise and accurate output.
*/
parser_maybe_remove_whitespace :: proc(p: ^Parser, token: Token) {
	assert(token.type == .Process_Open)

	if token.trim_left {
		parser_trim_prev_text(p, token)
		return
	}

	last_txt, ok := p.last_txt_node.?
	if !ok {
		return
	}

	// If the last text node doesn't border this token, keep the whitespace.
	last_offset := last_txt.text.pos.offset + len(last_txt.text.value)
	if last_offset != token.pos.offset {
		return
	}

	// If they are on the same line, keep the whitespace.
	if last_txt.text.pos.line == token.pos.line {
		return
	}

	last_nl := strings.last_index_byte(last_txt.text.value, '\n')
	if last_nl < 0 {
		return
	}

	tail := last_txt.text.value[last_nl + 1:]
	for i := 0; i < len(tail); i += 1 {
		if tail[i] != ' ' && tail[i] != '\t' {
			return
		}
	}

	last_txt.text.value = last_txt.text.value[:last_nl + 1]
}
