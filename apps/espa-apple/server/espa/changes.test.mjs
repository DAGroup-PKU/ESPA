// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, readFileSync, existsSync, writeFileSync, rmSync, utimesSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { TurnChanges, changeStore, unifiedDiff } from "./changes.mjs";

const tmp = () => mkdtempSync(join(tmpdir(), "espa-changes-"));
const bump = (file) => { const t = new Date(Date.now() + 5000); utimesSync(file, t, t); };

test("unified diff has standard hunks and counts", () => {
  const { patch, additions, deletions } = unifiedDiff("a.py", "a\nb\nc\n", "a\nB\nc\nd\n");
  assert.equal(additions, 2); assert.equal(deletions, 1);
  assert.match(patch, /^--- a\.py\n\+\+\+ a\.py\n@@ -1,3 \+1,4 @@\n a\n-b\n\+B\n c\n\+d\n$/);
  assert.match(unifiedDiff("n", null, "x\n").patch, /@@ -0,0 \+1,1 @@\n\+x/);
});

test("a turn snapshot finds edits, new files, deletions and shell changes, and undo restores them", () => {
  const project = tmp(), store = tmp();
  writeFileSync(join(project, "a.py"), "print(1)\n");
  writeFileSync(join(project, "gone.txt"), "bye\n");
  mkdirSync(join(project, "node_modules")); writeFileSync(join(project, "node_modules", "x.js"), "skip\n");
  const changes = changeStore(store);
  const turn = new TurnChanges(project, changes.scratchDir("c1")).begin();
  writeFileSync(join(project, "a.py"), "print(2)\n"); bump(join(project, "a.py"));
  writeFileSync(join(project, "new.md"), "# hi\n");
  rmSync(join(project, "gone.txt"));
  writeFileSync(join(project, "node_modules", "x.js"), "changed\n");
  const found = turn.changes();
  assert.deepEqual(found.map((f) => [f.path, f.status]), [["a.py", "modified"], ["gone.txt", "deleted"], ["new.md", "added"]]);
  assert.match(found[0].patch, /-print\(1\)\n\+print\(2\)/);
  turn.finish(changes.turnDir("c1", "msg_1"), found);

  const all = changes.changes("c1", ["msg_1"]);
  assert.equal(all.files.length, 3);
  const undone = changes.revert("c1", ["msg_1"], "msg_1");
  assert.deepEqual(undone.conflicts, []);
  assert.equal(readFileSync(join(project, "a.py"), "utf8"), "print(1)\n");
  assert.equal(readFileSync(join(project, "gone.txt"), "utf8"), "bye\n");
  assert.equal(existsSync(join(project, "new.md")), false);
});

test("undo leaves a file alone when the user changed it afterwards", () => {
  const project = tmp(), store = tmp();
  writeFileSync(join(project, "a.txt"), "one\n");
  const changes = changeStore(store);
  const turn = new TurnChanges(project, changes.scratchDir("c2")).begin();
  writeFileSync(join(project, "a.txt"), "two\n"); bump(join(project, "a.txt"));
  turn.finish(changes.turnDir("c2", "msg_2"), turn.changes());
  writeFileSync(join(project, "a.txt"), "user edit\n");
  const undone = changes.revert("c2", ["msg_2"], "msg_2");
  assert.deepEqual(undone.conflicts, ["a.txt"]);
  assert.equal(readFileSync(join(project, "a.txt"), "utf8"), "user edit\n");
});

test("undoing an earlier turn also undoes later turns, newest first", () => {
  const project = tmp(), store = tmp();
  writeFileSync(join(project, "a.txt"), "v1\n");
  const changes = changeStore(store);
  for (const [id, text] of [["msg_a", "v2\n"], ["msg_b", "v3\n"]]) {
    const turn = new TurnChanges(project, changes.scratchDir("c3")).begin();
    writeFileSync(join(project, "a.txt"), text); bump(join(project, "a.txt"));
    turn.finish(changes.turnDir("c3", id), turn.changes());
  }
  changes.revert("c3", ["msg_a", "msg_b"], "msg_a");
  assert.equal(readFileSync(join(project, "a.txt"), "utf8"), "v1\n");
});
