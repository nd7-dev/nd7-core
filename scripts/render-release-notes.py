#!/usr/bin/env python3
"""Render GitHub release Markdown into clean macOS-native HTML for Sparkle 2."""

from __future__ import annotations

import argparse
import html
import re
import sys
from typing import List, Tuple

STYLE_BLOCK = """<style>
  :root {
    color-scheme: light dark;
  }
  body {
    margin: 12px 14px;
    padding: 0;
    background: transparent;
    color: -apple-system-label;
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
    font-size: 12.5px;
    line-height: 1.5;
    -webkit-font-smoothing: antialiased;
  }
  h2, h3, h4, h5 {
    margin: 14px 0 6px;
    font-weight: 600;
    line-height: 1.3;
  }
  h2:first-child, h3:first-child, h4:first-child, h5:first-child {
    margin-top: 0;
  }
  h2 { font-size: 14.5px; }
  h3 { font-size: 13.5px; }
  h4, h5 { font-size: 12.5px; }
  p {
    margin: 0 0 8px;
  }
  ul, ol {
    margin: 4px 0 10px;
    padding-left: 18px;
  }
  li {
    margin: 3px 0;
  }
  li > ul, li > ol {
    margin: 3px 0 4px;
  }
  code {
    font-family: ui-monospace, "SF Mono", Menlo, monospace;
    font-size: 11.5px;
    padding: 1px 4px;
    border-radius: 4px;
    background: rgba(128, 128, 128, 0.14);
    overflow-wrap: anywhere;
    word-break: break-word;
  }
  pre {
    margin: 8px 0 10px;
    padding: 8px 10px;
    border-radius: 6px;
    background: rgba(128, 128, 128, 0.12);
    overflow-x: auto;
  }
  pre code {
    padding: 0;
    background: transparent;
    overflow-wrap: normal;
    word-break: normal;
  }
  blockquote {
    margin: 8px 0;
    padding: 2px 0 2px 10px;
    border-left: 3px solid rgba(128, 128, 128, 0.35);
    opacity: 0.85;
  }
  hr {
    border: 0;
    border-top: 1px solid rgba(128, 128, 128, 0.24);
    margin: 12px 0;
  }
  a {
    color: #0066cc;
    text-decoration: none;
  }
  a:hover {
    text-decoration: underline;
  }
  @media (prefers-color-scheme: dark) {
    a {
      color: #4ea1ff;
    }
    code {
      background: rgba(255, 255, 255, 0.10);
    }
    pre {
      background: rgba(255, 255, 255, 0.08);
    }
  }
  .release-footer {
    margin-top: 14px;
    padding-top: 10px;
    border-top: 1px solid rgba(128, 128, 128, 0.22);
    font-size: 12px;
  }
</style>"""

_CODE_SPAN_RE = re.compile(r"`([^`]+)`")
_LINK_RE = re.compile(r"\[([^\]]+)\]\(((?:[^()\s]|\([^()\s]*\))+)\)")
_BOLD_RE = re.compile(r"\*\*(.+?)\*\*")
_ITALIC_RE = re.compile(r"(?<!\*)\*(?!\*)(.+?)(?<!\*)\*(?!\*)")
_HEADING_RE = re.compile(r"^(#{1,4})\s+(.*?)\s*#*\s*$")
_HR_RE = re.compile(r"^\s*(?:---+|\*\*\*+|___+)\s*$")
_UL_RE = re.compile(r"^(\s*)[-*+]\s+(.*)$")
_OL_RE = re.compile(r"^(\s*)\d+\.\s+(.*)$")
_FENCE_RE = re.compile(r"^\s*```")


def _safe_url(raw: str) -> str | None:
    url = raw.strip()
    if url.startswith(("https://", "http://")):
        return html.escape(url, quote=True)
    return None


def render_inline(text: str) -> str:
    """Render inline Markdown (code spans, links, bold, italic) with HTML escaping."""
    code_tokens: List[str] = []

    def _stash_code(match: re.Match[str]) -> str:
        idx = len(code_tokens)
        escaped = html.escape(match.group(1), quote=False)
        code_tokens.append(f"<code>{escaped}</code>")
        return f"\x00CODE{idx}\x00"

    # Extract code spans first so HTML chars, asterisks, and underscores inside
    # inline code are never touched by subsequent inline rules.
    work = _CODE_SPAN_RE.sub(_stash_code, text)
    work = html.escape(work, quote=False)

    def _replace_link(match: re.Match[str]) -> str:
        label = match.group(1)
        safe = _safe_url(html.unescape(match.group(2)))
        if safe is None:
            return label
        return f'<a href="{safe}">{label}</a>'

    work = _LINK_RE.sub(_replace_link, work)
    work = _BOLD_RE.sub(r"<strong>\1</strong>", work)
    work = _ITALIC_RE.sub(r"<em>\1</em>", work)

    for idx, snippet in enumerate(code_tokens):
        work = work.replace(f"\x00CODE{idx}\x00", snippet)
    return work


