# Documentation sources

The documentation site is bilingual and built with [Zensical](https://zensical.org)
(the successor of Material for MkDocs; it reads the same Markdown):

| Language | Pages | Config |
|---|---|---|
| English | `docs/en/` | `zensical.toml` |
| Türkçe | `docs/tr/` | `zensical.tr.toml` |

Both directories hold the same file names; when you change a page, change
its translation too.  Each page has a language switch in the top bar.

```sh
scripts/setup_tools.sh venv                          # installs zensical into tools/install/venv
scripts/build_docs.sh                                # site/en, site/tr, site/index.html (language redirect)
tools/install/venv/bin/zensical serve                # live preview, English
tools/install/venv/bin/zensical serve -f zensical.tr.toml   # live preview, Turkish
```

`.github/workflows/docs.yml` publishes `site/` to GitHub Pages on every push
(set the repository's Pages source to "GitHub Actions").

The figures (`docs/{en,tr}/img/*.svg`, also used by the top-level README)
are generated: `python3 docs/img_src/pipeline_svg.py` (pipeline diagram) and
`python3 docs/img_src/readme_svg.py` (overview, IPC chart).
