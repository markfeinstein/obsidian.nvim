import { posix } from "node:path";
import readline from "node:readline";
import {
  compatibilityProfile,
  compileExpression,
  compileFormulaSet,
  createFileContext,
  dateValue,
  errorValue,
  Evaluator,
  fileValue,
  fromJs,
  isTruthy,
  linkValue,
  listValue,
  normalizeFrontmatterProperties,
  normalizeFrontmatterValue,
  nullValue,
  stringifyValue,
  toPlain,
} from "obsidian-bases-expression";

const PROTOCOL_VERSION = 2;
const PACKAGE_VERSION = "0.2.0";

function serializeDiagnostic(diagnostic) {
  return {
    code: diagnostic?.code ?? null,
    message: diagnostic?.message ?? String(diagnostic),
    severity: diagnostic?.severity ?? "error",
    start: diagnostic?.start ?? null,
    end: diagnostic?.end ?? null,
  };
}

// Version 0.2.0 can coerce nested Error values to booleans (including inside
// !, &&, ||, if(), and list predicates). Observe the nodes actually evaluated,
// rather than walking the AST eagerly and breaking short-circuit semantics.
class CheckedEvaluator extends Evaluator {
  failure;
  definitionFailure;

  // Both files are already normalized; bypass 0.2.0's registry scan and its
  // object wrapper for `this`. A File's own `.file` field returns itself.
  resolveIdentifier(name, scope) {
    if (name === "file") return fileValue(this.context.file);
    if (name === "this") return fileValue(this.context.thisFile ?? this.context.file);
    return super.resolveIdentifier(name, scope);
  }

  // The pinned evaluator scans all files (including suffixes) on a miss
  // and checks raw link text before resolved paths. An indexed miss is final.
  resolveLinkPath(target) {
    return indexedLinkPath(target, this.context.file.path, this.context.linkResolutions);
  }

  fileObject(file) {
    const known = this.context.byPath.get(file.path);
    return known ? fileValue(known) : nullValue();
  }

  callFile(value, name, args) {
    // A File already has a vault-relative identity. Re-resolving its path
    // as text can redirect a root file to a same-named sibling.
    if (name === "asLink") return linkValue(value.path, args[0], value.path);
    return super.callFile(value, name, args);
  }

  linkResolvedPath(link) {
    if (link.external) return null;
    if (Object.hasOwn(link, "resolvedPath")) return link.resolvedPath;
    return this.resolveLinkPath(link.path) ?? null;
  }

  fileFromLink(link) {
    return this.fileObject({ path: this.linkResolvedPath(link) });
  }

  linkMatchesTarget(link, target) {
    const resolved = this.linkResolvedPath(link);
    if (target.type === "File") return resolved === target.value.path;
    const other = target.type === "Link" ? target : this.makeLink(stringifyValue(target));
    const destination = this.linkResolvedPath(other.value);
    return resolved === null && destination === null
      ? link.path === other.value.path
      : resolved === destination;
  }

  evalFormula(name) {
    const error = this.context.formulaErrors?.get(name);
    if (error || !Object.hasOwn(this.context.formulas ?? {}, name)) {
      // eval() converts even thrown exceptions to Error values. Remember
      // definition failures separately, but only for branches we reach.
      this.definitionFailure ??= error ?? `Unknown formula: ${name}`;
      return errorValue(this.definitionFailure);
    }
    return super.evalFormula(name);
  }

  eval(ast, scope) {
    const value = super.eval(ast, scope);
    if (value?.type === "Error") this.failure ??= value.value.message;
    return value;
  }

  checked(ast) {
    const value = this.eval(ast);
    if (this.failure !== undefined) throw new Error(this.failure);
    return value;
  }
}