def markdown_to_html(markdown: str) -> str:
    """Convert release-note Markdown into clean semantic HTML."""
    lines = markdown.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    out: List[str] = []
    # Stack of (indent_width, tag_name, li_is_open)
    list_stack: List[Tuple[int, str, bool]] = []
    paragraph_lines: List[str] = []
    blockquote_lines: List[str] = []
    in_fence = False
    fence_lines: List[str] = []

    def flush_paragraph() -> None:
        if paragraph_lines:
            joined = " ".join(s.strip() for s in paragraph_lines)
            out.append(f"<p>{render_inline(joined)}</p>")
            paragraph_lines.clear()

    def flush_blockquote() -> None:
        if blockquote_lines:
            inner = "<br>".join(render_inline(s) for s in blockquote_lines)
            out.append(f"<blockquote><p>{inner}</p></blockquote>")
            blockquote_lines.clear()

    def close_lists_to(target_len: int) -> None:
        while len(list_stack) > target_len:
            _, tag, li_open = list_stack.pop()
            if li_open:
                out.append("</li>")
            out.append(f"</{tag}>")

    for line in lines:
        if in_fence:
            if _FENCE_RE.match(line):
                escaped = html.escape("\n".join(fence_lines), quote=False)
                out.append(f"<pre><code>{escaped}</code></pre>")
                fence_lines.clear()
                in_fence = False
            else:
                fence_lines.append(line)
            continue

        if _FENCE_RE.match(line):
            flush_paragraph()
            flush_blockquote()
            close_lists_to(0)
            in_fence = True
            fence_lines.clear()
            continue

        if not line.strip():
            flush_paragraph()
            flush_blockquote()
            close_lists_to(0)
            continue

        heading = _HEADING_RE.match(line)
        if heading:
            flush_paragraph()
            flush_blockquote()
            close_lists_to(0)
            level = min(5, len(heading.group(1)) + 1)
            out.append(f"<h{level}>{render_inline(heading.group(2))}</h{level}>")
            continue

        if _HR_RE.match(line):
            flush_paragraph()
            flush_blockquote()
            close_lists_to(0)
            out.append("<hr>")
            continue

        if line.lstrip().startswith(">"):
            flush_paragraph()
            close_lists_to(0)
            content = line.lstrip()[1:].lstrip()
            blockquote_lines.append(content)
            continue

        ul_match = _UL_RE.match(line)
        ol_match = None if ul_match else _OL_RE.match(line)
        list_match = ul_match or ol_match
        if list_match:
            flush_paragraph()
            flush_blockquote()
            indent = len(list_match.group(1).expandtabs(2))
            tag = "ul" if ul_match else "ol"
            item_html = render_inline(list_match.group(2).strip())

            while list_stack and indent < list_stack[-1][0]:
                _, prev_tag, prev_li_open = list_stack.pop()
                if prev_li_open:
                    out.append("</li>")
                out.append(f"</{prev_tag}>")

            if list_stack and indent == list_stack[-1][0] and list_stack[-1][1] != tag:
                _, prev_tag, prev_li_open = list_stack.pop()
                if prev_li_open:
                    out.append("</li>")
                out.append(f"</{prev_tag}>")

            if not list_stack or indent > list_stack[-1][0]:
                out.append(f"<{tag}>")
                list_stack.append((indent, tag, True))
            else:
                prev_indent, prev_tag, prev_li_open = list_stack[-1]
                if prev_li_open:
                    out.append("</li>")
                list_stack[-1] = (prev_indent, prev_tag, True)

            out.append(f"<li>{item_html}")
            continue

        # Continuation line inside a list item or normal paragraph.
        flush_blockquote()
        if list_stack:
            out.append(f" {render_inline(line.strip())}")
        else:
            paragraph_lines.append(line)

    if in_fence and fence_lines:
        escaped = html.escape("\n".join(fence_lines), quote=False)
        out.append(f"<pre><code>{escaped}</code></pre>")
    flush_paragraph()
    flush_blockquote()
    close_lists_to(0)
    return "\n".join(out)


def render_release_notes_html(
    markdown: str,
    *,
    version: str,
    notes_url: str | None = None,
    cdata_safe: bool = False,
) -> str:
    """Wrap rendered release-note HTML with native macOS styles and footer link."""
    body_html = markdown_to_html(markdown).strip()
    if not body_html:
        escaped_ver = html.escape(version, quote=False)
        body_html = f"<p>Aim <strong>v{escaped_ver}</strong> is now available.</p>"

    footer = ""
    if notes_url:
        safe_link = _safe_url(notes_url)
        if safe_link:
            footer = (
                '\n<p class="release-footer">'
                f'<a href="{safe_link}">View full release on GitHub &rarr;</a>'
                "</p>"
            )

    rendered = f"{STYLE_BLOCK}\n{body_html}{footer}\n"
    if cdata_safe:
        rendered = rendered.replace("]]>", "]]]]><![CDATA[>")
    return rendered


def main(argv: List[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Render GitHub release Markdown into clean Sparkle 2 HTML."
    )
    parser.add_argument("--version", required=True, help="Release version string")
    parser.add_argument("--notes-url", default=None, help="GitHub release page URL")
    parser.add_argument(
        "--input",
        default="-",
        help="Input Markdown path ('-' or omitted reads stdin)",
    )
    parser.add_argument(
        "--cdata-safe",
        action="store_true",
        help="Escape literal ']]>' sequences for XML CDATA embedding",
    )
    args = parser.parse_args(argv)

    if args.input == "-":
        raw = sys.stdin.read()
    else:
        with open(args.input, "r", encoding="utf-8") as fh:
            raw = fh.read()

    sys.stdout.write(
        render_release_notes_html(
            raw,
            version=args.version,
            notes_url=args.notes_url,
            cdata_safe=args.cdata_safe,
        )
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
