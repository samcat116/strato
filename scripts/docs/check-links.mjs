#!/usr/bin/env node
// Checks relative links and heading anchors in the Markdown under docs/.
// VitePress fails the build on a link to a missing page but not on a missing anchor.
// Usage: node scripts/docs/check-links.mjs   (from the repository root)
import { readFileSync, readdirSync, existsSync, statSync } from 'node:fs'
import { dirname, join, relative, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const docsRoot = resolve(dirname(fileURLToPath(import.meta.url)), '../../docs')
const skipDirs = new Set(['node_modules', '.vitepress'])

function markdownFiles(dir) {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    if (entry.isDirectory()) return skipDirs.has(entry.name) ? [] : markdownFiles(join(dir, entry.name))
    return entry.name.endsWith('.md') ? [join(dir, entry.name)] : []
  })
}

// Mirrors VitePress's default slugify closely enough for ASCII headings.
function slugify(heading) {
  return heading
    .replace(/\{#([^}]+)\}\s*$/, '')
    .replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/<[^>]+>/g, '')
    .replace(/[`*_]/g, '')
    .trim()
    .toLowerCase()
    .replace(/[\s~!@#$%^&*()+=\[\]{}|\\;:'",.<>/?–—]+/g, '-')
    .replace(/-{2,}/g, '-')
    .replace(/^-+|-+$/g, '')
    .replace(/^(\d)/, '_$1')
}

function stripCode(text) {
  return text.replace(/^(```|~~~)[\s\S]*?^\1.*$/gm, '').replace(/`[^`\n]*`/g, '')
}

const anchorCache = new Map()
function anchorsOf(file) {
  if (!anchorCache.has(file)) {
    const anchors = new Set()
    const seen = new Map()
    const text = readFileSync(file, 'utf8').replace(/^(```|~~~)[\s\S]*?^\1.*$/gm, '')
    for (const match of text.matchAll(/^#{1,6}\s+(.+?)\s*$/gm)) {
      const explicit = match[1].match(/\{#([^}]+)\}\s*$/)
      const base = explicit ? explicit[1] : slugify(match[1])
      const count = seen.get(base) ?? 0
      seen.set(base, count + 1)
      anchors.add(count === 0 ? base : `${base}-${count}`)
    }
    for (const match of text.matchAll(/(?:id|name)="([^"]+)"/g)) anchors.add(match[1])
    anchorCache.set(file, anchors)
  }
  return anchorCache.get(file)
}

function resolveTarget(fromFile, path) {
  const base = path.startsWith('/') ? join(docsRoot, path) : resolve(dirname(fromFile), path)
  for (const candidate of [base, `${base}.md`, join(base, 'index.md')]) {
    if (existsSync(candidate) && statSync(candidate).isFile()) return candidate
  }
  return existsSync(base) ? base : null
}

const problems = []
for (const file of markdownFiles(docsRoot)) {
  const published = !/^(internal|agents)\//.test(relative(docsRoot, file))
  const text = stripCode(readFileSync(file, 'utf8'))
  for (const match of text.matchAll(/\]\(([^)\s]+)(?:\s+"[^"]*")?\)/g)) {
    const link = match[1]
    if (/^[a-z][a-z0-9+.-]*:/i.test(link)) continue
    const [path, anchor] = link.split('#')
    const target = path === '' ? file : resolveTarget(file, path)
    const where = relative(docsRoot, file)
    if (!target) {
      problems.push(`${where}: missing target ${link}`)
      continue
    }
    if (published && /\/(internal|agents)\//.test(target)) {
      problems.push(`${where}: published page links to unpublished ${link} (use a GitHub URL)`)
    }
    if (anchor && target.endsWith('.md') && !anchorsOf(target).has(decodeURIComponent(anchor))) {
      problems.push(`${where}: missing anchor ${link}`)
    }
  }
}

if (problems.length > 0) {
  console.error(problems.join('\n'))
  console.error(`\n${problems.length} broken link(s)`)
  process.exit(1)
}
console.log('docs links OK')
