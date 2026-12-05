package temple

import "base:intrinsics"
import "core:io"
import "core:reflect"
import "core:strings"

/*
A compiled template, the `with` proc will render the template into the writer using the given `this`.

Use 'Compiled.with' to render the template into the given (recommended to be buffered) writer with 'this' set to the given T in the template.
Use 'Compiled.approx_bytes' to resize your buffered writer before calling.

The returned n is the number of bytes written to the writer.
The returned err is any error that was returned by the writer.
*/
Compiled :: struct($T: typeid) {
	with:         proc(w: io.Writer, this: T) -> (n: int, err: io.Error),
	approx_bytes: int,
}

Raw :: distinct string

raw :: proc(s: string) -> Raw {
	return Raw(s)
}

write_escaped_string :: proc(w: io.Writer, str: string) -> (n: int, err: io.Error) {
	start := 0
	for i := 0; i < len(str); i += 1 {
		b := str[i]
		escaped: string
		switch b {
		case '&':
			escaped = "&amp;"
		case '"':
			escaped = "&quot;"
		case '\'':
			escaped = "&#39;"
		case '<':
			escaped = "&lt;"
		case '>':
			escaped = "&gt;"
		case '`':
			escaped = "&#96;"
		case:
			continue
		}

		if i > start {
			n += io.write_string(w, str[start:i]) or_return
		}
		n += io.write_string(w, escaped) or_return
		start = i + 1
	}

	if start < len(str) {
		n += io.write_string(w, str[start:]) or_return
	}
	return
}

write_escaped_rune :: proc(w: io.Writer, r: rune) -> (n: int, err: io.Error) {
	switch r {
	case '&':
		return io.write_string(w, "&amp;")
	case '"':
		return io.write_string(w, "&quot;")
	case '\'':
		return io.write_string(w, "&#39;")
	case '<':
		return io.write_string(w, "&lt;")
	case '>':
		return io.write_string(w, "&gt;")
	case '`':
		return io.write_string(w, "&#96;")
	case:
		return io.write_rune(w, r)
	}
}

write_escaped :: proc(w: io.Writer, val: $T) -> (n: int, err: io.Error) {
	when T == Raw {
		return io.write_string(w, string(val))
	} else when intrinsics.type_is_string(T) {
		when intrinsics.type_base_type(T) == cstring {
			return write_escaped_string(w, string(cstring(val)))
		} else {
			return write_escaped_string(w, string(val))
		}
	} else when intrinsics.type_is_boolean(T) {
		return io.write_string(w, "true" if bool(val) else "false")
	} else when intrinsics.type_is_rune(T) {
		return write_escaped_rune(w, rune(val))
	} else when intrinsics.type_is_integer(T) {
		when intrinsics.type_is_unsigned(T) {
			when size_of(T) > 8 {
				return io.write_u128(w, u128(val))
			} else {
				return io.write_u64(w, u64(val))
			}
		} else {
			when size_of(T) > 8 {
				return io.write_i128(w, i128(val))
			} else {
				return io.write_i64(w, i64(val))
			}
		}
	} else when intrinsics.type_is_float(T) {
		when size_of(T) == 2 {
			return io.write_f16(w, f16(val))
		} else when size_of(T) == 4 {
			return io.write_f32(w, f32(val))
		} else {
			return io.write_f64(w, f64(val))
		}
	} else when intrinsics.type_is_enum(T) {
		name := reflect.enum_string(val)
		if len(name) > 0 {
			return write_escaped_string(w, name)
		}
		return io.write_i64(w, i64(val))
	} else {
		#panic("temple: unsupported type in template output")
	}
}

write_raw :: proc(w: io.Writer, val: $T) -> (n: int, err: io.Error) {
	when T == Raw {
		return io.write_string(w, string(val))
	} else when intrinsics.type_is_string(T) {
		when intrinsics.type_base_type(T) == cstring {
			return io.write_string(w, string(cstring(val)))
		} else {
			return io.write_string(w, string(val))
		}
	} else when intrinsics.type_is_boolean(T) {
		return io.write_string(w, "true" if bool(val) else "false")
	} else when intrinsics.type_is_rune(T) {
		return io.write_rune(w, rune(val))
	} else when intrinsics.type_is_integer(T) {
		when intrinsics.type_is_unsigned(T) {
			when size_of(T) > 8 {
				return io.write_u128(w, u128(val))
			} else {
				return io.write_u64(w, u64(val))
			}
		} else {
			when size_of(T) > 8 {
				return io.write_i128(w, i128(val))
			} else {
				return io.write_i64(w, i64(val))
			}
		}
	} else when intrinsics.type_is_float(T) {
		when size_of(T) == 2 {
			return io.write_f16(w, f16(val))
		} else when size_of(T) == 4 {
			return io.write_f32(w, f32(val))
		} else {
			return io.write_f64(w, f64(val))
		}
	} else when intrinsics.type_is_enum(T) {
		name := reflect.enum_string(val)
		if len(name) > 0 {
			return io.write_string(w, name)
		}
		return io.write_i64(w, i64(val))
	} else {
		#panic("temple: unsupported type in template output")
	}
}

safe_url :: proc(url: string, fallback := "") -> string {
	for i := 0; i < len(url); i += 1 {
		b := url[i]
		if b == 0 || b == '\r' || b == '\n' {
			return fallback
		}
	}

	start := 0
	for start < len(url) && (url[start] <= 0x20 || url[start] == 0x7f) {
		start += 1
	}
	end := len(url)
	for end > start && (url[end - 1] <= 0x20 || url[end - 1] == 0x7f) {
		end -= 1
	}
	if start >= end {
		return fallback
	}

	scheme_buf: [16]byte
	scheme_len := 0
	found_colon := false

	for i := start; i < end; i += 1 {
		b := url[i]
		if b == '/' || b == '?' || b == '#' {
			break
		}
		if b == ':' {
			found_colon = true
			break
		}
		if b <= 0x20 || b == 0x7f {
			continue
		}
		if b >= 'A' && b <= 'Z' {
			b += 'a' - 'A'
		}
		if scheme_len >= len(scheme_buf) {
			return fallback
		}
		scheme_buf[scheme_len] = b
		scheme_len += 1
	}

	if !found_colon {
		return url
	}

	scheme := string(scheme_buf[:scheme_len])
	switch scheme {
	case "http", "https", "mailto", "tel":
		return url
	case:
		return fallback
	}
}

render_to_builder :: proc(
	tmpl: Compiled($T),
	data: T,
	allocator := context.allocator,
) -> (
	b: strings.Builder,
	err: io.Error,
) {
	cap_hint := tmpl.approx_bytes
	if cap_hint < 0 {
		cap_hint = 0
	}
	b = strings.builder_make_len_cap(0, cap_hint, allocator)
	_, err = tmpl.with(strings.to_writer(&b), data)
	return
}

render_to_string :: proc(
	tmpl: Compiled($T),
	data: T,
	allocator := context.allocator,
) -> (
	res: string,
	err: io.Error,
) {
	b: strings.Builder
	b, err = render_to_builder(tmpl, data, allocator)
	if err != nil {
		strings.builder_destroy(&b)
		return "", err
	}
	return strings.to_string(b), nil
}

render_to_bytes :: proc(
	tmpl: Compiled($T),
	data: T,
	allocator := context.allocator,
) -> (
	res: []byte,
	err: io.Error,
) {
	b: strings.Builder
	b, err = render_to_builder(tmpl, data, allocator)
	if err != nil {
		strings.builder_destroy(&b)
		return nil, err
	}
	return b.buf[:], nil
}
