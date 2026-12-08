# Temple

A compile-time, zero-overhead templating engine for Odin. Templates are transpiled directly into compile-time string constants (for static templates) or type-checked Odin procedures (for parameterized/dynamic templates) with no runtime template parsing or template file dependencies in production binaries.

## Features

* Familiar Twig/Jinja-like syntax (`{{ ... }}`, `{{{ ... }}}`, `{% ... %}`, `{# ... #}`)
* Compile-time string constant folding (`index :: \`...\``) for parameterless static templates
* Per-template Odin procedures (`foo :: proc(x, y: int, allocator := context.allocator) -> string`) via `{% params ... %}`
* Compile-time transpilation to Odin with `-disallow-do` compliance
* Polymorphic output without manual type casts (`string`, `cstring`, integers, floats, `bool`, `rune`, and `enum` values)
* XSS-safe HTML escaping by default (`&`, `"`, `'`, `<`, `>`, `` ` ``) plus `safe_url(...)` scheme sanitization
* Explicit unescaped output via `{{{ ... }}}` or `temple.Raw` (`temple.raw(...)`)
* Template inheritance with `{% extends %}`, `{% block %}`, `{% endblock %}`, and `{% super %}`
* Reusable parameterized fragments with `{% macro %}`, `{% call %}`, and `{% import %}`
* Odin package imports inside templates (`{% import str "core:strings" %}`)
* Template embedding with optional context/parameter forwarding (`{% embed "..." with expr %}`)
* Whitespace trimming (`{{- -}}`, `{{{- -}}}`, `{%- -%}`, `{#- -#}`) and compile-time comments (`{# ... #}`)
* Directory-based template scanning (`*.temple.*`, skipping `_`-prefixed layouts/partials and macro-only files), source-mapped error traces, and `--watch` mode

## Installation & CLI Usage

Build the compiler CLI:

```sh
odin build temple/cli -o:speed -disallow-do -out:temple_cli
```

Expected project layout:

```text
Project/
└── src/
    ├── views/
    │   ├── _base.temple.html
    │   ├── index.temple.html
    │   └── temple.odin
    └── main.odin
```

Generate `temple.odin` directly into your views directory:

```sh
./temple_cli src/views -out:src/views -runtime:shared:temple
```

Flags:
* `-root:<dir>`: Template directory to scan for `*.temple.*` files (default `.`)
* `-out:<path>`: Output `.odin` file or directory (default: template dir; writes `temple.odin` if a directory is given)
* `-pkg:<name>`: Package name for the generated file (auto-detected from existing `.odin` files or `{folder_name}_gen` if omitted, e.g. `views_gen`)
* `-runtime:<import>`: Odin import path to the `temple` runtime package (default `temple`)
* `-watch`: Poll for `.temple*`, `.html`, and `.twig` changes and automatically re-transpile
* `-poll-ms:<ms>`: Polling interval in milliseconds for `-watch` (default `250`)

## Quick Example

```twig
<!-- src/views/home.temple.html -->
{% extends "_base.temple.html" %}
{% params name: string, count: int, website: string, badge_html: string %}

{% block content %}
<h1>Hello, {{ name }}!</h1>
<p>Items: {{ count }}</p>
<a href="{{ safe_url(website) }}">Profile</a>
<div>{{{ badge_html }}}</div>
{% end %}
```

```odin
// src/main.odin
package main

import "core:fmt"
import "views"

main :: proc() {
	html := views.home(
		name       = "Laytan",
		count      = 10,
		website    = "https://example.com",
		badge_html = "<strong>Verified</strong>",
		allocator  = context.temp_allocator,
	)
	fmt.println(html)
}
```

Static templates without parameters or dynamic tags compile directly to string constants:

```twig
<!-- src/views/index.temple.html -->
{% extends "_base.temple.html" %}
{% block content %}<h1>Hello!</h1>{% end %}
```

```odin
// Generated views/temple.odin
index :: `<!DOCTYPE html>...<h1>Hello!</h1>...`
```

## Template Syntax

### Parameters & Odin Imports

* `{% params x, y: int %}`: Declares parameters on the generated Odin procedure (`foo :: proc(x, y: int, allocator := context.allocator) -> string`).
* `{% import alias "pkg:path" %}` or `{% import "core:strings" %}`: Imports an Odin package for use in template expressions (template files like `"components.temple.twig"` continue to import macros).

### Output & Escaping

* `{{ expr }}`: HTML-escapes `&`, `"`, `'`, `<`, `>`, and `` ` `` for strings/runes/enums and writes integers, floats, and booleans directly without casts.
* `{{{ expr }}}`: Writes unescaped output (trusted HTML fragments). You can also wrap values in `temple.raw(s)` (`temple.Raw`), which outputs unescaped even inside `{{ ... }}`.
* `safe_url(url, fallback := "")`: Allows `http:`, `https:`, `mailto:`, `tel:`, and relative URLs while blocking `javascript:`, `data:`, `vbscript:`, and control-character-obfuscated schemes.

### Conditionals & Loops

```twig
{% if count == 0 %}
	Empty
{% elseif count == 1 %}
	One item
{% else %}
	{{ count }} items
{% end %}

{% for item in items %}
	<li>{{ item.name }}</li>
{% end %}
```

### Layouts (`extends`, `block`, `super`)

Prefix layout files with `_` (e.g. `_base.temple.html`) so they are not emitted as standalone template procedures:

```twig
<!-- _base.temple.twig -->
<html>
	<title>{% block title %}App{% end %}</title>
	<body>{% block body %}{% endblock %}</body>
</html>
```

```twig
<!-- page.temple.twig -->
{% extends "_base.temple.twig" %}
{% params user: string %}
{% block title %}{% super %} - Home{% endblock %}
{% block body %}<p>Welcome {{ user }}</p>{% end %}
```

### Embeds

Prefix partial files with `_` (e.g. `_header.temple.twig`):

```twig
{% embed "_header.temple.twig" %}
{% embed "_card.temple.twig" with card %}
```

### Macros & Imports

```twig
<!-- components.temple.twig -->
{% macro badge(label: string, count: int) -%}
<span class="badge">{{ label }}: {{ count }}</span>
{%- end %}
```

```twig
{% import "components.temple.twig" %}
{% params unread: int %}
{% call badge("Inbox", unread) %}
```

### Comments & Whitespace Control

* `{# compile-time comment #}` is stripped completely from generated Odin code.
* Adding `-` inside any delimiter (`{{-`, `-}}`, `{{{-`, `-}}}`, `{%-`, `-%}`, `{#-`, `-#}`) trims adjacent whitespace and newlines.

## Editor Support

See [editors/README.md](editors/README.md) for Tree-sitter and filetype configuration snippets for Neovim, Helix, Zed, and VS Code.

## Testing

```sh
odin test cli -disallow-do
odin build cli -disallow-do -out:temple_cli.exe
./temple_cli.exe tests/templates -out:tests/generated_templates.odin -pkg:temple_tests -runtime:..
odin test tests -disallow-do
```
