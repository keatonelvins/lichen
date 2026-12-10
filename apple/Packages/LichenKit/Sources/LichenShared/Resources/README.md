# Vendored resources

- `defuddle.full.js` — [kepano/defuddle](https://github.com/kepano/defuddle) **0.19.13**,
  `dist/index.full.js` (browser UMD build with Markdown conversion), MIT licensed
  (`defuddle.LICENSE`). Evaluated inside an offscreen `WKWebView` by `WebArticleExtractor`.
  The CLI pins the same version in `cli/package.json`; bump both together:
  `cp cli/node_modules/defuddle/dist/index.full.js apple/Packages/LichenKit/Sources/LichenShared/Resources/defuddle.full.js`
