package temple_cli

EOF :: 0

Token :: struct {
	type:       Token_Type,
	value:      string,
	pos:        Pos,
	trim_left:  bool,
	trim_right: bool,
}

Pos :: struct {
	line:   int,
	col:    int,
	offset: int,
}

Token_Type :: enum {
	Illegal,
	EOF,
	Text,
	Comment,
	Output_Open,
	Output_Close,
	Raw_Output_Open,
	Raw_Output_Close,
	Process_Open,
	Process_Close,
	If,
	For,
	Else,
	ElseIf,
	Embed,
	Embed_Path,
	Embed_With,
	Extends,
	Block,
	EndBlock,
	Super,
	Macro,
	Call,
	Import,
	Params,
	String_Lit,
	Ident,
	End,
}

Lexer_Mode :: enum {
	Text,
	Output,
	Raw_Output,
	Process,
}

Lexer :: struct {
	source:     []byte,
	// The character before `ch` in the source.
	prev_ch:    byte,
	// The token that was last returned.
	prev_token: Token,
	// The current character to check.
	ch:         byte,
	// The index into the source that `ch` is at.
	cursor:     int,
	// The amount of newline characters we have come across, aka the current line.
	line:       int,
	// The offset that the current line begins on.
	bol:        int,
	mode:       Lexer_Mode,
	process_kw: Token_Type,
}

lexer_init_bytes :: proc(l: ^Lexer, source: []byte) {
	l.source = source
	l.cursor = -1
	l.line = 0
	l.bol = 0
	l.prev_ch = 0
	l.prev_token = {}
	l.mode = .Text
	l.process_kw = .Illegal
	lexer_read(l)
}

lexer_init_str :: proc(l: ^Lexer, source: string) {
	lexer_init_bytes(l, transmute([]byte)source)
}

lexer_init :: proc {
	lexer_init_str,
	lexer_init_bytes,
}