// Version 0.2.0 treats unknown operators and null children as match-all.
// Validate the whole tree up front, but only evaluate leaves reached at runtime.
function compileFilterPredicate(filter, path, diagnostics) {
  if (typeof filter === "string" && filter.trim()) {
    const compiled = compileExpression(filter);
    for (const diagnostic of compiled.diagnostics) {
      diagnostics.push(serializeDiagnostic({
        ...diagnostic,
        message: `${path}: ${diagnostic.message}`,
      }));
    }
    return (context) => isTruthy(new CheckedEvaluator(context).checked(compiled.ast));
  }

  const keys = filter && typeof filter === "object" && !Array.isArray(filter)
    ? Object.keys(filter)
    : [];
  const [operator] = keys;
  if (keys.length !== 1 || !["and", "or", "not"].includes(operator)) {
    diagnostics.push(serializeDiagnostic({
      code: "invalid-filter",
      message: `${path}: expected an expression or exactly one of and, or, not` +
        (keys.length ? `; found ${keys.join(", ")}` : ""),
    }));
    return;
  }
  const value = filter[operator];
  const childPath = `${path}.${operator}`;
  const children = Array.isArray(value)
    ? value.map((child, i) => compileFilterPredicate(child, `${childPath}[${i + 1}]`, diagnostics))
    : [compileFilterPredicate(value, childPath, diagnostics)];
  if (operator === "or") {
    return (context) => children.some((child) => child(context));
  }
  const all = (context) => children.every((child) => child(context));
  return operator === "not" ? (context) => !all(context) : all;
}

function compileFormulas(sources, viewProperties, viewOnly) {
  if (!Array.isArray(viewProperties)) return compileFormulaSet(sources);

  // The package reports syntax and cycle diagnostics for the whole set. In a
  // view, let evalFormula follow dependencies (including cycles) only when a
  // filter or formula actually reads them, never through a skipped branch.
  const required = new Set(viewProperties);
  const formulas = Object.create(null);
  const errors = new Map();
  const diagnostics = [];
  for (const [name, source] of Object.entries(sources)) {
    const compiled = typeof source === "string" ? compileExpression(source) : null;
    if (compiled?.valid) {
      formulas[name] = compiled.ast;
      continue;
    }
    const diagnostic = compiled?.diagnostics[0];
    const message = `${name}: ${diagnostic?.message ?? "expected a formula expression"}`;
    errors.set(name, message);
    if (required.has(`formula.${name}`)) {
      diagnostics.push({ ...diagnostic, message });
    }
  }
  // Filters and dependencies resolve on demand through evalFormula. Only
  // materialize the extra model values when a caller needs them.
  const evaluationOrder = Object.keys(formulas).filter(
    (name) => !viewOnly || required.has(`formula.${name}`),
  );
  return { formulas, evaluationOrder, errors, required, diagnostics };
}

function evaluateFormulas(formulaSet, context, optional) {
  const values = Object.create(null);
  let errors;
  let evaluator = new CheckedEvaluator(context);
  for (const name of formulaSet.evaluationOrder) {
    const value = evaluator.evalFormula(name);
    const failure = evaluator.failure ?? (value.type === "Error" ? value.value.message : undefined);
    if (failure === undefined) {
      values[name] = value;
      continue;
    }
    const property = `formula.${name}`;
    if (optional.has(property)) {
      if (evaluator.definitionFailure) throw new Error(evaluator.definitionFailure);
      errors ??= Object.create(null);
      errors[property] = failure;
    } else if (!formulaSet.required || formulaSet.required.has(property)) {
      throw new Error(failure);
    }
    // Never reuse failed caches: they can contain coerced nested Errors.
    evaluator = new CheckedEvaluator(context);
  }
  return { values, errors };
}

// Preserve source values for editing and display, but compare dates by their
// instant, not the spelling/timezone of the original YAML or formatted formula.
function dateSortKeys(properties, context, formulas) {
  const keys = {};
  for (const property of properties) {
    let value;
    if (property.startsWith("formula.")) {
      value = formulas[property.slice(8)];
    } else if (property.startsWith("file.")) {
      value = context.file[property.slice(5)];
    } else {
      const key = property.startsWith("note.") ? property.slice(5) : property;
      value = context.note[key];
    }
    const runtime = fromJs(value);
    if (runtime.type === "Date") keys[property] = runtime.value.getTime();
  }
  return keys;
}

// Version 0.2.0 coerces a null property with a date hint to Date(0).
// Type hints describe present values; empty properties must stay runtime Nulls.
function rowPropertyTypes(note, propertyTypes, foldedTypes) {
  const declaredType = (property) =>
    Object.hasOwn(propertyTypes, property)
      ? propertyTypes[property]
      : foldedTypes.get(property.toLowerCase());
  return Object.fromEntries(
    Object.keys(note)
      .filter((property) =>
        note[property] !== null &&
        note[property] !== undefined &&
        declaredType(property) !== undefined
      )
      .map((property) => [property, declaredType(property)]),
  );
}

