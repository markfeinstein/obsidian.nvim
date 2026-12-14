---
title: "Bases (experimental)"
tags:
  - bases
  - experimental
---

# Bases (experimental)

Bases opens a native Neovim workspace and evaluates queries locally. It does **not** launch or require the Obsidian desktop app. Results are read-only by default. Editing a property, creating a note or saving a view prepares an unsaved buffer for review. The feature remains experimental; parity with the official Obsidian CLI is unverified.

## Usage

Install Node.js and the pinned evaluator dependency in the plugin checkout. For an existing installation, run:

```sh
npm install --ignore-scripts
```

For a clean checkout, CI job, or reproducible plugin-manager build, use the lockfile:

```sh
npm ci --ignore-scripts
```

Run the command from the directory containing this repository's `package-lock.json`. The dependency is required only for local Bases evaluation; without it, the workspace remains open in `backend_unavailable` state and does not invoke the Obsidian desktop app.

Run `:checkhealth obsidian` to check the optional Node executable, worker path, and installed evaluator version. When automatic inline and standalone rendering are both off, setup defers loading the Bases renderer until needed.

Use `:Obsidian bases --pick` to search the originating vault by filename or named view. Type to narrow the list, use `<C-n>` and `<C-p>` to move, and press `<CR>` to open or `<Esc>` to cancel. The preview runs the highlighted local query and shows up to ten rows. It never calls the desktop app.

Use command-line completion to find eligible files in the vault. Type `#` after a filename to complete a named view. For example:

```vim
:Obsidian bases Projects.base
:Obsidian bases Projects.base#Active
:Obsidian bases Projects.base#In\ progress
```

With the cursor on `![[Projects.base]]`, `![[Projects.base#Active]]`, or inside a fenced `base` block, `:Obsidian bases` opens that definition. While the source buffer stays loaded, the workspace tracks the original fence as you insert or delete lines above it. Removing that fence clears its results, even if a different Base takes its place. If you unload the source, reopen the Base to pin it again.

Automatic inline results and standalone `.base` rendering are opt-in:

```lua
require("obsidian").setup {
  bases = {
    date_format = "%Y-%m-%d %H:%M",
    partial_formulas = false, -- opt in to #ERROR cells for display-only failures
    inline = {
      enabled = true,
      debounce_ms = 120,
      max_rows = 20,
      max_width = 100,
      max_diagnostics = 4,
    },
    standalone = {
      auto_open = true,
    },
  },
}
```

When inline rendering is enabled, every eligible linked or fenced Base in an opened vault note evaluates automatically with the containing note pinned as `this.file`. Each result appears in a focusable scratch-buffer panel anchored below its definition. Blank virtual lines reserve screen space for the panel, so the Markdown buffer text, modified state, and on-disk bytes remain unchanged. Table and list views render natively. Other presentation types use an explicit bounded table fallback inline while remaining available in the full workspace.

With the default Obsidian mappings, press `<CR>` on the embed or anywhere inside a fenced Base to focus its first result. If you use custom mappings, run `:Obsidian bases-inline focus`. You can also click a row or reach a visible panel with `<C-w>w`. Panels stay inside the note window as you scroll. If you focus a loading embed, the cursor follows its first result unless you move away. Refreshes keep previous rows visible until new results arrive.

Use `j`/`k` to move and `V` to select real buffer lines. On a result row, `<CR>`, `gd`, `grd`, `<C-]>`, and `vim.lsp.buf.definition()` open the represented note or file in the containing note window. Press `q` to return to the note without opening a row.

Use `:Obsidian bases-inline toggle`, `:Obsidian bases-inline refresh`, `:Obsidian bases-inline enable`, or `:Obsidian bases-inline disable` to control the current note. Manual refresh invalidates only the originating vault index before reevaluation. The defaults bound inline output by `max_rows`, `max_width`, and `max_diagnostics`.

In a focused panel, `e` edits a table cell in the target note buffer; it cannot edit the embedding note. Use `/` for literal search, `f` for rules on displayed properties, `s` for sorting and `p` for a note preview when there is room. The temporary controls belong to one embed. `:Obsidian bases --pending` finds edited notes even if they leave the result. Write each change explicitly.

Display limits come from the source vault. Moving a linked embed or fence by inserting text above it preserves its display state. Removing or retargeting a link resets that state.

