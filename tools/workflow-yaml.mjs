// A strict reader for the YAML that GitHub workflows are written in - block
// mappings and sequences, `|` block scalars, plain and quoted scalars,
// one-line flow sequences, comments - without a dependency. What it does
// not know (anchors, tags, flow mappings, folded or multi-line plain
// scalars, several documents...) is an error rather than a guess; in CI,
// actionlint reads the same files with a complete YAML parser.

/** Parses a workflow file into plain objects, arrays, strings, numbers, booleans and nulls. */
export function parseWorkflowYaml(text) {
  const lines = text.replace(/^﻿/, '').split(/\r?\n/).map((raw, i) => {
    if (/^ *\t/.test(raw)) throw new YamlError('a tab in indentation', i + 1)
    const indent = raw.length - raw.trimStart().length
    return { number: i + 1, raw, indent, text: raw.slice(indent) }
  })
  const reader = new Reader(lines)
  reader.skipBlank()
  if (reader.done()) return null
  if (/^---(\s|$)/.test(reader.peek().text) && reader.peek().indent === 0) {
    reader.position++
    reader.skipBlank()
  }
  const value = reader.node(0)
  reader.skipBlank()
  if (!reader.done()) throw new YamlError(`unexpected ${JSON.stringify(reader.peek().text)}`, reader.peek().number)
  return value
}

export class YamlError extends Error {
  constructor(message, line) {
    super(`YAML line ${line}: ${message}`)
  }
}

const isBlank = (line) => line.text === '' || line.text.startsWith('#')

class Reader {
  constructor(lines) {
    this.lines = lines
    this.position = 0
  }

  done() {
    return this.position >= this.lines.length
  }

  peek() {
    return this.lines[this.position]
  }

  skipBlank() {
    while (!this.done() && isBlank(this.peek())) this.position++
  }

  /** The block node whose first line is the next non-blank one, indented at least `min`. */
  node(min) {
    this.skipBlank()
    if (this.done()) return null
    const line = this.peek()
    if (line.indent < min) return null
    if (/^-( |$)/.test(line.text)) return this.sequence(line.indent)
    return this.mapping(line.indent)
  }

  sequence(indent) {
    const items = []
    for (;;) {
      this.skipBlank()
      if (this.done()) break
      const line = this.peek()
      if (line.indent < indent) break
      if (line.indent > indent) throw new YamlError(`unexpected indentation`, line.number)
      if (!/^-( |$)/.test(line.text)) break
      const rest = line.text.slice(1)
      const content = rest.trimStart()
      if (content === '' || content.startsWith('#')) {
        this.position++
        items.push(this.node(indent + 1))
      } else if (/^-( |$)/.test(content) || mappingKey(content)) {
        // `- key: value` (or `- - x`): a node starting at the content's column.
        const column = indent + 1 + (rest.length - content.length)
        this.lines[this.position] = { ...line, indent: column, text: content }
        items.push(this.node(column))
      } else {
        this.position++
        items.push(this.inline(content, line, indent))
      }
    }
    return items
  }

  mapping(indent) {
    const map = {}
    for (;;) {
      this.skipBlank()
      if (this.done()) break
      const line = this.peek()
      if (line.indent < indent) break
      if (line.indent > indent) throw new YamlError(`unexpected indentation`, line.number)
      if (/^-( |$)/.test(line.text)) break
      const entry = mappingKey(line.text)
      if (!entry) throw new YamlError(`expected "key: value", found ${JSON.stringify(line.text)}`, line.number)
      if (Object.hasOwn(map, entry.key)) throw new YamlError(`duplicate key ${JSON.stringify(entry.key)}`, line.number)
      this.position++
      const content = entry.rest.trim()
      if (content === '' || content.startsWith('#')) {
        // The value: a block node indented further, or a sequence at the same column.
        this.skipBlank()
        const next = this.done() ? null : this.peek()
        if (next && (next.indent > indent || (next.indent === indent && /^-( |$)/.test(next.text)))) {
          map[entry.key] = this.node(next.indent)
        } else {
          map[entry.key] = null
        }
      } else {
        map[entry.key] = this.inline(content, line, indent)
      }
    }
    return map
  }