lexer_next :: proc(l: ^Lexer) -> (t: Token) {
	t.pos = lexer_pos(l)

	if l.ch == EOF {
		t.type = .EOF
		l.prev_token = t
		return
	}

	switch l.mode {
	case .Text:
		switch {
		case lexer_matches(l, "{{{"):
			start := l.cursor
			_ = lexer_consume(l, "{{{")
			if l.ch == '-' {
				t.trim_left = true
				lexer_read(l)
			}
			t.type = .Raw_Output_Open
			t.value = string(l.source[start:l.cursor])
			l.mode = .Raw_Output

		case lexer_matches(l, "{{"):
			start := l.cursor
			_ = lexer_consume(l, "{{")
			if l.ch == '-' {
				t.trim_left = true
				lexer_read(l)
			}
			t.type = .Output_Open
			t.value = string(l.source[start:l.cursor])
			l.mode = .Output

		case lexer_matches(l, "{%"):
			start := l.cursor
			_ = lexer_consume(l, "{%")
			if l.ch == '-' {
				t.trim_left = true
				lexer_read(l)
			}
			t.type = .Process_Open
			t.value = string(l.source[start:l.cursor])
			l.mode = .Process
			l.process_kw = .Illegal
			lexer_skip_spaces(l)

		case lexer_matches(l, "{#"):
			start := l.cursor
			_ = lexer_consume(l, "{#")
			if l.ch == '-' {
				t.trim_left = true
				lexer_read(l)
			}
			closed := false
			for l.ch != EOF {
				if lexer_matches(l, "-#}") {
					t.trim_right = true
					_ = lexer_consume(l, "-#}")
					closed = true
					break
				}
				if lexer_matches(l, "#}") {
					_ = lexer_consume(l, "#}")
					closed = true
					break
				}
				lexer_read(l)
			}
			if !closed {
				t.type = .Illegal
				t.value = "unclosed template comment"
			} else {
				t.type = .Comment
				t.value = string(l.source[start:l.cursor])
			}

		case:
			t.type = .Text
			t.value = lexer_consume_until(l, "{{", "{%", "{#")
		}

	case .Output:
		switch {
		case lexer_matches(l, "-}}"):
			t.type = .Output_Close
			t.trim_right = true
			t.value = lexer_consume(l, "-}}")
			l.mode = .Text

		case lexer_matches(l, "}}"):
			t.type = .Output_Close
			t.value = lexer_consume(l, "}}")
			l.mode = .Text

		case:
			t.type = .Text
			t.value = lexer_consume_expr(l, "-}}", "}}")
		}

	case .Raw_Output:
		switch {
		case lexer_matches(l, "-}}}"):
			t.type = .Raw_Output_Close
			t.trim_right = true
			t.value = lexer_consume(l, "-}}}")
			l.mode = .Text

		case lexer_matches(l, "}}}"):
			t.type = .Raw_Output_Close
			t.value = lexer_consume(l, "}}}")
			l.mode = .Text

		case:
			t.type = .Text
			t.value = lexer_consume_expr(l, "-}}}", "}}}")
		}

	case .Process:
		switch {
		case lexer_matches(l, "-%}"):
			t.type = .Process_Close
			t.trim_right = true
			t.value = lexer_consume(l, "-%}")
			l.mode = .Text

		case lexer_matches(l, "%}"):
			t.type = .Process_Close
			t.value = lexer_consume(l, "%}")
			l.mode = .Text

		case l.prev_token.type == .Process_Open:
			switch {
			case lexer_match_keyword(l, "if", true):
				t.type = .If
				t.value = lexer_consume(l, "if")
				lexer_skip_spaces(l)
			case lexer_match_keyword(l, "elseif", true):
				t.type = .ElseIf
				t.value = lexer_consume(l, "elseif")
				lexer_skip_spaces(l)
			case lexer_match_keyword(l, "else", false):
				t.type = .Else
				t.value = lexer_consume(l, "else")
				lexer_skip_spaces(l)
			case lexer_match_keyword(l, "for", true):
				t.type = .For
				t.value = lexer_consume(l, "for")
				lexer_skip_spaces(l)
			case lexer_match_keyword(l, "endblock", false):
				t.type = .EndBlock
				t.value = lexer_consume(l, "endblock")
				lexer_skip_spaces(l)
			case lexer_match_keyword(l, "end", false):
				t.type = .End
				t.value = lexer_consume(l, "end")
				lexer_skip_spaces(l)
			case lexer_match_keyword(l, "embed", true):
				t.type = .Embed
				t.value = lexer_consume(l, "embed")
				lexer_skip_spaces(l)
			case lexer_match_keyword(l, "extends", true):
				t.type = .Extends
				t.value = lexer_consume(l, "extends")
				lexer_skip_spaces(l)
			case lexer_match_keyword(l, "block", true):
				t.type = .Block
				t.value = lexer_consume(l, "block")
				lexer_skip_spaces(l)
			case lexer_match_keyword(l, "super", false):
				t.type = .Super
				t.value = lexer_consume(l, "super")
				lexer_skip_spaces(l)
			case lexer_match_keyword(l, "macro", true):
				t.type = .Macro
				t.value = lexer_consume(l, "macro")
				lexer_skip_spaces(l)
			case lexer_match_keyword(l, "call", true):
				t.type = .Call
				t.value = lexer_consume(l, "call")
				lexer_skip_spaces(l)
			case lexer_match_keyword(l, "import", true):
				t.type = .Import
				t.value = lexer_consume(l, "import")
				lexer_skip_spaces(l)
			case lexer_match_keyword(l, "params", true):
				t.type = .Params
				t.value = lexer_consume(l, "params")
				lexer_skip_spaces(l)
			case:
				t.type = .Illegal
				t.value = lexer_consume_expr(l, "-%}", "%}")
			}
			l.process_kw = t.type

		case (l.prev_token.type == .Embed || l.prev_token.type == .Extends || l.prev_token.type == .Import || (l.prev_token.type == .Ident && l.process_kw == .Import)) && l.ch == '"':
			start := l.cursor
			lexer_read(l)
			escaped := false
			closed := false
			for l.ch != EOF {
				if escaped {
					escaped = false
				} else if l.ch == '\\' {
					escaped = true
				} else if l.ch == '"' {
					lexer_read(l)
					closed = true
					break
				}
				lexer_read(l)
			}
			if !closed {
				t.type = .Illegal
				t.value = string(l.source[start:l.cursor])
			} else {
				t.type = .String_Lit
				t.value = string(l.source[start:l.cursor])
				lexer_skip_spaces(l)
			}

		case l.prev_token.type == .String_Lit && l.process_kw == .Embed:
			if lexer_match_keyword(l, "with", true) {
				t.type = .Embed_With
				t.value = lexer_consume(l, "with")
				lexer_skip_spaces(l)
			} else {
				t.type = .Illegal
				t.value = lexer_consume_expr(l, "-%}", "%}")
			}

		case l.prev_token.type == .Block || l.prev_token.type == .Macro:
			if is_ident_start(l.ch) {
				start := l.cursor
				lexer_read(l)
				for l.ch != EOF && is_ident_continue(l.ch) {
					lexer_read(l)
				}
				t.type = .Ident
				t.value = string(l.source[start:l.cursor])
				lexer_skip_spaces(l)
			} else {
				t.type = .Illegal
				t.value = lexer_consume_expr(l, "-%}", "%}")
			}

		case l.prev_token.type == .Import && is_ident_start(l.ch):
			start := l.cursor
			lexer_read(l)
			for l.ch != EOF && is_ident_continue(l.ch) {
				lexer_read(l)
			}
			t.type = .Ident
			t.value = string(l.source[start:l.cursor])
			lexer_skip_spaces(l)

		case:
			t.type = .Text
			t.value = lexer_consume_expr(l, "-%}", "%}")
		}
	}

	l.prev_token = t
	return
}

