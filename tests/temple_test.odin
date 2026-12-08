package temple_tests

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

STATIC_PAGE_CHECK :: static_page

@(test)
test_escaping_and_safe_url :: proc(t: ^testing.T) {
	out1 := escaping(
		`<script>alert("x" & 'y' ` + "`z`" + `)</script>`,
		"https://example.com/a?b=1",
		context.temp_allocator,
	)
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
	out := raw("<b>bold</b>", temple.raw("<i>italic</i>"), context.temp_allocator)
	testing.expect_value(t, out, "<b>bold</b>|<i>italic</i>")
}

@(test)
test_polymorphic_types_without_casts :: proc(t: ^testing.T) {
	out := types("hi", "cs", -7, -3, 99, 1.5, false, '<', .Beta, context.temp_allocator)
	testing.expect_value(t, out, "hi|cs|-7|-3|99|1.50000000|false|&lt;|Beta|42|true|-6")
}

@(test)
test_control_flow_comments_and_whitespace :: proc(t: ^testing.T) {
	out := control({0, 1, 3}, context.temp_allocator)
	testing.expect_value(t, out, "<div>[zero][one][012]</div>")
}

@(test)
test_embed_with :: proc(t: ^testing.T) {
	out := embed_parent("Box", {label = "items", qty = 4}, context.temp_allocator)
	testing.expect_value(t, out, "[Box](items:4)(items:4)")
}

@(test)
test_layouts_extends_block_super :: proc(t: ^testing.T) {
	out := layout_page("Home", {label = "cart", qty = 2}, context.temp_allocator)
	testing.expect_value(t, out, "<html><title>Base | Home</title><body><section>(cart:2)</section></body><footer>Foot</footer></html>")
}

@(test)
test_macros_and_static_templates :: proc(t: ^testing.T) {
	out := macros("Inbox", 5, context.temp_allocator)
	testing.expect_value(t, out, `<span class="badge">Inbox:5</span>|<span class="badge">ok:2</span>`)

	testing.expect_value(t, STATIC_PAGE_CHECK, "<html><title>Base</title><body>Static</body><footer>Foot</footer></html>")
	testing.expect_value(t, static_backtick, "hello `world`")
	testing.expect_value(t, no_params_dynamic(context.temp_allocator), "012")
	testing.expect_value(t, sub_nested_page(3, 4, context.temp_allocator), "7")
	testing.expect_value(t, with_import("hello", context.temp_allocator), "HELLO")
}
