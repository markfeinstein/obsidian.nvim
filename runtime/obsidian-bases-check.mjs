import { readFileSync } from "node:fs";
import { compileExpression } from "obsidian-bases-expression";

// One bounded batch per edit. Never evaluate expressions or load vault rows.
const expressions = JSON.parse(readFileSync(0, "utf8"));
const errors = expressions.map((source) => {
  try {
    const result = compileExpression(source);
    if (result.valid) return null;
    return result.diagnostics.slice(0, 2).map((d) => d.message).join("; ").slice(0, 300)
      || "Invalid expression";
  } catch {
    return "Could not parse expression; check its syntax and nesting depth";
  }
});
process.stdout.write(JSON.stringify(errors));
