import { readFileSync } from 'node:fs';
import { resolve as resolvePath } from 'node:path';
import { pathToFileURL } from 'node:url';

/**
 * Token-pair WCAG contrast guardrail (browser-free).
 *
 * The app no longer hardcodes colors: theme tokens are `var()` references into
 * the installed official packages (zaui-tokens, zmp-ui). This checker therefore
 * resolves those references from the shipped CSS files before comparing pairs.
 * `contrast` is exported so Vitest reuses the one implementation.
 */
const css = readFileSync(new URL('../src/ui/styles/index.css', import.meta.url), 'utf8');

const OFFICIAL_CSS = [
  new URL('../node_modules/zaui-tokens/variables.css', import.meta.url),
  new URL('../node_modules/zmp-ui/zaui.css', import.meta.url),
];

/** Collect `--name: value;` declarations (first occurrence wins per source). */
function declarations(source) {
  const out = {};
  for (const match of source.matchAll(/--([\w-]+)\s*:\s*([^;]+);/g)) {
    if (!(match[1] in out)) out[match[1]] = match[2].trim();
  }
  return out;
}

const globals = {};
for (const file of OFFICIAL_CSS) {
  Object.assign(globals, declarations(readFileSync(file, 'utf8')));
}
// ZaUI-gap custom properties (`--zwa-*`) live in our stylesheet.
Object.assign(globals, declarations(css));

const HEX = /^#[0-9a-fA-F]{3,8}$/;

function resolveColor(name, local, seen = new Set()) {
  if (seen.has(name)) return undefined;
  seen.add(name);
  const raw = local[name] ?? globals[name];
  if (!raw) return undefined;
  const ref = raw.match(/^var\(\s*--([\w-]+)\s*(?:,\s*([^)]+))?\)$/);
  if (ref) {
    const inherited = resolveColor(ref[1], local, seen);
    if (inherited) return inherited;
    const fallback = ref[2]?.trim();
    return fallback && HEX.test(fallback) ? fallback : undefined;
  }
  return HEX.test(raw) ? raw : undefined;
}

/** Resolve every `--color-<role>` in a selector block into concrete hex values. */
export function tokenBlock(selector) {
  const at = css.indexOf(selector);
  if (at < 0) throw new Error(`check-contrast: selector not found: ${selector}`);
  const open = css.indexOf('{', at) + 1;
  const close = css.indexOf('}', open);
  if (open === 0 || close < 0) throw new Error(`check-contrast: malformed block for selector: ${selector}`);
  const local = declarations(css.slice(open, close));
  const out = {};
  for (const name of Object.keys(local)) {
    if (!name.startsWith('color-')) continue;
    const hex = resolveColor(name, local);
    if (hex) out[name.replace(/^color-/, '')] = hex;
  }
  return out;
}

const channel = (c) => (c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4);
const luminance = (hex) => {
  const n = hex.replace('#', '');
  const [r, g, b] = [0, 2, 4].map((i) => channel(parseInt(n.slice(i, i + 2), 16) / 255));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
};

/** WCAG 2.1 relative-luminance contrast ratio for two #hex colours. */
export function contrast(a, b) {
  const x = luminance(a);
  const y = luminance(b);
  const [hi, lo] = x > y ? [x, y] : [y, x];
  return (hi + 0.05) / (lo + 0.05);
}

/** [foreground, background, minimum] — 4.5 = text (SC 1.4.3), 3 = non-text UI (SC 1.4.11). */
export const PAIRS = [
  ['fg-primary', 'bg-canvas', 4.5],
  ['fg-primary', 'bg-surface', 4.5],
  ['fg-secondary', 'bg-surface', 4.5],
  ['fg-muted', 'bg-surface', 4.5],
  ['fg-muted', 'bg-canvas', 4.5],
  ['fg-on-accent', 'accent', 4.5],
  ['accent', 'bg-surface', 4.5],
  ['accent', 'bg-canvas', 4.5],
  ['fg-primary', 'bg-selected', 4.5],
  ['stroke-control', 'bg-surface', 3],
  ['stroke-control', 'bg-canvas', 3],
  ['focus', 'bg-surface', 3],
  ['focus', 'bg-canvas', 3],
  ['danger', 'bg-surface', 4.5],
  ['success', 'bg-surface', 4.5],
  ['warning', 'bg-surface', 4.5],
  ['warning-fg', 'warning-bg', 4.5],
];

