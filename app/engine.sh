#!/bin/zsh
# Build the engine that Bitfluent.app embeds (SPEC §9): a relocatable CPython 3.13 from uv's
# python-build-standalone, with bitfluent, prompting-guides and their dependencies installed, plus the
# data both read (config.toml, prompts/; manifest.toml, skill/, seed/).
# Output: app/build/engine/. Needs uv. prompting-guides comes from a checkout (PROMPTING_GUIDES_SRC,
# default ../prompting-guides next to this repository), else from a fresh clone of its repository;
# every other package comes from uv.lock.
set -euo pipefail
here=${0:A:h}
repo=${here:h}
out=$here/build/engine
pg_src=${PROMPTING_GUIDES_SRC:-${repo:h}/prompting-guides}
if [[ ! -d $pg_src ]]; then
  pg_src=$here/build/prompting-guides
  rm -rf $pg_src && git clone -q --depth 1 https://github.com/CitizenEldon/prompting-guides $pg_src
fi

uv python install -q 3.13
py=$(uv python find --system 3.13)
pyroot=$(cd "${py:h}/.." && pwd -P)

rm -rf $out && mkdir -p $out/share
cp -R $pyroot/bin $pyroot/lib $out/
site=$out/lib/python3.13/site-packages
uv export -q --project $repo --frozen --no-dev --no-hashes --no-emit-project --no-emit-package prompting-guides \
  -o $here/build/requirements.txt
uv pip install -q --python $out/bin/python3 --target $site -r $here/build/requirements.txt
uv pip install -q --no-deps --python $out/bin/python3 --target $site $pg_src $repo

# Trim what the engine never uses: Tk, tests, IDLE, pip, headers, build-time files, the shared
# library (python3 is linked statically) and the packages' command-line scripts.
rm -rf $out/lib/{itcl*,tcl*,tk*,thread*,libtcl*,pkgconfig,libpython3.13.dylib} $out/lib/python3.13/{test,idlelib,tkinter,turtledemo,ensurepip,lib2to3,config-3.13-darwin} \
       $out/lib/python3.13/lib-dynload/_tkinter* $site/{bin,pip,pip-*.dist-info} 2>/dev/null || true
find $out -type d \( -name __pycache__ -o -name tests -o -name test \) -prune -exec rm -rf {} +
find $out/bin \( -type f -o -type l \) \( -name '*-config' -o ! -name 'python3*' \) -delete

mkdir -p $out/share/bitfluent $out/share/prompting-guides
cp -R $repo/config.toml $repo/prompts $out/share/bitfluent/
# The model list as it is now, for an install that can't download it (src/bitfluent/registry.py).
curl -fsS -o $out/share/bitfluent/models-overview.json \
  https://raw.githubusercontent.com/CitizenEldon/prompting-guides/model-list/models.json
cp -R $pg_src/{manifest.toml,skill} $out/share/prompting-guides/

# The decisions and classifications of the builder's own pack, if it has them: which discovered
# pages belong, and which lines of each page apply to what. They hold addresses, ids and line
# numbers, no page text, and let the app sort the pages it downloads without calling a model.
pack=${PROMPTING_GUIDES_PACK:-$HOME/.agents/skills/prompting-guides}
if [[ -f $pack/ledger.json && -d $pack/classifications ]]; then
  mkdir -p $out/share/prompting-guides/seed
  cp -R $pack/ledger.json $pack/classifications $out/share/prompting-guides/seed/
fi

# Nothing in the engine names the folders it was built in: not the record of where each package
# came from, not Python's build settings, not the file names compiled into the bytecode.
find $site -name direct_url.json -delete
sed -i '' "s|$pyroot|/install|g" $out/lib/python3.13/_sysconfigdata__darwin_darwin.py

# Bytecode now, so the signed bundle is never written to at run time (the app also passes -B). With -B here,
# Python doesn't first write its own start-up modules, which would name the build folder.
$out/bin/python3 -B -m compileall -q -j 0 -s $out -p engine $out/lib/python3.13 >/dev/null || true
echo "engine: $out ($(du -sh $out | cut -f1))"
