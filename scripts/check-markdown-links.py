#!/usr/bin/env python3
"""
Check Markdown relative links for validity.
Excludes semantic-review/ and docs/archive/ content bodies.
"""
import sys
import re
from pathlib import Path
import subprocess

def get_tracked_md_files():
    """Get all tracked *.md files from git."""
    result = subprocess.run(
        ["git", "ls-files", "*.md"],
        capture_output=True,
        text=True,
        check=True
    )
    return [Path(f) for f in result.stdout.strip().split("\n") if f]

def should_check_file(file_path):
    """Skip semantic-review/ and docs/archive/ bodies; check their internal links."""
    parts = file_path.parts
    if "semantic-review" in parts:
        return False
    if any(parts[i:i + 2] == ("docs", "archive") for i in range(len(parts) - 1)):
        return False
    return True

def extract_links(md_content, file_path):
    """Extract all relative Markdown links as (line_num, target, full_text)."""
    links = []
    for line_num, line in enumerate(md_content.split("\n"), 1):
        # Match [text](target) patterns, but not http(s), mailto, or bare anchors
        for match in re.finditer(r'\[([^\]]+)\]\(([^)]+)\)', line):
            target = match.group(2)
            # Skip external URLs, mailto, and bare anchors
            if target.startswith(("http://", "https://", "mailto:")):
                continue
            if target.startswith("#"):
                continue
            links.append((line_num, target, match.group(0)))
    return links

def resolve_link(md_file, target):
    """Check if a link target resolves relative to the md_file's directory."""
    md_dir = md_file.parent
    
    # Split target into path and anchor
    if "#" in target:
        target_path, anchor = target.split("#", 1)
    else:
        target_path, anchor = target, None
    
    # Resolve the path
    resolved = (md_dir / target_path).resolve()
    
    # For this basic check, verify the file exists (without validating anchors)
    if not resolved.exists():
        return False
    
    return True

def main():
    cwd = Path.cwd()
    broken_links = []
    allowlist = set()
    
    # Load allowlist if it exists
    allowlist_file = Path("scripts/markdown-links-allowlist.txt")
    if allowlist_file.exists():
        with open(allowlist_file) as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith("#"):
                    allowlist.add(line)
    
    md_files = get_tracked_md_files()
    checked_files = 0
    checked_links = 0

    for md_file in md_files:
        if not should_check_file(md_file):
            continue
        
        md_path = cwd / md_file
        if not md_path.exists():
            continue
        
        with open(md_path) as f:
            content = f.read()
        
        links = extract_links(content, md_file)
        checked_files += 1
        checked_links += len(links)

        for line_num, target, full_text in links:
            if not resolve_link(md_path, target):
                entry = f"{md_file}:{line_num} -> {target}"
                if entry not in allowlist:
                    broken_links.append(entry)
    
    for link in sorted(broken_links):
        print(link)
    # One summary line on every run, so a passing run leaves positive evidence.
    print(f"markdown links: {checked_files} files checked, {checked_links} relative links, "
          f"{len(broken_links)} broken, {len(allowlist)} allowlisted")
    return 1 if broken_links else 0

if __name__ == "__main__":
    sys.exit(main())
