# Temple

A compile-time, zero-overhead templating engine for Odin. Templates are transpiled directly into type-checked Odin procedures with no runtime template parsing or template file dependencies in production binaries.

## Features

* Familiar Twig/Jinja-like syntax (`{{ ... }}`, `{{{ ... }}}`, `{% ... %}`, `{# ... #}`)
* Compile-time transpilation to Odin with `-disallow-do` compliance
* Polymorphic output without manual type casts (`string`, `cstring`, integers, floats, `bool`, `rune`, and `enum` values)
* XSS-safe HTML escaping by default (`&`, `"`, `'`, `<`, `>`, `` ` ``) plus `safe_url(...)` scheme sanitization
* Explicit unescaped output via `{{{ ... }}}` or `temple.Raw` (`temple.raw(...)`)
* Template inheritance with `{% extends %}`, `{% block %}`, `{% endblock %}`, and `{% super %}`
* Reusable parameterized fragments with `{% macro %}`, `{% call %}`, and `{% import %}`
* Template embedding with optional context narrowing (`{% embed "..." with expr %}`)
* Whitespace trimming (`{{- -}}`, `{{{- -}}}`, `{%- -%}`, `{#- -#}`) and compile-time comments (`{# ... #}`)
* Pre-sized rendering helpers (`render_to_builder`, `render_to_string`, `render_to_bytes`) using `approx_bytes`
* AST-based Odin call-site scanning (`core:odin/parser`), source-mapped error traces, and `--watch` mode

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
    │   ├── *.temple.html
    │   └── temple.odin
    └── main.odin
```

Generate `temple.odin` directly into your views directory:

```sh
./temple_cli src -out:src/views -runtime:shared:temple
```

Flags:
* `-root:<dir>`: Project root to scan for `compiled` / `compiled_inline` calls (default `.`)
* `-out:<path>`: Output `.odin` file or directory (writes `temple.odin` if a directory is given)
* `-pkg:<name>`: Package name for the generated file (auto-detected from existing `.odin` files or `{folder_name}_gen` if omitted, e.g. `views_gen`)
* `-runtime:<import>`: Odin import path to the `temple` runtime package (default `temple`)
* `-watch`: Poll for `.odin` and `.temple*` changes and automatically re-transpile
* `-poll-ms:<ms>`: Polling interval in milliseconds for `-watch` (default `250`)

## Quick Example

```twig
<!-- src/views/home.temple.html -->
{% extends "base.temple.html" %}

{% block content %}
<h1>Hello, {{ this.name }}!</h1>
<p>Items: {{ this.count }}</p>
<a href="{{ safe_url(this.website) }}">Profile</a>
<div>{{{ this.badge_html }}}</div>
{% end %}
```

```odin
// src/main.odin
package main

import "core:fmt"
import "shared:temple"
import "views"

Home_Data :: struct {
	name:       string,
	count:      int,
	website:    string,
	badge_html: string,
}

home := views_gen.compiled("views/home.temple.html", Home_Data)

main :: proc() {
	html, err := temple.render_to_string(home, Home_Data{
		name       = "Laytan",
		count      = 10,
		website    = "https://example.com",
		badge_html = "<strong>Verified</strong>",
	}, context.temp_allocator)
	if err == nil {
		fmt.println(html)
	}
}
```

## Template Syntax

### Output & Escaping

* `{{ expr }}`: HTML-escapes `&`, `"`, `'`, `<`, `>`, and `` ` `` for strings/runes/enums and writes integers, floats, and booleans directly without casts.
* `{{{ expr }}}`: Writes unescaped output (trusted HTML fragments). You can also wrap values in `temple.raw(s)` (`temple.Raw`), which outputs unescaped even inside `{{ ... }}`.
* `safe_url(url, fallback := "")`: Allows `http:`, `https:`, `mailto:`, `tel:`, and relative URLs while blocking `javascript:`, `data:`, `vbscript:`, and control-character-obfuscated schemes.

### Conditionals & Loops

```twig
{% if this.count == 0 %}
	Empty
{% elseif this.count == 1 %}
	One item
{% else %}
	{{ this.count }} items
{% end %}

{% for item in this.items %}
	<li>{{ item.name }}</li>
{% end %}
```

### Layouts (`extends`, `block`, `super`)

```twig
<!-- base.temple.twig -->
<html>
	<title>{% block title %}App{% end %}</title>
	<body>{% block body %}{% endblock %}</body>
</html>
```

```twig
<!-- page.temple.twig -->
{% extends "base.temple.twig" %}
{% block title %}{% super %} - Home{% endblock %}
{% block body %}<p>Welcome {{ this.user }}</p>{% end %}
```

### Embeds

```twig
{% embed "partials/header.temple.twig" %}
{% embed "partials/card.temple.twig" with this.card %}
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
{% call badge("Inbox", this.unread) %}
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
./temple_cli.exe tests -out:tests/generated_templates.odin -pkg:temple_tests -runtime:..
odin test tests -disallow-do
```
