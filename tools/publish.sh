#!/bin/sh
# Build the viewer and copy it into a static site checkout:
#   tools/publish.sh SITE_DIR [SUBDIR]     (SUBDIR defaults to vcl)
# The copy is marked static (<html data-static>): it never looks for a
# `vcl serve` and parses lessons with the bundled wasm. The commit hash is
# stamped into every module import and data URL, so caches never mix versions.
# Lessons' figures from code are rendered into figs/ (inside `nix develop`).
# Then commit and push the site and upload it with the site's ./deploy.sh.
set -eu
site=${1:?usage: tools/publish.sh SITE_DIR [SUBDIR]}
sub=${2:-vcl}
[ -d "$site" ] || { echo "publish: $site is not a directory" >&2; exit 1; }
cd "$(dirname "$0")/.."

zig build
zig-out/bin/vcl check viewer/lessons/*.vcl viewer/lessons/*.md
version=$(git rev-parse --short HEAD)$(git diff --quiet HEAD -- viewer core || echo "-dirty")

dest="$site/$sub"
rm -rf "$dest"
mkdir -p "$dest/js" "$dest/lessons" "$dest/licenses" "$dest/assets"
cp viewer/index.html viewer/home.html viewer/style.css viewer/vcl.wasm viewer/tts.wasm viewer/manifest.webmanifest viewer/sw.js "$dest/"
cp -r viewer/icons "$dest/"
cp viewer/js/*.js "$dest/js/"
# Only what git tracks: git-ignored avatars (.vrm) and local lessons stay home.
for d in lessons licenses assets; do
  git ls-files -z "viewer/$d" | xargs -0 -I{} cp {} "$dest/$d/"
done

# Figures from code (`fig`): rendered now, since the static copy has no server.
# Needs the dev shell's Python/Octave and bubblewrap (run inside `nix develop`).
git ls-files -z 'viewer/lessons/*.vcl' 'viewer/lessons/*.md' | xargs -0 zig-out/bin/vcl figs --out "$dest/figs" ||
  { echo "publish: some figures failed (above)" >&2; exit 1; }
rm -f "$dest"/figs/*.err

v="?v=$version"
sed -i -e 's|<html lang="en">|<html lang="en" data-static>|' \
       -e "s|href=\"style.css\"|href=\"style.css$v\"|" \
       -e "s|src=\"js/main.js\"|src=\"js/main.js$v\"|" "$dest/index.html"
sed -i -e 's|<html lang="en">|<html lang="en" data-static>|' \
       -e "s|src=\"js/home.js\"|src=\"js/home.js$v\"|" "$dest/home.html"
# Relative module imports: './x.js' → './x.js?v=…' (every importer must agree,
# or the browser loads two copies of a module).
sed -i -E "s#(from '\./[A-Za-z0-9_-]+\.js)'#\1$v'#g" "$dest"/js/*.js

grep -q 'data-static' "$dest/index.html" || { echo "publish: index.html not stamped" >&2; exit 1; }
echo "published $version to $dest ($(du -sh "$dest" | cut -f1))"
echo "next: commit and push the site, then run its ./deploy.sh (never \`neocities push .\`: it uploads .git/)"
