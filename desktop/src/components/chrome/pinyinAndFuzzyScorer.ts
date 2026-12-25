import React from "react";

/**
 * Lightweight Chinese Pinyin Initials Resolver:
 * 1) Exact high-frequency DevOps/Database/Cloud Chinese dictionary for polyphones & common terms
 * 2) GB2312 `zh-CN` localeCompare boundary table fallback covering 6,763 standard Hanzi!
 */
const HIGH_FREQ_PINYIN_INITIAL: Record<string, string> = {
  订: "d", 单: "d", 库: "k", 数: "s", 据: "j", 生: "s", 产: "c", 预: "y",
  发: "f", 测: "c", 试: "s", 开: "k", 本: "b", 地: "d", 机: "j", 主: "z",
  从: "c", 备: "b", 份: "f", 跳: "t", 板: "b", 堡: "b", 垒: "l", 缓: "h",
  存: "c", 消: "x", 息: "x", 队: "d", 列: "l", 集: "j", 群: "q", 容: "r",
  器: "q", 日: "r", 志: "z", 监: "j", 控: "k", 告: "g", 警: "j", 用: "y",
  户: "h", 支: "z", 付: "f", 账: "z", 核: "h", 心: "x", 网: "w", 关: "g",
  权: "q", 限: "x", 认: "r", 证: "z", 搜: "s", 索: "s", 向: "x", 量: "l",
  对: "d", 象: "x", 储: "c", 桶: "t", 云: "y", 同: "t", 步: "b", 密: "m",
  钥: "y", 终: "z", 端: "d", 连: "l", 接: "j", 查: "c", 询: "x", 桌: "z",
  面: "m", 远: "y", 程: "c", 服: "f", 务: "w", 节: "j", 点: "d", 线: "x",
  上: "s", 下: "x", 内: "n", 外: "w", 公: "g", 私: "s", 有: "y", 管: "g",
  理: "l", 后: "h", 台: "t", 前: "q", 诊: "z", 断: "d", 排: "p", 障: "z",
  报: "b", 分: "f", 屏: "p", 新: "x", 建: "j", 导: "d", 入: "r",
  出: "c", 迁: "q", 移: "y", 文: "w", 件: "j", 夹: "j", 环: "h", 境: "j",
};

const GB_BOUNDARY_CHARS = "阿八嚓哒妸发旮哈讥咔垃妈拿哦啪期然撒塌挖昔压匝";
const GB_INITIALS = "abcdefghjklmnopqrstwxyz";

const hanziCache = new Map<string, string>();

export function getCharPinyinInitial(ch: string): string {
  const code = ch.charCodeAt(0);
  if (code < 0x4e00 || code > 0x9fa5) return ch.toLowerCase();
  const hit = HIGH_FREQ_PINYIN_INITIAL[ch] ?? hanziCache.get(ch);
  if (hit) return hit;

  let resolved = "";
  try {
    for (let i = GB_BOUNDARY_CHARS.length - 1; i >= 0; i--) {
      if (ch.localeCompare(GB_BOUNDARY_CHARS[i], "zh-CN") >= 0) {
        resolved = GB_INITIALS[i];
        break;
      }
    }
  } catch {
    resolved = "";
  }
  hanziCache.set(ch, resolved);
  return resolved;
}

export function toPinyinInitials(text: string): string {
  let out = "";
  for (let i = 0; i < text.length; i++) {
    out += getCharPinyinInitial(text[i]);
  }
  return out;
}

export interface FuzzyMatchResult {
  score: number;
  matchedIndices: number[];
}

