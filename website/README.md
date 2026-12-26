# AfterTalk website

Use Node 24. From the repository root, run the following and open
[the local site](http://localhost:4321/AfterTalk/).

```sh
cd website
npm ci
npm run dev
```

Run `npm run build` and then `npm run preview` to check the production site,
including Pagefind search. The build checks internal links, fragments, image
files, theme pairs and the generated text files.

## Editing

- Edit the landing page in `src/pages/index.astro`. Starlight builds guides
  from `src/content/docs/docs/`. Register new slugs in `astro.config.mjs`.
- Write guides in plain Markdown with a title and description. The two text
  endpoints in `src/pages/[file].ts` use the same collection and include
  [the full reference](../Documentation/REFERENCE.md) in the long export.
- Use `/AfterTalk/` for site links. The prebuild and predev steps copy
  [the test matrix](../docs/test-matrix/) into the ignored public directory.
  Restart the dev server to pick up changes to the source matrix.
- Run `./scripts/capture-website.sh` from the repository root on macOS.
  It builds AfterTalkGUI and runs each demo suite in both appearances with
  a temporary home. Inspect the resulting PNGs in `public/gui/`.
  See [File sharing](src/content/docs/docs/file-sharing.md) for the paired
  Markdown image pattern. Use the original test matrix URLs for Classic Mac
  images and the native Sway capture for Linux.

## Deployment

Select **GitHub Actions** as the repository’s Pages source before the first
deployment. [The workflow](../.github/workflows/pages.yml) builds pull requests
and deploys only from main. The published root is
`https://codebutler.github.io/AfterTalk/`.