Inside a panel, `za` collapses one embed to its heading or restores its previous display. `zA` switches between all returned rows and the configured row bound, opening a collapsed embed. From the source embed, use `:Obsidian bases-inline collapse`, `expand`, or `reset` for heading-only, all rows, or bounded rows. Expansion still respects the saved query limit, width, and diagnostic bounds.

Standalone auto-open uses the **target vault's** settings, even if another vault is active. When enabled, opening an eligible `.base` file replaces the current window with its rendered workspace. Use `:Obsidian bases --raw` to return to the source definition. That buffer remains in raw-edit mode for subsequent reads, avoiding automatic-render recursion; `:Obsidian bases` still renders it explicitly.

Linked targets prefer an exact file beside the containing note, then an exact vault-root path. Otherwise, shortest-path targets such as `![[Projects.base]]` or `![[Bases/Projects.base#Active]]` resolve only when a unique eligible vault file matches. The bounded fallback excludes internal, ignored, and outside-real-vault files; ambiguous targets require a more specific vault-relative path. Absolute and explicitly relative targets never fall back to a different file elsewhere. Short-path lookup and command completion share a filename index scoped to the vault and its ignore rules. If a filesystem event was missed, use `:Obsidian bases-inline refresh` in the containing note.

## Editing a Base

To preview a new definition before saving it, edit a named `.base` buffer in an existing, eligible vault folder and run `:Obsidian bases` without a target. Changes refresh the open workspace. A missing linked file is still an error, and unsaved definitions cannot be compared with the CLI.

Open a raw `.base` file or use `:Obsidian bases --raw` from its workspace. Unclaimed buffers get YAML highlighting. In YAML buffers, Neovim diagnostics check the unsaved definition after a short pause. They cover YAML, view structure, sort and grouping options, and the syntax of filters, formulas and custom summaries across views. These checks do not run the query. Without Node.js or the evaluator package, schema checks still work and a warning explains why expression checks were skipped. Expression checks have a three-second deadline and accept up to 256 expressions and 128 KiB of input.

In Insert mode, press `<C-x><C-o>` to complete note properties, `file.` fields or `formula.` names in expressions and property lists. For example, type `formula.` in a view's `order` list to see formulas from the current buffer. If another plugin owns `omnifunc`, use `<C-x><C-u>` instead. Existing completion functions are never replaced. Entering Insert mode starts the vault property scan asynchronously; try completion again if the index is still warming up.

## Using a workspace

Table and list workspaces start on the first result. Table rows occupy one screen line. Lists can put each extra property on its own line. Scroll horizontally to see wide columns. When results reorder, the cursor follows the selected file if it is still present. Workspace result rows are ordinary selectable buffer lines with `cursorline` enabled. The workspace attaches `obsidian-ls`, so `vim.lsp.buf.definition()` and any LSP definition mapping resolve the note or file represented by the row. This also works for the card under the cursor in Kanban and cards views.

Workspace actions:

