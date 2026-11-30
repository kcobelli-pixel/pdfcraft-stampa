#!/usr/bin/env bash
# Put the Brother print fix into a PdfCraft checkout (or a GridCraft one: the Windows build of
# kcobelli-pixel/gridcraft-italiano runs this script too). The root cause first: winprint builds the
# PrintTicket from the driver's default one, so the driver's own JobPrintSpeed isn't duplicated
# (patches/winprint-ticket.patch, upstream ArcticLampyrid/winprint.rs 1516b36ef; on a winprint that
# already has PrintTicket::from_dev_mode, patches/winprint-ticket-default-for.patch). As a safety net,
# craft-print prints through GDI when the driver still refuses the XPS job
# (patches/craft-print.patch, storytold/craft-libs#188) with winprint's GdiPdfPrinter
# (patches/winprint-gdi.patch, storytold/winprint.rs#6). All are applied to the exact revisions
# the checkout's Cargo.lock uses, cloned into ../print-fix beside it, and wired in with [patch]
# tables.
#
# usage: apply_print_fix.sh <pdfcraft or gridcraft checkout>
# exit: 0 patched, 3 the official sources already fix printing (nothing changed), 1 failure.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pdf="$(cd "$1" && pwd)"
work="$pdf/../print-fix"
lock="$pdf/Cargo.lock"

# The git revision PdfCraft's build takes package $1 from, out of repository $2.
locked_rev() {
  awk -v name="name = \"$1\"" -v src="source = \"git+$2?rev=" '
    $0 == name { found = 1; next }
    found && index($0, src) == 1 { sub(/.*#/, ""); sub(/"$/, ""); print; exit }
    /^\[\[package\]\]/ { found = 0 }' "$lock"
}

craft_libs_rev="$(locked_rev craft-print https://github.com/storytold/craft-libs)"
# PdfCraft 0.21.0 also pins an older winprint for its own crates, and the [patch] below replaces
# every winprint of that repository: it must be the one craft-print is built with. Cargo.lock
# names it in craft-print's dependencies only when there are several.
craft_print_winprint="$(awk '
  /^\[\[package\]\]/ { name = "" }
  /^name = / { name = $3 }
  name == "\"craft-print\"" && /^ *"winprint [^ ]+ \(git\+https:\/\/github\.com\/storytold\/winprint\.rs\?rev=/ {
    sub(/.*rev=/, ""); sub(/\).*/, ""); print; exit }' "$lock")"
winprint_rev="${craft_print_winprint:-$(locked_rev winprint https://github.com/storytold/winprint.rs)}"
for rev in "$craft_libs_rev" "$winprint_rev"; do
  [[ "$rev" =~ ^[0-9a-f]{40}$ ]] || { echo "craft-print or winprint is not pinned to a git revision in $lock" >&2; exit 1; }
done
echo "craft-libs $craft_libs_rev, winprint $winprint_rev"

rm -rf "$work"
mkdir -p "$work"
# LF working trees, like the patches (Git for Windows checks out CRLF by default); `clone -c`
# keeps the setting for the checkout and apply that follow.
# PdfCraft may pin a revision no branch holds any more (v0.18.0 does): fetch it by its id, as
# cargo does.
git clone -c core.autocrlf=false -q https://github.com/storytold/craft-libs "$work/craft-libs"
git -C "$work/craft-libs" fetch -q origin "$craft_libs_rev"
git -C "$work/craft-libs" checkout -q "$craft_libs_rev"
git clone -c core.autocrlf=false -q https://github.com/storytold/winprint.rs "$work/winprint"
git -C "$work/winprint" fetch -q origin "$winprint_rev"
git -C "$work/winprint" checkout -q "$winprint_rev"

# Our fallback merged, or winprint starting its PrintTicket from the driver's default (the
# upstream fix for the duplicate JobPrintSpeed, ArcticLampyrid/winprint.rs 1516b36ef).
if grep -rqsE 'GdiPdfPrinter|falls_back_to_gdi' "$work/craft-libs/crates/print/src" ||
  grep -qs 'default_for(device)' "$work/winprint/src/ticket/builder.rs"; then
  echo 'the official sources already fix printing'
  rm -rf "$work"
  exit 3
fi

git -C "$work/craft-libs" apply --3way "$here/patches/craft-print.patch"
# The module line goes at the end of lib.rs, whose first lines upstream keeps changing (GridCraft 0.20.0).
printf '\n#[cfg(any(test, windows))]\nmod fallback;\n' >> "$work/craft-libs/crates/print/src/lib.rs"
git -C "$work/winprint" apply --3way "$here/patches/winprint-gdi.patch"
# winprint 72951d7 (PdfCraft 0.22.0) has its own PrintTicket::from_dev_mode: only default_for is added.
ticket_patch=winprint-ticket.patch
grep -qs 'pub fn from_dev_mode' "$work/winprint/src/ticket/print_ticket.rs" && ticket_patch=winprint-ticket-default-for.patch
git -C "$work/winprint" apply --3way "$here/patches/$ticket_patch"

