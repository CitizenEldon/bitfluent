#!/bin/zsh
# Build the engine that Bitfluent.app embeds (SPEC §9): a relocatable CPython 3.13 from uv's
# python-build-standalone, with bitfluent, prompting-guides and their dependencies installed, plus the
# data both read (config.toml, prompts/; manifest.toml, skill/, seed/).
# Output: app/build/engine/. Needs uv and a prompting-guides checkout (PROMPTING_GUIDES_SRC, default
# ../prompting-guides next to this repository, else the GitHub repository).
set -euo pipefail
here=${0:A:h}
repo=${here:h}
out=$here/build/engine
pg_src=${PROMPTING_GUIDES_SRC:-${repo:h}/prompting-guides}
[[ -d $pg_src ]] || pg_src="git+https://github.com/CitizenEldon/prompting-guides"

uv python install -q 3.13
py=$(uv python find --system 3.13)
pyroot=$(cd "${py:h}/.." && pwd -P)

rm -rf $out && mkdir -p $out/share
cp -R $pyroot/bin $pyroot/lib $out/
site=$out/lib/python3.13/site-packages
uv pip install -q --no-sources --python $out/bin/python3 --target $site "$pg_src" "$repo"

# Trim what the engine never uses: Tk, tests, IDLE, pip, headers, build-time files.
rm -rf $out/lib/{itcl*,tcl*,tk*,thread*,libtcl*,pkgconfig} $out/lib/python3.13/{test,idlelib,tkinter,turtledemo,ensurepip,lib2to3,config-3.13-darwin} \
       $out/lib/python3.13/lib-dynload/_tkinter* $site/pip $site/pip-*.dist-info 2>/dev/null || true
find $out -type d \( -name __pycache__ -o -name tests -o -name test \) -prune -exec rm -rf {} +
find $out/bin \( -type f -o -type l \) \( -name '*-config' -o ! -name 'python3*' \) -delete

mkdir -p $out/share/bitfluent $out/share/prompting-guides
cp -R $repo/config.toml $repo/prompts $out/share/bitfluent/
cp -R ${PROMPTING_GUIDES_SRC:-${repo:h}/prompting-guides}/{manifest.toml,skill} $out/share/prompting-guides/ 2>/dev/null || \
  curl -fsSL https://raw.githubusercontent.com/CitizenEldon/prompting-guides/main/manifest.toml -o $out/share/prompting-guides/manifest.toml

# The decisions and classifications of the builder's own pack, if it has them: which discovered
# pages belong, and which lines of each page apply to what. They hold addresses, ids and line
# numbers, no page text, and let the app sort the pages it downloads without calling a model.
pack=${PROMPTING_GUIDES_PACK:-$HOME/.agents/skills/prompting-guides}
if [[ -f $pack/ledger.json && -d $pack/classifications ]]; then
  mkdir -p $out/share/prompting-guides/seed
  cp -R $pack/ledger.json $pack/classifications $out/share/prompting-guides/seed/
fi

# Bytecode now, so the signed bundle is never written to at run time (the app also passes -B).
$out/bin/python3 -m compileall -q -j 0 $out/lib/python3.13 >/dev/null || true
echo "engine: $out ($(du -sh $out | cut -f1))"