@(private)
lexer_read :: proc(l: ^Lexer) {
	l.cursor += 1
	if l.cursor >= len(l.source) {
		l.ch = EOF
		return
	}

	l.prev_ch = l.ch
	l.ch = l.source[l.cursor]

	lexer_check_newline(l)
}

@(private)
lexer_check_newline :: proc(l: ^Lexer) {
	if l.prev_ch != '\n' {
		return
	}

	l.line += 1
	l.bol = l.cursor
}

@(private)
lexer_pos :: proc(l: ^Lexer) -> (p: Pos) {
	p.line = l.line
	p.col = l.cursor - l.bol
	p.offset = l.cursor
	return
}

@(private)
lexer_consume :: proc(l: ^Lexer, value: string) -> string {
	for i in 0 ..< len(value) {
		assert(l.ch == value[i])
		lexer_read(l)
	}
	return value
}

@(private)
lexer_matches :: proc(l: ^Lexer, value: string) -> bool {
	if l.cursor + len(value) > len(l.source) {
		return false
	}
	for i in 0 ..< len(value) {
		if l.source[l.cursor + i] != value[i] {
			return false
		}
	}
	return true
}

@(private)
lexer_matches_any :: proc(l: ^Lexer, terminators: ..string) -> bool {
	for terminator in terminators {
		if lexer_matches(l, terminator) {
			return true
		}
	}
	return false
}

@(private)
lexer_match_keyword :: proc(l: ^Lexer, kw: string, require_ws: bool) -> bool {
	if !lexer_matches(l, kw) {
		return false
	}
	next := lexer_peek(l, len(kw))
	if next == ' ' || next == '\t' || next == '\r' || next == '\n' {
		return true
	}
	if require_ws {
		return false
	}
	if next == '%' && lexer_peek(l, len(kw) + 1) == '}' {
		return true
	}
	if next == '-' && lexer_peek(l, len(kw) + 1) == '%' && lexer_peek(l, len(kw) + 2) == '}' {
		return true
	}
	return next == EOF
}

@(private)
lexer_consume_until :: proc(l: ^Lexer, terminators: ..string) -> string {
	start := l.cursor
	for l.ch != EOF {
		lexer_read(l)

		checks: for terminator in terminators {
			for i in 0 ..< len(terminator) {
				if terminator[i] != lexer_peek(l, i) {
					// No match, check the next.
					continue checks
				}
			}

			// The terminator matched, return.
			return string(l.source[start:l.cursor])
		}
	}

	return string(l.source[start:])
}

@(private)
lexer_consume_expr :: proc(l: ^Lexer, terminators: ..string) -> string {
	start := l.cursor
	in_quote: byte = 0
	escaped := false
	for l.ch != EOF {
		if in_quote != 0 {
			if in_quote == '`' {
				if l.ch == '`' {
					in_quote = 0
				}
			} else {
				if escaped {
					escaped = false
				} else if l.ch == '\\' {
					escaped = true
				} else if l.ch == in_quote {
					in_quote = 0
				}
			}
			lexer_read(l)
			continue
		}

		if lexer_matches_any(l, ..terminators) {
			break
		}

		if l.ch == '"' || l.ch == '\'' || l.ch == '`' {
			in_quote = l.ch
		}
		lexer_read(l)
	}
	return string(l.source[start:l.cursor])
}

@(private)
lexer_peek :: proc(l: ^Lexer, offset: int = 1) -> byte {
	if l.cursor + offset >= len(l.source) {
		return EOF
	}
	return l.source[l.cursor + offset]
}

lexer_skip_spaces :: proc(l: ^Lexer) {
	for l.ch != EOF {
		if l.ch != ' ' && l.ch != '\t' && l.ch != '\r' && l.ch != '\n' {
			return
		}
		lexer_read(l)
	}
}

@(private)
is_ident_start :: proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}

@(private)
is_ident_continue :: proc(c: byte) -> bool {
	return is_ident_start(c) || (c >= '0' && c <= '9')
}
