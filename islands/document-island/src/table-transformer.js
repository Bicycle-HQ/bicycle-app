// Markdown table <-> @lexical/table, as one multiline element transformer.
// A table is a `| a | b |` header row, a `| --- | --- |` separator row and
// any number of body rows. Lexical 0.21 ships no table transformer.

import { $convertFromMarkdownString, TEXT_FORMAT_TRANSFORMERS, TEXT_MATCH_TRANSFORMERS } from "@lexical/markdown";
import {
  $createTableCellNode,
  $createTableNode,
  $createTableRowNode,
  $isTableCellNode,
  $isTableNode,
  $isTableRowNode,
  TableCellHeaderStates,
  TableCellNode,
  TableNode,
  TableRowNode,
} from "@lexical/table";

const ROW = /^\|(.*)\|\s*$/;
const SEPARATOR = /^\|(\s*:?-+:?\s*\|)+\s*$/;
const CELL_TRANSFORMERS = [...TEXT_FORMAT_TRANSFORMERS, ...TEXT_MATCH_TRANSFORMERS];

/** The cells of one `| a | b |` row; `\|` is a literal bar inside a cell. */
export function splitRow(line) {
  const match = line.match(ROW);
  if (!match) return null;
  return match[1].split(/(?<!\\)\|/).map(cell => cell.trim().replace(/\\\|/g, "|"));
}

function $createCell(text, header) {
  const cell = $createTableCellNode(header ? TableCellHeaderStates.ROW : TableCellHeaderStates.NO_STATUS);
  $convertFromMarkdownString(text, CELL_TRANSFORMERS, cell, true);
  return cell;
}

function exportRow(row, traverseChildren) {
  const cells = row.getChildren().filter($isTableCellNode)
    .map(cell => traverseChildren(cell).replace(/\n/g, " ").replace(/\|/g, "\\|").trim());
  return "| " + cells.join(" | ") + " |";
}

export const TABLE = {
  dependencies: [TableNode, TableRowNode, TableCellNode],
  type: "multiline-element",
  regExpStart: ROW,
  regExpEnd: undefined,
  handleImportAfterStartMatch({ lines, rootNode, startLineIndex }) {
    if (startLineIndex + 1 >= lines.length || !SEPARATOR.test(lines[startLineIndex + 1])) return null;
    const header = splitRow(lines[startLineIndex]);
    const rows = [];
    let end = startLineIndex + 1;
    while (end + 1 < lines.length) {
      const cells = splitRow(lines[end + 1]);
      if (!cells) break;
      rows.push(cells);
      end++;
    }
    const width = header.length;
    const table = $createTableNode();
    [header, ...rows].forEach((cells, rowIndex) => {
      const row = $createTableRowNode();
      for (let i = 0; i < width; i++) row.append($createCell(cells[i] ?? "", rowIndex === 0));
      table.append(row);
    });
    rootNode.append(table);
    return [true, end];
  },
  replace() {
    return false;
  },
  export(node, traverseChildren) {
    if (!$isTableNode(node)) return null;
    const rows = node.getChildren().filter($isTableRowNode);
    if (rows.length === 0) return null;
    const head = exportRow(rows[0], traverseChildren);
    const width = rows[0].getChildren().filter($isTableCellNode).length;
    const separator = "|" + " --- |".repeat(width);
    return [head, separator, ...rows.slice(1).map(row => exportRow(row, traverseChildren))].join("\n");
  },
};