- `<CR>` or a double-click opens a row or toggles a group heading. On a table cell containing a wiki or Markdown link, it opens the linked vault file instead. A formula such as `link("B", "Bee")` displays **Bee** and opens the resolved note **B**. Lists with multiple links offer a picker. Missing, ambiguous, external, and out-of-vault targets are not followed. Use LSP definition to open the row itself.
- `v` picks a view in the same definition, keeping the original containing note pinned. Switching views clears temporary sorts, filters, column choices, widths and collapsed groups. If the selected view was renamed or removed, press `v` to choose a remaining view.
- `S` copies the current view, filters, sort and visible column order to a new named view in the unsaved `.base` buffer. Review the change and use `:write` to persist it. This works for standalone and linked definitions, not fenced blocks. The original view stays intact.
- `P` lists unsaved note edits, new notes and view drafts from Bases in this vault. Open a buffer in a split to review it, even when a filter or limit has hidden its row. The workspace also shows a pending count. After closing it, use `:Obsidian bases --pending` from the same vault.
- `s` sorts by a displayed property, ascending or descending. Choose **Saved order** to restore the definition's sort.
- `/` filters by case-insensitive literal text in paths or displayed values. Submit an empty prompt to clear it.
- `f` adds a property rule, including on a hidden property or formula. Choose equality, containment, empty/filled or a numeric comparison. Text comparisons ignore case and treat input literally. Press `f` again to add a rule, switch between matching **all** or **any**, remove one rule or clear the set.
- `c` shows or hides one table column. Newly shown columns appear on the right. Keep at least one visible, or choose **Reset columns and widths** to return to the saved layout.
- `+` and `-` widen or narrow the selected table column by four screen cells. A count multiplies the step. `=` restores its automatic width.
- `p` toggles a floating preview of the selected note. It follows the cursor without moving focus, prefers unsaved text and looks for the body in the first 128 lines. Moving off a note, refreshing or leaving the workspace closes it.
- `n` starts an unsaved note from a supported view. Enter a new vault-relative path in an existing folder, for example `Tasks/Write proposal`. See [Creating notes and moving cards](#creating-notes-and-moving-cards).
- `e` edits or adds the top-level note property under a table cell. Scalar, link/date-shaped string, and scalar-list cells use type-aware prompts. Only parsed `md`, `markdown`, and `qmd` note rows inside the originating vault are editable; attachments, `.base` definitions, and other files remain read-only. List-layout rows remain navigation-only.
- `t` changes the note property under the selected table cell in an unsaved, conflict-checked `.obsidian/types.json` buffer.
- `]g` and `[g` move to the next or previous group or Kanban column.
- `za` collapses or expands the current vertical group.
- In Kanban and cards views, `h`/`l` move horizontally and `j`/`k` move vertically between cards.
- On a Kanban card, `m` moves it to another writable column by changing the grouped property in the unsaved note buffer.
- In cards views with an image property, `i` probes terminal image support and toggles one explicit local PNG preview.
- `I` explicitly enables or disables viewport-aware thumbnails for visible cards.
- `C` asks for confirmation, then compares the current saved Base view with `obsidian base:query` without replacing local results.
- `r` rescans the originating vault and refreshes the query while preserving collapse state and clearing prior comparison diagnostics. This recovers disk changes even when file-watch events were missed; automatic refreshes remain incremental.
- `q` closes the workspace buffer.
- `?` displays the available actions.

Temporary controls survive a refresh. Only `S` changes the definition, and it refuses duplicate names, stale sources and edits that cannot preserve the original YAML data. It converts temporary filters to Base expressions, matching search text against the path and visible values. Check searches on dates, links or lists: expression text can differ from the terminal display. Column widths and collapsed groups stay local. The property rules and text search narrow the saved filters. Sorting and filtering run before the saved limit. Clear temporary sorts, filters and column choices before comparing with the CLI.

### List layout

```yaml
views:
  - type: list
    name: Reading
    order: [file.name, author, status]
    markers: number
    indentProperties: true
```

Use `markers: bullet` (default), `number` or `none`. With `indentProperties: true`, each additional non-empty value appears below the first. Every property line opens the same file; inline row limits still count files. Otherwise, set `separator: " · "` to customize the default comma and space. Numbering restarts in each group. See [Obsidian's list settings](https://help.obsidian.md/bases/views/list).

## Creating notes and moving cards

Place the cursor on a grouped row, card, group heading or empty Kanban column before pressing `n` to seed its editable group value. The new note also uses simple scalar equalities such as `kind == "task"` or `note.done == false` in global and view filters, including structured `and` branches. It does not infer defaults from `or`, `not`, functions, formulas or complex expressions, so the note may need further edits to match the view. No unrelated properties are copied. Conflicting defaults, unsafe values, existing files and existing buffers are refused.

A Kanban move uses the destination's typed scalar, not its displayed label. The picker includes empty columns declared by `groupOrder`, but not null targets, reserved properties (`id`, `aliases`, `tags`), computed groups or incompatible types. Moves use the same source and type revision checks as table edits.

**Nothing is saved automatically.** Review the modified buffer and write it explicitly. Neither action changes column order or edits the Base.

For an existing note, `e` and `m` validate the full proposed YAML before changing the buffer. Under the default frontmatter policy, `:write` preserves that exact patch, including neighboring keys and trailing comments, instead of regenerating the frontmatter. An intervening edit or a custom frontmatter policy restores ordinary write behavior. Pre- and post-write callbacks still run.

## Dates and summaries

`bases.date_format` accepts strftime or Moment-style formats, for example `"%Y-%m-%d"` or `"MMM D, YYYY"`. File timestamps display in local time by default; filters and sorting still use the original instants.

A table's `summaries` maps displayed properties to built-ins. For example:

```yaml
views:
  - type: table
    name: Effort
    order: [file.name, hours, done, file.mtime]
    summaries:
      file.name: Filled
      hours: Sum
      done: Checked
      file.mtime: Latest
```

- Counts: `Filled`, `Empty`, `Unique`, `Checked` and `Unchecked`.
- Numbers: `Sum`, `Average`, `Min`, `Max`, `Median`, `Range` and `Stddev` (population).
- Dates: `Earliest`, `Latest` and `Range` (seconds).

One footer summarizes typed results after filtering, sorting and limiting. It excludes groups hidden by `groupOrder` but includes collapsed rows and rows beyond the inline display bound. It is not a note and cannot be opened or edited. To define a custom footer, name the expression in the **top-level** `summaries` mapping and select it for a column in the **view's** `summaries` mapping. The variable `values` contains the column's values in result order, with missing entries represented as null.

```yaml
summaries:
  AverageHours: values.mean().round(2)
  Completed: values.filter(value == true).length
views:
  - type: table
    order: [file.name, hours, done]
    summaries:
      file.name: Filled
      hours: AverageHours
      done: Completed
```

If a selected expression fails, the result is partial. The other footer cells and matching rows stay visible.

## Architecture and reuse points

The implementation is modular under `lua/obsidian/bases/`:

- `definition.lua` parses `.base` YAML with the existing `obsidian.yaml` parser and selects a named view.
- `editor.lua`, `validation.lua` and `completion.lua` provide raw-buffer diagnostics and completion separately from rendering.
- `paths.lua` shares scoped filename lookups between embeds and command-line completion.
- `index/files.lua` owns a lazy, process-local vault index covering arbitrary file extensions. It incrementally consumes the shared watched-file feed and excludes vault internals and configured ignore paths.
- `source.lua` converts shared all-files rows into evaluator contexts, overlays loaded modified Markdown buffers without writing them, and builds incoming-link metadata only for definitions that reference `file.backlinks`.
- `properties/types.lua` reads and validates vault-scoped `.obsidian/types.json`, caches it by revision, observes loaded-buffer changes, and invalidates from the shared watched-file feed.
- `properties/types_edit.lua` locates exact JSON member ranges and applies expected-type and revision-checked type changes without regenerating unknown metadata or writing the file.
- `cache/note.lua` exposes its existing row builder for in-memory source lines and an opt-in complete-property mode, so the all-files index does not introduce a competing frontmatter/tag/link parser or alter the compact persistent-cache schema.
- `worker.lua` owns one persistent, process-wide JSONL Node worker with cancellable requests, ten-second deadlines, and restart-on-timeout recovery. Individual query refreshes are versioned separately from worker lifetime.
- `evaluation.lua` shares equivalent in-flight requests with independent cancellation. The worker keeps separate normalized snapshots for ordinary and backlink queries. Repeated requests reference them by ID. Edits with stable paths and links send changed rows only. Renames, graph or type changes, rescans and worker restarts trigger full replacements. Each request still evaluates its own filters, formulas and pinned context.
- `controls.lua` and `rules.lua` manage temporary view choices. `preview.lua`, `links.lua`, `create.lua` and `summary.lua` provide note previews, link navigation, new-note defaults and table footers.
- `query.lua` produces the shared typed result model used by the workspace, including scalar groups and manual group order, and rejects late refresh results.
- `edit.lua` applies expected-value and revision-checked patches to exact YAML scalar ranges, edits scalar lists in flow or block form, and inserts missing scalars without regenerating frontmatter.
- `layout.lua` builds table, list, Kanban, and cards text and geometry without owning buffers, queries, or image resources. It preserves source rows for navigation and editing.
- `workspace.lua` manages buffers and windows, applies layouts, and owns collapse state, native card/group motions, note navigation, guarded table-cell editing, explicit image previews, and the bounded viewport-thumbnail lifecycle.
- `images.lua` resolves supported local card image properties without fetching external resources.
- `compat.lua` centralizes Neovim capability checks, guarded `vim.system` startup, and experimental `vim.ui.img` detection, terminal probing, display, repositioning, and cleanup.
- `compare.lua` owns the bounded, explicitly confirmed `obsidian base:query ... format=json` comparison, snapshot comparability checks, and path-set diagnostics.
- `scope.lua` captures each workspace's originating real vault root, config directory, and ignore rules so later workspace switches cannot redirect its query, image, edit, or CLI operations.
- `embed.lua` and `parse/embeds.lua` resolve linked and fenced definitions with source-aware Markdown exclusions and pinned containing-note context.
- `inline.lua` reconciles embedded definitions, renders bounded focusable scratch-buffer panels over reserved virtual-line space, maps result rows back to source files, debounces refreshes, rejects obsolete callbacks, and disposes panel/query state as definitions disappear.
- `standalone.lua` handles opt-in current-window rendering for vault `.base` files and the explicit raw-definition escape.

The result identity includes the vault, Base identity and revision, selected view, pinned context path and revision, and evaluator backend/version.

## Supported syntax

The local backend currently supports:

- Valid Bases YAML with global and view-level filters.
- Expression and structured `and`/`or`/`not` filters supported by `obsidian-bases-expression`.
- Formula evaluation supplied by that evaluator. Interactive views request only their columns, sort keys, grouping, image and summary properties. Filters and formulas resolve further dependencies as needed. An unrelated formula that fails in another view does not invalidate this one.
- `order` property columns.
- Basic `sort` entries with `property` and `ASC`/`DESC` direction. Declared date/datetime properties and date-valued formulas sort chronologically, including timestamps with different UTC offsets; original note values remain intact for display and editing.
- `limit`. When sorting mixed values, ascending groups booleans, numbers, strings, then collections, followed by null or missing values. Descending reverses the value order. Paths break ties.
- Every non-internal, non-ignored vault file as a candidate, including attachments, `.base` definitions, and arbitrary extensions.
- Decoded Markdown frontmatter values in the process-local index, including nested lists and objects. Empty mappings retain `{}` identity and empty sequences retain `[]` identity through evaluator JSON. For example, `tags: []` satisfies `file.hasProperty("tags")`, but a missing `tags` key does not. Nested objects and lists remain read-only.
- Basic `file.*` metadata for every indexed file, plus tags, links, embeds, and dependency-gated `file.backlinks` for Markdown-like notes. Link metadata includes unresolved internal targets but excludes external URLs. `file.tags` includes body and frontmatter tags; the note property `tags` is frontmatter-only.
- `file.ctime` uses filesystem birth time when available, so edits and permission changes do not change a file's creation date. On filesystems that do not expose birth time (missing or zero timestamp), it falls back to metadata-change time.
- Linked embeds and fenced `base` blocks.
- Pinned `this` and `this.file` context for embedded Bases, including `author == this` and `authors.contains(this)`.
- Minimal editing and insertion of top-level scalar note properties. Missing values infer booleans, numbers, and null from explicit YAML-like literals; other input is stored as a string.
- Type-aware editing for scalar lists using YAML flow-list input such as `[one, "two words"]`.
- Declared property types from `.obsidian/types.json`, including text, list (`multitext`), number, checkbox, date, datetime, aliases, and tags.
- Guarded declared-type changes from table cells, including creation of missing metadata in an unsaved buffer and exact replacement/insertion inside existing JSON objects.
- Wikilink-shaped scalar properties and list elements are evaluator Link values even when metadata is missing or declares text/list types. Filters, formulas, `file.properties`, and pinned file properties share this behavior; ordinary text and the original Lua source values remain unchanged.
- Link editing for wiki/Markdown-link-shaped text values; a bare target is wrapped as a wikilink.
- ISO date/datetime validation driven by declared types, with conservative value-shape fallback when metadata is missing. Datetimes accept `YYYY-MM-DDTHH:mm` (or a space separator), optional `:ss` and fractional seconds, and optional `Z` or signed `HH:mm`/`HHmm` offsets. Edits preserve the supplied timezone and precision.
- Declared date/datetime types convert present values to evaluator dates; missing and null dates remain null. Other declarations select the editor but do not implicitly convert query values: numbers, booleans, text, lists, and objects retain their underlying YAML types even when metadata disagrees. For example, `amount: "10"` with a number declaration remains a string, so `amount + 2` yields `"102"`; use `number(amount) + 2` for numeric arithmetic or explicitly edit the value to a number. A scalar with a list declaration remains scalar; use `list(value)` when an expression needs a list. This policy applies consistently to note properties, `file.properties`, foreign-file properties, and pinned `this.file.properties`. Wikilink recognition is independent of these non-date declarations.
- Native table, list, `kanban` and `cards` rendering.
- Scalar `groupBy.property` with `ASC`/`DESC` ordering.
- Manual `groupOrder`, including null and declared empty groups. Unlisted groups are hidden. Duplicate values are invalid rather than counting rows twice. The number `1` and the string `"1"` are distinct.
- Refresh-persistent collapse state and native group navigation.
- Horizontal Kanban columns sourced from scalar groups, with text cards and `h`/`j`/`k`/`l` navigation.
- Gallery-like cards grids that choose the number of 24-cell cards from the active workspace window width, with native card navigation.
- Optional, explicitly requested local PNG previews for configured card image properties when `vim.ui.img` and the attached terminal report support.
- Explicit viewport thumbnails with four reserved image rows per card, a maximum of twelve visible images, scroll/resize repositioning, offscreen cleanup, and generation-based stale-work rejection.
- Optional comparison against the official Obsidian CLI for saved Base files, reporting matching, local-only, and Obsidian-only paths while retaining the local result.

Unknown view types and configuration are preserved. Supported `table`, `list`, `cards`, and `kanban` types use native renderers; other evaluated views fall back to a read-only table without rewriting the saved type. Grouping is applied after the current local sort and limit. List/object group values disable grouping with an explicit diagnostic. Invalid directions, malformed sort and group specifications, negative limits, duplicate typed group keys and undefined formula columns invalidate the selected view. An invalid sibling view does not block a valid selection. Kanban without a supported scalar `groupBy` falls back to the table renderer with an explicit diagnostic.

Kanban supports keyboard moves, not drag-and-drop, cover images or rewriting column order. Empty manual groups still render as empty columns. Long boards use ordinary horizontal scrolling rather than a WebView-style canvas.

Gallery cards are read-only and use fixed 24-cell card sizing; Obsidian's pixel-based `cardSize`, image-fit, and aspect-ratio settings are preserved but not translated into terminal cell geometry. The active workspace window determines how many cards fit per row, with a one-card minimum. Resize events debounce reflow, preserve the selected card by path, update vertical navigation stride, and rebuild thumbnail geometry. If the same workspace buffer is visible in multiple windows, the active window drives the shared buffer layout.

Images are never probed or displayed automatically. Pressing `i` probes and toggles one card preview. Pressing `I` probes once and rerenders cards with four reserved thumbnail rows; only cards intersecting the visible vertical and horizontal viewport are considered, at most twelve local PNGs are loaded, and offscreen image IDs and bytes are removed. Scroll and resize events update screen placements. Every update increments a generation so scheduled work from an older viewport cannot overwrite the current layout.

Both image modes support only local PNG data through the experimental Kitty-protocol API. Stable builds without `vim.ui.img`, external URLs, colors, non-PNG formats, missing or ambiguous files, unsupported terminals, unavailable APIs, and cards outside the visible viewport remain text fallback with explicit messages. Images are removed on refresh, navigation, disable, or close. Experimental presentation is never required for query, navigation, editing, or comparison state.

Existing scalar edits replace only the parser-reported scalar lexeme. An existing null, including a blank `status:` field, can be filled when a recognized declared type supplies a compatible scalar editor. This also allows moving a card out of a null group. Scalar replacements must round-trip through the YAML parser with the intended value and type; numeric overflow, non-finite numbers, and values that lose precision during serialization are refused before mutation. Flow-list edits replace only the list value and retain a trailing property-line comment. Block-list edits replace the item lines while preserving the property key and unrelated frontmatter; comments inside the replaced item range are not retained. Missing properties are inserted immediately before a valid frontmatter closer, and notes without frontmatter receive a minimal frontmatter block at the beginning. An edit is refused when the query's expected value or source revision is stale. File properties, formula values, nested lists/objects, object properties, emptying block-style lists, untyped null transitions, multiline scalars/items, invalid, unclosed, non-mapping, or flow-root frontmatter, unsafe property names, and BOM-prefixed frontmatter creation remain read-only. Missing `id`, `aliases`, and `tags` still require dedicated insertion behavior. Edits are never auto-saved and do not claim multi-file atomicity or rollback.

CRLF note lines are normalized before shared parsing, so frontmatter, links, embeds, and backlinks retain their ordinary semantics. Guarded `.obsidian/types.json` edits remove line-terminal carriage returns before placing text in a `dos` buffer, allowing an explicit write to preserve CRLF without producing doubled carriage returns. General cross-platform CRLF note-edit coverage remains narrower than the index and type-metadata regression coverage.

The all-files query index can return attachments, `.base` files, and arbitrary extensions, but property editing rejects every row that is not a successfully parsed supported Markdown-like note. The direct edit API repeats the extension, parsed-note identity, source-revision, expected-value, property-type-revision, and originating-vault checks as defense in depth.

When property metadata is missing, editing falls back to conservative value-shape detection. When metadata is present, declared text remains text even if its value resembles a date, and missing values receive the declared editor and default. Unknown plugin-provided type names and unrelated top-level JSON members are preserved. Pressing `t` offers only recognized type names, replaces only the selected JSON string or inserts one member, and refuses invalid JSON, stale revisions, expected-type mismatches, unsafe property names, read-only buffers, and unsupported target types. Metadata edits remain modified in memory and must be written explicitly; the plugin never auto-saves `.obsidian/types.json`.

## Runtime dependencies

Local filter/formula evaluation uses the MIT-licensed `obsidian-bases-expression` package pinned exactly to `0.2.0` in `package-lock.json`. It requires:

- A Neovim build with `vim.system()`.
- Node.js available as `node`.
- `npm install --ignore-scripts` in an existing plugin directory, or `npm ci --ignore-scripts` for a clean lockfile-based install.

The package is headless and does not import private Obsidian APIs. Requests are JSON encoded and sent to a persistent worker; formulas are not executed through JavaScript `eval`, Lua `load`, or shell interpolation.

CLI comparison is optional and separate from local evaluation. It requires the official `obsidian` CLI with `base:query` support. Pressing `C` warns that the official CLI may start the desktop app and requires confirmation before invoking an exact argument vector with a five-second deadline. Comparisons are refused as non-comparable when the saved Base revision changed, the result depends on an embedded context, or unsaved Base, note, or property-type overlays would make the CLI observe a different snapshot. Missing executables, nonzero exits, timeouts, malformed JSON, opaque result shapes, and stale callbacks are diagnostic-only; they never replace or invalidate the local result.

## Degradation and correctness

The workspace explicitly displays backend, freshness, status, completeness, and diagnostics.

- A missing Node runtime or package leaves the workspace open in `backend_unavailable` state.
- Invalid Base YAML or a structural error in the selected view leaves the workspace open in `invalid` state. The raw editor checks all views. A mistake in another view does not block a valid selection.
- Invalid, unclosed or non-mapping **note** frontmatter makes the result partial. Diagnostics name up to five affected paths and count the rest. File-only matches remain available without treating malformed properties as reliable.
- Unsupported or failed evaluation is `unsupported`, not an empty result. The pinned evaluator is guarded at each evaluated expression node so boolean operators, conditionals, and list predicates cannot hide runtime errors; short-circuited branches are not evaluated.
- With `bases.partial_formulas = true`, a runtime error in a display-only formula shows `#ERROR` and a diagnostic instead of dropping the table. The result is partial. Built-in and custom summaries skip failed cells and mark affected totals `(partial)`. Syntax, filters, search, sorting, grouping and card-image dependencies stay strict.
- A valid zero-row query remains a current result and is distinct from unsupported evaluation.
- A temporary parse error in the same definition keeps the last verified result visible as stale. Stale rows cannot be edited. Removing or retargeting an embed clears the old rows. A matching file event retries a missing linked Base.
- Hidden workspaces and panels defer refreshes until visible again. Queries share prepared rows while the vault index, unsaved buffers and backlink requirements match. Completed answers are not cached: time-dependent expressions can change.
- Late asynchronous results cannot replace a newer refresh. Obsolete evaluator requests are cancelled, every request has a finite deadline, and a timed-out worker is terminated before the next request starts a replacement.
- Obsidian desktop and CLI are never invoked automatically; only the confirmed `C` action can call the official CLI.
- Property edits and insertions fail closed on replaced source buffers, changedticks, disk stat changes, expected-value or type-revision mismatches, invalid frontmatter, unsupported or nested values, unsafe keys, read-only buffers, non-note targets, and paths outside the originating real vault.
- Missing property metadata is a supported fallback state. Invalid metadata is surfaced as a partial-result diagnostic and is not partially interpreted.

The local candidate set covers every non-internal, non-ignored file whose real path remains inside the originating vault. Backlinks are computed from the same process-local snapshot when filters, formulas, or view configuration reference backlinks. Dependency detection also conservatively enables them for bracket expressions, whose computed keys may resolve to `backlinks`; ordinary definitions without those references do not pay the incoming-link indexing cost. Backlink source files are deduplicated by path, relative links are resolved from their source directory, supported `md`/`markdown`/`qmd` extensions share extensionless lookup, and ambiguous shortest-path links remain unresolved. Wiki links, Markdown links and computed links try the source directory before the vault root, then a unique suffix. For extensionless links, exact `.md` filenames take priority over alternate extensions. Use an explicit extension to distinguish files with the same stem. Use `/` to force a root path. YAML comments do not create backlinks. Writes to `.md`, `.markdown` and `.qmd` update the index immediately, without waiting for a watcher. Duplicate watcher notifications and internal changes do not invalidate an unchanged snapshot. Use `r` for a full rescan. The persistent cache remains compact and lossy for compatibility; complete property values and dependency-gated backlinks live only in the process-local index used by Bases.

## Verification

Focused mini.test coverage in a prepared development checkout includes:

- Definition parsing, named view selection, and invalid YAML.
- Local filter evaluation, sorting, empty results, unsupported expressions, and missing runtime detection.
- Distinct `this.file` contexts for one Base.
- Arbitrary file extensions, attachment/file metadata filtering, ignored/internal and outside-real-vault path exclusion, incremental create/change/delete/rename events, complete property values, empty mapping/list identity, dependency-gated and deduplicated backlinks across supported note extensions, CRLF parsing, modified-buffer overlays, and Markdown source preservation.
- Minimal scalar source-range patches and insertions, flow/block scalar-list updates, note-only and originating-vault enforcement, declared-type revision checks, metadata invalidation, evaluator type propagation, frontmatter creation, stale-prompt rejection, expected-value checks, and no automatic disk writes.
- Exact JSON declared-type replacement/insertion, unknown-member preservation, missing-file buffers, expected-type conflicts, stale metadata revisions, workspace type selection, and unchanged on-disk metadata.
- Late-result rejection, independent cancellation, hidden-view recovery, early focus, per-embed collapse and expansion, stale rows and missing-target recovery.
- Raw Base diagnostics and completion, named-view switching, temporary filter rules, column visibility and resizing, live note previews, timestamps, built-in and custom summaries, formula links, guarded Kanban moves and unsaved note creation.
- Scalar grouping, list rendering, Kanban navigation, width-aware cards grids, selected-card preservation across reflow, dynamic navigation stride, image resolution, capability probing, explicit PNG previews, viewport bounds, twelve-image limits, resize/reposition updates, stale-generation rejection, cleanup, and text fallback states.
- Official CLI command construction, JSON path extraction, match/difference summaries, explicit confirmation, saved-revision and overlay comparability checks, stale comparison cleanup, and unavailable/error states.
- Simulated stable-Neovim capability paths with `vim.ui.img` and `vim.async` absent, guarded `vim.system` setup failures, and cards text fallback.
- Real `:Obsidian bases` command execution, read-only rendering, note navigation, refresh, and operation without Obsidian desktop.
- Linked and fenced embedded Bases, named views, multiple automatic focusable panels, selectable result rows, definition navigation, source exclusions, bounded output, stale-callback rejection, cleanup, and distinct pinned daily-note contexts.
- Standalone `.base` automatic workspace entry, raw-definition escape, and outside-vault exclusion.

Actual `NVIM v0.13.0-nightly` terminal UI runs confirmed the workspace layout, arbitrary file rows, dependency-gated backlinks rendered as source paths, grouped lists, Kanban navigation, cards navigation, and immediate result refresh. In attached Rex terminals, a cards workspace reflowed from three to two columns when its active window narrowed, and an inline panel reserved space below its embed, accepted `<C-w>w` focus and Visual-line selection, then opened its selected note with `gd`. The selected-card and inline-panel behaviors are covered by the same real code paths in focused tests. The `t` action changed `priority` from text to number in a modified metadata buffer while the on-disk `.obsidian/types.json` remained byte-for-byte unchanged. Earlier runs confirmed explicit single-image and viewport-thumbnail display and cleanup.

The full test suite passed on Neovim 0.12.7 and on 0.13 and 0.14 nightly builds. A separate terminal test opened the picker, previewed a view, edited a note so it left the results and reopened it with `P`. The change remained unsaved. Mocked backends cover CLI command construction, comparability and result handling, but no end-to-end comparison against an installed official `obsidian` CLI is claimed.

The Tests workflow uses Node.js 22 and runs `npm ci --ignore-scripts` before `make test`, so clean CI installs the pinned evaluator. The repository's full suite can still expose an environment-dependent failure group in `tests/lib/test_moment_parse.lua` under local DST/timezone conversion; the CI-like UTC run is the portable baseline.

## Next milestones

The remaining release checks are an explicitly authorized end-to-end official CLI comparison and broader Linux/macOS/Windows terminal coverage. Broader Bases syntax and visual fidelity remain subsequent enhancements after those checks.
