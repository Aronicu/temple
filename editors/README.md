# Editor Filetype Mappings

Temple templates use Twig/Jinja2-style delimiters (`{{ ... }}`, `{{{ ... }}}`, `{% ... %}`, `{# ... #}`). Mapping `.temple.twig`, `.temple.html`, and `.temple` extensions to Twig or Jinja2 grammars gives clean syntax highlighting in most editors.

## Neovim (`init.lua`)

```lua
vim.filetype.add({
  extension = {
    temple = "twig",
  },
  pattern = {
    [".*%.temple%.html"] = "twig",
    [".*%.temple%.twig"] = "twig",
  },
})
```

If using `nvim-treesitter`, install the `twig` parser (`:TSInstall twig`) and `html` parser for embedded HTML highlighting.

## Helix (`~/.config/helix/languages.toml`)

```toml
[[language]]
name = "twig"
file-types = ["twig", { glob = "*.temple.html" }, { glob = "*.temple.twig" }, { glob = "*.temple" }]
```

## Zed (`settings.json`)

```json
{
  "file_types": {
    "Twig": ["*.temple.twig", "*.temple.html", "*.temple"]
  }
}
```

## VS Code (`settings.json`)

Install a Twig or Jinja2 extension (e.g. `mblode.twig-language-2` or `wholroyd.jinja`), then add:

```json
{
  "files.associations": {
    "*.temple.twig": "twig",
    "*.temple.html": "twig",
    "*.temple": "twig"
  }
}
```
