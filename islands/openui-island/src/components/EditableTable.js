import React, { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { BuiltinActionType, defineComponent, useTriggerAction } from "@openuidev/react-lang";
import { EditableTable as Grid, EditableTableChangesBar } from "@openuidev/react-ui";
import { z } from "zod/v4";

// Plain JS, not JSX, for the reason spelled out at the top of Prose.js.
const h = React.createElement;

/**
 * `EditableTable`, re-defined for Canvas. The stock one sends the whole form, which Canvas drops on
 * the way to Swift. This one keeps the stock grid and changes bar, and:
 *
 * - `source` says where the data came from (a file path, or a sheet URL and tab), so the write can go back there.
 * - A cell can be locked (`locked: true` on a column, `locked: [keys]` on a row): a formula cell, shown but not editable.
 * - No `width`: the island lays out its blocks and the author gives no coordinates.
 * - Save sends only the changed cells, as a turn the voice model can hand to the background agent unchanged (`saveTurnText`).
 */

const Column = z.object({
  type: z.enum(["text", "number", "date-single", "select", "url"]),
  key: z.string().default("default"),
  header: z.string().default(""),
  options: z.array(z.object({ value: z.string(), label: z.string() })).optional(),
  locked: z.boolean().optional(),
});

const Row = z.object({
  id: z.string(),
  values: z.array(z.union([z.string(), z.number()])),
  locked: z.array(z.string()).optional(),
});

const cellKey = (rowID, columnKey) => `${rowID}\u0000${columnKey}`;
const same = (a, b) => String(a ?? "") === String(b ?? "");

/** The locked cells, as `cellKey`s. */
export function lockedCells(columns, data) {
  const locked = new Set();
  const lockedColumns = columns.filter((c) => c.locked).map((c) => c.key);
  for (const row of data) {
    for (const key of lockedColumns) locked.add(cellKey(row.id, key));
    for (const key of row.locked ?? []) locked.add(cellKey(row.id, key));
  }
  return locked;
}

/**
 * The cells that differ from the table as authored, in row then column
 * order. Locked cells are never reported, whatever their value.
 */
export function changedCells(columns, data, rows, locked = lockedCells(columns, data)) {
  const current = new Map(rows.map((row) => [row.id, row]));
  const firstKey = columns[0]?.key;
  const changes = [];
  for (const row of data) {
    const now = current.get(row.id);
    if (!now) continue;
    columns.forEach((column, i) => {
      if (locked.has(cellKey(row.id, column.key))) return;
      const from = row.values?.[i];
      const to = now[column.key];
      if (same(from, to)) return;
      changes.push({
        row: row.id,
        rowLabel: firstKey === undefined || firstKey === column.key ? "" : String(row.values?.[0] ?? ""),
        column: column.key,
        header: column.header || column.key,
        from: from ?? "",
        to: to ?? "",
      });
    });
  }
  return changes;
}

const quoted = (value) => (String(value) === "" ? "(empty)" : JSON.stringify(String(value)));

/**
 * The turn the voice model receives when Save is clicked. It is written so
 * that it can be handed to the background agent as the brief.
 */
export function saveTurnText(name, source, changes) {
  const table = name ? `the table "${name}"` : "the table";
  const cells = changes
    .map((c) => {
      const label = c.rowLabel ? ` (${c.rowLabel})` : "";
      return `set row ${c.row}${label}, column "${c.header}", from ${quoted(c.from)} to ${quoted(c.to)}`;
    })
    .join("; ");
  const count = changes.length === 1 ? "this 1 cell" : `these ${changes.length} cells`;
  const where = source.trim();
  if (!where) {
    return (
      `Save my edits to ${table}. The table does not say where its data came from, so ask me where to write them. ` +
      `The edits: ${cells}.`
    );
  }
  return (
    `Save my edits to ${table} back to ${where}. Hand this write to the agent: ` +
    `In ${where}, ${cells}. Change only ${count}; leave every other cell and every formula as it is.`
  );
}

function EditableTableRenderer({ props, statementId }) {
  const triggerAction = useTriggerAction();
  const name = props.name ?? "";
  const source = props.source ?? "";
  const columns = props.columns ?? [];
  const data = props.data ?? [];
  const keys = useMemo(() => columns.map((c) => c.key), [columns]);
  const toRows = useCallback(
    (rows) =>
      rows.map((row) => ({
        ...Object.fromEntries(keys.map((key, i) => [key, row.values?.[i]])),
        id: row.id,
      })),
    [keys],
  );
  const locked = useMemo(() => lockedCells(columns, data), [columns, data]);

  // The table as authored is the baseline; after a Save, the saved table is.
  const [baseline, setBaseline] = useState(data);
  const [rows, setRows] = useState(() => toRows(data));
  const [sent, setSent] = useState(0);
  const authored = JSON.stringify([columns, data]);
  useEffect(() => {
    setBaseline(data);
    setRows(toRows(data));
    setSent(0);
    // `authored` stands for columns and data, which are new objects on every parse.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [authored]);

  const changes = useMemo(
    () => changedCells(columns, baseline, rows, locked),
    [columns, baseline, rows, locked],
  );

  // A locked cell keeps its value whatever the grid reports.
  const onDataChange = useCallback(
    (next) => {
      const before = new Map(rows.map((row) => [row.id, row]));
      setRows(
        next.map((row) => {
          const kept = { ...row };
          for (const key of keys) {
            if (locked.has(cellKey(row.id, key))) kept[key] = before.get(row.id)?.[key];
          }
          return kept;
        }),
      );
      setSent(0);
    },
    [rows, keys, locked],
  );

  const onReset = useCallback(() => setRows(toRows(baseline)), [baseline, toRows]);

  const onSave = useCallback(() => {
    if (!changes.length) return;
    triggerAction(saveTurnText(name, source, changes), undefined, {
      type: BuiltinActionType.ContinueConversation,
      params: { editableTable: { name, source, changes } },
    });
    const saved = new Map(rows.map((row) => [row.id, row]));
    setBaseline(baseline.map((row) => ({ ...row, values: keys.map((key) => saved.get(row.id)?.[key]) })));
    setSent(changes.length);
  }, [changes, name, source, rows, keys, baseline, triggerAction]);

  // The grid draws its own cells, so locked ones are marked after it renders,
  // and clicks and edit keys on them are stopped before they reach the cell.
  const wrapper = useRef(null);
  const isLocked = (target) => {
    const td = target?.closest?.("td");
    if (!td || !wrapper.current?.contains(td)) return false;
    const rowIndex = td.parentElement?.sectionRowIndex ?? -1;
    const row = rows[rowIndex];
    const column = columns[td.cellIndex];
    return !!row && !!column && locked.has(cellKey(row.id, column.key));
  };
  useLayoutEffect(() => {
    const root = wrapper.current;
    if (!root) return;
    root.querySelectorAll("tbody tr").forEach((tr, rowIndex) => {
      Array.from(tr.cells).forEach((td, columnIndex) => {
        const row = rows[rowIndex];
        const column = columns[columnIndex];
        const on = !!row && !!column && locked.has(cellKey(row.id, column.key));
        td.toggleAttribute("data-locked", on);
        if (on) td.title = "Computed by a formula; not editable";
        else td.removeAttribute("title");
      });
    });
    root.querySelectorAll("thead th").forEach((th, columnIndex) => {
      th.toggleAttribute("data-locked", !!columns[columnIndex]?.locked);
    });
  });
  const stopOnLocked = (e) => {
    if (e.target?.closest?.("a")) return;
    if (isLocked(e.target)) {
      e.stopPropagation();
      e.preventDefault();
    }
  };
  const stopEditKeys = (e) => {
    const editKey = e.key === "Enter" || e.key === "F2" || (e.key.length === 1 && !e.ctrlKey && !e.metaKey && !e.altKey);
    if (editKey) stopOnLocked(e);
  };

  return h(
    "div",
    {
      className: "cm-editable-table",
      "data-block-id": statementId,
      ref: wrapper,
      onClickCapture: stopOnLocked,
      onDoubleClickCapture: stopOnLocked,
      onKeyDownCapture: stopEditKeys,
    },
    h(Grid, { data: rows, columns, onDataChange }),
    h(EditableTableChangesBar, { changedCellCount: changes.length, onReset, onSave, saveLabel: "Save" }),
    sent > 0 && changes.length === 0
      ? h("div", { className: "cm-editable-table-note" }, `Sent ${sent === 1 ? "1 change" : `${sent} changes`} to save${source ? ` to ${source}` : ""}.`)
      : source
        ? h("div", { className: "cm-editable-table-note" }, `From ${source}`)
        : null,
  );
}

export const EditableTable = defineComponent({
  name: "EditableTable",
  props: z.object({
    name: z.string().default(""),
    columns: z.array(Column).default([]),
    data: z.array(Row).default([]),
    source: z.string().default(""),
  }),
  description:
    "Spreadsheet the person can edit inline, with a Save button that sends only the changed cells; source is where the data came from (file path, or sheet URL and tab)",
  component: EditableTableRenderer,
});

/** The authoring notes for the Tables group. */
export const EDITABLE_TABLE_NOTES = [
  "- EditableTable(name, columns, data, source) is a spreadsheet the person can edit. Use it, not Table, when the material is tabular data they may change: a sheet, a CSV, a list of records with a source. Table stays the choice for read-only data.",
  "- columns are { type, key, header } with type text | number | date-single | select | url (select also needs options: [{ value, label }]). data rows are { id, values } with values in column order; id is the row's address in the source (its sheet row number or key value).",
  "- source is where the data came from, so Save can write it back: the file path, or the sheet URL and tab. Lock every cell the source computed by formula: locked: true on a column, or locked: [keys] on one row. A locked cell shows the computed value and cannot be edited.",
  "- It draws its own Save button once a cell changes, and Save sends only the changed cells. Do not put it in a Form or add a Save Button.",
  "- Keep it to about 50 rows. If the source has more, say in a TextContent how many rows were left out.",
  '- Example: t = EditableTable("budget", [c1, c2, c3], [r1, r2], "/Users/ana/budget.xlsx, sheet Q3")  c1 = { type: "text", key: "item", header: "Item" }  c3 = { type: "number", key: "total", header: "Total", locked: true }  r1 = { id: "2", values: ["Rent", 1200, 1200] }',
];