// Bases recognizes complete wikilinks in text and list properties without a
// dedicated property type. Keep ordinary text and non-string scalars intact.
function normalizeWikilinkProperties(properties, file, linkResolutions) {
  const resolvedLinks = new Map(
    (file.links ?? [])
      .filter((link) => link.kind !== "markdown" && Object.hasOwn(link, "resolvedPath"))
      .map((link) => [link.path, link.resolvedPath]),
  );
  const normalize = (value) => {
    if (Array.isArray(value)) return value.map(normalize);
    if (typeof value !== "string" || !/^!?\[\[[^\[\]\r\n]+\]\]$/.test(value.trim())) {
      return value;
    }
    const link = normalizeFrontmatterValue(value.trim(), "link");
    // Prefer the index's own resolution of this wiki property.
    const path = link.value.path.split("#", 1)[0];
    link.value.resolvedPath = resolvedLinks.has(path)
      ? resolvedLinks.get(path)
      : indexedLinkPath(path, file.path, linkResolutions);
    return link;
  };
  return Object.fromEntries(
    Object.entries(properties).map(([key, value]) => [key, normalize(value)]),
  );
}

// File-property access does not consult the evaluator's row-local type hints.
// Store runtime values there (and in note properties) so all access paths share
// date/link semantics without applying a candidate row's types to another file.
// Non-date declarations select editors, not implicit query conversions: retain
// the YAML primitive/list/object type even when it disagrees with types.json.
// This makes mismatches observable and keeps string concatenation distinct from
// numeric arithmetic; explicit expression conversions remain the caller's choice.
function normalizeTypedProperties(properties, file, linkResolutions, propertyTypes) {
  const normalized = normalizeWikilinkProperties(
    normalizeFrontmatterProperties(properties, { propertyTypes }),
    file,
    linkResolutions,
  );
  return Object.fromEntries(
    Object.entries(normalized).map(([key, value]) => [
      key,
      fromJs(value, propertyTypes[key] === "date" ? "date" : undefined),
    ]),
  );
}

// The package's default map overwrites duplicate aliases, and its fallback
// selects the first suffix match. Index every supported suffix ourselves, with
// explicit nulls for ambiguity and exact paths taking precedence over aliases.
function createLinkResolutions(files) {
  const aliases = Object.create(null);
  const notePaths = Object.create(null);
  const paths = Object.create(null);
  const withoutNoteExtension = (path) => path.replace(/\.(md|markdown|qmd)$/i, "");
  const add = (map, key, path) => {
    if (!key) return;
    const folded = key.toLowerCase();
    map[folded] = Object.hasOwn(map, folded) && map[folded] !== path ? null : path;
  };
  for (const file of files) {
    add(paths, file.path, file.path);
    add(notePaths, withoutNoteExtension(file.path), file.path);
    const parts = file.path.split("/");
    for (let index = 0; index < parts.length; index += 1) {
      const suffix = parts.slice(index).join("/");
      add(aliases, suffix, file.path);
      add(aliases, withoutNoteExtension(suffix), file.path);
    }
  }
  const exact = Object.assign(notePaths, paths);
  return { exact, aliases, paths };
}