# The fallback reads the HRESULT inside winprint's errors.
toml="$work/craft-libs/crates/print/Cargo.toml"
if ! grep -q '^windows-result *=' "$toml"; then
  header="[target.'cfg(windows)'.dependencies]"
  grep -qxF "$header" "$toml" || { echo "no $header in $toml" >&2; exit 1; }
  awk -v header="$header" '{ print } $0 == header { print "windows-result = \"0.4\"" }' "$toml" > "$toml.new"
  mv "$toml.new" "$toml"
fi

if grep -qE '^\[patch\."https://github.com/storytold/(craft-libs|winprint\.rs)"\]' "$pdf/Cargo.toml"; then
  echo "$pdf/Cargo.toml already patches craft-libs or winprint: check by hand" >&2
  exit 1
fi
# craft-print 0a6e42b (PdfCraft 0.23.0) takes its sibling crates by path: every craft-libs crate
# the checkout uses must come from ../print-fix too, or the build gets two copies of each.
crate_dirs="$(find "$work/craft-libs" -name Cargo.toml -not -path '*/target/*' -exec awk '
  /^\[package\]/ { p = 1; next } /^\[/ { p = 0 }
  p && $1 == "name" { gsub(/"/, "", $3); print $3 "\t" FILENAME; p = 0 }' {} +)"
crate_path() {
  local dir
  dir="$(awk -F '\t' -v n="$1" '$1 == n { print $2; exit }' <<<"$crate_dirs")"
  [ -n "$dir" ] || return 1
  dir="${dir#"$work/craft-libs/"}"
  echo "../print-fix/craft-libs/${dir%/Cargo.toml}"
}
# The checkout's own [patch.crates-io] lines that take a crate from craft-libs at the same
# revision (hayro-jbig2 in PdfCraft 0.23.0) must point at ../print-fix as well.
git_line="{ git = \"https://github.com/storytold/craft-libs\", rev = \"$craft_libs_rev\" }"
rewritten=""
while read -r name; do
  path="$(crate_path "$name")" || continue
  awk -v from="$name = $git_line" -v to="$name = { path = \"$path\" }" \
    '$0 == from { $0 = to } { print }' "$pdf/Cargo.toml" > "$pdf/Cargo.toml.new"
  mv "$pdf/Cargo.toml.new" "$pdf/Cargo.toml"
  rewritten="$rewritten $name "
done < <(grep -F " = $git_line" "$pdf/Cargo.toml" | awk '{ print $1 }')
craft_libs_patch="$(awk -v src="source = \"git+https://github.com/storytold/craft-libs?rev=$craft_libs_rev#" '
  /^name = / { gsub(/"/, "", $3); name = $3 } index($0, src) == 1 { print name }' "$lock" | sort -u |
  while read -r name; do
    [[ "$rewritten" != *" $name "* ]] || continue
    path="$(crate_path "$name")" || continue
    echo "$name = { path = \"$path\" }"
  done)"
grep -q '^craft-print = ' <<<"$craft_libs_patch" || { echo "craft-print not found in $work/craft-libs" >&2; exit 1; }
cat >> "$pdf/Cargo.toml" <<EOF

# pdfcraft-stampa: the Brother print fix (GDI fallback), from ../print-fix.
[patch."https://github.com/storytold/craft-libs"]
$craft_libs_patch

[patch."https://github.com/storytold/winprint.rs"]
winprint = { path = "../print-fix/winprint" }
EOF

# Rewrite only the patched entries of Cargo.lock, so the packaging's --locked build accepts it.
(cd "$pdf" && cargo metadata --format-version 1 > /dev/null)
grep -q 'name = "craft-print"' "$lock"
if grep -A2 'name = "craft-print"' "$lock" | grep -q '^source = "git+'; then
  echo "Cargo.lock still takes craft-print from git: the [patch] was not used" >&2
  exit 1
fi
# No crate twice: a path copy from ../print-fix next to its git copy breaks the build.
twice="$(awk -v src="source = \"git+https://github.com/storytold/craft-libs?rev=$craft_libs_rev#" '
  function done() { if (n != "") { if (git) g[n] = 1; else if (!other) p[n] = 1 } n = ""; git = 0; other = 0 }
  /^\[\[package\]\]/ { done() } /^name = / { n = $3 } index($0, src) == 1 { git = 1 } /^source = / { other = 1 }
  END { done(); for (k in g) if (k in p) print k }' "$lock")"
[ -z "$twice" ] || { echo "two copies of $(echo $twice) in $lock" >&2; exit 1; }
# The fallback downcasts winprint's errors to craft-print's windows_result::Error: with two
# versions of the crate it would compile and never fire.
versions="$(cd "$pdf" && cargo tree --locked -p craft-print --target x86_64-pc-windows-msvc -e normal --prefix none |
  awk '$1 == "windows-result" { print $2 }' | sort -u)"
if [ "$(wc -l <<<"$versions")" -ne 1 ] || [ -z "$versions" ]; then
  echo "craft-print and winprint use different windows-result versions: $(echo $versions)" >&2
  exit 1
fi
echo 'print fix applied'
