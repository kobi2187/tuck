// tuck.toml as text: read a key, set a key, and leave every other line as it is.
// `tuck` itself decides what a value means; docs/project-file.md is the format.

const line = (key: string) => new RegExp(`^(\\s*${key}\\s*=\\s*)("[^"]*"|'[^']*'|\\d+)`, 'm');

export function getKey(text: string, key: string): string | undefined {
  const m = line(key).exec(text);
  return m ? m[2].replace(/^["']|["']$/g, '') : undefined;
}

/** `text` with `key` set to `value`; `undefined` takes the line out. */
export function setKey(text: string, key: string, value: string | number | undefined): string {
  const found = line(key);
  if (value === undefined) {
    return text.replace(new RegExp(`^\\s*${key}\\s*=.*(\\r?\\n|$)`, 'm'), '');
  }
  const written = typeof value === 'number' ? String(value)
    : value.includes('\\') || value.includes('"') ? `'${value}'` : `"${value}"`;
  if (found.test(text)) return text.replace(found, (_, head: string) => head + written);
  const gap = text === '' || text.endsWith('\n') ? '' : '\n';
  return `${text}${gap}${key} = ${written}\n`;
}
