import type {
  PaneSlot,
  SplitDirection,
  SplitNode,
  WorkbenchLayoutMode,
  WorkbenchTopologyPreset,
} from "../../types";

let splitSeq = 1;

function nextSplitId(prefix = "sp"): string {
  splitSeq += 1;
  return `${prefix}-${Date.now()}-${splitSeq}`;
}

export function createTopologySplitTree(
  preset: WorkbenchTopologyPreset | WorkbenchLayoutMode
): SplitNode {
  switch (preset) {
    case "single":
      return { kind: "leaf", paneId: "left" };
    case "split":
      return {
        kind: "split",
        id: "root-row",
        direction: "row",
        ratio: 0.5,
        first: { kind: "leaf", paneId: "left" },
        second: { kind: "leaf", paneId: "right" },
      };
    case "splitVertical":
      return {
        kind: "split",
        id: "root-col",
        direction: "col",
        ratio: 0.5,
        first: { kind: "leaf", paneId: "left" },
        second: { kind: "leaf", paneId: "right" },
      };
    case "left1Right2":
      return {
        kind: "split",
        id: "root-l1r2",
        direction: "row",
        ratio: 0.5,
        first: { kind: "leaf", paneId: "left" },
        second: {
          kind: "split",
          id: "sub-r2",
          direction: "col",
          ratio: 0.5,
          first: { kind: "leaf", paneId: "right" },
          second: { kind: "leaf", paneId: "bottomRight" },
        },
      };
    case "left2Right1":
      return {
        kind: "split",
        id: "root-l2r1",
        direction: "row",
        ratio: 0.5,
        first: {
          kind: "split",
          id: "sub-l2",
          direction: "col",
          ratio: 0.5,
          first: { kind: "leaf", paneId: "left" },
          second: { kind: "leaf", paneId: "bottomLeft" },
        },
        second: { kind: "leaf", paneId: "right" },
      };
    case "grid":
    default:
      return {
        kind: "split",
        id: "root-grid",
        direction: "col",
        ratio: 0.5,
        first: {
          kind: "split",
          id: "grid-top",
          direction: "row",
          ratio: 0.5,
          first: { kind: "leaf", paneId: "left" },
          second: { kind: "leaf", paneId: "right" },
        },
        second: {
          kind: "split",
          id: "grid-bot",
          direction: "row",
          ratio: 0.5,
          first: { kind: "leaf", paneId: "bottomLeft" },
          second: { kind: "leaf", paneId: "bottomRight" },
        },
      };
  }
}

export function listLeafPaneIds(node: SplitNode): PaneSlot[] {
  if (node.kind === "leaf") return [node.paneId];
  return [...listLeafPaneIds(node.first), ...listLeafPaneIds(node.second)];
}

export function updateSplitRatio(
  node: SplitNode,
  splitId: string,
  ratio: number
): SplitNode {
  if (node.kind === "leaf") return node;
  const clamped = Math.min(0.84, Math.max(0.16, ratio));
  if (node.id === splitId) {
    return { ...node, ratio: clamped };
  }
  return {
    ...node,
    first: updateSplitRatio(node.first, splitId, clamped),
    second: updateSplitRatio(node.second, splitId, clamped),
  };
}

const STANDARD_SLOTS: PaneSlot[] = [
  "left",
  "right",
  "bottomRight",
  "bottomLeft",
];

function allocateFreshPaneId(existing: Set<string>): string {
  for (const std of STANDARD_SLOTS) {
    if (!existing.has(std)) return std;
  }
  let idx = existing.size + 1;
  while (existing.has(`pane-${idx}`)) idx += 1;
  return `pane-${idx}`;
}

export function splitLeafPane(
  root: SplitNode,
  targetPaneId: string,
  direction: SplitDirection
): { tree: SplitNode; newPaneId: string } {
  const existing = new Set(listLeafPaneIds(root));
  const newPaneId = allocateFreshPaneId(existing);

  const transform = (node: SplitNode): SplitNode => {
    if (node.kind === "leaf") {
      if (node.paneId !== targetPaneId) return node;
      return {
        kind: "split",
        id: nextSplitId("split"),
        direction,
        ratio: 0.5,
        first: node,
        second: { kind: "leaf", paneId: newPaneId },
      };
    }
    return {
      ...node,
      first: transform(node.first),
      second: transform(node.second),
    };
  };

  return { tree: transform(root), newPaneId };
}

