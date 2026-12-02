#!/usr/bin/env bash
# Build the documentation site in both languages:
#   site/en/  (zensical.toml, docs/en)   site/tr/  (zensical.tr.toml, docs/tr)
#   site/index.html picks the language from the browser (Turkish -> tr/).
# usage: scripts/build_docs.sh      (needs zensical: scripts/setup_tools.sh venv)
set -e
cd "$(dirname "$0")/.."
Z=${ZENSICAL:-tools/install/venv/bin/zensical}
[ -x "$Z" ] || Z=zensical
rm -rf site
"$Z" build --clean -f zensical.toml
"$Z" build --clean -f zensical.tr.toml
cat > site/index.html <<'HTML'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Kuzgun documentation</title>
<script>
  var tr = (navigator.languages || [navigator.language || ""]).some(function (l) { return /^tr/i.test(l); });
  location.replace(tr ? "tr/" : "en/");
</script>
</head>
<body>
<p><a href="en/">English</a> · <a href="tr/">Türkçe</a></p>
</body>
</html>
HTML
echo "site/ built (en, tr)"
