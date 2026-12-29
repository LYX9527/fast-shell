import { createContext, useContext } from "react";
import catalogData from "./catalog.json";
import { desktopCoreOverrides } from "./desktopCoreOverrides";
import { desktopDomainOverrides } from "./desktopDomainOverrides";
import { phase1Translations } from "./phase1Translations";
import { phase2Translations } from "./phase2Translations";
import { phase3DatabaseOpsTranslations } from "./phase3DatabaseOpsTranslations";
import { phase3WorkbenchesTranslations } from "./phase3WorkbenchesTranslations";
import { phase3WorkbenchTranslations } from "./phase3WorkbenchTranslations";
import { phase4Translations } from "./phase4Translations";

export type AppLanguage = "zh-Hans" | "en";

interface ExportedXcCatalog {
  sourceLanguage: string;
  en: Record<string, string>;
}
export type OverrideMap = Record<string, { "zh-Hans": string; en: string }>;
const xcCatalog = catalogData as unknown as ExportedXcCatalog;

/**
 * Bilingual overrides & cross-platform desktop adaptations backed by the
 * macOS Localizable.xcstrings catalog.
 */
const desktopOverrides: OverrideMap = {
  ...desktopCoreOverrides,
  ...desktopDomainOverrides,
  ...phase1Translations,
  ...phase2Translations,
  ...phase3WorkbenchTranslations,
  ...phase3DatabaseOpsTranslations,
  ...phase3WorkbenchesTranslations,
  ...phase4Translations,
};

export function formatLocalized(
  lang: AppLanguage,
  key: string,
  ...args: Array<string | number>
): string {
  const override = desktopOverrides[key];
  let template = override
    ? override[lang] ?? override["zh-Hans"]
    : lang === "en"
    ? xcCatalog.en[key] || key
    : key;
  if (args.length === 0) {
    return template;
  }
  template = template.replace(/%(\d+)\$(?:lld|llu|d|@|s)/g, (_m, posStr) => {
    const idx = Number(posStr) - 1;
    return idx >= 0 && idx < args.length ? String(args[idx]) : "";
  });
  let cursor = 0;
  template = template.replace(/%(?:lld|llu|d|@|s)/g, () => {
    const val = cursor < args.length ? String(args[cursor]) : "";
    cursor += 1;
    return val;
  });
  return template;
}

export interface I18nContextValue {
  lang: AppLanguage;
  platform: "windows" | "macos" | "linux";
  t: (key: string, ...args: Array<string | number>) => string;
  hostLabel: string;
}

export const I18nContext = createContext<I18nContextValue>({
  lang: "zh-Hans",
  platform: "windows",
  t: (k, ...args) => formatLocalized("zh-Hans", k, ...args),
  hostLabel: "此电脑",
});

export function useI18n(): I18nContextValue {
  return useContext(I18nContext);
}
