# KaTeX (vendored)

ymux typesets LaTeX math in Markdown pages with [KaTeX](https://katex.org) (#317). These files
are KaTeX's own distribution, unmodified; `scripts/distribute.py` copies this folder (without
this README) to `Contents/Resources/KaTeX` in both app variants, and `LICENSE` also to
`Contents/Resources/Licenses/KaTeX-LICENSE`. Nothing is loaded from the network.

- **Version:** 0.19.1 (published to npm 2026-10-23)
- **Source:** https://registry.npmjs.org/katex/-/katex-0.19.1.tgz
- **Integrity** (npm's `dist.integrity`, checked against the downloaded tarball):
  `sha512-jG8uKntjSEcm2EpQOh0XturpPuuC9r3Sq5HLHdsFdWZT27E672SF19QEi+of0/YeOy15lDgRhKvr5614uRrEfA==`
  (tarball SHA-256 `24da5a599eb2fcede2e270b99a6ff48bca816beecc95feeb84e8cccbd1bb34fd`)
- **License:** MIT, `LICENSE` (from the package)

## Files

From the package's `dist/`: `katex.min.js`, `katex.min.css` and the 20 `fonts/*.woff2`. The CSS
also names `.woff` and `.ttf` fonts after each `.woff2`; WebKit loads only the `.woff2`, so the
others aren't vendored. Total about 600 KB.

## How ymux uses them

`Sources/YmuxMac/KaTeX.swift` runs `katex.min.js` in an in-process JavaScriptCore context and
calls `katex.renderToString` while ymux builds a page's HTML, so pages keep JavaScript off. The
page gets `katex.min.css` with its font URLs pointed at `ymux-asset://katex/fonts/`, which the web
views answer from this folder. See docs/architecture.md, "Math in Markdown".

## Updating

1. Pick a released version at least two weeks old: `curl -s https://registry.npmjs.org/katex`
   lists `time` and `versions.<v>.dist` (`tarball`, `integrity`).
2. Download the tarball into an empty folder, compare
   `echo sha512-$(openssl dgst -sha512 -binary katex-<v>.tgz | base64)` with `integrity`, and
   extract it.
3. Replace `katex.min.js`, `katex.min.css`, `LICENSE` and `fonts/*.woff2` from `package/`.
4. Update this README and `KaTeX.version`, then run `swift test --filter "KaTeXTests|LedgerMathTests"`.