function matchSingleToken(
  textLower: string,
  pinyinLower: string,
  token: string
): FuzzyMatchResult | null {
  if (!token) return { score: 1, matchedIndices: [] };

  // 1. Exact contiguous substring in text
  const directIdx = textLower.indexOf(token);
  if (directIdx >= 0) {
    const indices: number[] = [];
    for (let i = 0; i < token.length; i++) indices.push(directIdx + i);
    const wordBoundaryBonus =
      directIdx === 0 || /[\s\-_/:.]/.test(textLower[directIdx - 1]) ? 35 : 0;
    return {
      score: 120 + wordBoundaryBonus - directIdx * 0.5,
      matchedIndices: indices,
    };
  }

  // 2. Contiguous substring in Pinyin initials (e.g. `ddk` -> `订单库`)
  const pyIdx = pinyinLower.indexOf(token);
  if (pyIdx >= 0 && pyIdx + token.length <= textLower.length) {
    const indices: number[] = [];
    for (let i = 0; i < token.length; i++) indices.push(pyIdx + i);
    return {
      score: 95 - pyIdx * 0.5,
      matchedIndices: indices,
    };
  }

  // 3. FZF subsequence match across textLower OR pinyinLower
  const indices: number[] = [];
  let tCursor = 0;
  let consecutive = 0;
  let score = 40;

  for (let q = 0; q < token.length; q++) {
    const qCh = token[q];
    let found = -1;
    for (let i = tCursor; i < textLower.length; i++) {
      if (textLower[i] === qCh || pinyinLower[i] === qCh) {
        found = i;
        break;
      }
    }
    if (found < 0) return null;
    if (indices.length > 0 && found === indices[indices.length - 1] + 1) {
      consecutive += 1;
      score += 12 + consecutive * 3;
    } else {
      consecutive = 0;
      if (found === 0 || /[\s\-_/:.]/.test(textLower[found - 1])) {
        score += 9;
      }
    }
    indices.push(found);
    tCursor = found + 1;
  }

  return { score, matchedIndices: indices };
}

/**
 * Multi-token FZF + Pinyin fuzzy scorer across title & subtitle.
 */
export function scoreMultiTokenFuzzy(
  title: string,
  subtitle: string,
  badgeOrEnv: string,
  rawQuery: string
): { score: number; titleHits: Set<number>; subtitleHits: Set<number> } | null {
  const trimmed = rawQuery.trim().toLowerCase();
  if (!trimmed) {
    return { score: 1, titleHits: new Set(), subtitleHits: new Set() };
  }

  const tokens = trimmed.split(/\s+/).filter(Boolean);
  const titleLower = title.toLowerCase();
  const titlePy = toPinyinInitials(title);
  const subLower = subtitle.toLowerCase();
  const subPy = toPinyinInitials(subtitle);
  const metaLower = badgeOrEnv.toLowerCase();

  let totalScore = 0;
  const titleHits = new Set<number>();
  const subtitleHits = new Set<number>();

  for (const tok of tokens) {
    const mTitle = matchSingleToken(titleLower, titlePy, tok);
    const mSub = matchSingleToken(subLower, subPy, tok);
    if (mTitle && (!mSub || mTitle.score * 1.25 >= mSub.score)) {
      totalScore += mTitle.score * 1.35;
      for (const idx of mTitle.matchedIndices) titleHits.add(idx);
    } else if (mSub) {
      totalScore += mSub.score;
      for (const idx of mSub.matchedIndices) subtitleHits.add(idx);
    } else if (metaLower.includes(tok)) {
      totalScore += 55;
    } else {
      return null;
    }
  }

  return { score: totalScore, titleHits, subtitleHits };
}

export const FuzzyHighlightText: React.FC<{
  text: string;
  hitIndices?: Set<number>;
}> = ({ text, hitIndices }) => {
  if (!hitIndices || hitIndices.size === 0) {
    return React.createElement(React.Fragment, null, text);
  }
  const nodes: React.ReactNode[] = [];
  let i = 0;
  while (i < text.length) {
    const isHit = hitIndices.has(i);
    let j = i + 1;
    while (j < text.length && hitIndices.has(j) === isHit) j += 1;
    const chunk = text.slice(i, j);
    nodes.push(
      isHit
        ? React.createElement(
            "span",
            { key: i, className: "fs-search-hit" },
            chunk
          )
        : React.createElement(React.Fragment, { key: i }, chunk)
    );
    i = j;
  }
  return React.createElement(React.Fragment, null, ...nodes);
};
