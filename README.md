# Limn

An HTML and CSS engine in Zig, for building UIs inside your own app.

Limn lays out the page and gives you a list of drawing commands. You draw
them with your own renderer. No JavaScript.

## Build

Needs Zig 0.16.0+.

```sh
zig build test                                              # run the tests
zig build run -- view tests/pages/destiny2-inventory.html   # open a page
zig build lib                                               # build the C library
```

## Docs

- [Drawing the display list](docs/renderer.md)
- [Input and events](docs/interaction.md)
- [Supported CSS](docs/css-properties.md) and [HTML](docs/html-elements.md)
