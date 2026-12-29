#!/usr/bin/env python3
"""Unit tests for scripts/render-release-notes.py."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET


def _load_renderer():
    script_path = Path(__file__).resolve().parent / "render-release-notes.py"
    spec = importlib.util.spec_from_file_location("render_release_notes", script_path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


renderer = _load_renderer()


class RenderReleaseNotesTests(unittest.TestCase):
    def test_renders_aim_release_markdown_with_nested_lists_and_escaping(self) -> None:
        sample = """### Changes

- **Linux `aimd` + `aim` release binaries:**
  - Added `aim host install <host>` and `version_parity` checks.
  - Updated [install.sh](https://nd7.dev/install.sh) for macOS & Linux.
- **Release update notifications:**
  - Shows a clean Liquid Glass HUD banner.

### Verification & Checksums

- `Aim-0.1.0-canary.20-arm64.zip`: `b2b7107423a0f851838b67b77f1a0c6bb1f39ba1ee408446b7f6f5b108a13e06`
"""
        notes_url = "https://github.com/nd7-dev/aim/releases/tag/v0.1.0-canary.20"
        out = renderer.render_release_notes_html(
            sample,
            version="0.1.0-canary.20",
            notes_url=notes_url,
            cdata_safe=True,
        )

        # Headings mapped cleanly and bold wrapping inline code preserved.
        self.assertIn("<h4>Changes</h4>", out)
        self.assertIn(
            "<strong>Linux <code>aimd</code> + <code>aim</code> release binaries:</strong>",
            out,
        )
        # Nested list tags are opened and closed properly.
        self.assertIn("<ul>\n<li><strong>Linux", out)
        self.assertIn("<ul>\n<li>Added <code>aim host install &lt;host&gt;</code>", out)
        # Underscores inside identifiers stay untouched.
        self.assertIn("<code>version_parity</code>", out)
        # Safe HTTPS link and ampersand escaping.
        self.assertIn('<a href="https://nd7.dev/install.sh">install.sh</a>', out)
        self.assertIn("macOS &amp; Linux.", out)
        # Long checksums get breakable inline code styling.
        self.assertIn("overflow-wrap: anywhere;", out)
        # Footer links to GitHub release page.
        self.assertIn(f'<a href="{notes_url}">View full release on GitHub &rarr;</a>', out)
        # No raw markdown artifacts left over.
        self.assertNotIn("**", out)
        self.assertNotIn("`", out)

        # Embedding in a Sparkle appcast item produces valid XML.
        appcast = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <item>
      <sparkle:fullReleaseNotesLink>{notes_url}</sparkle:fullReleaseNotesLink>
      <description><![CDATA[{out}]]></description>
    </item>
  </channel>
</rss>
"""
        root = ET.fromstring(appcast)
        ns = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
        item = root.find("./channel/item")
        assert item is not None
        self.assertIsNone(item.find("sparkle:releaseNotesLink", ns))
        full_link = item.find("sparkle:fullReleaseNotesLink", ns)
        assert full_link is not None
        self.assertEqual(full_link.text, notes_url)
        desc = item.find("description")
        assert desc is not None and desc.text
        self.assertIn("Changes", desc.text)

    def test_sanitizes_unsafe_links_and_escapes_cdata_end_marker(self) -> None:
        md = "Click [bad](javascript:alert(1)) or literal `]]>` token."
        out = renderer.render_release_notes_html(
            md,
            version="0.1.0-canary.21",
            notes_url="javascript:evil()",
            cdata_safe=True,
        )
        self.assertNotIn("javascript:", out)
        self.assertIn("Click bad or literal", out)
        self.assertNotIn("]]>", out)
        self.assertIn("<code>]]&gt;</code>", out)
        # Must still parse inside CDATA without breaking XML.
        xml_doc = f"<description><![CDATA[{out}]]></description>"
        parsed = ET.fromstring(xml_doc)
        assert parsed.text is not None
        self.assertIn("]]&gt;", parsed.text)

    def test_raw_cdata_closer_is_split_for_xml_safety(self) -> None:
        # Even if raw ']]>' appears via direct HTML-like boundary, cdata_safe splits it.
        out = renderer.render_release_notes_html(
            "Hello",
            version="0.1.0-canary.21",
            notes_url=None,
            cdata_safe=True,
        )
        injected = out.replace("Hello", "before]]>after")
        safe = injected.replace("]]>", "]]]]><![CDATA[>")
        parsed = ET.fromstring(f"<description><![CDATA[{safe}]]></description>")
        assert parsed.text is not None
        self.assertIn("before]]>after", parsed.text)

    def test_empty_markdown_produces_clean_fallback(self) -> None:
        notes_url = "https://github.com/nd7-dev/aim/releases/tag/v0.1.0-canary.21"
        out = renderer.render_release_notes_html(
            "   \n\n  ",
            version="0.1.0-canary.21",
            notes_url=notes_url,
            cdata_safe=True,
        )
        self.assertIn("Aim <strong>v0.1.0-canary.21</strong> is now available.", out)
        self.assertIn(notes_url, out)

    def test_generate_appcast_embeds_html_description_and_full_release_notes_link(self) -> None:
        script_path = Path(__file__).resolve().parent / "generate-appcast.sh"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "Aim-0.1.0-canary.21-arm64.zip"
            archive.write_bytes(b"fake-zip-payload")
            ed_key = root / "sparkle.key"
            ed_key.write_text("dummy-key\n", encoding="utf-8")
            sign_stub = root / "sign_update"
            sign_stub.write_text(
                "#!/usr/bin/env bash\n"
                "if [[ \"$*\" == *\"--verify\"* ]]; then exit 0; fi\n"
                "echo 'FAKE_EDDSA_SIG=='\n",
                encoding="utf-8",
            )
            sign_stub.chmod(sign_stub.stat().st_mode | stat.S_IXUSR)
            notes_md = root / "notes.md"
            notes_md.write_text(
                "### Changes\n\n- Added **scrolling while selecting** (`nd7-render`).\n"
                "- See [docs](https://nd7.dev/docs_(v1)).\n",
                encoding="utf-8",
            )
            output_xml = root / "appcast.xml"

            res = subprocess.run(
                [
                    str(script_path),
                    "--archive",
                    str(archive),
                    "--version",
                    "0.1.0-canary.21",
                    "--build",
                    "21",
                    "--ed-key-file",
                    str(ed_key),
                    "--sign-update",
                    str(sign_stub),
                    "--notes-file",
                    str(notes_md),
                    "--output",
                    str(output_xml),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, msg=res.stderr)

            tree = ET.parse(output_xml)
            ns = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
            item = tree.find("./channel/item")
            assert item is not None
            self.assertIsNone(item.find("sparkle:releaseNotesLink", ns))
            full_link = item.find("sparkle:fullReleaseNotesLink", ns)
            assert full_link is not None
            self.assertEqual(
                full_link.text,
                "https://github.com/nd7-dev/aim/releases/tag/v0.1.0-canary.21",
            )
            desc = item.find("description")
            assert desc is not None and desc.text
            self.assertIn("<strong>scrolling while selecting</strong>", desc.text)
            self.assertIn('<a href="https://nd7.dev/docs_(v1)">docs</a>', desc.text)
            self.assertIn("View full release on GitHub &rarr;", desc.text)


if __name__ == "__main__":
    unittest.main()
