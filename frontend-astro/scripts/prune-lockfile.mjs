// Writes the lockfile for the image's SBOM: only the packages that end up in the pages. The scanner reads this
// file at /usr/share/sbom/site/ and, without it, lists none of them (the pages hold bundled code, not packages).
//
// It reads pnpm's lockfile as text, with no YAML library: the build stage has only what the lockfile installs. It
// follows `dependencies` and `optionalDependencies` from every direct dependency, except that the packages in
// LEAF_ONLY are kept without their tree. Anything it cannot
// follow (a missing record, a link, a file or a git source, a second importer, another lockfile version) is an
// error, so the image build fails instead of the SBOM losing a package silently.
// Run: node scripts/prune-lockfile.mjs pnpm-lock.yaml <output file>
import { readFileSync, writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

// Direct dependencies whose own code ships in the pages (the island renderer, the astro-island and directive
// scripts) but whose dependency tree is the build's: tools such as vite and the compiler. The lockfile keeps the
// package itself, as a record without its dependencies. A name here that is not a dependency fails the build.
export const LEAF_ONLY = ['astro', '@astrojs/react'];

const ENTRY = /^ {2}('[^']+'|[^\s'][^:\s]*):(?:\s.*)?$/;
const unquote = (text) => (text.startsWith("'") ? text.slice(1, -1) : text);

/** The lines of a top-level section, without the header. */
function section(lines, name) {
  const from = lines.indexOf(`${name}:`);
  if (from < 0) throw new Error(`no ${name} section`);
  const rest = lines.slice(from + 1);
  const end = rest.findIndex((line) => /^\S/.test(line));
  return end < 0 ? rest : rest.slice(0, end);
}

/** The entries of `packages` or `snapshots`: [key, its lines]. */
function entries(lines, name) {
  const out = [];
  for (const line of section(lines, name)) {
    if (line.trim() === '') continue;
    const match = ENTRY.exec(line);
    if (match) out.push([unquote(match[1]), [line]]);
    else if (out.length > 0 && line.startsWith('    ')) out.at(-1)[1].push(line);
    else throw new Error(`cannot read this line of ${name}: ${line}`);
  }
  return out;
}

/** The key of the snapshot a dependency points to. */
function target(name, value, owner) {
  const version = unquote(value);
  if (version.startsWith('npm:')) return version.slice(4);
  if (!/^\d/.test(version)) throw new Error(`cannot follow ${name}: ${value} (in ${owner})`);
  return `${name}@${version}`;
}

/** The direct dependencies of the only importer: [name, key, its lines]. */
function direct(lines) {
  const rows = section(lines, 'importers').filter((line) => line.trim() !== '');
  const heads = rows.filter((line) => /^ {2}\S/.test(line));
  if (heads.length !== 1 || heads[0] !== '  .:') {
    throw new Error(`one importer is expected, got: ${heads.join(' ')}`);
  }
  const out = [];
  let group = '';
  for (const line of rows.slice(1)) {
    const head = /^ {4}(\w+):/.exec(line);
    if (head) group = head[1];
    else if (group === 'dependencies') {
      const dep = /^ {6}('[^']+'|[^\s'][^:\s]*):$/.exec(line);
      if (dep) out.push([unquote(dep[1]), '', [line]]);
      else if (out.length > 0 && line.startsWith('        ')) {
        const last = out.at(-1);
        last[2].push(line);
        const version = /^ {8}version: (.+)$/.exec(line);
        if (version) last[1] = target(last[0], version[1], 'importers');
      } else throw new Error(`cannot read this importer line: ${line}`);
    }
  }
  return out;
}

/**
 * @param {string} text The pnpm-lock.yaml text.
 * @param {string[]} leafOnly Direct dependencies that are kept without their dependencies.
 * @returns {{ text: string; kept: string[] }} The pruned lockfile, and the package keys it keeps.
 */
export function pruneLockfile(text, leafOnly) {
  const lines = text.split('\n');
  if (lines[0] !== "lockfileVersion: '9.0'") {
    throw new Error(`lockfileVersion '9.0' is expected, got: ${lines[0]}`);
  }
  const roots = direct(lines);
  for (const name of leafOnly) {
    if (!roots.some(([dep]) => dep === name)) throw new Error(`${name} is not a dependency`);
  }
  if (roots.length === 0) throw new Error('nothing ships: there is no dependency');
  const leaves = new Set(roots.filter(([name]) => leafOnly.includes(name)).map(([, key]) => key));

  const packages = new Map(entries(lines, 'packages'));
  const snapshots = new Map(entries(lines, 'snapshots'));
  const keep = new Set();
  const queue = roots.map(([, key]) => key);
  while (queue.length > 0) {
    const key = queue.pop();
    if (keep.has(key)) continue;
    const snapshot = snapshots.get(key);
    if (!snapshot) throw new Error(`no snapshot for ${key}`);
    if (!packages.has(key.split('(')[0])) throw new Error(`no package record for ${key}`);
    keep.add(key);
    if (leaves.has(key)) continue;
    let group = '';
    for (const line of snapshot.slice(1)) {
      const head = /^ {4}(\S+?):/.exec(line);
      if (head) group = head[1];
      else if (group === 'dependencies' || group === 'optionalDependencies') {
        const dep = /^ {6}('[^']+'|[^\s'][^:\s]*): (.+)$/.exec(line);
        if (!dep) throw new Error(`cannot read this line of ${key}: ${line}`);
        queue.push(target(unquote(dep[1]), dep[2], key));
      }
    }
  }
  const bare = new Set([...keep].map((key) => key.split('(')[0]));
  const block = (map, wanted) =>
    [...map]
      .filter(([key]) => wanted(key))
      .map(([key, rows]) =>
        leaves.has(key) && rows.length > 1
          ? `${rows[0].replace(/:(\s.*)?$/, '')}: {}`
          : rows.join('\n'),
      );
  const head = lines.slice(0, lines.indexOf('importers:'));
  const out = [
    ...head,
    'importers:',
    '',
    '  .:',
    '    dependencies:',
    ...roots.flatMap(([, , rows]) => rows),
    '',
    'packages:',
    '',
    block(packages, (key) => bare.has(key)).join('\n\n'),
    '',
    'snapshots:',
    '',
    block(snapshots, (key) => keep.has(key)).join('\n\n'),
    '',
  ];
  return { text: out.join('\n'), kept: [...packages.keys()].filter((key) => bare.has(key)) };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const [input, output] = process.argv.slice(2);
    if (!input || !output) throw new Error('usage: prune-lockfile.mjs <lockfile> <output>');
    const { text, kept } = pruneLockfile(readFileSync(input, 'utf8'), LEAF_ONLY);
    writeFileSync(output, text);
    console.info(`prune-lockfile: ${kept.length} packages kept`);
  } catch (error) {
    console.error(`prune-lockfile: ${error.message}`);
    process.exit(1);
  }
}
