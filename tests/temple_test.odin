package temple_tests

import "core:strings"
import "core:testing"
import temple ".."

Kind :: enum {
	Alpha,
	Beta,
}

Child_Data :: struct {
	label: string,
	qty:   int,
}

@(test)
test_escaping_and_safe_url :: proc(t: ^testing.T) {
	Data :: struct {
		xss:  string,
		href: string,
	}

	tmpl := compiled("templates/escaping.temple.twig", Data)

	out1, err1 := temple.render_to_string(tmpl, Data{
		xss  = `<script>alert("x" & 'y' ` + "`z`" + `)</script>`,
		href = "https://example.com/a?b=1",
	}, context.temp_allocator)
	testing.expect(t, err1 == nil, "render should succeed")
	testing.expect_value(
		t,
		out1,
		`&lt;script&gt;alert(&quot;x&quot; &amp; &#39;y&#39; &#96;z&#96;)&lt;/script&gt;|<a href="https://example.com/a?b=1">link</a>`,
	)

	bad_urls := []string{
		"javascript:alert(1)",
		"JaVaScRiPt:alert(1)",
		"  java\tscript:alert(1)",
		"data:text/html,<script>alert(1)</script>",
		"vbscript:msgbox(1)",
		"https://evil\n.com",
	}
	for u in bad_urls {
		testing.expect_value(t, temple.safe_url(u), "")
	}

	good_urls := []string{
		"https://example.com/path?x=1#top",
		"http://localhost:8080",
		"mailto:hi@example.com",
		"tel:+123456",
		"/relative/path?k=v:1",
		"relative.html",
		"#anchor",
	}
	for u in good_urls {
		testing.expect_value(t, temple.safe_url(u), u)
	}
}

@(test)
test_raw_output :: proc(t: ^testing.T) {
	Data :: struct {
		raw_html: string,
		trusted:  temple.Raw,
	}

	tmpl := compiled("templates/raw.temple.twig", Data)
	out, err := temple.render_to_string(tmpl, Data{
		raw_html = "<b>bold</b>",
		trusted  = temple.raw("<i>italic</i>"),
	}, context.temp_allocator)
	testing.expect(t, err == nil, "raw render should succeed")
	testing.expect_value(t, out, "<b>bold</b>|<i>italic</i>")
}

@(test)
test_polymorphic_types_without_casts :: proc(t: ^testing.T) {
	Data :: struct {
		s:    string,
		cs:   cstring,
		i:    int,
		i8v:  i8,
		u:    u64,
		f:    f32,
		b:    bool,
		r:    rune,
		kind: Kind,
	}

	tmpl := compiled("templates/types.temple.twig", Data)
	out, err := temple.render_to_string(tmpl, Data{
		s    = "hi",
		cs   = "cs",
		i    = -7,
		i8v  = -3,
		u    = 99,
		f    = 1.5,
		b    = false,
		r    = '<',
		kind = .Beta,
	}, context.temp_allocator)
	testing.expect(t, err == nil, "types render should succeed")
	testing.expect_value(t, out, "hi|cs|-7|-3|99|1.50000000|false|&lt;|Beta|42|true|-6")
}

@(test)
test_control_flow_comments_and_whitespace :: proc(t: ^testing.T) {
	Data :: struct {
		rows: []int,
	}

	tmpl := compiled("templates/control.temple.twig", Data)
	out, err := temple.render_to_string(tmpl, Data{rows = {0, 1, 3}}, context.temp_allocator)
	testing.expect(t, err == nil, "control render should succeed")
	testing.expect_value(t, out, "<div>[zero][one][012]</div>")
}

@(test)
test_embed_with_and_inline :: proc(t: ^testing.T) {
	Parent_Data :: struct {
		title: string,
		child: Child_Data,
	}

	tmpl := compiled("templates/embed_parent.temple.twig", Parent_Data)
	out, err := temple.render_to_string(tmpl, Parent_Data{
		title = "Box",
		child = {label = "items", qty = 4},
	}, context.temp_allocator)
	testing.expect(t, err == nil, "embed render should succeed")
	testing.expect_value(t, out, "[Box](items:4)")

	inline_tmpl := compiled_inline(`Inline: {{ this.label }}`, Child_Data)
	out2, err2 := temple.render_to_string(inline_tmpl, Child_Data{label = "ok"}, context.temp_allocator)
	testing.expect(t, err2 == nil, "inline render should succeed")
	testing.expect_value(t, out2, "Inline: ok")
}

@(test)
test_layouts_extends_block_super :: proc(t: ^testing.T) {
	Page_Data :: struct {
		page_title: string,
		child:      Child_Data,
	}

	tmpl := compiled("templates/layout_page.temple.twig", Page_Data)
	out, err := temple.render_to_string(tmpl, Page_Data{
		page_title = "Home",
		child      = {label = "cart", qty = 2},
	}, context.temp_allocator)
	testing.expect(t, err == nil, "layout render should succeed")
	testing.expect_value(t, out, "<html><title>Base | Home</title><body><section>(cart:2)</section></body><footer>Foot</footer></html>")
	testing.expect(t, tmpl.approx_bytes > 50, "approx_bytes should include base layout and blocks")
}

@(test)
test_macros_and_builder_helpers :: proc(t: ^testing.T) {
	Macro_Data :: struct {
		name:  string,
		count: int,
	}

	tmpl := compiled("templates/macros.temple.twig", Macro_Data)
	out, err := temple.render_to_string(tmpl, Macro_Data{name = "Inbox", count = 5}, context.temp_allocator)
	testing.expect(t, err == nil, "macro render should succeed")
	testing.expect_value(t, out, `<span class="badge">Inbox:5</span>|<span class="badge">ok:2</span>`)
	testing.expect(t, tmpl.approx_bytes > 0, "approx_bytes should account for macro calls")

	b, berr := temple.render_to_builder(tmpl, Macro_Data{name = "A", count = 1}, context.temp_allocator)
	testing.expect(t, berr == nil, "builder render should succeed")
	testing.expect(t, cap(b.buf) >= tmpl.approx_bytes, "builder capacity should be pre-sized to approx_bytes")
	testing.expect(t, strings.to_string(b) == `<span class="badge">A:1</span>|<span class="badge">ok:2</span>`, "builder output should match")
}
