# Could the site be written in Pyking?

This is an analysis, not a plan: whether the website described in
[website.md](website.md) could be built with Pyking and tinyweb instead
of Astro and Starlight, and what is missing if not.

**The short answer.** Not as a tinyweb program. tinyweb is meant for
programs with a canvas, widgets and sound. A documentation site is
mostly a set of linked documents, and tinyweb has none of the parts
documents need: links, headings, lists, tables or code blocks. Pyking
the language is not what stands in the way. A site like this one could
be built by a **generator written in Pyking**: a command-line program
that reads `sitesrc/` and writes HTML files, the way Astro does now.
That needs a handful of libraries Pyking does not have yet. Nothing
about the language itself would have to change. The parts that run in
the browser could be Pyking too, compiled with the `web` target, given
a library that reaches the page's DOM.

The rest of this part explains this answer. It first lists what the
site is made of, then looks at two ways the site could be written in
Pyking, and ends with what would be needed and in what order.

### What the site is made of today

| Part | What it does | Done by |
|---|---|---|
| Staging | Gathers the pages, the help, the library pages, the tinyweb downloads, the runtime, the grammar and the `llms*.txt` files into `build/` | `tools/site/site.py`, `tools/help/*.py`, `tinywebdoc.py`, `aidoc.py` (Python) |
| Markdown to HTML | About 4,400 lines in `sitesrc/` and the pages generated from `PYKING.md` and `lib/`: front matter, GitHub tables, links within the site | Astro's Markdown (remark and rehype) |
| Cells, tasks and quizzes | Turns ```` ```pyking ````, `stdin`, `quiz` and similar blocks into runnable cells | `src/remark-pyking-cells.mjs`, a remark plugin |
| Code highlighting | About 300 Pyking blocks, plus `sh`, `python`, `json`, `java`, `c`, `elisp`, `lua`, `toml`, `yaml` and others | Shiki, through Expressive Code, with a TextMate grammar written from the compiler's keyword lists |
| Layout and theme | The header, the left menu, the dark and light themes, the mobile menu, the 404 page and redirects | Starlight, `src/components/*.astro`, `src/styles/site.css` |
| Search | A full-text index built at build time, and a search box | Pagefind, through Starlight (a separate tool, written in Rust, with a WebAssembly client) |
| In the browser | Each section kept open in its own frame, reloading onto a new build, running cells, the playground | `public/site/shell.js` (519 lines), `cells.js`, the playground page, all JavaScript; the compiler bundle `pyking.js` |
| Serving | A static directory, served by any web server | `pyk serve website` works |

Only the staging is Python of our own. The rest is Astro, Starlight,
Shiki and Pagefind, plus about 1,200 lines of our own JavaScript,
Astro components and CSS. The compiler bundle that runs cells and the playground is
OCaml, compiled to JavaScript. Whichever way the site is written, the
bundle stays as it is, and the site only loads it.

### First way: the site as one tinyweb program

Here the site would be one Pyking program, compiled with
`pyk compile -t web`. It would build the page at run time out of
tinyweb's `label`, `button`, `layout.row` and `layout.column`.

This is what tinyweb offers today:

- **Widgets:** a canvas to draw on, labels, buttons, sliders,
  checkboxes, radio buttons, choice lists, text and number inputs, and
  a text area.
- **Layout:** rows and columns of those widgets.
- **Styles:** for the page and for each kind of widget, set with
  `page_style`, `set_style` and similar functions.
- **Events and time:** the mouse, the keyboard, timers and the frame
  clock.
- **Sound:** samples, tones and a beat.
- **Files:** saving a file, and reading one that the user picks.

Everything is placed below what came before, and every text is set as
plain text: a label's text is its `textContent`.

A documentation site needs the following, and tinyweb has none of it:

| Need | Why the site needs it | tinyweb today |
|---|---|---|
| **Links and addresses** | Every page has its own URL, and links go from page to page and to a heading within a page. The back button, bookmarks and links from outside all depend on this. | No links, no anchors, and no reading or changing the address. A tinyweb program is one page with one address. |
| **Document text** | Headings, paragraphs, lists, tables, code blocks, and inline code, bold and links within a sentence. | Labels hold plain text in one style. There is no way to mix styles within a paragraph. |
| **A long, scrolling page that reflows** | Pages of hundreds of lines, read on a phone or a wide screen. A menu that collapses on narrow screens. | Rows and columns of fixed widgets. There are no CSS media queries and no page that flows. |
| **Content that is there without running anything** | Search engines, `llms.txt` readers, and links shown in chat programs read HTML without running JavaScript. Pages should also appear at once and work without JavaScript. | The page is empty until the program has run and built it. |
| **Loading text over HTTP** | Fetching a page's text or the search index when it is needed. | Only samples and pictures are fetched. `net.file_button` reads a file the user picks, not a URL. |
| **Frames and messages** | The playground and the sections kept open (`shell.js`) use iframes and `postMessage`. | Neither exists. |
| **Remembering choices** | The theme chosen and the menu's state (`localStorage`). | Not available. |
| **Accessibility** | Real headings, landmarks and focus order for screen readers. | Widgets are reachable, but there is no document structure for a screen reader to follow. |
| **Search** | An index built ahead of time, and a search box with results. | Would have to be written. The `text_input` widget could be the search box. |

These are not small gaps that could be filled one by one. They would
make tinyweb a different library: one about documents instead of
drawing and sound. tinyweb's design (a page built by commands sent from
a program, which may run on a server through `web_init`) is right for
what it does now, and it should stay that way.

**Verdict:** a single tinyweb program cannot be a site like this one,
and tinyweb is the wrong place to add what it would need. Single pages
of the site could still be tinyweb programs, for example an
interactive demo or a game in a tutorial. They can already be shown in
the notebook and the playground.

### Second way: a site generator written in Pyking

Here a Pyking program would do the work of `site.py` and Astro. It
would read `sitesrc/`, `PYKING.md` and `lib/`, and write a static
`website/` of HTML, CSS and JavaScript files. That is how this site
already works, and how every static-site generator works.

The language is enough for this. A generator is text processing:
reading files, parsing Markdown, building strings, writing files.
Pyking has datatypes and `match` for a Markdown syntax tree, maps for
the menu and the index, and `use mutation` for building strings
efficiently, which `joined_by` in `tinyweb.pyk` already does. Compiled
to C or OCaml, it would be fast enough for a few hundred pages.

What is missing is libraries. The table lists them, from most to least
needed.

| Need | Today | Missing | Work |
|---|---|---|---|
| **Files and directories** | `fs` has `read_text`, `write_text` and `exists` | Listing a directory, making a directory, copying, removing, reading and writing bytes (for pictures, fonts, the bundle), a file's modification time | Small. Add to `fs` on every target. The browser half refuses these, as it refuses the others now. |
| **Running other programs** | `sys` has `args`, `env` and `exit` | Running a command and reading its output and exit status. The site runs `pyk` to compile excerpts, tinyweb examples and zips. | Small to medium. One function in `sys` or a new `process` module. It cannot work in the browser. |
| **JSON** | None | Reading and writing JSON: `index.json`, `sidebar.json`, `build.json`, `version.json`, the bundle's manifest, the TextMate grammar | Medium. A `json` module with a `Json` datatype, a parser and a printer, written in Pyking. |
| **Markdown** | None | CommonMark, with GitHub tables, front matter (a small YAML subset), heading anchors, and a hook for the cell blocks that `remark-pyking-cells.mjs` handles today | Large. The biggest single part. It can be written in Pyking, but it is a few thousand lines, and it needs a test suite (the CommonMark spec tests). |
| **HTML output** | Strings only | Escaping, attributes, and page templates for the header, menu and footer | Small. An `html` module of escaping and helper functions. Templates can be ordinary Pyking functions. |
| **Highlighting code** | `pyk highlight` writes HTML for Pyking, from the lexer | Every other language the pages show: `sh`, `python`, `json`, `java`, `c`, `elisp`, `toml` and more. Shiki runs TextMate grammars, which need a full regular-expression engine (Oniguruma). Pyking has no regular expressions. | Medium if limited: reuse the compiler's highlighter for Pyking, write small hand-made highlighters for the half-dozen other languages, and leave the rest plain. Large if it should match Shiki: that needs a regex library first. |
| **Search** | None | An index of the pages' words, written at build time, and a search box that reads it in the browser | Medium. The indexer is ordinary text processing. The search box is browser code (see the next row). |
| **The page's DOM, from Pyking in the browser** | tinyweb only. The `web` target can call any module's `_external_browser.js` (`docs/modules.md`, "External modules"). | A `dom` module: finding and changing elements, events, the address and history, `fetch`, `localStorage`, `postMessage` and iframes, `matchMedia` for the theme | Medium. An external module with a JavaScript half, the way `fs` and `sys` have one. With it, `shell.js`, `cells.js`, the theme button and the search box could be Pyking compiled with `-t web`. Their size would grow, since each would carry Pyking's runtime. |
| **A server that reloads** | `pyk serve` serves a directory | Watching files and rebuilding, for writing pages (`make website-dev` uses Astro's dev server) | Small to medium: `pyk serve` plus a rebuild when a file changes. |
| **Assets** | `site.py` puts scripts under `v/<build>/` itself | Bundling and fingerprinting the CSS and pictures, which Astro does | Small. The build id approach already covers it. |

Some things are not missing, because they stay as they are:

- **The compiler bundle, the playground and the notebook** are already
  their own JavaScript programs. A Pyking-built site loads them exactly
  as the Astro site does.
- **Ace and KaTeX**, which only the playground and the notebook use,
  stay vendored JavaScript.
- **The CSS** is a stylesheet whichever program writes the pages. The
  site's own `site.css` would grow by the part Starlight supplies now:
  its layout, theme colours and mobile menu.

### What it would take, in order

Each step below is useful by itself. The site keeps working after each
one.

1. **Libraries a generator needs anyway:** directories, bytes and
   modification times in `fs`, running a command, and a `json` module.
   With them, `site.py`, `help.py`, `libdoc.py`, `aidoc.py` and
   `tinywebdoc.py` can be ported to Pyking one at a time, while Astro
   still does the rendering. This is the part that most benefits every
   Pyking user, not only the site.
2. **A Markdown module and an `html` module.** These replace Astro's
   rendering and Starlight's layout. Highlighting starts with Pyking
   alone (from the compiler) and plain text for other languages, and
   gains highlighters language by language. A Pyking search indexer
   with a plain search page replaces Pagefind. After this step, Node
   is no longer needed to build the site.
3. **A `dom` module, and the browser scripts in Pyking:** `shell.js`,
   `cells.js`, the theme button and the search box. This is optional,
   since those scripts can stay JavaScript; their size and how fast
   they start are what decide it.

Doing this would also be a good test of Pyking. The site generator
would be a real program of several thousand lines, built with `pyk`,
and kept working by `tests/test_site.py`. The cost is a Markdown
parser and its tests, plus the polish that Starlight gives for free
and that would have to be written and kept up: the mobile menu,
accessibility and search. That makes it a project of weeks, not days.
Astro should stay until step 2 reproduces the current site page for
page.

### What tinyweb itself could gain

Even if the site never moves, two gaps found here would be useful to
tinyweb programs:

- **Opening a URL** (a link button, or `open(url)`), so that a game or
  demo can link to its documentation.
- **Fetching text over HTTP**, so that a program on a page can load a
  data file that sits beside it. Today only samples and pictures are
  fetched.

Both fit tinyweb's model: one command sent to the page, and one answer
back to the program.
