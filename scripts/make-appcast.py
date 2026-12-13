#!/usr/bin/env python3
"""Writes a one-item Sparkle appcast for a release.

The app's feed URL is releases/latest/download/appcast.xml, so each release only needs to describe
itself: "latest" always points at the newest non-prerelease. Release notes come in as GitHub
markdown and are turned into the small HTML Sparkle shows in its update window.

usage: make-appcast.py VERSION BUILD DMG_URL SIGNATURE_ATTRS NOTES_MD_FILE OUT_FILE
"""
import html, re, sys
from email.utils import formatdate

version, build, url, sig_attrs, notes_file, out = sys.argv[1:7]
if not re.fullmatch(r'sparkle:edSignature="[A-Za-z0-9+/=]+" length="\d+"', sig_attrs.strip()):
    sys.exit(f"unexpected sign_update output: {sig_attrs!r}")

def inline(text):
    text = html.escape(text)
    text = re.sub(r"\*\*(.+?)\*\*", r"<b>\1</b>", text)
    text = re.sub(r"`(.+?)`", r"<code>\1</code>", text)
    return re.sub(r"\[([^\]]+)\]\((https?://[^)\s]+)\)", r'<a href="\2">\1</a>', text)

parts, in_list = [], False
for line in open(notes_file, encoding="utf-8").read().splitlines():
    line = line.rstrip()
    # The release page collapses the changelog under highlights; Sparkle's window shows it all.
    if re.fullmatch(r"\s*</?details>\s*|\s*<summary>.*</summary>\s*", line):
        continue
    m = re.match(r"\s*[-*] (.*)", line)
    if m:
        if not in_list: parts.append("<ul>"); in_list = True
        parts.append(f"<li>{inline(m.group(1))}</li>")
        continue
    if in_list: parts.append("</ul>"); in_list = False
    if (h := re.match(r"#+ (.*)", line)):
        parts.append(f"<h3>{inline(h.group(1))}</h3>")
    elif line:
        parts.append(f"<p>{inline(line)}</p>")
if in_list: parts.append("</ul>")
notes = "\n".join(parts).replace("]]>", "]]&gt;")

tag_url = url.rsplit("/download/", 1)[0] + f"/tag/v{version}"
xml = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Voxat</title>
    <item>
      <title>Voxat {html.escape(version)}</title>
      <pubDate>{formatdate(usegmt=True)}</pubDate>
      <sparkle:version>{html.escape(build)}</sparkle:version>
      <sparkle:shortVersionString>{html.escape(version)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <sparkle:fullReleaseNotesLink>{html.escape(tag_url)}</sparkle:fullReleaseNotesLink>
      <description><![CDATA[{notes}]]></description>
      <enclosure url="{html.escape(url)}" type="application/octet-stream" {sig_attrs.strip()}/>
    </item>
  </channel>
</rss>
"""
open(out, "w", encoding="utf-8").write(xml)
print(out)