export function closeLeafPane(
  root: SplitNode,
  targetPaneId: string
): { tree: SplitNode; fallbackPaneId: string } {
  const leaves = listLeafPaneIds(root);
  if (leaves.length <= 1 || !leaves.includes(targetPaneId)) {
    return { tree: root, fallbackPaneId: leaves[0] || "left" };
  }

  let siblingFirstLeaf = "";

  const prune = (node: SplitNode): SplitNode | null => {
    if (node.kind === "leaf") {
      return node.paneId === targetPaneId ? null : node;
    }
    const nextFirst = prune(node.first);
    const nextSecond = prune(node.second);
    if (!nextFirst && nextSecond) {
      if (!siblingFirstLeaf) {
        siblingFirstLeaf = listLeafPaneIds(nextSecond)[0] || "left";
      }
      return nextSecond;
    }
    if (nextFirst && !nextSecond) {
      if (!siblingFirstLeaf) {
        siblingFirstLeaf = listLeafPaneIds(nextFirst)[0] || "left";
      }
      return nextFirst;
    }
    if (!nextFirst && !nextSecond) return null;
    return {
      ...node,
      first: nextFirst!,
      second: nextSecond!,
    };
  };

  const nextTree = prune(root) ?? { kind: "leaf", paneId: "left" };
  const remaining = listLeafPaneIds(nextTree);
  return {
    tree: nextTree,
    fallbackPaneId:
      siblingFirstLeaf && remaining.includes(siblingFirstLeaf)
        ? siblingFirstLeaf
        : remaining[0] || "left",
  };
}

export function inferLayoutModeFromTree(tree: SplitNode): WorkbenchLayoutMode {
  if (tree.kind === "leaf") return "single";
  const leaves = listLeafPaneIds(tree);
  if (leaves.length === 2) {
    return tree.direction === "col" ? "splitVertical" : "split";
  }
  if (leaves.length === 3 && tree.direction === "row") {
    if (tree.first.kind === "leaf" && tree.second.kind === "split") {
      return "left1Right2";
    }
    if (tree.first.kind === "split" && tree.second.kind === "leaf") {
      return "left2Right1";
    }
  }
  return "grid";
}

export function getTreePaneLabel(
  paneId: PaneSlot,
  tree: SplitNode,
  mode: WorkbenchLayoutMode,
  t: (key: string, ...args: Array<string | number>) => string
): string {
  const leaves = listLeafPaneIds(tree);
  if (leaves.length <= 1) return t("wb.pane.left");
  if (mode === "split") {
    return paneId === leaves[0] ? t("wb.pane.left") : t("wb.pane.right");
  }
  if (mode === "splitVertical") {
    return paneId === leaves[0] ? t("wb.pane.top") : t("wb.pane.bottom");
  }
  if (mode === "left1Right2") {
    if (paneId === "left") return t("wb.pane.left");
    if (paneId === "right") return t("wb.pane.topRight");
    if (paneId === "bottomRight") return t("wb.pane.bottomRight");
  }
  if (mode === "left2Right1") {
    if (paneId === "left") return t("wb.pane.topLeft");
    if (paneId === "bottomLeft") return t("wb.pane.bottomLeft");
    if (paneId === "right") return t("wb.pane.right");
  }
  if (mode === "grid" && leaves.length === 4) {
    if (paneId === "left") return t("wb.pane.topLeft");
    if (paneId === "right") return t("wb.pane.topRight");
    if (paneId === "bottomLeft") return t("wb.pane.bottomLeft");
    if (paneId === "bottomRight") return t("wb.pane.bottomRight");
  }
  const idx = leaves.indexOf(paneId);
  return t("layout.paneIndex", idx >= 0 ? idx + 1 : 1);
}