// Mirror source.lua's wiki precedence for targets computed at query time.
// Never consult a suffix for an explicit root/relative path or an ambiguous
// exact key. Only Markdown extensions participate in stem matching.
function indexedLinkPath(target, source, lookup) {
  if (!lookup?.exact || !target || /^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(target)) return null;
  let decoded;
  try {
    decoded = decodeURIComponent(target);
  } catch {
    decoded = target;
  }
  const path = decoded.replaceAll("\\", "/").split(/[#^]/, 1)[0];
  const relative = /^\.\.?\//.test(path);
  const key = posix.normalize(path).replace(/^\//, "").toLowerCase();
  const candidates = [];
  if (!path.startsWith("/")) candidates.push(posix.join(posix.dirname(source), path).toLowerCase());
  if (!relative) candidates.push(key);
  for (const candidate of candidates) {
    if (Object.hasOwn(lookup.paths, candidate) || Object.hasOwn(lookup.paths, candidate + ".md")) {
      return lookup.exact[candidate];
    }
  }
  for (const candidate of candidates) {
    if (Object.hasOwn(lookup.exact, candidate)) return lookup.exact[candidate];
  }
  if (relative) return null;
  return path.startsWith("/") ? null : lookup.aliases[key] ?? null;
}

// Keep link metadata separate from plain formula values: sorting, summaries
// and non-link strings must not acquire the semantics of the displayed label.
function formulaLinks(values, context) {
  const links = Object.create(null);
  const evaluator = new CheckedEvaluator(context);
  for (const [name, value] of Object.entries(values)) {
    const items = value.type === "List" ? value.value : [value];
    if (!items.some((item) => item.type === "Link")) continue;
    const targets = [];
    const labels = items.map((item) => {
      if (item.type !== "Link") return stringifyValue(item);
      const link = item.value;
      const label = link.display ? stringifyValue(link.display) : link.path;
      const path = evaluator.linkResolvedPath(link);
      targets.push({ label, path: context.byPath.has(path) ? path : undefined });
      return label;
    });
    links[`formula.${name}`] = { targets, text: labels.join(", ") };
  }
  return Object.keys(links).length ? links : undefined;
}

function prepareSnapshot({ rows = [], property_types: declaredTypes = {}, indexed_links: indexed }) {
  // Match the property editor's exact-name-first, case-insensitive lookup.
  // Build the fallback once per request, not once for every vault file.
  const foldedTypes = new Map();
  for (const [property, type] of Object.entries(declaredTypes)) {
    const key = property.toLowerCase();
    if (!foldedTypes.has(key)) foldedTypes.set(key, type);
  }
  // File normalization and link resolution are vault-wide work. Rebuilding them
  // for every row makes evaluation quadratic in the number of vault files.
  const rowFile = (row) => createFileContext({
    ...row.file,
    path: row.file?.path ?? row.path ?? "",
    properties: row.file?.properties ?? row.note ?? {},
  });
  const files = rows.map(rowFile);
  const linkResolutions = createLinkResolutions(files);
  const byPath = new Map(files.map((file) => [file.path, file]));
  const normalizeFile = (file) => {
    if (indexed) {
      for (const link of [...file.links, ...file.embeds]) link.resolvedPath ??= null;
    }
    file.properties = normalizeTypedProperties(
      file.properties,
      file,
      linkResolutions,
      rowPropertyTypes(file.properties, declaredTypes, foldedTypes),
    );
    return file;
  };
  const normalizeRow = (row, file = rowFile(row)) => {
    normalizeFile(file);
    const properties = row.note ?? {};
    const propertyTypes = rowPropertyTypes(properties, declaredTypes, foldedTypes);
    const note = normalizeTypedProperties(properties, file, linkResolutions, propertyTypes);
    return { file, note, propertyTypes };
  };
  const normalized = rows.map((row, index) => normalizeRow(row, files[index]));
  return { normalized, byPath, linkResolutions, normalizeFile, normalizeRow };
}

// Validate and normalize the entire patch before publishing any replacement.
// Both sequential evaluation and foreign file() lookups must see the new rows.
function updateSnapshot({ normalized, byPath, normalizeRow }, rows, indices) {
  if (!Array.isArray(rows) || !Array.isArray(indices) || rows.length !== indices.length) {
    throw new Error("Invalid vault snapshot patch");
  }
  const replacements = rows.map((row, i) => {
    const index = indices[i];
    if (!Number.isInteger(index) || (i > 0 && index <= indices[i - 1]) ||
        !normalized[index] || normalized[index].file.path !== row.file?.path) {
      throw new Error("Vault snapshot row mismatch");
    }
    return normalizeRow(row);
  });
  replacements.forEach((row, i) => {
    normalized[indices[i]] = row;
    byPath.set(row.file.path, row.file);
  });
}

const snapshots = { ordinary: null, incoming: null };
function requestSnapshot(params) {
  if (params.snapshot_id === undefined) return prepareSnapshot(params);
  const { snapshot_kind: kind, snapshot_id: id, base_snapshot_id: base } = params;
  if (!Object.hasOwn(snapshots, kind)) throw new Error("Unknown vault snapshot kind");
  const previous = snapshots[kind];
  if (base !== undefined || params.row_indices !== undefined) {
    if (!previous || previous.id !== base) throw new Error("Stale vault snapshot patch");
    updateSnapshot(previous.data, params.rows, params.row_indices);
    previous.id = id;
  } else if (Array.isArray(params.rows)) {
    snapshots[kind] = { id, data: prepareSnapshot(params) };
  } else if (previous?.id !== id) {
    throw new Error("Unknown vault snapshot");
  }
  return snapshots[kind].data;
}

function evaluate(params) {
  const { normalized, byPath, linkResolutions, normalizeFile } = requestSnapshot(params);
  const diagnostics = [];
  const filters = ["global_filter", "view_filter"]
    .filter((key) => params[key] !== undefined)
    .map((key) => compileFilterPredicate(params[key], key, diagnostics));
  if (diagnostics.length > 0) {
    return {
      state: "unsupported",
      matches: [],
      diagnostics,
    };
  }

  const formulaSet = compileFormulas(params.formulas ?? {}, params.view_properties, params.view_only);
  diagnostics.push(...formulaSet.diagnostics.map(serializeDiagnostic));
  if (formulaSet.diagnostics.length > 0) {
    return {
      state: "unsupported",
      matches: [],
      diagnostics,
    };
  }

  const sortProperties = Array.isArray(params.sort_properties)
    ? params.sort_properties.filter((property) => typeof property === "string")
    : [];

  const thisFile = params.this_file
    ? normalizeFile(createFileContext({
        ...params.this_file,
        path: params.this_file.path ?? "",
      }))
    : undefined;
  const optional = new Set(params.optional_formulas);
  const matches = [];
  for (let index = 0; index < normalized.length; index += 1) {
    const { file, note, propertyTypes } = normalized[index];
    const context = {
      note,
      file,
      byPath,
      linkResolutions,
      thisFile,
      formulas: formulaSet.formulas,
      formulaErrors: formulaSet.errors,
      propertyTypes,
    };
    try {
      if (filters.every((matches) => matches(context))) {
        const { values: formulaValues, errors } = evaluateFormulas(formulaSet, context, optional);
        matches.push({
          index,
          formulas: Object.fromEntries(Object.entries(formulaValues).map(
            ([name, value]) => [name, toPlain(value)],
          )),
          formula_links: formulaLinks(formulaValues, context),
          formula_errors: errors,
          sort_keys: dateSortKeys(sortProperties, context, formulaValues),
        });
      }
    } catch (error) {
      diagnostics.push(serializeDiagnostic({
        code: "runtime-error",
        message: `${file.path}: ${error instanceof Error ? error.message : String(error)}`,
      }));
    }
  }

  if (diagnostics.length > 0) {
    return {
      state: "unsupported",
      matches: [],
      diagnostics,
    };
  }

  return {
    state: "current",
    matches,
    diagnostics: [],
  };
}

// Lua has already applied temporary controls, saved limits and group visibility.
// Only the selected columns cross back here, not another vault snapshot.
function summarize({ jobs }) {
  return jobs.map(({ expression, values }) => {
    try {
      if (typeof expression !== "string") throw new Error("expected a summary expression");
      const compiled = compileExpression(expression);
      if (!compiled.valid) throw new Error(compiled.diagnostics[0]?.message ?? "invalid expression");
      const items = values.map(({ date, value }) =>
        date !== undefined ? dateValue(date) : fromJs(value)
      );
      const evaluator = new CheckedEvaluator({
        note: { values: listValue(items) },
        file: createFileContext({ path: "" }),
        linkResolutions: Object.create(null),
        byPath: new Map(),
      });
      const result = evaluator.checked(compiled.ast);
      return { text: result.type === "Null" ? "—" : stringifyValue(result) };
    } catch (error) {
      return { error: error instanceof Error ? error.message : String(error) };
    }
  });
}

function handle(request) {
  if (request.version !== PROTOCOL_VERSION) {
    throw new Error(
      `unsupported protocol version ${request.version}; expected ${PROTOCOL_VERSION}`,
    );
  }
  if (request.method === "evaluate") {
    return evaluate(request.params ?? {});
  }
  if (request.method === "summarize") return summarize(request.params);
  if (request.method === "capabilities") {
    return {
      protocol_version: PROTOCOL_VERSION,
      package_version: PACKAGE_VERSION,
      compatibility: compatibilityProfile,
    };
  }
  throw new Error(`unknown method: ${request.method}`);
}

const input = readline.createInterface({
  input: process.stdin,
  crlfDelay: Infinity,
});

input.on("line", (line) => {
  if (!line.trim()) return;
  let request;
  try {
    request = JSON.parse(line);
    const result = handle(request);
    process.stdout.write(
      `${JSON.stringify({ id: request.id, ok: true, result })}\n`,
    );
  } catch (error) {
    process.stdout.write(
      `${JSON.stringify({
        id: request?.id ?? null,
        ok: false,
        error: {
          message: error instanceof Error ? error.message : String(error),
        },
      })}\n`,
    );
  }
});
