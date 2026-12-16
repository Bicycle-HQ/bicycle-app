import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { PieChart as Pie, useTheme } from "@openuidev/react-ui";
import { openuiChatLibrary } from "@openuidev/react-ui/genui-lib";

/**
 * `PieChart`, re-defined with the stock props so each slice gets its own hue (the stock chart uses
 * the one-hue ramp).
 * Hues follow the label order, so the first entry gets the first hue. "Other" is grey and takes no
 * hue; past eight named slices the rest are grey (hues never cycle). The legend reads the slice
 * colours.
 * Light and dark are separate steps of the same eight hues, validated against #fcfcfb and #1a1a19;
 * three light hues are under 3:1, so the legend names every slice.
 */
const HUES = {
  light: ["#2a78d6", "#eb6834", "#1baf7a", "#eda100", "#e87ba4", "#008300", "#6250d6", "#e34948"],
  dark: ["#3987e5", "#d95926", "#199e70", "#c98500", "#d55181", "#008300", "#9085e9", "#e66767"],
};
const GREY = { light: "#a09f99", dark: "#74736d" };

const isOther = (label) => String(label).trim().toLowerCase() === "other";

/** Each label's color, in the order the labels were written. */
export function sliceColors(labels, mode) {
  const hues = HUES[mode] ?? HUES.light;
  const grey = GREY[mode] ?? GREY.light;
  let next = 0;
  return labels.map((label) => {
    if (isOther(label) || next >= hues.length) return grey;
    return hues[next++];
  });
}

/**
 * The palette to hand the chart so slice i of the value-sorted data gets
 * `colors[i]`. The chart sorts the rows by value (a stable sort), then
 * `getDistributedColors` reads palette[(mid + i - offset) mod n] with
 * mid = floor(n / 2) and offset = floor((n - 1) / 2): a shift of one for an
 * even count of four or more. The palette is laid out to undo both.
 */
export function chartPalette(data, colors) {
  const order = data.map((row, i) => ({ value: Number(row.value) || 0, color: colors[i] }));
  const sorted = [...order].sort((a, b) => b.value - a.value).map((row) => row.color);
  const n = sorted.length;
  if (n <= 2) return sorted;
  const shift = Math.floor(n / 2) - Math.floor((n - 1) / 2);
  const palette = new Array(n);
  sorted.forEach((color, i) => {
    palette[(i + shift) % n] = color;
  });
  return palette;
}

const asArray = (value) => (Array.isArray(value) ? value : []);

function PieChartRenderer(props) {
  const { mode } = useTheme();
  const labels = asArray(props.props.labels);
  const values = asArray(props.props.values);
  if (labels.length === 0 || values.length === 0 || labels.some((label) => typeof label !== "string")) {
    // Anything else (the legacy Slice form, a query still loading) is the
    // stock component's.
    return React.createElement(stock.component, props);
  }
  const data = labels.map((label, i) => ({ category: label, value: typeof values[i] === "number" ? values[i] : 0 }));
  return React.createElement(Pie, {
    data,
    categoryKey: "category",
    dataKey: "value",
    customPalette: chartPalette(data, sliceColors(labels, mode === "dark" ? "dark" : "light")),
    variant: props.props.variant ?? "pie",
    appearance: props.props.appearance ?? "circular",
    isAnimationActive: false,
  });
}

const stock = openuiChatLibrary.components.PieChart;

export const PieChart = defineComponent({
  name: "PieChart",
  description: stock.description,
  props: stock.props,
  component: PieChartRenderer,
});