// Official ZaUI dark convention; Zalo is our app-level theme extension.
export const THEMES = [
  ['dark', "body[zaui-theme='dark']"],
];

/** Zalo is checked separately: bare `accent` is a fill on its tints — use `accent-text`. */
export const ZALO_THEME = ['zalo', "body[zaui-theme='zalo']"];

export const ZALO_PAIRS = [
  ['fg-primary', 'bg-canvas', 4.5],
  ['fg-primary', 'bg-surface', 4.5],
  ['fg-primary', 'bg-chat', 4.5],
  ['fg-secondary', 'bg-surface', 4.5],
  ['fg-muted', 'bg-surface', 4.5],
  ['fg-muted', 'bg-canvas', 4.5],
  ['fg-muted', 'bg-selected', 4.5],
  ['fg-on-accent', 'accent', 4.5],
  ['accent-text', 'bg-surface', 4.5],
  ['accent-text', 'bg-canvas', 4.5],
  ['accent-text', 'bg-selected', 4.5],
  ['accent-text', 'accent-subtle', 4.5],
  ['danger', 'bg-surface', 4.5],
  ['success', 'bg-surface', 4.5],
  ['warning', 'bg-surface', 4.5],
  ['warning-fg', 'warning-bg', 4.5],
  ['bubble-self-fg', 'bubble-self', 4.5],
  ['bubble-self-muted', 'bubble-self', 4.5],
  ['bubble-other-fg', 'bubble-other', 4.5],
  ['stroke-control', 'bg-surface', 3],
  ['stroke-control', 'bg-canvas', 3],
];

/** Evaluate every pair in each theme; returns the failure count. */
export function run() {
  let failures = 0;
  for (const [label, selector] of THEMES) {
    const block = tokenBlock(selector);
    for (const [fg, bg, min] of PAIRS) {
      if (!(fg in block) || !(bg in block)) {
        console.error(`✗ ${label.padEnd(5)} missing token ${fg in block ? bg : fg} (${fg} on ${bg})`);
        failures += 1;
        continue;
      }
      const ratio = contrast(block[fg], block[bg]);
      const ok = ratio >= min;
      console.log(`${ok ? '✓' : '✗'} ${label.padEnd(5)} ${fg} on ${bg}: ${ratio.toFixed(2)} (min ${min})`);
      if (!ok) failures += 1;
    }
  }
  const [zaloLabel, zaloSelector] = ZALO_THEME;
  const zaloBlock = tokenBlock(zaloSelector);
  for (const [fg, bg, min] of ZALO_PAIRS) {
    if (!(fg in zaloBlock) || !(bg in zaloBlock)) {
      console.error(`✗ ${zaloLabel.padEnd(5)} missing token ${fg in zaloBlock ? bg : fg} (${fg} on ${bg})`);
      failures += 1;
      continue;
    }
    const ratio = contrast(zaloBlock[fg], zaloBlock[bg]);
    const ok = ratio >= min;
    console.log(`${ok ? '✓' : '✗'} ${zaloLabel.padEnd(5)} ${fg} on ${bg}: ${ratio.toFixed(2)} (min ${min})`);
    if (!ok) failures += 1;
  }
  if (failures) console.error(`\n${failures} contrast failure(s)`);
  return failures;
}

// CLI only: importing this module (e.g. from Vitest) must not run checks or exit.
if (process.argv[1] && import.meta.url === pathToFileURL(resolvePath(process.argv[1])).href) {
  process.exit(run() ? 1 : 0);
}