  /** A value on the same line as its key or dash: a scalar, a flow sequence or a block scalar's header. */
  inline(content, line, indent) {
    if (/^[|>]/.test(content)) return this.blockScalar(content, line, indent)
    if (content.startsWith('[')) return flowSequence(content, line)
    const value = scalar(content, line)
    // (A plain scalar continued on the next lines.)
    if (!this.done()) {
      const next = this.peek()
      if (!isBlank(next) && next.indent > indent && !/^["']/.test(content)) {
        throw new YamlError('multi-line plain scalars are not supported', next.number)
      }
    }
    return value
  }

  blockScalar(header, line, parentIndent) {
    const match = /^\|([+-]?)(?:\s+#.*)?$/.exec(header)
    if (!match) throw new YamlError(`block scalar header ${JSON.stringify(header)} is not supported (only |, |- and |+)`, line.number)
    const chomp = match[1]
    const body = []
    let contentIndent = null
    while (!this.done()) {
      const next = this.peek()
      if (next.text === '') {
        body.push('')
        this.position++
        continue
      }
      if (contentIndent === null) {
        if (next.indent <= parentIndent) break
        contentIndent = next.indent
      }
      if (next.indent < contentIndent) break
      body.push(next.raw.slice(contentIndent))
      this.position++
    }
    // Trailing empty lines belong to the chomping, not the text.
    let trailing = 0
    while (body.length && body[body.length - 1] === '') {
      body.pop()
      trailing++
    }
    if (!body.length) return ''
    const text = body.join('\n')
    if (chomp === '-') return text
    if (chomp === '+') return text + '\n'.repeat(trailing + 1)
    return text + '\n'
  }
}

/** `key: rest` (or `key:`) at the start of `text`, with a plain or quoted key; null if it is not one. */
function mappingKey(text) {
  let key
  let after
  if (text[0] === '"' || text[0] === "'") {
    const end = quotedEnd(text)
    if (end < 0) return null
    key = quoted(text.slice(0, end + 1))
    after = text.slice(end + 1)
    if (!/^:( |$)/.test(after)) return null
    return { key, rest: after.slice(1) }
  }
  const match = /^([^\s#'"[\]{},&*!|>%@`-][^:#]*?|-[^\s:#][^:#]*?)[ ]*:( |$)/.exec(text)
  if (!match) return null
  return { key: match[1], rest: text.slice(match[0].length) }
}

function quotedEnd(text) {
  const quote = text[0]
  for (let i = 1; i < text.length; i++) {
    if (quote === "'" && text[i] === "'") {
      if (text[i + 1] === "'") {
        i++
        continue
      }
      return i
    }
    if (quote === '"' && text[i] === '\\') {
      i++
      continue
    }
    if (quote === '"' && text[i] === '"') return i
  }
  return -1
}

function quoted(text) {
  if (text[0] === "'") return text.slice(1, -1).replaceAll("''", "'")
  return JSON.parse(text.replace(/\\x([0-9a-fA-F]{2})/g, '\\u00$1').replace(/\\([0abtnvfre /])/g, (match, c) => ({ 0: '\\u0000', a: '\\u0007', v: '\\u000b', e: '\\u001b', ' ': ' ', '/': '/' })[c] ?? match))
}

/** A scalar alone on a line (after a key or dash), with any trailing comment. */
function scalar(content, line) {
  if (content[0] === '"' || content[0] === "'") {
    const end = quotedEnd(content)
    if (end < 0) throw new YamlError('multi-line quoted scalars are not supported', line.number)
    const rest = content.slice(end + 1).trim()
    if (rest && !rest.startsWith('#')) throw new YamlError(`unexpected ${JSON.stringify(rest)} after a quoted scalar`, line.number)
    return quoted(content.slice(0, end + 1))
  }
  if (/^[&*!%@`{]/.test(content)) throw new YamlError(`${JSON.stringify(content[0])} (anchors, aliases, tags, flow mappings) is not supported`, line.number)
  const text = content.replace(/\s+#.*$/, '').trimEnd()
  if (/:( |$)/.test(text)) throw new YamlError(`a mapping value is not allowed here: ${JSON.stringify(text)}`, line.number)
  return resolvePlain(text)
}

/** YAML 1.2 core schema: null, booleans, numbers, else the string. */
function resolvePlain(text) {
  if (/^(?:~|null|Null|NULL|)$/.test(text)) return null
  if (/^(?:true|True|TRUE)$/.test(text)) return true
  if (/^(?:false|False|FALSE)$/.test(text)) return false
  if (/^[-+]?[0-9]+$/.test(text)) return Number(text)
  if (/^0o[0-7]+$/.test(text)) return parseInt(text.slice(2), 8)
  if (/^0x[0-9a-fA-F]+$/.test(text)) return parseInt(text.slice(2), 16)
  if (/^[-+]?(?:\.[0-9]+|[0-9]+(?:\.[0-9]*)?)(?:[eE][-+]?[0-9]+)?$/.test(text)) return Number(text)
  if (/^[-+]?\.(?:inf|Inf|INF)$/.test(text)) return text.startsWith('-') ? -Infinity : Infinity
  if (/^\.(?:nan|NaN|NAN)$/.test(text)) return NaN
  return text
}

/** `[a, 'b', 3]` on one line: scalars only. */
function flowSequence(content, line) {
  const items = []
  let i = 1
  const skipSpace = () => {
    while (content[i] === ' ') i++
  }
  skipSpace()
  if (content[i] === ']') {
    i++
  } else {
    for (;;) {
      skipSpace()
      let item
      if (content[i] === '"' || content[i] === "'") {
        const end = quotedEnd(content.slice(i))
        if (end < 0) throw new YamlError('unterminated quoted scalar in a flow sequence', line.number)
        item = quoted(content.slice(i, i + end + 1))
        i += end + 1
      } else {
        const match = /^[^,\][{}#]*/.exec(content.slice(i))
        const text = match[0].trim()
        if (/^[[{&*!]/.test(content[i]) || /:( |$)/.test(text)) throw new YamlError('only scalars are supported in a flow sequence', line.number)
        item = resolvePlain(text)
        i += match[0].length
      }
      items.push(item)
      skipSpace()
      if (content[i] === ',') {
        i++
        skipSpace()
        if (content[i] === ']') {
          i++
          break
        }
        continue
      }
      if (content[i] === ']') {
        i++
        break
      }
      throw new YamlError(`expected , or ] in ${JSON.stringify(content)}`, line.number)
    }
  }
  const rest = content.slice(i).trim()
  if (rest && !rest.startsWith('#')) throw new YamlError(`unexpected ${JSON.stringify(rest)} after a flow sequence`, line.number)
  return items
}
